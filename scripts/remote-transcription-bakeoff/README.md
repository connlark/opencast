# Remote transcription bakeoff tools

These scripts reproduce a byte-stable corpus preparation and Workers AI
request path for self-hosted evaluation.
They deliberately keep audio, credentials, full transcripts, and operational
logs outside the repository.

## Prepare frame-valid chunks

```sh
python3 scripts/remote-transcription-bakeoff/make_chunks.py \
  --input /path/to/pinned.mp3 \
  --output-dir /private/tmp/opencast-transcription-bakeoff/chunks \
  --chunk-seconds 300 \
  --overlap-seconds 2
```

The command writes `manifest.json` alongside the chunks. Each entry records
the pinned source hash, requested absolute offset, actual encoded duration,
codec details, extraction command, byte count, and chunk SHA-256.

## Preview Workers AI requests

```sh
python3 scripts/remote-transcription-bakeoff/workers_ai.py \
  --manifest /private/tmp/opencast-transcription-bakeoff/chunks/manifest.json \
  --output-dir /private/tmp/opencast-transcription-bakeoff/results/large-v3-turbo \
  --ledger /private/tmp/opencast-transcription-bakeoff/attempts.jsonl \
  --language en \
  --model @cf/openai/whisper-large-v3-turbo
```

The preview estimates the maximum including retries without reading credentials.
Only add `--execute` after separate authorization for a transcription study.
Share one attempt ledger across its runs. Every attempt reserves the published
estimate before upload and counts against the cumulative $10 limit even if
interrupted. Use fresh directories for Turbo `en`, `es` and `auto` on the same
bytes. Auto omits the hint. Check downstream language defaults separately.
Resuming requires matching source, chunk, interval, model, language and reply
hash. Preserve failed attempts and use a fresh destination for a rerun.

For an authorized upload the driver obtains the current credential and account metadata from the
already-authenticated Wrangler session and runs Wrangler in an automatically
deleted temporary working directory. It never puts credentials or account IDs
in its console or result files. Raw model outputs stay under the requested
temporary output directory; the console and `run.json` contain timing and
request metadata only.

## Stitch and evaluate

```sh
cargo build --offline --locked --manifest-path Server/RemoteTranscriptionWorker/Cargo.toml \
  --example replay_stitch --target-dir /private/tmp/opencast-transcription-bakeoff/build
BRIDGE=/private/tmp/opencast-transcription-bakeoff/build/debug/examples/replay_stitch
python3 scripts/remote-transcription-bakeoff/evaluate.py \
  --worker-bridge "$BRIDGE" \
  --manifest /private/tmp/opencast-transcription-bakeoff/chunks/manifest.json \
  --truth /path/to/pinned-reference.json \
  --local-baseline /path/to/exact-source-local-tiny.json \
  --candidate turbo=/private/tmp/opencast-transcription-bakeoff/results/large-v3-turbo/run.json \
  --output /private/tmp/opencast-transcription-bakeoff/evaluation.json
```

Turbo uses the worker's stitcher. The bridge detects outstanding gaps and
applies only recorded repair replies in worker order. A record's optional
`repairs` array holds `gap_start`, `slice_start` (seconds within the chunk)
and the decoded `response`. No new repair is requested. Other providers use
the midpoint comparison. Check native timestamp errors before normalization,
single-word seams and the worst local offsets alongside WER. Listen to
important cuts. Recognition disagreement alone cannot establish lost audio.

Compare either committed v2 fixture with the current worker offline. This
writes a fresh metrics file and leaves both fixture contracts intact.

```sh
python3 scripts/remote-transcription-bakeoff/make_golden_fixtures.py \
  --worker-bridge "$BRIDGE" \
  --input-fixture Packages/OpenCastTranscription/Tests/OpenCastTranscriptionTests/Fixtures/RemoteTranscriptionSeamDuplicateStitch.json \
  --output /private/tmp/opencast-transcription-bakeoff/seam-review.json
```

## Regenerate historical v2 stitch fixtures

The committed full fixture embeds its raw model chunks, so contract-only
changes can regenerate it without another inference run:

```sh
python3 scripts/remote-transcription-bakeoff/make_golden_fixtures.py \
  --input-fixture Packages/OpenCastTranscription/Tests/OpenCastTranscriptionTests/Fixtures/RemoteTranscriptionGoldenStitch.json \
  --output Packages/OpenCastTranscription/Tests/OpenCastTranscriptionTests/Fixtures/RemoteTranscriptionGoldenStitch.json
```

For preserved stitch-debug responses named `<index>.json`, generate the
metadata-minimized regression fixture with only exact words intersecting the
2-second overlap windows:

```sh
python3 scripts/remote-transcription-bakeoff/make_golden_fixtures.py \
  --debug-results-dir /path/to/responses \
  --debug-job-id job-example \
  --output Packages/OpenCastTranscription/Tests/OpenCastTranscriptionTests/Fixtures/RemoteTranscriptionSeamDuplicateStitch.json
```

Each extracted chunk records the raw response SHA-256. The v2 generator aligns
normalized overlap words one-to-one within the pinned 0.9-second epsilon and
keeps the copy selected by the pair's consensus timestamp midpoint.

Re-vet every generated fixture before committing it. It must contain no URLs,
account/install identifiers, job history, credentials, or customer media.
