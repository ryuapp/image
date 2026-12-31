import { afterAll } from "vite-plus/test";

import unit from "../dist/wat-unit.wasm";
import imageModule from "../src/js/module.js";
import { checkedInstance } from "./asan.ts";

const original = WebAssembly.Instance;
const faults = new Set<string>();
WebAssembly.Instance = new Proxy(original, {
  construct(target, args) {
    if (args[0] === imageModule || args[0] === unit)
      return checkedInstance(target, (message) => {
        if (faults.size < 10) faults.add(message);
      });
    return Reflect.construct(target, args);
  },
});
afterAll(() => {
  WebAssembly.Instance = original;
  // Even an expected invalid-image exception must not hide a memory fault.
  if (faults.size) throw new Error([...faults].join("\n"));
});
