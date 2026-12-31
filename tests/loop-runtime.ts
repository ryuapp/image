import loops from "../dist/wat-loops.wasm";
import meta from "../dist/wat-loops.wasm.json" with { type: "json" };

const { sites } = meta;
export const original = WebAssembly.Instance;
export function counters() {
  const peaks = sites.map(() => new WebAssembly.Global({ value: "i32", mutable: true }, 0));
  const faults: string[] = [];
  function stop(id: number, n: number): never {
    const message = `Loop limit exceeded at ${sites[id]} after ${n >>> 0} iterations`;
    if (faults.length < 10) faults.push(message);
    throw new WebAssembly.RuntimeError(message);
  }
  const imports = { loops: { stop }, peaks: Object.fromEntries(peaks.entries()) };
  return {
    create: () => new original(loops, imports),
    faults,
    values: () => Uint32Array.from(peaks, (g) => g.value),
  };
}
export const suite = counters();
