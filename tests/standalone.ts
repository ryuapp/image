import { createCodec } from "./codec.ts";

// Exercise the binary API directly, including checks that the stream API
// normally performs before passing a record to Wasm.
export function standalone() {
  const codec = createCodec();
  codec.prepare(2 << 20);
  const p = codec.input.value;
  // The sub-block window, dictionary and padding precede the decoder
  // raster in src/wasm/layout.waz.
  const gifRaster = p + 65536 + 32768 + 64;
  function put(bytes: Uint8Array, at = p) {
    new Uint8Array(codec.memory.buffer, at, bytes.length).set(bytes);
    return at;
  }
  function call(name: "readerFinish", ...args: number[]): [number, number, number];
  function call(name: string, ...args: number[]): number;
  function call(name: string, ...args: number[]): number | [number, number, number] {
    const fn = Reflect.get(codec, name);
    if (typeof fn !== "function") throw new Error("Missing Wasm export " + name);
    return fn(...args);
  }
  function convert(bytes: Uint8Array, w = 0, h = 0, fmt = 0, q = 85) {
    codec.prepare(bytes.length);
    put(bytes);
    return codec.convert(bytes.length, w, h, fmt, q);
  }
  return { codec, p, gifRaster, put, call, convert };
}
