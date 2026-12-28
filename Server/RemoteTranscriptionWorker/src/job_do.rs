//! `TranscriptionJob` Durable Object: SQLite-backed, alarm-driven state
//! machine. Persist-before-advance, idempotent side effects, explicit
//! deletes at every stage, and no model call before a successful credit
//! reservation. The DO is the state authority; the D1 job index is a lookup
//! aid kept eventually consistent.

use std::cell::Cell;
use std::rc::Rc;
use std::time::Duration;

use base64::Engine;
use futures_util::lock::Mutex;
use futures_util::StreamExt;
use sha2::{Digest, Sha256};
use worker::{
    durable_object, wasm_bindgen, Date, DurableObject, Env, Fetch, Headers, Method, Request,
    RequestInit, RequestRedirect, Response, Result, State,
};

use crate::ad_analysis;
use crate::ai::{self, AiFailureClass};
use crate::config::AppConfig;
use crate::credit::{CreditAuthority, CreditError};
use crate::eta;
use crate::gap_repair;
use crate::job::{self, JobRecord};
use crate::limiter::{
    LimiterAdmitRequest, LimiterBusyResponse, LimiterReleaseRequest, LimiterRepairRequest,
    GLOBAL_LIMITER_OBJECT, LIMITER_ADMIT_PATH, LIMITER_INTERNAL_ORIGIN, LIMITER_RELEASE_PATH,
    LIMITER_REPAIR_PATH, USAGE_LIMITER_BINDING,
};
use crate::media::{
    self, MediaChunkRequest, MediaChunkResponse, MediaProbeRequest, MediaProbeResponse,
    MEDIA_BINDING, MEDIA_CHUNK_PATH, MEDIA_INTERNAL_ORIGIN, MEDIA_PROBE_PATH, MEDIA_WAKE_PATH,
};
use crate::native_media::{self, NativeFallback, NativePlan};
use crate::repair_budget::{self, Reservation};
use crate::route::JSON_CONTENT_TYPE;
use crate::stitch;
use crate::storage as d1;
use crate::types::{
    self, Balance, ErrorResponse, JobError, JobProgress, JobStatus, PollResponse, SourceIdentity,
    SCHEMA_VERSION,
};

const RECORD_KEY: &str = "job";
/// One-shot marker for the dev-lane `fake-source-mismatch-fail` test hook
/// (see the mismatch branch of `step_evaluate_identities`).
const TEST_MISMATCH_FAIL_INJECTED_KEY: &str = "test_mismatch_fail_injected";
/// Turns the dev-lane `fake:strand=N` test hook has already stranded (see
/// the hook at the top of `advance`).
const TEST_STRAND_INJECTED_KEY: &str = "test_strand_injected";
/// Settle attempts the dev-lane `fake:sfail=N` / `fake:slost=N` hooks have
/// intercepted, counted job-wide so the hooks span the stitch, the result
/// states, and the terminal path (see `settle_reservation`).
const TEST_SETTLE_HOOK_INJECTED_KEY: &str = "test_settle_hook_injected";
/// The platform's hard wall limit for one alarm invocation. An in-flight
/// marker older than this belongs to a handler that is no longer running.
const ALARM_MARKER_STALE_SECONDS: i64 = 15 * 60;
/// Grace after this instance armed an alarm, and again around that alarm's
/// due time, during which "no alarm set" is read as "due and being dispatched",
/// not stranded (`job::alarm_dispatch_pending`). Measured in workerd: a due
/// alarm is consumed (`getAlarm` → null) a few milliseconds *before* its
/// handler starts — tens of milliseconds on a loaded runner — and a `/poll`
/// landing in that gap would otherwise repair a healthy job and spend its
/// one free repair. The arm time covers a zero-delay arm (from an alarm turn
/// or from `/create`, `/source`, `/upload/complete`); the due time covers an
/// alarm armed further out than the grace (a chunk retry backoff, busy
/// pacing, a credit retry), where two such polls in one state used to fail
/// a healthy retrying job with the internal code (2026-10-01). A real strand
/// never refreshes either time (a CPU kill also resets them), so the grace
/// only delays a repair by at most this long.
const STRAND_ARM_GRACE_MILLIS: i64 = 3_000;
const RESULT_TTL_SECONDS: i64 = 7 * 24 * 60 * 60;
const BUSY_RETRY_SECONDS: u64 = 10;
/// RTW-5 backstop budget: the terminal-path release attempt plus three
/// bounded alarm retries before `credit_release_abandoned` is the operator
/// signal (paced by `alarm_retry_seconds`, 60 s in production). A deferred
/// settle carried into a terminal record (2026-09-04) shares the budget;
/// `credit_settle_abandoned` then frees the hold instead of stranding it.
const CREDIT_RELEASE_MAX_ATTEMPTS: u32 = 4;
const TRANSCRIPTION_BUCKET: &str = "TRANSCRIPTION_AUDIO";
const R2_PART_BYTES: usize = 8 * 1024 * 1024;

#[derive(serde::Serialize, serde::Deserialize)]
pub struct CreateMessage {
    pub job_id: String,
    pub account_id: String,
    pub episode_id: String,
    pub language_code: Option<String>,
    pub declared_duration_seconds: Option<f64>,
    pub enclosure_url: String,
    pub device_identity: Option<SourceIdentity>,
    /// Policy-unsafe enclosure URL: never fetched, never
    /// stored; the job goes straight to the exact-device upload path.
    #[serde(default)]
    pub origin_unsafe: bool,
    /// Chained cloud ad detection after stitching (validated by the gateway:
    /// the flag requires a non-empty `podcast_id`).
    #[serde(default)]
    pub ad_analysis_requested: bool,
    #[serde(default)]
    pub podcast_id: Option<String>,
    #[serde(default)]
    pub episode_title: Option<String>,
    #[serde(default)]
    pub podcast_title: Option<String>,
    /// The app's declared media request profile. Recorded only: every job
    /// fetches with `origin::MEDIA_USER_AGENT`.
    #[serde(default)]
    pub media_profile: Option<u32>,
}

#[derive(serde::Deserialize)]
struct SourceMessage {
    source_identity: SourceIdentity,
}

#[derive(serde::Deserialize)]
struct UploadStartMessage {
    #[serde(default)]
    for_background: Option<bool>,
}

#[derive(serde::Deserialize)]
struct UploadPartsMessage {
    part_numbers: Vec<u16>,
    #[serde(default)]
    for_background: Option<bool>,
}

#[derive(serde::Deserialize)]
struct UploadCompleteMessage {
    parts: Vec<types::UploadCompletedPart>,
}

#[derive(serde::Deserialize)]
struct AckMessage {
    #[serde(default)]
    normalized_transcript_sha256: Option<String>,
}

#[durable_object(alarm)]
pub struct TranscriptionJob {
    state: Rc<State>,
    env: Env,
    /// Input gates do not serialize siblings inside one FuturesUnordered.
    /// Hold this only across record storage, never external calls. Every
    /// record update shares it, so a reservation cannot be overwritten by
    /// a completion, cancellation, or another repair's stale snapshot.
    record_mutation: Mutex<()>,
    /// Epoch seconds at which the alarm handler currently running (if any)
    /// started. In-memory only, so a Durable Object reset clears it. The
    /// stranded-job repair reads it because `Storage::get_alarm` returns
    /// `None` while a handler runs (the platform consumes the alarm at
    /// handler start): the marker is what tells "running" from "stranded".
    alarm_started_at: Cell<Option<i64>>,
    /// Epoch milliseconds of the last `schedule` call on this instance and
    /// of the moment that alarm comes due (see `STRAND_ARM_GRACE_MILLIS`);
    /// the other half of "running vs stranded", covering the dispatch gap
    /// before a due alarm's handler starts.
    alarm_armed_at: Cell<Option<(i64, i64)>>,
}

impl DurableObject for TranscriptionJob {
    fn new(state: State, env: Env) -> Self {
        Self {
            state: Rc::new(state),
            env,
            record_mutation: Mutex::new(()),
            alarm_started_at: Cell::new(None),
            alarm_armed_at: Cell::new(None),
        }
    }

    async fn fetch(&self, mut req: Request) -> Result<Response> {
        if req.method() != Method::Post {
            return json_error(405, "method_not_allowed");
        }
        match req.path().as_str() {
            "/create" => self.handle_create(&mut req).await,
            "/source" => self.handle_source(&mut req).await,
            "/poll" => self.handle_poll().await,
            "/result" => self.handle_result().await,
            "/ack" => self.handle_ack(&mut req).await,
            "/cancel" => self.handle_cancel().await,
            "/upload/start" => self.handle_upload_start(&mut req).await,
            "/upload/parts" => self.handle_upload_parts(&mut req).await,
            "/upload/complete" => self.handle_upload_complete(&mut req).await,
            "/nudge" => self.handle_nudge().await,
            _ => json_error(404, "not_found"),
        }
    }

    async fn alarm(&self) -> Result<Response> {
        // Mark the turn in flight before anything else (see the field doc).
        // A marker still set at entry means the previous turn left without
        // dropping its guard — a wasm trap or a dropped future — so count it
        // and take over; the guard clears it however this turn ends.
        let marker_stuck = self.alarm_started_at.get().is_some();
        let _in_flight = AlarmInFlight::arm(&self.alarm_started_at);
        if marker_stuck {
            self.bump("alarm_marker_stuck", 1).await;
        }
        if let Err(error) = self.advance().await {
            worker::console_error!("transcription job alarm error: {error:?}");
            // Try again later rather than wedging the job.
            let retry_seconds = AppConfig::from_env(&self.env)
                .map(|config| config.alarm_retry_seconds)
                .unwrap_or(60);
            self.schedule(Duration::from_secs(retry_seconds)).await?;
        }
        Response::ok("")
    }
}

/// What counting one failed reserve/settle call decided (audit §27).
enum CreditCallBudget {
    /// Budget holds: `alarm()` re-arms on this error at `alarm_retry_seconds`.
    Retry(worker::Error),
    /// This failure spent the budget; the caller decides what that means
    /// (a reserve fails the job, a settle is deferred).
    Exhausted(Box<JobRecord>),
    /// The terminal path owns the record now; nothing left to do.
    Parked,
}

impl TranscriptionJob {
    fn config(&self) -> std::result::Result<AppConfig, ErrorResponse> {
        AppConfig::from_env(&self.env)
    }

    /// Credit seam: same call sites in every lane, backend selected by
    /// config (dev D1 fake vs the PurchaseWorker service binding).
    fn credit(&self, config: &AppConfig) -> Result<CreditAuthority> {
        CreditAuthority::from_env(&self.env, config)
    }

    async fn read_record(&self) -> Result<Option<JobRecord>> {
        let storage = self.state.storage();
        let Some(raw) = storage.get::<String>(RECORD_KEY).await? else {
            return Ok(None);
        };
        Ok(Some(serde_json::from_str(&raw).map_err(|error| {
            worker::Error::RustError(format!("job record decode: {error}"))
        })?))
    }

    async fn write_record(&self, record: &JobRecord) -> Result<()> {
        self.state
            .storage()
            .put(RECORD_KEY, serde_json::to_string(record)?)
            .await
    }

    /// Read-modify-write so long awaits elsewhere can't clobber concurrent
    /// route mutations. Returns the updated record. Every state transition
    /// stamps `phase_timestamps` here (first entry per state, epoch seconds)
    /// so no step can forget the telemetry.
    async fn update_record<F>(&self, mutate: F) -> Result<Option<JobRecord>>
    where
        F: FnOnce(&mut JobRecord),
    {
        let _guard = self.record_mutation.lock().await;
        let Some(mut record) = self.read_record().await? else {
            return Ok(None);
        };
        let previous_state = record.state.clone();
        mutate(&mut record);
        let now = now_seconds();
        if record.state != previous_state {
            record
                .phase_timestamps
                .entry(record.state.clone())
                .or_insert(now);
            // Progress earns a fresh stranded-job repair (see
            // `repair_if_stranded`) and a fresh credit-call budget (see
            // `count_credit_call_failure`).
            record.stranded_repairs = 0;
            record.credit_call_attempts = 0;
        }
        record.updated_at = now;
        self.write_record(&record).await?;
        Ok(Some(record))
    }

    /// `update_record` that refuses to mutate a record the terminal path
    /// owns (cancel/reset safety pass). Every step site whose write follows
    /// a subrequest await — where the DO's input gate is open and a
    /// concurrent `/cancel` can run `finish_terminal` inline — goes through
    /// this instead of `update_record`, and its caller bails on refusal
    /// (the `step_chunk`/`handle_source` precedent, generalized).
    async fn update_record_if_live<F>(&self, mutate: F) -> Result<LiveUpdate>
    where
        F: FnOnce(&mut JobRecord),
    {
        let _guard = self.record_mutation.lock().await;
        self.update_record_if_live_locked(mutate).await
    }

    async fn update_record_if_live_locked<F>(&self, mutate: F) -> Result<LiveUpdate>
    where
        F: FnOnce(&mut JobRecord),
    {
        let Some(mut record) = self.read_record().await? else {
            return Ok(LiveUpdate::Missing);
        };
        match job::transition_refusal(&record.state) {
            Some(job::TransitionRefusal::Terminal) => Ok(LiveUpdate::RefusedTerminal(record)),
            Some(job::TransitionRefusal::Cancelling) => Ok(LiveUpdate::RefusedCancelling(record)),
            None => {
                let previous_state = record.state.clone();
                mutate(&mut record);
                let now = now_seconds();
                if record.state != previous_state {
                    record
                        .phase_timestamps
                        .entry(record.state.clone())
                        .or_insert(now);
                    record.stranded_repairs = 0;
                    record.credit_call_attempts = 0;
                }
                record.updated_at = now;
                self.write_record(&record).await?;
                Ok(LiveUpdate::Applied(record))
            }
        }
    }

    /// `update_record_if_live` that additionally refuses when the live state
    /// is not `expected`: a compare-and-set for transitions whose decision
    /// was made from a snapshot that an open input gate may have invalidated
    /// (a subrequest await lets a concurrent `/source`, upload route, or
    /// alarm turn advance the record). A refused-stale caller must treat the
    /// turn as an idempotent no-op: no telemetry, no alarm change. Storage
    /// awaits keep the input gate closed, so the check here and the re-read
    /// inside `update_record_if_live` observe the same record.
    async fn update_record_if_state<F>(&self, expected: &str, mutate: F) -> Result<StateUpdate>
    where
        F: FnOnce(&mut JobRecord),
    {
        let _guard = self.record_mutation.lock().await;
        let Some(record) = self.read_record().await? else {
            return Ok(StateUpdate::Missing);
        };
        if job::transition_refusal(&record.state).is_none() && record.state != expected {
            return Ok(StateUpdate::RefusedStale(record));
        }
        Ok(match self.update_record_if_live_locked(mutate).await? {
            LiveUpdate::Applied(record) => StateUpdate::Applied(record),
            LiveUpdate::RefusedTerminal(record) => StateUpdate::RefusedTerminal(record),
            LiveUpdate::RefusedCancelling(record) => StateUpdate::RefusedCancelling(record),
            LiveUpdate::Missing => StateUpdate::Missing,
        })
    }

    /// The one place alarms are armed; `repair_if_stranded` relies on that.
    async fn schedule(&self, delay: Duration) -> Result<()> {
        let armed_at = now_millis();
        let due_at = armed_at.saturating_add(delay.as_millis().try_into().unwrap_or(i64::MAX));
        self.alarm_armed_at.set(Some((armed_at, due_at)));
        self.state.storage().set_alarm(delay).await
    }

    async fn schedule_at(&self, target_seconds: i64) -> Result<()> {
        let delay = target_seconds.saturating_sub(now_seconds()).max(0) as u64;
        self.schedule(Duration::from_secs(delay)).await
    }

    async fn sync_index(&self, record: &JobRecord) {
        if let Ok(db) = self.env.d1(crate::worker_app::TRANSCRIPTION_DB) {
            d1::update_job_state(&db, &record.job_id, &record.state, now_seconds())
                .await
                .ok();
        }
    }

    /// Best-effort content-free counter increment.
    async fn bump(&self, name: &str, delta: i64) {
        if let Ok(db) = self.env.d1(crate::worker_app::TRANSCRIPTION_DB) {
            d1::increment_counter(&db, name, delta, now_seconds())
                .await
                .ok();
        }
    }

    // --- Route handlers ---

    async fn handle_create(&self, req: &mut Request) -> Result<Response> {
        let message: CreateMessage = match req.json().await {
            Ok(message) => message,
            Err(_) => return json_error(400, types::ERROR_INVALID_REQUEST),
        };
        if let Some(record) = self.read_record().await? {
            // Duplicate (account, clientRequestID) attaches; never a second run.
            return self.status_response(&record, None);
        }

        let config = match self.config() {
            Ok(config) => config,
            Err(error) => return json_error_body(503, error),
        };
        let ciphertext = if message.origin_unsafe {
            None
        } else {
            let key = crate::crypto::resolve_key(
                self.env
                    .secret(crate::crypto::URL_ENCRYPTION_KEY_SECRET)
                    .ok()
                    .map(|secret| secret.to_string())
                    .as_deref(),
                config.is_development_lane(),
            )
            .map_err(|_| worker::Error::RustError("url encryption key unavailable".to_string()))?;
            let mut nonce = [0u8; 12];
            getrandom::fill(&mut nonce)
                .map_err(|error| worker::Error::RustError(error.to_string()))?;
            Some(
                crate::crypto::encrypt_string(&message.enclosure_url, &key, &nonce)
                    .map_err(|_| worker::Error::RustError("url encryption failed".to_string()))?,
            )
        };

        let now = now_seconds();
        let mut record = JobRecord::created(
            message.job_id,
            message.account_id,
            message.episode_id,
            message.language_code,
            message.declared_duration_seconds,
            ciphertext,
            message.device_identity,
            now,
        );
        record.origin_unsafe = message.origin_unsafe;
        record.ad_analysis_requested = message.ad_analysis_requested;
        record.podcast_id = message.podcast_id;
        record.episode_title = message.episode_title;
        record.podcast_title = message.podcast_title;
        record.media_profile = message.media_profile;
        record.state_deadline_at = Some(now + config.staging_origin_deadline_seconds);
        self.write_record(&record).await?;
        // Arm the alarm before the counter bump: a reset between write_record
        // and the alarm must not leave a durable job with no alarm, since
        // the account's active-job slot stays pinned until the next poll or
        // sweep repairs it (the repair
        // is the backstop, this ordering is the rule). The `jobs_created` D1
        // subrequest was that gap; it now runs after the alarm exists.
        if message.origin_unsafe {
            // The server will never fetch this origin: skip staging entirely
            // and wait for the device's exact copy. Arm the created-state
            // deadline first — enter_upload_path opens the input gate on an
            // R2 delete before it arms the exact-upload deadline at its tail,
            // and the record must never be live with no alarm across that
            // await (the same storage-gated stretch rule as everywhere else).
            self.schedule_at(now + config.staging_origin_deadline_seconds)
                .await?;
            let record = match self.enter_upload_path(&config, job::STATE_CREATED).await? {
                StateUpdate::Applied(record)
                | StateUpdate::RefusedTerminal(record)
                | StateUpdate::RefusedCancelling(record)
                | StateUpdate::RefusedStale(record) => record,
                StateUpdate::Missing => {
                    return Err(worker::Error::RustError(
                        "job record missing entering upload path".to_string(),
                    ))
                }
            };
            self.bump("jobs_created", 1).await;
            return self.status_response(&record, None);
        }
        self.schedule(Duration::from_secs(0)).await?;
        self.bump("jobs_created", 1).await;
        self.status_response(&record, None)
    }

    async fn handle_source(&self, req: &mut Request) -> Result<Response> {
        let message: SourceMessage = match req.json().await {
            Ok(message) => message,
            Err(_) => return json_error(400, types::ERROR_INVALID_REQUEST),
        };
        let Some(record) = self
            .update_record(|record| {
                if !job::is_terminal(&record.state) {
                    record.device_identity = Some(message.source_identity.clone());
                }
            })
            .await?
        else {
            return json_error(404, types::ERROR_JOB_NOT_FOUND);
        };

        let record = if record.state == job::STATE_WAITING_FOR_DEVICE_SOURCE {
            let config = match self.config() {
                Ok(config) => config,
                Err(error) => return json_error_body(503, error),
            };
            // The captured post-transition record IS the response: on a
            // match the zero-delay probe alarm can interleave on the
            // telemetry awaits and advance the live record to `probing`,
            // and the matching response stays pinned to `source_matched`
            // with its on-track ETA.
            match self.step_evaluate_identities(&config).await? {
                Some(record) => record,
                None => return json_error(404, types::ERROR_JOB_NOT_FOUND),
            }
        } else {
            record
        };
        self.status_response(&record, None)
    }

    async fn handle_poll(&self) -> Result<Response> {
        let Some(record) = self.read_record().await? else {
            return json_error(404, types::ERROR_JOB_NOT_FOUND);
        };
        let config = match self.config() {
            Ok(config) => config,
            Err(error) => return json_error_body(503, error),
        };
        // Polling stays read-only except for this: a job whose alarm is gone
        // is repaired here (re-armed, or failed cleanly on a repeat), and the
        // poll reports the post-repair record, so the app sees a stranded
        // state for at most a couple of polls.
        let record = self.repair_if_stranded(record, &config).await?;
        let response = PollResponse {
            schema_version: SCHEMA_VERSION,
            job: job_status(
                &record,
                config.is_development_lane(),
                self.configured_ai_concurrency(&record, &config),
                now_seconds(),
            ),
            poll_after_seconds: config.poll_after_seconds,
        };
        json_success(200, &response)
    }

    /// Internal, body-free stranded-job repair entry for the hourly sweeper
    /// (`sweeper.rs`): the same repair `/poll` runs, answering only the
    /// resulting state. Not routed from the public gateway.
    async fn handle_nudge(&self) -> Result<Response> {
        let Some(record) = self.read_record().await? else {
            return json_error(404, types::ERROR_JOB_NOT_FOUND);
        };
        let config = match self.config() {
            Ok(config) => config,
            Err(error) => return json_error_body(503, error),
        };
        let record = self.repair_if_stranded(record, &config).await?;
        json_success(200, &serde_json::json!({ "state": record.state }))
    }

    async fn handle_result(&self) -> Result<Response> {
        let Some(record) = self.read_record().await? else {
            return json_error(404, types::ERROR_JOB_NOT_FOUND);
        };
        if record.state != job::STATE_RESULT_READY && record.state != job::STATE_DELIVERED {
            return json_error(409, types::ERROR_INVALID_REQUEST);
        }
        let bucket = self.env.bucket(TRANSCRIPTION_BUCKET)?;
        let key = job::r2_result_key(&record.job_id);
        let Some(object) = bucket.get(&key).execute().await? else {
            return json_error(410, types::ERROR_INTERNAL);
        };
        let Some(body) = object.body() else {
            return json_error(410, types::ERROR_INTERNAL);
        };
        let bytes = body.bytes().await?;
        if record.state == job::STATE_RESULT_READY {
            if let Some(updated) = self
                .update_record(|record| {
                    if record.state == job::STATE_RESULT_READY {
                        record.state = job::STATE_DELIVERED.to_string();
                    }
                })
                .await?
            {
                self.sync_index(&updated).await;
                // A deferred settle gets a fresh per-state budget with the
                // transition; arm its first retry rather than waiting on
                // the result TTL.
                if updated.credit_settle_pending {
                    let retry_seconds = self
                        .config()
                        .map(|config| config.alarm_retry_seconds)
                        .unwrap_or(60);
                    self.schedule(Duration::from_secs(retry_seconds)).await?;
                }
            }
        }
        let headers = Headers::new();
        headers.set("content-type", JSON_CONTENT_TYPE)?;
        headers.set("cache-control", "no-store")?;
        Ok(Response::builder()
            .with_status(200)
            .with_headers(headers)
            .fixed(bytes))
    }

    async fn handle_ack(&self, req: &mut Request) -> Result<Response> {
        let message: AckMessage = match req.json().await {
            Ok(message) => message,
            Err(_) => return json_error(400, types::ERROR_INVALID_REQUEST),
        };
        let Some(record) = self.read_record().await? else {
            return json_error(404, types::ERROR_JOB_NOT_FOUND);
        };
        match record.state.as_str() {
            job::STATE_RESULT_READY | job::STATE_DELIVERED => {}
            job::STATE_ACKNOWLEDGED => return self.status_response(&record, None),
            _ => return json_error(409, types::ERROR_INVALID_REQUEST),
        }

        // Cross-stack normalization tripwire: the client sends the hash of
        // the transcript it imported; compare against the stitched hash on
        // the record and count mismatches (content-free: job id + truncated
        // hashes only). The ack still proceeds either way — refusing would
        // hand a misbehaving client a lever to pin results/{job}/ for the
        // full result TTL.
        if let (Some(client_hash), Some(server_hash)) = (
            message.normalized_transcript_sha256.as_deref(),
            record.normalized_transcript_sha256.as_deref(),
        ) {
            if client_hash != server_hash {
                worker::console_warn!(
                    "job {} ack hash mismatch: client {}.. server {}..",
                    record.job_id,
                    client_hash.chars().take(8).collect::<String>(),
                    server_hash.chars().take(8).collect::<String>()
                );
                self.bump("ack_hash_mismatch", 1).await;
            }
        }

        // Ack deletes the result object immediately; the app only acks after
        // its durable local import.
        let bucket = self.env.bucket(TRANSCRIPTION_BUCKET)?;
        bucket.delete(&job::r2_result_key(&record.job_id)).await?;
        self.delete_job_prefixes(&record.job_id).await?;

        // Deferred settle (2026-09-04): the ack is the success terminal, so
        // settle now; while the seam stays down the acknowledged record
        // keeps the flag and the alarm retries it (the RTW-5 loop).
        let settle_still_pending =
            record.credit_settle_pending && !self.attempt_credit_settle(&record).await;
        if settle_still_pending {
            self.bump("credit_settle_failed", 1).await;
        }
        let updated = self
            .update_record(move |record| {
                record.state = job::STATE_ACKNOWLEDGED.to_string();
                record.cleanup_complete = true;
                record.state_deadline_at = None;
                record.credit_settle_pending = settle_still_pending;
                if settle_still_pending {
                    record.credit_release_attempts = 1;
                }
            })
            .await?
            .expect("record existed above");
        self.sync_index(&updated).await;
        self.bump("jobs_acknowledged", 1).await;
        if settle_still_pending {
            let retry_seconds = self
                .config()
                .map(|config| config.alarm_retry_seconds)
                .unwrap_or(60);
            self.schedule(Duration::from_secs(retry_seconds)).await?;
        } else {
            self.state.storage().delete_alarm().await?;
        }
        self.status_response(&updated, None)
    }

    async fn handle_cancel(&self) -> Result<Response> {
        let Some(record) = self.read_record().await? else {
            return json_error(404, types::ERROR_JOB_NOT_FOUND);
        };
        if job::is_terminal(&record.state) {
            return self.status_response(&record, None);
        }
        let updated = self
            .update_record(|record| {
                if !job::is_terminal(&record.state) {
                    record.state = job::STATE_CANCELLING.to_string();
                }
            })
            .await?
            .expect("record existed above");
        // Run the cleanup inline so cancellation is prompt and idempotent;
        // alarms re-run it if we're evicted mid-way.
        let record = self
            .finish_terminal(updated, job::STATE_CANCELLED, types::ERROR_CANCELLED, None)
            .await?;
        self.status_response(&record, None)
    }

    // --- Exact-device upload routes ---

    /// Mint presigned `UploadPart` URLs for the given part numbers. URLs are
    /// bearer credentials: bounded expiry, never logged.
    fn presign_parts(
        &self,
        record: &JobRecord,
        upload_id: &str,
        part_numbers: &[u16],
        expires_seconds: u32,
    ) -> std::result::Result<Vec<types::UploadPartGrant>, &'static str> {
        let settings = crate::config::UploadPresignSettings::from_env(&self.env)
            .ok_or(types::ERROR_UPLOAD_UNAVAILABLE)?;
        let now = now_seconds();
        let path = format!(
            "/{}/{}",
            settings.bucket,
            job::r2_upload_key(&record.job_id)
        );
        Ok(part_numbers
            .iter()
            .map(|&part_number| types::UploadPartGrant {
                part_number,
                url: crate::sigv4::presign_url(&crate::sigv4::PresignRequest {
                    method: "PUT",
                    host: &settings.host,
                    path: &path,
                    query: &[
                        ("partNumber", &part_number.to_string()),
                        ("uploadId", upload_id),
                    ],
                    access_key_id: &settings.access_key_id,
                    secret_access_key: &settings.secret_access_key,
                    region: "auto",
                    timestamp: now,
                    expires_seconds,
                }),
                expires_at: now + i64::from(expires_seconds),
            })
            .collect())
    }

    fn upload_url_expiry(&self, config: &AppConfig, for_background: Option<bool>) -> u32 {
        if for_background.unwrap_or(false) {
            config.upload_background_url_expires_seconds
        } else {
            config.upload_url_expires_seconds
        }
    }

    async fn handle_upload_start(&self, req: &mut Request) -> Result<Response> {
        let message: UploadStartMessage = match req.json().await {
            Ok(message) => message,
            Err(_) => return json_error(400, types::ERROR_INVALID_REQUEST),
        };
        let Some(record) = self.read_record().await? else {
            return json_error(404, types::ERROR_JOB_NOT_FOUND);
        };
        let config = match self.config() {
            Ok(config) => config,
            Err(error) => return json_error_body(503, error),
        };
        // Upload capability exists only for a job the server routed there.
        if record.state != job::STATE_EXACT_UPLOAD_REQUIRED
            && record.state != job::STATE_EXACT_UPLOADING
        {
            return json_error(409, types::ERROR_INVALID_REQUEST);
        }
        let Some(device) = record.device_identity.clone() else {
            // The device's exact identity gates the upload (parent abuse
            // rule); report /source first.
            return json_error(409, types::ERROR_INVALID_REQUEST);
        };
        if device.byte_count > config.max_source_bytes {
            // The device file itself violates the cap: upload can never
            // succeed, so this is the local-fallback failure card.
            self.finish_terminal(
                record,
                job::STATE_FAILED,
                types::ERROR_SOURCE_TOO_LARGE,
                None,
            )
            .await?;
            return json_error(400, types::ERROR_SOURCE_TOO_LARGE);
        }

        // Resume against the persisted geometry; a config change mid-job must
        // never change part boundaries (R2 requires byte-identical parts).
        let part_size = record
            .upload_part_size_bytes
            .unwrap_or(config.upload_part_bytes);
        let Some(part_count) = record
            .upload_part_count
            .or_else(|| job::upload_part_count(device.byte_count, part_size))
        else {
            return json_error(400, types::ERROR_INVALID_REQUEST);
        };

        let upload_id = match record.upload_id.clone() {
            Some(existing) => existing,
            None => {
                if crate::config::UploadPresignSettings::from_env(&self.env).is_none() {
                    // Fail closed BEFORE creating server state.
                    return json_error(503, types::ERROR_UPLOAD_UNAVAILABLE);
                }
                let bucket = self.env.bucket(TRANSCRIPTION_BUCKET)?;
                let upload = bucket
                    .create_multipart_upload(job::r2_upload_key(&record.job_id))
                    .execute()
                    .await?;
                let upload_id = upload.upload_id().await;
                let deadline = now_seconds() + config.exact_uploading_deadline_seconds;
                let updated = match self
                    .update_record_if_live(|record| {
                        record.upload_id = Some(upload_id.clone());
                        record.upload_part_size_bytes = Some(part_size);
                        record.upload_part_count = Some(part_count);
                        record.state = job::STATE_EXACT_UPLOADING.to_string();
                        record.state_deadline_at = Some(deadline);
                    })
                    .await?
                {
                    LiveUpdate::Applied(updated) => updated,
                    // A cancel raced the multipart create (same RTW-1
                    // family, fetch-route flavor): don't resurrect the
                    // terminal record or re-arm its deleted alarm — abort
                    // the upload we just opened and refuse.
                    _ => {
                        if let Ok(open) = bucket
                            .resume_multipart_upload(job::r2_upload_key(&record.job_id), &upload_id)
                        {
                            open.abort().await.ok();
                        }
                        return json_error(409, types::ERROR_INVALID_REQUEST);
                    }
                };
                self.sync_index(&updated).await;
                self.schedule_at(deadline).await?;
                upload_id
            }
        };

        let first_batch: Vec<u16> =
            (1..=part_count.min(job::UPLOAD_MAX_PARTS_PER_BATCH as u16)).collect();
        let expires = self.upload_url_expiry(&config, message.for_background);
        let parts = match self.presign_parts(&record, &upload_id, &first_batch, expires) {
            Ok(parts) => parts,
            Err(code) => return json_error(503, code),
        };
        json_success(
            200,
            &types::UploadGrantResponse {
                schema_version: SCHEMA_VERSION,
                upload_key_id: upload_id,
                part_size_bytes: part_size,
                part_count,
                parts,
            },
        )
    }

    async fn handle_upload_parts(&self, req: &mut Request) -> Result<Response> {
        let message: UploadPartsMessage = match req.json().await {
            Ok(message) => message,
            Err(_) => return json_error(400, types::ERROR_INVALID_REQUEST),
        };
        let Some(record) = self.read_record().await? else {
            return json_error(404, types::ERROR_JOB_NOT_FOUND);
        };
        let config = match self.config() {
            Ok(config) => config,
            Err(error) => return json_error_body(503, error),
        };
        if record.state != job::STATE_EXACT_UPLOADING {
            return json_error(409, types::ERROR_INVALID_REQUEST);
        }
        let (Some(upload_id), Some(part_count), Some(part_size)) = (
            record.upload_id.clone(),
            record.upload_part_count,
            record.upload_part_size_bytes,
        ) else {
            return json_error(409, types::ERROR_INVALID_REQUEST);
        };
        if message.part_numbers.is_empty()
            || message.part_numbers.len() > job::UPLOAD_MAX_PARTS_PER_BATCH
            || message
                .part_numbers
                .iter()
                .any(|&number| number == 0 || number > part_count)
        {
            return json_error(400, types::ERROR_INVALID_REQUEST);
        }
        let expires = self.upload_url_expiry(&config, message.for_background);
        let parts = match self.presign_parts(&record, &upload_id, &message.part_numbers, expires) {
            Ok(parts) => parts,
            Err(code) => return json_error(503, code),
        };
        json_success(
            200,
            &types::UploadGrantResponse {
                schema_version: SCHEMA_VERSION,
                upload_key_id: upload_id,
                part_size_bytes: part_size,
                part_count,
                parts,
            },
        )
    }

    async fn handle_upload_complete(&self, req: &mut Request) -> Result<Response> {
        let message: UploadCompleteMessage = match req.json().await {
            Ok(message) => message,
            Err(_) => return json_error(400, types::ERROR_INVALID_REQUEST),
        };
        let Some(record) = self.read_record().await? else {
            return json_error(404, types::ERROR_JOB_NOT_FOUND);
        };
        if record.state != job::STATE_EXACT_UPLOADING {
            // Idempotent repeat after the upload already advanced the job.
            if record.upload_completed {
                return self.status_response(&record, None);
            }
            return json_error(409, types::ERROR_INVALID_REQUEST);
        }
        let Some(upload_id) = record.upload_id.clone() else {
            return json_error(409, types::ERROR_INVALID_REQUEST);
        };
        let Some(device) = record.device_identity.clone() else {
            return json_error(409, types::ERROR_INVALID_REQUEST);
        };

        let bucket = self.env.bucket(TRANSCRIPTION_BUCKET)?;
        let key = job::r2_upload_key(&record.job_id);
        let parts: Vec<worker::UploadedPart> = message
            .parts
            .iter()
            .map(|part| worker::UploadedPart::new(part.part_number, part.etag.clone()))
            .collect();
        let upload = bucket.resume_multipart_upload(&key, &upload_id)?;
        let completed_size = match upload.complete(parts).await {
            Ok(object) => object.size() as i64,
            Err(_) => {
                // A crashed/duplicated complete may have consumed the
                // multipart upload after storing the object; accept only an
                // object that actually exists.
                match bucket.get(&key).execute().await? {
                    Some(object) => object.size() as i64,
                    None => return json_error(409, types::ERROR_INVALID_REQUEST),
                }
            }
        };
        if completed_size != device.byte_count {
            // Cheap early identity failure; the container hash check
            // is the authoritative gate for equal-size bytes.
            self.bump("upload_identity_mismatched", 1).await;
            self.finish_terminal(
                record,
                job::STATE_FAILED,
                types::ERROR_UPLOAD_IDENTITY_MISMATCH,
                None,
            )
            .await?;
            return json_error(400, types::ERROR_UPLOAD_IDENTITY_MISMATCH);
        }

        let updated = match self
            .update_record_if_live(|record| {
                record.upload_completed = true;
                record.state = job::STATE_SOURCE_MATCHED.to_string();
                record.state_deadline_at = None;
            })
            .await?
        {
            LiveUpdate::Applied(updated) => updated,
            // A cancel raced the multipart complete (same RTW-1 family,
            // fetch-route flavor): the completed object re-appeared after
            // the cancel's cleanup — re-delete and refuse instead of
            // resurrecting the terminal record.
            _ => {
                self.delete_job_prefixes(&record.job_id).await.ok();
                return json_error(409, types::ERROR_INVALID_REQUEST);
            }
        };
        // Alarm before the fallible D1 telemetry (the RTW-4 ordering class,
        // same shape as the matched branch of `step_evaluate_identities`):
        // a reset parked on `sync_index`/`bump` must not leave this
        // `source_matched` record waiting on the stale uploading-deadline
        // alarm.
        self.schedule(Duration::from_secs(0)).await?;
        self.sync_index(&updated).await;
        self.bump("exact_upload_completed", 1).await;
        self.status_response(&updated, None)
    }

    // --- State machine driver ---

    async fn advance(&self) -> Result<()> {
        let Some(record) = self.read_record().await? else {
            return Ok(());
        };
        let config = self
            .config()
            .map_err(|error| worker::Error::RustError(error.error))?;

        // RTW-5 backstop: the only alarm work a terminal record can carry
        // is a pending credit release or deferred settle; everything else
        // on a terminal record is a stale or redundant alarm turn.
        if job::is_terminal(&record.state) {
            return self.retry_pending_credit_op(record, &config).await;
        }

        // Test hook (development lane, FAKE_AI only): `fake:strand=N` or
        // `fake:strand=<state>:N` makes the first N active-work alarm turns
        // strand — delete the alarm and return without scheduling — the only
        // deterministic way to leave an active state with no alarm (the
        // in-flight marker masks a test-side deleteAlarm during a running
        // turn), so the workerd suite can drive `repair_if_stranded`.
        if self.fake_ai_enabled(&config) {
            if let Some(rule) = ai::parse_fake_hooks(record.language_code.as_deref()).strand {
                if job::strand_repair(&record.state, record.credit_op_pending())
                    == Some(job::StrandRepair::RearmOnceThenFail)
                {
                    let storage = self.state.storage();
                    let stranded_so_far: u32 = storage
                        .get::<u32>(TEST_STRAND_INJECTED_KEY)
                        .await?
                        .unwrap_or(0);
                    if rule.applies(&record.state, stranded_so_far) {
                        storage
                            .put(TEST_STRAND_INJECTED_KEY, stranded_so_far + 1)
                            .await?;
                        storage.delete_alarm().await?;
                        worker::console_log!(
                            "job {} strand hook: turn stranded in {} ({} of {})",
                            record.job_id,
                            record.state,
                            stranded_so_far + 1,
                            rule.count
                        );
                        return Ok(());
                    }
                }
            }
        }

        // Deadlines drive the normal cancellation path — except the ad
        // phase, whose transcript is already stitched and settled: a missed
        // deadline there finalizes with the timeout marker instead.
        if let Some(deadline) = record.state_deadline_at {
            if !job::is_terminal(&record.state) && now_seconds() >= deadline {
                if record.state == job::STATE_DETECTING_ADS {
                    return self
                        .finalize_ad_phase(ad_analysis::failure_block(ad_analysis::MARKER_TIMEOUT))
                        .await;
                }
                self.finish_terminal(
                    record,
                    job::STATE_CANCELLED,
                    types::ERROR_DEADLINE_EXPIRED,
                    None,
                )
                .await?;
                return Ok(());
            }
        }

        // Deferred settle (2026-09-04): a live result-state record retries
        // its settle on every alarm turn under the per-state budget, before
        // the state's own work; the alarm is pulled forward to the retry
        // below, after that work armed its own (TTL, ad poll).
        let settle_retry_at = self.retry_deferred_settle(&record, &config).await?;

        let outcome = match record.state.as_str() {
            job::STATE_CREATED => self.step_staging(record, &config).await,
            job::STATE_STAGING_ORIGIN => self.step_staging(record, &config).await,
            job::STATE_WAITING_FOR_DEVICE_SOURCE => {
                self.step_evaluate_identities(&config).await.map(|_| ())
            }
            job::STATE_EXACT_UPLOAD_REQUIRED | job::STATE_EXACT_UPLOADING => {
                // Nothing to drive server-side: the app owns the upload. The
                // alarm exists only so the state deadline fires.
                match record.state_deadline_at {
                    Some(deadline) => self.schedule_at(deadline).await?,
                    // Unreachable by construction (both transitions stamp a
                    // deadline), but a live record must never leave an alarm
                    // turn with no alarm: stamp the state's own deadline from
                    // config and arm it, so the job still expires normally
                    // instead of spinning on a retry alarm.
                    None => {
                        let deadline = now_seconds()
                            + if record.state == job::STATE_EXACT_UPLOADING {
                                config.exact_uploading_deadline_seconds
                            } else {
                                config.exact_upload_required_deadline_seconds
                            };
                        if let LiveUpdate::Applied(_) = self
                            .update_record_if_live(|record| {
                                record.state_deadline_at = Some(deadline);
                            })
                            .await?
                        {
                            self.schedule_at(deadline).await?;
                        }
                    }
                }
                Ok(())
            }
            job::STATE_SOURCE_MATCHED | job::STATE_PROBING => self.step_probe(&config).await,
            job::STATE_AWAITING_CREDITS => self.step_reserve(record, &config).await,
            job::STATE_RESERVED => self.step_chunk(&config).await,
            job::STATE_CHUNKING => self.step_chunk(&config).await,
            job::STATE_TRANSCRIBING => self.step_transcribe_wave(record, &config).await,
            job::STATE_STITCHING => self.step_stitch(record, &config).await,
            job::STATE_DETECTING_ADS => self.step_detect_ads(record, &config).await,
            job::STATE_RESULT_READY | job::STATE_DELIVERED => {
                // Result TTL backstop: settled either way; content is removed.
                // These states are non-terminal, so the top deadline gate only
                // fires at genuine expiry; an early alarm here (at-least-once
                // redelivery, or the alarm() catch's 60 s retry after a
                // post-write error) must NOT destroy an unexpired, already
                // settled+published result — re-arm at the deadline instead
                // before returning.
                match record.state_deadline_at {
                    Some(deadline) if now_seconds() < deadline => {
                        self.schedule_at(deadline).await?;
                        Ok(())
                    }
                    _ => {
                        self.finish_terminal(
                            record,
                            job::STATE_FAILED,
                            types::ERROR_DEADLINE_EXPIRED,
                            Some("result expired unacknowledged".to_string()),
                        )
                        .await?;
                        Ok(())
                    }
                }
            }
            job::STATE_CANCELLING => {
                self.finish_terminal(record, job::STATE_CANCELLED, types::ERROR_CANCELLED, None)
                    .await?;
                Ok(())
            }
            _ => Ok(()),
        };
        outcome?;
        if let Some(retry_at) = settle_retry_at {
            self.arm_deferred_settle_retry(retry_at).await?;
        }
        Ok(())
    }

    /// Stranded-job repair (2026-08-19). Invariant: every non-terminal,
    /// non-cancelling record has an alarm armed (every transition site arms
    /// one inside its storage-gated stretch — the RTW-4 rule); a terminal
    /// record only while a credit release is pending (RTW-5). The one thing
    /// that used to break it was a hard kill of the alarm handler — the
    /// `probing` walk exceeding the CPU limit on a 164 MB source — which
    /// never reaches `alarm()`'s catch, so the platform's six retries burned
    /// out and the job sat live with no alarm, pinning the account's slot.
    ///
    /// Called from the two places that can see such a record: `/poll` and
    /// the sweeper's `/nudge`. Stranded ⇔ no alarm is set ∧ no alarm turn is
    /// in flight (the in-memory marker, ignored once older than the
    /// platform's 15-minute alarm wall) ∧ no alarm this instance armed is
    /// within `STRAND_ARM_GRACE_MILLIS` of its arm or its due time (a due
    /// alarm is consumed before its handler starts) ∧ the state is one the
    /// invariant covers. Then, alarm
    /// first, counter second — every storage op, so the stretch stays
    /// input-gated against `/cancel` and `/source`:
    /// - parked, result, and pending-release records are only re-armed
    ///   (`advance()` re-derives the deadline or retry idempotently; a lost
    ///   TTL alarm must never destroy a settled, charged result);
    /// - active work is re-armed once; the same state stranding again fails
    ///   the job with the internal code (reservation and limiter released,
    ///   prefixes deleted) so the app shows the failure card and on-device
    ///   fallback instead of an endless retry storm.
    ///
    /// Returns the record the caller should report.
    async fn repair_if_stranded(&self, record: JobRecord, config: &AppConfig) -> Result<JobRecord> {
        let Some(repair) = job::strand_repair(&record.state, record.credit_op_pending()) else {
            return Ok(record);
        };
        if self.state.storage().get_alarm().await?.is_some() {
            return Ok(record);
        }
        if let Some(started_at) = self.alarm_started_at.get() {
            if now_seconds().saturating_sub(started_at) < ALARM_MARKER_STALE_SECONDS {
                // A turn is running (its alarm was consumed at start); it
                // will arm the next one itself.
                return Ok(record);
            }
        }
        if let Some((armed_at, due_at)) = self.alarm_armed_at.get() {
            if job::alarm_dispatch_pending(now_millis(), armed_at, due_at, STRAND_ARM_GRACE_MILLIS)
            {
                // Armed or due moments ago: being dispatched, not stranded.
                return Ok(record);
            }
        }
        match repair {
            job::StrandRepair::Rearm => {
                self.schedule(Duration::from_secs(0)).await?;
                worker::console_log!(
                    "job {} stranded in {}; alarm re-armed",
                    record.job_id,
                    record.state
                );
                self.bump("stranded_job_rearmed", 1).await;
                Ok(record)
            }
            job::StrandRepair::RearmOnceThenFail if record.stranded_repairs == 0 => {
                // Alarm before the counter write: a reset between them leaves
                // an armed job that merely gets a second free repair.
                self.schedule(Duration::from_secs(0)).await?;
                let record = match self
                    .update_record_if_live(|record| {
                        record.stranded_repairs += 1;
                    })
                    .await?
                {
                    LiveUpdate::Applied(record)
                    | LiveUpdate::RefusedTerminal(record)
                    | LiveUpdate::RefusedCancelling(record) => record,
                    LiveUpdate::Missing => record,
                };
                worker::console_log!(
                    "job {} stranded in {}; alarm re-armed (repair 1)",
                    record.job_id,
                    record.state
                );
                self.bump("stranded_job_rearmed", 1).await;
                Ok(record)
            }
            job::StrandRepair::RearmOnceThenFail => {
                worker::console_error!(
                    "job {} stranded again in {} after {} repair(s); failing",
                    record.job_id,
                    record.state,
                    record.stranded_repairs
                );
                let record = self
                    .release_and_fail(record, config, types::ERROR_INTERNAL)
                    .await?;
                self.bump("stranded_job_failed", 1).await;
                Ok(record)
            }
        }
    }

    async fn step_staging(&self, record: JobRecord, config: &AppConfig) -> Result<()> {
        // A3: wake the media container as the job starts so its cold start
        // overlaps staging and the device-hash wait instead of serializing
        // after them. /wake returns without waiting for readiness; any
        // failure changes nothing (probe/chunk already retry cold starts).
        // With the native chunker on, most jobs never touch the container,
        // so don't wake it — fallback jobs pay a retryable cold start.
        if record.state == job::STATE_CREATED
            && !self.fake_media_enabled(config)
            && !config.native_chunker_enabled
        {
            self.media_wake().await;
        }
        let record = match self
            .update_record_if_live(|record| {
                record.state = job::STATE_STAGING_ORIGIN.to_string();
            })
            .await?
        {
            LiveUpdate::Applied(record) => record,
            LiveUpdate::RefusedTerminal(record) => {
                self.delete_job_prefixes(&record.job_id).await.ok();
                return Ok(());
            }
            LiveUpdate::RefusedCancelling(_) | LiveUpdate::Missing => return Ok(()),
        };
        self.sync_index(&record).await;

        let outcome = self.stage_origin(&record, config).await;
        match outcome {
            Ok((sha256, byte_count)) => {
                let updated = match self
                    .update_record_if_live(|record| {
                        record.server_sha256 = Some(sha256);
                        record.server_byte_count = Some(byte_count);
                        record.enclosure_url_ciphertext = None;
                        record.state = job::STATE_WAITING_FOR_DEVICE_SOURCE.to_string();
                        record.state_deadline_at =
                            Some(now_seconds() + config.waiting_for_device_source_deadline_seconds);
                    })
                    .await?
                {
                    LiveUpdate::Applied(updated) => updated,
                    LiveUpdate::RefusedTerminal(record) | LiveUpdate::RefusedCancelling(record) => {
                        // stage_origin just completed the raw multipart — the
                        // cancel's cleanup may already have swept the
                        // prefixes, so re-delete on both refusal flavors.
                        self.delete_job_prefixes(&record.job_id).await.ok();
                        return Ok(());
                    }
                    LiveUpdate::Missing => return Ok(()),
                };
                self.sync_index(&updated).await;
                // Fresh-read evaluation: `/source` may have advanced the
                // live record while `sync_index` held the gate open, so the
                // captured `updated` snapshot must not drive the comparison.
                self.step_evaluate_identities(config).await.map(|_| ())
            }
            Err(code) => {
                // The server couldn't stage the origin
                // (podtrac/mgln class, over-cap mid-stream, transport). The
                // device's exact copy is the deterministic fallback — never
                // the failure card. `code` is deliberately dropped; the
                // failure class is content-free telemetry only.
                worker::console_log!(
                    "job {} origin staging failed ({code}); requesting exact upload",
                    record.job_id
                );
                // `origin_staging_failed` splits this cause out of
                // `exact_upload_required` (which also counts mismatches and
                // policy-unsafe URLs). Counted only on the winning
                // transition, after its deadline alarm is armed, so the
                // telemetry changes nothing about the upload path.
                if let StateUpdate::Applied(_) = self
                    .enter_upload_path(config, job::STATE_STAGING_ORIGIN)
                    .await?
                {
                    self.bump("origin_staging_failed", 1).await;
                }
                Ok(())
            }
        }
    }

    /// Route the job onto the exact-device upload path:
    /// any partial server copy is already gone (staging aborts its multipart;
    /// the mismatch path deletes the raw object before calling this), the
    /// encrypted URL is cleared, and the job waits for the device's bytes
    /// under its own 12 h deadline. `expected_state` is the state the
    /// caller's routing decision observed: the reads and R2 delete below
    /// open the input gate, so the transition compare-and-sets against it
    /// instead of trusting the snapshot — a stale turn must never overwrite
    /// `exact_uploading` (or any later live state) back to
    /// `exact_upload_required`.
    async fn enter_upload_path(
        &self,
        config: &AppConfig,
        expected_state: &str,
    ) -> Result<StateUpdate> {
        let bucket = self.env.bucket(TRANSCRIPTION_BUCKET)?;
        if let Some(record) = self.read_record().await? {
            bucket.delete(&job::r2_raw_key(&record.job_id)).await.ok();
        }
        let deadline = now_seconds() + config.exact_upload_required_deadline_seconds;
        let updated = match self
            .update_record_if_state(expected_state, |record| {
                record.enclosure_url_ciphertext = None;
                record.state = job::STATE_EXACT_UPLOAD_REQUIRED.to_string();
                record.state_deadline_at = Some(deadline);
            })
            .await?
        {
            StateUpdate::Applied(updated) => updated,
            // The terminal path owns the record (a cancel raced the staging
            // or mismatch path that routed here): no schedule, no telemetry,
            // hand the caller the refusal as-is.
            StateUpdate::RefusedTerminal(record) => {
                self.delete_job_prefixes(&record.job_id).await.ok();
                return Ok(StateUpdate::RefusedTerminal(record));
            }
            refused => return Ok(refused),
        };
        // Alarm first, telemetry second: sync_index and bump are D1
        // subrequests, and a reset while parked on them would otherwise leave
        // this durable record with no alarm — the exact stranding RTW-4
        // closed on the create paths (schedule_at is a storage op, so the
        // record write and the alarm arm commit as one gated stretch).
        // The first repair reordered handle_create
        // but left this interior gap.
        self.schedule_at(deadline).await?;
        self.sync_index(&updated).await;
        self.bump("exact_upload_required", 1).await;
        Ok(StateUpdate::Applied(updated))
    }

    /// Identity evaluation shared by the alarm turn, the staging tail, and
    /// the inline `/source` path. It always evaluates a freshly read record
    /// — a caller's snapshot may predate an interleaved turn — and only
    /// `waiting_for_device_source` may transition through identity
    /// comparison: any later state is returned as an idempotent no-op, so a
    /// stale alarm turn or repeated `/source` can never regress the machine
    /// or double-count transition telemetry.
    ///
    /// Returns the record whose state the caller should report. On a match
    /// that is the captured `source_matched` record — the pinned `/source`
    /// response — never a re-read that the zero-delay probe alarm may
    /// already have advanced to `probing`.
    async fn step_evaluate_identities(&self, config: &AppConfig) -> Result<Option<JobRecord>> {
        let Some(record) = self.read_record().await? else {
            return Ok(None);
        };
        if record.state != job::STATE_WAITING_FOR_DEVICE_SOURCE {
            return Ok(Some(record));
        }
        // Same deadline admission as the alarm path's `advance()` gate: a
        // `/source` landing after the waiting deadline follows the
        // deadline-expired terminal path instead of matching and advancing
        // the job.
        if let Some(deadline) = record.state_deadline_at {
            if now_seconds() >= deadline {
                let record = self
                    .finish_terminal(
                        record,
                        job::STATE_CANCELLED,
                        types::ERROR_DEADLINE_EXPIRED,
                        None,
                    )
                    .await?;
                return Ok(Some(record));
            }
        }
        match job::compare_identities(
            record.device_identity.as_ref(),
            record.server_sha256.as_deref(),
            record.server_byte_count,
        ) {
            job::IdentityComparison::Waiting => {
                if let Some(deadline) = record.state_deadline_at {
                    self.schedule_at(deadline).await?;
                }
                Ok(Some(record))
            }
            job::IdentityComparison::Matched => {
                let updated = match self
                    .update_record_if_state(job::STATE_WAITING_FOR_DEVICE_SOURCE, |record| {
                        record.state = job::STATE_SOURCE_MATCHED.to_string();
                        record.state_deadline_at = None;
                    })
                    .await?
                {
                    StateUpdate::Applied(updated) => updated,
                    StateUpdate::RefusedTerminal(record) => {
                        self.delete_job_prefixes(&record.job_id).await.ok();
                        return Ok(Some(record));
                    }
                    StateUpdate::RefusedCancelling(record) | StateUpdate::RefusedStale(record) => {
                        return Ok(Some(record))
                    }
                    StateUpdate::Missing => return Ok(None),
                };
                // Alarm before the fallible D1 telemetry: `schedule` is a
                // storage op, so the state write and the zero-delay probe
                // alarm commit as one gated stretch, and a reset parked on
                // `sync_index`/`bump` can no longer leave `source_matched`
                // holding only the old waiting-state alarm — which may be
                // up to twelve hours away (the RTW-4 ordering class).
                self.schedule(Duration::from_secs(0)).await?;
                self.sync_index(&updated).await;
                self.bump("source_matched", 1).await;
                Ok(Some(updated))
            }
            job::IdentityComparison::Mismatched => {
                // DAI variant or stale device copy: delete the server copy
                // FIRST (parent rule), then request the device's exact bytes
                // instead of failing. Nothing is spent.
                //
                // The R2 delete and the upload-path entry are fallible, and
                // a landed 5xx from the inline `/source` path is not retried
                // by the app the way `alarm()` re-arms an alarm-turn error.
                // Arm a safety alarm first so a mid-flight failure retries
                // durably; success replaces it with the exact-upload
                // deadline alarm at `enter_upload_path`'s tail.
                self.schedule(Duration::from_secs(config.alarm_retry_seconds))
                    .await?;
                // Test-only failure injection (dev-lane FAKE_AI jobs whose
                // language_code carries `fake-source-mismatch-fail`): fail
                // exactly one evaluation here — after the safety alarm,
                // before the fallible R2/upload-path work it protects — so
                // the workerd suite can prove the inline mismatch error is
                // retried durably instead of waiting out the twelve-hour
                // deadline.
                if self.fake_ai_enabled(config)
                    && record
                        .language_code
                        .as_deref()
                        .is_some_and(|code| code.contains("fake-source-mismatch-fail"))
                {
                    let storage = self.state.storage();
                    let injected: Option<bool> =
                        storage.get(TEST_MISMATCH_FAIL_INJECTED_KEY).await?;
                    if injected.is_none() {
                        storage.put(TEST_MISMATCH_FAIL_INJECTED_KEY, true).await?;
                        return Err(worker::Error::RustError(
                            "injected mismatch-path failure (test hook)".to_string(),
                        ));
                    }
                }
                let bucket = self.env.bucket(TRANSCRIPTION_BUCKET)?;
                bucket.delete(&job::r2_raw_key(&record.job_id)).await?;
                match self
                    .enter_upload_path(config, job::STATE_WAITING_FOR_DEVICE_SOURCE)
                    .await?
                {
                    StateUpdate::Applied(updated) => {
                        // Counted only on the winning transition, so a
                        // repeated or concurrent report can't double-bump.
                        self.bump("source_mismatched", 1).await;
                        Ok(Some(updated))
                    }
                    StateUpdate::RefusedTerminal(record)
                    | StateUpdate::RefusedCancelling(record)
                    | StateUpdate::RefusedStale(record) => Ok(Some(record)),
                    StateUpdate::Missing => Ok(None),
                }
            }
        }
    }

    async fn step_probe(&self, config: &AppConfig) -> Result<()> {
        let updated = match self
            .update_record_if_live(|record| {
                record.state = job::STATE_PROBING.to_string();
            })
            .await?
        {
            LiveUpdate::Applied(updated) => updated,
            LiveUpdate::RefusedTerminal(record) => {
                self.delete_job_prefixes(&record.job_id).await.ok();
                return Ok(());
            }
            LiveUpdate::RefusedCancelling(_) | LiveUpdate::Missing => return Ok(()),
        };
        self.sync_index(&updated).await;

        let probe = self.run_media_probe(&updated, config).await;
        let (probe, native_plan) = match probe {
            Ok(probe) => probe,
            Err(failure) => return self.handle_media_failure(updated, config, failure).await,
        };
        let device = updated
            .device_identity
            .as_ref()
            .expect("matched implies device identity");
        if let Err(code) = media::validate_probe(
            &probe,
            &device.sha256,
            device.byte_count,
            config.max_canonical_duration_seconds,
            config.max_source_bytes,
        ) {
            // For an uploaded source, an identity mismatch means
            // the uploaded bytes are not the authenticated device report —
            // its own stable code, zero spend, prefix deleted.
            let code = if updated.upload_completed && code == types::ERROR_SOURCE_MISMATCH {
                self.bump("upload_identity_mismatched", 1).await;
                types::ERROR_UPLOAD_IDENTITY_MISMATCH
            } else {
                code
            };
            self.finish_terminal(updated, job::STATE_FAILED, code, None)
                .await?;
            return Ok(());
        }
        let Some(reserved_seconds) = job::reserved_seconds_for_duration(probe.duration_seconds)
        else {
            self.finish_terminal(
                updated,
                job::STATE_FAILED,
                types::ERROR_UNSUPPORTED_MEDIA_TYPE,
                None,
            )
            .await?;
            return Ok(());
        };

        let updated = match self
            .update_record_if_live(|record| {
                // Pin the identity recomputed by the media worker from the
                // same exact R2 object whose duration becomes canonical.
                record.canonical_source_sha256 = Some(probe.sha256.clone());
                record.canonical_source_byte_count = Some(probe.byte_count);
                record.canonical_duration_seconds = Some(probe.duration_seconds);
                record.reserved_seconds = Some(reserved_seconds);
                // Stored together with the identity it is bound to, so the
                // chunk step can never execute a plan for other bytes.
                record.native_plan = native_plan;
                record.media_attempts = 0;
            })
            .await?
        {
            LiveUpdate::Applied(updated) => updated,
            // The media probe's await left the gate open; a raced cancel
            // must not be followed by a reservation for a finished job.
            LiveUpdate::RefusedTerminal(record) => {
                self.delete_job_prefixes(&record.job_id).await.ok();
                return Ok(());
            }
            LiveUpdate::RefusedCancelling(_) | LiveUpdate::Missing => return Ok(()),
        };
        self.step_reserve(updated, config).await
    }

    async fn step_reserve(&self, record: JobRecord, config: &AppConfig) -> Result<()> {
        let Some(reserved_seconds) = record.reserved_seconds else {
            return Err(worker::Error::RustError(
                "reserve step without probe".to_string(),
            ));
        };
        let credit = match self.credit(config) {
            Ok(credit) => credit,
            // A seam that cannot even be constructed (binding missing) is a
            // failed call, not an alarm error: it enters the same bounded
            // budget (2026-09-04 review) — the `?` it replaced re-armed the
            // alarm forever with no counter and no state deadline.
            Err(error) => {
                return self
                    .fail_reserve_call(
                        config,
                        CreditError::Internal(format!("credit authority: {error}")),
                    )
                    .await;
            }
        };
        // Test hook (development lane, FAKE_AI only): `resfail=N` fails the
        // first N reserve calls on the internal shape so the workerd suite
        // can drive the audit-§27 budget through this arm.
        let injected_failure = self.fake_ai_enabled(config)
            && ai::parse_fake_hooks(record.language_code.as_deref())
                .reserve_fail_count
                .is_some_and(|count| record.credit_call_attempts < count);
        let reserved = if injected_failure {
            Err(CreditError::Internal(
                "injected reserve failure (resfail hook)".to_string(),
            ))
        } else {
            credit
                .reserve(
                    &record.account_id,
                    &record.job_id,
                    reserved_seconds,
                    now_seconds(),
                )
                .await
        };
        match reserved {
            Ok(_) => {
                let updated = match self
                    .update_record_if_live(|record| {
                        record.state = job::STATE_RESERVED.to_string();
                        record.state_deadline_at = None;
                    })
                    .await?
                {
                    LiveUpdate::Applied(updated) => updated,
                    LiveUpdate::RefusedTerminal(current) => {
                        // The cancel's release ran BEFORE this reservation
                        // landed — nothing else will release it (the
                        // charge-after-cancel half of RTW-1).
                        credit
                            .release(&record.account_id, &record.job_id, now_seconds())
                            .await
                            .ok();
                        self.delete_job_prefixes(&current.job_id).await.ok();
                        return Ok(());
                    }
                    LiveUpdate::RefusedCancelling(_) => {
                        credit
                            .release(&record.account_id, &record.job_id, now_seconds())
                            .await
                            .ok();
                        return Ok(());
                    }
                    LiveUpdate::Missing => return Ok(()),
                };
                self.sync_index(&updated).await;
                self.schedule(Duration::from_secs(0)).await
            }
            Err(CreditError::Insufficient) => {
                let updated = match self
                    .update_record_if_live(|record| {
                        if record.state != job::STATE_AWAITING_CREDITS {
                            record.state = job::STATE_AWAITING_CREDITS.to_string();
                            record.state_deadline_at =
                                Some(now_seconds() + config.awaiting_credits_deadline_seconds);
                        }
                    })
                    .await?
                {
                    LiveUpdate::Applied(updated) => updated,
                    LiveUpdate::RefusedTerminal(current) => {
                        self.delete_job_prefixes(&current.job_id).await.ok();
                        return Ok(());
                    }
                    LiveUpdate::RefusedCancelling(_) | LiveUpdate::Missing => return Ok(()),
                };
                self.sync_index(&updated).await;
                // Retry the reservation periodically, but never sleep past
                // the state deadline that ends the wait.
                let retry_at = now_seconds() + config.awaiting_credits_retry_seconds;
                let deadline = updated.state_deadline_at.unwrap_or(retry_at);
                self.schedule_at(retry_at.min(deadline)).await
            }
            Err(CreditError::SecondsMismatch) => {
                // PW-3: job ids are single-use, so a reserve replay carrying
                // different seconds is a defect signal. Fail the job loud on
                // the existing internal shape (constraint: no new error
                // surface reaches app clients) instead of retrying forever;
                // release_and_fail also frees the mismatched reservation.
                worker::console_error!(
                    "job {} reserve replay seconds mismatch; failing",
                    record.job_id
                );
                self.release_and_fail(record, config, types::ERROR_INTERNAL)
                    .await?;
                Ok(())
            }
            // Transport/internal failures (and a genuinely missing
            // reservation) retry under the bounded budget: from `probing`
            // every retry re-walks the native probe, so the budget is what
            // keeps a broken seam from re-probing forever (audit §27).
            Err(error) => self.fail_reserve_call(config, error).await,
        }
    }

    /// A reserve/settle call failed on a retryable shape: count it on the
    /// record (audit §27). `Retry` lets the alarm retry (`Err` → `alarm()`
    /// re-arms at `alarm_retry_seconds`); `Exhausted` means this failure
    /// spent the budget and the caller decides — a reserve fails the job
    /// (`fail_reserve_call`), a settle is deferred (`step_stitch`).
    async fn count_credit_call_failure(
        &self,
        call: &'static str,
        error: &CreditError,
    ) -> Result<CreditCallBudget> {
        let updated = match self
            .update_record_if_live(|record| {
                record.credit_call_attempts += 1;
            })
            .await?
        {
            LiveUpdate::Applied(updated) => updated,
            LiveUpdate::RefusedTerminal(current) => {
                // The terminal path owns the record; sweep anything the
                // parked step re-created.
                self.delete_job_prefixes(&current.job_id).await.ok();
                return Ok(CreditCallBudget::Parked);
            }
            LiveUpdate::RefusedCancelling(_) | LiveUpdate::Missing => {
                return Ok(CreditCallBudget::Parked);
            }
        };
        if !job::credit_call_exhausted(updated.credit_call_attempts) {
            return Ok(CreditCallBudget::Retry(worker::Error::RustError(format!(
                "credit {call} failed (attempt {}): {error:?}",
                updated.credit_call_attempts
            ))));
        }
        // Content-free: job id, call, and the credit error shape only.
        worker::console_error!(
            "job {} credit {call} failed {} times; budget spent: {error:?}",
            updated.job_id,
            updated.credit_call_attempts
        );
        Ok(CreditCallBudget::Exhausted(Box::new(updated)))
    }

    /// A reserve call failed (or its authority could not be constructed):
    /// retry under the budget, then fail the job on the internal code so
    /// the app falls back on-device — nothing was charged, and
    /// `release_and_fail` frees a reservation that did land unseen.
    /// `credit_reserve_abandoned` is the operator signal.
    async fn fail_reserve_call(&self, config: &AppConfig, error: CreditError) -> Result<()> {
        match self.count_credit_call_failure("reserve", &error).await? {
            CreditCallBudget::Retry(error) => Err(error),
            CreditCallBudget::Parked => Ok(()),
            CreditCallBudget::Exhausted(updated) => {
                self.bump("credit_reserve_abandoned", 1).await;
                self.release_and_fail(*updated, config, types::ERROR_INTERNAL)
                    .await?;
                Ok(())
            }
        }
    }

    async fn step_chunk(&self, config: &AppConfig) -> Result<()> {
        let record = self
            .update_record(|record| {
                record.state = job::STATE_CHUNKING.to_string();
                if record.chunk_work.is_empty() {
                    if let Some(total) = record
                        .canonical_duration_seconds
                        .and_then(eta::expected_chunk_count)
                    {
                        record.chunk_work = job::init_chunk_work(total, record.next_chunk_index);
                    }
                }
            })
            .await?
            .expect("record exists");
        self.sync_index(&record).await;

        // A current native plan whose chunks all carry stored hashes already
        // IS the manifest: chunking becomes metadata-only, no chunk object is
        // ever written, and the proven wave driver serves every AI call from
        // span reads of the source. Anything else — container jobs, rejected
        // or sha-less plans — runs the container path.
        let overlap = if let Some(response) = self.native_manifest_preempt(&record).await {
            OverlapReport {
                media: Ok(response),
                fatal: None,
                defer_seconds: None,
            }
        } else {
            // Transcribe chunks while the container is
            // still writing the rest of them. Concurrency 1 keeps the strict
            // pass-0 chunk-then-transcribe walk — the rollback story.
            let concurrency = self.chunk_concurrency(&record, config);
            let no_overlap = self.fake_ai_enabled(config)
                && ai::parse_fake_hooks(record.language_code.as_deref()).no_overlap;
            if concurrency > 1 && !no_overlap {
                self.run_chunk_overlap(&record, config, concurrency).await?
            } else {
                OverlapReport {
                    media: self.run_media_chunk(&record, config).await,
                    fatal: None,
                    defer_seconds: None,
                }
            }
        };

        // A fatal chunk outcome ends the job regardless of how chunking
        // finished; the media call has already completed (the overlap driver
        // always awaits it), so cleanup cannot race container writes.
        if let Some(code) = overlap.fatal {
            worker::console_error!(
                "overlap driver latched fatal: job {} code {}",
                record.job_id,
                code
            );
            self.release_and_fail(record, config, code).await?;
            return Ok(());
        }
        let chunk_response = match overlap.media {
            Ok(response) => response,
            Err(failure) => return self.handle_media_failure(record, config, failure).await,
        };
        let canonical = record.canonical_duration_seconds.unwrap_or_default();
        if let Err(rejection) = media::validate_chunks(
            &chunk_response.chunks,
            job::MAX_CHUNK_RAW_BYTES,
            canonical,
            job::CHUNK_SECONDS,
            job::STEP_SECONDS,
        ) {
            worker::console_error!(
                "chunk manifest rejected: job {} {} ({} chunks, canonical {:.3})",
                record.job_id,
                rejection,
                chunk_response.chunks.len(),
                canonical
            );
            self.release_and_fail(record, config, rejection.code())
                .await?;
            return Ok(());
        }
        let Some(validated_chunks) = chunk_response
            .chunks
            .iter()
            .map(|chunk| {
                media::valid_chunk_interval(chunk, canonical).map(
                    |(valid_start_seconds, valid_end_seconds)| job::ChunkRef {
                        index: chunk.index,
                        key: chunk.key.clone(),
                        requested_start_seconds: chunk.requested_start_seconds,
                        actual_duration_seconds: chunk.actual_duration_seconds,
                        valid_start_seconds,
                        valid_end_seconds,
                        byte_count: chunk.byte_count,
                        sha256: chunk.sha256.clone(),
                    },
                )
            })
            .collect::<Option<Vec<_>>>()
        else {
            worker::console_error!(
                "validated chunk interval reconstruction failed: job {}",
                record.job_id
            );
            self.release_and_fail(record, config, types::ERROR_INTERNAL)
                .await?;
            return Ok(());
        };

        // Merge the manifest without resurrecting a job a route handler
        // ended mid-chunking: cancel runs its cleanup inline, and blindly
        // setting TRANSCRIBING here would revive a cancelled job.
        let merged = self
            .update_record(|record| {
                if job::is_terminal(&record.state) || record.state == job::STATE_CANCELLING {
                    return;
                }
                record.chunks = validated_chunks;
                record.chunk_manifest_sha256 = Some(chunk_response.manifest_sha256.clone());
                record.chunk_audio_profile = chunk_response.chunk_audio_profile.clone();
                // Preserve overlap outcomes; entries the driver never
                // touched start fresh.
                let mut chunk_work = job::init_chunk_work(chunk_response.chunks.len() as u32, 0);
                for existing in &record.chunk_work {
                    if let Some(slot) = chunk_work.get_mut(existing.index as usize) {
                        *slot = existing.clone();
                    }
                }
                record.chunk_work = chunk_work;
                record.next_chunk_index = record
                    .chunk_work
                    .iter()
                    .filter(|work| work.completed)
                    .count() as u32;
                record.current_chunk_attempts = 0;
                record.media_attempts = 0;
                record.state = job::STATE_TRANSCRIBING.to_string();
            })
            .await?
            .expect("record exists");
        if job::is_terminal(&merged.state) {
            // Cancel finished the job mid-chunking; re-delete anything the
            // container wrote after that cleanup (idempotent).
            self.delete_job_prefixes(&merged.job_id).await.ok();
            return Ok(());
        }
        if merged.state == job::STATE_CANCELLING {
            return Ok(());
        }
        self.sync_index(&merged).await;
        self.schedule(Duration::from_secs(overlap.defer_seconds.unwrap_or(0)))
            .await
    }

    /// Lever 2 driver: discover chunks in R2 as the container writes them
    /// and give each at most ONE AI attempt while chunking runs; retries,
    /// busy pacing, and transport backoff all defer to the proven wave
    /// driver after the manifest merge. The media future is always awaited
    /// to completion so terminal cleanup never races container writes.
    async fn run_chunk_overlap(
        &self,
        record: &JobRecord,
        config: &AppConfig,
        concurrency: u32,
    ) -> Result<OverlapReport> {
        use std::cell::RefCell;
        use std::collections::{BTreeMap, BTreeSet, VecDeque};

        let canonical = record.canonical_duration_seconds.unwrap_or_default();
        let expected_chunks = ((canonical / job::STEP_SECONDS).ceil() as u32).max(1);
        let ceiling = job::retry_audio_ceiling_seconds(canonical, expected_chunks);
        let chunk_prefix = job::r2_chunk_prefix(&record.job_id);

        let media_slot: RefCell<
            Option<std::result::Result<MediaChunkResponse, media::MediaCallFailure>>,
        > = RefCell::new(None);
        let media_task = async {
            let result = self.run_media_chunk(record, config).await;
            *media_slot.borrow_mut() = Some(result);
        };

        let driver = async {
            // Seed from prior state so an alarm retry after an eviction
            // never re-spends a chunk that already has a durable response.
            let mut completed: BTreeSet<u32> = self
                .list_indices(&job::r2_response_prefix(&record.job_id), ".json")
                .await
                .unwrap_or_default();
            let mut prior_attempts: BTreeMap<u32, u32> = BTreeMap::new();
            let mut excluded: BTreeSet<u32> = completed.clone();
            for work in &record.chunk_work {
                if work.completed {
                    completed.insert(work.index);
                    excluded.insert(work.index);
                }
                if work.failed_attempts > 0 {
                    prior_attempts.insert(work.index, work.failed_attempts);
                    excluded.insert(work.index);
                }
            }
            let mut discovered: BTreeSet<u32> = completed.clone();
            let mut budgeted = record.requested_audio_seconds;
            let mut in_flight_count: u32 = 0;
            let mut in_flight = futures_util::stream::FuturesUnordered::new();
            let mut yielded = VecDeque::new();
            let mut fatal: Option<&'static str> = None;
            let mut defer_seconds: Option<u64> = None;
            let mut halted = false;

            loop {
                let media_done = media_slot.borrow().is_some();
                if !halted {
                    // A route handler may have ended the job mid-overlap.
                    if let Ok(Some(current)) =
                        await_polling_set(self.read_record(), &mut in_flight, &mut yielded).await
                    {
                        if job::is_terminal(&current.state)
                            || current.state == job::STATE_CANCELLING
                        {
                            halted = true;
                        }
                    }
                }
                if !halted && fatal.is_none() {
                    if media_done {
                        if let Some(Ok(response)) = media_slot.borrow().as_ref() {
                            discovered.extend(response.chunks.iter().map(|chunk| chunk.index));
                        }
                    } else if let Ok(listed) = await_polling_set(
                        self.list_indices(&chunk_prefix, ".mp3"),
                        &mut in_flight,
                        &mut yielded,
                    )
                    .await
                    {
                        discovered.extend(listed);
                    }
                    // A wave is admitted once, before any of its AI calls.
                    // Wait for all siblings before filling the next wave so
                    // one limiter decision corresponds to one durable wave.
                    if in_flight_count == 0 {
                        let indexes = job::select_overlap(
                            &discovered,
                            &excluded,
                            concurrency,
                            budgeted,
                            ceiling,
                        );
                        if !indexes.is_empty() {
                            let current =
                                self.read_record().await?.unwrap_or_else(|| record.clone());
                            let wave_seconds = job::CHUNK_SECONDS * f64::from(indexes.len() as u32);
                            match self.limiter_admit(&current, wave_seconds, config).await {
                                Ok(LimiterOutcome::Admitted) => {
                                    self.clear_queue_state(&current).await?;
                                    for index in indexes {
                                        excluded.insert(index);
                                        budgeted += job::CHUNK_SECONDS;
                                        in_flight_count += 1;
                                        // Actual duration and hashes arrive
                                        // with the manifest; requested
                                        // duration is conservative here.
                                        let chunk = job::ChunkRef {
                                            index,
                                            key: format!("{chunk_prefix}{index}.mp3"),
                                            requested_start_seconds: index as f64
                                                * job::STEP_SECONDS,
                                            actual_duration_seconds: job::CHUNK_SECONDS,
                                            valid_start_seconds: index as f64 * job::STEP_SECONDS,
                                            valid_end_seconds: ((index as f64 * job::STEP_SECONDS)
                                                + job::CHUNK_SECONDS)
                                                .min(
                                                    record
                                                        .canonical_duration_seconds
                                                        .unwrap_or_default(),
                                                ),
                                            byte_count: 0,
                                            sha256: String::new(),
                                        };
                                        let attempts =
                                            prior_attempts.get(&index).copied().unwrap_or(0);
                                        in_flight
                                            .push(self.run_chunk(record, config, chunk, attempts));
                                    }
                                }
                                Ok(LimiterOutcome::Busy {
                                    queue_position,
                                    wait_seconds,
                                }) => {
                                    self.record_queue_denial(queue_position, wait_seconds)
                                        .await?;
                                    defer_seconds = Some(BUSY_RETRY_SECONDS);
                                    halted = true;
                                }
                                Ok(LimiterOutcome::SpendCapped) => {
                                    fatal = Some(types::ERROR_RATE_LIMITED);
                                    halted = true;
                                }
                                Err(error) => {
                                    worker::console_error!(
                                        "limiter admit transport error: {error:?}"
                                    );
                                    defer_seconds = Some(60);
                                    halted = true;
                                }
                            }
                        }
                    }
                }

                if in_flight_count == 0 && media_done {
                    break;
                }
                if in_flight_count > 0 {
                    // Progress the AI calls, but wake at least every 750 ms
                    // so freshly written chunks are discovered promptly.
                    let outcome = match yielded.pop_front() {
                        Some(outcome) => Some(outcome),
                        None => {
                            let completion = in_flight.select_next_some();
                            let tick = worker::Delay::from(Duration::from_millis(750));
                            futures_util::pin_mut!(completion, tick);
                            match futures_util::future::select(completion, tick).await {
                                futures_util::future::Either::Left((outcome, _)) => Some(outcome),
                                futures_util::future::Either::Right(_) => None,
                            }
                        }
                    };
                    if let Some(outcome) = outcome {
                        in_flight_count -= 1;
                        await_polling_set(
                            self.apply_overlap_outcome(outcome, config, &mut completed, &mut fatal),
                            &mut in_flight,
                            &mut yielded,
                        )
                        .await?;
                    }
                } else {
                    worker::Delay::from(Duration::from_millis(750)).await;
                }
            }
            worker::console_log!(
                "overlap driver done: job {} completed {} discovered {} halted {}",
                record.job_id,
                completed.len(),
                discovered.len(),
                halted
            );
            Ok::<(Option<&'static str>, Option<u64>), worker::Error>((fatal, defer_seconds))
        };

        let ((), driver_result) = futures_util::join!(media_task, driver);
        let (fatal, defer_seconds) = driver_result?;
        let media = media_slot
            .into_inner()
            .expect("media task stores its result before completing");
        Ok(OverlapReport {
            media,
            fatal,
            defer_seconds,
        })
    }

    /// Per-completion bookkeeping for the overlap driver: successes and AI
    /// failures persist immediately (decode rejections spend no audio budget;
    /// other attempts use the requested-duration estimate). Transport/missing
    /// outcomes leave the chunk pending for the wave driver.
    async fn apply_overlap_outcome(
        &self,
        outcome: ChunkOutcome,
        config: &AppConfig,
        completed: &mut std::collections::BTreeSet<u32>,
        fatal: &mut Option<&'static str>,
    ) -> Result<()> {
        match outcome.result {
            ChunkCallResult::Success | ChunkCallResult::AlreadyTranscribed => {
                let ran_ai = matches!(outcome.result, ChunkCallResult::Success);
                completed.insert(outcome.index);
                self.update_record(|record| {
                    if ran_ai {
                        record.requested_audio_seconds += outcome.attempt_seconds;
                    }
                    upsert_chunk_work(record, outcome.index, |work| {
                        work.completed = true;
                        work.retry_not_before = None;
                        if ran_ai {
                            work.ai_started_at.get_or_insert(outcome.ai_started_at);
                            work.ai_ended_at = Some(outcome.ai_ended_at);
                        }
                    });
                    record.next_chunk_index = record
                        .chunk_work
                        .iter()
                        .filter(|work| work.completed)
                        .count() as u32;
                })
                .await?;
            }
            ChunkCallResult::AiError { sanitized, class } => {
                let backoff = 5 + (Date::now().as_millis() % 3_000) / 1_000;
                let retry_at = now_seconds() + backoff as i64;
                let mut class_attempts = 0;
                let spends_retry_budget = class.counts_toward_retry_ceiling();
                let unbilled = ai::names_unbilled_code(&sanitized);
                let job_id = self
                    .update_record(|record| {
                        if spends_retry_budget {
                            record.requested_audio_seconds += outcome.attempt_seconds;
                        }
                        record.error_message = Some(sanitized);
                        upsert_chunk_work(record, outcome.index, |work| {
                            class_attempts = work.record_ai_failure(class);
                            work.carry_spend(unbilled, outcome.ai_started_at);
                            work.ai_started_at.get_or_insert(outcome.ai_started_at);
                            work.retry_not_before = Some(retry_at);
                        });
                    })
                    .await?
                    .map(|record| record.job_id)
                    .unwrap_or_default();
                if chunk_attempts_exhausted(class, class_attempts, config) {
                    worker::console_error!(
                        "chunk attempts exhausted: job {job_id} chunk {} class {class:?} class_failed_attempts {class_attempts}",
                        outcome.index
                    );
                    *fatal = Some(types::ERROR_TRANSCRIPTION_FAILED);
                }
            }
            // Transport hiccups and read races stay pending; the wave driver
            // applies its usual pacing after the manifest merge.
            ChunkCallResult::TransportError | ChunkCallResult::MissingChunkObject => {}
        }
        Ok(())
    }

    async fn list_indices(
        &self,
        prefix: &str,
        suffix: &str,
    ) -> Result<std::collections::BTreeSet<u32>> {
        let bucket = self.env.bucket(TRANSCRIPTION_BUCKET)?;
        let listing = bucket.list().prefix(prefix.to_string()).execute().await?;
        Ok(listing
            .objects()
            .iter()
            .filter_map(|object| {
                object
                    .key()
                    .strip_prefix(prefix)?
                    .strip_suffix(suffix)?
                    .parse()
                    .ok()
            })
            .collect())
    }

    /// Bounded chunk fan-out: one alarm turn runs one wave of
    /// up to `CHUNK_AI_CONCURRENCY` chunk futures joined together, persisting
    /// each completion as it lands. `CHUNK_AI_CONCURRENCY=1` reproduces the
    /// pass-0 sequential walk. Record mutations share a storage-only mutex
    /// with repair reservations and route handlers.
    async fn step_transcribe_wave(&self, record: JobRecord, config: &AppConfig) -> Result<()> {
        if record.state == job::STATE_CANCELLING || job::is_terminal(&record.state) {
            return Ok(());
        }
        // Initialize per-chunk work state; an in-flight pass-0 record (only
        // next_chunk_index) migrates to the same walk position.
        let record = if record.chunk_work.len() != record.chunks.len() {
            self.update_record(|record| {
                record.chunk_work =
                    job::init_chunk_work(record.chunks.len() as u32, record.next_chunk_index);
            })
            .await?
            .expect("record exists")
        } else {
            record
        };

        let canonical = record.canonical_duration_seconds.unwrap_or_default();
        let ceiling = job::retry_audio_ceiling_seconds(canonical, record.chunks.len() as u32);
        let durations: Vec<f64> = record
            .chunks
            .iter()
            .map(|chunk| chunk.actual_duration_seconds)
            .collect();
        let concurrency = self.chunk_concurrency(&record, config);

        let indexes = match job::select_wave(
            &record.chunk_work,
            &durations,
            concurrency,
            record.requested_audio_seconds,
            ceiling,
            now_seconds(),
        ) {
            job::WaveSelection::Complete => {
                return self.transition_to_stitching().await;
            }
            job::WaveSelection::WaitUntil(at) => return self.schedule_at(at).await,
            job::WaveSelection::ExceedsRetryCeiling => {
                // Retry-audio ceiling: service spend cap, never a customer
                // charge (same rule and error as the pass-0 walk).
                worker::console_error!(
                    "retry-audio ceiling reached: job {} requested {:.0} s ceiling {:.0} s",
                    record.job_id,
                    record.requested_audio_seconds,
                    ceiling
                );
                self.release_and_fail(record, config, types::ERROR_TRANSCRIPTION_FAILED)
                    .await?;
                return Ok(());
            }
            job::WaveSelection::Issue(indexes) => indexes,
        };

        let now = now_seconds();
        let wave_seconds = indexes
            .iter()
            .filter(|&&index| {
                !record
                    .chunk_work
                    .get(index as usize)
                    .is_some_and(|work| work.spend_carried_on(now))
            })
            .filter_map(|&index| record.chunks.get(index as usize))
            .map(|chunk| chunk.actual_duration_seconds)
            .sum();
        match self.limiter_admit(&record, wave_seconds, config).await {
            Ok(LimiterOutcome::Admitted) => self.clear_queue_state(&record).await?,
            Ok(LimiterOutcome::Busy {
                queue_position,
                wait_seconds,
            }) => {
                self.record_queue_denial(queue_position, wait_seconds)
                    .await?;
                return self.schedule(Duration::from_secs(BUSY_RETRY_SECONDS)).await;
            }
            Ok(LimiterOutcome::SpendCapped) => {
                self.release_and_fail(record, config, types::ERROR_RATE_LIMITED)
                    .await?;
                return Ok(());
            }
            Err(error) => {
                worker::console_error!("limiter admit transport error: {error:?}");
                return self.schedule(Duration::from_secs(60)).await;
            }
        }

        // The carry is cleared before any call starts:
        //   attempt 1 admitted and charged; fails 3043   -> carry set, today
        //   attempt 2 admitted without charge            -> carry cleared, then the call
        //   attempt 2 fails 3043                         -> carry set again
        //   attempt 2 ends any other way                 -> no carry; attempt 3 is charged
        if indexes.iter().any(|&index| {
            record
                .chunk_work
                .get(index as usize)
                .is_some_and(|work| work.spend_carried_day.is_some())
        }) {
            self.update_record(|record| {
                for work in &mut record.chunk_work {
                    if indexes.contains(&work.index) {
                        work.spend_carried_day = None;
                    }
                }
            })
            .await?;
        }

        let mut in_flight: futures_util::stream::FuturesUnordered<_> = indexes
            .iter()
            .map(|&index| {
                let chunk = record.chunks[index as usize].clone();
                let prior_failed_attempts = record.chunk_work[index as usize].failed_attempts;
                self.run_chunk(&record, config, chunk, prior_failed_attempts)
            })
            .collect();
        let mut yielded = std::collections::VecDeque::new();

        // A fatal outcome stops new waves, but in-flight siblings
        // are always awaited — their spend is counted, then discarded.
        let mut fatal: Option<&'static str> = None;
        let mut saw_transport_error = false;
        loop {
            let outcome = match yielded.pop_front() {
                Some(outcome) => outcome,
                None => match in_flight.next().await {
                    Some(outcome) => outcome,
                    None => break,
                },
            };
            match outcome.result {
                ChunkCallResult::Success | ChunkCallResult::AlreadyTranscribed => {
                    let ran_ai = matches!(outcome.result, ChunkCallResult::Success);
                    let write = self.update_record(|record| {
                        if ran_ai {
                            record.requested_audio_seconds += outcome.attempt_seconds;
                        }
                        if let Some(work) = record
                            .chunk_work
                            .iter_mut()
                            .find(|work| work.index == outcome.index)
                        {
                            work.completed = true;
                            work.retry_not_before = None;
                            if ran_ai {
                                work.ai_started_at.get_or_insert(outcome.ai_started_at);
                                work.ai_ended_at = Some(outcome.ai_ended_at);
                            }
                        }
                        // Legacy mirror: chunks_completed stays monotonic and
                        // order-independent as a pure count.
                        record.next_chunk_index = record
                            .chunk_work
                            .iter()
                            .filter(|work| work.completed)
                            .count() as u32;
                    });
                    await_polling_set(write, &mut in_flight, &mut yielded).await?;
                }
                ChunkCallResult::MissingChunkObject => fatal = Some(types::ERROR_INTERNAL),
                ChunkCallResult::TransportError => saw_transport_error = true,
                ChunkCallResult::AiError { sanitized, class } => {
                    // Jittered per-chunk retry backoff, same shape as the sequential path.
                    let backoff = 5 + (Date::now().as_millis() % 3_000) / 1_000;
                    let retry_at = now_seconds() + backoff as i64;
                    let mut class_attempts = 0;
                    let spends_retry_budget = class.counts_toward_retry_ceiling();
                    let unbilled = ai::names_unbilled_code(&sanitized);
                    let write = self.update_record(|record| {
                        if spends_retry_budget {
                            record.requested_audio_seconds += outcome.attempt_seconds;
                        }
                        record.error_message = Some(sanitized);
                        if let Some(work) = record
                            .chunk_work
                            .iter_mut()
                            .find(|work| work.index == outcome.index)
                        {
                            class_attempts = work.record_ai_failure(class);
                            work.carry_spend(unbilled, outcome.ai_started_at);
                            work.ai_started_at.get_or_insert(outcome.ai_started_at);
                            work.retry_not_before = Some(retry_at);
                        }
                    });
                    await_polling_set(write, &mut in_flight, &mut yielded).await?;
                    if chunk_attempts_exhausted(class, class_attempts, config) {
                        worker::console_error!(
                            "chunk attempts exhausted: job {} chunk {} class {class:?} class_failed_attempts {class_attempts}",
                            record.job_id,
                            outcome.index
                        );
                        fatal = Some(types::ERROR_TRANSCRIPTION_FAILED);
                    }
                }
            }
        }

        // A route handler may have ended the job mid-wave (cancel runs its
        // cleanup inline); re-read before deciding what happens next.
        let Some(current) = self.read_record().await? else {
            return Ok(());
        };
        if job::is_terminal(&current.state) {
            // Terminal cleanup already ran; delete anything the in-flight
            // completions re-created after it (idempotent).
            self.delete_job_prefixes(&current.job_id).await.ok();
            return Ok(());
        }
        if current.state == job::STATE_CANCELLING {
            return Ok(());
        }
        if let Some(code) = fatal {
            self.release_and_fail(current, config, code).await?;
            return Ok(());
        }
        if current.chunk_work.iter().all(|work| work.completed) {
            return self.transition_to_stitching().await;
        }
        if saw_transport_error {
            // Infrastructure hiccup (limiter/R2 transport): pass-0 alarms
            // retried these at 60 s; keep that pacing.
            return self.schedule(Duration::from_secs(60)).await;
        }
        // Remaining chunks are backing off or awaiting the next wave; the
        // next turn's select_wave computes the exact delay.
        self.schedule(Duration::from_secs(0)).await
    }

    async fn transition_to_stitching(&self) -> Result<()> {
        let updated = self
            .update_record(|record| {
                record.state = job::STATE_STITCHING.to_string();
            })
            .await?
            .expect("record exists");
        self.sync_index(&updated).await;
        self.schedule(Duration::from_secs(0)).await
    }

    /// Configured AI wave ceiling before any geometry clamp: the FAKE_AI
    /// per-job override (workerd A/B proof), else `CHUNK_AI_CONCURRENCY`.
    /// ETA call sites take this raw ceiling and apply `chunk_ai_concurrency`
    /// once with their own provisional-or-exact geometry; only the driver
    /// path below clamps with planned geometry. Never feed a pre-clamped
    /// value into `eta::` — that double-clamps and understates width.
    fn configured_ai_concurrency(&self, record: &JobRecord, config: &AppConfig) -> u32 {
        if self.fake_ai_enabled(config) {
            if let Some(concurrency) =
                ai::parse_fake_hooks(record.language_code.as_deref()).concurrency_override
            {
                return concurrency.clamp(1, 8);
            }
        }
        config.chunk_ai_concurrency
    }

    /// Wave width the real driver runs. Chunks are only as large as the
    /// source's bitrate makes them, and a wave holds every chunk it runs:
    /// bound the product, not the count.
    fn chunk_concurrency(&self, record: &JobRecord, config: &AppConfig) -> u32 {
        job::chunk_ai_concurrency(
            record.planned_max_chunk_bytes(),
            self.configured_ai_concurrency(record, config),
        )
    }

    /// One chunk's read → AI → persist sequence. Optional inference reserves
    /// its allowance through the shared durable record before each call. Internal
    /// transport errors map to `TransportError` so sibling chunks survive.
    async fn run_chunk(
        &self,
        record: &JobRecord,
        config: &AppConfig,
        chunk: job::ChunkRef,
        prior_failed_attempts: u32,
    ) -> ChunkOutcome {
        let mut outcome = ChunkOutcome {
            index: chunk.index,
            attempt_seconds: chunk.actual_duration_seconds,
            ai_started_at: 0,
            ai_ended_at: 0,
            result: ChunkCallResult::TransportError,
        };

        // A current plan carrying this chunk's stored hash serves the AI call
        // straight from ranged reads of the source — the chunk object was
        // never materialized. `None` (container job, or a sha-less plan from
        // an older deploy whose chunk objects are real) keeps the
        // chunk-object path exactly as it was, per-chunk delete included.
        let span_plan = record.native_plan.as_ref().and_then(|plan| {
            self.native_plan_is_current(record, plan).ok()?;
            let chunk_plan = plan.chunks.get(chunk.index as usize)?;
            chunk_plan.sha256.as_ref()?;
            Some((plan, chunk_plan))
        });
        let spans_served = span_plan.is_some();

        // A primary response is durable before optional work starts. Re-entry
        // recovers that response even if the audio deletion/record write was
        // lost, and never starts the same repair work again.
        match self
            .read_chunk_audio(&job::r2_response_key(&record.job_id, chunk.index))
            .await
        {
            Ok(Some(_)) => {
                if !spans_served {
                    if let Ok(bucket) = self.env.bucket(TRANSCRIPTION_BUCKET) {
                        bucket.delete(&chunk.key).await.ok();
                    }
                }
                outcome.result = ChunkCallResult::AlreadyTranscribed;
                return outcome;
            }
            Ok(None) => {}
            Err(_) => return outcome,
        }

        let audio = if let Some((plan, chunk_plan)) = span_plan {
            match self
                .read_span_chunk_audio(record, plan, chunk_plan, chunk.index)
                .await
            {
                Ok(audio) => audio,
                Err(result) => {
                    outcome.result = result;
                    return outcome;
                }
            }
        } else {
            match self.read_chunk_audio(&chunk.key).await {
                Ok(Some(audio)) => audio,
                Ok(None) => {
                    // A missing chunk with a durable response means a previous
                    // turn already transcribed it (and deleted the audio) but
                    // its record write was lost — e.g. a DO reset mid-turn with
                    // side effects still landing. The AI output is what stitch
                    // needs; self-heal instead of failing the job.
                    let response_key = job::r2_response_key(&record.job_id, chunk.index);
                    match self.read_chunk_audio(&response_key).await {
                        Ok(Some(_)) => {
                            worker::console_log!(
                                "chunk audio gone but response durable; self-healing: job {} index {}",
                                record.job_id,
                                chunk.index
                            );
                            outcome.result = ChunkCallResult::AlreadyTranscribed;
                        }
                        Ok(None) => {
                            worker::console_error!(
                                "chunk object missing at read: job {} index {}",
                                record.job_id,
                                chunk.index
                            );
                            outcome.result = ChunkCallResult::MissingChunkObject;
                        }
                        Err(error) => {
                            worker::console_error!("response probe transport error: {error:?}");
                        }
                    }
                    return outcome;
                }
                Err(error) => {
                    worker::console_error!("chunk read transport error: {error:?}");
                    return outcome;
                }
            }
        };

        self.bump("ai_attempts", 1).await;
        outcome.ai_started_at = now_seconds();
        let ai_result = self
            .run_ai(record, config, &audio, chunk.index, prior_failed_attempts)
            .await;
        outcome.ai_ended_at = now_seconds();

        match ai_result {
            Ok(response_json) => {
                let persisted: Result<()> = async {
                    let bucket = self.env.bucket(TRANSCRIPTION_BUCKET)?;
                    let response_key = job::r2_response_key(&record.job_id, chunk.index);
                    // Preserve useful paid work before optional calls. On
                    // reset AlreadyTranscribed recovers this exact response.
                    bucket
                        .put(&response_key, response_json.clone())
                        .execute()
                        .await?;
                    let repaired = race_deadline(
                        self.repair_response_gaps(
                            record,
                            config,
                            &audio,
                            &chunk,
                            response_json.clone(),
                        ),
                        self.repair_deadline(record, chunk.index),
                    )
                    .await
                    .unwrap_or_else(|| response_json.clone());
                    if repaired != response_json {
                        // An overwrite failure retains the primary. The
                        // attempt ledger already accounts for issued work.
                        // A hooked fake failure skips the overwrite.
                        let write_failed = self.fake_repair_write_failure(record, config).await?
                            || bucket.put(&response_key, repaired).execute().await.is_err();
                        if write_failed {
                            self.bump("gap_repair_persist_errors", 1).await;
                        }
                    }
                    if !spans_served {
                        bucket.delete(&chunk.key).await?;
                    }
                    Ok(())
                }
                .await;
                match persisted {
                    Ok(()) => outcome.result = ChunkCallResult::Success,
                    Err(error) => {
                        worker::console_error!("chunk response persist error: {error:?}");
                    }
                }
            }
            Err(sanitized) => {
                let class = ai::classify_ai_error(&sanitized);
                // Main-pass AI errors used to survive only in the record's
                // error_message (2026-09-30 incident): log and count each.
                worker::console_error!(
                    "chunk ai error: job {} chunk {} failed_attempts {} class {:?}: {}",
                    record.job_id,
                    chunk.index,
                    prior_failed_attempts + 1,
                    class,
                    sanitized
                );
                self.bump(class.counter_name(), 1).await;
                outcome.result = ChunkCallResult::AiError { sanitized, class };
            }
        }
        outcome
    }

    async fn read_chunk_audio(&self, key: &str) -> Result<Option<Vec<u8>>> {
        let bucket = self.env.bucket(TRANSCRIPTION_BUCKET)?;
        let Some(object) = bucket.get(key).execute().await? else {
            return Ok(None);
        };
        let Some(body) = object.body() else {
            return Ok(None);
        };
        Ok(Some(body.bytes().await?))
    }

    /// One span-served chunk's audio for one AI attempt: response-durability
    /// probe, etag-conditional span reads, and the stored-hash cross-check.
    /// `Err` carries the exact `ChunkCallResult` the wave driver should see.
    async fn read_span_chunk_audio(
        &self,
        record: &JobRecord,
        plan: &NativePlan,
        chunk_plan: &native_media::NativePlanChunk,
        index: u32,
    ) -> std::result::Result<Vec<u8>, ChunkCallResult> {
        let bucket = self
            .env
            .bucket(TRANSCRIPTION_BUCKET)
            .map_err(|_| ChunkCallResult::TransportError)?;

        // The chunk-object path got its crash-window self-heal for free from
        // "audio deleted only after its response is durable". With no chunk
        // object, the durable response must be probed explicitly, or a DO
        // reset landing after a response PUT would re-spend the AI call.
        let response_key = job::r2_response_key(&record.job_id, index);
        match bucket.head(&response_key).await {
            Ok(Some(_)) => {
                worker::console_log!(
                    "span chunk already has a durable response; self-healing: job {} index {}",
                    record.job_id,
                    index
                );
                return Err(ChunkCallResult::AlreadyTranscribed);
            }
            Ok(None) => {}
            Err(error) => {
                worker::console_error!("response probe transport error: {error:?}");
                return Err(ChunkCallResult::TransportError);
            }
        }

        let audio = match native_media::read_chunk_bytes(
            &bucket,
            &record.source_object_key(),
            plan,
            chunk_plan,
        )
        .await
        {
            Ok(audio) => audio,
            Err(NativeFallback::StorageUnavailable) => {
                worker::console_error!(
                    "span read transport error: job {} index {}",
                    record.job_id,
                    index
                );
                return Err(ChunkCallResult::TransportError);
            }
            Err(reason) => {
                // The source vanished or changed under a mid-flight job:
                // unrecoverable, routed exactly like a vanished chunk object.
                worker::console_error!(
                    "span read lost its source: job {} index {} reason={}",
                    record.job_id,
                    index,
                    reason.reason()
                );
                return Err(ChunkCallResult::MissingChunkObject);
            }
        };

        // Permanent production cross-check of the dependency-free streamed
        // hash: fail closed before spending the AI call.
        let expected = chunk_plan.sha256.as_deref().unwrap_or_default();
        if !hex::encode(Sha256::digest(&audio)).eq_ignore_ascii_case(expected) {
            worker::console_error!(
                "span read hash mismatch: job {} index {}",
                record.job_id,
                index
            );
            return Err(ChunkCallResult::MissingChunkObject);
        }
        Ok(audio)
    }

    async fn step_stitch(&self, record: JobRecord, config: &AppConfig) -> Result<()> {
        let bucket = self.env.bucket(TRANSCRIPTION_BUCKET)?;
        // RTW-3: re-entry after a mid-sequence failure (settle error, DO
        // reset between the result put and the terminal bookkeeping) must
        // never destroy the published result or double-charge. When the
        // result object already exists, skip the stitch-input read — the
        // responses are already deleted — and resume at the idempotent
        // post-publication steps below.
        let published = self.read_result_envelope(&record.job_id).await?;
        let normalized_sha256 = match published {
            Some(envelope) => serde_json::from_slice::<serde_json::Value>(&envelope)
                .ok()
                .and_then(|value| {
                    value["result"]["provenance"]["normalized_transcript_sha256"]
                        .as_str()
                        .map(str::to_string)
                }),
            None => {
                match self
                    .stitch_inputs_and_publish(&record, config, &bucket)
                    .await?
                {
                    Some(normalized) => Some(normalized),
                    // The stitch failed; release_and_fail already ran.
                    None => return Ok(()),
                }
            }
        };

        // Result durable: delete responses and the source object (staged or
        // uploaded — both keys, idempotently), release the inference slot,
        // settle exactly the reservation. Everything from here to the
        // transition re-runs on re-entry, so each step must stay
        // individually idempotent.
        for chunk in &record.chunks {
            bucket
                .delete(&job::r2_response_key(&record.job_id, chunk.index))
                .await?;
        }
        bucket.delete(&job::r2_raw_key(&record.job_id)).await?;
        bucket.delete(&job::r2_upload_key(&record.job_id)).await?;
        if self.limiter_release(&record.job_id).await.is_err() {
            self.bump("limiter_release_failed", 1).await;
        }

        // A cancel that raced the awaits above must win BEFORE the settle:
        // once settled, the cancel's release is a no-op and the customer
        // stays charged for a job they ended (the charge-after-cancel half
        // of RTW-1). The terminal path owns the record; drop the result it
        // deleted.
        match self.read_record().await? {
            Some(current) if job::transition_refusal(&current.state).is_none() => {}
            Some(current) => {
                bucket
                    .delete(&job::r2_result_key(&current.job_id))
                    .await
                    .ok();
                self.delete_job_prefixes(&current.job_id).await.ok();
                return Ok(());
            }
            None => return Ok(()),
        }

        // Bounded retry (audit §27): the result stays published across
        // retries (the RTW-3 re-entry above), and the job leaves `stitching`
        // once the budget is spent instead of sitting there forever. What
        // it leaves AS changed on 2026-09-04: the settle is deferred, never
        // failed. The seam may have committed the settle and lost only the
        // response, and releasing a settled reservation is a no-op that
        // keeps the charge — so release_and_fail here deleted a transcript
        // the customer had paid for. The result states retry the settle,
        // and the terminal path settles instead of releasing while the flag
        // is set (`credit_settle_pending`).
        let settle_pending = match self.settle_reservation(&record, config).await {
            Ok(()) => {
                self.bump(
                    "settled_seconds",
                    record.reserved_seconds.unwrap_or_default(),
                )
                .await;
                false
            }
            Err(error) => match self.count_credit_call_failure("settle", &error).await? {
                CreditCallBudget::Retry(error) => return Err(error),
                CreditCallBudget::Parked => return Ok(()),
                CreditCallBudget::Exhausted(_) => {
                    self.bump("credit_settle_deferred", 1).await;
                    true
                }
            },
        };
        self.bump("results_ready", 1).await;

        // Flag on → the ad phase runs before result_ready under its own
        // deadline; flag off → today's result_ready transition unchanged.
        let ad_deadline = now_seconds() + config.ad_analysis_deadline_seconds;
        let updated = match self
            .update_record_if_live(|record| {
                if record.ad_analysis_requested {
                    record.state = job::STATE_DETECTING_ADS.to_string();
                    record.state_deadline_at = Some(ad_deadline);
                } else {
                    record.state = job::STATE_RESULT_READY.to_string();
                    record.state_deadline_at = Some(now_seconds() + RESULT_TTL_SECONDS);
                }
                record.result_key = Some(job::r2_result_key(&record.job_id));
                record.normalized_transcript_sha256 = normalized_sha256;
                // The transition resets `credit_call_attempts`: a deferred
                // settle gets a fresh per-state retry budget.
                record.credit_settle_pending = settle_pending;
            })
            .await?
        {
            LiveUpdate::Applied(updated) => updated,
            LiveUpdate::RefusedTerminal(current) | LiveUpdate::RefusedCancelling(current) => {
                // A cancel landed during the settle window: keep the
                // terminal verdict and drop the re-published result.
                bucket
                    .delete(&job::r2_result_key(&current.job_id))
                    .await
                    .ok();
                self.delete_job_prefixes(&current.job_id).await.ok();
                return Ok(());
            }
            LiveUpdate::Missing => return Ok(()),
        };
        self.sync_index(&updated).await;
        if updated.state == job::STATE_DETECTING_ADS {
            self.schedule(Duration::from_secs(0)).await
        } else if updated.credit_settle_pending {
            // The first deferred-settle retry, not the result TTL.
            self.schedule(Duration::from_secs(config.alarm_retry_seconds))
                .await
        } else {
            self.schedule_at(updated.state_deadline_at.expect("just set"))
                .await
        }
    }

    /// Read the chunk responses, stitch, verify, and publish the result
    /// object. Returns the normalized transcript hash once the result is
    /// durable, or `None` when the job was failed (`release_and_fail` has
    /// already run). Split from `step_stitch` so re-entry can skip straight
    /// to the idempotent post-publication steps (RTW-3).
    async fn stitch_inputs_and_publish(
        &self,
        record: &JobRecord,
        config: &AppConfig,
        bucket: &worker::Bucket,
    ) -> Result<Option<String>> {
        let canonical = record.canonical_duration_seconds.unwrap_or_default();
        let mut repair_reports = Vec::new();
        let mut chunk_transcriptions = Vec::with_capacity(record.chunks.len());
        let mut languages = ai::TranscriptLanguage::default();
        for (index, chunk) in record.chunks.iter().enumerate() {
            let key = job::r2_response_key(&record.job_id, chunk.index);
            let Some(object) = bucket.get(&key).execute().await? else {
                worker::console_error!("stitch input missing: job {} key {key}", record.job_id);
                self.release_and_fail(record.clone(), config, types::ERROR_INTERNAL)
                    .await?;
                return Ok(None);
            };
            let Some(body) = object.body() else {
                worker::console_error!("stitch input empty body: job {} key {key}", record.job_id);
                self.release_and_fail(record.clone(), config, types::ERROR_INTERNAL)
                    .await?;
                return Ok(None);
            };
            let bytes = body.bytes().await?;
            let Ok(response) = serde_json::from_slice::<ai::WhisperResponse>(&bytes) else {
                worker::console_error!(
                    "invalid saved transcription: job {} chunk {}",
                    record.job_id,
                    chunk.index
                );
                self.preserve_stitch_debug_responses(record, config).await;
                self.release_and_fail(record.clone(), config, types::ERROR_TRANSCRIPTION_FAILED)
                    .await?;
                return Ok(None);
            };
            let start = if index == 0 {
                chunk.valid_start_seconds
            } else {
                chunk.valid_start_seconds + job::OVERLAP_SECONDS / 2.0
            };
            let end = record
                .chunks
                .get(index + 1)
                .map_or(chunk.valid_end_seconds, |next| {
                    chunk
                        .valid_end_seconds
                        .min(next.valid_start_seconds + job::OVERLAP_SECONDS / 2.0)
                });
            languages.observe(&response, end - start);
            if let Some(report) = response.extra.get("gap_repair") {
                repair_reports
                    .push(serde_json::json!({ "chunk_index": chunk.index, "report": report }));
            }
            chunk_transcriptions.push(
                response.to_chunk_transcription(chunk.valid_start_seconds, chunk.valid_end_seconds),
            );
        }

        let stitched = match stitch::stitch(&chunk_transcriptions, job::OVERLAP_SECONDS, canonical)
        {
            Ok(stitched) => stitched,
            Err(error) => {
                worker::console_error!(
                    "stitch rejected transcript: job {} error {error:?}",
                    record.job_id
                );
                self.preserve_stitch_debug_responses(record, config).await;
                self.release_and_fail(record.clone(), config, types::ERROR_TRANSCRIPTION_FAILED)
                    .await?;
                return Ok(None);
            }
        };
        if stitched.interval_trimmed_word_count > 0 {
            worker::console_log!(
                "stitch bounded model padding: job {} interval_trimmed_words {}",
                record.job_id,
                stitched.interval_trimmed_word_count
            );
            self.bump(
                "stitch_interval_trimmed_words",
                i64::try_from(stitched.interval_trimmed_word_count).unwrap_or(i64::MAX),
            )
            .await;
        }
        if stitched.empty_model_word_count > 0 {
            worker::console_log!(
                "stitch dropped empty model words: job {} empty_model_words {}",
                record.job_id,
                stitched.empty_model_word_count
            );
            self.bump(
                "stitch_empty_model_words",
                i64::try_from(stitched.empty_model_word_count).unwrap_or(i64::MAX),
            )
            .await;
        }
        if stitched.reversed_timing_word_count > 0 {
            worker::console_log!(
                "stitch dropped reversed model word timings: job {} reversed_timing_words {}",
                record.job_id,
                stitched.reversed_timing_word_count
            );
            self.bump(
                "stitch_reversed_timing_words",
                i64::try_from(stitched.reversed_timing_word_count).unwrap_or(i64::MAX),
            )
            .await;
        }

        let device = record
            .device_identity
            .clone()
            .expect("matched implies device identity");
        let (Some(canonical_source_sha256), Some(canonical_source_byte_count)) = (
            record.canonical_source_sha256.clone(),
            record.canonical_source_byte_count,
        ) else {
            worker::console_error!(
                "result publication verification failed: job {} missing canonical source proof",
                record.job_id
            );
            self.preserve_stitch_debug_responses(record, config).await;
            self.release_and_fail(record.clone(), config, types::ERROR_TRANSCRIPTION_FAILED)
                .await?;
            return Ok(None);
        };
        let verification_context = crate::result_validation::ResultVerificationContext {
            schema_version: SCHEMA_VERSION,
            source_sha256: &canonical_source_sha256,
            source_byte_count: canonical_source_byte_count,
            expected_source_sha256: &device.sha256,
            expected_source_byte_count: device.byte_count,
            duration_seconds: canonical,
        };
        if let Err(error) = crate::result_validation::verify(&stitched, &verification_context) {
            worker::console_error!(
                "result publication verification failed: job {} error {error:?}",
                record.job_id
            );
            self.preserve_stitch_debug_responses(record, config).await;
            self.release_and_fail(record.clone(), config, types::ERROR_TRANSCRIPTION_FAILED)
                .await?;
            return Ok(None);
        }
        let language = languages.resolve(record.language_code.as_deref());
        let normalized_transcript_sha256 = stitched.normalized_transcript_sha256.clone();
        let result = serde_json::json!({
            "schema_version": SCHEMA_VERSION,
            "result": {
                "schema_version": SCHEMA_VERSION,
                "source_identity": {
                    "sha256": canonical_source_sha256,
                    "byte_count": canonical_source_byte_count,
                    "duration_seconds": canonical,
                },
                "language_code": language,
                "duration_seconds": canonical,
                "text": stitched.text,
                "segments": stitched.segments.iter().map(|segment| serde_json::json!({
                    "id": segment.id,
                    "start": segment.start,
                    "end": segment.end,
                    "text": segment.text,
                    "word_timings_adjusted": segment.word_timings_adjusted,
                    "words": segment.words.iter().map(|word| serde_json::json!({
                        "start": word.start,
                        "end": word.end,
                        "text": word.text,
                    })).collect::<Vec<_>>(),
                })).collect::<Vec<_>>(),
                "provenance": {
                    "provider": "cloudflare-workers-ai",
                    "model_identifier": config.model,
                    "serving_contract_version": "1",
                    "request_settings_sha256": ai::request_settings_sha256(
                        &config.model,
                        record.language_code.as_deref(),
                    ),
                    "chunk_manifest_sha256": record.chunk_manifest_sha256.clone().unwrap_or_default(),
                    "chunk_audio_profile": record.chunk_audio_profile.as_deref().unwrap_or("mp3-stream-copy-v1"),
                    "normalized_transcript_sha256": stitched.normalized_transcript_sha256,
                    "pipeline_version": stitch::PIPELINE_VERSION,
                    "gap_repair": {
                        "version": gap_repair::REPAIR_VERSION,
                        "enabled": config.gap_repair_enabled,
                        "settings": { "vad_filter": true, "condition_on_previous_text": false,
                            "min_gap_seconds": config.gap_repair_min_gap_seconds,
                            "splice_inset_seconds": gap_repair::SPLICE_INSET_SECONDS },
                        "reserved_audio_seconds": record.gap_repair_audio_seconds,
                        "issued_audio_seconds": record.gap_repair_attempts.iter().filter(|a| a.issued).map(|a| a.seconds()).sum::<f64>(),
                        "attempts": record.gap_repair_attempts,
                        "chunks": repair_reports,
                    },
                    // Additive provenance: how the source bytes were proven.
                    "source_match_mode": if record.upload_completed {
                        "exact_device_upload"
                    } else {
                        "server_device_hash_match"
                    },
                },
                "warnings": [],
            },
        });
        bucket
            .put(
                job::r2_result_key(&record.job_id),
                serde_json::to_vec(&result)?,
            )
            .execute()
            .await?;
        Ok(Some(normalized_transcript_sha256))
    }

    /// One ad-phase alarm turn: poll the fingerprint-keyed internal job when
    /// one is recorded, otherwise submit (bounded attempts; fingerprint
    /// keying makes retries attach instead of re-running Gemini). Every
    /// terminal outcome finalizes into `result_ready` — the phase can only
    /// delay the transcript, never lose it.
    async fn step_detect_ads(&self, record: JobRecord, config: &AppConfig) -> Result<()> {
        if !config.ad_analysis_enabled {
            return self
                .finalize_ad_phase(ad_analysis::failure_block(ad_analysis::MARKER_UNAVAILABLE))
                .await;
        }
        if let Some(ad_job_id) = record.ad_analysis_job_id.clone() {
            let body = serde_json::json!({ "job_id": ad_job_id }).to_string();
            let response = self
                .ad_analysis_post(&ad_analysis::ad_analysis_poll_path(&ad_job_id), body)
                .await;
            return self.apply_ad_outcome(record, config, response).await;
        }

        if record.ad_analysis_attempts >= config.ad_analysis_max_submit_attempts {
            return self
                .finalize_ad_phase(ad_analysis::failure_block(ad_analysis::MARKER_FAILED))
                .await;
        }
        let Some(envelope) = self.read_result_envelope(&record.job_id).await? else {
            // The result object is gone mid-phase. When a raced cancel's
            // terminal path owns the record now, stay out of its way. But a
            // record still LIVE in detecting_ads with no result object means
            // the published result was genuinely lost: fail the job instead
            // of returning silently — a silent return leaves no alarm and no
            // deadline enforcement while detecting_ads still counts against
            // the account's active-job cap, wedging the slot forever.
            let Some(current) = self.read_record().await? else {
                return Ok(());
            };
            if current.state != job::STATE_DETECTING_ADS {
                return Ok(());
            }
            worker::console_error!(
                "job {} result object missing in detecting_ads; failing instead of wedging",
                current.job_id
            );
            self.release_and_fail(current, config, types::ERROR_INTERNAL)
                .await?;
            return Ok(());
        };
        let request =
            match ad_analysis::build_request(&record, &envelope, &config.model, now_seconds()) {
                Ok(request) => request,
                Err(reason) => {
                    worker::console_log!(
                        "job {} ad analysis request build failed ({reason})",
                        record.job_id
                    );
                    return self
                        .finalize_ad_phase(ad_analysis::failure_block(ad_analysis::MARKER_FAILED))
                        .await;
                }
            };
        // Count the attempt before the call so a crash mid-submit stays
        // bounded; a duplicate submit attaches server-side. Guarded: the
        // envelope read above left the gate open, and a job a raced cancel
        // finished must not spend a submit.
        match self
            .update_record_if_live(|record| {
                record.ad_analysis_attempts += 1;
                record.ad_analysis_submitted_at = Some(now_seconds());
            })
            .await?
        {
            LiveUpdate::Applied(_) => {}
            _ => return Ok(()),
        }
        self.bump("ad_analysis_submits", 1).await;
        let response = self
            .ad_analysis_post(
                ad_analysis::AD_ANALYSIS_ANALYZE_PATH,
                serde_json::to_string(&request)?,
            )
            .await;
        self.apply_ad_outcome(record, config, response).await
    }

    async fn apply_ad_outcome(
        &self,
        record: JobRecord,
        config: &AppConfig,
        response: std::result::Result<(u16, Vec<u8>), AdAnalysisCallFailure>,
    ) -> Result<()> {
        // The submit/poll subrequest just awaited leaves the input gate
        // open; a cancel may have finished the job meanwhile. Act on the
        // outcome only for a live record — otherwise the Running/Retryable
        // arms would re-arm the alarm the cancel deleted.
        let Some(current) = self.read_record().await? else {
            return Ok(());
        };
        if job::transition_refusal(&current.state).is_some() {
            return Ok(());
        }
        let outcome = match response {
            Ok((status, body)) => ad_analysis::classify_analyze_response(status, &body),
            Err(AdAnalysisCallFailure::BindingMissing) => {
                return self
                    .finalize_ad_phase(ad_analysis::failure_block(ad_analysis::MARKER_UNAVAILABLE))
                    .await;
            }
            Err(AdAnalysisCallFailure::Transport) => ad_analysis::AnalyzeOutcome::Retryable,
        };
        match outcome {
            ad_analysis::AnalyzeOutcome::Completed(mut success) => {
                // Invalid analyses become the failed marker — a malformed
                // block must never reach the envelope.
                let block = match self.read_result_envelope(&record.job_id).await? {
                    Some(envelope)
                        if ad_analysis::validate_analysis(
                            &mut success,
                            &envelope,
                            record.canonical_duration_seconds.unwrap_or_default(),
                        )
                        .is_ok() =>
                    {
                        ad_analysis::success_block(&success).unwrap_or_else(|_| {
                            ad_analysis::failure_block(ad_analysis::MARKER_FAILED)
                        })
                    }
                    _ => ad_analysis::failure_block(ad_analysis::MARKER_FAILED),
                };
                self.finalize_ad_phase(block).await
            }
            ad_analysis::AnalyzeOutcome::Running { job_id } => {
                if !ad_analysis::handle_matches_fingerprint(
                    &job_id,
                    &ad_analysis::ad_job_fingerprint(&record.job_id),
                ) {
                    return self
                        .finalize_ad_phase(ad_analysis::failure_block(ad_analysis::MARKER_FAILED))
                        .await;
                }
                if record.ad_analysis_job_id.as_ref() != Some(&job_id) {
                    self.update_record(|record| {
                        record.ad_analysis_job_id = Some(job_id);
                    })
                    .await?;
                }
                self.schedule(Duration::from_secs(config.ad_analysis_poll_seconds))
                    .await
            }
            ad_analysis::AnalyzeOutcome::Capacity => {
                self.finalize_ad_phase(ad_analysis::failure_block(ad_analysis::MARKER_CAPACITY))
                    .await
            }
            ad_analysis::AnalyzeOutcome::Failed { code, failure } => {
                if failure.category == "interrupted_job"
                    && record.ad_analysis_attempts < config.ad_analysis_max_submit_attempts
                {
                    self.update_record(|record| {
                        record.ad_analysis_job_id = None;
                    })
                    .await?;
                    return self
                        .schedule(Duration::from_secs(config.ad_analysis_poll_seconds))
                        .await;
                }
                self.finalize_ad_phase(
                    serde_json::json!({"state":"failed", "error_code":code, "failure":failure}),
                )
                .await
            }
            ad_analysis::AnalyzeOutcome::Rejected => {
                self.finalize_ad_phase(ad_analysis::failure_block(ad_analysis::MARKER_FAILED))
                    .await
            }
            ad_analysis::AnalyzeOutcome::NotFound => {
                // The internal record was purged (crash window or TTL);
                // clear the poll target so the next turn resubmits, still
                // bounded by the submit-attempt cap.
                self.update_record(|record| {
                    record.ad_analysis_job_id = None;
                })
                .await?;
                self.schedule(Duration::from_secs(0)).await
            }
            ad_analysis::AnalyzeOutcome::Retryable => {
                self.schedule(Duration::from_secs(config.ad_analysis_poll_seconds))
                    .await
            }
        }
    }

    /// Merge the ad-phase outcome into the stored envelope and release the
    /// job to `result_ready` with the standard result TTL. Idempotent (an
    /// envelope already carrying `ad_analysis` is left untouched), and a
    /// raced cancel wins: only a record still in the ad phase finalizes.
    async fn finalize_ad_phase(&self, block: serde_json::Value) -> Result<()> {
        let Some(record) = self.read_record().await? else {
            return Ok(());
        };
        if record.state != job::STATE_DETECTING_ADS {
            return Ok(());
        }
        if let Some(envelope) = self.read_result_envelope(&record.job_id).await? {
            match ad_analysis::inject_ad_analysis(&envelope, &block) {
                Ok(Some(updated)) => {
                    let bucket = self.env.bucket(TRANSCRIPTION_BUCKET)?;
                    bucket
                        .put(job::r2_result_key(&record.job_id), updated)
                        .execute()
                        .await?;
                }
                Ok(None) => {}
                Err(reason) => {
                    worker::console_error!(
                        "job {} ad analysis injection failed ({reason})",
                        record.job_id
                    );
                }
            }
        }
        let updated = match self
            .update_record_if_live(|record| {
                record.state = job::STATE_RESULT_READY.to_string();
                record.state_deadline_at = Some(now_seconds() + RESULT_TTL_SECONDS);
            })
            .await?
        {
            LiveUpdate::Applied(updated) => updated,
            LiveUpdate::RefusedTerminal(current) | LiveUpdate::RefusedCancelling(current) => {
                // A cancel raced the envelope injection above: keep the
                // terminal verdict and drop the result object this turn may
                // have re-published after the cancel's cleanup.
                let bucket = self.env.bucket(TRANSCRIPTION_BUCKET)?;
                bucket
                    .delete(&job::r2_result_key(&current.job_id))
                    .await
                    .ok();
                self.delete_job_prefixes(&current.job_id).await.ok();
                return Ok(());
            }
            LiveUpdate::Missing => return Ok(()),
        };
        self.sync_index(&updated).await;
        self.bump("ad_analysis_finalized", 1).await;
        if updated.credit_settle_pending {
            // Fresh per-state budget with the transition: arm the first
            // deferred-settle retry rather than the result TTL.
            let retry_seconds = self
                .config()
                .map(|config| config.alarm_retry_seconds)
                .unwrap_or(60);
            return self.schedule(Duration::from_secs(retry_seconds)).await;
        }
        self.schedule_at(updated.state_deadline_at.expect("just set"))
            .await
    }

    async fn read_result_envelope(&self, job_id: &str) -> Result<Option<Vec<u8>>> {
        self.read_chunk_audio(&job::r2_result_key(job_id)).await
    }

    async fn ad_analysis_post(
        &self,
        path: &str,
        body: String,
    ) -> std::result::Result<(u16, Vec<u8>), AdAnalysisCallFailure> {
        let service = crate::service_binding::service(&self.env, ad_analysis::AD_ANALYSIS_BINDING)
            .map_err(|_| AdAnalysisCallFailure::BindingMissing)?;
        let request = internal_post(
            &format!("{}{path}", ad_analysis::AD_ANALYSIS_INTERNAL_ORIGIN),
            body,
        )
        .map_err(|_| AdAnalysisCallFailure::Transport)?;
        let mut response = service.fetch_request(request).await.map_err(|error| {
            worker::console_error!("ad analysis {path} transport error: {error:?}");
            AdAnalysisCallFailure::Transport
        })?;
        let status = response.status_code();
        let bytes = response
            .bytes()
            .await
            .map_err(|_| AdAnalysisCallFailure::Transport)?;
        Ok((status, bytes))
    }

    /// Staging-lane debugging: when the stitcher rejects a transcript, copy
    /// the model responses to `debug/<job>/` — outside `job_prefixes`, so
    /// terminal cleanup keeps them for fixture extraction. Never in the
    /// production lane: response content must not outlive its job there.
    async fn preserve_stitch_debug_responses(&self, record: &JobRecord, config: &AppConfig) {
        // LANE is validated against the known set at config time (config.rs
        // validate_lane), so this exact-string compare can no longer be
        // reached with a typo'd lane that would fail open.
        if config.lane == crate::config::LANE_PRODUCTION {
            return;
        }
        let Ok(bucket) = self.env.bucket(TRANSCRIPTION_BUCKET) else {
            return;
        };
        let mut preserved = 0u32;
        for chunk in &record.chunks {
            let key = job::r2_response_key(&record.job_id, chunk.index);
            let Ok(Some(object)) = bucket.get(&key).execute().await else {
                continue;
            };
            let Some(body) = object.body() else {
                continue;
            };
            let Ok(bytes) = body.bytes().await else {
                continue;
            };
            let debug_key = format!("debug/{}/{}.json", record.job_id, chunk.index);
            if bucket.put(&debug_key, bytes).execute().await.is_ok() {
                preserved += 1;
            }
        }
        worker::console_log!(
            "stitch debug responses preserved: job {} count {preserved}",
            record.job_id
        );
    }

    /// Retryable media failures back off (container cold starts take minutes
    /// the first time); fatal ones fail the job with the mapped stable code.
    async fn handle_media_failure(
        &self,
        record: JobRecord,
        config: &AppConfig,
        failure: media::MediaCallFailure,
    ) -> Result<()> {
        match failure {
            media::MediaCallFailure::Fatal(code) => {
                if record.reserved_seconds.is_some() {
                    self.release_and_fail(record, config, code).await?;
                } else {
                    self.finish_terminal(record, job::STATE_FAILED, code, None)
                        .await?;
                }
                Ok(())
            }
            media::MediaCallFailure::Retryable => {
                let updated = match self
                    .update_record_if_live(|record| {
                        record.media_attempts += 1;
                    })
                    .await?
                {
                    LiveUpdate::Applied(updated) => updated,
                    LiveUpdate::RefusedTerminal(record) => {
                        self.delete_job_prefixes(&record.job_id).await.ok();
                        return Ok(());
                    }
                    LiveUpdate::RefusedCancelling(_) | LiveUpdate::Missing => return Ok(()),
                };
                if updated.media_attempts >= media::MEDIA_MAX_ATTEMPTS {
                    self.release_and_fail(updated, config, types::ERROR_INTERNAL)
                        .await?;
                    return Ok(());
                }
                self.schedule(Duration::from_secs(media::MEDIA_RETRY_SECONDS))
                    .await
            }
        }
    }

    /// Returns the terminal record `finish_terminal` settled on (the
    /// stranded-job repair reports it from `/poll`); other callers ignore it.
    async fn release_and_fail(
        &self,
        record: JobRecord,
        config: &AppConfig,
        code: &'static str,
    ) -> Result<JobRecord> {
        // Best-effort here: finish_terminal owns the authoritative release
        // and its RTW-5 pending/retry backstop. Under a deferred settle the
        // terminal path settles instead (2026-09-04): a release could only
        // refund a delivered result or no-op against a landed settle.
        if !record.credit_settle_pending {
            if let Ok(credit) = self.credit(config) {
                credit
                    .release(&record.account_id, &record.job_id, now_seconds())
                    .await
                    .ok();
            }
        }
        if self.limiter_release(&record.job_id).await.is_err() {
            self.bump("limiter_release_failed", 1).await;
        }
        self.finish_terminal(record, job::STATE_FAILED, code, None)
            .await
    }

    /// One credit-release attempt with the RTW-5 test hook: `rfail=N`
    /// (development lane, FAKE_AI only) fails the first N attempts —
    /// `credit_release_attempts` counts prior failures. Config or
    /// credit-construction errors count as failed attempts too: the old
    /// code silently skipped the release on those (the double-swallow).
    async fn attempt_credit_release(&self, record: &JobRecord) -> bool {
        let Ok(config) = self.config() else {
            return false;
        };
        if self.fake_ai_enabled(&config) {
            if let Some(fail_count) =
                ai::parse_fake_hooks(record.language_code.as_deref()).release_fail_count
            {
                if record.credit_release_attempts < fail_count {
                    return false;
                }
            }
        }
        match self.credit(&config) {
            Ok(credit) => credit
                .release(&record.account_id, &record.job_id, now_seconds())
                .await
                .is_ok(),
            Err(_) => false,
        }
    }

    /// One settle call against the credit seam. A seam that cannot even be
    /// constructed (binding missing) is a failed call, not an alarm error,
    /// so it enters the same bounded budget (2026-09-04 review).
    ///
    /// Dev-lane hooks (FAKE_AI only), counted job-wide in DO storage so they
    /// span the stitch, the result states, and the terminal path: `sfail=N`
    /// fails the first N attempts before the call (nothing committed);
    /// `slost=N` runs the real settle and then reports failure for the
    /// first N attempts — the committed-but-response-lost shape that must
    /// keep the paid result.
    async fn settle_reservation(
        &self,
        record: &JobRecord,
        config: &AppConfig,
    ) -> std::result::Result<(), CreditError> {
        let storage_error =
            |error: worker::Error| CreditError::Internal(format!("hook storage: {error}"));
        let mut report_lost = false;
        if self.fake_ai_enabled(config) {
            let hooks = ai::parse_fake_hooks(record.language_code.as_deref());
            if hooks.settle_fail_count.is_some() || hooks.settle_lost_count.is_some() {
                let storage = self.state.storage();
                let intercepted = storage
                    .get::<u32>(TEST_SETTLE_HOOK_INJECTED_KEY)
                    .await
                    .map_err(storage_error)?
                    .unwrap_or(0);
                let fail = hooks
                    .settle_fail_count
                    .is_some_and(|count| intercepted < count);
                let lost = !fail
                    && hooks
                        .settle_lost_count
                        .is_some_and(|count| intercepted < count);
                if fail || lost {
                    storage
                        .put(TEST_SETTLE_HOOK_INJECTED_KEY, intercepted + 1)
                        .await
                        .map_err(storage_error)?;
                }
                if fail {
                    return Err(CreditError::Internal(
                        "injected settle failure (sfail hook)".to_string(),
                    ));
                }
                report_lost = lost;
            }
        }
        let credit = self
            .credit(config)
            .map_err(|error| CreditError::Internal(format!("credit authority: {error}")))?;
        credit
            .settle(&record.account_id, &record.job_id, now_seconds())
            .await?;
        if report_lost {
            return Err(CreditError::Internal(
                "injected settle response loss (slost hook)".to_string(),
            ));
        }
        Ok(())
    }

    /// One deferred-settle attempt (result states, ack, terminal path);
    /// config and construction errors count as failures like
    /// `attempt_credit_release`. Counts the settled seconds on success.
    async fn attempt_credit_settle(&self, record: &JobRecord) -> bool {
        let Ok(config) = self.config() else {
            return false;
        };
        match self.settle_reservation(record, &config).await {
            Ok(()) => {
                self.bump(
                    "settled_seconds",
                    record.reserved_seconds.unwrap_or_default(),
                )
                .await;
                true
            }
            Err(error) => {
                // Content-free: job id and the credit error shape only.
                worker::console_error!("job {} deferred settle failed: {error:?}", record.job_id);
                false
            }
        }
    }

    /// Alarm-turn retry of a deferred settle on a live record (the result
    /// states and `detecting_ads`) under the per-state `credit_call_attempts`
    /// budget. Returns when the next retry is due while the settle is still
    /// pending and the budget holds; the caller arms the alarm no later than
    /// that once the state's own work has armed its own. Past the budget the
    /// flag stays set for the terminal path to settle.
    async fn retry_deferred_settle(
        &self,
        record: &JobRecord,
        config: &AppConfig,
    ) -> Result<Option<i64>> {
        if !record.credit_settle_pending || job::credit_call_exhausted(record.credit_call_attempts)
        {
            return Ok(None);
        }
        if self.attempt_credit_settle(record).await {
            if let LiveUpdate::Applied(_) = self
                .update_record_if_live(|record| {
                    record.credit_settle_pending = false;
                })
                .await?
            {
                self.bump("credit_settle_recovered", 1).await;
            }
            return Ok(None);
        }
        match self
            .update_record_if_live(|record| {
                record.credit_call_attempts += 1;
            })
            .await?
        {
            LiveUpdate::Applied(updated)
                if !job::credit_call_exhausted(updated.credit_call_attempts) =>
            {
                Ok(Some(now_seconds() + config.alarm_retry_seconds as i64))
            }
            _ => Ok(None),
        }
    }

    /// After the state arm armed its own alarm (the result TTL, the ad
    /// poll), pull it forward to the deferred-settle retry when that is
    /// sooner. Only for a record still live with the settle pending: the arm
    /// may have finished the job, and a terminal record's alarm belongs to
    /// the RTW-5 loop.
    async fn arm_deferred_settle_retry(&self, retry_at: i64) -> Result<()> {
        let Some(current) = self.read_record().await? else {
            return Ok(());
        };
        if !current.credit_settle_pending || job::transition_refusal(&current.state).is_some() {
            return Ok(());
        }
        let armed_millis = self.state.storage().get_alarm().await?;
        if armed_millis.is_none_or(|armed| armed > retry_at * 1000) {
            self.schedule_at(retry_at).await?;
        }
        Ok(())
    }

    /// Alarm arm for a terminal record (RTW-5): retry the pending credit
    /// operation — a release, or a deferred settle (2026-09-04) — under the
    /// bounded budget. Invariant: a releasable reservation is never
    /// abandoned without a counter increment. An abandoned settle frees its
    /// hold (the TranscriptAnalysisWorker precedent): a release after a
    /// settle that actually landed is a no-op that keeps the charge, and a
    /// settle that never landed must not strand the customer's seconds.
    async fn retry_pending_credit_op(&self, record: JobRecord, config: &AppConfig) -> Result<()> {
        let settle = record.credit_settle_pending;
        if !settle && !record.credit_release_pending {
            return Ok(());
        }
        let succeeded = if settle {
            self.attempt_credit_settle(&record).await
        } else {
            self.attempt_credit_release(&record).await
        };
        if succeeded {
            // Plain update_record on purpose: terminal records must accept
            // this bookkeeping write (the live-guard would refuse it).
            self.update_record(|record| {
                record.credit_settle_pending = false;
                record.credit_release_pending = false;
            })
            .await?;
            self.state.storage().delete_alarm().await?;
            return Ok(());
        }
        let updated = self
            .update_record(|record| {
                record.credit_release_attempts += 1;
            })
            .await?
            .expect("record exists");
        if updated.credit_release_attempts < CREDIT_RELEASE_MAX_ATTEMPTS {
            return self
                .schedule(Duration::from_secs(config.alarm_retry_seconds))
                .await;
        }
        if !settle {
            self.update_record(|record| {
                record.credit_release_pending = false;
            })
            .await?;
            self.bump("credit_release_abandoned", 1).await;
            self.state.storage().delete_alarm().await?;
            return Ok(());
        }
        self.bump("credit_settle_abandoned", 1).await;
        let hold_released = self.attempt_credit_release(&updated).await;
        if hold_released {
            worker::console_log!("job {} abandoned settle released its hold", updated.job_id);
        } else {
            worker::console_error!(
                "job {} abandoned settle could not release its hold",
                updated.job_id
            );
            self.bump("credit_release_failed", 1).await;
        }
        // A hold that would not release hands over to the release backstop
        // with its own fresh budget; one operator counter per outcome.
        self.update_record(|record| {
            record.credit_settle_pending = false;
            record.credit_release_pending = !hold_released;
            record.credit_release_attempts = u32::from(!hold_released);
        })
        .await?;
        if hold_released {
            self.state.storage().delete_alarm().await?;
            return Ok(());
        }
        self.schedule(Duration::from_secs(config.alarm_retry_seconds))
            .await
    }

    /// Terminal transition shared by cancel, deadline expiry, and failures:
    /// release any unsettled reservation, delete every job prefix, persist
    /// the terminal state.
    async fn finish_terminal(
        &self,
        record: JobRecord,
        terminal_state: &'static str,
        error_code: &str,
        error_message: Option<String>,
    ) -> Result<JobRecord> {
        // First terminal writer wins: a parked step that resolves to a
        // failure after a concurrent cancel (or deadline) already finished
        // the job must not overwrite the terminal verdict or re-run the
        // release/limiter calls. Re-delete the result and prefixes so
        // anything the parked step re-created after the first cleanup is
        // swept (idempotent).
        if let Some(current) = self.read_record().await? {
            if job::is_terminal(&current.state) {
                if let Ok(bucket) = self.env.bucket(TRANSCRIPTION_BUCKET) {
                    bucket
                        .delete(&job::r2_result_key(&current.job_id))
                        .await
                        .ok();
                }
                self.delete_job_prefixes(&current.job_id).await.ok();
                return Ok(current);
            }
        }
        // Content-free: job id, terminal state, and stable code only.
        worker::console_log!(
            "job {} terminal {terminal_state} code {error_code}",
            record.job_id
        );
        // RTW-5: a failed (or config-blocked) release is never silently
        // abandoned — the record carries a pending flag, the counter is the
        // telemetry signal, and the alarm below retries under a bounded
        // budget instead of being deleted with the reservation still held.
        // A deferred settle (2026-09-04) settles here instead of releasing:
        // the customer holds, or was offered, a published result exactly as
        // when the stitch had settled — the deferral only moved when the
        // ledger consumed — and a settle that already landed is a no-op.
        let settle_pending = record.credit_settle_pending;
        let released = if settle_pending {
            self.attempt_credit_settle(&record).await
        } else {
            self.attempt_credit_release(&record).await
        };
        if !released {
            self.bump(
                if settle_pending {
                    "credit_settle_failed"
                } else {
                    "credit_release_failed"
                },
                1,
            )
            .await;
        }
        if self.limiter_release(&record.job_id).await.is_err() {
            // The limiter DO's slot math self-corrects on the next terminal
            // transition; a counter is the cheap honest half here.
            self.bump("limiter_release_failed", 1).await;
        }

        let bucket = self.env.bucket(TRANSCRIPTION_BUCKET)?;
        // Abort an open exact-device multipart upload so its parts don't
        // linger until the one-day lifecycle backstop (explicit deletes are
        // primary). Idempotent: aborting a consumed upload is a no-op error.
        if let (Some(upload_id), false) = (record.upload_id.as_deref(), record.upload_completed) {
            if let Ok(upload) =
                bucket.resume_multipart_upload(job::r2_upload_key(&record.job_id), upload_id)
            {
                upload.abort().await.ok();
            }
        }
        bucket
            .delete(&job::r2_result_key(&record.job_id))
            .await
            .ok();
        self.delete_job_prefixes(&record.job_id).await?;

        let error_code = error_code.to_string();
        let updated = self
            .update_record(move |record| {
                record.state = terminal_state.to_string();
                record.error_code = Some(error_code);
                if let Some(message) = error_message {
                    record.error_message = Some(message);
                }
                record.state_deadline_at = None;
                record.cleanup_complete = true;
                record.enclosure_url_ciphertext = None;
                record.credit_settle_pending = settle_pending && !released;
                if !released {
                    record.credit_release_pending = !settle_pending;
                    record.credit_release_attempts = 1;
                }
            })
            .await?
            .expect("record exists");
        self.sync_index(&updated).await;
        self.bump(
            if terminal_state == job::STATE_CANCELLED {
                "jobs_cancelled"
            } else {
                "jobs_failed"
            },
            1,
        )
        .await;
        if released {
            self.state.storage().delete_alarm().await?;
        } else {
            let retry_seconds = self
                .config()
                .map(|config| config.alarm_retry_seconds)
                .unwrap_or(60);
            self.schedule(Duration::from_secs(retry_seconds)).await?;
        }
        Ok(updated)
    }

    async fn delete_job_prefixes(&self, job_id: &str) -> Result<()> {
        let bucket = self.env.bucket(TRANSCRIPTION_BUCKET)?;
        for prefix in job::job_prefixes(job_id) {
            let listing = bucket.list().prefix(prefix).execute().await?;
            for object in listing.objects() {
                bucket.delete(&object.key()).await?;
            }
        }
        Ok(())
    }

    // --- Effects ---

    /// SSRF-safe streamed staging into `raw/<job>/source` with incremental
    /// SHA-256 (B5). Returns (sha256, byte_count).
    async fn stage_origin(
        &self,
        record: &JobRecord,
        config: &AppConfig,
    ) -> std::result::Result<(String, i64), &'static str> {
        let Some(ciphertext) = record.enclosure_url_ciphertext.as_deref() else {
            return Err(types::ERROR_ORIGIN_FETCH_FAILED);
        };
        let key = crate::crypto::resolve_key(
            self.env
                .secret(crate::crypto::URL_ENCRYPTION_KEY_SECRET)
                .ok()
                .map(|secret| secret.to_string())
                .as_deref(),
            config.is_development_lane(),
        )
        .map_err(|_| types::ERROR_ORIGIN_FETCH_FAILED)?;
        let url = crate::crypto::decrypt_string(ciphertext, &key)
            .map_err(|_| types::ERROR_ORIGIN_FETCH_FAILED)?;

        let started = now_seconds();
        let mut current = crate::origin::validate_origin_url(&url)
            .map_err(|_| types::ERROR_ORIGIN_FETCH_FAILED)?;
        let mut response = None;
        for _ in 0..=config.origin_fetch_max_redirects {
            let headers = Headers::new();
            headers
                .set("accept-encoding", crate::origin::MEDIA_ACCEPT_ENCODING)
                .ok();
            headers
                .set("user-agent", crate::origin::MEDIA_USER_AGENT)
                .ok();
            let mut init = RequestInit::new();
            init.with_method(Method::Get)
                .with_headers(headers)
                .with_redirect(RequestRedirect::Manual);
            let request = Request::new_with_init(current.as_str(), &init)
                .map_err(|_| types::ERROR_ORIGIN_FETCH_FAILED)?;
            let fetched = match race_origin_wall_budget(
                Fetch::Request(request).send(),
                started,
                config.origin_fetch_wall_seconds,
            )
            .await
            {
                Some(result) => result.map_err(|_| types::ERROR_ORIGIN_FETCH_FAILED)?,
                None => return Err(types::ERROR_ORIGIN_FETCH_FAILED),
            };
            let status = fetched.status_code();
            if (301..=308).contains(&status) {
                let Some(location) = fetched.headers().get("location").ok().flatten() else {
                    return Err(types::ERROR_ORIGIN_FETCH_FAILED);
                };
                let next = current
                    .join(&location)
                    .map_err(|_| types::ERROR_ORIGIN_FETCH_FAILED)?;
                // Every redirect revalidates against the same policy.
                current = crate::origin::validate_origin_url(next.as_str())
                    .map_err(|_| types::ERROR_ORIGIN_FETCH_FAILED)?;
                continue;
            }
            if status != 200 {
                return Err(types::ERROR_ORIGIN_FETCH_FAILED);
            }
            response = Some(fetched);
            break;
        }
        let mut response = response.ok_or(types::ERROR_ORIGIN_FETCH_FAILED)?;

        if let Ok(Some(length)) = response.headers().get("content-length") {
            if let Ok(length) = length.trim().parse::<i64>() {
                if length > config.max_source_bytes {
                    return Err(types::ERROR_SOURCE_TOO_LARGE);
                }
            }
        }

        let bucket = self
            .env
            .bucket(TRANSCRIPTION_BUCKET)
            .map_err(|_| types::ERROR_INTERNAL)?;
        let raw_key = job::r2_raw_key(&record.job_id);
        let upload = bucket
            .create_multipart_upload(&raw_key)
            .execute()
            .await
            .map_err(|_| types::ERROR_INTERNAL)?;

        let mut hasher = Sha256::new();
        let mut total: i64 = 0;
        let mut part_number: u16 = 1;
        let mut buffer: Vec<u8> = Vec::with_capacity(R2_PART_BYTES);
        let mut parts = Vec::new();
        let mut stream = response
            .stream()
            .map_err(|_| types::ERROR_ORIGIN_FETCH_FAILED)?;

        let failure = 'stream: loop {
            // RTW-7: the await itself is raced against the remaining wall
            // budget — the in-loop check below only ran AFTER a chunk
            // arrived, so a stalled-but-open origin body parked this step
            // for the whole staging deadline (and interacted with a raced
            // cancel exactly like the RTW-1 parked-step family).
            let chunk = match race_origin_wall_budget(
                stream.next(),
                started,
                config.origin_fetch_wall_seconds,
            )
            .await
            {
                Some(Some(Ok(chunk))) => chunk,
                Some(Some(Err(_))) => break Some(types::ERROR_ORIGIN_FETCH_FAILED),
                Some(None) => break None,
                None => break Some(types::ERROR_ORIGIN_FETCH_FAILED),
            };
            hasher.update(&chunk);
            total += chunk.len() as i64;
            if total > config.max_source_bytes {
                break Some(types::ERROR_SOURCE_TOO_LARGE);
            }
            if now_seconds().saturating_sub(started) > config.origin_fetch_wall_seconds as i64 {
                break Some(types::ERROR_ORIGIN_FETCH_FAILED);
            }
            buffer.extend_from_slice(&chunk);
            while let Some(data) = job::take_full_part(&mut buffer, R2_PART_BYTES) {
                match upload.upload_part(part_number, data).await {
                    Ok(part) => parts.push(part),
                    Err(_) => break 'stream Some(types::ERROR_INTERNAL),
                }
                part_number += 1;
            }
        };

        if let Some(code) = failure {
            upload.abort().await.ok();
            return Err(code);
        }
        if !buffer.is_empty() || parts.is_empty() {
            match upload.upload_part(part_number, buffer).await {
                Ok(part) => parts.push(part),
                Err(_) => {
                    upload.abort().await.ok();
                    return Err(types::ERROR_INTERNAL);
                }
            }
        }
        // complete() consumes the multipart handle, so capture the id first:
        // on failure the still-open upload must be aborted like every other
        // exit does, or up to 512 MiB of parts linger until the 24 h
        // lifecycle backstop (and trip the orphan-sweeper alert). The id is
        // never persisted, so resume-by-id here is the only chance (RTW-6).
        let upload_id = upload.upload_id().await;
        if let Err(_error) = upload.complete(parts).await {
            if let Ok(resumed) = bucket.resume_multipart_upload(&raw_key, upload_id) {
                resumed.abort().await.ok();
            }
            return Err(types::ERROR_INTERNAL);
        }
        if total == 0 {
            bucket.delete(&raw_key).await.ok();
            return Err(types::ERROR_ORIGIN_FETCH_FAILED);
        }
        Ok((hex::encode(hasher.finalize()), total))
    }

    /// Probe result plus, when the object is inside the supported subset,
    /// the containerless copy plan the chunk step will execute.
    async fn run_media_probe(
        &self,
        record: &JobRecord,
        config: &AppConfig,
    ) -> std::result::Result<(MediaProbeResponse, Option<NativePlan>), media::MediaCallFailure>
    {
        if config.native_chunker_enabled
            && !self.fake_media_enabled(config)
            && !record.native_already_declined()
        {
            match self.run_native_probe(record).await {
                Ok(native) => return Ok(native),
                // R2 hiccups are the container's problem too; retry rather
                // than burn the container on a transient read failure.
                Err(NativeFallback::StorageUnavailable) => {
                    return Err(media::MediaCallFailure::Retryable)
                }
                Err(reason) => {
                    worker::console_log!(
                        "native probe fallback: job {} reason={}",
                        record.job_id,
                        reason.reason()
                    );
                    self.bump("native_probe_fallback", 1).await;
                    self.bump(&format!("native_fallback_{}", reason.reason()), 1)
                        .await;
                    // Memoize the refusal so container cold-start retries
                    // don't re-walk the same bytes; a raced cancel is fine.
                    if let Some(sha256) =
                        record.device_identity.as_ref().map(|id| id.sha256.clone())
                    {
                        self.update_record_if_live(|record| {
                            record.native_declined_source_sha256 = Some(sha256);
                        })
                        .await
                        .ok();
                    }
                }
            }
        }
        self.run_container_probe(record, config)
            .await
            .map(|probe| (probe, None))
    }

    /// Single sequential R2 pass: streaming SHA-256, MPEG frame walk and
    /// chunk plan, with no container involved. Falls back for anything
    /// outside the supported subset, including chunks that would need the
    /// container's libmp3lame normalization.
    async fn run_native_probe(
        &self,
        record: &JobRecord,
    ) -> std::result::Result<(MediaProbeResponse, Option<NativePlan>), NativeFallback> {
        let bucket = self
            .env
            .bucket(TRANSCRIPTION_BUCKET)
            .map_err(|_| NativeFallback::StorageUnavailable)?;
        let walk = native_media::walk_source(
            &bucket,
            &record.source_object_key(),
            native_media::SOURCE_RANGE_BYTES,
            job::MAX_CHUNK_RAW_BYTES.max(0) as u64,
        )
        .await?;
        worker::console_log!("native probe: job {} {}", record.job_id, walk.telemetry());
        let plan = walk.plan(job::MAX_CHUNK_RAW_BYTES)?;
        self.bump("native_probe_planned", 1).await;
        Ok((walk.probe_response(), Some(plan)))
    }

    async fn run_container_probe(
        &self,
        record: &JobRecord,
        config: &AppConfig,
    ) -> std::result::Result<MediaProbeResponse, media::MediaCallFailure> {
        if self.fake_media_enabled(config) {
            // Honest fake: recompute identity from the actual stored source
            // object, exactly like the container does — so upload-identity
            // verification is real in workerd tests.
            let bucket = self
                .env
                .bucket(TRANSCRIPTION_BUCKET)
                .map_err(|_| media::MediaCallFailure::Retryable)?;
            let object = bucket
                .get(record.source_object_key())
                .execute()
                .await
                .map_err(|_| media::MediaCallFailure::Retryable)?
                .ok_or(media::MediaCallFailure::Retryable)?;
            let body = object.body().ok_or(media::MediaCallFailure::Retryable)?;
            let bytes = body
                .bytes()
                .await
                .map_err(|_| media::MediaCallFailure::Retryable)?;
            let duration = record
                .device_identity
                .as_ref()
                .and_then(|device| device.duration_seconds)
                .or(record.declared_duration_seconds)
                .unwrap_or(600.0);
            return Ok(MediaProbeResponse {
                duration_seconds: duration,
                codec: "mp3".to_string(),
                audio_stream_count: 1,
                byte_count: bytes.len() as i64,
                sha256: hex::encode(Sha256::digest(&bytes)),
            });
        }
        let request = MediaProbeRequest {
            job_id: record.job_id.clone(),
            source_key: record.source_object_key(),
        };
        self.media_post(MEDIA_PROBE_PATH, &request).await
    }

    async fn run_media_chunk(
        &self,
        record: &JobRecord,
        config: &AppConfig,
    ) -> std::result::Result<MediaChunkResponse, media::MediaCallFailure> {
        if self.fake_media_enabled(config) {
            return self
                .fake_media_chunks(record)
                .await
                .map_err(media::MediaCallFailure::Fatal);
        }
        // A stored plan with complete chunk hashes was pre-empted in
        // `step_chunk`; reaching here with a plan means it was rejected
        // (version/identity/spans) or is a sha-less plan from a
        // pre-span-read deploy. Nothing has been written yet, so handing the
        // whole job to the container is still safe — with the caveat that a
        // native canonical duration now drives container chunks, which can
        // disagree on no-Xing VBR (the 2026-08-04 class). That window only
        // exists for jobs probed under an older deploy.
        if record.native_plan.is_some() {
            worker::console_error!(
                "native plan not servable from spans; container takes job {}",
                record.job_id
            );
            self.bump("native_chunk_plan_rejected", 1).await;
        }
        let request = MediaChunkRequest {
            job_id: record.job_id.clone(),
            source_key: record.source_object_key(),
            chunk_prefix: job::r2_chunk_prefix(&record.job_id),
            chunk_seconds: job::CHUNK_SECONDS,
            overlap_seconds: job::OVERLAP_SECONDS,
            max_chunk_raw_bytes: job::CONTAINER_MAX_CHUNK_RAW_BYTES,
        };
        self.media_post(MEDIA_CHUNK_PATH, &request).await
    }

    fn fake_media_enabled(&self, config: &AppConfig) -> bool {
        config.is_development_lane()
            && self
                .env
                .var("FAKE_MEDIA")
                .map(|value| value.to_string() == "true")
                .unwrap_or(false)
    }

    fn fake_ai_enabled(&self, config: &AppConfig) -> bool {
        config.is_development_lane()
            && self
                .env
                .var("FAKE_AI")
                .map(|value| value.to_string() == "true")
                .unwrap_or(false)
    }

    /// Development-lane fake media path for workerd integration tests: splits
    /// the staged raw object into byte slices shaped like the chunk contract.
    async fn fake_media_chunks(
        &self,
        record: &JobRecord,
    ) -> std::result::Result<MediaChunkResponse, &'static str> {
        let bucket = self
            .env
            .bucket(TRANSCRIPTION_BUCKET)
            .map_err(|_| types::ERROR_INTERNAL)?;
        let raw = bucket
            .get(record.source_object_key())
            .execute()
            .await
            .map_err(|_| types::ERROR_INTERNAL)?
            .ok_or(types::ERROR_INTERNAL)?;
        let body = raw.body().ok_or(types::ERROR_INTERNAL)?;
        let bytes = body.bytes().await.map_err(|_| types::ERROR_INTERNAL)?;

        let duration = record
            .device_identity
            .as_ref()
            .and_then(|identity| identity.duration_seconds)
            .or(record.declared_duration_seconds)
            .unwrap_or(600.0);
        let chunk_count = ((duration / job::STEP_SECONDS).ceil() as usize).max(1);
        let slice_size = bytes.len().div_ceil(chunk_count);
        let mut chunks = Vec::with_capacity(chunk_count);
        let mut manifest_hasher = Sha256::new();
        // `mlat` hook: pace chunk writes so workerd tests can observe the
        // overlap driver transcribing while chunking is still in progress.
        let media_latency_ms =
            ai::parse_fake_hooks(record.language_code.as_deref()).media_chunk_latency_ms;
        for index in 0..chunk_count {
            if let Some(latency_ms) = media_latency_ms {
                worker::Delay::from(Duration::from_millis(latency_ms)).await;
            }
            let start = index * slice_size;
            let end = ((index + 1) * slice_size).min(bytes.len());
            let slice = &bytes[start.min(bytes.len())..end];
            let key = format!("{}{}.mp3", job::r2_chunk_prefix(&record.job_id), index);
            bucket
                .put(&key, slice.to_vec())
                .execute()
                .await
                .map_err(|_| types::ERROR_INTERNAL)?;
            let sha256 = hex::encode(Sha256::digest(slice));
            manifest_hasher.update(sha256.as_bytes());
            let requested_start = index as f64 * job::STEP_SECONDS;
            let actual = (duration - requested_start).clamp(1.0, job::CHUNK_SECONDS);
            chunks.push(media::MediaChunkEntry {
                index: index as u32,
                key,
                requested_start_seconds: requested_start,
                requested_duration_seconds: job::CHUNK_SECONDS,
                actual_duration_seconds: actual,
                byte_count: slice.len() as i64,
                sha256,
            });
        }
        Ok(MediaChunkResponse {
            chunks,
            manifest_sha256: hex::encode(manifest_hasher.finalize()),
            chunk_audio_profile: Some("mp3-stream-copy-v1".to_string()),
        })
    }

    /// Metadata-only chunking: when the stored plan is current and every
    /// chunk carries its streamed hash, the manifest is built from the plan
    /// alone — zero R2 I/O — and the job transitions straight to
    /// TRANSCRIBING. `None` falls through to the existing chunk executors,
    /// which re-check the plan themselves and log any rejection.
    async fn native_manifest_preempt(&self, record: &JobRecord) -> Option<MediaChunkResponse> {
        let plan = record.native_plan.as_ref()?;
        self.native_plan_is_current(record, plan).ok()?;
        let response = native_media::manifest_from_plan(plan, &record.job_id)?;
        self.bump("native_manifest_from_plan", 1).await;
        Some(response)
    }

    /// Preflight before a single byte is written: the plan must come from
    /// this algorithm version, describe the exact source identity the probe
    /// pinned, and be internally consistent. Rejecting here is safe because
    /// nothing has been written yet, so the container can still take the job.
    fn native_plan_is_current(
        &self,
        record: &JobRecord,
        plan: &NativePlan,
    ) -> std::result::Result<(), NativeFallback> {
        if plan.algorithm_version != native_media::ALGORITHM_VERSION {
            return Err(NativeFallback::PlanVersionMismatch);
        }
        let identity_matches = record
            .canonical_source_sha256
            .as_deref()
            .is_some_and(|sha256| sha256.eq_ignore_ascii_case(&plan.source_sha256))
            && record.canonical_source_byte_count == Some(plan.byte_count);
        if !identity_matches || plan.chunks.is_empty() {
            return Err(NativeFallback::SourceChanged);
        }
        let object_len = plan.byte_count.max(0) as u64;
        for (position, chunk) in plan.chunks.iter().enumerate() {
            if chunk.index as usize != position || !chunk.spans_are_sane(object_len) {
                return Err(NativeFallback::SourceChanged);
            }
            if chunk.byte_count > job::MAX_CHUNK_RAW_BYTES {
                return Err(NativeFallback::ChunkOverEnvelope);
            }
        }
        Ok(())
    }

    /// Best-effort container wake (A3). Errors are logged and ignored: the
    /// staging path already tolerates cold starts with retryable backoff.
    async fn media_wake(&self) {
        let Ok(service) = crate::service_binding::service(&self.env, MEDIA_BINDING) else {
            return;
        };
        let Ok(request) = internal_post(
            &format!("{MEDIA_INTERNAL_ORIGIN}{MEDIA_WAKE_PATH}"),
            "{}".to_string(),
        ) else {
            return;
        };
        if let Err(error) = service.fetch_request(request).await {
            worker::console_error!("media wake ping failed (ignored): {error:?}");
        }
    }

    async fn media_post<T: serde::Serialize, R: for<'de> serde::Deserialize<'de>>(
        &self,
        path: &str,
        body: &T,
    ) -> std::result::Result<R, media::MediaCallFailure> {
        let service = crate::service_binding::service(&self.env, MEDIA_BINDING)
            .map_err(|_| media::MediaCallFailure::Fatal(types::ERROR_INTERNAL))?;
        let headers = Headers::new();
        headers.set("content-type", JSON_CONTENT_TYPE).ok();
        let mut init = RequestInit::new();
        init.with_method(Method::Post)
            .with_headers(headers)
            .with_body(Some(
                serde_json::to_string(body)
                    .map_err(|_| media::MediaCallFailure::Fatal(types::ERROR_INTERNAL))?
                    .into(),
            ));
        let request = Request::new_with_init(&format!("{MEDIA_INTERNAL_ORIGIN}{path}"), &init)
            .map_err(|_| media::MediaCallFailure::Fatal(types::ERROR_INTERNAL))?;
        let mut response = service.fetch_request(request).await.map_err(|error| {
            worker::console_error!("media {path} transport error: {error:?}");
            media::MediaCallFailure::Retryable
        })?;
        let status = response.status_code();
        if status != 200 {
            worker::console_error!("media {path} status {status}");
        }
        if status != 200 {
            let error_code = response
                .json::<ErrorResponse>()
                .await
                .ok()
                .map(|body| body.error);
            return Err(media::classify_media_failure(status, error_code.as_deref()));
        }
        response
            .json()
            .await
            .map_err(|_| media::MediaCallFailure::Retryable)
    }

    async fn run_ai(
        &self,
        record: &JobRecord,
        config: &AppConfig,
        audio: &[u8],
        chunk_index: u32,
        prior_failed_attempts: u32,
    ) -> std::result::Result<Vec<u8>, String> {
        if self.fake_ai_enabled(config) {
            // Test hooks (development lane, FAKE_AI only) carried in the
            // language code: per-call latency (proves wave overlap in
            // workerd), targeted per-chunk failures, and the legacy
            // "fake-fail:<message>" first-attempt-of-chunk-0 form.
            let hooks = ai::parse_fake_hooks(record.language_code.as_deref());
            if let Some(latency_ms) = hooks.latency_ms {
                worker::Delay::from(Duration::from_millis(latency_ms)).await;
            }
            if let Some(rule) = &hooks.failure {
                if rule.applies(chunk_index, prior_failed_attempts) {
                    return Err(ai::sanitize_ai_error(&rule.message));
                }
            }
            let duration = record
                .chunks
                .get(chunk_index as usize)
                .map(|chunk| chunk.actual_duration_seconds)
                .unwrap_or(300.0);
            let response = match hooks.gap.as_ref() {
                Some(rule) if rule.applies(chunk_index) => {
                    ai::fake_whisper_response_with_gap(chunk_index, duration, rule)
                }
                _ => ai::fake_whisper_response(chunk_index, duration),
            };
            return serde_json::to_vec(&response).map_err(|error| error.to_string());
        }

        let encoded = base64::engine::general_purpose::STANDARD.encode(audio);
        let request = ai::WhisperRequest::transcribe(encoded, record.language_code.as_deref());
        self.run_whisper(config, &request).await
    }

    /// One Workers AI call with the raw response bytes back; decode is
    /// validated at stitch time (and by the repair splice).
    async fn run_whisper(
        &self,
        config: &AppConfig,
        request: &ai::WhisperRequest,
    ) -> std::result::Result<Vec<u8>, String> {
        let ai_binding = self
            .env
            .ai("AI")
            .map_err(|error| ai::sanitize_ai_error(&error.to_string()))?;
        let value: serde_json::Value = ai_binding
            .run(&config.model, request)
            .await
            .map_err(|error| ai::sanitize_ai_error(&format!("{error:?}")))?;
        serde_json::to_vec(&value).map_err(|error| error.to_string())
    }

    /// Whether gap repair runs for this chunk and how its model calls are
    /// served. Under FAKE_AI the default three-word fake is nothing but
    /// holes, so repair runs only for the chunk a `gap` hook names.
    fn gap_repair_mode(
        &self,
        record: &JobRecord,
        config: &AppConfig,
        chunk_index: u32,
        response: &ai::WhisperResponse,
    ) -> Option<GapRepairMode> {
        if self.fake_ai_enabled(config) {
            let hooks = ai::parse_fake_hooks(record.language_code.as_deref());
            let rule = hooks.gap?;
            return rule
                .applies(chunk_index)
                .then_some(GapRepairMode::Fake(rule));
        }
        response
            .repair_language(record.language_code.as_deref())
            .map(GapRepairMode::Real)
    }

    /// One gap-repair model call: the window's frames with `vad_filter` on
    /// (real), or the hooked fake.
    async fn run_ai_repair(
        &self,
        record: &JobRecord,
        config: &AppConfig,
        audio: &[u8],
        chunk_index: u32,
        mode: &GapRepairMode,
        window: &gap_repair::Window,
    ) -> std::result::Result<Vec<u8>, String> {
        match mode {
            GapRepairMode::Fake(rule) => {
                let hooks = ai::parse_fake_hooks(record.language_code.as_deref());
                if let Some(latency_ms) = hooks.repair_latency_ms.or(hooks.latency_ms) {
                    worker::Delay::from(Duration::from_millis(latency_ms)).await;
                }
                match hooks.repair_reply.as_deref() {
                    Some("error") => return Err("injected repair error".into()),
                    Some("invalid_json") => return Ok(b"not JSON".to_vec()),
                    Some("empty") => return Ok(br#"{"segments":[]}"#.to_vec()),
                    _ => {}
                }
                let response = ai::fake_repair_response(
                    Some(rule),
                    chunk_index,
                    window.start,
                    window.length(),
                );
                serde_json::to_vec(&response).map_err(|error| error.to_string())
            }
            GapRepairMode::Real(language) => {
                let encoded = base64::engine::general_purpose::STANDARD.encode(audio);
                let request = ai::WhisperRequest::with_vad(encoded, Some(language), true);
                self.run_whisper(config, &request).await
            }
        }
    }

    /// Optional work shares a durable allowance across both drivers. A
    /// reservation survives errors, cancellation, reset, and response loss.
    async fn repair_response_gaps(
        &self,
        record: &JobRecord,
        config: &AppConfig,
        audio: &[u8],
        chunk: &job::ChunkRef,
        response_json: Vec<u8>,
    ) -> Vec<u8> {
        if !config.gap_repair_enabled {
            return response_json;
        }
        let Ok(mut response) = serde_json::from_slice::<ai::WhisperResponse>(&response_json) else {
            return response_json;
        };
        let Some(mode) = self.gap_repair_mode(record, config, chunk.index, &response) else {
            return response_json;
        };
        let valid_span = chunk.valid_end_seconds - chunk.requested_start_seconds;
        let duration = chunk.actual_duration_seconds.min(valid_span);
        if !duration.is_finite() || duration <= 0.0 {
            return response_json;
        }
        let Ok(Some(current)) = self.read_record().await else {
            return response_json;
        };
        if !repair_budget::is_active(&current) {
            return response_json;
        }
        let mut ledger = repair_budget::ledger(&current, chunk.index);
        let min_gap = config.gap_repair_min_gap_seconds;
        let initial_gaps = gap_repair::detect_gaps(&response, duration, min_gap);
        if initial_gaps.is_empty() {
            return response_json;
        }
        let mut report = gap_repair::RepairReport::new(min_gap);
        report.gaps_detected = initial_gaps.len();
        let deadline = self.repair_deadline(&current, chunk.index);
        while report.calls < gap_repair::MAX_CALLS_PER_CHUNK && now_millis() < deadline {
            let gaps = gap_repair::detect_gaps(&response, duration, min_gap);
            let Some((gap, ordinal)) = gap_repair::next_attempt(&gaps, &ledger) else {
                break;
            };
            // Locally rejected windows must not starve affordable gaps.
            ledger.record(&gap);
            let Some(window) = gap_repair::plan_window(&gap, ordinal, duration) else {
                continue;
            };
            let (window_bytes, actual): (&[u8], gap_repair::Window) = match &mode {
                GapRepairMode::Fake(_) => (&[], window),
                GapRepairMode::Real(_) => match gap_repair::slice_frames(audio, &window) {
                    Some(slice) => (
                        &audio[slice.byte_range],
                        gap_repair::Window {
                            start: slice.start_seconds,
                            end: slice.end_seconds,
                        },
                    ),
                    None => {
                        report.errors += 1;
                        continue;
                    }
                },
            };
            let mut reservation = Reservation::Inactive;
            let updated = self
                .update_record_if_live(|current| {
                    reservation = repair_budget::reserve(
                        current,
                        chunk.index,
                        &gap,
                        ordinal,
                        &actual,
                        now_millis(),
                    );
                })
                .await;
            let id = match reservation {
                Reservation::Reserved(id) if updated.is_ok() => id,
                Reservation::Unaffordable => {
                    report.unaffordable_windows += 1;
                    if let Ok(LiveUpdate::Applied(current)) = updated {
                        let cap = gap_repair::job_audio_cap_seconds(
                            current.canonical_duration_seconds.unwrap_or_default(),
                        );
                        report.budget_exhausted =
                            cap - current.gap_repair_audio_seconds < gap_repair::MIN_WINDOW_SECONDS;
                    }
                    continue;
                }
                Reservation::AlreadyAttempted => continue,
                _ => break,
            };
            let issued = Cell::new(false);
            let call_deadline =
                deadline.min(now_millis() + self.repair_call_wall_millis(record, config));
            let result = race_deadline(
                self.issue_gap_repair(
                    record,
                    config,
                    window_bytes,
                    chunk.index,
                    &mode,
                    &actual,
                    id,
                    &issued,
                    call_deadline,
                ),
                call_deadline,
            )
            .await;
            if issued.get() {
                report.calls += 1;
                report.audio_seconds += actual.length();
            }
            let mut inserted_words = 0;
            let status = match result {
                None => {
                    report.timed_out = true;
                    "timeout"
                }
                Some(Err(status)) => {
                    report.service_denied = status == "service_denied";
                    report.errors += u32::from(status == "ai_error" || status == "admission_error");
                    status
                }
                Some(Ok(bytes)) => match serde_json::from_slice::<ai::WhisperResponse>(&bytes) {
                    Err(_) => {
                        report.errors += 1;
                        "decode_error"
                    }
                    Ok(repair) => {
                        let outcome = gap_repair::splice(
                            &mut response,
                            &gap,
                            actual.start,
                            &repair,
                            duration,
                        );
                        report.rejected_segments += outcome.rejected_segments;
                        report.dropped_outside_words += outcome.dropped_outside_words;
                        inserted_words = outcome.inserted_words;
                        report.words_filled += inserted_words;
                        if outcome.invalid_candidate {
                            "invalid_candidate"
                        } else if inserted_words > 0 {
                            "filled"
                        } else if outcome.rejected_segments > 0 {
                            "rejected"
                        } else {
                            "empty"
                        }
                    }
                },
            };
            // Includes terminal records: already-issued work stays accounted
            // even when cancellation has released the customer's hold.
            if self
                .update_record(|current| {
                    if let Some(attempt) = current.gap_repair_attempts.get_mut(id) {
                        attempt.outcome = status.into();
                    }
                })
                .await
                .is_err()
            {
                break;
            }
            report.attempts.push(gap_repair::AttemptReport {
                gap_start: gap.start,
                gap_end: gap.end,
                attempt: ordinal,
                window_start: actual.start,
                window_end: actual.end,
                inserted_words,
                outcome: status,
            });
            if matches!(
                status,
                "timeout"
                    | "service_denied"
                    | "inactive"
                    | "admission_error"
                    | "ai_error"
                    | "decode_error"
            ) {
                break;
            }
        }
        report.timed_out |= now_millis() >= deadline;
        report.gaps_unfilled = gap_repair::detect_gaps(&response, duration, min_gap).len();
        report.gaps_filled = report.gaps_detected.saturating_sub(report.gaps_unfilled);
        self.bump("gap_repair_chunks", 1).await;
        for (name, count) in [
            ("gap_repair_calls", i64::from(report.calls)),
            ("gap_repair_words_filled", report.words_filled as i64),
            ("gap_repair_gaps_filled", report.gaps_filled as i64),
            ("gap_repair_gaps_unfilled", report.gaps_unfilled as i64),
            (
                "gap_repair_rejected_segments",
                report.rejected_segments as i64,
            ),
            ("gap_repair_errors", i64::from(report.errors)),
            (
                "gap_repair_budget_exhausted",
                i64::from(report.budget_exhausted),
            ),
            (
                "gap_repair_unaffordable_windows",
                i64::from(report.unaffordable_windows),
            ),
            (
                "gap_repair_service_denied",
                i64::from(report.service_denied),
            ),
            ("gap_repair_timeouts", i64::from(report.timed_out)),
        ] {
            if count > 0 {
                self.bump(name, count).await;
            }
        }
        worker::console_log!(
            "gap repair: job {} chunk {} language={} calls={} seconds={:.2} words={} unfilled={}",
            record.job_id,
            chunk.index,
            match mode {
                GapRepairMode::Real(language) => language,
                GapRepairMode::Fake(_) => "fake",
            },
            report.calls,
            report.audio_seconds,
            report.words_filled,
            report.gaps_unfilled
        );
        if let Ok(value) = serde_json::to_value(&report) {
            response.extra.insert("gap_repair".into(), value);
        }
        serde_json::to_vec(&response).unwrap_or(response_json)
    }

    fn repair_deadline(&self, record: &JobRecord, chunk: u32) -> i64 {
        let chunk_deadline = record
            .gap_repair_deadlines
            .get(&chunk)
            .copied()
            .unwrap_or(now_millis() + repair_budget::CHUNK_WALL_MILLIS);
        // Leave three minutes of the alarm's hard wall for publication and
        // cleanup. Persisted primary responses also survive a hard reset.
        let alarm_deadline = self
            .alarm_started_at
            .get()
            .map(|started| started * 1_000 + 12 * 60_000)
            .unwrap_or(chunk_deadline);
        chunk_deadline.min(alarm_deadline)
    }

    fn repair_call_wall_millis(&self, record: &JobRecord, config: &AppConfig) -> i64 {
        if self.fake_ai_enabled(config) {
            if let Some(wall) = ai::parse_fake_hooks(record.language_code.as_deref()).repair_wall_ms
            {
                return wall.min(repair_budget::CALL_WALL_MILLIS as u64) as i64;
            }
        }
        repair_budget::CALL_WALL_MILLIS
    }

    #[allow(clippy::too_many_arguments)]
    async fn issue_gap_repair(
        &self,
        record: &JobRecord,
        config: &AppConfig,
        audio: &[u8],
        chunk: u32,
        mode: &GapRepairMode,
        window: &gap_repair::Window,
        id: usize,
        issued: &Cell<bool>,
        deadline: i64,
    ) -> std::result::Result<Vec<u8>, &'static str> {
        let namespace = self
            .env
            .durable_object(USAGE_LIMITER_BINDING)
            .map_err(|_| "admission_error")?;
        let stub = namespace
            .get_by_name(GLOBAL_LIMITER_OBJECT)
            .map_err(|_| "admission_error")?;
        let body = serde_json::to_string(&LimiterRepairRequest {
            job_id: record.job_id.clone(),
            audio_seconds: window.length(),
            daily_cap_micro_usd: config.daily_spend_cap_usd_micro,
        })
        .map_err(|_| "admission_error")?;
        let req = internal_post(
            &format!("{LIMITER_INTERNAL_ORIGIN}{LIMITER_REPAIR_PATH}"),
            body,
        )
        .map_err(|_| "admission_error")?;
        let response = stub
            .fetch_with_request(req)
            .await
            .map_err(|_| "admission_error")?;
        if response.status_code() != 200 {
            return Err("service_denied");
        }
        let mut may_issue = false;
        let updated = self
            .update_record_if_live(|current| {
                if repair_budget::is_active(current) && now_millis() < deadline {
                    if let Some(attempt) = current.gap_repair_attempts.get_mut(id) {
                        if !attempt.issued && attempt.outcome == "reserved" {
                            attempt.issued = true;
                            attempt.outcome = "issued".into();
                            may_issue = true;
                        }
                    }
                }
            })
            .await
            .map_err(|_| "admission_error")?;
        if !may_issue || !matches!(updated, LiveUpdate::Applied(_)) {
            return Err("inactive");
        }
        // No telemetry/subrequest await between this liveness check and the
        // model request. Cancellation during the request prevents the NEXT
        // reservation, without pretending already-issued work was free.
        issued.set(true);
        self.run_ai_repair(record, config, audio, chunk, mode, window)
            .await
            .map_err(|error| {
                worker::console_error!(
                    "gap repair ai error: job {} chunk {} {}",
                    record.job_id,
                    chunk,
                    error
                );
                "ai_error"
            })
    }

    async fn fake_repair_write_failure(
        &self,
        record: &JobRecord,
        config: &AppConfig,
    ) -> Result<bool> {
        Ok(self.fake_ai_enabled(config)
            && ai::parse_fake_hooks(record.language_code.as_deref()).repair_write_fail)
    }

    async fn limiter_admit(
        &self,
        record: &JobRecord,
        audio_seconds: f64,
        config: &AppConfig,
    ) -> Result<LimiterOutcome> {
        let namespace = self.env.durable_object(USAGE_LIMITER_BINDING)?;
        let stub = namespace.get_by_name(GLOBAL_LIMITER_OBJECT)?;
        let body = serde_json::to_string(&LimiterAdmitRequest {
            job_id: record.job_id.clone(),
            audio_seconds,
            daily_cap_micro_usd: config.daily_spend_cap_usd_micro,
            max_slots: config.global_inference_concurrency,
            remaining_seconds: eta::self_remaining_seconds(
                record,
                self.configured_ai_concurrency(record, config),
                now_seconds(),
            ),
            default_remaining_seconds: config.queue_default_remaining_seconds,
        })?;
        let request = internal_post(
            &format!("{LIMITER_INTERNAL_ORIGIN}{LIMITER_ADMIT_PATH}"),
            body,
        )?;
        let mut response = stub.fetch_with_request(request).await?;
        Ok(match response.status_code() {
            200 => LimiterOutcome::Admitted,
            429 => LimiterOutcome::SpendCapped,
            409 => {
                let body = response.text().await.unwrap_or_default();
                let busy: LimiterBusyResponse =
                    serde_json::from_str(&body).unwrap_or(LimiterBusyResponse {
                        queue_position: 1,
                        wait_seconds: config.queue_default_remaining_seconds,
                    });
                LimiterOutcome::Busy {
                    queue_position: busy.queue_position,
                    wait_seconds: busy.wait_seconds,
                }
            }
            status => {
                return Err(worker::Error::RustError(format!(
                    "limiter admit unexpected status {status}"
                )))
            }
        })
    }

    async fn record_queue_denial(&self, queue_position: u32, wait_seconds: u32) -> Result<()> {
        self.update_record(|record| {
            record.queued_since.get_or_insert_with(now_seconds);
            record.queue_position = Some(queue_position);
            record.queue_wait_seconds = Some(wait_seconds);
        })
        .await?;
        Ok(())
    }

    async fn clear_queue_state(&self, record: &JobRecord) -> Result<()> {
        if record.queued_since.is_none()
            && record.queue_position.is_none()
            && record.queue_wait_seconds.is_none()
        {
            return Ok(());
        }
        self.update_record(|record| {
            record.queued_since = None;
            record.queue_position = None;
            record.queue_wait_seconds = None;
        })
        .await?;
        Ok(())
    }

    async fn limiter_release(&self, job_id: &str) -> Result<()> {
        let namespace = self.env.durable_object(USAGE_LIMITER_BINDING)?;
        let stub = namespace.get_by_name(GLOBAL_LIMITER_OBJECT)?;
        let body = serde_json::to_string(&LimiterReleaseRequest {
            job_id: job_id.to_string(),
        })?;
        let request = internal_post(
            &format!("{LIMITER_INTERNAL_ORIGIN}{LIMITER_RELEASE_PATH}"),
            body,
        )?;
        stub.fetch_with_request(request).await?;
        Ok(())
    }

    fn status_response(&self, record: &JobRecord, balance: Option<Balance>) -> Result<Response> {
        let config = self.config().ok();
        let include_phase_timestamps = config.as_ref().is_some_and(AppConfig::is_development_lane);
        let configured_concurrency = config
            .as_ref()
            .map(|config| self.configured_ai_concurrency(record, config))
            .unwrap_or(4);
        let response = types::JobResponse {
            schema_version: SCHEMA_VERSION,
            job: job_status(
                record,
                include_phase_timestamps,
                configured_concurrency,
                now_seconds(),
            ),
            balance,
        };
        json_success(200, &response)
    }
}

/// Ad-analysis service-binding call failures. A missing binding is the
/// unavailable marker (misdeployed lane must not burn the phase deadline);
/// transport hiccups retry on the alarm loop.
enum AdAnalysisCallFailure {
    BindingMissing,
    Transport,
}

/// Outcome of a guarded record write (`update_record_if_live`). Refusals
/// carry the current record so the caller can run its bail-out cleanup
/// (best-effort prefix re-deletes for terminal, stand-aside for cancelling)
/// without another read.
enum LiveUpdate {
    Applied(JobRecord),
    RefusedTerminal(JobRecord),
    RefusedCancelling(JobRecord),
    Missing,
}

/// Outcome of a state-guarded record write (`update_record_if_state`):
/// `LiveUpdate`'s refusal flavors plus the stale one, kept separate so the
/// many `update_record_if_live` matches never carry an unreachable arm.
enum StateUpdate {
    Applied(JobRecord),
    RefusedTerminal(JobRecord),
    RefusedCancelling(JobRecord),
    /// Live record, but no longer in the state the caller's decision was
    /// based on: another turn already advanced it — idempotent no-op.
    RefusedStale(JobRecord),
    Missing,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum LimiterOutcome {
    Admitted,
    Busy {
        queue_position: u32,
        wait_seconds: u32,
    },
    SpendCapped,
}

/// What the overlap stage hands back to `step_chunk`: the authoritative
/// media result plus any fatal chunk outcome observed mid-overlap.
struct OverlapReport {
    media: std::result::Result<MediaChunkResponse, media::MediaCallFailure>,
    fatal: Option<&'static str>,
    defer_seconds: Option<u64>,
}

/// Mutate the chunk-work entry for `index`, creating it if the overlap
/// driver touches a chunk before the manifest sizes `chunk_work`.
fn upsert_chunk_work<F>(record: &mut JobRecord, index: u32, mutate: F)
where
    F: FnOnce(&mut job::ChunkWork),
{
    if let Some(work) = record
        .chunk_work
        .iter_mut()
        .find(|work| work.index == index)
    {
        mutate(work);
        return;
    }
    let mut work = job::init_chunk_work(1, 0).remove(0);
    work.index = index;
    mutate(&mut work);
    record.chunk_work.push(work);
}

/// One chunk future's report back to the wave driver. Timing fields are
/// epoch seconds measured around the AI call itself (zero when no call ran).
struct ChunkOutcome {
    index: u32,
    attempt_seconds: f64,
    ai_started_at: i64,
    ai_ended_at: i64,
    result: ChunkCallResult,
}

enum GapRepairMode {
    Real(&'static str),
    Fake(ai::FakeGapRule),
}

/// Whether an AI failure ends the job, counting only that class's failures
/// (including this one). Fatal errors end it immediately.
fn chunk_attempts_exhausted(
    class: AiFailureClass,
    class_attempts: u32,
    config: &AppConfig,
) -> bool {
    match class {
        AiFailureClass::Fatal => true,
        AiFailureClass::DecodeRejected => class_attempts >= config.max_decode_reject_attempts,
        AiFailureClass::Retryable => class_attempts >= config.max_chunk_attempts,
    }
}

enum ChunkCallResult {
    Success,
    /// The chunk's response object already exists (a previous turn's work
    /// landed without its record write): count it done, no new spend.
    AlreadyTranscribed,
    MissingChunkObject,
    /// Limiter/R2 transport hiccup: the chunk stays pending, no attempt is
    /// burned, and the turn ends with the pass-0 60 s alarm retry pacing.
    TransportError,
    AiError {
        sanitized: String,
        class: AiFailureClass,
    },
}

pub fn job_status(
    record: &JobRecord,
    include_phase_timestamps: bool,
    configured_concurrency: u32,
    now: i64,
) -> JobStatus {
    let chunk_progress = eta::chunk_progress(record);
    let estimate = eta::project(record, configured_concurrency, now);
    let progress = if chunk_progress.is_none() && estimate.is_none() {
        None
    } else {
        Some(JobProgress {
            chunks_completed: chunk_progress.map(|(completed, _)| completed),
            chunks_total: chunk_progress.map(|(_, total)| total),
            estimated_remaining_seconds: estimate.and_then(|value| value.remaining_seconds),
            estimate_status: estimate.map(|value| value.status),
        })
    };
    let phase_timestamps = include_phase_timestamps.then(|| types::PhaseTimestamps {
        states: record.phase_timestamps.clone(),
        chunks: record
            .chunk_work
            .iter()
            .map(|work| types::ChunkAiSpan {
                index: work.index,
                ai_started_at: work.ai_started_at,
                ai_ended_at: work.ai_ended_at,
                failed_attempts: work.failed_attempts,
            })
            .collect(),
    });
    JobStatus {
        job_id: record.job_id.clone(),
        state: record.state.clone(),
        ad_analysis_requested: record.ad_analysis_requested,
        episode_id: Some(record.episode_id.clone()),
        progress,
        error: record.error_code.as_ref().map(|code| JobError {
            code: code.clone(),
            message: record.error_message.clone(),
        }),
        created_at: Some(job::iso8601(record.created_at)),
        updated_at: Some(job::iso8601(record.updated_at)),
        phase_timestamps,
    }
}

/// Optional inference deadlines include admission and persistence. Dropping
/// the future bounds our wait; upstream compute may still finish and its
/// durable reservation/service debit deliberately remain consumed.
async fn race_deadline<F: std::future::Future>(
    future: F,
    deadline_millis: i64,
) -> Option<F::Output> {
    let remaining = deadline_millis.saturating_sub(now_millis());
    if remaining <= 0 {
        return None;
    }
    let timeout = worker::Delay::from(Duration::from_millis(remaining as u64));
    futures_util::pin_mut!(future, timeout);
    match futures_util::future::select(future, timeout).await {
        futures_util::future::Either::Left((value, _)) => Some(value),
        futures_util::future::Either::Right(_) => None,
    }
}

/// Race a staging await against the remaining origin wall budget (RTW-7).
/// `None` means the budget expired before the future completed; the raced
/// future is dropped, which cancels the underlying fetch/stream read.
async fn race_origin_wall_budget<F, T>(future: F, started: i64, wall_seconds: u64) -> Option<T>
where
    F: std::future::Future<Output = T>,
{
    let elapsed = now_seconds().saturating_sub(started).max(0) as u64;
    let remaining = wall_seconds.checked_sub(elapsed)?;
    let deadline = worker::Delay::from(Duration::from_secs(remaining.max(1)));
    futures_util::pin_mut!(future, deadline);
    match futures_util::future::select(future, deadline).await {
        futures_util::future::Either::Left((value, _)) => Some(value),
        futures_util::future::Either::Right(_) => None,
    }
}

/// A chunk that holds `record_mutation` runs only while its set is polled.
async fn await_polling_set<F, C>(
    future: F,
    set: &mut futures_util::stream::FuturesUnordered<C>,
    yielded: &mut std::collections::VecDeque<C::Output>,
) -> F::Output
where
    F: std::future::Future,
    C: std::future::Future,
{
    futures_util::pin_mut!(future);
    std::future::poll_fn(|cx| {
        while let std::task::Poll::Ready(Some(output)) = set.poll_next_unpin(cx) {
            yielded.push_back(output);
        }
        std::future::Future::poll(future.as_mut(), cx)
    })
    .await
}

/// Guard for `TranscriptionJob::alarm_started_at`: set on construction,
/// cleared on drop, so every exit from `alarm()` — return, `?`, or the
/// future being dropped — leaves the marker clear.
struct AlarmInFlight<'a> {
    marker: &'a Cell<Option<i64>>,
}

impl<'a> AlarmInFlight<'a> {
    fn arm(marker: &'a Cell<Option<i64>>) -> Self {
        marker.set(Some(now_seconds()));
        Self { marker }
    }
}

impl Drop for AlarmInFlight<'_> {
    fn drop(&mut self) {
        self.marker.set(None);
    }
}

pub(crate) fn internal_post(url: &str, body: String) -> Result<Request> {
    let headers = Headers::new();
    headers.set("content-type", JSON_CONTENT_TYPE)?;
    let mut init = RequestInit::new();
    init.with_method(Method::Post)
        .with_headers(headers)
        .with_body(Some(body.into()));
    Request::new_with_init(url, &init)
}

fn json_error(status: u16, code: &str) -> Result<Response> {
    json_success(status, &ErrorResponse::new(code))
}

fn json_error_body(status: u16, body: ErrorResponse) -> Result<Response> {
    json_success(status, &body)
}

fn json_success(status: u16, body: &impl serde::Serialize) -> Result<Response> {
    let headers = Headers::new();
    headers.set("content-type", JSON_CONTENT_TYPE)?;
    Ok(Response::builder()
        .with_status(status)
        .with_headers(headers)
        .fixed(serde_json::to_vec(body)?))
}

fn now_seconds() -> i64 {
    (Date::now().as_millis() / 1_000)
        .try_into()
        .unwrap_or(i64::MAX)
}

fn now_millis() -> i64 {
    Date::now().as_millis().try_into().unwrap_or(i64::MAX)
}

// The usage limiter Durable Object lives here so both DO classes are wasm-only.
//
// State lives in the DO's synchronous SQLite storage: concurrent admits from
// several job DOs interleave across `await` points in the wasm event loop
// (input gates do not cover the read-modify-write here), so the read → admit
// → write section must be free of awaits to stay atomic. Every await (body
// parse, one-time legacy migration) happens BEFORE the critical section.
#[durable_object(fetch)]
pub struct TranscriptionUsageLimiter {
    state: State,
}

const LIMITER_TABLE_DDL: &str = "CREATE TABLE IF NOT EXISTS limiter_state (\
     id INTEGER PRIMARY KEY CHECK (id = 1), payload TEXT NOT NULL)";

impl DurableObject for TranscriptionUsageLimiter {
    fn new(state: State, _env: Env) -> Self {
        Self { state }
    }

    async fn fetch(&self, mut req: Request) -> Result<Response> {
        if req.method() != Method::Post {
            return json_error(405, "method_not_allowed");
        }
        let path = req.path();
        // Parse before touching state so the section below stays await-free.
        let body = req.text().await?;
        let sql = self.state.storage().sql();
        sql.exec(LIMITER_TABLE_DDL, None)?;
        if read_limiter_row(&sql)?.is_none() {
            self.migrate_legacy_limiter_state(&sql).await?;
        }

        match path.as_str() {
            LIMITER_ADMIT_PATH => {
                let admit_request: LimiterAdmitRequest = match serde_json::from_str(&body) {
                    Ok(request) => request,
                    Err(_) => return json_error(400, types::ERROR_INVALID_REQUEST),
                };
                let day_index = (Date::now().as_millis() / 86_400_000) as i64;
                // Atomic: synchronous read, decide, synchronous write.
                let current = read_limiter_row(&sql)?.unwrap_or_default();
                let (next, decision) =
                    crate::limiter::admit(&current, &admit_request, day_index, now_seconds());
                match decision {
                    crate::limiter::AdmitDecision::Admit { spend_micro_usd } => {
                        write_limiter_row(&sql, &next)?;
                        json_success(
                            200,
                            &serde_json::json!({ "spend_micro_usd": spend_micro_usd }),
                        )
                    }
                    crate::limiter::AdmitDecision::Busy {
                        queue_position,
                        wait_seconds,
                    } => {
                        // Tickets are part of the admission decision, so a
                        // denial must persist the returned state atomically.
                        write_limiter_row(&sql, &next)?;
                        json_success(
                            409,
                            &LimiterBusyResponse {
                                queue_position,
                                wait_seconds,
                            },
                        )
                    }
                    crate::limiter::AdmitDecision::SpendCapped => {
                        write_limiter_row(&sql, &next)?;
                        json_error(429, types::ERROR_RATE_LIMITED)
                    }
                }
            }
            LIMITER_REPAIR_PATH => {
                let request: LimiterRepairRequest = match serde_json::from_str(&body) {
                    Ok(request) => request,
                    Err(_) => return json_error(400, types::ERROR_INVALID_REQUEST),
                };
                let current = read_limiter_row(&sql)?.unwrap_or_default();
                let (next, decision) = crate::limiter::admit_repair(
                    &current,
                    &request,
                    (Date::now().as_millis() / 86_400_000) as i64,
                    now_seconds(),
                );
                write_limiter_row(&sql, &next)?;
                match decision {
                    crate::limiter::AdmitDecision::Admit { .. } => {
                        json_success(200, &serde_json::json!({"admitted": true}))
                    }
                    crate::limiter::AdmitDecision::SpendCapped => {
                        json_error(429, types::ERROR_RATE_LIMITED)
                    }
                    crate::limiter::AdmitDecision::Busy { .. } => json_error(409, "inactive_hold"),
                }
            }
            LIMITER_RELEASE_PATH => {
                let release_request: LimiterReleaseRequest = match serde_json::from_str(&body) {
                    Ok(request) => request,
                    Err(_) => return json_error(400, types::ERROR_INVALID_REQUEST),
                };
                let current = read_limiter_row(&sql)?.unwrap_or_default();
                let next = crate::limiter::release(&current, &release_request.job_id);
                write_limiter_row(&sql, &next)?;
                json_success(200, &serde_json::json!({ "message": "released" }))
            }
            _ => json_error(404, "not_found"),
        }
    }
}

impl TranscriptionUsageLimiter {
    /// One-time move of the pass-0 KV-style state into the SQL row so a
    /// deploy loses neither the active slot nor the day's spend. Idempotent
    /// under interleaving: the row is re-checked after the await and every
    /// racer migrates the same legacy value.
    async fn migrate_legacy_limiter_state(&self, sql: &worker::SqlStorage) -> Result<()> {
        let storage = self.state.storage();
        let legacy = match storage.get::<String>("limiter").await? {
            Some(raw) => decode_limiter_state(&raw)?,
            None => crate::limiter::LimiterState::default(),
        };
        if read_limiter_row(sql)?.is_some() {
            return Ok(());
        }
        write_limiter_row(sql, &legacy)
    }
}

#[derive(serde::Deserialize)]
struct LimiterPayloadRow {
    payload: String,
}

fn read_limiter_row(sql: &worker::SqlStorage) -> Result<Option<crate::limiter::LimiterState>> {
    let rows: Vec<LimiterPayloadRow> = sql
        .exec("SELECT payload FROM limiter_state WHERE id = 1", None)?
        .to_array()?;
    match rows.into_iter().next() {
        Some(row) => decode_limiter_state(&row.payload).map(Some),
        None => Ok(None),
    }
}

fn decode_limiter_state(payload: &str) -> Result<crate::limiter::LimiterState> {
    crate::limiter::decode_state(payload).map_err(|_| {
        worker::console_error!("limiter state decode failure");
        worker::Error::RustError("limiter state decode failure".to_string())
    })
}

fn write_limiter_row(sql: &worker::SqlStorage, state: &crate::limiter::LimiterState) -> Result<()> {
    sql.exec(
        "INSERT INTO limiter_state (id, payload) VALUES (1, ?) \
         ON CONFLICT(id) DO UPDATE SET payload = excluded.payload",
        vec![worker::SqlStorageValue::String(serde_json::to_string(
            state,
        )?)],
    )?;
    Ok(())
}
