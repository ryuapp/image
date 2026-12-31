import { expect, test } from "vite-plus/test";

import { standalone } from "./standalone.ts";

test("rejects impossible allocations and out-of-range encoder arguments", () => {
  const { call, p } = standalone();
  for (const [name, ...args] of [
    ["prepare", 64 << 20],
    ["deflate", p - 1, 1],
    ["deflate", p, 33619969],
    ["inflate", 5, 1],
    ["inflate", 6, 50331649],
    ["inflateStep", 131073, 0],
    ["boxFilter", 1, 1, 251, 0],
    ["blurImage", 1, 1, 0, 0, 0],
    ["smartOffset", 0, 1, 0, 1, 1],
    ["smartOffset", 1, 1, 0, 1, 2],
    ["drawImage", p, p, 1, 1, 0, 1, 0, 0, 1, 0, 0],
    ["decodeVP8L", 104857601, 1, 1],
    ["decodeVP8L", 1, 16385, 1],
    ["decodeVP8L", 1, 16000, 16000],
    ["nextVP8L"],
  ] as const)
    expect(() => call(name, ...args)).toThrow(WebAssembly.RuntimeError);
  for (const [w, h, tw, th] of [
    [1, 1, 0, 1],
    [257, 1, 1, 1],
    [23, 23, 1, 1],
  ])
    expect(call("avifGrid", w, h, tw, th, 0, 1)).toBe(0);
  expect(call("encodeAvif", 4097, 1, 80)).toBe(-413);
  expect(call("encodeAvif", 2049, 2049, 80)).toBe(-413);
  expect(call("encodeAvif", 1, 1, 101)).toBe(-400);
});
test("AVIF grid descriptors do not consume tile lengths at the directory limit", () => {
  const { call, codec, p } = standalone();
  const sizes = new Uint32Array(codec.memory.buffer, p, 1024);
  for (let i = 0; i < sizes.length; i++) sizes[i] = i + 1;
  for (const alpha of [0, 1]) {
    const length = call("avifGrid", 4096, 32, 16, 16, alpha, 1);
    const header = new DataView(codec.memory.buffer, p + sizes.byteLength, length);
    // The item location box follows ftyp and the metadata preamble.
    expect(header.getUint32(91)).toBe(0x696c6f63);
    const items = header.getUint16(101);
    expect(items).toBe(513 * (1 + alpha));
    let offset = length;
    let tile = 0;
    for (let i = 0; i < items; i++) {
      const pos = 103 + i * 14;
      const grid = i % 513 === 0;
      expect(header.getUint16(pos)).toBe(i + 1);
      expect(header.getUint32(pos + 6)).toBe(grid ? length - 8 : offset);
      expect(header.getUint32(pos + 10)).toBe(grid ? 8 : tile + 1);
      if (!grid) offset += ++tile;
    }
    expect(tile).toBe(512 * (1 + alpha));
  }
});

test("preserves the source for transparent and out-of-frame tiles", () => {
  const { call, p, put, codec } = standalone();
  const bytes = new Uint8Array(codec.memory.buffer, p, 4);
  put(new Uint8Array([20, 45, 180, 255, 20, 30, 40, 0]));
  for (const [x, y] of [
    [1, 0],
    [0, -1],
    [0, 0],
  ]) {
    call("drawImage", p, p + 4, 1, 1, 1, 1, x, y, 1, 0, 0);
    expect([...bytes]).toEqual([20, 45, 180, 255]);
  }
  expect(call("boxFilter", 1, 1, 0, 0)).toBe(p);
  const out = call("blurImage", 1, 1, 1, 0, 0);
  expect(new Uint8Array(codec.memory.buffer, out, 4)).toEqual(bytes);
});
test("averages all four ink channels and clamps thin resizes", () => {
  const { call, p, put, codec } = standalone();
  put(new Uint8Array([10, 20, 30, 0, 30, 40, 50, 240]));
  call("areaFrom", p, p + 8, 2, 1, 1, 1, 1, 1, 0, 0, 1);
  expect([...new Uint8Array(codec.memory.buffer, p + 8, 4)]).toEqual([20, 30, 40, 120]);
  call("fitImage", p, 1, 100, 1, 1, 0, 0, 0.5, 0.5);
  expect([...new Uint32Array(codec.memory.buffer, p, 4)]).toEqual([1, 1, 1, 1]);
});
test("trim resolves matching right and bottom corners and breaks ties", () => {
  const { call, p, codec } = standalone();
  const corners = new Uint32Array(codec.memory.buffer, p, 4);
  for (const [c, d, expected] of [
    [2, 3, 2],
    [3, 3, 3],
    [3, 4, 1],
  ]) {
    corners.set([1, 2, c, d].map((x) => 0xff000000 + x));
    expect(call("trimBackground", 2, 2) >>> 0).toBe(0xff000000 + expected);
  }
});
test("centers a blank crop and maps transparent GIF pixels to index zero", () => {
  const { call, codec } = standalone();
  expect(call("smartOffset", 24, 24, 0, 24, 12)).toBe(6);
  const bytes = new Uint8Array(codec.memory.buffer);
  bytes[163843] = 127;
  bytes[65536] = 99;
  expect(call("gifColors", 1, 1)).toBe(1);
  expect(bytes[65536]).toBe(0);
});
test("GIF dictionary expansion cannot cross the frame boundary", () => {
  const { call, codec, gifRaster, p: input, put } = standalone();
  // clear, literal 0, next code 6, then dictionary code 6
  const p = put(new Uint8Array([0x84, 0x0d]), 1024);
  for (const limit of [2, 4]) {
    call("gifInit", 2);
    expect(call("gifRead", p, p + 2, gifRaster + limit)).toBe(-1);
  }
  // Same codes plus EOI. The final dictionary entry fills the raster exactly.
  const at = put(new Uint8Array([0x84, 0x5d]), input + 65536 - 2);
  const pixels = new Uint8Array(codec.memory.buffer, gifRaster, 6);
  pixels.fill(255);
  call("gifInit", 2);
  expect(call("gifRead", at, at + 2, gifRaster + 5)).toBe(1);
  expect([...pixels]).toEqual([0, 0, 0, 0, 0, 255]);
});
test("rejects duplicate VP8L subtract-green transforms", () => {
  const { call, put } = standalone();
  put(new Uint8Array([0b101101]));
  expect(() => call("decodeVP8L", 1, 1, 1)).toThrow(WebAssembly.RuntimeError);
});
test("JPEG quantization steps never increase with quality", () => {
  const { call, codec } = standalone();
  let previous = new Uint8Array(128).fill(255);
  for (let quality = 1; quality <= 100; quality++) {
    call("jpegQuality", quality);
    const steps = new Uint8Array(codec.memory.buffer, 7000, 128).slice();
    expect(steps.every((step, i) => step > 0 && step <= previous[i])).toBe(true);
    previous = steps;
  }
  expect(previous.every((step) => step === 1)).toBe(true);
});

test("JPEG quality zero is clamped to one", () => {
  const { call, codec } = standalone();
  function quantization(q: number) {
    call("jpegQuality", q);
    expect(call("jpegBand", 1, 1, q, 3)).toBe(1);
    return new Uint8Array(codec.memory.buffer, 0, 32768).slice();
  }
  expect(quantization(0)).toEqual(quantization(1));
});
test("rejects invalid PNG records and skips empty Adam7 passes", () => {
  const { call, put, p, codec } = standalone();
  put(new Uint8Array([128, 0, 0, 0]));
  expect(() => call("pngKind", p)).toThrow(WebAssembly.RuntimeError);
  expect(call("pngPass", 2, 1, 1, 8)).toBe(0);
  const view = new DataView(codec.memory.buffer, p);
  for (const [i, v] of [5000, 5000, 99000, 500, 500, 99000, 500, 500].entries())
    view.setUint32(4 * i, v);
  expect(call("pngColor", 0, 0, p, 0, 0)).toBe(-1);
});
test("inflater rejects reserved fixed codes and extra trailing bytes", () => {
  const { codec, call, put } = standalone();
  for (const block of [
    [0x1b, 3],
    [3, 0x3e],
    [3, 0, 0],
  ]) {
    const bytes = new Uint8Array([0x78, 1, ...block, 0, 0, 0, 1]);
    put(bytes, codec.inflateInput.value);
    expect(() => codec.inflate(bytes.length, 0)).toThrow(WebAssembly.RuntimeError);
  }
  call("inflateStart");
  put(new Uint8Array([0x78, 1, 3, 0]), codec.inflateInput.value);
  expect(() => call("inflateStep", 4, 1)).toThrow(WebAssembly.RuntimeError);
});
test("PNG palette probing falls back after eight hash collisions", () => {
  const { codec, p, call } = standalone();
  const pixels = new Uint32Array(codec.memory.buffer, p, 9);
  for (let i = 0, n = 0; n < 9; i++) if (Math.imul(i, 0x9e3779b1) >>> 20 === 0) pixels[n++] = i;
  expect(call("pngPalette", p, 36, 256)).toBe(-32);
});
test("JPEG scan rejects misplaced EOB runs, excessive zero runs and missing area rows", () => {
  const { codec, call, p, put } = standalone();
  const view = new DataView(codec.memory.buffer);
  const descriptor = new Uint32Array(codec.memory.buffer, codec.testJpegScanPlanes(), 6);
  descriptor.set([p + 512, 2, 1, 1, 0, 7]);
  const lastTable = 8192 + 7 * 2560;
  view.setUint16(8192 + 400, 1, true);
  const scan = (start: number, end: number) =>
    codec.jpegScan(0, 5, 2, 1, 1, 1, start, end, 0, 0, 8, 0, 0);
  put(Uint8Array.of(0, 255, 255, 208, 0));
  view.setUint16(lastTable + 400, 1, true);
  descriptor[5] = 8;
  expect(() => scan(0, 63)).toThrow(WebAssembly.RuntimeError);
  descriptor[5] = 7;
  expect(scan(0, 63)).toBe(5);
  view.setUint16(lastTable + 400, 0x1001, true);
  expect(() => scan(0, 63)).toThrow(WebAssembly.RuntimeError);
  expect(() => scan(1, 63)).toThrow(WebAssembly.RuntimeError);
  view.setUint16(lastTable + 400, 0xf001, true);
  expect(() => scan(1, 10)).toThrow(WebAssembly.RuntimeError);
  expect(() => call("jpegBandArea", p, p + 256, 2, 4, 1, 2, 1, 0, 1)).toThrow(
    WebAssembly.RuntimeError,
  );
});
test("VP8 wraps even-sized alpha planes with a zero pad byte", () => {
  const { codec, p } = standalone();
  const n = codec.encodeVP8(2, 1, 50, 0, 0);
  const out = new Uint8Array(codec.memory.buffer, p + 8, n);
  expect(String.fromCharCode(...out.slice(30, 34))).toBe("ALPH");
  expect([...out.slice(38, 42)]).toEqual([0, 0, 0, 0]);
});
test("streaming inflate rejects data beyond the final checksum", () => {
  const { call, put, codec } = standalone();
  call("inflateStart");
  put(Uint8Array.of(120, 1, 1, 0, 0, 255, 255, 0, 0, 0, 1, 0, 0), codec.inflateInput.value);
  expect(() => call("inflateStep", 13, 0)).toThrow(WebAssembly.RuntimeError);
});
test("JPEG restart markers are checked when resuming from a checkpoint", () => {
  const { codec, call, p, put } = standalone();
  // Checkpoint for a second MCU immediately after a restart interval.
  const state = new Uint32Array(codec.memory.buffer, 29200, 48);
  state.set([p + 512, 2, 1, 1, 0, 4]);
  state[(29364 - 29200) / 4] = 1;
  state[(29360 - 29200) / 4] = 1;
  call("jpegBandScan", 0, 1);
  put(Uint8Array.of(0xfe, 208, 0));
  expect(() => codec.jpegScan(0, 3, 2, 1, 1, 1, 0, 63, 0, 0, 8, 1, 0)).toThrow(
    WebAssembly.RuntimeError,
  );
});
test("wide VP8 frames spill the partial macroblock row past the inline mode table", () => {
  const { codec, p } = standalone();
  const w = 16000,
    h = 257;
  codec.prepare(w * h * 4);
  new Uint32Array(codec.memory.buffer, p, w * h).fill(0xff123456);
  const n = codec.encodeVP8(w, h, 50, 0, 0);
  expect(n).toBeGreaterThan(30);
  const frame = new DataView(codec.memory.buffer, p + w * h * 4, n);
  expect(frame.getUint16(26, true)).toBe(w);
  expect(frame.getUint16(28, true)).toBe(h);
});
