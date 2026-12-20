use opencast_remote_transcription_worker::{ai::WhisperResponse, gap_repair, stitch};
use serde::Deserialize;
use serde_json::json;
use std::io;

#[derive(Deserialize)]
struct Recording {
    duration: f64,
    overlap: f64,
    chunks: Vec<Chunk>,
}

#[derive(Deserialize)]
struct Chunk {
    start: f64,
    end: f64,
    response: WhisperResponse,
    #[serde(default)]
    repairs: Vec<Repair>,
}

#[derive(Deserialize)]
struct Repair {
    gap_start: f64,
    slice_start: f64,
    response: WhisperResponse,
}

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let recording: Recording = serde_json::from_reader(io::stdin().lock())?;
    let mut chunks = Vec::new();
    let mut reports = Vec::new();
    for chunk in recording.chunks {
        let mut response = chunk.response;
        let duration = chunk.end - chunk.start;
        let gaps = |base: &WhisperResponse| {
            gap_repair::detect_gaps(base, duration, gap_repair::DEFAULT_MIN_GAP_SECONDS)
        };
        let mut attempts = gap_repair::AttemptLedger::default();
        let mut inserted = 0;
        if chunk.repairs.len() > gap_repair::MAX_CALLS_PER_CHUNK as usize {
            return Err("too many recorded repairs".into());
        }
        for repair in chunk.repairs {
            let (gap, _) = gap_repair::next_attempt(&gaps(&response), &attempts)
                .ok_or("no matching gap for recorded repair")?;
            if (gap.start - repair.gap_start).abs() > 0.001 {
                return Err("recorded gap does not match worker".into());
            }
            attempts.record(&gap);
            let result = gap_repair::splice(
                &mut response,
                &gap,
                repair.slice_start,
                &repair.response,
                duration,
            );
            inserted += result.inserted_words;
        }
        let unresolved: Vec<_> = gaps(&response)
            .iter()
            .map(|g| [g.start + chunk.start, g.end + chunk.start])
            .collect();
        reports.push(json!({"insertedWords": inserted, "remainingGaps": unresolved}));
        chunks.push(response.to_chunk_transcription(chunk.start, chunk.end));
    }
    let result = stitch::stitch(&chunks, recording.overlap, recording.duration)
        .map_err(|e| format!("stitch failed: {e:?}"))?;
    serde_json::to_writer(
        io::stdout().lock(),
        &json!({
            "pipeline": stitch::PIPELINE_VERSION,
            "repairVersion": gap_repair::REPAIR_VERSION,
            "repairs": reports,
            "segments": result.segments,
            "words": result.word_count,
            "deduplicated": result.deduplicated_word_count,
            "trimmed": result.interval_trimmed_word_count,
            "normalizedSHA256": result.normalized_transcript_sha256
        }),
    )?;
    Ok(())
}
