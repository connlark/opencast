// Kill-switch lane: the public flag is forced off and no Podcast Index
// credentials are bound, proving the worker fails closed before it can
// need them.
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
          PUBLIC_PODCAST_DIRECTORY_ENABLED: "false",
        },
      },
    }),
  ],
  test: {
    include: ["test/killswitch/*.spec.mjs"],
  },
});
