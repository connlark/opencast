//! Pure job state machine pieces: persisted record shape, state vocabulary,
//! deadlines, identity matching, and the retry-audio ceiling. Everything here
//! is host-testable; the Durable Object in `job_do.rs` executes it.

use std::collections::BTreeMap;

use serde::{Deserialize, Serialize};

use crate::ai::AiFailureClass;
use crate::types::SourceIdentity;

pub const JOB_BINDING: &str = "TRANSCRIPTION_JOB";

pub const STATE_CREATED: &str = "created";
pub const STATE_STAGING_ORIGIN: &str = "staging_origin";
pub const STATE_WAITING_FOR_DEVICE_SOURCE: &str = "waiting_for_device_source";
pub const STATE_SOURCE_MATCHED: &str = "source_matched";
pub const STATE_EXACT_UPLOAD_REQUIRED: &str = "exact_upload_required";
pub const STATE_EXACT_UPLOADING: &str = "exact_uploading";
pub const STATE_PROBING: &str = "probing";
pub const STATE_AWAITING_CREDITS: &str = "awaiting_credits";
pub const STATE_RESERVED: &str = "reserved";
pub const STATE_CHUNKING: &str = "chunking";
pub const STATE_TRANSCRIBING: &str = "transcribing";
pub const STATE_STITCHING: &str = "stitching";
pub const STATE_DETECTING_ADS: &str = "detecting_ads";
pub const STATE_RESULT_READY: &str = "result_ready";
pub const STATE_DELIVERED: &str = "delivered";
pub const STATE_ACKNOWLEDGED: &str = "acknowledged";
pub const STATE_CANCELLING: &str = "cancelling";
pub const STATE_CANCELLED: &str = "cancelled";
pub const STATE_FAILED: &str = "failed";

/// Every job state, in rough lifecycle order. When adding a `STATE_*`
/// constant, add it here too: `storage`'s classification tests force an
/// explicit decision about whether the new state counts against
/// `MAX_ACTIVE_JOBS_PER_ACCOUNT` (`ACTIVE_JOB_COUNT_SQL`) instead of letting
/// it silently default to active and rate-limit the account. The state
/// strings are also repeated literally in
/// `migrations/0005_index_stale_job_sweeper.sql` (SQLite cannot reference
/// Rust constants, and the applied migration stays untouched); storage's
/// byte-identity test keeps the Rust-side SQL pinned to those predicates.
pub const ALL_STATES: [&str; 19] = [
    STATE_CREATED,
    STATE_STAGING_ORIGIN,
    STATE_WAITING_FOR_DEVICE_SOURCE,
    STATE_SOURCE_MATCHED,
    STATE_EXACT_UPLOAD_REQUIRED,
    STATE_EXACT_UPLOADING,
    STATE_PROBING,
    STATE_AWAITING_CREDITS,
    STATE_RESERVED,
    STATE_CHUNKING,
    STATE_TRANSCRIBING,
    STATE_STITCHING,
    STATE_DETECTING_ADS,
    STATE_RESULT_READY,
    STATE_DELIVERED,
    STATE_ACKNOWLEDGED,
    STATE_CANCELLING,
    STATE_CANCELLED,
    STATE_FAILED,
];

pub const CHUNK_SECONDS: f64 = 300.0;
pub const OVERLAP_SECONDS: f64 = 2.0;
pub const STEP_SECONDS: f64 = 298.0;

/// Per-chunk raw-byte ceiling, derived from the format: MPEG Layer III tops
/// out at 320 kbps, so no legal 300 s chunk can exceed ~12.01 MB. The model
/// accepts far larger inputs (probe record in the README); the binding
/// constraint is isolate memory, handled by `chunk_ai_concurrency`.
pub const MAX_CHUNK_RAW_BYTES: i64 = 12_800 * 1024;

/// What the container is asked to keep chunks under — still the old 5 MiB.
/// The native walker knows every chunk's size at plan time; the container
/// only reports sizes after writing, so a container wave must assume a bound.
pub const CONTAINER_MAX_CHUNK_RAW_BYTES: i64 = 5 * 1024 * 1024;

/// Raw audio a job may hold in flight across concurrent AI calls. Each chunk
/// is briefly resident ~3x (audio bytes, base64, binding copy) against a
/// 128 MB isolate shared by DOs of the class. Two envelope-width chunks
/// (25 MiB, ~75 MB peak resident) replaced the long-proven 4x5 MiB point:
/// span reads removed the R2 chunk copies, the isolate is the only real
/// constraint left, and one wave still stays under it with headroom.
/// Confirm live isolate memory on the first top-bitrate dev-lane job
/// whenever this changes.
pub const MAX_CHUNK_BYTES_IN_FLIGHT: i64 = 2 * MAX_CHUNK_RAW_BYTES;

/// Wave width that keeps in-flight audio inside `MAX_CHUNK_BYTES_IN_FLIGHT`:
/// ordinary bitrates run the configured width, 320 kbps steps down to 2.
pub fn chunk_ai_concurrency(max_chunk_bytes: i64, configured: u32) -> u32 {
    if max_chunk_bytes <= 0 {
        return configured;
    }
    let affordable = (MAX_CHUNK_BYTES_IN_FLIGHT / max_chunk_bytes).clamp(1, i64::from(u32::MAX));
    configured.min(affordable as u32).max(1)
}

/// Bounded presigned-URL batches.
pub const UPLOAD_MAX_PARTS_PER_BATCH: usize = 8;
/// R2's S3 surface caps multipart uploads at 10,000 parts; the 512 MiB cap
/// with 16 MiB parts stays ≤ 32, so anything past u16 is malformed.
pub const UPLOAD_MAX_PART_COUNT: i64 = 10_000;

/// Uniform-part geometry for the exact-device upload:
/// every non-final part is exactly `part_bytes`; the final part is the
/// remainder. Returns None when the byte count can't form a valid upload.
pub fn upload_part_count(byte_count: i64, part_bytes: i64) -> Option<u16> {
    if byte_count <= 0 || part_bytes <= 0 {
        return None;
    }
    let count = (byte_count + part_bytes - 1) / part_bytes;
    if count > UPLOAD_MAX_PART_COUNT {
        return None;
    }
    u16::try_from(count).ok()
}

/// Exact byte range of one 1-based part under the uniform geometry.
pub fn upload_part_range(byte_count: i64, part_bytes: i64, part_number: u16) -> Option<(i64, i64)> {
    let count = upload_part_count(byte_count, part_bytes)?;
    if part_number == 0 || part_number > count {
        return None;
    }
    let start = (i64::from(part_number) - 1) * part_bytes;
    let end = (start + part_bytes).min(byte_count);
    Some((start, end))
}

pub fn is_terminal(state: &str) -> bool {
    matches!(state, STATE_ACKNOWLEDGED | STATE_CANCELLED | STATE_FAILED)
}

pub fn is_cancellable(state: &str) -> bool {
    !is_terminal(state) && state != STATE_CANCELLING
}

/// Why a state transition must be refused (cancel/reset safety pass): the
/// Durable Object's input gate stays open across subrequest awaits, so a
/// `/cancel` can run its terminal cleanup while a step is parked mid-await.
/// The resumed step must never mutate a record the terminal path owns.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TransitionRefusal {
    /// The record reached a terminal state; its cleanup (prefix deletes,
    /// alarm delete, release) already ran or is authoritative.
    Terminal,
    /// A cancel is mid-flight; its inline `finish_terminal` finishes the job.
    Cancelling,
}

/// A live record accepts transitions; a terminal or cancelling one refuses.
pub fn transition_refusal(state: &str) -> Option<TransitionRefusal> {
    if is_terminal(state) {
        Some(TransitionRefusal::Terminal)
    } else if state == STATE_CANCELLING {
        Some(TransitionRefusal::Cancelling)
    } else {
        None
    }
}

/// Bounded budget for the credit seam's reserve and settle calls (the
/// `CREDIT_RELEASE_MAX_ATTEMPTS` shape, prerelease audit §27): the first
/// attempt plus three alarm retries. `probing` and `stitching` carry no
/// state deadline, so a seam that fails persistently (binding
/// misconfigured, PurchaseWorker down) used to re-arm the alarm forever —
/// re-walking the whole native probe or the settle each turn.
///
/// What exhaustion does differs per call. A reserve that never lands has
/// charged nothing, so the job fails with the internal code and the app
/// falls back on-device. A settle is different (2026-09-04 review): the
/// ledger may have committed it and lost only the response, and releasing
/// a settled reservation is a no-op that keeps the charge — so failing the
/// job there would delete a transcript the customer paid for. Settle
/// exhaustion instead publishes the result with `credit_settle_pending`
/// and the settle is retried from the result states and the terminal path.
pub const CREDIT_CALL_MAX_ATTEMPTS: u32 = 4;

/// True once `attempts` failed reserve/settle calls in the current state
/// (the latest included) exhaust the budget: a reserve fails the job, a
/// settle is deferred (see `CREDIT_CALL_MAX_ATTEMPTS`), instead of retrying.
pub fn credit_call_exhausted(attempts: u32) -> bool {
    attempts >= CREDIT_CALL_MAX_ATTEMPTS
}

/// What the stranded-job repair (2026-08-19) may do to a record that has no
/// alarm armed. The invariant it enforces: every non-terminal, non-cancelling
/// record has an alarm; a terminal record only when a credit release or a
/// deferred settle is still pending (RTW-5, `JobRecord::credit_op_pending`). The Durable Object decides *whether* the record is
/// stranded (`get_alarm` plus its in-flight marker); this decides *what* the
/// repair may do, per state.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum StrandRepair {
    /// Re-arm a zero-delay alarm and let `advance()` re-derive the deadline
    /// or retry idempotently. Never fails the job: parked states hold nothing
    /// that a fail would clean up, and the two result states plus
    /// `detecting_ads` hold a settled, charged result that a lost TTL alarm
    /// must not destroy.
    Rearm,
    /// Active work whose alarm turn died: re-arm once, and if the same state
    /// strands again fail cleanly with the internal code (reservation and
    /// limiter released, prefixes deleted) so the app shows the failure card
    /// and on-device fallback instead of an endless retry storm.
    RearmOnceThenFail,
}

/// True while "no alarm set" on an instance that armed one still reads as
/// "due and being dispatched" rather than stranded: within `grace_millis` of
/// the arm itself, or of the armed alarm's due time. The platform consumes a
/// due alarm (`getAlarm` → null) before its handler starts, and for an alarm
/// armed with a delay longer than the grace (a chunk retry backoff, the
/// limiter's busy pacing, a credit retry) only the due time covers that gap.
/// The due window is two-sided because the caller's clock is the time of its
/// own last I/O and can trail the timer that consumed the alarm. An alarm
/// that vanished well before it was due, outside the arm grace, is still
/// stranded.
pub fn alarm_dispatch_pending(
    now_millis: i64,
    armed_at_millis: i64,
    due_at_millis: i64,
    grace_millis: i64,
) -> bool {
    now_millis.saturating_sub(armed_at_millis) < grace_millis
        || now_millis.saturating_sub(due_at_millis).saturating_abs() < grace_millis
}

/// Classifies `state` for the stranded-job repair; `None` means the record is
/// allowed to sit with no alarm (a settled terminal record, or a cancel whose
/// inline `finish_terminal` — retried by the client — owns the record).
pub fn strand_repair(state: &str, credit_op_pending: bool) -> Option<StrandRepair> {
    match state {
        STATE_ACKNOWLEDGED | STATE_CANCELLED | STATE_FAILED => {
            credit_op_pending.then_some(StrandRepair::Rearm)
        }
        STATE_CANCELLING => None,
        STATE_WAITING_FOR_DEVICE_SOURCE
        | STATE_EXACT_UPLOAD_REQUIRED
        | STATE_EXACT_UPLOADING
        | STATE_AWAITING_CREDITS
        | STATE_DETECTING_ADS
        | STATE_RESULT_READY
        | STATE_DELIVERED => Some(StrandRepair::Rearm),
        STATE_CREATED | STATE_STAGING_ORIGIN | STATE_SOURCE_MATCHED | STATE_PROBING
        | STATE_RESERVED | STATE_CHUNKING | STATE_TRANSCRIBING | STATE_STITCHING => {
            Some(StrandRepair::RearmOnceThenFail)
        }
        // Unknown state strings never reach a persisted record; refusing to
        // repair is the conservative choice.
        _ => None,
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct ChunkRef {
    pub index: u32,
    pub key: String,
    pub requested_start_seconds: f64,
    pub actual_duration_seconds: f64,
    /// Valid source interval carried durably from the verified media manifest.
    #[serde(default)]
    pub valid_start_seconds: f64,
    #[serde(default)]
    pub valid_end_seconds: f64,
    pub byte_count: i64,
    pub sha256: String,
}

/// Per-chunk fan-out state: scheduling truth for the bounded wave
/// driver plus content-free AI timing telemetry (indices and epoch seconds
/// only). Pass-0 records carry none of this; `init_chunk_work` migrates
/// their `next_chunk_index` walk position.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct ChunkWork {
    pub index: u32,
    #[serde(default)]
    pub completed: bool,
    /// Total failed AI attempts, retained for telemetry and fake-AI sequencing.
    #[serde(default)]
    pub failed_attempts: u32,
    /// Legacy records have no per-class history. Start fresh class budgets
    /// instead of attributing their mixed total to either failure class.
    #[serde(default)]
    pub retryable_failed_attempts: u32,
    #[serde(default)]
    pub decode_rejected_attempts: u32,
    /// First AI attempt start / successful attempt end, epoch seconds.
    #[serde(default)]
    pub ai_started_at: Option<i64>,
    #[serde(default)]
    pub ai_ended_at: Option<i64>,
    /// Per-chunk retry backoff: the chunk sits out waves until this passes,
    /// without blocking its siblings.
    #[serde(default)]
    pub retry_not_before: Option<i64>,
    /// The UTC day, as the limiter counts it, of a failed attempt that billed
    /// nothing; the chunk's next attempt that day rides that day's charge.
    #[serde(default)]
    pub spend_carried_day: Option<i64>,
}

impl ChunkWork {
    /// Record one failure and return the count for its class's attempt cap.
    pub fn record_ai_failure(&mut self, class: AiFailureClass) -> u32 {
        self.failed_attempts = self.failed_attempts.saturating_add(1);
        let attempts = match class {
            AiFailureClass::Retryable => &mut self.retryable_failed_attempts,
            AiFailureClass::DecodeRejected => &mut self.decode_rejected_attempts,
            AiFailureClass::Fatal => return self.failed_attempts,
        };
        *attempts = attempts.saturating_add(1);
        *attempts
    }

    pub fn carry_spend(&mut self, unbilled: bool, attempt_started_at: i64) {
        self.spend_carried_day = unbilled.then(|| attempt_started_at.div_euclid(86_400));
    }

    pub fn spend_carried_on(&self, now: i64) -> bool {
        self.spend_carried_day == Some(now.div_euclid(86_400))
    }
}

/// Overlap-driver selection: chunks the container has
/// already written to R2, minus everything excluded (completed, in flight,
/// or already attempted this turn), capacity-capped and budgeted against the
/// retry-audio ceiling at the requested chunk duration — actual durations
/// arrive only with the final manifest, so the estimate is conservative.
pub fn select_overlap(
    discovered: &std::collections::BTreeSet<u32>,
    excluded: &std::collections::BTreeSet<u32>,
    capacity: u32,
    budgeted_audio_seconds: f64,
    ceiling_seconds: f64,
) -> Vec<u32> {
    let mut issue = Vec::new();
    let mut budgeted = budgeted_audio_seconds;
    for &index in discovered {
        if issue.len() as u32 >= capacity {
            break;
        }
        if excluded.contains(&index) {
            continue;
        }
        if budgeted + CHUNK_SECONDS > ceiling_seconds {
            break;
        }
        budgeted += CHUNK_SECONDS;
        issue.push(index);
    }
    issue
}

/// Fresh per-chunk work state; indices below `completed_below` are marked
/// done so an in-flight pass-0 record (sequential `next_chunk_index` walk)
/// resumes exactly where it stopped.
pub fn init_chunk_work(chunk_count: u32, completed_below: u32) -> Vec<ChunkWork> {
    (0..chunk_count)
        .map(|index| ChunkWork {
            index,
            completed: index < completed_below,
            failed_attempts: 0,
            retryable_failed_attempts: 0,
            decode_rejected_attempts: 0,
            ai_started_at: None,
            ai_ended_at: None,
            retry_not_before: None,
            spend_carried_day: None,
        })
        .collect()
}

/// What the wave driver should do this alarm turn.
#[derive(Debug, Clone, PartialEq)]
pub enum WaveSelection {
    /// Every chunk is transcribed; move to stitching.
    Complete,
    /// Issue these chunk indices now (lowest first, at most `concurrency`).
    Issue(Vec<u32>),
    /// All pending chunks are backing off; re-run the alarm at this time.
    WaitUntil(i64),
    /// The next runnable chunk cannot fit under the retry-audio ceiling:
    /// the service-spend cap ends the job (never a customer charge).
    ExceedsRetryCeiling,
}

/// Pure wave selection (A2): pick up to `concurrency` pending chunks whose
/// backoff has elapsed, budgeting `requested_audio_seconds` plus everything
/// issued in this wave against the retry-audio ceiling. `concurrency` 1
/// reproduces the pass-0 sequential walk: lowest pending index, one at a
/// time, identical ceiling arithmetic.
pub fn select_wave(
    chunk_work: &[ChunkWork],
    chunk_durations: &[f64],
    concurrency: u32,
    requested_audio_seconds: f64,
    ceiling_seconds: f64,
    now: i64,
) -> WaveSelection {
    let pending: Vec<&ChunkWork> = chunk_work.iter().filter(|work| !work.completed).collect();
    if pending.is_empty() {
        return WaveSelection::Complete;
    }
    let runnable: Vec<&ChunkWork> = pending
        .iter()
        .copied()
        .filter(|work| work.retry_not_before.is_none_or(|at| at <= now))
        .collect();
    if runnable.is_empty() {
        let earliest = pending
            .iter()
            .filter_map(|work| work.retry_not_before)
            .min()
            .unwrap_or(now);
        return WaveSelection::WaitUntil(earliest);
    }

    let mut issue = Vec::new();
    let mut budgeted = requested_audio_seconds;
    for work in runnable {
        if issue.len() as u32 >= concurrency.max(1) {
            break;
        }
        let duration = chunk_durations
            .get(work.index as usize)
            .copied()
            .unwrap_or_default();
        if budgeted + duration > ceiling_seconds {
            // Same rule as the pass-0 walk: the chunk that would cross the
            // ceiling is never issued. If it is the first runnable chunk the
            // job cannot finish; otherwise the trimmed wave runs and the next
            // turn re-evaluates with real (not estimated) spend.
            if issue.is_empty() {
                return WaveSelection::ExceedsRetryCeiling;
            }
            break;
        }
        budgeted += duration;
        issue.push(work.index);
    }
    WaveSelection::Issue(issue)
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct JobRecord {
    pub job_id: String,
    pub account_id: String,
    pub episode_id: String,
    pub state: String,
    pub created_at: i64,
    pub updated_at: i64,
    #[serde(default)]
    pub language_code: Option<String>,
    #[serde(default)]
    pub declared_duration_seconds: Option<f64>,
    /// AES-GCM ciphertext (base64 nonce||ct) of the enclosure URL; cleared as
    /// soon as backend staging finishes. Only the keyed URL hash survives in
    /// diagnostics.
    #[serde(default)]
    pub enclosure_url_ciphertext: Option<String>,
    #[serde(default)]
    pub device_identity: Option<SourceIdentity>,
    #[serde(default)]
    pub server_sha256: Option<String>,
    #[serde(default)]
    pub server_byte_count: Option<i64>,
    /// Identity recomputed by the media probe from the exact R2 object that
    /// defines the canonical duration and all chunks.
    #[serde(default)]
    pub canonical_source_sha256: Option<String>,
    #[serde(default)]
    pub canonical_source_byte_count: Option<i64>,
    #[serde(default)]
    pub canonical_duration_seconds: Option<f64>,
    #[serde(default)]
    pub reserved_seconds: Option<i64>,
    #[serde(default)]
    pub chunks: Vec<ChunkRef>,
    #[serde(default)]
    pub chunk_manifest_sha256: Option<String>,
    #[serde(default)]
    pub chunk_audio_profile: Option<String>,
    /// Containerless copy plan from the native probe. Present only when
    /// the object is inside the supported subset; its absence is what
    /// routes chunking back to the ffmpeg container. Bound to the exact
    /// source hash and R2 etag the plan was computed from.
    #[serde(default)]
    pub native_plan: Option<crate::native_media::NativePlan>,
    /// Source hash the native walker already refused, so container-probe
    /// retries don't re-walk the same immutable bytes.
    #[serde(default)]
    pub native_declined_source_sha256: Option<String>,
    /// Pass-0 walk position, kept as a completed-count mirror so old records
    /// decode and old readers stay coherent; `chunk_work` is the pass-0.5
    /// scheduling truth.
    #[serde(default)]
    pub next_chunk_index: u32,
    /// Pass-0 per-current-chunk retry counter; superseded by
    /// `chunk_work[i].failed_attempts` but kept for record compatibility.
    #[serde(default)]
    pub current_chunk_attempts: u32,
    #[serde(default)]
    pub chunk_work: Vec<ChunkWork>,
    /// Content-free phase telemetry: first entry into
    /// each state, epoch seconds. Never URLs, titles, hashes, or text.
    #[serde(default)]
    pub phase_timestamps: BTreeMap<String, i64>,
    /// Retryable media-worker attempts (probe or chunk) for the current step;
    /// covers container cold starts without burning the job.
    #[serde(default)]
    pub media_attempts: u32,
    /// Audio seconds requested from the model so far, including retries; the
    /// per-job ceiling caps service spend without ever charging the customer.
    #[serde(default)]
    pub requested_audio_seconds: f64,
    /// Audio seconds durably reserved for gap-repair retries, including
    /// uncertain calls and admissions. Never refunded after a reset. Kept
    /// apart from `requested_audio_seconds` so repairs never push a job into
    /// the retry ceiling; capped by `gap_repair::job_audio_cap_seconds`.
    #[serde(default)]
    pub gap_repair_audio_seconds: f64,
    #[serde(default)]
    pub gap_repair_attempts: Vec<crate::repair_budget::Attempt>,
    #[serde(default)]
    pub gap_repair_deadlines: BTreeMap<u32, i64>,
    /// Last durable queue snapshot returned by the global limiter. Polling
    /// only reads these fields; one denied alarm turn writes them together.
    #[serde(default)]
    pub queued_since: Option<i64>,
    #[serde(default)]
    pub queue_position: Option<u32>,
    #[serde(default)]
    pub queue_wait_seconds: Option<u32>,
    #[serde(default)]
    pub result_key: Option<String>,
    #[serde(default)]
    pub normalized_transcript_sha256: Option<String>,
    #[serde(default)]
    pub error_code: Option<String>,
    #[serde(default)]
    pub error_message: Option<String>,
    #[serde(default)]
    pub state_deadline_at: Option<i64>,
    #[serde(default)]
    pub cleanup_complete: bool,
    /// RTW-5 backstop: a terminal path failed to release the credit
    /// reservation. The alarm retries a bounded number of times
    /// (`credit_release_attempts` counts failures, the terminal-path
    /// attempt included) before abandoning with the
    /// `credit_release_abandoned` counter as the operator signal. Additive
    /// `#[serde(default)]`: old records deserialize unchanged.
    #[serde(default)]
    pub credit_release_pending: bool,
    #[serde(default)]
    pub credit_release_attempts: u32,
    /// Deferred settle (2026-09-04): the stitch published the result but
    /// its settle budget ran out, and a settle whose response was lost may
    /// already have charged. The result states retry the settle under the
    /// per-state `credit_call_attempts` budget; the terminal path settles
    /// (never releases) while this is set, and its alarm retries under
    /// `credit_release_attempts` before `credit_settle_abandoned` frees the
    /// hold. Additive `#[serde(default)]`: old records decode with false.
    #[serde(default)]
    pub credit_settle_pending: bool,
    /// Failed reserve/settle calls in the current state (audit §27); the
    /// alarm retries until `credit_call_exhausted`, then fails the job.
    /// Reset to 0 on every state transition. Additive `#[serde(default)]`.
    #[serde(default)]
    pub credit_call_attempts: u32,
    /// Stranded-job repairs applied in the current state (2026-08-19): a live
    /// active-work record found with no alarm is re-armed once; a second
    /// strand in the same state fails the job. Reset to 0 on every state
    /// transition, so progress earns a fresh repair. Additive
    /// `#[serde(default)]`: old records decode with 0.
    #[serde(default)]
    pub stranded_repairs: u32,
    /// Create-time policy rejection of the enclosure URL (http, userinfo,
    /// IP-literal, unusual port, forbidden host): the server never fetches;
    /// the job goes straight to the exact-device upload path.
    #[serde(default)]
    pub origin_unsafe: bool,
    /// R2 multipart upload id for `uploads/<job>/source`; present from
    /// upload/start until complete/abort.
    #[serde(default)]
    pub upload_id: Option<String>,
    #[serde(default)]
    pub upload_part_size_bytes: Option<i64>,
    #[serde(default)]
    pub upload_part_count: Option<u16>,
    /// The multipart complete succeeded and the object is awaiting (or has
    /// passed) identity re-verification; the probe/chunk pipeline reads the
    /// `uploads/` key instead of `raw/`.
    #[serde(default)]
    pub upload_completed: bool,
    /// Chained cloud ad detection (first create wins on dedupe). The three
    /// content-bearing companions are optional, never logged, and erased
    /// with the record.
    #[serde(default)]
    pub ad_analysis_requested: bool,
    #[serde(default)]
    pub podcast_id: Option<String>,
    #[serde(default)]
    pub episode_title: Option<String>,
    #[serde(default)]
    pub podcast_title: Option<String>,
    /// Fingerprint-keyed AdAnalysis job id once a submit was accepted; the
    /// poll target. Cleared on a 404 so the next turn resubmits (attach-
    /// idempotent server-side).
    #[serde(default)]
    pub ad_analysis_job_id: Option<String>,
    #[serde(default)]
    pub ad_analysis_attempts: u32,
    #[serde(default)]
    pub ad_analysis_submitted_at: Option<i64>,
    /// Media request profile the app declared on create; `None` for app
    /// versions that predate the declaration and for records created before
    /// it existed. Recorded only: every job fetches with
    /// `origin::MEDIA_USER_AGENT`.
    /// Additive `#[serde(default)]`: old records decode with `None`.
    #[serde(default)]
    pub media_profile: Option<u32>,
}

impl JobRecord {
    /// A terminal record may carry exactly one piece of alarm work: a
    /// pending credit release (RTW-5) or a deferred settle (2026-09-04).
    pub fn credit_op_pending(&self) -> bool {
        self.credit_release_pending || self.credit_settle_pending
    }

    #[allow(clippy::too_many_arguments)]
    pub fn created(
        job_id: String,
        account_id: String,
        episode_id: String,
        language_code: Option<String>,
        declared_duration_seconds: Option<f64>,
        enclosure_url_ciphertext: Option<String>,
        device_identity: Option<SourceIdentity>,
        now: i64,
    ) -> Self {
        Self {
            job_id,
            account_id,
            episode_id,
            state: STATE_CREATED.to_string(),
            created_at: now,
            updated_at: now,
            language_code,
            declared_duration_seconds,
            enclosure_url_ciphertext,
            device_identity,
            server_sha256: None,
            server_byte_count: None,
            canonical_source_sha256: None,
            canonical_source_byte_count: None,
            canonical_duration_seconds: None,
            reserved_seconds: None,
            chunks: Vec::new(),
            chunk_manifest_sha256: None,
            chunk_audio_profile: None,
            native_plan: None,
            native_declined_source_sha256: None,
            next_chunk_index: 0,
            current_chunk_attempts: 0,
            chunk_work: Vec::new(),
            phase_timestamps: BTreeMap::from([(STATE_CREATED.to_string(), now)]),
            media_attempts: 0,
            requested_audio_seconds: 0.0,
            gap_repair_audio_seconds: 0.0,
            gap_repair_attempts: Vec::new(),
            gap_repair_deadlines: BTreeMap::new(),
            queued_since: None,
            queue_position: None,
            queue_wait_seconds: None,
            result_key: None,
            normalized_transcript_sha256: None,
            error_code: None,
            error_message: None,
            state_deadline_at: None,
            cleanup_complete: false,
            credit_release_pending: false,
            credit_release_attempts: 0,
            credit_settle_pending: false,
            credit_call_attempts: 0,
            stranded_repairs: 0,
            origin_unsafe: false,
            upload_id: None,
            upload_part_size_bytes: None,
            upload_part_count: None,
            upload_completed: false,
            ad_analysis_requested: false,
            podcast_id: None,
            episode_title: None,
            podcast_title: None,
            ad_analysis_job_id: None,
            ad_analysis_attempts: 0,
            ad_analysis_submitted_at: None,
            media_profile: None,
        }
    }

    /// Where the verified source bytes live: the exact-device upload key once
    /// a completed upload owns the job's source, the staged raw key otherwise.
    pub fn source_object_key(&self) -> String {
        if self.upload_completed {
            r2_upload_key(&self.job_id)
        } else {
            r2_raw_key(&self.job_id)
        }
    }

    /// Keyed by hash rather than a bare flag: a re-staged or re-uploaded
    /// source is different bytes and gets walked on its own merits.
    pub fn native_already_declined(&self) -> bool {
        match (
            self.native_declined_source_sha256.as_deref(),
            self.device_identity.as_ref(),
        ) {
            (Some(declined), Some(identity)) => declined.eq_ignore_ascii_case(&identity.sha256),
            _ => false,
        }
    }

    /// Exact chunk geometry when the job has any: the durable manifest's
    /// widest chunk, else the stored native plan's. `None` before either
    /// exists so each caller picks its own pre-plan stand-in — the driver
    /// assumes the container ceiling, ETA projects provisional geometry
    /// first — from this one chain, so they cannot desynchronize.
    pub fn exact_max_chunk_bytes(&self) -> Option<i64> {
        self.chunks
            .iter()
            .map(|chunk| chunk.byte_count)
            .max()
            .or_else(|| {
                self.native_plan
                    .as_ref()
                    .and_then(|plan| plan.chunks.iter().map(|chunk| chunk.byte_count).max())
            })
    }

    /// Widest chunk a wave may have to hold, answerable *before* the
    /// manifest exists — the wave driver picks its width while chunking
    /// is still running, when `chunks` is empty. Manifest, else the native
    /// plan (exact at probe time), else the container's ceiling.
    pub fn planned_max_chunk_bytes(&self) -> i64 {
        self.exact_max_chunk_bytes()
            .unwrap_or(CONTAINER_MAX_CHUNK_RAW_BYTES)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum IdentityComparison {
    Waiting,
    Matched,
    Mismatched,
}

/// Exact-byte rule: equal SHA-256 and equal byte count, nothing less. Headers
/// never substitute for the hash.
pub fn compare_identities(
    device: Option<&SourceIdentity>,
    server_sha256: Option<&str>,
    server_byte_count: Option<i64>,
) -> IdentityComparison {
    let (Some(device), Some(server_sha256), Some(server_byte_count)) =
        (device, server_sha256, server_byte_count)
    else {
        return IdentityComparison::Waiting;
    };
    if device.sha256.eq_ignore_ascii_case(server_sha256) && device.byte_count == server_byte_count {
        IdentityComparison::Matched
    } else {
        IdentityComparison::Mismatched
    }
}

/// Billing unit: exact canonical duration rounded up to the next whole second.
pub fn reserved_seconds_for_duration(canonical_duration_seconds: f64) -> Option<i64> {
    if !canonical_duration_seconds.is_finite() || canonical_duration_seconds <= 0.0 {
        return None;
    }
    Some(canonical_duration_seconds.ceil() as i64)
}

/// Per-job requested-audio ceiling including retries:
/// `max(1.20 × canonical, canonical + 2 × chunk duration)` plus the planned
/// overlap baseline. The floor exists because one fully retried chunk on a
/// short episode legitimately exceeds a bare 1.20 multiplier.
pub fn retry_audio_ceiling_seconds(canonical_duration_seconds: f64, chunk_count: u32) -> f64 {
    let overlap_baseline = OVERLAP_SECONDS * chunk_count.saturating_sub(1) as f64;
    (1.20 * canonical_duration_seconds).max(canonical_duration_seconds + 2.0 * CHUNK_SECONDS)
        + overlap_baseline
}

/// Per-state deadline in seconds, if the state has one (parent plan decision:
/// every waiting state drives normal cancellation on expiry). The two upload
/// states carry their own deadlines and take them from
/// config at the transition site.
pub fn state_deadline_seconds(
    state: &str,
    staging_origin_deadline: i64,
    waiting_for_device_source_deadline: i64,
    awaiting_credits_deadline: i64,
) -> Option<i64> {
    match state {
        STATE_CREATED | STATE_STAGING_ORIGIN => Some(staging_origin_deadline),
        STATE_WAITING_FOR_DEVICE_SOURCE => Some(waiting_for_device_source_deadline),
        STATE_AWAITING_CREDITS => Some(awaiting_credits_deadline),
        _ => None,
    }
}

/// Minimal UTC epoch-to-ISO8601 (no external time dependency); Howard
/// Hinnant's civil_from_days.
pub fn iso8601(epoch_seconds: i64) -> String {
    let days = epoch_seconds.div_euclid(86_400);
    let secs = epoch_seconds.rem_euclid(86_400);
    let z = days + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z.rem_euclid(146_097);
    let yoe = (doe - doe / 1_460 + doe / 36_524 - doe / 146_096) / 365;
    let year = yoe + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let day = doy - (153 * mp + 2) / 5 + 1;
    let month = if mp < 10 { mp + 3 } else { mp - 9 };
    let year = if month <= 2 { year + 1 } else { year };
    format!(
        "{year:04}-{month:02}-{day:02}T{:02}:{:02}:{:02}Z",
        secs / 3600,
        (secs % 3600) / 60,
        secs % 60
    )
}

pub fn r2_raw_key(job_id: &str) -> String {
    format!("raw/{job_id}/source")
}

pub fn r2_upload_key(job_id: &str) -> String {
    format!("uploads/{job_id}/source")
}

pub fn r2_chunk_prefix(job_id: &str) -> String {
    format!("chunks/{job_id}/")
}

pub fn r2_response_key(job_id: &str, index: u32) -> String {
    format!("responses/{job_id}/{index}.json")
}

pub fn r2_response_prefix(job_id: &str) -> String {
    format!("responses/{job_id}/")
}

pub fn r2_result_key(job_id: &str) -> String {
    format!("results/{job_id}/transcript.json")
}

pub fn job_prefixes(job_id: &str) -> [String; 4] {
    [
        format!("raw/{job_id}/"),
        format!("uploads/{job_id}/"),
        r2_chunk_prefix(job_id),
        r2_response_prefix(job_id),
    ]
}

/// R2 rejects a multipart `complete` unless every non-final part is
/// byte-identical in size, so parts must be sliced to exactly `part_bytes`
/// — flushing the buffer at whatever size the stream crossed the threshold
/// passes `upload_part` but fails `complete` once there are 3+ parts.
pub fn take_full_part(buffer: &mut Vec<u8>, part_bytes: usize) -> Option<Vec<u8>> {
    if buffer.len() < part_bytes {
        return None;
    }
    let rest = buffer.split_off(part_bytes);
    Some(std::mem::replace(buffer, rest))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn identity(sha256: &str, byte_count: i64) -> SourceIdentity {
        SourceIdentity {
            sha256: sha256.to_string(),
            byte_count,
            duration_seconds: None,
            entity_tag: None,
            last_modified: None,
        }
    }

    fn native_plan_chunk(index: u32, byte_count: i64) -> crate::native_media::NativePlanChunk {
        crate::native_media::NativePlanChunk {
            index,
            spans: vec![[0, byte_count as u64]],
            byte_count,
            actual_duration_seconds: CHUNK_SECONDS,
            sha256: Some("ab".repeat(32)),
        }
    }

    fn chunk_ref(index: u32, byte_count: i64) -> ChunkRef {
        ChunkRef {
            index,
            key: format!("chunks/job-1/{index}.mp3"),
            requested_start_seconds: index as f64 * STEP_SECONDS,
            actual_duration_seconds: CHUNK_SECONDS,
            valid_start_seconds: index as f64 * STEP_SECONDS,
            valid_end_seconds: index as f64 * STEP_SECONDS + CHUNK_SECONDS,
            byte_count,
            sha256: "aa".into(),
        }
    }

    #[test]
    fn identity_comparison_requires_both_sides() {
        assert_eq!(
            compare_identities(None, Some("aa"), Some(10)),
            IdentityComparison::Waiting
        );
        assert_eq!(
            compare_identities(Some(&identity("aa", 10)), None, None),
            IdentityComparison::Waiting
        );
        assert_eq!(
            compare_identities(Some(&identity("aa", 10)), Some("AA"), Some(10)),
            IdentityComparison::Matched
        );
        assert_eq!(
            compare_identities(Some(&identity("aa", 10)), Some("aa"), Some(11)),
            IdentityComparison::Mismatched
        );
        assert_eq!(
            compare_identities(Some(&identity("aa", 10)), Some("bb"), Some(10)),
            IdentityComparison::Mismatched
        );
    }

    #[test]
    fn every_legal_mp3_chunk_fits_the_raw_byte_ceiling() {
        // 320 kbps is the top legal Layer III bitrate, and frame granularity
        // can run a 300 s chunk one frame long (observed: 12,001,698 B), so
        // bound at a generous 301 s rather than exactly 300.
        let widest_chunk = 320_000 / 8 * 301;
        assert!(
            MAX_CHUNK_RAW_BYTES > widest_chunk,
            "ceiling {MAX_CHUNK_RAW_BYTES} must clear {widest_chunk}"
        );
    }

    #[test]
    fn chunk_concurrency_bounds_in_flight_audio_without_touching_ordinary_bitrates() {
        // A 128 kbps five-minute chunk: unchanged from the long-proven point.
        assert_eq!(chunk_ai_concurrency(4_800_679, 4), 4);
        // The old container ceiling exactly: still four wide.
        assert_eq!(chunk_ai_concurrency(5 * 1024 * 1024, 4), 4);
        // Bitrates that used to force a whole-job container fallback. The
        // two-envelope-chunk budget keeps 160 kbps at full width and runs
        // even 320 kbps two wide.
        assert_eq!(chunk_ai_concurrency(6_000_000, 4), 4); // 160 kbps
        assert_eq!(chunk_ai_concurrency(7_201_018, 4), 3); // 192 kbps
        assert_eq!(chunk_ai_concurrency(12_001_698, 4), 2); // 320 kbps

        // Never exceeds the configured width, never reaches zero, and an
        // unmeasured chunk list defers to configuration.
        assert_eq!(chunk_ai_concurrency(1_000, 2), 2);
        assert_eq!(chunk_ai_concurrency(i64::MAX, 4), 1);
        assert_eq!(chunk_ai_concurrency(0, 4), 4);
        assert_eq!(chunk_ai_concurrency(-1, 4), 4);

        // The invariant itself: in-flight audio stays inside the budget.
        for bytes in [1_000_000, 4_800_679, 6_000_000, 9_601_358, 12_800 * 1024] {
            let concurrency = i64::from(chunk_ai_concurrency(bytes, 4));
            assert!(
                concurrency == 1 || concurrency * bytes <= MAX_CHUNK_BYTES_IN_FLIGHT,
                "{bytes} x {concurrency} exceeds the in-flight budget"
            );
        }
    }

    #[test]
    fn wave_width_is_bounded_while_chunking_is_still_running() {
        let mut record = JobRecord::created(
            "job-plan".into(),
            "acct-1".into(),
            "ep-1".into(),
            None,
            None,
            None,
            None,
            1_784_000_000,
        );

        // Nothing known yet: assume the container's ceiling, four wide.
        assert_eq!(
            record.planned_max_chunk_bytes(),
            CONTAINER_MAX_CHUNK_RAW_BYTES
        );
        assert_eq!(chunk_ai_concurrency(record.planned_max_chunk_bytes(), 4), 4);

        // The wave driver sizes its width before the manifest merge, when
        // `chunks` is still empty. The native plan is the only size truth
        // available then, and missing it is what let a 320 kbps job run
        // four 12 MB chunks wide.
        record.native_plan = Some(crate::native_media::NativePlan {
            algorithm_version: 1,
            source_sha256: "aa".into(),
            byte_count: 36_001_959,
            etag: "etag".into(),
            canonical_duration_seconds: 900.049,
            chunks: vec![
                native_plan_chunk(0, 12_001_698),
                native_plan_chunk(1, 12_001_698),
                native_plan_chunk(2, 11_998_563),
            ],
        });
        assert!(record.chunks.is_empty());
        assert_eq!(record.planned_max_chunk_bytes(), 12_001_698);
        assert_eq!(chunk_ai_concurrency(record.planned_max_chunk_bytes(), 4), 2);

        // Once the manifest lands, the measured chunks win over the plan.
        record.chunks = vec![chunk_ref(0, 4_800_679), chunk_ref(1, 4_600_000)];
        assert_eq!(record.planned_max_chunk_bytes(), 4_800_679);
        assert_eq!(chunk_ai_concurrency(record.planned_max_chunk_bytes(), 4), 4);
    }

    #[test]
    fn native_refusal_is_reused_only_for_the_source_it_was_decided_against() {
        let mut record = JobRecord::created(
            "job-native".into(),
            "acct-1".into(),
            "ep-1".into(),
            None,
            None,
            None,
            None,
            1_784_000_000,
        );
        record.device_identity = Some(identity("aa", 10));

        // Nothing refused yet: the walker still gets its pass.
        assert!(!record.native_already_declined());

        // Refused: container-probe retries must not re-walk the same bytes.
        record.native_declined_source_sha256 = Some("AA".into());
        assert!(record.native_already_declined());

        // Different bytes (re-staged or re-uploaded source) are walked again.
        record.device_identity = Some(identity("bb", 10));
        assert!(!record.native_already_declined());

        // A refusal without a pinned identity is never trusted.
        record.device_identity = None;
        assert!(!record.native_already_declined());
    }

    #[test]
    fn reserved_seconds_round_up() {
        assert_eq!(reserved_seconds_for_duration(2040.0), Some(2040));
        assert_eq!(reserved_seconds_for_duration(2039.001), Some(2040));
        assert_eq!(reserved_seconds_for_duration(0.5), Some(1));
        assert_eq!(reserved_seconds_for_duration(0.0), None);
        assert_eq!(reserved_seconds_for_duration(f64::NAN), None);
    }

    #[test]
    fn retry_ceiling_uses_floor_for_short_episodes() {
        // Short episode: floor dominates (canonical + 2 chunks).
        let short = retry_audio_ceiling_seconds(400.0, 2);
        assert!((short - (400.0 + 600.0 + 2.0)).abs() < 1e-9);
        // Long episode: 1.2x dominates.
        let long = retry_audio_ceiling_seconds(12_000.0, 41);
        assert!((long - (14_400.0 + 80.0)).abs() < 1e-9);
    }

    #[test]
    fn deadlines_only_for_waiting_states() {
        assert_eq!(
            state_deadline_seconds(STATE_STAGING_ORIGIN, 1, 2, 3),
            Some(1)
        );
        assert_eq!(
            state_deadline_seconds(STATE_WAITING_FOR_DEVICE_SOURCE, 1, 2, 3),
            Some(2)
        );
        assert_eq!(
            state_deadline_seconds(STATE_AWAITING_CREDITS, 1, 2, 3),
            Some(3)
        );
        assert_eq!(state_deadline_seconds(STATE_TRANSCRIBING, 1, 2, 3), None);
        assert_eq!(state_deadline_seconds(STATE_RESULT_READY, 1, 2, 3), None);
    }

    #[test]
    fn terminal_states() {
        for state in [STATE_ACKNOWLEDGED, STATE_CANCELLED, STATE_FAILED] {
            assert!(is_terminal(state));
            assert!(!is_cancellable(state));
        }
        assert!(!is_terminal(STATE_TRANSCRIBING));
        assert!(is_cancellable(STATE_TRANSCRIBING));
        assert!(!is_cancellable(STATE_CANCELLING));
    }

    #[test]
    fn transition_refusal_classifies_every_state() {
        for state in [STATE_ACKNOWLEDGED, STATE_CANCELLED, STATE_FAILED] {
            assert_eq!(
                transition_refusal(state),
                Some(TransitionRefusal::Terminal),
                "{state} must refuse as terminal"
            );
        }
        assert_eq!(
            transition_refusal(STATE_CANCELLING),
            Some(TransitionRefusal::Cancelling)
        );
        for state in ALL_STATES {
            if is_terminal(state) || state == STATE_CANCELLING {
                continue;
            }
            assert_eq!(
                transition_refusal(state),
                None,
                "{state} must accept transitions"
            );
        }
    }

    #[test]
    fn record_roundtrips_serde_with_defaults() {
        let record = JobRecord::created(
            "job-1".into(),
            "acct-1".into(),
            "ep-1".into(),
            Some("en".into()),
            Some(2040.0),
            None,
            None,
            1_784_000_000,
        );
        let json = serde_json::to_string(&record).expect("serialize");
        let decoded: JobRecord = serde_json::from_str(&json).expect("deserialize");
        assert_eq!(decoded.state, STATE_CREATED);
        assert_eq!(decoded.next_chunk_index, 0);
        assert!(!decoded.cleanup_complete);

        // Older records without new fields still decode.
        let minimal = serde_json::json!({
            "job_id": "job-2",
            "account_id": "acct-1",
            "episode_id": "ep-2",
            "state": "created",
            "created_at": 1,
            "updated_at": 1,
        });
        let decoded: JobRecord = serde_json::from_value(minimal).expect("decode minimal");
        assert_eq!(decoded.chunks.len(), 0);
    }

    #[test]
    fn init_chunk_work_migrates_pass0_walk_position() {
        let fresh = init_chunk_work(3, 0);
        assert_eq!(fresh.len(), 3);
        assert!(fresh
            .iter()
            .all(|work| !work.completed && work.failed_attempts == 0));

        // An in-flight pass-0 record with next_chunk_index = 2 resumes at 2.
        let migrated = init_chunk_work(3, 2);
        assert!(migrated[0].completed);
        assert!(migrated[1].completed);
        assert!(!migrated[2].completed);
    }

    fn work(index: u32, completed: bool, retry_not_before: Option<i64>) -> ChunkWork {
        ChunkWork {
            index,
            completed,
            failed_attempts: 0,
            retryable_failed_attempts: 0,
            decode_rejected_attempts: 0,
            ai_started_at: None,
            ai_ended_at: None,
            retry_not_before,
            spend_carried_day: None,
        }
    }

    #[test]
    fn a_carried_charge_is_honoured_on_its_utc_day_only() {
        let mut chunk = work(0, false, None);
        chunk.carry_spend(true, 1_795_609_349); // 2026-11-25T12:22:29Z
        assert!(chunk.spend_carried_on(1_795_651_199)); // 2026-11-25T23:59:59Z
        assert!(!chunk.spend_carried_on(1_795_651_200)); // 2026-11-26T00:00:00Z
    }

    #[test]
    fn mixed_ai_failures_keep_independent_counts_across_record_round_trips() {
        use AiFailureClass::{DecodeRejected, Fatal, Retryable};

        let mut chunk = work(0, false, None);
        for (class, expected) in [
            (DecodeRejected, 1),
            (DecodeRejected, 2),
            (Retryable, 1),
            (DecodeRejected, 3),
            (Retryable, 2),
        ] {
            assert_eq!(chunk.record_ai_failure(class), expected);
            let json = serde_json::to_string(&chunk).expect("serialize chunk");
            chunk = serde_json::from_str(&json).expect("restore chunk");
        }
        assert_eq!(chunk.failed_attempts, 5);
        assert_eq!(chunk.retryable_failed_attempts, 2);
        assert_eq!(chunk.decode_rejected_attempts, 3);
        assert_eq!(chunk.record_ai_failure(Fatal), 6);
        assert_eq!(chunk.retryable_failed_attempts, 2);
        assert_eq!(chunk.decode_rejected_attempts, 3);
    }

    #[test]
    fn legacy_chunk_totals_do_not_consume_either_class_budget() {
        let mut chunk: ChunkWork = serde_json::from_value(serde_json::json!({
            "index": 0,
            "failed_attempts": 2,
            "retry_not_before": 100,
        }))
        .expect("decode legacy chunk");
        assert_eq!(chunk.failed_attempts, 2);
        assert_eq!(chunk.retryable_failed_attempts, 0);
        assert_eq!(chunk.decode_rejected_attempts, 0);
        assert_eq!(chunk.retry_not_before, Some(100));
        assert_eq!(chunk.record_ai_failure(AiFailureClass::DecodeRejected), 1);
        assert_eq!(chunk.record_ai_failure(AiFailureClass::Retryable), 1);
        assert_eq!(chunk.failed_attempts, 4);
    }

    #[test]
    fn select_wave_complete_when_all_chunks_done() {
        let chunks = vec![work(0, true, None), work(1, true, None)];
        assert_eq!(
            select_wave(&chunks, &[300.0, 300.0], 4, 600.0, 1500.0, 100),
            WaveSelection::Complete
        );
    }

    #[test]
    fn select_wave_caps_at_concurrency_lowest_index_first() {
        let chunks = vec![
            work(0, true, None),
            work(1, false, None),
            work(2, false, None),
            work(3, false, None),
        ];
        let durations = [300.0, 300.0, 300.0, 6.0];
        assert_eq!(
            select_wave(&chunks, &durations, 2, 0.0, 1500.0, 100),
            WaveSelection::Issue(vec![1, 2])
        );
        // Concurrency 1 is the pass-0 walk: one chunk, lowest pending index.
        assert_eq!(
            select_wave(&chunks, &durations, 1, 0.0, 1500.0, 100),
            WaveSelection::Issue(vec![1])
        );
        // A zero from a bad config still issues one chunk.
        assert_eq!(
            select_wave(&chunks, &durations, 0, 0.0, 1500.0, 100),
            WaveSelection::Issue(vec![1])
        );
    }

    #[test]
    fn select_wave_backoff_skips_chunk_without_blocking_siblings() {
        let chunks = vec![
            work(0, false, Some(200)),
            work(1, false, None),
            work(2, false, None),
        ];
        let durations = [300.0, 300.0, 300.0];
        // Chunk 0 is backing off; its siblings run now.
        assert_eq!(
            select_wave(&chunks, &durations, 4, 0.0, 1500.0, 100),
            WaveSelection::Issue(vec![1, 2])
        );
        // Backoff elapsed: chunk 0 rejoins.
        assert_eq!(
            select_wave(&chunks, &durations, 4, 0.0, 1500.0, 200),
            WaveSelection::Issue(vec![0, 1, 2])
        );
    }

    #[test]
    fn select_wave_waits_for_earliest_backoff_when_nothing_runnable() {
        let chunks = vec![work(0, false, Some(250)), work(1, false, Some(180))];
        assert_eq!(
            select_wave(&chunks, &[300.0, 300.0], 4, 0.0, 1500.0, 100),
            WaveSelection::WaitUntil(180)
        );
    }

    #[test]
    fn select_wave_budgets_the_whole_wave_against_the_retry_ceiling() {
        let chunks = vec![
            work(0, false, None),
            work(1, false, None),
            work(2, false, None),
        ];
        let durations = [300.0, 300.0, 300.0];
        // 700 already requested, ceiling 1400: chunks 0 and 1 fit (1300),
        // chunk 2 would cross — the wave is trimmed, never failed.
        assert_eq!(
            select_wave(&chunks, &durations, 4, 700.0, 1400.0, 100),
            WaveSelection::Issue(vec![0, 1])
        );
        // The first runnable chunk crossing the ceiling is the pass-0 fatal.
        assert_eq!(
            select_wave(&chunks, &durations, 4, 1200.0, 1400.0, 100),
            WaveSelection::ExceedsRetryCeiling
        );
        // Boundary: exactly reaching the ceiling is allowed (pass-0 used
        // strict greater-than).
        assert_eq!(
            select_wave(&chunks, &durations, 1, 1100.0, 1400.0, 100),
            WaveSelection::Issue(vec![0])
        );
    }

    #[test]
    fn select_overlap_caps_excludes_and_budgets() {
        use std::collections::BTreeSet;
        let discovered: BTreeSet<u32> = [0, 1, 2, 3, 4].into();
        let none = BTreeSet::new();

        // Capacity cap, lowest index first.
        assert_eq!(
            select_overlap(&discovered, &none, 2, 0.0, 10_000.0),
            vec![0, 1]
        );
        // Exclusions (completed / in-flight / already attempted) are skipped.
        let excluded: BTreeSet<u32> = [0, 2].into();
        assert_eq!(
            select_overlap(&discovered, &excluded, 4, 0.0, 10_000.0),
            vec![1, 3, 4]
        );
        // Zero capacity issues nothing.
        assert_eq!(
            select_overlap(&discovered, &none, 0, 0.0, 10_000.0),
            Vec::<u32>::new()
        );
        // Ceiling budgeting at the requested chunk duration: 700 budgeted,
        // ceiling 1400 fits two more 300 s estimates, not three.
        assert_eq!(
            select_overlap(&discovered, &none, 4, 700.0, 1400.0),
            vec![0, 1]
        );
    }

    #[test]
    fn chunk_work_and_phase_timestamps_roundtrip_and_default() {
        // Pass-0 records (no chunk_work / phase_timestamps) still decode.
        let pass0 = serde_json::json!({
            "job_id": "job-3",
            "account_id": "acct-1",
            "episode_id": "ep-3",
            "state": "transcribing",
            "created_at": 1,
            "updated_at": 2,
            "next_chunk_index": 2,
        });
        let decoded: JobRecord = serde_json::from_value(pass0).expect("decode pass-0 record");
        assert!(decoded.chunk_work.is_empty());
        assert!(decoded.phase_timestamps.is_empty());
        assert_eq!(decoded.next_chunk_index, 2);

        let record = JobRecord::created(
            "job-4".into(),
            "acct-1".into(),
            "ep-4".into(),
            None,
            None,
            None,
            None,
            1_784_000_000,
        );
        assert_eq!(
            record.phase_timestamps.get(STATE_CREATED),
            Some(&1_784_000_000)
        );
        let json = serde_json::to_string(&record).expect("serialize");
        let decoded: JobRecord = serde_json::from_str(&json).expect("deserialize");
        assert_eq!(decoded.phase_timestamps.len(), 1);
    }

    #[test]
    fn upload_part_geometry_is_uniform_with_smaller_tail() {
        const PART: i64 = 16 * 1024 * 1024;
        // Exactly one part for anything at or under the part size.
        assert_eq!(upload_part_count(1, PART), Some(1));
        assert_eq!(upload_part_count(PART, PART), Some(1));
        assert_eq!(upload_part_count(PART + 1, PART), Some(2));
        // 512 MiB cap → 32 uniform parts.
        assert_eq!(upload_part_count(512 * 1024 * 1024, PART), Some(32));
        assert_eq!(upload_part_count(0, PART), None);
        assert_eq!(upload_part_count(-5, PART), None);
        assert_eq!(upload_part_count(PART, 0), None);
        // Part-count ceiling (R2's 10,000-part S3 limit).
        assert_eq!(upload_part_count(10_001, 1), None);

        // Ranges: uniform non-final parts, exact remainder tail.
        let total = PART * 2 + 12_345;
        assert_eq!(upload_part_range(total, PART, 1), Some((0, PART)));
        assert_eq!(upload_part_range(total, PART, 2), Some((PART, 2 * PART)));
        assert_eq!(
            upload_part_range(total, PART, 3),
            Some((2 * PART, 2 * PART + 12_345))
        );
        assert_eq!(upload_part_range(total, PART, 4), None);
        assert_eq!(upload_part_range(total, PART, 0), None);
    }

    #[test]
    fn source_object_key_follows_upload_completion() {
        let mut record = JobRecord::created(
            "job-k".into(),
            "acct-1".into(),
            "ep-k".into(),
            None,
            None,
            None,
            None,
            1,
        );
        assert_eq!(record.source_object_key(), "raw/job-k/source");
        record.upload_completed = true;
        assert_eq!(record.source_object_key(), "uploads/job-k/source");
    }

    #[test]
    fn upload_fields_default_off_for_old_records() {
        let minimal = serde_json::json!({
            "job_id": "job-old",
            "account_id": "acct-1",
            "episode_id": "ep-old",
            "state": "created",
            "created_at": 1,
            "updated_at": 1,
        });
        let decoded: JobRecord = serde_json::from_value(minimal).expect("decode");
        assert!(!decoded.origin_unsafe);
        assert!(!decoded.upload_completed);
        // A record created before the media-profile declaration decodes with
        // no profile; the origin fetch uses the current one regardless.
        assert_eq!(decoded.media_profile, None);
        assert_eq!(decoded.upload_id, None);
        assert_eq!(decoded.upload_part_count, None);
        // RTW-5 backstop fields are additive: old records decode with the
        // backstop off.
        assert!(!decoded.credit_release_pending);
        assert_eq!(decoded.credit_release_attempts, 0);
        // The deferred-settle flag (2026-09-04) is additive: old records
        // decode with no settle pending and no terminal alarm work.
        assert!(!decoded.credit_settle_pending);
        assert!(!decoded.credit_op_pending());
        // Stranded-job repair counter is additive too.
        assert_eq!(decoded.stranded_repairs, 0);
        // Audit §27 credit-call budget counter likewise.
        assert_eq!(decoded.credit_call_attempts, 0);
    }

    /// The reserve/settle budget mirrors the release backstop: the first
    /// attempt plus three retries, exhausted on the fourth failure.
    #[test]
    fn credit_call_budget_exhausts_on_the_fourth_failure() {
        assert_eq!(CREDIT_CALL_MAX_ATTEMPTS, 4);
        for attempts in 0..CREDIT_CALL_MAX_ATTEMPTS {
            assert!(!credit_call_exhausted(attempts), "attempt {attempts}");
        }
        assert!(credit_call_exhausted(CREDIT_CALL_MAX_ATTEMPTS));
        assert!(credit_call_exhausted(u32::MAX));

        let mut record = JobRecord::created(
            "job-credit".into(),
            "acct-1".into(),
            "ep-1".into(),
            None,
            None,
            None,
            None,
            1,
        );
        record.state = STATE_STITCHING.to_string();
        record.credit_call_attempts = 3;
        let json = serde_json::to_string(&record).expect("serialize");
        assert!(json.contains("\"credit_call_attempts\":3"));
        let decoded: JobRecord = serde_json::from_str(&json).expect("deserialize");
        assert_eq!(decoded.credit_call_attempts, 3);
    }

    #[test]
    fn stranded_repairs_roundtrips() {
        let mut record = JobRecord::created(
            "job-strand".into(),
            "acct-1".into(),
            "ep-1".into(),
            None,
            None,
            None,
            None,
            1,
        );
        record.state = STATE_PROBING.to_string();
        record.stranded_repairs = 1;
        let json = serde_json::to_string(&record).expect("serialize");
        assert!(json.contains("\"stranded_repairs\":1"));
        let decoded: JobRecord = serde_json::from_str(&json).expect("deserialize");
        assert_eq!(decoded.stranded_repairs, 1);
    }

    /// The dispatch grace follows the alarm's due time, not only its arm
    /// time: a poll landing just after a five-second retry backoff comes due
    /// must not read the consumed alarm as a strand (public Server CI,
    /// 2026-10-01: two such polls failed healthy retrying jobs).
    #[test]
    fn alarm_dispatch_pending_covers_arm_and_due_gaps() {
        const GRACE: i64 = 3_000;
        // Zero-delay arm: due equals armed, pending for the grace only.
        assert!(alarm_dispatch_pending(10_000, 10_000, 10_000, GRACE));
        assert!(alarm_dispatch_pending(12_999, 10_000, 10_000, GRACE));
        assert!(!alarm_dispatch_pending(13_000, 10_000, 10_000, GRACE));
        // Five-second backoff armed at 10 s, due at 15 s: pending inside the
        // arm grace and again from the due time for the grace.
        assert!(alarm_dispatch_pending(11_000, 10_000, 15_000, GRACE));
        assert!(alarm_dispatch_pending(15_000, 10_000, 15_000, GRACE));
        assert!(alarm_dispatch_pending(15_080, 10_000, 15_000, GRACE));
        assert!(alarm_dispatch_pending(17_999, 10_000, 15_000, GRACE));
        assert!(!alarm_dispatch_pending(18_000, 10_000, 15_000, GRACE));
        // The caller's clock may trail the timer that consumed the alarm.
        assert!(alarm_dispatch_pending(14_998, 10_000, 15_000, GRACE));
        // An alarm lost well before it was due, past the arm grace, is a
        // strand: a far-future result TTL alarm must stay repairable.
        assert!(!alarm_dispatch_pending(13_000, 10_000, 20_000, GRACE));
        assert!(!alarm_dispatch_pending(17_000, 10_000, 20_000, GRACE));
        assert!(alarm_dispatch_pending(17_001, 10_000, 20_000, GRACE));
        assert!(!alarm_dispatch_pending(
            20_000,
            10_000,
            10_000 + 7 * 24 * 60 * 60 * 1_000,
            GRACE
        ));
    }

    /// Every declared state gets an explicit repair decision, and the two
    /// settled-result states can never be failed by the repair.
    #[test]
    fn strand_repair_classifies_every_state() {
        for state in ALL_STATES {
            let repair = strand_repair(state, false);
            let expected = match state {
                STATE_ACKNOWLEDGED | STATE_CANCELLED | STATE_FAILED | STATE_CANCELLING => None,
                STATE_WAITING_FOR_DEVICE_SOURCE
                | STATE_EXACT_UPLOAD_REQUIRED
                | STATE_EXACT_UPLOADING
                | STATE_AWAITING_CREDITS
                | STATE_DETECTING_ADS
                | STATE_RESULT_READY
                | STATE_DELIVERED => Some(StrandRepair::Rearm),
                _ => Some(StrandRepair::RearmOnceThenFail),
            };
            assert_eq!(repair, expected, "state {state}");
        }
        // A terminal record with a pending credit release lost RTW-5's own
        // retry alarm: re-arm it, never anything else.
        for state in [STATE_ACKNOWLEDGED, STATE_CANCELLED, STATE_FAILED] {
            assert_eq!(strand_repair(state, true), Some(StrandRepair::Rearm));
        }
        // A cancel owns its record even with a release pending.
        assert_eq!(strand_repair(STATE_CANCELLING, true), None);
        assert_eq!(strand_repair("not_a_state", true), None);
        // The states that carry a settled, charged result are re-arm only.
        for state in [STATE_DETECTING_ADS, STATE_RESULT_READY, STATE_DELIVERED] {
            assert_ne!(
                strand_repair(state, false),
                Some(StrandRepair::RearmOnceThenFail),
                "{state} holds a settled result and must never be failed by the repair"
            );
        }
    }

    #[test]
    fn ad_analysis_fields_default_off_for_old_records_and_roundtrip() {
        let minimal = serde_json::json!({
            "job_id": "job-old",
            "account_id": "acct-1",
            "episode_id": "ep-old",
            "state": "stitching",
            "created_at": 1,
            "updated_at": 1,
        });
        let decoded: JobRecord = serde_json::from_value(minimal).expect("decode");
        assert!(!decoded.ad_analysis_requested);
        assert_eq!(decoded.podcast_id, None);
        assert_eq!(decoded.episode_title, None);
        assert_eq!(decoded.podcast_title, None);
        assert_eq!(decoded.ad_analysis_job_id, None);
        assert_eq!(decoded.ad_analysis_attempts, 0);
        assert_eq!(decoded.ad_analysis_submitted_at, None);

        let mut record = JobRecord::created(
            "job-ads".into(),
            "acct-1".into(),
            "ep-1".into(),
            None,
            None,
            None,
            None,
            1,
        );
        record.ad_analysis_requested = true;
        record.podcast_id = Some("https://example.com/feed.xml".into());
        record.state = STATE_DETECTING_ADS.to_string();
        record.ad_analysis_job_id = Some("f".repeat(64));
        record.ad_analysis_attempts = 2;
        let json = serde_json::to_string(&record).expect("serialize");
        let decoded: JobRecord = serde_json::from_str(&json).expect("deserialize");
        assert!(decoded.ad_analysis_requested);
        assert_eq!(decoded.state, STATE_DETECTING_ADS);
        assert_eq!(decoded.ad_analysis_attempts, 2);
        assert!(!is_terminal(STATE_DETECTING_ADS));
        assert!(is_cancellable(STATE_DETECTING_ADS));
    }

    #[test]
    fn take_full_part_slices_exact_uniform_parts() {
        const PART: usize = 1000;
        // Varying chunk sizes reproduce the live failure shape: a stream
        // whose reads never align with the part boundary.
        let chunk_sizes = [700usize, 700, 700, 700, 350, 900, 13, 800];
        let total: usize = chunk_sizes.iter().sum();
        let mut buffer = Vec::new();
        let mut parts = Vec::new();
        let mut next_byte: u8 = 0;
        for size in chunk_sizes {
            let chunk: Vec<u8> = (0..size)
                .map(|_| {
                    let byte = next_byte;
                    next_byte = next_byte.wrapping_add(1);
                    byte
                })
                .collect();
            buffer.extend_from_slice(&chunk);
            while let Some(part) = take_full_part(&mut buffer, PART) {
                parts.push(part);
            }
        }
        assert_eq!(parts.len(), total / PART);
        for part in &parts {
            assert_eq!(part.len(), PART);
        }
        assert_eq!(buffer.len(), total % PART);
        // Order and content survive the slicing.
        let mut reassembled: Vec<u8> = parts.into_iter().flatten().collect();
        reassembled.extend_from_slice(&buffer);
        let mut expected_byte: u8 = 0;
        for byte in reassembled {
            assert_eq!(byte, expected_byte);
            expected_byte = expected_byte.wrapping_add(1);
        }
    }
}
