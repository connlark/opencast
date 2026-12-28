// Workerd-local integration tests: drive real HTTP requests through the
// compiled wasm Worker with local D1, R2, and Durable Object bindings, a
// mocked origin (global fetch), and the development-lane fake media/AI
// upstreams. Requires `build/index.js` (see `yarn build:worker`).
//
// The suite shares storage and one dev-bearer account (grant 1000s); tests
// run sequentially and their credit spends are cumulative by design.
import {
  SELF,
  createExecutionContext,
  createScheduledController,
  env,
  runDurableObjectAlarm,
  runInDurableObject,
  waitOnExecutionContext,
} from "cloudflare:test";
import { afterAll, afterEach, describe, expect, it, vi } from "vitest";
import RemoteTranscriptionWorker from "../build/index.js";

const BASE = "https://remote-transcription.integration.test";
const BEARER = "integration-test-bearer-token";
// Must match DEV_CREDIT_GRANT_SECONDS in vitest.config.mjs. Tests run
// sequentially against one account, so expected balances are written as
// GRANT minus the settled spend accumulated up to that point. Sized so the
// awaiting_credits test's 7000 s job stays unaffordable at its point in the
// suite (GRANT - 1200 < 7000) while the late stranded-job and release tests
// can still settle/reserve their 60 s jobs; the two deferred-settle charging
// cases raise the accumulated spend by 120 s, the two decode-rejection jobs
// at the end of the file need 352 s settled plus a 60 s reservation (+412),
// and mixed-error recovery adds two more 60 s settlements.
const GRANT = 7932;
// Must match the four *_DEADLINE_SECONDS state deadlines in vitest.config.mjs.
// They sit far beyond any test's wall time, so no test races one; the expiry
// tests move a job's stamped deadline into the past instead (see
// expireStateDeadline).
const STATE_DEADLINE_SECONDS = 600;
const ORIGIN_HOST = "https://origin.example.com";
// The origin-fetch media profile; pinned against the Worker's constants by
// scripts/check-media-ua-pins.sh.
const MEDIA_PROFILE = 2;
const MEDIA_USER_AGENT = "OpenCast-Media/2";
// Every origin request the Worker sends, in order, with its media headers.
const originRequests = [];
const ORIGIN_URL = `${ORIGIN_HOST}/audio.mp3`;
const ORIGIN_REDIRECT_URL = `${ORIGIN_HOST}/redirect/audio.mp3`;
const LARGE_ORIGIN_URL = `${ORIGIN_HOST}/large.mp3`;
// Podtrac/mgln class: the origin refuses Workers fetches outright.
const FAILING_ORIGIN_URL = `${ORIGIN_HOST}/blocked.mp3`;
// In-flight-cancel staging hook: the streamed body delivers
// one chunk, then parks on a test-controlled gate so stage_origin sits on
// `stream.next().await` until the spec releases it. The gate is a plain
// mutable flag polled with an in-context setTimeout — a promise resolved
// from the test context would wake a continuation holding the job DO's I/O
// objects and trip workerd's cross-Durable-Object I/O check.
const GATED_ORIGIN_URL = `${ORIGIN_HOST}/gated.mp3`;
// 109 bytes: past four AES blocks, the wasm build's multi-block path, and
// not a whole number of blocks.
const GATED_LONG_ORIGIN_URL =
  `${GATED_ORIGIN_URL}?episode=0042&via=dts.podtrac.com%2Fredirect.mp3%2Fchrt.fm%2Ftrack%2F7E1D`;
const stagingGate = { released: false };
// Fake S3 endpoint for presigned UploadPart PUTs (must match R2_S3_HOST /
// R2_S3_BUCKET in vitest.config.mjs); the fetch mock below maps PUTs onto
// the R2 binding's real multipart machinery.
const R2_SIM_PREFIX = "https://r2-sim.test/test-bucket/";
const PUSHOVER_URL = "https://api.pushover.net/1/messages.json";
const pushoverAlerts = [];

// Chunk sizes deliberately misaligned with the 8 MiB R2 part size: staging
// that flushes parts at whatever size the buffer crossed the boundary would
// upload non-final parts of 8 MiB + 1 and 8 MiB + 2 bytes, which R2 rejects
// at `complete` (all non-final parts must be byte-identical in size).
const LARGE_CHUNK_SIZES = [
  5 * 1024 * 1024,
  3 * 1024 * 1024 + 1,
  8 * 1024 * 1024 + 2,
  1_000_000,
];
const LARGE_ORIGIN_TOTAL = LARGE_CHUNK_SIZES.reduce((sum, size) => sum + size, 0);
let largeOriginBytes = null;

const originBytes = makeBytes(1_048_576, 7);
let originSha256 = null;

const realFetch = globalThis.fetch;
globalThis.fetch = async (input, init) => {
  const url = typeof input === "string" ? input : input.url;
  if (url.startsWith(ORIGIN_HOST)) {
    const headers = new Headers(typeof input === "string" ? init?.headers : input.headers);
    originRequests.push({
      url,
      userAgent: headers.get("user-agent"),
      acceptEncoding: headers.get("accept-encoding"),
    });
  }
  if (url === PUSHOVER_URL) {
    const rawBody = init?.body
      ?? (typeof input === "string" ? "" : await input.clone().text());
    const body = new URLSearchParams(rawBody);
    pushoverAlerts.push({
      token: body.get("token"),
      user: body.get("user"),
      title: body.get("title"),
      message: body.get("message"),
    });
    return Response.json({ status: 1, request: "test-request" });
  }
  if (url.startsWith(R2_SIM_PREFIX)) {
    // Presigned UploadPart PUT: apply it to the R2 binding's real multipart
    // upload so ETags, part bookkeeping, and complete/abort semantics are
    // miniflare's own.
    const parsed = new URL(url);
    const key = decodeURIComponent(
      parsed.pathname.replace("/test-bucket/", ""),
    );
    const partNumber = Number(parsed.searchParams.get("partNumber"));
    const uploadId = parsed.searchParams.get("uploadId");
    const body = init?.body ?? (typeof input === "string" ? null : input.body);
    try {
      const upload = env.TRANSCRIPTION_AUDIO.resumeMultipartUpload(
        key,
        uploadId,
      );
      const part = await upload.uploadPart(partNumber, body);
      return new Response(null, {
        status: 200,
        headers: { etag: part.etag },
      });
    } catch (error) {
      return new Response(String(error), { status: 400 });
    }
  }
  if (url === FAILING_ORIGIN_URL) {
    return new Response("blocked", { status: 500 });
  }
  if (url.startsWith(`${ORIGIN_HOST}/redirect/`)) {
    return new Response(null, {
      status: 302,
      headers: { location: ORIGIN_URL },
    });
  }
  if (url === LARGE_ORIGIN_URL) {
    largeOriginBytes ??= makeBytes(LARGE_ORIGIN_TOTAL, 11);
    let offset = 0;
    const sizes = [...LARGE_CHUNK_SIZES];
    const stream = new ReadableStream({
      pull(controller) {
        if (sizes.length === 0) {
          controller.close();
          return;
        }
        const size = sizes.shift();
        controller.enqueue(largeOriginBytes.subarray(offset, offset + size));
        offset += size;
      },
    });
    return new Response(stream, {
      status: 200,
      headers: {
        "content-type": "audio/mpeg",
        "content-length": String(LARGE_ORIGIN_TOTAL),
      },
    });
  }
  if (url === GATED_ORIGIN_URL || url === GATED_LONG_ORIGIN_URL) {
    let sentFirst = false;
    const stream = new ReadableStream({
      async pull(controller) {
        if (!sentFirst) {
          sentFirst = true;
          controller.enqueue(originBytes.subarray(0, 65_536));
          return;
        }
        while (!stagingGate.released) {
          await new Promise((resolve) => setTimeout(resolve, 100));
        }
        controller.close();
      },
    });
    return new Response(stream, {
      status: 200,
      headers: {
        "content-type": "audio/mpeg",
        "content-length": String(originBytes.length),
      },
    });
  }
  if (url.startsWith(ORIGIN_HOST)) {
    return new Response(originBytes, {
      status: 200,
      headers: {
        "content-type": "audio/mpeg",
        "content-length": String(originBytes.length),
      },
    });
  }
  return realFetch(input, init);
};

afterAll(() => {
  globalThis.fetch = realFetch;
});

// A test that fails mid-flight must not leave its job parked: with state
// deadlines far beyond the suite's wall time, a parked job would hold one of
// the account's two active slots and turn one failure into a cascade of 429s.
const createdJobIds = [];
afterEach(async ({ task }) => {
  const jobIds = createdJobIds.splice(0);
  if (task.result?.state !== "fail") {
    return;
  }
  for (const jobId of jobIds) {
    await post(`/v1/remote-transcription/jobs/${jobId}/cancel`, {
      schema_version: 1,
    }).catch(() => {});
  }
});

function makeBytes(count, seed) {
  const bytes = new Uint8Array(count);
  let state = seed >>> 0;
  for (let index = 0; index < count; index += 1) {
    state = (state * 1_664_525 + 1_013_904_223) >>> 0;
    bytes[index] = state & 0xff;
  }
  return bytes;
}

async function sha256Hex(bytes) {
  const digest = await crypto.subtle.digest("SHA-256", bytes);
  return [...new Uint8Array(digest)]
    .map((byte) => byte.toString(16).padStart(2, "0"))
    .join("");
}

function normalizedTranscript(text) {
  return text
    .toLowerCase()
    .replace(/[\u2018\u2019']/gu, "")
    .replace(/(\d),(\d)/gu, "$1$2")
    .replace(/[^a-z0-9 ]/gu, " ")
    .split(/\s+/u)
    .filter(Boolean)
    .join(" ");
}

async function normalizedTranscriptSha256(text) {
  return sha256Hex(new TextEncoder().encode(normalizedTranscript(text)));
}

async function post(path, body) {
  return SELF.fetch(`${BASE}${path}`, {
    method: "POST",
    headers: {
      authorization: `Bearer ${BEARER}`,
      "content-type": "application/json",
    },
    body: JSON.stringify(body ?? {}),
  });
}

async function bootstrapBalance() {
  const response = await post("/v1/remote-transcription/account/bootstrap", {
    schema_version: 1,
  });
  expect(response.status).toBe(200);
  return response.json();
}

// Poll variant for ledger moves that land from alarm turns (a deferred
// settle recovering, an abandoned settle freeing its hold).
async function waitForBalance(predicate, description, timeoutMs = 15_000) {
  const deadline = Date.now() + timeoutMs;
  let last;
  while (Date.now() < deadline) {
    last = (await bootstrapBalance()).balance;
    if (predicate(last)) {
      return last;
    }
    await new Promise((resolve) => setTimeout(resolve, 250));
  }
  throw new Error(`balance never ${description}; last=${JSON.stringify(last)}`);
}

async function createJob({
  clientRequestId,
  episodeId,
  durationSeconds,
  languageCode,
  enclosureUrl = ORIGIN_URL,
  adAnalysisRequested,
  podcastId,
  episodeTitle,
  podcastTitle,
  mediaProfile,
}) {
  const response = await post("/v1/remote-transcription/jobs", {
    schema_version: 1,
    client_request_id: clientRequestId,
    episode_id: episodeId,
    enclosure_url: enclosureUrl,
    declared_duration_seconds: durationSeconds,
    language_code: languageCode,
    ad_analysis_requested: adAnalysisRequested,
    podcast_id: podcastId,
    episode_title: episodeTitle,
    podcast_title: podcastTitle,
    media_profile: mediaProfile,
  });
  expect(response.status).toBe(200);
  const body = await response.json();
  expect(body.job.job_id).toBeTruthy();
  createdJobIds.push(body.job.job_id);
  return body.job;
}

async function reportSource(jobId, identity) {
  const response = await post(`/v1/remote-transcription/jobs/${jobId}/source`, {
    schema_version: 1,
    source_identity: identity,
  });
  expect(response.status).toBe(200);
  return (await response.json()).job;
}

async function pollJob(jobId) {
  const response = await post(`/v1/remote-transcription/jobs/${jobId}/poll`, {
    schema_version: 1,
  });
  expect(response.status).toBe(200);
  return response.json();
}

async function waitForState(jobId, states, timeoutMs = 20_000) {
  const deadline = Date.now() + timeoutMs;
  let last;
  while (Date.now() < deadline) {
    last = await pollJob(jobId);
    if (states.includes(last.job.state)) {
      return last;
    }
    await new Promise((resolve) => setTimeout(resolve, 250));
  }
  throw new Error(
    `job ${jobId} never reached ${states}; last=${JSON.stringify(last)}`,
  );
}

async function waitForJob(jobId, predicate, description, timeoutMs = 20_000) {
  const deadline = Date.now() + timeoutMs;
  let last;
  while (Date.now() < deadline) {
    last = await pollJob(jobId);
    if (predicate(last.job)) {
      return last;
    }
    await new Promise((resolve) => setTimeout(resolve, 250));
  }
  throw new Error(
    `job ${jobId} never reached ${description}; last=${JSON.stringify(last)}`,
  );
}

async function bucketKeys(prefix) {
  const listing = await env.TRANSCRIPTION_AUDIO.list({ prefix });
  return listing.objects.map((object) => object.key);
}

async function expectJobStorageEmpty(jobId) {
  for (const prefix of [
    `raw/${jobId}/`,
    `uploads/${jobId}/`,
    `chunks/${jobId}/`,
    `responses/${jobId}/`,
    `results/${jobId}/`,
  ]) {
    expect(await bucketKeys(prefix), prefix).toEqual([]);
  }
}

// Poll variant for cleanup that lands asynchronously (a parked step's
// bail-out re-deleting objects it re-created after resuming).
async function waitForJobStorageEmpty(jobId, timeoutMs = 10_000) {
  const deadline = Date.now() + timeoutMs;
  for (;;) {
    const keys = [];
    for (const prefix of [
      `raw/${jobId}/`,
      `uploads/${jobId}/`,
      `chunks/${jobId}/`,
      `responses/${jobId}/`,
      `results/${jobId}/`,
    ]) {
      keys.push(...(await bucketKeys(prefix)));
    }
    if (keys.length === 0) {
      return;
    }
    if (Date.now() > deadline) {
      throw new Error(`job ${jobId} storage never emptied; still holds ${keys}`);
    }
    await sleep(250);
  }
}

function sleep(ms) {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

function jobStub(jobId) {
  return env.TRANSCRIPTION_JOB.get(env.TRANSCRIPTION_JOB.idFromName(jobId));
}

// Deadline expiry in test time. The job must be parked in `state`; this
// checks that the state stamped the lane deadline and armed an alarm no later
// than it, then rewrites the persisted deadline into the past. The caller
// picks which gate sees it: runJobAlarm for the alarm path, a route call for
// an inline gate. Nothing here waits on a wall clock.
async function expireStateDeadline(jobId, state) {
  const now = Math.floor(Date.now() / 1000);
  const parked = await runInDurableObject(jobStub(jobId), async (_, durable) => {
    const record = JSON.parse(await durable.storage.get("job"));
    const snapshot = {
      state: record.state,
      deadline: record.state_deadline_at,
      alarm: await durable.storage.getAlarm(),
    };
    record.state_deadline_at = now - 1;
    await durable.storage.put("job", JSON.stringify(record));
    return snapshot;
  });
  expect(parked.state).toBe(state);
  expect(parked.deadline).toBeGreaterThan(now + STATE_DEADLINE_SECONDS - 120);
  expect(parked.deadline).toBeLessThanOrEqual(now + STATE_DEADLINE_SECONDS);
  expect(parked.alarm).not.toBeNull();
  expect(parked.alarm).toBeLessThan((parked.deadline + 1) * 1000);
  return parked;
}

// Runs the job's armed alarm now instead of waiting for it to come due.
// False means no alarm was armed (or its turn had already started).
async function runJobAlarm(jobId) {
  return runDurableObjectAlarm(jobStub(jobId));
}

async function deviceIdentity(durationSeconds) {
  originSha256 ??= await sha256Hex(originBytes);
  return {
    sha256: originSha256,
    byte_count: originBytes.length,
    duration_seconds: durationSeconds,
  };
}

describe("remote transcription dev lane", () => {
  it("serves health", async () => {
    const response = await SELF.fetch(`${BASE}/health`);
    expect(response.status).toBe(200);
  });

  it("rejects unauthenticated requests", async () => {
    const response = await SELF.fetch(
      `${BASE}/v1/remote-transcription/account/bootstrap`,
      {
        method: "POST",
        headers: { "content-type": "application/json" },
        body: JSON.stringify({ schema_version: 1 }),
      },
    );
    expect(response.status).toBe(401);
  });

  it("bootstraps the dev account with the fixed grant exactly once", async () => {
    const first = await bootstrapBalance();
    expect(first.schema_version).toBe(1);
    expect(first.account_id).toMatch(/^acct-/);
    expect(first.balance.available_seconds).toBe(GRANT);
    expect(first.balance.reserved_seconds).toBe(0);

    const second = await bootstrapBalance();
    expect(second.account_id).toBe(first.account_id);
    expect(second.balance.available_seconds).toBe(GRANT);
  });

  it("runs create -> hash match -> reserve -> chunk -> fake AI -> stitch -> result -> ack with verified deletes", async () => {
    // Report only after observing the waiting state, so this exercises the
    // inline match on /source rather than the staging turn's own evaluation.
    const source = await deviceIdentity(600);
    const matchedBefore =
      (await counterValues(["source_matched"])).source_matched ?? 0;
    const job = await createJob({
      clientRequestId: "e2e-normal-1",
      episodeId: "ep-e2e-1",
      durationSeconds: 600,
    });
    await waitForState(job.job_id, ["waiting_for_device_source"]);
    const matched = await reportSource(job.job_id, source);
    expect(matched.state).toBe("source_matched");
    expect(matched.progress).toMatchObject({ estimate_status: "on_track" });
    // Deterministic fixture (1 MiB / 600 s): scan floor ~4.3 s + one
    // 28 s wave + 3.8 s finalization ≈ 36 s, minus at most a few elapsed
    // seconds — bound the calibrated range, not just positivity.
    expect(matched.progress.estimated_remaining_seconds).toBeGreaterThanOrEqual(30);
    expect(matched.progress.estimated_remaining_seconds).toBeLessThanOrEqual(40);

    // A repeated report on the advanced job is an idempotent no-op.
    await reportSource(job.job_id, source);

    const ready = await waitForState(job.job_id, ["result_ready"]);
    // The source_matched transition counted exactly once across the inline
    // evaluation, its zero-delay alarm, and the repeated report.
    const matchedAfter =
      (await counterValues(["source_matched"])).source_matched ?? 0;
    expect(matchedAfter - matchedBefore).toBe(1);
    expect(ready.job.progress.chunks_total).toBe(3);
    expect(ready.job.progress.chunks_completed).toBe(3);

    // Charge point: exactly ceil(duration) settled, nothing more.
    const balance = (await bootstrapBalance()).balance;
    expect(balance.available_seconds).toBe(GRANT - 600);
    expect(balance.reserved_seconds).toBe(0);

    const resultResponse = await post(
      `/v1/remote-transcription/jobs/${job.job_id}/result`,
      { schema_version: 1 },
    );
    expect(resultResponse.status).toBe(200);
    expect(resultResponse.headers.get("cache-control")).toBe("no-store");
    const payload = await resultResponse.json();
    expect(payload.schema_version).toBe(1);
    expect(payload.result.source_identity.sha256).toBe(originSha256);
    expect(payload.result.duration_seconds).toBe(600);
    expect(payload.result.segments.length).toBeGreaterThan(0);
    expect(payload.result.segments[0].words.length).toBeGreaterThan(0);
    expect(payload.result.provenance.provider).toBe("cloudflare-workers-ai");
    expect(payload.result.provenance.pipeline_version).toBe("stitch-v3");
    expect(payload.result.provenance.chunk_audio_profile).toBe(
      "mp3-stream-copy-v1",
    );
    expect(payload.result.provenance.normalized_transcript_sha256).toMatch(
      /^[0-9a-f]{64}$/,
    );
    expect(payload.result.source_identity.sha256).toBe(source.sha256);
    expect(payload.result.source_identity.byte_count).toBe(source.byte_count);
    const resultWords = payload.result.segments.flatMap(
      (segment) => segment.words,
    );
    expect(resultWords.length).toBeGreaterThan(0);
    let previousSegmentStart = Number.NEGATIVE_INFINITY;
    let previousWordStart = Number.NEGATIVE_INFINITY;
    for (const segment of payload.result.segments) {
      expect(Number.isFinite(segment.start)).toBe(true);
      expect(Number.isFinite(segment.end)).toBe(true);
      expect(segment.start).toBeGreaterThanOrEqual(0);
      expect(segment.end).toBeGreaterThanOrEqual(segment.start);
      expect(segment.end).toBeLessThanOrEqual(payload.result.duration_seconds + 0.5);
      expect(segment.start + 0.001).toBeGreaterThanOrEqual(previousSegmentStart);
      previousSegmentStart = segment.start;
      expect(segment.text).toBe(segment.words.map(({ text }) => text).join(" "));
      for (const word of segment.words) {
        expect(word.text.trim().length).toBeGreaterThan(0);
        expect(Number.isFinite(word.start)).toBe(true);
        expect(Number.isFinite(word.end)).toBe(true);
        expect(word.start).toBeGreaterThanOrEqual(0);
        expect(word.end).toBeGreaterThanOrEqual(word.start);
        expect(word.end).toBeLessThanOrEqual(payload.result.duration_seconds + 0.5);
        expect(word.start + 0.001).toBeGreaterThanOrEqual(previousWordStart);
        previousWordStart = word.start;
      }
    }
    const rebuiltText = resultWords.map(({ text }) => text).join(" ");
    expect(payload.result.text).toBe(rebuiltText);
    expect(payload.result.provenance.normalized_transcript_sha256).toBe(
      await normalizedTranscriptSha256(rebuiltText),
    );

    // Duplicate (account, clientRequestID) attaches to the same job.
    const duplicate = await createJob({
      clientRequestId: "e2e-normal-1",
      episodeId: "ep-e2e-1",
      durationSeconds: 600,
    });
    expect(duplicate.job_id).toBe(job.job_id);

    const ackResponse = await post(
      `/v1/remote-transcription/jobs/${job.job_id}/ack`,
      {
        schema_version: 1,
        normalized_transcript_sha256:
          payload.result.provenance.normalized_transcript_sha256,
      },
    );
    expect(ackResponse.status).toBe(200);
    expect((await ackResponse.json()).job.state).toBe("acknowledged");

    await expectJobStorageEmpty(job.job_id);
  });

  it("routes a hash mismatch to exact-device upload and transcribes the uploaded bytes", async () => {
    // The device's copy (a DAI variant): what actually gets uploaded. The
    // report lands after explicitly observing the waiting state — this
    // exercises the inline mismatch path, not the alarm one.
    const deviceBytes = makeBytes(12 * 1024 * 1024 + 512 * 1024, 23);
    const deviceIdentityMismatch = {
      sha256: await sha256Hex(deviceBytes),
      byte_count: deviceBytes.length,
      duration_seconds: 600,
    };
    const deviceSha = deviceIdentityMismatch.sha256;
    const mismatchedBefore =
      (await counterValues(["source_mismatched"])).source_mismatched ?? 0;
    const job = await createJob({
      clientRequestId: "e2e-mismatch-1",
      episodeId: "ep-mismatch-1",
      durationSeconds: 600,
    });
    await waitForState(job.job_id, ["waiting_for_device_source"]);
    const inline = await reportSource(job.job_id, deviceIdentityMismatch);
    // The inline evaluation already routed the job: the response reports
    // the upload requirement, never a parked waiting state.
    expect(inline.state).toBe("exact_upload_required");

    // Mismatch: the server copy is deleted BEFORE upload capability exists.
    expect(await bucketKeys(`raw/${job.job_id}/`)).toEqual([]);

    // A repeated report is an idempotent no-op on the advanced state and
    // cannot double-count the transition.
    const repeat = await reportSource(job.job_id, deviceIdentityMismatch);
    expect(repeat.state).toBe("exact_upload_required");
    const mismatchedAfter =
      (await counterValues(["source_mismatched"])).source_mismatched ?? 0;
    expect(mismatchedAfter - mismatchedBefore).toBe(1);
    // Nothing spent or reserved while waiting for the upload.
    let balance = (await bootstrapBalance()).balance;
    expect(balance.available_seconds).toBe(GRANT - 600);
    expect(balance.reserved_seconds).toBe(0);

    const startResponse = await post(
      `/v1/remote-transcription/jobs/${job.job_id}/upload/start`,
      { schema_version: 1 },
    );
    expect(startResponse.status).toBe(200);
    const grant = await startResponse.json();
    expect(grant.part_size_bytes).toBe(5 * 1024 * 1024);
    expect(grant.part_count).toBe(3);
    expect(grant.parts.length).toBe(3);
    for (const part of grant.parts) {
      expect(part.url).toContain("X-Amz-Signature=");
      expect(part.url).toContain(`partNumber=${part.part_number}`);
      expect(part.expires_at).toBeGreaterThan(Date.now() / 1000);
    }

    // Idempotent re-start: same upload, fresh URLs.
    const restartResponse = await post(
      `/v1/remote-transcription/jobs/${job.job_id}/upload/start`,
      { schema_version: 1 },
    );
    expect(restartResponse.status).toBe(200);
    expect((await restartResponse.json()).upload_key_id).toBe(
      grant.upload_key_id,
    );

    // Refresh the last part's URL through upload/parts (the 403-refresh
    // path) and use the refreshed URL for its PUT.
    const refreshResponse = await post(
      `/v1/remote-transcription/jobs/${job.job_id}/upload/parts`,
      { schema_version: 1, part_numbers: [3], for_background: true },
    );
    expect(refreshResponse.status).toBe(200);
    const refreshed = await refreshResponse.json();
    expect(refreshed.parts.length).toBe(1);
    expect(refreshed.parts[0].part_number).toBe(3);
    // Background batches carry the longer bounded expiry.
    expect(refreshed.parts[0].expires_at - grant.parts[0].expires_at).toBeGreaterThan(
      3600,
    );

    const urls = new Map(grant.parts.map((part) => [part.part_number, part.url]));
    urls.set(3, refreshed.parts[0].url);
    const etags = [];
    for (const partNumber of [1, 2, 3]) {
      const start = (partNumber - 1) * grant.part_size_bytes;
      const end = Math.min(start + grant.part_size_bytes, deviceBytes.length);
      const put = await fetch(urls.get(partNumber), {
        method: "PUT",
        body: deviceBytes.subarray(start, end),
      });
      expect(put.status).toBe(200);
      etags.push({ part_number: partNumber, etag: put.headers.get("etag") });
    }

    const completeResponse = await post(
      `/v1/remote-transcription/jobs/${job.job_id}/upload/complete`,
      { schema_version: 1, parts: etags },
    );
    expect(completeResponse.status).toBe(200);

    // A repeated complete is idempotent, never a second run.
    const repeatResponse = await post(
      `/v1/remote-transcription/jobs/${job.job_id}/upload/complete`,
      { schema_version: 1, parts: etags },
    );
    expect(repeatResponse.status).toBe(200);

    const ready = await waitForState(job.job_id, ["result_ready"]);
    expect(ready.job.progress.chunks_completed).toBe(3);

    const resultResponse = await post(
      `/v1/remote-transcription/jobs/${job.job_id}/result`,
      { schema_version: 1 },
    );
    const payload = await resultResponse.json();
    // The transcript is provably of the device's exact bytes.
    expect(payload.result.source_identity.sha256).toBe(deviceSha);
    expect(payload.result.source_identity.byte_count).toBe(deviceBytes.length);
    expect(payload.result.provenance.source_match_mode).toBe(
      "exact_device_upload",
    );

    // Settle is exactly ceil(duration) — upload changes no accounting.
    balance = (await bootstrapBalance()).balance;
    expect(balance.available_seconds).toBe(GRANT - 600 - 600);
    expect(balance.reserved_seconds).toBe(0);

    await post(`/v1/remote-transcription/jobs/${job.job_id}/ack`, {
      schema_version: 1,
    });
    await expectJobStorageEmpty(job.job_id);
  });

  it("keeps later upload states authoritative over repeated source reports", async () => {
    const deviceBytes = makeBytes(6 * 1024 * 1024, 43);
    const identity = {
      sha256: await sha256Hex(deviceBytes),
      byte_count: deviceBytes.length,
      duration_seconds: 600,
    };
    const job = await createJob({
      clientRequestId: "e2e-stale-source-1",
      episodeId: "ep-stale-source-1",
      durationSeconds: 600,
      enclosureUrl: FAILING_ORIGIN_URL,
    });
    await waitForState(job.job_id, ["exact_upload_required"]);
    await reportSource(job.job_id, identity);
    const startResponse = await post(
      `/v1/remote-transcription/jobs/${job.job_id}/upload/start`,
      { schema_version: 1 },
    );
    expect(startResponse.status).toBe(200);
    expect((await pollJob(job.job_id)).job.state).toBe("exact_uploading");

    // A late or duplicate source report must not re-run identity
    // evaluation and regress the live upload state back to
    // exact_upload_required.
    const stale = await reportSource(job.job_id, identity);
    expect(stale.state).toBe("exact_uploading");

    await post(`/v1/remote-transcription/jobs/${job.job_id}/cancel`, {
      schema_version: 1,
    });
    await expectJobStorageEmpty(job.job_id);
  });

  it("expires a source report that lands after the waiting deadline", async () => {
    // Matching identity precomputed so the late report would advance the
    // job if the deadline gate were missing.
    const source = await deviceIdentity(90);
    const job = await createJob({
      clientRequestId: "e2e-late-source-1",
      episodeId: "ep-late-source-1",
      durationSeconds: 90,
    });
    await waitForState(job.job_id, ["waiting_for_device_source"]);
    // The deadline passes with its alarm still armed for the original time,
    // so the inline deadline gate on /source is the only thing that can see
    // it: a matching report must expire the job, never match and advance it.
    // (The alarm gate has its own test, "expires waiting_for_device_source
    // at its deadline".)
    await expireStateDeadline(job.job_id, "waiting_for_device_source");
    const late = await reportSource(job.job_id, source);
    expect(late.state).toBe("cancelled");
    expect(late.error.code).toBe("deadline_expired");
    expect((await pollJob(job.job_id)).job.state).toBe("cancelled");
    await expectJobStorageEmpty(job.job_id);
  });

  it("retries a failed inline mismatch evaluation from the safety alarm", async () => {
    const deviceBytes = makeBytes(3 * 1024 * 1024, 47);
    const identity = {
      sha256: await sha256Hex(deviceBytes),
      byte_count: deviceBytes.length,
      duration_seconds: 600,
    };
    const job = await createJob({
      clientRequestId: "e2e-mismatch-retry-1",
      episodeId: "ep-mismatch-retry-1",
      durationSeconds: 600,
      // One-shot injected failure in the mismatch branch, parked after the
      // safety alarm is armed and before the fallible R2/upload-path work
      // (the fake-source-mismatch-fail hook in job_do.rs).
      languageCode: "fake-source-mismatch-fail",
    });
    await waitForState(job.job_id, ["waiting_for_device_source"]);
    // The injected failure lands on the request (a 500-class response or a
    // propagated worker exception, depending on runtime plumbing); the
    // armed safety alarm — not the app, and not the twelve-hour deadline —
    // must finish the mismatch routing.
    const response = await post(
      `/v1/remote-transcription/jobs/${job.job_id}/source`,
      { schema_version: 1, source_identity: identity },
    ).catch(() => ({ status: 500 }));
    expect(response.status).toBeGreaterThanOrEqual(500);
    // Run that alarm now rather than waiting out ALARM_RETRY_SECONDS. If it
    // came due on its own first, its turn has already routed the job and
    // this runs the upload-deadline alarm early, which only re-arms it.
    // Nothing else can move the job: a poll never advances a state, and the
    // waiting deadline is STATE_DEADLINE_SECONDS away (this test used to
    // race a two-second one and lost on slow runners, 2026-09-10 and
    // 2026-09-26).
    await runJobAlarm(job.job_id);
    const required = await waitForState(job.job_id, [
      "exact_upload_required",
      "cancelled",
      "failed",
    ]);
    expect(required.job.state).toBe("exact_upload_required");
    expect(required.job.error).toBeFalsy();
    expect(await bucketKeys(`raw/${job.job_id}/`)).toEqual([]);
    await post(`/v1/remote-transcription/jobs/${job.job_id}/cancel`, {
      schema_version: 1,
    });
    await expectJobStorageEmpty(job.job_id);
  });

  it("requests exact upload when origin staging fails, spending nothing", async () => {
    const stagingFailedBefore =
      (await counterValues(["origin_staging_failed"])).origin_staging_failed ?? 0;
    const job = await createJob({
      clientRequestId: "e2e-originfail-1",
      episodeId: "ep-originfail-1",
      durationSeconds: 600,
      enclosureUrl: FAILING_ORIGIN_URL,
    });
    const required = await waitForState(job.job_id, ["exact_upload_required"]);
    expect(required.job.error).toBeFalsy();
    // The staging-failure cause is counted apart from mismatches, once.
    await waitForCounter("origin_staging_failed", stagingFailedBefore + 1);
    expect(await bucketKeys(`raw/${job.job_id}/`)).toEqual([]);
    const balance = (await bootstrapBalance()).balance;
    expect(balance.available_seconds).toBe(GRANT - 1200);
    expect(balance.reserved_seconds).toBe(0);

    // Cancel while waiting for the upload: clean, chargeless exit.
    const cancelResponse = await post(
      `/v1/remote-transcription/jobs/${job.job_id}/cancel`,
      { schema_version: 1 },
    );
    expect((await cancelResponse.json()).job.state).toBe("cancelled");
    await expectJobStorageEmpty(job.job_id);
  });

  it("routes policy-unsafe origins straight to exact upload at create", async () => {
    const response = await post("/v1/remote-transcription/jobs", {
      schema_version: 1,
      client_request_id: "e2e-unsafe-origin-1",
      episode_id: "ep-unsafe-1",
      enclosure_url: "http://origin.example.com/audio.mp3",
      declared_duration_seconds: 300,
    });
    expect(response.status).toBe(200);
    const created = (await response.json()).job;
    expect(created.state).toBe("exact_upload_required");

    const cancelResponse = await post(
      `/v1/remote-transcription/jobs/${created.job_id}/cancel`,
      { schema_version: 1 },
    );
    expect((await cancelResponse.json()).job.state).toBe("cancelled");
    await expectJobStorageEmpty(created.job_id);
  });

  it("rejects a wrong-hash upload with zero spend", async () => {
    const claimedBytes = makeBytes(6 * 1024 * 1024, 31);
    const actualBytes = makeBytes(6 * 1024 * 1024, 37);
    const job = await createJob({
      clientRequestId: "e2e-wronghash-1",
      episodeId: "ep-wronghash-1",
      durationSeconds: 600,
    });
    // The device claims one identity but uploads different bytes of the
    // same length, so the container hash check is the gate that fires.
    await reportSource(job.job_id, {
      sha256: await sha256Hex(claimedBytes),
      byte_count: claimedBytes.length,
      duration_seconds: 600,
    });
    await waitForState(job.job_id, ["exact_upload_required"]);

    const grant = await (
      await post(`/v1/remote-transcription/jobs/${job.job_id}/upload/start`, {
        schema_version: 1,
      })
    ).json();
    expect(grant.part_count).toBe(2);
    const etags = [];
    for (const part of grant.parts) {
      const start = (part.part_number - 1) * grant.part_size_bytes;
      const end = Math.min(start + grant.part_size_bytes, actualBytes.length);
      const put = await fetch(part.url, {
        method: "PUT",
        body: actualBytes.subarray(start, end),
      });
      expect(put.status).toBe(200);
      etags.push({ part_number: part.part_number, etag: put.headers.get("etag") });
    }
    const completeResponse = await post(
      `/v1/remote-transcription/jobs/${job.job_id}/upload/complete`,
      { schema_version: 1, parts: etags },
    );
    expect(completeResponse.status).toBe(200);

    const failed = await waitForState(job.job_id, ["failed"]);
    expect(failed.job.error.code).toBe("upload_identity_mismatch");
    await expectJobStorageEmpty(job.job_id);
    // Zero spend: verification failed before any reservation.
    const balance = (await bootstrapBalance()).balance;
    expect(balance.available_seconds).toBe(GRANT - 1200);
    expect(balance.reserved_seconds).toBe(0);
  });

  it("aborts the multipart upload on cancel mid-upload", async () => {
    const deviceBytes = makeBytes(6 * 1024 * 1024, 41);
    const job = await createJob({
      clientRequestId: "e2e-cancel-upload-1",
      episodeId: "ep-cancel-upload-1",
      durationSeconds: 600,
      enclosureUrl: FAILING_ORIGIN_URL,
    });
    await reportSource(job.job_id, {
      sha256: await sha256Hex(deviceBytes),
      byte_count: deviceBytes.length,
      duration_seconds: 600,
    });
    await waitForState(job.job_id, ["exact_upload_required"]);
    const grant = await (
      await post(`/v1/remote-transcription/jobs/${job.job_id}/upload/start`, {
        schema_version: 1,
      })
    ).json();
    const firstPut = await fetch(grant.parts[0].url, {
      method: "PUT",
      body: deviceBytes.subarray(0, grant.part_size_bytes),
    });
    expect(firstPut.status).toBe(200);

    const cancelResponse = await post(
      `/v1/remote-transcription/jobs/${job.job_id}/cancel`,
      { schema_version: 1 },
    );
    expect((await cancelResponse.json()).job.state).toBe("cancelled");
    await expectJobStorageEmpty(job.job_id);

    // The multipart upload is aborted server-side: a re-PUT of a live part
    // URL now fails instead of resurrecting storage.
    const latePut = await fetch(grant.parts[1].url, {
      method: "PUT",
      body: deviceBytes.subarray(grant.part_size_bytes),
    });
    expect(latePut.status).not.toBe(200);
    expect(await bucketKeys(`uploads/${job.job_id}/`)).toEqual([]);
  });

  it("expires an unclaimed exact-upload job at its deadline", async () => {
    const job = await createJob({
      clientRequestId: "e2e-upload-deadline-1",
      episodeId: "ep-upload-deadline-1",
      durationSeconds: 600,
      enclosureUrl: FAILING_ORIGIN_URL,
    });
    await waitForState(job.job_id, ["exact_upload_required"]);
    const parked = await expireStateDeadline(job.job_id, "exact_upload_required");
    // Nothing drives this state server-side: its alarm is the deadline.
    expect(parked.alarm).toBeGreaterThan((parked.deadline - 1) * 1000);
    expect(await runJobAlarm(job.job_id)).toBe(true);
    const expired = await pollJob(job.job_id);
    expect(expired.job.state).toBe("cancelled");
    expect(expired.job.error.code).toBe("deadline_expired");
    await expectJobStorageEmpty(job.job_id);
  });

  it("409s upload routes on a job that never required upload", async () => {
    const job = await createJob({
      clientRequestId: "e2e-upload-409-1",
      episodeId: "ep-upload-409-1",
      durationSeconds: 600,
    });
    const startResponse = await post(
      `/v1/remote-transcription/jobs/${job.job_id}/upload/start`,
      { schema_version: 1 },
    );
    expect(startResponse.status).toBe(409);
    const partsResponse = await post(
      `/v1/remote-transcription/jobs/${job.job_id}/upload/parts`,
      { schema_version: 1, part_numbers: [1] },
    );
    expect(partsResponse.status).toBe(409);
    const completeResponse = await post(
      `/v1/remote-transcription/jobs/${job.job_id}/upload/complete`,
      { schema_version: 1, parts: [{ part_number: 1, etag: "x" }] },
    );
    expect(completeResponse.status).toBe(409);
    await post(`/v1/remote-transcription/jobs/${job.job_id}/cancel`, {
      schema_version: 1,
    });
  });

  it("presigns an UploadPart URL that matches a fixed SigV4 vector", async () => {
    const created = await (
      await post("/v1/remote-transcription/jobs", {
        schema_version: 1,
        client_request_id: "e2e-sigv4-vector-1",
        episode_id: "ep-sigv4-vector-1",
        enclosure_url: "http://origin.example.com/audio.mp3",
        declared_duration_seconds: 300,
      })
    ).json();
    const jobId = created.job.job_id;
    createdJobIds.push(jobId);
    await reportSource(jobId, {
      sha256: "ab".repeat(32),
      byte_count: 1024,
      duration_seconds: 300,
    });
    const startResponse = await post(
      `/v1/remote-transcription/jobs/${jobId}/upload/start`,
      { schema_version: 1 },
    );
    expect(startResponse.status).toBe(200);

    // The signature covers the job's object key and the R2 upload id, both
    // random: pin them for one refresh, then restore them for the cancel.
    const swapIds = (jobIdValue, uploadIdValue) =>
      runInDurableObject(jobStub(jobId), async (_, durable) => {
        const record = JSON.parse(await durable.storage.get("job"));
        const previous = { job_id: record.job_id, upload_id: record.upload_id };
        record.job_id = jobIdValue;
        record.upload_id = uploadIdValue;
        await durable.storage.put("job", JSON.stringify(record));
        return previous;
      });
    const real = await swapIds("sigv4-vector-job", "sigv4-vector-upload");
    vi.useFakeTimers({ toFake: ["Date"] });
    vi.setSystemTime(Date.UTC(2026, 11, 1));
    let refreshResponse;
    try {
      refreshResponse = await post(
        `/v1/remote-transcription/jobs/${jobId}/upload/parts`,
        { schema_version: 1, part_numbers: [1] },
      );
    } finally {
      vi.useRealTimers();
      await swapIds(real.job_id, real.upload_id);
    }
    expect(refreshResponse.status).toBe(200);
    expect((await refreshResponse.json()).parts[0].url).toBe(
      "https://r2-sim.test/test-bucket/uploads/sigv4-vector-job/source" +
        "?X-Amz-Algorithm=AWS4-HMAC-SHA256" +
        "&X-Amz-Credential=test-access-key-id%2F20261201%2Fauto%2Fs3%2Faws4_request" +
        "&X-Amz-Date=20261201T000000Z&X-Amz-Expires=900&X-Amz-SignedHeaders=host" +
        "&partNumber=1&uploadId=sigv4-vector-upload" +
        "&X-Amz-Signature=3144f573902bf3c0cf6eed69ba354b7ebc19ac2e1a390778528f14b42ccfb780",
    );

    const cancelResponse = await post(
      `/v1/remote-transcription/jobs/${jobId}/cancel`,
      { schema_version: 1 },
    );
    expect((await cancelResponse.json()).job.state).toBe("cancelled");
    await expectJobStorageEmpty(jobId);
  });

  it("fetches the origin with the current media profile, declared or not", async () => {
    // Profile 1 is retired: a job that declares profile 2, declares
    // nothing, or declares profile 1 fetches with the URL-free UA on every
    // redirect hop, and the retired legacy counter never moves. Nothing spent.
    const balanceBefore = (await bootstrapBalance()).balance;
    const countersBefore = await counterValues([
      "jobs_created",
      "jobs_created_legacy_media_profile",
    ]);
    const createdBefore = countersBefore.jobs_created ?? 0;
    const legacyBefore = countersBefore.jobs_created_legacy_media_profile ?? 0;
    const cases = [
      { mediaProfile: MEDIA_PROFILE, userAgent: MEDIA_USER_AGENT },
      { mediaProfile: undefined, userAgent: MEDIA_USER_AGENT },
      { mediaProfile: 1, userAgent: MEDIA_USER_AGENT },
    ];
    for (const [index, expected] of cases.entries()) {
      originRequests.length = 0;
      const job = await createJob({
        clientRequestId: `e2e-media-profile-${index}`,
        episodeId: `ep-media-profile-${index}`,
        durationSeconds: 300,
        enclosureUrl: ORIGIN_REDIRECT_URL,
        mediaProfile: expected.mediaProfile,
      });
      await waitForState(job.job_id, ["waiting_for_device_source"]);
      expect(originRequests.map(({ url }) => url)).toEqual([ORIGIN_REDIRECT_URL, ORIGIN_URL]);
      for (const request of originRequests) {
        expect(request.userAgent).toBe(expected.userAgent);
        expect(request.acceptEncoding).toBe("identity");
      }
      await waitForCounter("jobs_created", createdBefore + index + 1);
      expect(
        (await counterValues(["jobs_created_legacy_media_profile"]))
          .jobs_created_legacy_media_profile ?? 0,
      ).toBe(legacyBefore);

      const cancelResponse = await post(
        `/v1/remote-transcription/jobs/${job.job_id}/cancel`,
        { schema_version: 1 },
      );
      expect((await cancelResponse.json()).job.state).toBe("cancelled");
      await expectJobStorageEmpty(job.job_id);
    }
    expect(MEDIA_USER_AGENT).not.toContain("://");
    const balanceAfter = (await bootstrapBalance()).balance;
    expect(balanceAfter.available_seconds).toBe(balanceBefore.available_seconds);
    expect(balanceAfter.reserved_seconds).toBe(0);
  });

  it("cancels during staging/waiting and cleans up", async () => {
    const job = await createJob({
      clientRequestId: "e2e-cancel-staging-1",
      episodeId: "ep-cancel-1",
      durationSeconds: 300,
    });
    await waitForState(job.job_id, ["waiting_for_device_source"]);

    const cancelResponse = await post(
      `/v1/remote-transcription/jobs/${job.job_id}/cancel`,
      { schema_version: 1 },
    );
    expect(cancelResponse.status).toBe(200);
    expect((await cancelResponse.json()).job.state).toBe("cancelled");
    await expectJobStorageEmpty(job.job_id);
    expect((await bootstrapBalance()).balance.available_seconds).toBe(GRANT - 1200);
  });

  it("cancels during transcription and releases the reservation", async () => {
    const job = await createJob({
      clientRequestId: "e2e-cancel-transcribing-1",
      episodeId: "ep-cancel-2",
      durationSeconds: 350,
      // Retryable first-attempt failure parks the job in transcribing for the
      // backoff window so cancellation is deterministic.
      languageCode: "fake-fail:429 rate limited",
    });
    await reportSource(job.job_id, await deviceIdentity(350));
    await waitForState(job.job_id, ["transcribing"]);

    const midBalance = (await bootstrapBalance()).balance;
    expect(midBalance.reserved_seconds).toBe(350);

    const cancelResponse = await post(
      `/v1/remote-transcription/jobs/${job.job_id}/cancel`,
      { schema_version: 1 },
    );
    expect((await cancelResponse.json()).job.state).toBe("cancelled");
    await expectJobStorageEmpty(job.job_id);

    const balance = (await bootstrapBalance()).balance;
    expect(balance.available_seconds).toBe(GRANT - 1200);
    expect(balance.reserved_seconds).toBe(0);
  });

  it("parks at awaiting_credits on insufficient balance, then expires", async () => {
    // Larger than anything the grant leaves at this point in the suite.
    const job = await createJob({
      clientRequestId: "e2e-credits-1",
      episodeId: "ep-credits-1",
      durationSeconds: 7000,
    });
    await reportSource(job.job_id, await deviceIdentity(7000));
    await waitForState(job.job_id, ["awaiting_credits"]);

    // The deadline drives the normal cancellation path (the armed alarm is
    // the earlier of the credit retry and the deadline).
    await expireStateDeadline(job.job_id, "awaiting_credits");
    expect(await runJobAlarm(job.job_id)).toBe(true);
    const expired = await pollJob(job.job_id);
    expect(expired.job.state).toBe("cancelled");
    expect(expired.job.error.code).toBe("deadline_expired");
    await expectJobStorageEmpty(job.job_id);
    expect((await bootstrapBalance()).balance.available_seconds).toBe(GRANT - 1200);
  });

  it("retries a retryable AI failure and completes", async () => {
    const job = await createJob({
      clientRequestId: "e2e-retry-1",
      episodeId: "ep-retry-1",
      durationSeconds: 300,
      languageCode: "fake-fail:429 rate limited",
    });
    await reportSource(job.job_id, await deviceIdentity(300));
    const ready = await waitForState(job.job_id, ["result_ready"]);
    // 300 s spans two 298 s steps.
    expect(ready.job.progress.chunks_completed).toBe(2);

    // Mid-wave retryable failure retried only the failing chunk: chunk 0
    // burned one attempt, its sibling none, and both finished their AI span.
    const spans = [...ready.job.phase_timestamps.chunks].sort(
      (a, b) => a.index - b.index,
    );
    expect(spans.map((span) => span.failed_attempts)).toEqual([1, 0]);
    for (const span of spans) {
      expect(span.ai_started_at).toBeTruthy();
      expect(span.ai_ended_at).toBeTruthy();
    }

    const balance = (await bootstrapBalance()).balance;
    expect(balance.available_seconds).toBe(GRANT - 1500);

    const ackResponse = await post(
      `/v1/remote-transcription/jobs/${job.job_id}/ack`,
      { schema_version: 1 },
    );
    expect((await ackResponse.json()).job.state).toBe("acknowledged");
    await expectJobStorageEmpty(job.job_id);
  });

  it("fails closed on a fatal AI error and releases the reservation", async () => {
    const job = await createJob({
      clientRequestId: "e2e-fatal-1",
      episodeId: "ep-fatal-1",
      durationSeconds: 90,
      languageCode:
        "fake-fail:AiError: 5006: Error: required properties at '/' are 'audio'",
    });
    await reportSource(job.job_id, await deviceIdentity(90));
    const failed = await waitForState(job.job_id, ["failed"]);
    expect(failed.job.error.code).toBe("transcription_failed");
    await expectJobStorageEmpty(job.job_id);
    expect((await bootstrapBalance()).balance.available_seconds).toBe(GRANT - 1500);
  });

  it("releases the reservation when a saved model response has null word timings", async () => {
    const before = (await bootstrapBalance()).balance;
    const job = await createJob({
      clientRequestId: "null-word-timings",
      episodeId: "episode-null-words",
      durationSeconds: 90,
    });
    await env.TRANSCRIPTION_AUDIO.put(
      `responses/${job.job_id}/0.json`,
      JSON.stringify({ segments: [{ start: 0, end: 2, text: "話", words: null }] }),
    );
    await reportSource(job.job_id, await deviceIdentity(90));
    const failed = await waitForState(job.job_id, ["failed"]);
    expect(failed.job.error.code).toBe("transcription_failed");
    expect((await bootstrapBalance()).balance).toEqual(before);
    await expectJobStorageEmpty(job.job_id);
  });

  it("expires waiting_for_device_source at its deadline", async () => {
    const job = await createJob({
      clientRequestId: "e2e-deadline-1",
      episodeId: "ep-deadline-1",
      durationSeconds: 90,
    });
    await waitForState(job.job_id, ["waiting_for_device_source"]);
    const parked = await expireStateDeadline(job.job_id, "waiting_for_device_source");
    // No report ever arrives: the alarm armed at the deadline is what
    // expires the job.
    expect(parked.alarm).toBeGreaterThan((parked.deadline - 1) * 1000);
    expect(await runJobAlarm(job.job_id)).toBe(true);
    const expired = await pollJob(job.job_id);
    expect(expired.job.state).toBe("cancelled");
    expect(expired.job.error.code).toBe("deadline_expired");
    await expectJobStorageEmpty(job.job_id);
  });

  it("follows and revalidates redirects while staging", async () => {
    const job = await createJob({
      clientRequestId: "e2e-redirect-1",
      episodeId: "ep-redirect-1",
      durationSeconds: 90,
      enclosureUrl: ORIGIN_REDIRECT_URL,
    });
    await reportSource(job.job_id, await deviceIdentity(90));
    await waitForState(job.job_id, ["result_ready"]);

    const balance = (await bootstrapBalance()).balance;
    expect(balance.available_seconds).toBe(GRANT - 1590);

    await post(`/v1/remote-transcription/jobs/${job.job_id}/ack`, {
      schema_version: 1,
    });
    await expectJobStorageEmpty(job.job_id);
  });

  it("stages sources spanning 3+ R2 parts from a misaligned stream", async () => {
    const job = await createJob({
      clientRequestId: "e2e-large-origin-1",
      episodeId: "ep-large-1",
      durationSeconds: 90,
      enclosureUrl: LARGE_ORIGIN_URL,
    });
    const staged = await waitForState(job.job_id, [
      "waiting_for_device_source",
      "failed",
    ]);
    expect(staged.job.state).toBe("waiting_for_device_source");

    const rawKeys = await bucketKeys(`raw/${job.job_id}/`);
    expect(rawKeys.length).toBe(1);
    const head = await env.TRANSCRIPTION_AUDIO.head(rawKeys[0]);
    expect(head.size).toBe(LARGE_ORIGIN_TOTAL);

    const cancelResponse = await post(
      `/v1/remote-transcription/jobs/${job.job_id}/cancel`,
      { schema_version: 1 },
    );
    expect((await cancelResponse.json()).job.state).toBe("cancelled");
    await expectJobStorageEmpty(job.job_id);
  });

  // --- Bounded chunk fan-out. 900 s spans four 298 s steps;
  // the fake:latency hook makes each chunk's AI call take a fixed wall time
  // so overlap (or its absence) is visible in phase_timestamps. ---

  it("overlaps chunk AI calls at the fan-out default and settles unchanged", async () => {
    const job = await createJob({
      clientRequestId: "e2e-fanout-4",
      episodeId: "ep-fanout-4",
      durationSeconds: 900,
      languageCode: "fake:latency=2000",
    });
    await reportSource(job.job_id, await deviceIdentity(900));
    const ready = await waitForState(job.job_id, ["result_ready"]);
    expect(ready.job.progress.chunks_total).toBe(4);
    expect(ready.job.progress.chunks_completed).toBe(4);

    const timestamps = ready.job.phase_timestamps;
    expect(timestamps).toBeTruthy();
    const spans = [...timestamps.chunks].sort((a, b) => a.index - b.index);
    expect(spans.length).toBe(4);
    for (const span of spans) {
      expect(span.ai_started_at).toBeTruthy();
      expect(span.ai_ended_at).toBeTruthy();
      expect(span.failed_attempts).toBe(0);
    }
    // All four chunks were in flight simultaneously: the last to start began
    // before the first finished (each fake AI call takes 2 s).
    const lastStart = Math.max(...spans.map((span) => span.ai_started_at));
    const firstEnd = Math.min(...spans.map((span) => span.ai_ended_at));
    expect(lastStart).toBeLessThan(firstEnd);
    // Transcribe wall clock is one wave (~2 s), not the ~8 s chunk sum.
    const transcribeWall =
      timestamps.states.stitching - timestamps.states.transcribing;
    expect(transcribeWall).toBeLessThan(6);

    // Concurrency changes nothing about the charge: exactly ceil(duration).
    const balance = (await bootstrapBalance()).balance;
    expect(balance.available_seconds).toBe(GRANT - 1590 - 900);
    expect(balance.reserved_seconds).toBe(0);

    await post(`/v1/remote-transcription/jobs/${job.job_id}/ack`, {
      schema_version: 1,
    });
    await expectJobStorageEmpty(job.job_id);
  });

  it("reproduces the pass-0 sequential walk at CHUNK_AI_CONCURRENCY=1", async () => {
    const job = await createJob({
      clientRequestId: "e2e-fanout-1",
      episodeId: "ep-fanout-1",
      durationSeconds: 900,
      languageCode: "fake:conc=1;latency=2000",
    });
    await reportSource(job.job_id, await deviceIdentity(900));
    const ready = await waitForState(job.job_id, ["result_ready"], 25_000);
    expect(ready.job.progress.chunks_total).toBe(4);
    expect(ready.job.progress.chunks_completed).toBe(4);

    const timestamps = ready.job.phase_timestamps;
    const spans = [...timestamps.chunks].sort((a, b) => a.index - b.index);
    // Strictly sequential single-chunk waves — the pass-0 walk: each chunk
    // starts no earlier than its predecessor finished.
    for (let index = 1; index < spans.length; index += 1) {
      expect(spans[index].ai_started_at).toBeGreaterThanOrEqual(
        spans[index - 1].ai_ended_at,
      );
    }
    const transcribeWall =
      timestamps.states.stitching - timestamps.states.transcribing;
    expect(transcribeWall).toBeGreaterThanOrEqual(8);

    // Identical settle math to the overlapped run of the same episode.
    const balance = (await bootstrapBalance()).balance;
    expect(balance.available_seconds).toBe(GRANT - 1590 - 1800);
    expect(balance.reserved_seconds).toBe(0);

    await post(`/v1/remote-transcription/jobs/${job.job_id}/ack`, {
      schema_version: 1,
    });
    await expectJobStorageEmpty(job.job_id);
  });

  it("fails the job on a mid-wave fatal AI error after awaiting siblings", async () => {
    const job = await createJob({
      clientRequestId: "e2e-fanout-fatal",
      episodeId: "ep-fanout-fatal",
      durationSeconds: 900,
      languageCode:
        "fake:latency=1500;fail=1:always:AiError: 5006: Error: required properties at '/' are 'audio'",
    });
    await reportSource(job.job_id, await deviceIdentity(900));
    const failed = await waitForState(job.job_id, ["failed"]);
    expect(failed.job.error.code).toBe("transcription_failed");

    // Chunk 1 hit the fatal error mid-wave; its in-flight siblings were
    // awaited (their AI spans completed) and then discarded with the job.
    const spans = [...failed.job.phase_timestamps.chunks].sort(
      (a, b) => a.index - b.index,
    );
    expect(spans[1].failed_attempts).toBe(1);
    const finishedSiblings = spans.filter(
      (span) => span.index !== 1 && span.ai_ended_at,
    );
    expect(finishedSiblings.length).toBe(3);

    // Reservation released, limiter freed, storage cleaned: the customer is
    // never charged for a failed wave.
    await expectJobStorageEmpty(job.job_id);
    const balance = (await bootstrapBalance()).balance;
    expect(balance.available_seconds).toBe(GRANT - 1590 - 1800);
    expect(balance.reserved_seconds).toBe(0);
  });

  // --- Chunking/transcription overlap. The mlat hook
  // paces fake-media chunk writes; the latency hook paces fake AI calls. ---

  it("transcribes chunks while chunking is still writing the rest", async () => {
    const job = await createJob({
      clientRequestId: "e2e-overlap-4",
      episodeId: "ep-overlap-4",
      durationSeconds: 900,
      // Two seconds per chunk write: the first poll has 2.5 s to see
      // `chunking` before any chunk completes, and the "completed while
      // still chunking" observation below has 5.5 s. At mlat=1000 those
      // windows were 1.5 s and 2.5 s, a couple of slow polls wide.
      languageCode: "fake:mlat=2000;latency=500",
    });
    await reportSource(job.job_id, await deviceIdentity(900));
    const chunking = await waitForState(job.job_id, ["chunking"]);
    expect(chunking.job.progress).toMatchObject({
      chunks_completed: 0,
      chunks_total: 4,
      estimate_status: "on_track",
    });
    expect(chunking.job.progress.estimated_remaining_seconds).toBeGreaterThan(0);

    const advancedDuringChunking = await waitForJob(
      job.job_id,
      ({ state, progress }) =>
        state === "chunking" && progress?.chunks_completed > 0,
      "durable chunk completion while chunking",
    );
    expect(advancedDuringChunking.job.progress.chunks_total).toBe(4);
    const ready = await waitForState(job.job_id, ["result_ready"], 25_000);
    expect(ready.job.progress.chunks_completed).toBe(4);

    const timestamps = ready.job.phase_timestamps;
    const spans = [...timestamps.chunks].sort((a, b) => a.index - b.index);
    // AI began before the chunking phase ended: the first AI span starts
    // before the state machine ever left `chunking` for `transcribing`.
    const firstAiStart = Math.min(...spans.map((span) => span.ai_started_at));
    expect(firstAiStart).toBeLessThan(timestamps.states.transcribing);
    for (const span of spans) {
      expect(span.ai_ended_at).toBeTruthy();
      expect(span.failed_attempts).toBe(0);
    }

    // Overlap changes nothing about the charge or cleanup.
    const balance = (await bootstrapBalance()).balance;
    expect(balance.available_seconds).toBe(GRANT - 1590 - 1800 - 900);
    expect(balance.reserved_seconds).toBe(0);
    await post(`/v1/remote-transcription/jobs/${job.job_id}/ack`, {
      schema_version: 1,
    });
    await expectJobStorageEmpty(job.job_id);
  }, 60_000);

  it("keeps the pass-0 chunk-then-transcribe walk at CHUNK_AI_CONCURRENCY=1", async () => {
    const job = await createJob({
      clientRequestId: "e2e-overlap-1",
      episodeId: "ep-overlap-1",
      durationSeconds: 900,
      languageCode: "fake:conc=1;mlat=500;latency=800",
    });
    await reportSource(job.job_id, await deviceIdentity(900));
    const ready = await waitForState(job.job_id, ["result_ready"], 25_000);
    expect(ready.job.progress.chunks_completed).toBe(4);

    const timestamps = ready.job.phase_timestamps;
    const spans = [...timestamps.chunks].sort((a, b) => a.index - b.index);
    // No overlap at concurrency 1: every AI span starts at or after the
    // transcribing transition (the rollback story).
    const firstAiStart = Math.min(...spans.map((span) => span.ai_started_at));
    expect(firstAiStart).toBeGreaterThanOrEqual(timestamps.states.transcribing);

    const balance = (await bootstrapBalance()).balance;
    expect(balance.available_seconds).toBe(GRANT - 1590 - 1800 - 1800);
    expect(balance.reserved_seconds).toBe(0);
    await post(`/v1/remote-transcription/jobs/${job.job_id}/ack`, {
      schema_version: 1,
    });
    await expectJobStorageEmpty(job.job_id);
  });

  it("repairs an intra-chunk word-timeline hole with an anchored retry (2026-09-16 incident)", async () => {
    // One 10 s chunk whose fake primary response has "remote" ending at
    // 2 s, a hole to 8.5 s, then "transcription chunk0". The hole is the
    // only one at the 5 s threshold; its first anchored attempt (window
    // 2–10 s) returns "repair0" at 3 s and "repair1" at 7 s, which close it.
    // Placed here, after the last absolute-balance assertion, so its small
    // spend disturbs no cumulative expectation and credits still remain.
    const source = await deviceIdentity(10);
    const before = await counterValues([
      "gap_repair_chunks",
      "gap_repair_calls",
      "gap_repair_words_filled",
      "gap_repair_gaps_filled",
      "gap_repair_gaps_unfilled",
      "gap_repair_errors",
    ]);
    const job = await createJob({
      clientRequestId: "gap-repair-1",
      episodeId: "ep-gap-repair-1",
      durationSeconds: 10,
      languageCode: "fake:gap=0:2-8",
    });
    await waitForState(job.job_id, ["waiting_for_device_source"]);
    await reportSource(job.job_id, source);
    await waitForState(job.job_id, ["result_ready"]);

    const payload = await (
      await post(`/v1/remote-transcription/jobs/${job.job_id}/result`, {
        schema_version: 1,
      })
    ).json();
    expect(payload.result.language_code).toBe("en");
    const words = payload.result.segments.flatMap((segment) => segment.words);
    const texts = words.map(({ text }) => text);
    expect(texts).toEqual(["remote", "repair0", "repair1", "transcription", "chunk0"]);
    // Spliced words carry the window offset: 3 s and 7 s absolute.
    expect(words.slice(1, 3).map(({ start }) => start)).toEqual([3, 7]);
    let previous = Number.NEGATIVE_INFINITY;
    for (const word of words) {
      expect(word.start + 0.001).toBeGreaterThanOrEqual(previous);
      previous = word.start;
    }
    expect(payload.result.text).toBe(texts.join(" "));

    // The stored chunk response is gone after result publication (deletes
    // at every stage), so provenance is checked through the counters.
    const after = await counterValues([
      "gap_repair_chunks",
      "gap_repair_calls",
      "gap_repair_words_filled",
      "gap_repair_gaps_filled",
      "gap_repair_gaps_unfilled",
      "gap_repair_errors",
    ]);
    expect(after.gap_repair_chunks - (before.gap_repair_chunks ?? 0)).toBe(1);
    expect(after.gap_repair_calls - (before.gap_repair_calls ?? 0)).toBe(1);
    expect(after.gap_repair_words_filled - (before.gap_repair_words_filled ?? 0)).toBe(2);
    expect(after.gap_repair_gaps_filled - (before.gap_repair_gaps_filled ?? 0)).toBe(1);
    expect((after.gap_repair_gaps_unfilled ?? 0) - (before.gap_repair_gaps_unfilled ?? 0)).toBe(0);
    expect(after.gap_repair_errors ?? 0).toBe(before.gap_repair_errors ?? 0);

    const ackResponse = await post(
      `/v1/remote-transcription/jobs/${job.job_id}/ack`,
      {
        schema_version: 1,
        normalized_transcript_sha256:
          payload.result.provenance.normalized_transcript_sha256,
      },
    );
    expect(ackResponse.status).toBe(200);
    await expectJobStorageEmpty(job.job_id);
  });

  it("leaves the default fake untouched when no gap hook is set", async () => {
    // The default three-word fake is nothing but holes; without the hook,
    // repair must not run at all (no calls, no counters). The fake places
    // its words on the provisional 300 s chunk width, so a 10 s job keeps
    // only the first word — the text itself is not the subject here.
    const source = await deviceIdentity(10);
    const before = await counterValues(["gap_repair_chunks", "gap_repair_calls"]);
    const job = await createJob({
      clientRequestId: "gap-repair-2",
      episodeId: "ep-gap-repair-2",
      durationSeconds: 10,
    });
    await waitForState(job.job_id, ["waiting_for_device_source"]);
    await reportSource(job.job_id, source);
    await waitForState(job.job_id, ["result_ready"]);
    const payload = await (
      await post(`/v1/remote-transcription/jobs/${job.job_id}/result`, {
        schema_version: 1,
      })
    ).json();
    expect(payload.result.text.startsWith("remote")).toBe(true);
    const after = await counterValues(["gap_repair_chunks", "gap_repair_calls"]);
    expect(after.gap_repair_chunks ?? 0).toBe(before.gap_repair_chunks ?? 0);
    expect(after.gap_repair_calls ?? 0).toBe(before.gap_repair_calls ?? 0);
    await post(`/v1/remote-transcription/jobs/${job.job_id}/ack`, {
      schema_version: 1,
      normalized_transcript_sha256:
        payload.result.provenance.normalized_transcript_sha256,
    });
    await expectJobStorageEmpty(job.job_id);
  });

  it(
    "queues a second job with a combined ETA, then returns it to on_track",
    async () => {
      const first = await createJob({
        clientRequestId: "e2e-fifo-first",
        episodeId: "ep-fifo-first",
        durationSeconds: 300,
        languageCode: "fake:conc=1;latency=20000",
      });
      await reportSource(first.job_id, await deviceIdentity(300));
      await waitForState(first.job_id, ["transcribing"]);

      const second = await createJob({
        clientRequestId: "e2e-fifo-second",
        episodeId: "ep-fifo-second",
        durationSeconds: 300,
        languageCode: "fake:latency=3000",
      });
      await reportSource(second.job_id, await deviceIdentity(300));

      const queued = await waitForJob(
        second.job_id,
        ({ progress }) => progress?.estimate_status === "queued",
        "queued estimate",
      );
      expect(queued.job.progress.estimated_remaining_seconds).toBeGreaterThan(0);
      expect(queued.job.progress.chunks_total).toBe(2);

      // The first job still owns the slot beyond the 30-second staleness
      // threshold. Repeated limiter snapshots keep queued authoritative,
      // so this must never degrade into delayed.
      await new Promise((resolve) => setTimeout(resolve, 31_000));
      const stillQueued = await pollJob(second.job_id);
      expect(stillQueued.job.progress.estimate_status).toBe("queued");
      expect(stillQueued.job.progress.estimated_remaining_seconds).toBeGreaterThan(0);

      await waitForState(first.job_id, ["result_ready"], 20_000);
      const admitted = await waitForJob(
        second.job_id,
        ({ state, progress }) =>
          state === "transcribing" && progress?.estimate_status === "on_track",
        "on_track after FIFO admission",
        20_000,
      );
      expect(admitted.job.progress.estimated_remaining_seconds).toBeGreaterThan(0);
      await waitForState(second.job_id, ["result_ready"], 20_000);

      for (const completed of [first, second]) {
        const ack = await post(
          `/v1/remote-transcription/jobs/${completed.job_id}/ack`,
          { schema_version: 1 },
        );
        expect(ack.status).toBe(200);
        await expectJobStorageEmpty(completed.job_id);
      }
    },
    70_000,
  );

  it("rejects unparseable enclosure URLs at create time", async () => {
    // Policy-unsafe URLs (http, userinfo, …) now route to exact upload; only
    // a URL that cannot name an enclosure at all still rejects.
    const response = await post("/v1/remote-transcription/jobs", {
      schema_version: 1,
      client_request_id: "e2e-badorigin-1",
      episode_id: "ep-badorigin-1",
      enclosure_url: "not a url",
    });
    expect(response.status).toBe(400);
    expect((await response.json()).error).toBe("invalid_request");
  });

  it("404s unknown jobs", async () => {
    const response = await post(
      "/v1/remote-transcription/jobs/job-does-not-exist/poll",
      { schema_version: 1 },
    );
    expect(response.status).toBe(404);
  });

  it("scheduled sweeper records and alerts a forced stale-job drill", async () => {
    const jobId = `job-orphan-drill-${Date.now()}`;
    // A second drill row in `probing`: an active-work state with no state
    // deadline, listed by the 2026-08-19 active-work arm once its D1
    // updated_at is older than the sweeper's threshold, and nudged.
    const probingJobId = `job-probing-drill-${Date.now()}`;
    const staleAt = Math.floor(Date.now() / 1000) - 86_400;
    for (const [id, state] of [
      [jobId, "staging_origin"],
      [probingJobId, "probing"],
    ]) {
      await env.TRANSCRIPTION_DB.prepare(
        `INSERT INTO jobs
         (job_id, account_id, client_request_id, episode_id, state, created_at, updated_at)
         VALUES (?1, 'acct-orphan-drill', ?2, 'ep-content-must-not-leak',
                 ?3, ?4, ?4)`,
      )
        .bind(id, `req-${id}`, state, staleAt)
        .run();
    }
    const nudgedBefore =
      (await counterValues(["stranded_jobs_nudged"])).stranded_jobs_nudged ?? 0;

    const ctx = createExecutionContext();
    const worker = new RemoteTranscriptionWorker(ctx, env);
    await worker.scheduled(createScheduledController());
    await waitOnExecutionContext(ctx);

    const counters = await env.TRANSCRIPTION_DB.prepare(
      `SELECT name, value FROM counters
       WHERE name IN ('orphan_sweeper_runs', 'stale_jobs_found', 'orphan_alerts_sent',
                      'stranded_jobs_nudged')`,
    ).all();
    const byName = Object.fromEntries(
      counters.results.map(({ name, value }) => [name, Number(value)]),
    );
    expect(byName.orphan_sweeper_runs).toBeGreaterThanOrEqual(1);
    expect(byName.stale_jobs_found).toBeGreaterThanOrEqual(2);
    expect(byName.orphan_alerts_sent).toBeGreaterThanOrEqual(1);
    // Both drill rows were nudged; neither has a Durable Object record, so
    // the objects answered 404 and the sweep still completed and alerted.
    expect(byName.stranded_jobs_nudged).toBeGreaterThanOrEqual(nudgedBefore + 2);

    const alert = pushoverAlerts.find(({ message }) => message?.includes(jobId));
    expect(alert).toMatchObject({
      token: "test-pushover-token",
      user: "test-pushover-user",
      title: "OpenCast transcription alert (development)",
    });
    expect(alert.message).toContain(probingJobId);
    expect(alert.message).toMatch(/ nudged=[1-9]\d* /u);
    expect(alert.message).not.toContain("ep-content-must-not-leak");
  });

  // --- Chained cloud ad detection (stubbed AD_ANALYSIS_WORKER binding).
  // These run last: they spend from the same cumulative dev account, after
  // every absolute-balance assertion above.

  async function runDetectJob({ clientRequestId, episodeId, podcastId }) {
    const job = await createJob({
      clientRequestId,
      episodeId,
      durationSeconds: 120,
      adAnalysisRequested: true,
      podcastId,
      episodeTitle: "Episode Title",
      podcastTitle: "Podcast Title",
    });
    expect(job.ad_analysis_requested).toBe(true);
    await reportSource(job.job_id, await deviceIdentity(120));
    return job;
  }

  async function fetchResultEnvelope(jobId) {
    const response = await post(`/v1/remote-transcription/jobs/${jobId}/result`, {
      schema_version: 1,
    });
    expect(response.status).toBe(200);
    return response.json();
  }

  async function ackJob(jobId) {
    const response = await post(`/v1/remote-transcription/jobs/${jobId}/ack`, {
      schema_version: 1,
    });
    expect(response.status).toBe(200);
  }

  it("requires podcast_id when ad analysis is requested", async () => {
    const response = await post("/v1/remote-transcription/jobs", {
      schema_version: 1,
      client_request_id: "e2e-ads-badcreate-1",
      episode_id: "ep-ads-badcreate-1",
      enclosure_url: ORIGIN_URL,
      ad_analysis_requested: true,
    });
    expect(response.status).toBe(400);
    expect((await response.json()).error).toBe("invalid_request");
  });

  it("chains ad detection after stitch and injects the success block", async () => {
    const job = await runDetectJob({
      clientRequestId: "e2e-ads-happy-1",
      episodeId: "ep-ads-happy-1",
      podcastId: "https://example.com/happy/feed.xml",
    });
    const ready = await waitForState(job.job_id, ["result_ready"]);
    expect(ready.job.ad_analysis_requested).toBe(true);

    // First-create-wins dedupe: a re-send WITHOUT the flag attaches and the
    // echoed flag reveals the divergence.
    const duplicate = await createJob({
      clientRequestId: "e2e-ads-happy-1",
      episodeId: "ep-ads-happy-1",
      durationSeconds: 120,
    });
    expect(duplicate.job_id).toBe(job.job_id);
    expect(duplicate.ad_analysis_requested).toBe(true);

    const payload = await fetchResultEnvelope(job.job_id);
    expect(payload.ad_analysis.state).toBe("completed");
    expect(payload.ad_analysis.policy).toBe("promo_ad_breaks_v2");
    expect(payload.ad_analysis.model).toBe("gemini-3.5-flash");
    expect(payload.ad_analysis.spans.length).toBe(1);
    const span = payload.ad_analysis.spans[0];
    expect(span.kind).toBe("host_read_ad");
    const segmentIds = payload.result.segments.map(({ id }) => id);
    expect(payload.result.segments.every((segment) => typeof segment.word_timings_adjusted === "boolean")).toBe(true);
    expect(segmentIds).toContain(span.start_segment_id);
    expect(segmentIds).toContain(span.end_segment_id);
    // The transcript subtree is untouched by the injection.
    expect(payload.result.duration_seconds).toBe(120);
    expect(payload.result.provenance.provider).toBe("cloudflare-workers-ai");
    await ackJob(job.job_id);
    await expectJobStorageEmpty(job.job_id);
  });

  it("retains exhausted validation through chaining without erasing the delivered transcript", async () => {
    const job = await runDetectJob({clientRequestId: "e2e-ads-validation-1", episodeId: "ep-ads-validation-1", podcastId: "https://example.com/ad-validation/feed.xml"});
    await waitForState(job.job_id, ["result_ready"]);
    const payload = await fetchResultEnvelope(job.job_id);
    expect(payload.ad_analysis).toEqual({state: "failed", error_code: "ad_analysis_incomplete", failure: {category: "validation_exhausted", retry_disposition: "explicit_retry", policy_revision: "2026-09-11.2-recovery"}});
    expect(payload.result.duration_seconds).toBe(120);
    expect(payload.result.segments.length).toBeGreaterThan(0);
    await ackJob(job.job_id);
  });

  it("keeps the envelope free of ad_analysis when the flag is off", async () => {
    const job = await createJob({
      clientRequestId: "e2e-ads-flagoff-1",
      episodeId: "ep-ads-flagoff-1",
      durationSeconds: 120,
    });
    expect(job.ad_analysis_requested).toBeUndefined();
    await reportSource(job.job_id, await deviceIdentity(120));
    const ready = await waitForState(job.job_id, ["result_ready"]);
    expect(ready.job.ad_analysis_requested).toBeUndefined();
    const payload = await fetchResultEnvelope(job.job_id);
    expect("ad_analysis" in payload).toBe(false);
    await ackJob(job.job_id);
  });

  it("finalizes with the capacity marker on a 429 and keeps the transcript", async () => {
    const job = await runDetectJob({
      clientRequestId: "e2e-ads-cap-1",
      episodeId: "ep-ads-cap-1",
      podcastId: "https://example.com/ad-cap/feed.xml",
    });
    await waitForState(job.job_id, ["result_ready"]);
    const payload = await fetchResultEnvelope(job.job_id);
    expect(payload.ad_analysis).toEqual({
      state: "failed",
      error_code: "ad_analysis_capacity",
    });
    expect(payload.result.segments.length).toBeGreaterThan(0);
    await ackJob(job.job_id);
  });

  it("exhausts bounded submit retries into the failed marker", async () => {
    const job = await runDetectJob({
      clientRequestId: "e2e-ads-transient-1",
      episodeId: "ep-ads-transient-1",
      podcastId: "https://example.com/ad-transient/feed.xml",
    });
    const ready = await waitForState(job.job_id, ["result_ready"]);
    expect(ready.job.ad_analysis_requested).toBe(true);
    const payload = await fetchResultEnvelope(job.job_id);
    expect(payload.ad_analysis).toEqual({
      state: "failed",
      error_code: "ad_analysis_failed",
    });
    await ackJob(job.job_id);
  });

  it("times out a hung analysis at the phase deadline with the transcript intact", async () => {
    const job = await runDetectJob({
      clientRequestId: "e2e-ads-hang-1",
      episodeId: "ep-ads-hang-1",
      podcastId: "https://example.com/ad-hang/feed.xml",
    });
    // The job is visibly parked in the new state while the analysis hangs.
    const detecting = await waitForState(job.job_id, ["detecting_ads"]);
    expect(detecting.job.ad_analysis_requested).toBe(true);
    const ready = await waitForState(job.job_id, ["result_ready"], 25_000);
    expect(ready.job.state).toBe("result_ready");
    const payload = await fetchResultEnvelope(job.job_id);
    expect(payload.ad_analysis).toEqual({
      state: "failed",
      error_code: "ad_analysis_timeout",
    });
    expect(payload.result.duration_seconds).toBe(120);
    await ackJob(job.job_id);
  });

  it("does not count parked results toward the per-account active cap", async () => {
    // Park two unacknowledged results (the workerd cap is
    // MAX_ACTIVE_JOBS_PER_ACCOUNT=2). Counting result_ready as active made
    // the next create 429 rate_limited for the full 7-day result TTL
    // whenever a client died before acking.
    const parked = [];
    for (const index of [1, 2]) {
      const job = await createJob({
        clientRequestId: `e2e-parked-${index}`,
        episodeId: `ep-parked-${index}`,
        durationSeconds: 60,
      });
      await reportSource(job.job_id, await deviceIdentity(60));
      await waitForState(job.job_id, ["result_ready"]);
      parked.push(job);
    }

    const fresh = await createJob({
      clientRequestId: "e2e-parked-3",
      episodeId: "ep-parked-3",
      durationSeconds: 60,
    });
    await reportSource(fresh.job_id, await deviceIdentity(60));
    await waitForState(fresh.job_id, ["result_ready"]);

    for (const job of [...parked, fresh]) {
      await ackJob(job.job_id);
    }
  });

  // --- Cancel/reset safety pass. The DO's input gate stays
  // open across subrequest awaits, so /cancel runs its terminal cleanup
  // while a step is parked mid-await; the resumed step must never resurrect
  // the terminal record, re-arm the deleted alarm, or leave a charge. These
  // run last and assert balances relative to their own start.

  async function admitTwoFreshJobs(prefix) {
    // MAX_ACTIVE_JOBS_PER_ACCOUNT=2 in this suite: two back-to-back admits
    // prove no wedged record is pinning a slot.
    for (const index of [1, 2]) {
      const fresh = await createJob({
        clientRequestId: `${prefix}-fresh-${index}`,
        episodeId: `ep-${prefix}-fresh-${index}`,
        durationSeconds: 60,
      });
      const freshCancel = await post(
        `/v1/remote-transcription/jobs/${fresh.job_id}/cancel`,
        { schema_version: 1 },
      );
      expect(freshCancel.status).toBe(200);
    }
  }

  it("keeps a cancelled job terminal when a parked staging stream resumes", async () => {
    const before = (await bootstrapBalance()).balance;
    const job = await createJob({
      clientRequestId: "e2e-race-staging-1",
      episodeId: "ep-race-staging-1",
      durationSeconds: 300,
      enclosureUrl: GATED_ORIGIN_URL,
    });
    await waitForState(job.job_id, ["staging_origin"]);
    // Let stage_origin consume the first chunk and park on the gated pull.
    await sleep(500);

    const cancelResponse = await post(
      `/v1/remote-transcription/jobs/${job.job_id}/cancel`,
      { schema_version: 1 },
    );
    expect((await cancelResponse.json()).job.state).toBe("cancelled");

    // Release the gate: the parked step resumes, completes its multipart
    // upload (re-creating raw/<job>/source after the cancel's cleanup), and
    // must bail on the terminal record instead of resurrecting it to
    // waiting_for_device_source.
    stagingGate.released = true;
    await sleep(1500);
    expect((await pollJob(job.job_id)).job.state).toBe("cancelled");
    await waitForJobStorageEmpty(job.job_id);

    const after = (await bootstrapBalance()).balance;
    expect(after.available_seconds).toBe(before.available_seconds);
    expect(after.reserved_seconds).toBe(0);
  });

  it("seals the enclosure URL as AES-256-GCM that WebCrypto opens", async () => {
    const enclosureUrl = GATED_LONG_ORIGIN_URL;
    stagingGate.released = false;
    const job = await createJob({
      clientRequestId: "e2e-envelope-1",
      episodeId: "ep-envelope-1",
      durationSeconds: 300,
      enclosureUrl,
    });
    await waitForState(job.job_id, ["staging_origin"]);
    const sealed = await runInDurableObject(jobStub(job.job_id), async (_, durable) =>
      JSON.parse(await durable.storage.get("job")).enclosure_url_ciphertext,
    );
    const envelope = Uint8Array.from(atob(sealed), (char) => char.charCodeAt(0));
    // The development lane's built-in key: the suite binds no URL_ENCRYPTION_KEY.
    const key = await crypto.subtle.importKey(
      "raw",
      new TextEncoder().encode("opencast-dev-url-encryption-key!"),
      "AES-GCM",
      false,
      ["decrypt"],
    );
    const opened = await crypto.subtle.decrypt(
      { name: "AES-GCM", iv: envelope.subarray(0, 12) },
      key,
      envelope.subarray(12),
    );
    expect(new TextDecoder().decode(opened)).toBe(enclosureUrl);

    stagingGate.released = true;
    await waitForState(job.job_id, ["waiting_for_device_source"]);
    expect(originRequests.at(-1).url).toBe(enclosureUrl);

    const cancelResponse = await post(
      `/v1/remote-transcription/jobs/${job.job_id}/cancel`,
      { schema_version: 1 },
    );
    expect((await cancelResponse.json()).job.state).toBe("cancelled");
    await waitForJobStorageEmpty(job.job_id);
  });

  it("cancels cleanly out of a parked ad-analysis submit", async () => {
    const before = (await bootstrapBalance()).balance;
    const job = await runDetectJob({
      clientRequestId: "e2e-race-adpark-1",
      episodeId: "ep-race-adpark-1",
      podcastId: "https://example.com/ad-park/feed.xml",
    });
    await waitForState(job.job_id, ["detecting_ads"]);

    const cancelResponse = await post(
      `/v1/remote-transcription/jobs/${job.job_id}/cancel`,
      { schema_version: 1 },
    );
    expect((await cancelResponse.json()).job.state).toBe("cancelled");

    // Ride out the stub's parked submit response; the resumed turn must not
    // re-arm the alarm the cancel deleted or touch the terminal record.
    await sleep(5000);
    expect((await pollJob(job.job_id)).job.state).toBe("cancelled");
    await expectJobStorageEmpty(job.job_id);
    await admitTwoFreshJobs("e2e-race-adpark");

    // The transcript settled at stitch before the ad phase, so the charge
    // stands (release-after-settle is a no-op) — but exactly once, with
    // nothing left reserved.
    const after = (await bootstrapBalance()).balance;
    expect(after.available_seconds).toBe(before.available_seconds - 120);
    expect(after.reserved_seconds).toBe(0);
  });

  it("fails a live detecting_ads job whose result object is lost instead of wedging the slot", async () => {
    const before = (await bootstrapBalance()).balance;
    const job = await runDetectJob({
      clientRequestId: "e2e-race-adlost-1",
      episodeId: "ep-race-adlost-1",
      podcastId: "https://example.com/ad-lost/feed.xml",
    });
    await waitForState(job.job_id, ["detecting_ads"]);
    // Simulate the raced-cancel cleanup shape: the result object vanishes
    // while the record is still live in detecting_ads. Pre-fix, the
    // missing-envelope arm returned silently — no alarm, no deadline
    // enforcement, the state still counting against the active cap — and
    // the account's slot wedged forever.
    await env.TRANSCRIPTION_AUDIO.delete(`results/${job.job_id}/transcript.json`);

    const failed = await waitForState(job.job_id, ["failed"], 15_000);
    expect(failed.job.error.code).toBe("internal_error");
    await expectJobStorageEmpty(job.job_id);
    await admitTwoFreshJobs("e2e-race-adlost");

    // Settled at stitch; the terminal release is a no-op on the charge.
    const after = (await bootstrapBalance()).balance;
    expect(after.available_seconds).toBe(before.available_seconds - 120);
    expect(after.reserved_seconds).toBe(0);
  });

  it("survives a settle failure mid-stitch: result kept, exactly one charge", async () => {
    const before = (await bootstrapBalance()).balance;
    const job = await createJob({
      clientRequestId: "e2e-stitch-reentry-1",
      episodeId: "ep-stitch-reentry-1",
      durationSeconds: 60,
      languageCode: "fake:sfail=1",
    });
    await reportSource(job.job_id, await deviceIdentity(60));
    // The first stitch pass publishes the result and fails just before the
    // settle; the alarm retry (1 s here) re-enters stitching, which must
    // resume the idempotent post-publication steps instead of re-reading
    // the already-deleted responses (pre-fix: release_and_fail destroyed
    // the published result and refunded a delivered transcript).
    await waitForState(job.job_id, ["result_ready"], 25_000);

    const resultResponse = await post(
      `/v1/remote-transcription/jobs/${job.job_id}/result`,
      { schema_version: 1 },
    );
    expect(resultResponse.status).toBe(200);
    const payload = await resultResponse.json();
    expect(payload.result.segments.length).toBeGreaterThan(0);
    expect(payload.result.provenance.normalized_transcript_sha256).toMatch(
      /^[0-9a-f]{64}$/,
    );

    const after = (await bootstrapBalance()).balance;
    expect(after.available_seconds).toBe(before.available_seconds - 60);
    expect(after.reserved_seconds).toBe(0);

    await post(`/v1/remote-transcription/jobs/${job.job_id}/ack`, {
      schema_version: 1,
    });
    await expectJobStorageEmpty(job.job_id);
  });

  // --- Credit-seam retries are bounded because `probing` and `stitching`
  // carry no state deadline. A credit seam that fails persistently used to re-arm the
  // alarm forever (re-walking the native probe every minute). Both seam
  // calls share one bounded budget (first attempt + three retries at the
  // 1 s test pacing). A spent reserve budget ends in a clean internal_error
  // failure with the reservation released and `credit_reserve_abandoned`.
  // A spent settle budget defers the settle: the seam
  // may have committed it and lost only the response, and releasing a
  // settled reservation is a no-op that keeps the charge, so failing the
  // job there deleted a transcript the customer had paid for. The result
  // is published with the settle pending; the result states retry it under
  // a fresh per-state budget, the ack and terminal paths settle instead of
  // releasing, and only a settle abandoned at the terminal budget frees its
  // hold (`credit_settle_abandoned`; a release after a landed settle is a
  // no-op). Hooks: `sfail=N` fails before the call (never committed),
  // `slost=N` commits and then reports failure; both count job-wide.

  it("keeps a paid result when the settle committed but its response is lost for good", async () => {
    const before = (await bootstrapBalance()).balance;
    const countersBefore = await counterValues([
      "credit_settle_deferred",
      "credit_settle_abandoned",
    ]);
    const job = await createJob({
      clientRequestId: "e2e-settle-lost-1",
      episodeId: "ep-settle-lost-1",
      durationSeconds: 60,
      languageCode: "fake:slost=99",
    });
    await reportSource(job.job_id, await deviceIdentity(60));

    // The first settle lands in the ledger; every response is "lost". Four
    // failures spend the stitch budget and the result is published anyway
    // (pre-fix: release_and_fail deleted it, and the release was a no-op on
    // the settled reservation — charged, nothing delivered).
    await waitForState(job.job_id, ["result_ready"], 25_000);
    expect(
      (await counterValues(["credit_settle_deferred"])).credit_settle_deferred,
    ).toBe((countersBefore.credit_settle_deferred ?? 0) + 1);

    const resultResponse = await post(
      `/v1/remote-transcription/jobs/${job.job_id}/result`,
      { schema_version: 1 },
    );
    expect(resultResponse.status).toBe(200);
    const payload = await resultResponse.json();
    expect(payload.result.segments.length).toBeGreaterThan(0);

    // Charged exactly once, by the settle that landed on the first attempt.
    const charged = (await bootstrapBalance()).balance;
    expect(charged.available_seconds).toBe(before.available_seconds - 60);
    expect(charged.reserved_seconds).toBe(0);

    // The ack settles again (a no-op that still "fails" under the hook);
    // the acknowledged record retries under the terminal budget, abandons,
    // and the release that follows is a no-op on the settled reservation:
    // the charge stands and nothing is refunded or double-charged.
    await post(`/v1/remote-transcription/jobs/${job.job_id}/ack`, {
      schema_version: 1,
    });
    await expectJobStorageEmpty(job.job_id);
    await waitForCounter(
      "credit_settle_abandoned",
      (countersBefore.credit_settle_abandoned ?? 0) + 1,
    );
    const after = (await bootstrapBalance()).balance;
    expect(after.available_seconds).toBe(before.available_seconds - 60);
    expect(after.reserved_seconds).toBe(0);
  });

  it("recovers a deferred settle from the result state once the seam is back", async () => {
    const before = (await bootstrapBalance()).balance;
    const countersBefore = await counterValues([
      "credit_settle_deferred",
      "credit_settle_recovered",
      "credit_settle_abandoned",
    ]);
    const job = await createJob({
      clientRequestId: "e2e-settle-recover-1",
      episodeId: "ep-settle-recover-1",
      durationSeconds: 60,
      languageCode: "fake:sfail=5",
    });
    await reportSource(job.job_id, await deviceIdentity(60));

    // Four stitch failures defer the settle; the result is published with
    // the reservation still held.
    await waitForState(job.job_id, ["result_ready"], 25_000);
    expect(
      (await counterValues(["credit_settle_deferred"])).credit_settle_deferred,
    ).toBe((countersBefore.credit_settle_deferred ?? 0) + 1);

    // The fifth attempt (first result-state retry) fails, the sixth lands:
    // the hold becomes the charge while the job is still result_ready.
    const settled = await waitForBalance(
      (balance) => balance.reserved_seconds === 0,
      "settled from the result state",
    );
    expect(settled.available_seconds).toBe(before.available_seconds - 60);
    expect((await pollJob(job.job_id)).job.state).toBe("result_ready");
    expect(
      (await counterValues(["credit_settle_recovered"])).credit_settle_recovered,
    ).toBe((countersBefore.credit_settle_recovered ?? 0) + 1);

    await post(`/v1/remote-transcription/jobs/${job.job_id}/ack`, {
      schema_version: 1,
    });
    await expectJobStorageEmpty(job.job_id);
    const after = (await bootstrapBalance()).balance;
    expect(after.available_seconds).toBe(before.available_seconds - 60);
    expect(after.reserved_seconds).toBe(0);
    expect(
      (await counterValues(["credit_settle_abandoned"])).credit_settle_abandoned ?? 0,
    ).toBe(countersBefore.credit_settle_abandoned ?? 0);
  });

  it("frees the hold of a settle that never lands once every budget is spent", async () => {
    const before = (await bootstrapBalance()).balance;
    const countersBefore = await counterValues([
      "credit_settle_deferred",
      "credit_settle_abandoned",
    ]);
    const job = await createJob({
      clientRequestId: "e2e-settle-exhaust-1",
      episodeId: "ep-settle-exhaust-1",
      durationSeconds: 60,
      languageCode: "fake:sfail=99",
    });
    await reportSource(job.job_id, await deviceIdentity(60));

    // Deferred, not failed: the result is published and fetchable while the
    // reservation stays held.
    await waitForState(job.job_id, ["result_ready"], 25_000);
    expect(
      (await counterValues(["credit_settle_deferred"])).credit_settle_deferred,
    ).toBe((countersBefore.credit_settle_deferred ?? 0) + 1);
    const held = (await bootstrapBalance()).balance;
    expect(held.available_seconds).toBe(before.available_seconds - 60);
    expect(held.reserved_seconds).toBe(60);
    const resultResponse = await post(
      `/v1/remote-transcription/jobs/${job.job_id}/result`,
      { schema_version: 1 },
    );
    expect(resultResponse.status).toBe(200);

    // Ack, then the terminal budget: four more failures abandon the settle
    // and free the hold (the TranscriptAnalysisWorker precedent) instead of
    // stranding the customer's seconds — the seam never charged.
    await post(`/v1/remote-transcription/jobs/${job.job_id}/ack`, {
      schema_version: 1,
    });
    await expectJobStorageEmpty(job.job_id);
    await waitForCounter(
      "credit_settle_abandoned",
      (countersBefore.credit_settle_abandoned ?? 0) + 1,
    );
    const after = await waitForBalance(
      (balance) => balance.reserved_seconds === 0,
      "released the abandoned hold",
    );
    expect(after.available_seconds).toBe(before.available_seconds);
  });

  it("fails a job whose reserve keeps failing instead of re-probing forever", async () => {
    const before = (await bootstrapBalance()).balance;
    const abandonedBefore = (await counterValues(["credit_reserve_abandoned"]))
      .credit_reserve_abandoned ?? 0;
    const job = await createJob({
      clientRequestId: "e2e-reserve-exhaust-1",
      episodeId: "ep-reserve-exhaust-1",
      durationSeconds: 60,
      languageCode: "fake:resfail=99",
    });
    await reportSource(job.job_id, await deviceIdentity(60));

    // Each retry re-enters `probing` (the whole probe re-runs before the
    // reserve); the fourth failure trips the budget.
    const failed = await waitForState(job.job_id, ["failed"], 25_000);
    expect(failed.job.error.code).toBe("internal_error");
    await expectJobStorageEmpty(job.job_id);
    expect((await counterValues(["credit_reserve_abandoned"])).credit_reserve_abandoned).toBe(
      abandonedBefore + 1,
    );

    const after = (await bootstrapBalance()).balance;
    expect(after.available_seconds).toBe(before.available_seconds);
    expect(after.reserved_seconds).toBe(0);
  });

  // --- The origin wall clock must bind the awaits
  // themselves, not just fire after a chunk arrives.

  it("fails a stalled origin stream at the wall budget instead of riding the staging deadline", async () => {
    const before = (await bootstrapBalance()).balance;
    stagingGate.released = false;
    const job = await createJob({
      clientRequestId: "e2e-stalled-origin-1",
      episodeId: "ep-stalled-origin-1",
      durationSeconds: 300,
      enclosureUrl: GATED_ORIGIN_URL,
    });
    // Never release the gate: the stalled-but-open body must trip the 4 s
    // ORIGIN_FETCH_WALL_SECONDS budget (pre-fix, stream.next() parked
    // unbounded and the job rode the 3600 s staging deadline) and route to
    // the exact-upload fallback through the existing failure arm.
    const routed = await waitForState(job.job_id, ["exact_upload_required"]);
    expect(routed.job.error).toBeFalsy();

    const cancelResponse = await post(
      `/v1/remote-transcription/jobs/${job.job_id}/cancel`,
      { schema_version: 1 },
    );
    expect((await cancelResponse.json()).job.state).toBe("cancelled");
    stagingGate.released = true;
    await waitForJobStorageEmpty(job.job_id);

    const after = (await bootstrapBalance()).balance;
    expect(after.available_seconds).toBe(before.available_seconds);
    expect(after.reserved_seconds).toBe(0);
  });

  // --- Credit-release backstop: a terminal path that
  // fails to release the reservation must never abandon it silently — the
  // pending flag drives bounded alarm retries, and the counters are the
  // operator signal.

  async function counterValues(names) {
    const rows = await env.TRANSCRIPTION_DB.prepare(
      `SELECT name, value FROM counters WHERE name IN (${names.map(() => "?").join(",")})`,
    )
      .bind(...names)
      .all();
    return Object.fromEntries(rows.results.map(({ name, value }) => [name, Number(value)]));
  }

  // Counters bumped from alarm turns land asynchronously.
  async function waitForCounter(name, expected, timeoutMs = 15_000) {
    const deadline = Date.now() + timeoutMs;
    let last;
    while (Date.now() < deadline) {
      last = (await counterValues([name]))[name] ?? 0;
      if (last === expected) {
        return last;
      }
      await new Promise((resolve) => setTimeout(resolve, 250));
    }
    throw new Error(`counter ${name} never reached ${expected}; last=${last}`);
  }

  // --- Stranded-job repair (2026-08-19). A live job whose alarm turn died
  // (the `probing` walk exceeding the CPU limit on a 164 MB source; a hard
  // kill never reaches alarm()'s catch) used to sit with no alarm forever,
  // pinning the account's slot. `fake:strand=N` deletes the alarm on the
  // first N active-work alarm turns — the only deterministic way to strand
  // an active state — and the next poll or the hourly sweep repairs it.

  // The repair treats an alarm armed by the object within this window as
  // "due and being dispatched" (workerd consumes a due alarm a few ms before
  // its handler starts), so a strand only counts once the object's last arm
  // is older than this — the hook's own turn was armed moments before it
  // stranded. Mirrors STRAND_ARM_GRACE_MILLIS in job_do.rs.
  const STRAND_ARM_GRACE_MS = 3_000;

  async function waitOutStrandGrace() {
    await sleep(STRAND_ARM_GRACE_MS + 250);
  }

  async function jobAlarm(jobId) {
    return runInDurableObject(jobStub(jobId), (_, state) =>
      state.storage.getAlarm(),
    );
  }

  // Waits (without polling — a poll would repair it) until the job's
  // Durable Object has no alarm set.
  async function waitForNoAlarm(jobId, timeoutMs = 5_000) {
    const deadline = Date.now() + timeoutMs;
    for (;;) {
      if ((await jobAlarm(jobId)) === null) {
        return;
      }
      if (Date.now() > deadline) {
        throw new Error(`job ${jobId} still has an alarm`);
      }
      await sleep(100);
    }
  }

  // Only the successor is later than the wait's start:
  //   repair: arms a zero-delay alarm; getAlarm() reads that time
  //   its turn runs; getAlarm() is null
  //   the turn arms the successor; this returns it
  async function waitForAlarm(jobId, timeoutMs = 5_000) {
    const startedAt = Date.now();
    const deadline = startedAt + timeoutMs;
    for (;;) {
      const at = await jobAlarm(jobId);
      if (at !== null && at > startedAt) {
        return at;
      }
      if (Date.now() > deadline) {
        throw new Error(`job ${jobId} never re-armed its alarm`);
      }
      await sleep(100);
    }
  }

  it("re-arms a stranded active job on the next poll and lets it finish", async () => {
    const before = await counterValues(["stranded_job_rearmed", "stranded_job_failed"]);
    const balanceBefore = (await bootstrapBalance()).balance;
    const job = await createJob({
      clientRequestId: "e2e-strand-once-1",
      episodeId: "ep-strand-once-1",
      durationSeconds: 60,
      languageCode: "fake:strand=1",
    });
    // The create-time alarm turn strands in `created`: no alarm, no progress.
    await waitForNoAlarm(job.job_id);
    // Inside the arm grace a poll is a plain read...
    expect((await pollJob(job.job_id)).job.state).toBe("created");
    expect(await jobAlarm(job.job_id)).toBeNull();
    expect((await counterValues(["stranded_job_rearmed"])).stranded_job_rearmed ?? 0).toBe(
      before.stranded_job_rearmed ?? 0,
    );
    // ...and past it the poll repairs.
    await waitOutStrandGrace();
    expect((await pollJob(job.job_id)).job.state).toBe("created");

    // That poll repaired it — counted before it answered — and the job runs
    // to completion like any other (the re-armed zero-delay turn is what
    // moves it out of `created`).
    expect((await counterValues(["stranded_job_rearmed"])).stranded_job_rearmed).toBe(
      (before.stranded_job_rearmed ?? 0) + 1,
    );
    await reportSource(job.job_id, await deviceIdentity(60));
    await waitForState(job.job_id, ["result_ready"]);
    await fetchResultEnvelope(job.job_id);
    await ackJob(job.job_id);
    await expectJobStorageEmpty(job.job_id);

    const after = await counterValues(["stranded_job_rearmed", "stranded_job_failed"]);
    expect(after.stranded_job_rearmed).toBe((before.stranded_job_rearmed ?? 0) + 1);
    expect(after.stranded_job_failed ?? 0).toBe(before.stranded_job_failed ?? 0);
    const balanceAfter = (await bootstrapBalance()).balance;
    expect(balanceAfter.available_seconds).toBe(balanceBefore.available_seconds - 60);
    expect(balanceAfter.reserved_seconds).toBe(0);
  });

  it("fails a twice-stranded active job cleanly and releases its reservation", async () => {
    const before = await counterValues(["stranded_job_rearmed", "stranded_job_failed"]);
    const balanceBefore = (await bootstrapBalance()).balance;
    const job = await createJob({
      clientRequestId: "e2e-strand-twice-1",
      episodeId: "ep-strand-twice-1",
      durationSeconds: 60,
      // Strand the first two alarm turns entered in `transcribing`: the
      // reservation is held by then, so the clean failure has something
      // real to release.
      languageCode: "fake:strand=transcribing:2",
    });
    await reportSource(job.job_id, await deviceIdentity(60));
    await waitForState(job.job_id, ["transcribing"]);
    expect((await bootstrapBalance()).balance.reserved_seconds).toBe(60);

    // First strand → (after the arm grace) a poll re-arms once; the turn
    // strands again → (after the grace) the next poll fails the job with the
    // internal code instead of retrying forever. Polling is the only driver.
    const failed = await waitForJob(
      job.job_id,
      (status) => status.state === "failed",
      "failed after the second strand",
    );
    expect(failed.job.error.code).toBe("internal_error");

    const after = await counterValues(["stranded_job_rearmed", "stranded_job_failed"]);
    expect(after.stranded_job_rearmed).toBe((before.stranded_job_rearmed ?? 0) + 1);
    expect(after.stranded_job_failed).toBe((before.stranded_job_failed ?? 0) + 1);
    // Reservation released, nothing charged, prefixes gone, no alarm left.
    const balanceAfter = (await bootstrapBalance()).balance;
    expect(balanceAfter.available_seconds).toBe(balanceBefore.available_seconds);
    expect(balanceAfter.reserved_seconds).toBe(0);
    await waitForJobStorageEmpty(job.job_id);
    expect(await jobAlarm(job.job_id)).toBeNull();
    // A later poll is a plain read: terminal, released, nothing to repair.
    expect((await pollJob(job.job_id)).job.state).toBe("failed");
  });

  it("only re-arms a stranded parked result, never fails it", async () => {
    const before = await counterValues(["stranded_job_rearmed", "stranded_job_failed"]);
    const job = await createJob({
      clientRequestId: "e2e-strand-parked-1",
      episodeId: "ep-strand-parked-1",
      durationSeconds: 60,
    });
    await reportSource(job.job_id, await deviceIdentity(60));
    await waitForState(job.job_id, ["result_ready"]);
    // Lose the result TTL alarm (a settled, charged result parked for the
    // app), then poll twice: the first poll re-arms, the second sees the
    // armed alarm; the result is never touched.
    await runInDurableObject(jobStub(job.job_id), (_, state) =>
      state.storage.deleteAlarm(),
    );
    expect(await jobAlarm(job.job_id)).toBeNull();
    await waitOutStrandGrace();
    expect((await pollJob(job.job_id)).job.state).toBe("result_ready");
    expect((await counterValues(["stranded_job_rearmed"])).stranded_job_rearmed).toBe(
      (before.stranded_job_rearmed ?? 0) + 1,
    );
    // The zero-delay re-arm turn must re-arm at the TTL, not expire an
    // unexpired result: the alarm comes back and the job stays parked.
    const rearmedAt = await waitForAlarm(job.job_id);
    expect(rearmedAt).toBeGreaterThan(Date.now() + 6 * 86_400_000);
    expect((await pollJob(job.job_id)).job.state).toBe("result_ready");
    await fetchResultEnvelope(job.job_id);
    await ackJob(job.job_id);

    const after = await counterValues(["stranded_job_rearmed", "stranded_job_failed"]);
    expect(after.stranded_job_rearmed).toBe((before.stranded_job_rearmed ?? 0) + 1);
    expect(after.stranded_job_failed ?? 0).toBe(before.stranded_job_failed ?? 0);
  });

  it("nudges a stranded job's Durable Object from the hourly sweep", async () => {
    const before = await counterValues(["stranded_job_rearmed", "stranded_jobs_nudged"]);
    const job = await createJob({
      clientRequestId: "e2e-strand-sweep-1",
      episodeId: "ep-strand-sweep-1",
      durationSeconds: 60,
      languageCode: "fake:strand=1",
    });
    await waitForNoAlarm(job.job_id);
    await waitOutStrandGrace();
    // No app is polling this job. Age its D1 row past the created/staging
    // sweep threshold (STAGING_ORIGIN_DEADLINE_SECONDS, 3600 s by default)
    // so the sweeper lists and nudges it.
    await env.TRANSCRIPTION_DB.prepare(
      "UPDATE jobs SET updated_at = ?1 WHERE job_id = ?2",
    )
      .bind(Math.floor(Date.now() / 1000) - 2 * 3_600, job.job_id)
      .run();

    const ctx = createExecutionContext();
    const worker = new RemoteTranscriptionWorker(ctx, env);
    await worker.scheduled(createScheduledController());
    await waitOnExecutionContext(ctx);

    // The nudge re-armed the alarm with no poll involved (counted by the
    // object before it answered the nudge)...
    const after = await counterValues(["stranded_job_rearmed", "stranded_jobs_nudged"]);
    expect(after.stranded_job_rearmed).toBe((before.stranded_job_rearmed ?? 0) + 1);
    expect(after.stranded_jobs_nudged).toBeGreaterThanOrEqual(
      (before.stranded_jobs_nudged ?? 0) + 1,
    );
    // ...and the job then runs to completion.
    await reportSource(job.job_id, await deviceIdentity(60));
    await waitForState(job.job_id, ["result_ready"]);
    await fetchResultEnvelope(job.job_id);
    await ackJob(job.job_id);
    await expectJobStorageEmpty(job.job_id);
  });

  it("retries a failed terminal credit release until it lands", async () => {
    const before = (await bootstrapBalance()).balance;
    const job = await createJob({
      clientRequestId: "e2e-release-retry-1",
      episodeId: "ep-release-retry-1",
      durationSeconds: 60,
      // Park in transcribing (retryable chunk-0 failure) so the cancel has
      // a live reservation; the first two release attempts fail (rfail).
      languageCode: "fake:rfail=2;fail=0:first:429 rate limited",
    });
    await reportSource(job.job_id, await deviceIdentity(60));
    await waitForState(job.job_id, ["transcribing"]);
    expect((await bootstrapBalance()).balance.reserved_seconds).toBe(60);

    const cancelResponse = await post(
      `/v1/remote-transcription/jobs/${job.job_id}/cancel`,
      { schema_version: 1 },
    );
    expect((await cancelResponse.json()).job.state).toBe("cancelled");

    // The terminal-path release failed, so the reservation is still held
    // and the alarm (1 s pacing here) retries until the third attempt
    // succeeds — instead of the pre-fix silent .ok() that stranded the
    // reservation until some other lane noticed.
    const deadline = Date.now() + 10_000;
    let balance;
    for (;;) {
      balance = (await bootstrapBalance()).balance;
      if (balance.reserved_seconds === 0) {
        break;
      }
      if (Date.now() > deadline) {
        throw new Error(`release never landed: ${JSON.stringify(balance)}`);
      }
      await sleep(250);
    }
    expect(balance.available_seconds).toBe(before.available_seconds);
    expect((await pollJob(job.job_id)).job.state).toBe("cancelled");

    const counters = await counterValues(["credit_release_failed"]);
    expect(counters.credit_release_failed).toBeGreaterThanOrEqual(1);
  });

  it("abandons a persistently failing release after the bounded budget", async () => {
    // Deliberately the LAST test: the abandoned reservation stays held (60 s
    // reserved on the shared dev account) by design — the counter, not a
    // silent retry-forever loop, is the operator signal.
    const failedBefore = (await counterValues(["credit_release_failed"]))
      .credit_release_failed ?? 0;
    const job = await createJob({
      clientRequestId: "e2e-release-abandon-1",
      episodeId: "ep-release-abandon-1",
      durationSeconds: 60,
      languageCode: "fake:rfail=99;fail=0:first:429 rate limited",
    });
    await reportSource(job.job_id, await deviceIdentity(60));
    await waitForState(job.job_id, ["transcribing"]);

    const cancelResponse = await post(
      `/v1/remote-transcription/jobs/${job.job_id}/cancel`,
      { schema_version: 1 },
    );
    expect((await cancelResponse.json()).job.state).toBe("cancelled");

    // 1 terminal-path attempt + 3 bounded alarm retries all fail, then the
    // budget exhausts into the abandoned counter.
    const deadline = Date.now() + 15_000;
    for (;;) {
      const counters = await counterValues(["credit_release_abandoned"]);
      if ((counters.credit_release_abandoned ?? 0) >= 1) {
        break;
      }
      if (Date.now() > deadline) {
        throw new Error("credit_release_abandoned never incremented");
      }
      await sleep(250);
    }
    const counters = await counterValues([
      "credit_release_failed",
      "credit_release_abandoned",
    ]);
    expect(counters.credit_release_failed).toBe(failedBefore + 1);
    expect(counters.credit_release_abandoned).toBe(1);
    // The reservation stays held — abandoned, not silently forgotten.
    expect((await bootstrapBalance()).balance.reserved_seconds).toBe(60);
    expect((await pollJob(job.job_id)).job.state).toBe("cancelled");
  });

  // --- 2026-09-30: Workers AI returned 3030 "Failed to decode audio file"
  // at random for valid audio (the same bytes succeeded on the next call).
  // Decode rejections retry under their own cap (4 in this suite) and never
  // spend retry-audio budget. ---

  const DECODE_REJECTED =
    "AiError: 3030: Failed to decode audio file. Ensure it is a valid audio format.";

  // Every retry backoff arms an alarm several seconds out. A poll landing
  // just after one comes due, before its handler starts, used to read the
  // consumed alarm as a strand; two of those failed a healthy job with
  // internal_error (public Server CI, 2026-10-01). None of these jobs ever
  // loses its alarm, so the repair counter must not move.
  async function strandRepairs() {
    return (await counterValues(["stranded_job_rearmed"])).stranded_job_rearmed ?? 0;
  }

  // These tests wait out real retry backoffs (5-7 s of jitter each, three to
  // five per job), which no seam shortens: about 20 s on the public runner,
  // up to 35 s of backoff alone at the worst jitter. Budgets are three times
  // the slowest observed pass, inside a test timeout that outlasts them so a
  // miss reports the job's last state instead of a bare timeout.
  const RETRY_WAIT_MS = 75_000;

  it("retries decode rejections past the retry-audio ceiling and completes", async () => {
    // Two chunks (300 s + 52 s): the ceiling is max(1.2 × 352, 352 + 600) + 2
    // = 954 s, so three 300 s chunk-0 attempts charged against it (plus the
    // first pass) would end the job at the ceiling, and three failures also
    // exceed the ordinary MAX_CHUNK_ATTEMPTS of 3. The job must still finish.
    const before = (await bootstrapBalance()).balance;
    const rejectedBefore =
      (await counterValues(["ai_errors_decode_rejected"]))
        .ai_errors_decode_rejected ?? 0;
    const repairsBefore = await strandRepairs();
    const job = await createJob({
      clientRequestId: "e2e-decode-reject-1",
      episodeId: "ep-decode-reject-1",
      durationSeconds: 352,
      languageCode: `fake:fail=0:3:${DECODE_REJECTED}`,
    });
    await reportSource(job.job_id, await deviceIdentity(352));
    const ready = await waitForState(job.job_id, ["result_ready"], RETRY_WAIT_MS);
    expect(ready.job.progress.chunks_completed).toBe(2);
    const spans = [...ready.job.phase_timestamps.chunks].sort(
      (a, b) => a.index - b.index,
    );
    expect(spans.map((span) => span.failed_attempts)).toEqual([3, 0]);
    const counters = await counterValues(["ai_errors_decode_rejected"]);
    expect(counters.ai_errors_decode_rejected).toBe(rejectedBefore + 3);
    expect(await strandRepairs()).toBe(repairsBefore);

    await post(`/v1/remote-transcription/jobs/${job.job_id}/ack`, {
      schema_version: 1,
    });
    await expectJobStorageEmpty(job.job_id);
    const after = (await bootstrapBalance()).balance;
    expect(after.reserved_seconds).toBe(before.reserved_seconds);
    // Charged once for the episode; rejected attempts cost the customer nothing.
    expect(after.available_seconds).toBe(before.available_seconds - 352);
  }, 90_000);

  async function limiterSpentMicroUsd() {
    const limiter = env.TRANSCRIPTION_USAGE_LIMITER;
    return runInDurableObject(limiter.get(limiter.idFromName("global")), async (_, state) => {
      const sql = state.storage.sql;
      const [table] = sql
        .exec("SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'limiter_state'")
        .toArray();
      const [row] = table
        ? sql.exec("SELECT payload FROM limiter_state WHERE id = 1").toArray()
        : [];
      return row ? JSON.parse(row.payload).spent_micro_usd : 0;
    });
  }

  it("charges the daily cap once for a chunk retried after unbilled 3043 failures", async () => {
    const spentBefore = await limiterSpentMicroUsd();
    const job = await createJob({
      clientRequestId: "e2e-gpu-fault-1",
      episodeId: "ep-gpu-fault-1",
      durationSeconds: 10,
      languageCode:
        "fake:fail=0:3:UnknownJsError { original: JsValue(AiError: 3043: Transcription failed: Library libcublas.so.12 is not found or cannot be loaded",
    });
    await reportSource(job.job_id, await deviceIdentity(10));
    const ready = await waitForState(job.job_id, ["result_ready"], RETRY_WAIT_MS);
    expect(ready.job.phase_timestamps.chunks[0].failed_attempts).toBe(3);
    expect(await limiterSpentMicroUsd()).toBe(spentBefore + 2_500);
    await post(`/v1/remote-transcription/jobs/${job.job_id}/ack`, { schema_version: 1 });
  }, 90_000);

  it("fails closed once decode rejections exhaust their own cap", async () => {
    const before = (await bootstrapBalance()).balance;
    const repairsBefore = await strandRepairs();
    const job = await createJob({
      clientRequestId: "e2e-decode-reject-2",
      episodeId: "ep-decode-reject-2",
      durationSeconds: 60,
      languageCode: `fake:fail=0:always:${DECODE_REJECTED}`,
    });
    await reportSource(job.job_id, await deviceIdentity(60));
    const failed = await waitForState(job.job_id, ["failed"], RETRY_WAIT_MS);
    expect(failed.job.error.code).toBe("transcription_failed");
    expect(failed.job.phase_timestamps.chunks[0].failed_attempts).toBe(4);
    expect(await strandRepairs()).toBe(repairsBefore);
    await expectJobStorageEmpty(job.job_id);
    const after = (await bootstrapBalance()).balance;
    expect(after.reserved_seconds).toBe(before.reserved_seconds);
    expect(after.available_seconds).toBe(before.available_seconds);
  }, 90_000);

  it.each([
    {
      id: "wave-recovery",
      name: "wave retries a transient error after decode rejections",
      settings: "conc=1",
      firstError: DECODE_REJECTED,
      nextError: "429 rate limited",
      nextCount: "3",
      expectedState: "result_ready",
      decodeAttempts: 2,
      retryableAttempts: 1,
    },
    {
      id: "overlap-recovery",
      name: "overlap retains decode counts when handing off to the wave driver",
      settings: "conc=4;mlat=700",
      firstError: DECODE_REJECTED,
      nextError: "429 rate limited",
      nextCount: "3",
      expectedState: "result_ready",
      decodeAttempts: 2,
      retryableAttempts: 1,
    },
    {
      id: "retryable-cap",
      name: "ordinary cap counts only transient errors after decode rejections",
      settings: "conc=1",
      firstError: DECODE_REJECTED,
      nextError: "429 rate limited",
      nextCount: "always",
      expectedState: "failed",
      decodeAttempts: 2,
      retryableAttempts: 3,
    },
    {
      id: "decode-cap",
      name: "decode cap counts only rejections after ordinary errors",
      settings: "conc=4;mlat=700",
      firstError: "429 rate limited",
      nextError: DECODE_REJECTED,
      nextCount: "always",
      expectedState: "failed",
      decodeAttempts: 4,
      retryableAttempts: 2,
    },
  ])("mixed AI failures: $name", async ({
    id, settings, firstError, nextError, nextCount, expectedState,
    decodeAttempts, retryableAttempts,
  }) => {
    const before = (await bootstrapBalance()).balance;
    const repairsBefore = await strandRepairs();
    const job = await createJob({
      clientRequestId: `mixed-${id}`,
      episodeId: `mixed-${id}`,
      durationSeconds: 60,
      languageCode: `fake:${settings};fail=0:2:${firstError}`,
    });
    await reportSource(job.job_id, await deviceIdentity(60));
    await waitForJob(job.job_id,
      (job) => job.phase_timestamps.chunks?.[0]?.failed_attempts === 2,
      "two initial AI failures", 30_000);

    // Change the fake response during the persisted retry backoff, leaving
    // the actual attempt counts intact across alarm turns and driver handoff.
    await runInDurableObject(jobStub(job.job_id), async (_, state) => {
      const record = JSON.parse(await state.storage.get("job"));
      expect(record.chunk_work[0].failed_attempts).toBe(2);
      record.language_code = `fake:${settings};fail=0:${nextCount}:${nextError}`;
      await state.storage.put("job", JSON.stringify(record));
    });
    const result = await waitForState(job.job_id, ["failed", "result_ready"], RETRY_WAIT_MS);
    expect(await strandRepairs()).toBe(repairsBefore);
    expect(result.job.state).toBe(expectedState);
    expect(result.job.phase_timestamps.chunks[0].failed_attempts)
      .toBe(decodeAttempts + retryableAttempts);
    const persisted = await runInDurableObject(jobStub(job.job_id), async (_, state) =>
      JSON.parse(await state.storage.get("job")),
    );
    expect(persisted.chunk_work[0]).toMatchObject({
      decode_rejected_attempts: decodeAttempts,
      retryable_failed_attempts: retryableAttempts,
    });
    if (expectedState === "result_ready") {
      expect(persisted.requested_audio_seconds).toBe(120);
      await post(`/v1/remote-transcription/jobs/${job.job_id}/ack`, { schema_version: 1 });
    } else {
      expect(result.job.error.code).toBe("transcription_failed");
    }
    await expectJobStorageEmpty(job.job_id);
    const after = (await bootstrapBalance()).balance;
    expect(after.reserved_seconds).toBe(before.reserved_seconds);
    expect(after.available_seconds)
      .toBe(before.available_seconds - (expectedState === "result_ready" ? 60 : 0));
  }, 120_000);

  it("scheduled sweeper alerts on job failures since the last alert", async () => {
    const before = await counterValues(["jobs_failed", "jobs_failed_alerted"]);
    const unalerted = (before.jobs_failed ?? 0) - (before.jobs_failed_alerted ?? 0);
    expect(unalerted).toBeGreaterThan(0);
    const alertsBefore = pushoverAlerts.length;

    const ctx = createExecutionContext();
    const worker = new RemoteTranscriptionWorker(ctx, env);
    await worker.scheduled(createScheduledController());
    await waitOnExecutionContext(ctx);

    const alert = pushoverAlerts
      .slice(alertsBefore)
      .find(({ message }) => message?.includes("failed_jobs="));
    expect(alert.message).toContain(`failed_jobs=${unalerted} `);
    const after = await counterValues(["jobs_failed", "jobs_failed_alerted"]);
    expect(after.jobs_failed_alerted).toBe(after.jobs_failed);

    // The marker advanced: a second sweep carries no new failures.
    const repeatCtx = createExecutionContext();
    await new RemoteTranscriptionWorker(repeatCtx, env).scheduled(
      createScheduledController(),
    );
    await waitOnExecutionContext(repeatCtx);
    for (const { message } of pushoverAlerts.slice(alertsBefore + 1)) {
      expect(message).toContain("failed_jobs=0 ");
    }
  });
});
