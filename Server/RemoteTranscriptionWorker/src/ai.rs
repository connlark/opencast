//! Workers AI adapter (typed request/response per RUST_AI_BINDING_PROBE.md).
//! The binding's error surface is untyped JavaScript: Cloudflare codes like
//! `5006` survive only in error name/message text, so classification uses
//! sanitized message matching and fails closed on unknown errors.

use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;

fn supported_language(code: Option<&str>) -> Option<&'static str> {
    const CODES: &str = "af am ar as az ba be bg bn bo br bs ca cs cy da de el en es et eu fa fi fo
        fr gl gu ha haw he hi hr ht hu hy id is it ja jw ka kk km kn ko la lb ln lo lt lv mg mi mk
        ml mn mr ms mt my ne nl nn no oc pa pl ps pt ro ru sa sd si sk sl sn so sq sr su sv sw ta
        te tg th tk tl tr tt uk ur uz vi yi yo yue zh";
    let code = code?;
    CODES
        .split_ascii_whitespace()
        .find(|candidate| *candidate == code)
}

#[derive(Debug, Clone, Serialize)]
pub struct WhisperRequest {
    pub audio: String,
    pub task: &'static str,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub language: Option<&'static str>,
    pub vad_filter: bool,
    pub condition_on_previous_text: bool,
}

impl WhisperRequest {
    pub fn transcribe(audio_base64: String, language: Option<&str>) -> Self {
        Self::with_vad(audio_base64, language, false)
    }

    pub fn with_vad(audio_base64: String, language: Option<&str>, vad_filter: bool) -> Self {
        Self {
            audio: audio_base64,
            task: "transcribe",
            language: supported_language(language),
            vad_filter,
            condition_on_previous_text: false,
        }
    }
}

/// The bakeoff/probe request settings hash: stable identity for provenance.
/// Computed over the canonical settings string, not per-request audio.
pub fn request_settings_sha256(model: &str, language: Option<&str>) -> String {
    use sha2::{Digest, Sha256};
    let settings = format!(
        "model={model}|task=transcribe|language={}|vad_filter=false|condition_on_previous_text=false",
        supported_language(language).unwrap_or("auto")
    );
    hex::encode(Sha256::digest(settings.as_bytes()))
}

#[derive(Debug, Clone, Deserialize, Serialize)]
pub struct WhisperWord {
    pub word: String,
    pub start: f64,
    pub end: f64,
    #[serde(flatten)]
    pub extra: serde_json::Map<String, serde_json::Value>,
}

#[derive(Debug, Clone, Deserialize, Serialize)]
pub struct WhisperSegment {
    pub start: f64,
    pub end: f64,
    #[serde(default)]
    pub text: String,
    #[serde(default)]
    pub words: Vec<WhisperWord>,
    #[serde(flatten)]
    pub extra: serde_json::Map<String, serde_json::Value>,
}

#[derive(Debug, Clone, Deserialize, Serialize)]
pub struct WhisperTranscriptionInfo {
    #[serde(default)]
    pub language: Option<String>,
    #[serde(default)]
    pub duration: Option<f64>,
    #[serde(flatten)]
    pub extra: serde_json::Map<String, serde_json::Value>,
}

#[derive(Debug, Clone, Deserialize, Serialize)]
pub struct WhisperResponse {
    #[serde(default)]
    pub transcription_info: Option<WhisperTranscriptionInfo>,
    #[serde(default)]
    pub text: Option<String>,
    #[serde(default)]
    pub segments: Vec<WhisperSegment>,
    #[serde(flatten)]
    pub extra: serde_json::Map<String, serde_json::Value>,
}

#[derive(Default)]
pub struct TranscriptLanguage {
    seconds: BTreeMap<&'static str, f64>,
}

impl TranscriptLanguage {
    pub fn observe(&mut self, response: &WhisperResponse, seconds: f64) {
        if let Some(code) = response.detected_language() {
            if seconds > 0.0 {
                *self.seconds.entry(code).or_default() += seconds;
            }
        }
    }

    pub fn resolve(&self, requested: Option<&str>) -> &'static str {
        supported_language(requested)
            .or_else(|| {
                self.seconds
                    .iter()
                    .max_by(|a, b| a.1.total_cmp(b.1))
                    .map(|(&code, _)| code)
            })
            .unwrap_or("und")
    }
}

impl WhisperResponse {
    fn detected_language(&self) -> Option<&'static str> {
        supported_language(self.transcription_info.as_ref()?.language.as_deref())
    }

    pub fn repair_language(&self, requested: Option<&str>) -> Option<&'static str> {
        supported_language(requested).or_else(|| self.detected_language())
    }

    pub fn to_chunk_transcription(
        &self,
        requested_start_seconds: f64,
        valid_end_seconds: f64,
    ) -> crate::stitch::ChunkTranscription {
        crate::stitch::ChunkTranscription {
            requested_start_seconds,
            valid_end_seconds,
            segments: self
                .segments
                .iter()
                .map(|segment| crate::stitch::ModelSegment {
                    start: segment.start,
                    end: segment.end,
                    text: segment.text.clone(),
                    words: segment
                        .words
                        .iter()
                        .map(|word| crate::stitch::ModelWord {
                            text: word.word.clone(),
                            start: word.start,
                            end: word.end,
                        })
                        .collect(),
                })
                .collect(),
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AiFailureClass {
    Retryable,
    /// A Workers AI failure that bills nothing: 3030 (decode rejected) or 3043
    /// (GPU node fault). After an error that names either code as its own, a
    /// retry on the same UTC day is not charged to the daily cap again.
    DecodeRejected,
    Fatal,
}

impl AiFailureClass {
    /// Content-free D1 counter bumped once per classified chunk error.
    pub fn counter_name(self) -> &'static str {
        match self {
            Self::Retryable => "ai_errors_retryable",
            Self::DecodeRejected => "ai_errors_decode_rejected",
            Self::Fatal => "ai_errors_fatal",
        }
    }

    /// Whether a failed attempt of this class spends retry-audio budget. A
    /// `DecodeRejected` attempt bills nothing, and charging it a chunk's worth
    /// of audio would end a long episode at the ceiling after two or three.
    pub fn counts_toward_retry_ceiling(self) -> bool {
        !matches!(self, Self::DecodeRejected)
    }
}

/// Classify a sanitized binding error. Fails closed: anything unrecognized is
/// fatal so an unknown failure mode can never burn the retry budget blindly.
pub fn classify_ai_error(sanitized: &str) -> AiFailureClass {
    let lowered = sanitized.to_ascii_lowercase();
    const DECODE_REJECTED_MARKERS: [&str; 3] = ["3030", "3043", "failed to decode audio"];
    if DECODE_REJECTED_MARKERS
        .iter()
        .any(|marker| lowered.contains(marker))
    {
        return AiFailureClass::DecodeRejected;
    }
    const RETRYABLE_MARKERS: [&str; 12] = [
        "429",
        "rate limit",
        "ratelimited",
        "too many requests",
        "capacity",
        "overloaded",
        "timeout",
        "timed out",
        "network connection lost",
        "internal error",
        "service unavailable",
        "3040",
    ];
    if RETRYABLE_MARKERS
        .iter()
        .any(|marker| lowered.contains(marker))
    {
        AiFailureClass::Retryable
    } else {
        AiFailureClass::Fatal
    }
}

/// The error's own code follows its first `AiError: `; a longer code, or one
/// quoted later in the text, can belong to a call that billed.
pub fn names_unbilled_code(sanitized: &str) -> bool {
    sanitized
        .split_once("AiError: ")
        .is_some_and(|(_, rest)| rest.starts_with("3030:") || rest.starts_with("3043:"))
}

/// Keep error diagnostics content-free and bounded: no base64 payloads, no
/// long values, just the leading name/message text.
pub fn sanitize_ai_error(raw: &str) -> String {
    let mut sanitized: String = raw
        .chars()
        .filter(|character| !character.is_control())
        .take(300)
        .collect();
    // Long unbroken tokens are payload-ish; elide them.
    sanitized = sanitized
        .split(' ')
        .map(|token| if token.len() > 80 { "<elided>" } else { token })
        .collect::<Vec<_>>()
        .join(" ");
    sanitized
}

/// Test hooks carried in the job's language code (development lane, FAKE_AI
/// only — real AI calls never see these). Two grammars:
/// - legacy `fake-fail:<message>`: chunk 0 fails its first attempt.
/// - `fake:key=value;…[;fail=<index>:<first|always|N>:<message>]` with keys
///   `conc` (per-job concurrency override), `latency` (per-call fake AI
///   latency, milliseconds), and `mlat` (fake-media per-chunk write latency,
///   milliseconds — makes chunk production progressive so overlap is
///   observable). `fail` consumes the remainder of the string so messages
///   may contain any character; `N` fails the chunk's first N attempts.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct FakeAiHooks {
    pub concurrency_override: Option<u32>,
    pub latency_ms: Option<u64>,
    pub media_chunk_latency_ms: Option<u64>,
    /// `sfail=N`: the first N settle calls fail before the seam is called
    /// (nothing committed), counted job-wide across states — `sfail=1`
    /// drives the stitch re-entry invariant test, a count past the stitch
    /// budget drives the deferred-settle tests (audit §27, 2026-09-04).
    pub settle_fail_count: Option<u32>,
    /// `slost=N`: the first N settle calls run the real settle and then
    /// report failure — the committed-but-response-lost shape (2026-09-04
    /// review) that must keep the paid result. Counted job-wide like
    /// `sfail`; when both are set `sfail` applies first.
    pub settle_lost_count: Option<u32>,
    /// `resfail=N`: the first N credit-reserve calls fail on the internal
    /// shape — drives the audit-§27 reserve-exhaustion test.
    pub reserve_fail_count: Option<u32>,
    /// `rfail=N`: the first N credit-release attempts fail — drives the
    /// RTW-5 terminal-path release backstop tests.
    pub release_fail_count: Option<u32>,
    /// `strand=N` / `strand=<state>:N`: the first N alarm turns that find the
    /// record in an active-work state (optionally only `<state>`) delete
    /// their alarm and return without scheduling — the only deterministic way
    /// to leave an active state with no alarm, which drives the stranded-job
    /// repair tests (2026-08-19).
    pub strand: Option<FakeStrandRule>,
    /// `gap=<chunk>:<start>-<end>`: the fake primary response for `<chunk>`
    /// leaves a word-timeline hole over `[start, end)` seconds, and a fake
    /// repair call whose window starts inside that hole returns three words
    /// at 1/2/3 s into the window — the only way gap repair runs at all
    /// under FAKE_AI, since the default three-word fake is nothing but
    /// holes (2026-09-16 incident).
    pub gap: Option<FakeGapRule>,
    pub repair_latency_ms: Option<u64>,
    pub repair_wall_ms: Option<u64>,
    pub repair_write_fail: bool,
    pub repair_reply: Option<String>,
    pub no_overlap: bool,
    pub failure: Option<FakeAiFailureRule>,
}

#[derive(Debug, Clone, PartialEq)]
pub struct FakeGapRule {
    pub chunk_index: u32,
    pub start_seconds: f64,
    pub end_seconds: f64,
}

impl FakeGapRule {
    fn parse(value: &str) -> Option<Self> {
        let (chunk, range) = value.split_once(':')?;
        let (start, end) = range.split_once('-')?;
        let rule = Self {
            chunk_index: if chunk == "*" {
                u32::MAX
            } else {
                chunk.parse().ok()?
            },
            start_seconds: start.parse().ok()?,
            end_seconds: end.parse().ok()?,
        };
        (rule.start_seconds.is_finite()
            && rule.end_seconds.is_finite()
            && rule.start_seconds >= 0.0
            && rule.end_seconds > rule.start_seconds)
            .then_some(rule)
    }

    pub fn applies(&self, chunk_index: u32) -> bool {
        self.chunk_index == u32::MAX || self.chunk_index == chunk_index
    }

    /// True when a repair window anchored at `window_start` lies inside the
    /// hooked hole, i.e. the fake should hand back words.
    pub fn window_hits(&self, chunk_index: u32, window_start: f64) -> bool {
        self.applies(chunk_index)
            && window_start + 0.01 >= self.start_seconds
            && window_start < self.end_seconds
    }
}

#[derive(Debug, Clone, PartialEq)]
pub struct FakeStrandRule {
    /// Restrict the hook to alarm turns entered in this state; `None` means
    /// any active-work state.
    pub state: Option<String>,
    pub count: u32,
}

impl FakeStrandRule {
    /// True when a turn entered in `state` (already known to be active work)
    /// should strand, given `stranded_so_far` turns already have.
    pub fn applies(&self, state: &str, stranded_so_far: u32) -> bool {
        stranded_so_far < self.count && self.state.as_deref().is_none_or(|only| only == state)
    }
}

impl FakeStrandRule {
    fn parse(value: &str) -> Option<Self> {
        match value.split_once(':') {
            Some((state, count)) => Some(Self {
                state: Some(state.to_string()),
                count: count.parse().ok()?,
            }),
            None => Some(Self {
                state: None,
                count: value.parse().ok()?,
            }),
        }
    }
}

#[derive(Debug, Clone, PartialEq)]
pub struct FakeAiFailureRule {
    pub chunk_index: u32,
    /// Attempts that fail before the chunk succeeds; `u32::MAX` = always.
    pub fail_count: u32,
    pub message: String,
}

impl FakeAiFailureRule {
    pub fn applies(&self, chunk_index: u32, prior_failed_attempts: u32) -> bool {
        self.chunk_index == chunk_index && prior_failed_attempts < self.fail_count
    }
}

pub fn parse_fake_hooks(language_code: Option<&str>) -> FakeAiHooks {
    let mut hooks = FakeAiHooks::default();
    let Some(language_code) = language_code else {
        return hooks;
    };
    if let Some(message) = language_code.strip_prefix("fake-fail:") {
        hooks.failure = Some(FakeAiFailureRule {
            chunk_index: 0,
            fail_count: 1,
            message: message.to_string(),
        });
        return hooks;
    }
    let Some(mut rest) = language_code.strip_prefix("fake:") else {
        return hooks;
    };
    while !rest.is_empty() {
        if let Some(fail_spec) = rest.strip_prefix("fail=") {
            // fail consumes the remainder: <index>:<first|always|N>:<message>
            let mut parts = fail_spec.splitn(3, ':');
            let index = parts.next().and_then(|part| part.parse().ok());
            let fail_count = parts.next().and_then(|mode| match mode {
                "first" => Some(1),
                "always" => Some(u32::MAX),
                count => count.parse().ok().filter(|count| *count > 0),
            });
            let message = parts.next();
            if let (Some(chunk_index), Some(fail_count), Some(message)) =
                (index, fail_count, message)
            {
                hooks.failure = Some(FakeAiFailureRule {
                    chunk_index,
                    fail_count,
                    message: message.to_string(),
                });
            }
            break;
        }
        let (segment, remainder) = match rest.split_once(';') {
            Some((segment, remainder)) => (segment, remainder),
            None => (rest, ""),
        };
        if let Some((key, value)) = segment.split_once('=') {
            match key {
                "conc" => hooks.concurrency_override = value.parse().ok(),
                "latency" => hooks.latency_ms = value.parse().ok(),
                "mlat" => hooks.media_chunk_latency_ms = value.parse().ok(),
                "sfail" => hooks.settle_fail_count = value.parse().ok().filter(|count| *count > 0),
                "slost" => hooks.settle_lost_count = value.parse().ok().filter(|count| *count > 0),
                "resfail" => hooks.reserve_fail_count = value.parse().ok(),
                "rfail" => hooks.release_fail_count = value.parse().ok(),
                "strand" => hooks.strand = FakeStrandRule::parse(value),
                "gap" => hooks.gap = FakeGapRule::parse(value),
                "rlat" => hooks.repair_latency_ms = value.parse().ok(),
                "rwall" => hooks.repair_wall_ms = value.parse().ok(),
                "rwritefail" => hooks.repair_write_fail = value == "true",
                "rreply" => hooks.repair_reply = Some(value.into()),
                "nooverlap" => hooks.no_overlap = value == "true",
                _ => {}
            }
        }
        rest = remainder;
    }
    hooks
}

/// Deterministic fake response for workerd integration tests (FAKE_AI mode,
/// development lane only): three words per chunk with stable timings.
pub fn fake_whisper_response(chunk_index: u32, duration_seconds: f64) -> WhisperResponse {
    let words = ["remote", "transcription", &format!("chunk{chunk_index}")];
    let step = (duration_seconds.max(3.0) - 1.0) / words.len() as f64;
    let starts: Vec<f64> = (0..words.len())
        .map(|index| 0.5 + step * index as f64)
        .collect();
    fake_response_at(&words, &starts, duration_seconds)
}

/// The `gap` hook's primary response: the first word before the hole, the
/// other two right after it, so the hole is the only interior gap.
pub fn fake_whisper_response_with_gap(
    chunk_index: u32,
    duration_seconds: f64,
    rule: &FakeGapRule,
) -> WhisperResponse {
    let words = ["remote", "transcription", &format!("chunk{chunk_index}")];
    // "remote" ends exactly at the hole start; the others follow the hole.
    let starts = [
        (rule.start_seconds - 0.4).max(0.0),
        rule.end_seconds + 0.5,
        rule.end_seconds + 1.5,
    ];
    fake_response_at(&words, &starts, duration_seconds)
}

/// A fake repair call: when the window is anchored inside the hooked hole,
/// `repair<k>` words every four seconds from one second into the window up
/// to the hole's end (dense enough to close the hole for the detector);
/// otherwise silence.
pub fn fake_repair_response(
    rule: Option<&FakeGapRule>,
    chunk_index: u32,
    window_start_seconds: f64,
    window_length_seconds: f64,
) -> WhisperResponse {
    match rule {
        Some(rule) if rule.window_hits(chunk_index, window_start_seconds) => {
            let mut starts = Vec::new();
            let mut at = 1.0;
            while window_start_seconds + at + 0.4 < rule.end_seconds {
                starts.push(at);
                at += 4.0;
            }
            let words: Vec<String> = (0..starts.len()).map(|k| format!("repair{k}")).collect();
            let refs: Vec<&str> = words.iter().map(String::as_str).collect();
            fake_response_at(&refs, &starts, window_length_seconds)
        }
        _ => fake_response_at(&[], &[], window_length_seconds),
    }
}

fn fake_response_at(words: &[&str], starts: &[f64], duration_seconds: f64) -> WhisperResponse {
    let whisper_words: Vec<WhisperWord> = words
        .iter()
        .zip(starts)
        .map(|(word, start)| WhisperWord {
            word: (*word).to_string(),
            start: *start,
            end: *start + 0.4,
            extra: serde_json::Map::new(),
        })
        .collect();
    let segments = if whisper_words.is_empty() {
        Vec::new()
    } else {
        vec![WhisperSegment {
            start: 0.0,
            end: duration_seconds,
            text: words.join(" "),
            words: whisper_words,
            extra: serde_json::Map::new(),
        }]
    };
    WhisperResponse {
        transcription_info: Some(WhisperTranscriptionInfo {
            language: Some("en".to_string()),
            duration: Some(duration_seconds),
            extra: serde_json::Map::new(),
        }),
        text: Some(words.join(" ")),
        segments,
        extra: serde_json::Map::new(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn classification_fails_closed_on_validation_errors() {
        // Observed in the probe: AiError 5006 validation failure is fatal.
        assert_eq!(
            classify_ai_error("AiError: 5006: Error: required properties at '/' are 'audio'"),
            AiFailureClass::Fatal
        );
        assert_eq!(classify_ai_error("something novel"), AiFailureClass::Fatal);
        assert_eq!(classify_ai_error(""), AiFailureClass::Fatal);
    }

    #[test]
    fn classification_retries_decode_rejections_under_their_own_class() {
        for (message, unbilled) in [
            (
                "AiError: 3030: Failed to decode audio file. Ensure it is a valid audio format.",
                true,
            ),
            (
                "UnknownJsError { original: JsValue(AiError: 3043: Transcription failed: Library libcublas.so.12 is not found or cannot be loaded",
                true,
            ),
            (
                "UnknownJsError { original: JsValue(AiError: 3043: Transcription failed: CUDA failed with error out of memory",
                true,
            ),
            ("Network connection lost. Ray ID: 8e3030f1b2c4d5a6", false),
            (
                "AiError: 30430: Transcription failed: CUDA failed with error out of memory",
                false,
            ),
            (
                "AiError: 5006: Error: required properties at '/' are 'audio' (previous AiError: 3043: Transcription failed)",
                false,
            ),
        ] {
            assert_eq!(
                classify_ai_error(message),
                AiFailureClass::DecodeRejected,
                "{message}"
            );
            assert_eq!(names_unbilled_code(message), unbilled, "{message}");
        }
        assert!(!AiFailureClass::DecodeRejected.counts_toward_retry_ceiling());
        assert!(AiFailureClass::Retryable.counts_toward_retry_ceiling());
        assert!(AiFailureClass::Fatal.counts_toward_retry_ceiling());
        assert_eq!(
            AiFailureClass::DecodeRejected.counter_name(),
            "ai_errors_decode_rejected"
        );
    }

    #[test]
    fn classification_recognizes_retryable_markers() {
        for message in [
            "AiError: 429 Too Many Requests",
            "Error: model is overloaded",
            "fetch timed out",
            "AiError: 3040: capacity temporarily exceeded",
            "Internal error occurred",
        ] {
            assert_eq!(
                classify_ai_error(message),
                AiFailureClass::Retryable,
                "{message}"
            );
        }
    }

    #[test]
    fn sanitizer_elides_payload_tokens() {
        let long_token = "A".repeat(500);
        let sanitized = sanitize_ai_error(&format!("failed with {long_token}"));
        assert!(sanitized.contains("<elided>"));
        assert!(sanitized.len() < 350);
    }

    #[test]
    fn response_decodes_probe_shape_with_unknown_fields() {
        let json = serde_json::json!({
            "transcription_info": {"language": "en", "duration": 299.4245, "language_probability": 1.0},
            "text": "hello world",
            "word_count": 2,
            "usage": {"prompt_tokens": 1},
            "segments": [{
                "start": 0.0, "end": 2.0, "text": "hello world",
                "word_count": 2,
                "words": [
                    {"word": "hello", "start": 0.1, "end": 0.9},
                    {"word": "world", "start": 1.0, "end": 1.9}
                ]
            }],
            "vtt": "WEBVTT..."
        });
        let decoded: WhisperResponse = serde_json::from_value(json).expect("decodes");
        assert_eq!(decoded.segments.len(), 1);
        assert_eq!(decoded.segments[0].words.len(), 2);
        assert!(decoded.extra.contains_key("vtt"));
        assert!(decoded.segments[0].extra.contains_key("word_count"));
        let chunk = decoded.to_chunk_transcription(298.0, 598.0);
        assert_eq!(chunk.requested_start_seconds, 298.0);
        assert_eq!(chunk.valid_end_seconds, 598.0);
        assert_eq!(chunk.segments[0].words[0].text, "hello");
    }

    #[test]
    fn fake_hooks_parse_legacy_and_combined_grammars() {
        assert_eq!(parse_fake_hooks(None), FakeAiHooks::default());
        assert_eq!(parse_fake_hooks(Some("en")), FakeAiHooks::default());

        let legacy = parse_fake_hooks(Some("fake-fail:429 rate limited"));
        let rule = legacy.failure.expect("legacy rule");
        assert_eq!(rule.chunk_index, 0);
        assert_eq!(rule.fail_count, 1);
        assert_eq!(rule.message, "429 rate limited");
        assert!(rule.applies(0, 0));
        assert!(!rule.applies(0, 1));
        assert!(!rule.applies(1, 0));

        let combined = parse_fake_hooks(Some(
            "fake:conc=1;latency=2000;mlat=700;fail=2:always:AiError: 5006: bad; input",
        ));
        assert_eq!(combined.concurrency_override, Some(1));
        assert_eq!(combined.latency_ms, Some(2000));
        assert_eq!(combined.media_chunk_latency_ms, Some(700));
        let rule = combined.failure.expect("combined rule");
        assert_eq!(rule.chunk_index, 2);
        assert_eq!(rule.fail_count, u32::MAX);
        // The fail spec consumed everything after the mode, semicolons included.
        assert_eq!(rule.message, "AiError: 5006: bad; input");
        assert!(rule.applies(2, 5));

        let counted = parse_fake_hooks(Some("fake:fail=0:3:AiError: 3030: no"))
            .failure
            .expect("counted rule");
        assert_eq!(counted.fail_count, 3);
        assert_eq!(counted.message, "AiError: 3030: no");
        assert!(counted.applies(0, 0));
        assert!(counted.applies(0, 2));
        assert!(!counted.applies(0, 3));
        assert!(!counted.applies(1, 0));
        assert_eq!(parse_fake_hooks(Some("fake:fail=0:0:x")).failure, None);
        assert_eq!(parse_fake_hooks(Some("fake:fail=0:later:x")).failure, None);

        let latency_only = parse_fake_hooks(Some("fake:latency=1500"));
        assert_eq!(latency_only.latency_ms, Some(1500));
        assert_eq!(latency_only.failure, None);

        let settle_fail = parse_fake_hooks(Some("fake:sfail=1"));
        assert_eq!(settle_fail.settle_fail_count, Some(1));
        assert_eq!(
            parse_fake_hooks(Some("fake:sfail=99")).settle_fail_count,
            Some(99)
        );
        assert_eq!(
            parse_fake_hooks(Some("fake:sfail=0")).settle_fail_count,
            None
        );
        assert_eq!(latency_only.settle_fail_count, None);

        let settle_lost = parse_fake_hooks(Some("fake:slost=99"));
        assert_eq!(settle_lost.settle_lost_count, Some(99));
        assert_eq!(settle_lost.settle_fail_count, None);
        assert_eq!(
            parse_fake_hooks(Some("fake:slost=0")).settle_lost_count,
            None
        );
        assert_eq!(latency_only.settle_lost_count, None);

        let reserve_fail = parse_fake_hooks(Some("fake:resfail=4"));
        assert_eq!(reserve_fail.reserve_fail_count, Some(4));
        assert_eq!(reserve_fail.release_fail_count, None);
        assert_eq!(latency_only.reserve_fail_count, None);

        let release_fail = parse_fake_hooks(Some("fake:rfail=2"));
        assert_eq!(release_fail.release_fail_count, Some(2));
        assert_eq!(release_fail.reserve_fail_count, None);
        assert_eq!(latency_only.release_fail_count, None);

        let strand_any = parse_fake_hooks(Some("fake:strand=1"))
            .strand
            .expect("strand");
        assert_eq!(strand_any.state, None);
        assert_eq!(strand_any.count, 1);
        assert!(strand_any.applies("created", 0));
        assert!(strand_any.applies("transcribing", 0));
        assert!(!strand_any.applies("created", 1));

        let strand_in = parse_fake_hooks(Some("fake:strand=transcribing:2;conc=1"))
            .strand
            .expect("strand");
        assert_eq!(strand_in.state.as_deref(), Some("transcribing"));
        assert_eq!(strand_in.count, 2);
        assert!(strand_in.applies("transcribing", 1));
        assert!(!strand_in.applies("transcribing", 2));
        assert!(!strand_in.applies("created", 0));
        assert_eq!(parse_fake_hooks(Some("fake:strand=x")).strand, None);
        assert_eq!(latency_only.strand, None);

        let gap = parse_fake_hooks(Some("fake:gap=0:20-80;latency=5"))
            .gap
            .expect("gap");
        assert_eq!(
            gap,
            FakeGapRule {
                chunk_index: 0,
                start_seconds: 20.0,
                end_seconds: 80.0
            }
        );
        assert!(gap.window_hits(0, 20.0));
        assert!(gap.window_hits(0, 21.5));
        assert!(!gap.window_hits(0, 80.0));
        assert!(!gap.window_hits(1, 20.0));
        assert_eq!(parse_fake_hooks(Some("fake:gap=0:80-20")).gap, None);
        assert_eq!(parse_fake_hooks(Some("fake:gap=x")).gap, None);
        assert_eq!(latency_only.gap, None);
    }

    #[test]
    fn fake_gap_responses_shape_the_hole_and_the_repair() {
        let rule = FakeGapRule {
            chunk_index: 0,
            start_seconds: 20.0,
            end_seconds: 80.0,
        };
        let primary = fake_whisper_response_with_gap(0, 120.0, &rule);
        let starts: Vec<f64> = primary.segments[0].words.iter().map(|w| w.start).collect();
        assert_eq!(starts, vec![19.6, 80.5, 81.5]);
        let hit = fake_repair_response(Some(&rule), 0, 20.0, 63.0);
        assert_eq!(hit.segments.len(), 1);
        // 21, 25, …, 77 s absolute: 15 words, none past the hole's end.
        assert_eq!(hit.segments[0].words.len(), 15);
        assert_eq!(hit.segments[0].words[0].start, 1.0);
        assert_eq!(hit.segments[0].words[0].word, "repair0");
        assert!(20.0 + hit.segments[0].words[14].end < 80.0);
        let miss = fake_repair_response(Some(&rule), 0, 81.9, 38.1);
        assert!(miss.segments.is_empty());
        assert_eq!(miss.text.as_deref(), Some(""));
        assert!(fake_repair_response(None, 0, 20.0, 60.0)
            .segments
            .is_empty());
    }

    #[test]
    fn unsupported_hint_is_omitted_from_inference_and_provenance() {
        let request = WhisperRequest::transcribe("audio".into(), Some("nb"));
        assert!(serde_json::to_value(request)
            .unwrap()
            .get("language")
            .is_none());
        let model = "@cf/openai/whisper-large-v3-turbo";
        assert_eq!(
            request_settings_sha256(model, Some("nb")),
            request_settings_sha256(model, None)
        );
        assert_ne!(
            request_settings_sha256(model, Some("en")),
            request_settings_sha256(model, None)
        );
    }

    #[test]
    fn repairs_use_the_chunk_language_but_delivery_uses_audio_seconds() {
        let mut response = fake_whisper_response(0, 300.0);
        let mut language = TranscriptLanguage::default();
        language.observe(&response, 10.0);
        language.observe(&response, 30.0);
        response.transcription_info.as_mut().unwrap().language = Some("it".into());
        language.observe(&response, 299.0);
        assert_eq!(response.repair_language(None), Some("it"));
        assert_eq!(language.resolve(None), "it");
        assert_eq!(response.repair_language(Some("en")), Some("en"));
        assert_eq!(language.resolve(Some("en")), "en");
        response.transcription_info = None;
        assert_eq!(response.repair_language(Some("nb")), None);
        assert_eq!(TranscriptLanguage::default().resolve(None), "und");
    }
}
