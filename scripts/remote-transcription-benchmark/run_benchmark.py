#!/usr/bin/env python3
"""Remote transcription speed benchmark driver.

Runs the development-bearer synthetic flow against a self-hosted Worker for
each given enclosure URL: fetch the enclosure locally -> hash ->
create job -> report source identity -> poll (server-paced) -> result -> ack,
capturing every poll response with local timestamps plus the server's
`phase_timestamps`. If an R2 bucket is configured, it also verifies cleanup.
One JSON row per run is appended under the output directory.

Set `OPENCAST_REMOTE_TRANSCRIPTION_BASE_URL` and
`OPENCAST_REMOTE_TRANSCRIPTION_CLIENT_TOKEN` in the environment. Optionally
set `OPENCAST_REMOTE_TRANSCRIPTION_R2_BUCKET` to enable cleanup verification.
The token is never taken from arguments and never printed.
Generated rows contain enclosure URLs and job history; keep them outside Git.

Host prerequisites: `ffprobe` (ships with ffmpeg, e.g. `brew install ffmpeg`)
for the local duration measurement, and `yarn`/`wrangler` credentials able to
read the dev R2 bucket for cleanup verification.

Account-wide balance deltas (settlement and reservation gates) assume this
dev account runs nothing else concurrently; another active or abandoned job
would masquerade as a settlement mismatch. The script records a failed gate
if the account already holds a reservation at start.

Validation is deferred: after the job is created, observations and gate
failures are accumulated instead of raised, so result retrieval,
acknowledgement, balance inspection, R2 cleanup verification, and the JSON
row are always attempted. The row carries `failed_gates`; the exit status
reflects them only after the evidence is written.

`--job exact-upload` runs a separate job instead: it takes the exact-device
upload path, PUTs the enclosure's first part to the `UploadPart` URL the
Worker presigned, records R2's answer, then cancels the job (which aborts the
multipart upload) and checks that nothing was spent or left in R2. Its row
carries `"job_kind": "exact_upload"`.

Usage:
  python3 scripts/remote-transcription-benchmark/run_benchmark.py \
      --label ep15-c1 --url https://example.com/episode.mp3 \
      [--out /private/tmp/remote-transcription-benchmark-runs] \
      [--note "concurrency=1 cold"] [--stability-check] \
      [--require-probing-eta] [--language es]
  python3 scripts/remote-transcription-benchmark/run_benchmark.py \
      --job exact-upload --label seed-upload --url https://example.com/episode.mp3
"""

import argparse
import hashlib
import http.client
import json
import math
import os
import re
import secrets
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
WORKER_DIR = REPO_ROOT / "Server" / "RemoteTranscriptionWorker"
BASE_URL = os.environ.get(
    "OPENCAST_REMOTE_TRANSCRIPTION_BASE_URL",
    "https://remote-transcription.example.com/development",
).rstrip("/")
R2_BUCKET = os.environ.get("OPENCAST_REMOTE_TRANSCRIPTION_R2_BUCKET", "").strip()
CACHE_DIR = Path("/private/tmp/remote-transcription-benchmark-cache")
# The shared media profile (declared on create, like the app), kept so
# benchmark fetches reproduce the device and RTW requests. Not a listener
# parity or upload-success gate.
MEDIA_PROFILE = 2
USER_AGENT = "OpenCast-Media/2"
BENCHMARK_USER_AGENT = "OpenCast-Benchmark/0.5"
SCHEMA_VERSION = 1
EXACT_UPLOAD_JOB_KIND = "exact_upload"
R2_S3_HOST_SUFFIX = ".r2.cloudflarestorage.com"
# Set only by the offline harness: a checked grant URL's path and query go to
# its local fake of R2 instead of the grant's host.
TEST_R2_ENDPOINT_ENV = "OPENCAST_BENCHMARK_TEST_R2_ENDPOINT"
CREATE_ATTEMPTS = 3
MAX_REQUEST_ID_BYTES = 64
# The Worker's job ids: "job-" and 16 random bytes in unpadded base64url.
JOB_ID = re.compile(r"job-[A-Za-z0-9_-]{22}")
API_ERROR_CODE = re.compile(r"[a-z]+(?:_[a-z]+)*")
ANSI_ESCAPE = re.compile(r"\x1b\[[0-9;]*m")
WRANGLER_MISSING_KEY = "✘ [ERROR] The specified key does not exist."
TERMINAL_STATES = {"acknowledged", "cancelled", "failed"}
MICRO_USD_PER_AUDIO_MINUTE = 0.0005  # published whisper-large-v3-turbo rate

# Mirror of the server's calibrated native scan budget (src/eta.rs): a
# `delayed` probing classification is legitimate once this much time has
# passed since the first durable source_matched/probing timestamp.
PROBE_AND_RESERVATION_SECONDS = 4.0
NATIVE_WALK_SECONDS_PER_MB = 0.3
DELAYED_GRACE_SECONDS = 30.0


def read_bearer() -> str:
    bearer = os.environ.get("OPENCAST_REMOTE_TRANSCRIPTION_CLIENT_TOKEN", "").strip()
    if bearer:
        return bearer
    sys.exit("OPENCAST_REMOTE_TRANSCRIPTION_CLIENT_TOKEN is required")


def api_request(bearer: str, path: str, body: dict) -> urllib.request.Request:
    return urllib.request.Request(
        f"{BASE_URL}{path}",
        data=json.dumps(body).encode(),
        headers={
            "authorization": f"Bearer {bearer}",
            "content-type": "application/json",
            # Cloudflare's edge 403s the default Python-urllib user agent.
            "user-agent": BENCHMARK_USER_AGENT,
        },
        method="POST",
    )


class RefuseRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args):
        return None


# urllib would carry the bearer header to whatever host a redirect names.
API_OPENER = urllib.request.build_opener(RefuseRedirect)


def api(bearer: str, path: str, body: dict) -> dict:
    with API_OPENER.open(api_request(bearer, path, body), timeout=120) as response:
        return json.loads(response.read())


def error_code_of(body):
    code = body.get("error") if isinstance(body, dict) else None
    if isinstance(code, str) and len(code) <= 64 and API_ERROR_CODE.fullmatch(code):
        return code
    return None


def api_call(bearer: str, path: str, body: dict) -> tuple:
    """(status, JSON body). Never raises: an error answer comes back as its
    error code alone, and an unreachable or unreadable answer as None."""
    status = None
    try:
        with API_OPENER.open(api_request(bearer, path, body), timeout=120) as response:
            status = response.status
            return status, json.loads(response.read())
    except urllib.error.HTTPError as error:
        try:
            return error.code, {"error": error_code_of(json.loads(error.read()))}
        except (OSError, http.client.HTTPException, ValueError):
            return error.code, None
    except (OSError, http.client.HTTPException, ValueError):
        return status, None


def api_failure(status, body) -> dict:
    """A failed answer's body can hold a presigned URL: only these two leave it."""
    return {"status": status, "error": error_code_of(body)}


def object_at(body, key: str) -> dict:
    value = body.get(key) if isinstance(body, dict) else None
    return value if isinstance(value, dict) else {}


def answered_state(status, body, job_id: str):
    """A job answer counts only as a 200 naming this job and a state."""
    job = object_at(body, "job")
    state = job.get("state")
    if status == 200 and job.get("job_id") == job_id and isinstance(state, str) and state:
        return state
    return None


def fetch_enclosure(url: str) -> Path:
    CACHE_DIR.mkdir(parents=True, exist_ok=True)
    name = hashlib.sha256(url.encode()).hexdigest()[:16] + ".mp3"
    target = CACHE_DIR / name
    if not target.exists():
        request = urllib.request.Request(url, headers={"user-agent": USER_AGENT})
        with urllib.request.urlopen(request, timeout=300) as response, open(
            target, "wb"
        ) as out:
            while True:
                chunk = response.read(1 << 20)
                if not chunk:
                    break
                out.write(chunk)
    return target


def sha256_of(path: Path) -> str:
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        for chunk in iter(lambda: handle.read(1 << 20), b""):
            digest.update(chunk)
    return digest.hexdigest()


def sanitized_stderr(stderr: str, limit: int = 300) -> str:
    lines = [line.strip() for line in (stderr or "").splitlines() if line.strip()]
    return " | ".join(lines)[:limit] or "(no stderr)"


def duration_of(path: Path) -> float:
    try:
        completed = subprocess.run(
            [
                "ffprobe",
                "-v",
                "error",
                "-show_entries",
                "format=duration",
                "-of",
                "default=noprint_wrappers=1:nokey=1",
                str(path),
            ],
            capture_output=True,
            text=True,
        )
    except FileNotFoundError:
        sys.exit(
            "ffprobe not found on PATH; it is a host prerequisite "
            "(ships with ffmpeg, e.g. `brew install ffmpeg`)"
        )
    if completed.returncode != 0:
        sys.exit(
            f"ffprobe failed for {path} (exit {completed.returncode}): "
            f"{sanitized_stderr(completed.stderr)}"
        )
    text = completed.stdout.strip()
    if not text or text == "N/A":
        sys.exit(
            f"ffprobe reported no duration for {path} (output {text!r}); "
            "is this a valid audio file?"
        )
    try:
        duration = float(text)
    except ValueError:
        sys.exit(f"ffprobe duration not parseable for {path}: {text!r}")
    if not math.isfinite(duration) or duration <= 0:
        sys.exit(f"ffprobe returned invalid duration for {path}: {duration}")
    return duration


def stability_check(url: str) -> bool:
    """Fetch the enclosure twice over separate connections; DAI hosts serve
    different bytes per fetch and would only waste a server-side mismatch."""
    hashes = []
    for _ in range(2):
        request = urllib.request.Request(url, headers={"user-agent": USER_AGENT})
        digest = hashlib.sha256()
        with urllib.request.urlopen(request, timeout=300) as response:
            while True:
                chunk = response.read(1 << 20)
                if not chunk:
                    break
                digest.update(chunk)
        hashes.append(digest.hexdigest())
    return hashes[0] == hashes[1]


def dev_r2_s3_host():
    """R2_S3_HOST from the development lane's [vars] in the Worker's wrangler.toml."""
    section = None
    for line in (WORKER_DIR / "wrangler.toml").read_text().splitlines():
        if line.startswith("["):
            section = line.strip()
        match = re.match(r'R2_S3_HOST\s*=\s*"([0-9a-f]{32}\.r2\.cloudflarestorage\.com)"', line)
        if section == "[vars]" and match:
            return match.group(1)
    return None


def wrangler_object_status(key: str) -> str:
    """'present', 'absent', or 'error: …'. Wrangler reports every remote 404,
    a wrong account's or bucket's included, as its missing-key error: the
    lookup names the dev account, and nothing else counts as absent."""
    host = dev_r2_s3_host()
    if host is None:
        return "error: no development R2_S3_HOST in wrangler.toml to name the account"
    try:
        result = subprocess.run(
            [
                str(REPO_ROOT / "node_modules" / ".bin" / "wrangler"),
                "r2", "object", "get", f"{R2_BUCKET}/{key}", "--remote", "--pipe",
            ],
            cwd=WORKER_DIR,
            env={**os.environ, "CLOUDFLARE_ACCOUNT_ID": host.split(".")[0]},
            stdout=subprocess.DEVNULL,
            stderr=subprocess.PIPE,
            encoding="utf-8",
            errors="replace",
        )
    except FileNotFoundError:
        return "error: root wrangler binary missing; run `yarn install` at the repo root"
    if result.returncode == 0:
        return "present"
    stderr = ANSI_ESCAPE.sub("", result.stderr or "")
    errors = [line.strip() for line in stderr.splitlines() if "[ERROR]" in line]
    if result.returncode == 1 and errors == [WRANGLER_MISSING_KEY]:
        return "absent"
    return f"error: exit {result.returncode}: {sanitized_stderr(stderr)}"


def verify_r2_cleanup(job_id: str, chunk_count: int) -> dict:
    if not R2_BUCKET:
        return {"skipped": True, "reason": "R2 bucket not configured"}
    keys = [
        f"raw/{job_id}/source",
        f"uploads/{job_id}/source",
        f"results/{job_id}/transcript.json",
    ]
    keys += [f"chunks/{job_id}/{index}.mp3" for index in range(chunk_count)]
    keys += [f"responses/{job_id}/{index}.json" for index in range(chunk_count)]
    leftovers = []
    errors = []
    for key in keys:
        status = wrangler_object_status(key)
        if status == "present":
            leftovers.append(key)
        elif status != "absent":
            errors.append({"key": key, "error": status})
    return {
        "checked_keys": len(keys),
        "leftover_keys": leftovers,
        "verification_errors": errors,
    }


def record_probing_observation(observations: list, job: dict, at: float) -> None:
    progress = job.get("progress")
    if not isinstance(progress, dict):
        progress = {}
    observations.append(
        {
            "at": at,
            "estimate_status": progress.get("estimate_status"),
            "estimated_remaining_seconds": progress.get(
                "estimated_remaining_seconds"
            ),
        }
    )


def is_positive_on_track(observation: dict) -> bool:
    return (
        observation.get("estimate_status") == "on_track"
        and isinstance(observation.get("estimated_remaining_seconds"), int)
        and observation["estimated_remaining_seconds"] > 0
    )


def evaluate_probing_observations(
    observations: list, byte_count: int, states: dict
) -> list:
    """Deferred phase-aware gate checks over the recorded probing polls.

    A positive on-track ETA is required at least once when
    --require-probing-eta asked for it (checked by the caller). `delayed`
    is a failure only when observed before the calibrated scan budget plus
    grace has elapsed since the first durable source_matched/probing
    timestamp; a legitimately over-budget delayed scan is not a server
    failure. Any other status (missing progress, queued during probing with
    no ETA, unknown strings) fails the observation.
    """
    failures = []
    first_native = min(
        (
            states[state]
            for state in ("source_matched", "probing")
            if isinstance(states.get(state), (int, float))
        ),
        default=None,
    )
    budget = (
        PROBE_AND_RESERVATION_SECONDS
        + byte_count / 1_000_000.0 * NATIVE_WALK_SECONDS_PER_MB
        + DELAYED_GRACE_SECONDS
    )
    for observation in observations:
        if is_positive_on_track(observation):
            continue
        if observation.get("estimate_status") == "delayed":
            if first_native is None:
                failures.append(
                    {
                        "gate": "probing_delayed_without_phase_timestamp",
                        "detail": observation,
                    }
                )
            elif observation["at"] < first_native + budget:
                failures.append(
                    {
                        "gate": "probing_delayed_before_budget",
                        "detail": {
                            "observation": observation,
                            "budget_seconds": round(budget, 3),
                            "elapsed_seconds": round(
                                observation["at"] - first_native, 3
                            ),
                        },
                    }
                )
            continue
        failures.append({"gate": "probing_estimate_invalid", "detail": observation})
    return failures


def run(args: argparse.Namespace) -> dict:
    bearer = read_bearer()
    started_wall = time.time()

    local_path = fetch_enclosure(args.url)
    byte_count = local_path.stat().st_size
    sha256 = sha256_of(local_path)
    duration_seconds = duration_of(local_path)
    print(
        f"[{args.label}] enclosure {byte_count} bytes duration={duration_seconds:.3f}s "
        f"sha256={sha256[:12]}…"
    )

    if args.stability_check and not stability_check(args.url):
        sys.exit(f"[{args.label}] enclosure is NOT byte-stable across fetches; pick another episode")

    failures = []
    bootstrap = api(bearer, "/v1/remote-transcription/account/bootstrap", {"schema_version": SCHEMA_VERSION})
    balance_before = bootstrap["balance"]
    if balance_before.get("reserved_seconds"):
        failures.append(
            {
                "gate": "isolated_account_precondition",
                "detail": {
                    "reserved_seconds_at_start": balance_before["reserved_seconds"],
                },
            }
        )

    client_request_id = f"bench-{args.label}-{int(started_wall)}"
    created = api(
        bearer,
        "/v1/remote-transcription/jobs",
        {
            "schema_version": SCHEMA_VERSION,
            "client_request_id": client_request_id,
            "episode_id": f"bench-{sha256[:16]}",
            "enclosure_url": args.url,
            "declared_duration_seconds": duration_seconds,
            "media_profile": MEDIA_PROFILE,
            **({"language_code": args.language} if args.language else {}),
        },
    )
    job_id = created["job"]["job_id"]
    print(f"[{args.label}] job {job_id} created")

    # From here on, validation is deferred: record, never raise, so the
    # normal result/ack/balance/cleanup/row sequence always runs.

    # Report the identity only after the job is actually waiting for it
    # (mirrors the app and the workerd suite): a report that lands during
    # staging just stores the identity and returns the staging state, so the
    # pinned inline source_matched contract would be unobservable.
    pre_polls = []
    wait_deadline = time.time() + 120
    while time.time() < wait_deadline:
        poll = api(bearer, f"/v1/remote-transcription/jobs/{job_id}/poll", {"schema_version": SCHEMA_VERSION})
        pre_polls.append({"at": time.time(), "job": poll["job"]})
        if poll["job"]["state"] not in ("created", "staging_origin"):
            break
        time.sleep(1)
    if (pre_polls[-1]["job"]["state"] if pre_polls else None) != "waiting_for_device_source":
        failures.append(
            {
                "gate": "reached_waiting_for_device_source",
                "detail": {
                    "last_state": pre_polls[-1]["job"]["state"] if pre_polls else None,
                },
            }
        )

    source_response = api(
        bearer,
        f"/v1/remote-transcription/jobs/{job_id}/source",
        {
            "schema_version": SCHEMA_VERSION,
            "source_identity": {
                "sha256": sha256,
                "byte_count": byte_count,
                "duration_seconds": duration_seconds,
            },
        },
    )
    source_job = source_response.get("job") or {}
    source_observation = {
        "at": time.time(),
        "state": source_job.get("state"),
        "progress": source_job.get("progress"),
    }
    # The matching identity's immediate /source response is the pinned
    # inline-evaluation contract: source_matched with a positive on-track
    # ETA (never a response that merely armed an alarm and still reports
    # waiting_for_device_source).
    source_progress = source_job.get("progress") or {}
    if source_job.get("state") != "source_matched" or not is_positive_on_track(
        {
            "estimate_status": source_progress.get("estimate_status"),
            "estimated_remaining_seconds": source_progress.get(
                "estimated_remaining_seconds"
            ),
        }
    ):
        failures.append(
            {"gate": "source_response_matched_with_eta", "detail": source_observation}
        )

    polls = pre_polls
    probing_eta_observations = []
    state = source_job.get("state") or created["job"]["state"]
    result_payload = None
    ack_state = None
    while True:
        poll = api(bearer, f"/v1/remote-transcription/jobs/{job_id}/poll", {"schema_version": SCHEMA_VERSION})
        polls.append({"at": time.time(), "job": poll["job"]})
        state = poll["job"]["state"]
        if state == "probing":
            record_probing_observation(
                probing_eta_observations, poll["job"], polls[-1]["at"]
            )
        if state in ("result_ready", "delivered"):
            break
        if state in TERMINAL_STATES:
            break
        time.sleep(poll.get("poll_after_seconds", 5))

    if state in ("result_ready", "delivered"):
        try:
            result_payload = api(bearer, f"/v1/remote-transcription/jobs/{job_id}/result", {"schema_version": SCHEMA_VERSION})
            normalized = result_payload["result"]["provenance"]["normalized_transcript_sha256"]
            ack = api(
                bearer,
                f"/v1/remote-transcription/jobs/{job_id}/ack",
                {"schema_version": SCHEMA_VERSION, "normalized_transcript_sha256": normalized},
            )
            ack_state = (ack.get("job") or {}).get("state")
        except Exception as error:  # record, keep gathering evidence
            failures.append(
                {"gate": "result_or_ack_request", "detail": repr(error)[:300]}
            )

    final_poll = api(bearer, f"/v1/remote-transcription/jobs/{job_id}/poll", {"schema_version": SCHEMA_VERSION})
    polls.append({"at": time.time(), "job": final_poll["job"]})
    balance_after = api(bearer, "/v1/remote-transcription/account/bootstrap", {"schema_version": SCHEMA_VERSION})["balance"]

    job = final_poll["job"]
    timestamps = job.get("phase_timestamps") or {}
    states = timestamps.get("states") or {}
    chunk_spans = timestamps.get("chunks") or []
    progress = job.get("progress") or {}
    chunk_count = progress.get("chunks_total") or 0
    cleanup = verify_r2_cleanup(job_id, chunk_count) if job["state"] in TERMINAL_STATES else {"skipped": True}

    result_summary = None
    if result_payload and args.save_result:
        Path(args.save_result).write_text(json.dumps(result_payload, indent=2) + "\n")
    if result_payload:
        result = result_payload["result"]
        result_summary = {
            "language_code": result.get("language_code"),
            "duration_seconds": result["duration_seconds"],
            "segments": len(result["segments"]),
            "normalized_transcript_sha256": result["provenance"]["normalized_transcript_sha256"],
            "chunk_manifest_sha256": result["provenance"]["chunk_manifest_sha256"],
            "model": result["provenance"]["model_identifier"],
        }

    duration = (result_summary or {}).get("duration_seconds") or 0
    retried_seconds = sum(
        span.get("failed_attempts", 0) * 300 for span in chunk_spans
    )
    estimated_cost_usd = ((duration + retried_seconds) / 60.0) * MICRO_USD_PER_AUDIO_MINUTE

    # --- Deferred gates (the job is terminal/observed; evidence is intact).
    failures.extend(
        evaluate_probing_observations(probing_eta_observations, byte_count, states)
    )
    if args.require_probing_eta and not any(
        is_positive_on_track(observation)
        for observation in probing_eta_observations
    ):
        failures.append(
            {
                "gate": "probing_eta_required",
                "detail": f"{len(probing_eta_observations)} probing polls, none on-track",
            }
        )
    if job["state"] != "acknowledged":
        failures.append(
            {
                "gate": "final_state_acknowledged",
                "detail": {"final_state": job["state"], "ack_state": ack_state,
                           "error": job.get("error")},
            }
        )
    settled_seconds = balance_before["available_seconds"] - balance_after["available_seconds"]
    if result_summary:
        expected_settlement = math.ceil(result_summary["duration_seconds"])
        if settled_seconds != expected_settlement:
            failures.append(
                {
                    "gate": "exact_settlement",
                    "detail": {"expected": expected_settlement, "settled": settled_seconds},
                }
            )
    else:
        failures.append({"gate": "result_retrieved", "detail": "no result payload"})
    if balance_after["reserved_seconds"] != 0:
        failures.append(
            {
                "gate": "zero_reservation_after",
                "detail": {"reserved_seconds": balance_after["reserved_seconds"]},
            }
        )
    if cleanup.get("leftover_keys"):
        failures.append(
            {"gate": "r2_cleanup_empty", "detail": cleanup["leftover_keys"]}
        )
    if cleanup.get("verification_errors"):
        failures.append(
            {
                "gate": "r2_cleanup_verification",
                "detail": cleanup["verification_errors"],
            }
        )

    return {
        "label": args.label,
        "note": args.note,
        "enclosure_url": args.url,
        "requested_language_code": args.language,
        "source_identity": {
            "sha256": sha256,
            "byte_count": byte_count,
            "duration_seconds": duration_seconds,
        },
        "job_id": job_id,
        "final_state": job["state"],
        "error": job.get("error"),
        "chunks_total": chunk_count,
        "phase_timestamps": states,
        "chunk_ai_spans": chunk_spans,
        "source_response": source_observation,
        "probing_eta_observations": probing_eta_observations,
        "result": result_summary,
        "settled_seconds": settled_seconds,
        "balance_reserved_after": balance_after["reserved_seconds"],
        "estimated_workers_ai_cost_usd": round(estimated_cost_usd, 5),
        "r2_cleanup": cleanup,
        "failed_gates": failures,
        "wall_started_at": started_wall,
        "wall_ended_at": time.time(),
        "polls": polls,
    }


def r2_error_code(body: bytes):
    match = re.search(rb"<Code>([^<]{1,64})</Code>", body or b"")
    return match.group(1).decode(errors="replace") if match else None


def put_part(url: str, body: bytes) -> dict:
    """The dev bearer never goes to R2: the URL's query carries the signature."""
    request = urllib.request.Request(
        url,
        data=body,
        headers={
            "content-type": "application/octet-stream",
            "user-agent": BENCHMARK_USER_AGENT,
        },
        method="PUT",
    )
    answer = {"at": time.time(), "bytes": len(body)}
    try:
        with urllib.request.urlopen(request, timeout=120) as response:
            answer.update(
                status=response.status,
                etag_present=bool(response.headers.get("etag")),
                r2_error_code=None,
            )
    except urllib.error.HTTPError as error:
        try:
            body = error.read()
        except (OSError, http.client.HTTPException):
            body = b""
        answer.update(status=error.code, etag_present=False, r2_error_code=r2_error_code(body))
    except (OSError, http.client.HTTPException) as error:
        reason = error.reason if isinstance(error, urllib.error.URLError) else type(error).__name__
        answer.update(
            status=None,
            etag_present=False,
            r2_error_code=None,
            transport_error=str(reason)[:200],
        )
    return answer


def presigned_url_summary(url: str) -> dict:
    """The URL is a bearer credential: record its shape, never the URL."""
    parsed = urllib.parse.urlsplit(url)
    query = dict(urllib.parse.parse_qsl(parsed.query))
    return {
        "scheme": parsed.scheme,
        "host_is_r2_s3": (parsed.hostname or "").endswith(R2_S3_HOST_SUFFIX),
        "algorithm": query.get("X-Amz-Algorithm"),
        "amz_date": query.get("X-Amz-Date"),
        "expires_seconds": query.get("X-Amz-Expires"),
        "signed_headers": query.get("X-Amz-SignedHeaders"),
        "part_number": query.get("partNumber"),
        "signature_present": bool(query.get("X-Amz-Signature")),
    }


def grant_mismatches(url: str, upload_id, part_size, job_id: str, r2_host) -> list:
    """The parts of a grant that do not name part 1 of this job's upload in
    the dev bucket with a positive part size."""
    parsed = urllib.parse.urlsplit(url)
    query = urllib.parse.parse_qs(parsed.query, keep_blank_values=True)
    checks = {
        "scheme": parsed.scheme == "https",
        "host": parsed.netloc == r2_host,
        "bucket": parsed.path.split("/")[1:2] == [R2_BUCKET],
        "key": parsed.path.split("/", 2)[2:] == [f"uploads/{job_id}/source"],
        "part_number": query.get("partNumber") == ["1"],
        "upload_id": bool(upload_id) and query.get("uploadId") == [upload_id],
        "part_size_bytes": type(part_size) is int and part_size > 0,
    }
    return [name for name, matched in checks.items() if not matched]


def run_exact_upload(args: argparse.Namespace) -> dict:
    bearer = read_bearer()
    started_wall = time.time()
    test_r2_endpoint = os.environ.get(TEST_R2_ENDPOINT_ENV)
    if test_r2_endpoint and any(
        urllib.parse.urlsplit(origin).hostname != "127.0.0.1" for origin in (test_r2_endpoint, BASE_URL)
    ):
        sys.exit(f"{TEST_R2_ENDPOINT_ENV} needs it and the Worker API at 127.0.0.1")

    local_path = fetch_enclosure(args.url)
    identity = {
        "sha256": sha256_of(local_path),
        "byte_count": local_path.stat().st_size,
        "duration_seconds": duration_of(local_path),
    }
    declared_url = "http://" + args.url.split("://", 1)[-1]
    print(f"[{args.label}] exact upload of {identity['byte_count']} bytes")

    failures = []
    left_behind = []
    states = {}
    path = "/v1/remote-transcription/jobs"
    schema = {"schema_version": SCHEMA_VERSION}

    status, bootstrap = api_call(bearer, "/v1/remote-transcription/account/bootstrap", schema)
    if status != 200:
        sys.exit(f"[{args.label}] bootstrap failed: {api_failure(status, bootstrap)}")
    balance_before = bootstrap["balance"]
    if balance_before.get("reserved_seconds"):
        failures.append(
            {
                "gate": "isolated_account_precondition",
                "detail": {"reserved_seconds_at_start": balance_before["reserved_seconds"]},
            }
        )

    suffix = f"-{int(started_wall)}-{secrets.token_hex(4)}"
    label_share = args.label.encode()[: MAX_REQUEST_ID_BYTES - len("bench-" + suffix)]
    request_id = f"bench-{label_share.decode(errors='ignore')}{suffix}"
    row = {
        "job_kind": EXACT_UPLOAD_JOB_KIND,
        "label": args.label,
        "note": args.note,
        "enclosure_url": args.url,
        "requested_language_code": args.language,
        "declared_enclosure_url": declared_url,
        "source_identity": identity,
        "client_request_id": request_id,
        "job_id": None,
        "states": states,
        "upload_start": None,
        "upload_part_put": None,
        "abort_probe": None,
        "balance": None,
        "r2_cleanup": {"skipped": True},
        "left_behind": left_behind,
        "failed_gates": failures,
        "test_r2_endpoint": test_r2_endpoint,
        "wall_started_at": started_wall,
    }

    create = {
        **schema,
        "client_request_id": request_id,
        "episode_id": f"bench-{identity['sha256'][:16]}",
        "enclosure_url": declared_url,
        "declared_duration_seconds": identity["duration_seconds"],
        "media_profile": MEDIA_PROFILE,
        **({"language_code": args.language} if args.language else {}),
    }
    # A lost answer may still have made the job; the same request id attaches to it.
    for attempt in range(1, CREATE_ATTEMPTS + 1):
        status, created = api_call(bearer, path, create)
        job_id = object_at(created, "job").get("job_id") if status == 200 else None
        refused = status is not None and 400 <= status < 500
        if job_id is not None or refused:
            break
    if not (isinstance(job_id, str) and JOB_ID.fullmatch(job_id)):
        detail = {**api_failure(status, created), "attempts": attempt}
        if job_id is not None:
            detail["mismatched"] = ["job_id"]
        failures.append({"gate": "job_created", "detail": detail})
        if attempt > 1 or not refused:
            left_behind.append(f"job for client request {request_id}: state unknown")
        row["wall_ended_at"] = time.time()
        return row
    row["job_id"] = job_id
    states["created"] = object_at(created, "job").get("state")
    print(f"[{args.label}] job {job_id} created in {states['created']}")
    if states["created"] != "exact_upload_required":
        failures.append({"gate": "created_exact_upload_required", "detail": states["created"]})

    target = body = None
    try:
        status, source = api_call(bearer, f"{path}/{job_id}/source", {**schema, "source_identity": identity})
        states["after_source"] = answered_state(status, source, job_id)
        if states["after_source"] is None:
            failures.append({"gate": "source_reported", "detail": api_failure(status, source)})

        status, grant = api_call(bearer, f"{path}/{job_id}/upload/start", schema)
        parts = grant.get("parts") if status == 200 and isinstance(grant, dict) else None
        if not parts:
            row["upload_start"] = api_failure(status, grant)
            failures.append({"gate": "upload_start_granted", "detail": row["upload_start"]})
        else:
            part = parts[0]
            mismatched = grant_mismatches(
                part["url"], grant["upload_key_id"], grant["part_size_bytes"], job_id, dev_r2_s3_host()
            )
            if mismatched:
                row["upload_start"] = {"status": status, "mismatched": mismatched}
                failures.append({"gate": "grant_url_matched", "detail": {"mismatched": mismatched}})
            else:
                row["upload_start"] = {
                    "status": status,
                    "part_size_bytes": grant["part_size_bytes"],
                    "part_count": grant["part_count"],
                    "parts_granted": len(parts),
                    "first_part_url": presigned_url_summary(part["url"]),
                }
                target = part["url"]
                if test_r2_endpoint:
                    target = urllib.parse.urlunsplit(
                        urllib.parse.urlsplit(test_r2_endpoint)[:2] + urllib.parse.urlsplit(target)[2:]
                    )
                with open(local_path, "rb") as handle:
                    body = handle.read(grant["part_size_bytes"])
                put = put_part(target, body)
                put["part_number"] = 1
                row["upload_part_put"] = put
                if put["status"] != 200 or not put["etag_present"]:
                    failures.append({"gate": "r2_accepted_presigned_put", "detail": put})
    except Exception as error:
        failures.append({"gate": "exact_upload_steps", "detail": type(error).__name__})

    status, cancelled = api_call(bearer, f"{path}/{job_id}/cancel", schema)
    states["after_cancel"] = answered_state(status, cancelled, job_id)
    if states["after_cancel"] is None:
        failures.append({"gate": "cancel_request", "detail": api_failure(status, cancelled)})

    try:
        # Whatever /upload/start answered, an upload may be open, and a part URL
        # outlives the cancel: only R2's NoSuchUpload shows the upload is gone.
        accepted = (row["upload_part_put"] or {}).get("status") == 200
        probe = put_part(target, body) if accepted else None
        row["abort_probe"] = probe
        if not (probe and probe["status"] == 404 and probe["r2_error_code"] == "NoSuchUpload"):
            still_open = probe is not None and 200 <= (probe["status"] or 0) < 300
            left_behind.append(
                f"multipart upload of uploads/{job_id}/source {'still' if still_open else 'possibly'} open"
            )
            failures.append({"gate": "multipart_upload_aborted", "detail": probe or "not probed"})

        status, final = api_call(bearer, f"{path}/{job_id}/poll", schema)
        states["final"] = answered_state(status, final, job_id)
        if states["final"] != "cancelled":
            left_behind.append(f"job {job_id} in state {states['final']}")
            failures.append(
                {"gate": "final_state_cancelled", "detail": {**api_failure(status, final), "state": states["final"]}}
            )

        status, after = api_call(bearer, "/v1/remote-transcription/account/bootstrap", schema)
        balance_after = object_at(after, "balance")
        row["balance"] = {
            "available_before": balance_before.get("available_seconds"),
            "available_after": balance_after.get("available_seconds"),
            "reserved_after": balance_after.get("reserved_seconds"),
        }
        if (
            status != 200
            or not all(type(value) in (int, float) for value in row["balance"].values())
            or row["balance"]["available_after"] != row["balance"]["available_before"]
            or row["balance"]["reserved_after"] != 0
        ):
            failures.append({"gate": "no_spend", "detail": {"status": status, **row["balance"]}})

        cleanup = verify_r2_cleanup(job_id, 0)
        row["r2_cleanup"] = cleanup
        if cleanup["leftover_keys"]:
            left_behind.extend(cleanup["leftover_keys"])
            failures.append({"gate": "r2_cleanup_empty", "detail": cleanup["leftover_keys"]})
        if cleanup["verification_errors"]:
            failures.append({"gate": "r2_cleanup_verification", "detail": cleanup["verification_errors"]})
    except Exception as error:
        failures.append({"gate": "after_cancel_steps", "detail": type(error).__name__})

    row["wall_ended_at"] = time.time()
    return row


def main() -> None:
    parser = argparse.ArgumentParser(
        description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter
    )
    parser.add_argument("--label", required=True, help="short run label, e.g. ep45-c4-warm")
    parser.add_argument("--url", required=True, help="public MP3 enclosure URL")
    parser.add_argument("--language", help="optional Workers AI primary language code, e.g. es or yue")
    parser.add_argument("--note", default="", help="free-form context recorded in the row")
    parser.add_argument(
        "--save-result",
        default=None,
        help="also write the full /result payload (segments, words, provenance) to this path",
    )
    parser.add_argument("--stability-check", action="store_true", help="verify the enclosure is byte-stable before running")
    parser.add_argument(
        "--require-probing-eta",
        action="store_true",
        help="fail (after evidence capture) unless at least one probing poll "
        "carried a positive on-track ETA; a legitimately over-budget "
        "delayed scan alone does not satisfy or fail this",
    )
    parser.add_argument(
        "--out",
        default="/private/tmp/remote-transcription-benchmark-runs",
        help="directory for per-run JSON rows",
    )
    parser.add_argument(
        "--job",
        choices=("source-matched", "exact-upload"),
        default="source-matched",
        help="source-matched (default) transcribes the enclosure; exact-upload "
        "PUTs its first part to a URL the Worker presigned, then cancels",
    )
    args = parser.parse_args()
    if args.language is not None and not re.fullmatch(r"[a-z]{2,3}", args.language):
        parser.error("--language must be two or three lowercase ASCII letters")
    if args.job == "exact-upload" and (
        args.save_result or args.stability_check or args.require_probing_eta
    ):
        parser.error(
            "--save-result, --stability-check and --require-probing-eta "
            "apply to the source-matched job only"
        )

    row = run_exact_upload(args) if args.job == "exact-upload" else run(args)
    out_dir = Path(args.out)
    out_dir.mkdir(parents=True, exist_ok=True)
    out_path = out_dir / f"{args.label}.json"
    out_path.write_text(json.dumps(row, indent=2) + "\n")

    if args.job == "exact-upload":
        put = row["upload_part_put"] or {}
        probe = row["abort_probe"] or {}
        print(
            f"[{args.label}] put={put.get('status')} etag={put.get('etag_present')} "
            f"abort_probe={probe.get('status')} final={row['states'].get('final')} "
            f"left_behind={row['left_behind']} -> {out_path}"
        )
    else:
        states = row["phase_timestamps"]
        if states:
            ordered = sorted(states.items(), key=lambda item: item[1])
            phases = " -> ".join(f"{name}@{ts - ordered[0][1]}s" for name, ts in ordered)
            print(f"[{args.label}] phases: {phases}")
        print(
            f"[{args.label}] state={row['final_state']} settled={row['settled_seconds']}s "
            f"cost~${row['estimated_workers_ai_cost_usd']} cleanup_leftovers={row['r2_cleanup'].get('leftover_keys', 'n/a')} -> {out_path}"
        )
    if row["failed_gates"]:
        for failure in row["failed_gates"]:
            print(f"[{args.label}] FAILED GATE {failure['gate']}: {json.dumps(failure['detail'], default=str)}")
        sys.exit(2)
    print(f"[{args.label}] all gates passed")


if __name__ == "__main__":
    main()
