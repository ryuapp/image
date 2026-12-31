import { afterAll } from "vite-plus/test";

import instrumented from "../dist/wat-probes.wasm";
import unit from "../dist/wat-unit.wasm";
import imageModule from "../src/js/module.js";

// Keep module introspection on the production binary. Redirect only codec
// instantiation, including secondary instances used by tiled encoders.
const coverage = WebAssembly.Module.imports(instrumented).map(({ module, name }, i) => {
  if (module !== "coverage" || name !== String(i)) throw new Error("Unexpected coverage import");
  return new WebAssembly.Global({ value: "i32", mutable: true }, 0);
});
const imports = { coverage: Object.fromEntries(coverage.entries()) };
const original = WebAssembly.Instance;
WebAssembly.Instance = new Proxy(original, {
  construct(target, args) {
    if (args[0] === imageModule || args[0] === unit) return new target(instrumented, imports);
    return Reflect.construct(target, args);
  },
});
afterAll(async () => {
  WebAssembly.Instance = original;
  const words = Uint32Array.from(coverage, (g) => g.value);
  const res = await fetch("https://coverage.test/hits", { method: "POST", body: words });
  if (!res.ok) throw new Error("Failed to save WAT coverage");
});
