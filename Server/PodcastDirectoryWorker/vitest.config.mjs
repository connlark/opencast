import { cloudflareTest } from "@cloudflare/vitest-plugin";
import { defineConfig } from "vitest/config";
import { plainWasmImport } from "../vitest-plain-wasm-import.mjs";

export default defineConfig({
  plugins: [
    plainWasmImport(),
    cloudflareTest({
      wrangler: { configPath: "./wrangler.toml" },
      miniflare: {
        bindings: {
          PODCAST_INDEX_API_KEY: "integration-test-api-key",
          PODCAST_INDEX_API_SECRET: "integration-test-api-secret",
        },
      },
    }),
  ],
  test: {
    include: ["test/*.spec.mjs"],
    testTimeout: 30_000,
  },
});
