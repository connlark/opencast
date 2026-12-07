import path from "node:path";

// The vitest pool cannot load a source-phase wasm import; the default import
// yields the same compiled module.
const SOURCE_IMPORT = /import source ([\w$]+) from\s*"\.\/index_bg\.wasm";/g;

export function plainWasmImport() {
  let entry;
  return {
    name: "plain-wasm-import",
    enforce: "pre",
    configResolved(config) {
      entry = path.resolve(config.root, "build/index.js");
    },
    transform(code, id) {
      if (id.split("?")[0] !== entry) return null;
      const found = code.match(SOURCE_IMPORT)?.length ?? 0;
      if (found !== 1) {
        throw new Error(`${entry}: expected one source-phase import of ./index_bg.wasm, found ${found}`);
      }
      return { code: code.replace(SOURCE_IMPORT, 'import $1 from "./index_bg.wasm";'), map: null };
    },
  };
}
