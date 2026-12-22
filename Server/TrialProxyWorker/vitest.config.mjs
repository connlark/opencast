import { readdirSync, readFileSync } from "node:fs";
import path from "node:path";
import {
  cloudflareTest,
  readD1Migrations,
} from "@cloudflare/vitest-plugin";
import { defineConfig } from "vitest/config";
import { plainWasmImport } from "../vitest-plain-wasm-import.mjs";

// The bundle build.rs embeds: the highest checked-in vN.json (the isolate has
// no filesystem, so the suite gets its version as a binding).
function embeddedBundleVersion() {
  const directory = path.join(
    import.meta.dirname,
    "../ModelGatewayWorker/manifests/analysis-policy",
  );
  const highest = readdirSync(directory)
    .map((name) => /^v(\d+)\.json$/.exec(name))
    .filter(Boolean)
    .reduce((best, match) => (Number(match[1]) > Number(best[1]) ? match : best));
  return JSON.parse(readFileSync(path.join(directory, highest[0]), "utf8")).bundle_version;
}

// Unfaked tests run on the real date and need open mode at the first price.
// Keep the spec's fixed dates far ahead too: one that matches the real day
// shares its counters, which the backstop test spends.
const FLIP = "2099-01-01T00:00:00Z";
const price = (effective_from, input_usd_per_million, output_usd_per_million) => ({
  model: "gemini-3.8-flash",
  effective_from,
  input_usd_per_million,
  output_usd_per_million,
  max_input_tokens: 1048576,
});

export default defineConfig(async () => {
  const migrations = await readD1Migrations(
    path.join(import.meta.dirname, "migrations"),
  );

  return {
    plugins: [
      plainWasmImport(),
      cloudflareTest({
        wrangler: { configPath: "./wrangler.toml" },
        miniflare: {
          bindings: {
            TEST_MIGRATIONS: migrations,
            TEST_BUNDLE_VERSION: embeddedBundleVersion(),
            TRIAL_MODE_STARTS_AT: FLIP,
            TRIAL_PRICE_TABLE: JSON.stringify([
              price("2026-01-01T00:00:00Z", 0.75, 3.75),
              price(FLIP, 1.5, 7.5),
            ]),
            TRIAL_BEARER_TOKEN: "integration-test-bearer-token",
            GEMINI_API_KEY: "integration-test-gemini-key",
          },
        },
      }),
    ],
    test: {
      include: ["test/trial.spec.mjs"],
      setupFiles: ["./test/apply-migrations.mjs"],
    },
  };
});
