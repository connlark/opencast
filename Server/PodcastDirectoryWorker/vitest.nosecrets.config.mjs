// Missing-secret lane: the flag is on but no Podcast Index credentials
// are bound, proving the worker answers 503 rather than calling
// upstream unauthenticated.
import { cloudflareTest } from "@cloudflare/vitest-plugin";
import { defineConfig } from "vitest/config";
import { plainWasmImport } from "../vitest-plain-wasm-import.mjs";

export default defineConfig({
  plugins: [
    plainWasmImport(),
    cloudflareTest({
      wrangler: { configPath: "./wrangler.toml" },
    }),
  ],
  test: {
    include: ["test/nosecrets/*.spec.mjs"],
  },
});
