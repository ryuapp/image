import checked from "../dist/wat-asan.wasm";
import sites from "../dist/wat-asan.wasm.json" with { type: "json" };

export function checkedInstance(
  Instance: typeof WebAssembly.Instance,
  report: (message: string) => void,
) {
  function fault(
    id: number,
    write: number,
    address: bigint,
    n: number,
    start: number,
    len: number,
    kind: number,
  ): never {
    const op = write ? "WRITE" : "READ";
    const range =
      kind === 2
        ? "poisoned memory"
        : (kind === 3 ? "released arena" : kind === 1 ? "buffer" : "reservation") +
          " [" +
          (start >>> 0) +
          ", " +
          ((start >>> 0) + (len >>> 0)) +
          ")";
    const message = `WAT ASan: ${op} ${n >>> 0} bytes at ${address}, ${range} in ${sites[id]}`;
    report(message);
    throw new WebAssembly.RuntimeError(message);
  }
  return new Instance(checked, { asan: { fault } });
}

// The codec uses arenas rather than malloc/free. Tests explicitly mark
// gaps and released ranges that cannot be inferred from a reserve call.
export function poison(
  instance: WebAssembly.Instance,
  start: number,
  size: number,
  blocked = true,
) {
  const { __shadow: shadow, memory } = instance.exports;
  if (!(shadow instanceof WebAssembly.Memory) || !(memory instanceof WebAssembly.Memory))
    throw new Error("Expected WAT ASan instance");
  if (
    !Number.isSafeInteger(start) ||
    !Number.isSafeInteger(size) ||
    start < 0 ||
    size < 0 ||
    start + size > memory.buffer.byteLength
  )
    throw new RangeError("Invalid poison range");
  if (!shadow.buffer.byteLength) shadow.grow(121);
  const bits = new Uint8Array(shadow.buffer);
  for (let p = start; p < start + size; p++) {
    const mask = 1 << (p & 7);
    if (blocked) bits[p >>> 3] |= mask;
    else bits[p >>> 3] &= ~mask;
  }
}
