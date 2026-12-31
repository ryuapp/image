import { afterAll } from "vite-plus/test";

import unit from "../dist/wat-unit.wasm";
import imageModule from "../src/js/module.js";
import { original, suite } from "./loop-runtime.ts";

WebAssembly.Instance = new Proxy(original, {
  construct(target, args) {
    if (args[0] === imageModule || args[0] === unit) return suite.create();
    return Reflect.construct(target, args);
  },
});
afterAll(async () => {
  WebAssembly.Instance = original;
  // Invalid-image assertions must never swallow an iteration limit.
  if (suite.faults.length) throw new Error(suite.faults.join("\n"));
  const response = await fetch("https://coverage.test/hits", {
    method: "POST",
    body: suite.values(),
  });
  if (!response.ok) throw new Error("Failed to save loop counters");
});
