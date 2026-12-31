import { assert, test } from "vite-plus/test";

import { fixture } from "./pixels.ts";
import { standalone } from "./standalone.ts";

function chunk(tag: string, data: Uint8Array) {
  const b = Buffer.alloc(8 + data.length + (data.length & 1));
  b.write(tag);
  b.writeUInt32LE(data.length, 4);
  b.set(data, 8);
  return b;
}
function riff(...chunks: Uint8Array[]) {
  const b = Buffer.concat([Buffer.from("RIFF....WEBP"), ...chunks]);
  b.writeUInt32LE(b.length - 8, 4);
  return b;
}
function canvas(w: number, h: number, flags = 0) {
  const b = Buffer.alloc(10);
  b[0] = flags;
  b.writeUIntLE(w - 1, 4, 3);
  b.writeUIntLE(h - 1, 7, 3);
  return chunk("VP8X", b);
}
const raw = {
  width: 2,
  height: 2,
  data: Uint8Array.from({ length: 16 }, (_, i) => (i % 4 === 3 ? 255 : 90)),
};
const lossless = fixture(raw, { quality: 100 }).subarray(12);
const lossy = fixture(raw, { quality: 80 }).subarray(12);
function frame(data: Uint8Array, x = 0) {
  const b = Buffer.alloc(16);
  b[0] = x;
  b[6] = 1;
  b[9] = 1;
  return chunk("ANMF", Buffer.concat([b, data]));
}
const anim = chunk("ANIM", Buffer.of(30, 20, 10, 255, 0, 0));
const animated = canvas(2, 2, 2);
test("WebP composites the first frame on a BGRA background with optional padding", () => {
  const { convert, p, codec } = standalone();
  for (const w of [2, 4]) {
    assert.equal(convert(riff(canvas(w, 2, 2), anim, frame(lossless))), w * 8);
    const out = new Uint8Array(codec.memory.buffer, p, w * 8);
    assert.deepEqual(out.slice(0, 8), raw.data.slice(0, 8));
    if (w === 4) assert.deepEqual([...out.slice(8, 12)], [10, 20, 30, 255]);
  }
  assert.equal(convert(riff(canvas(2, 2, 8), lossless, chunk("EXIF", Buffer.alloc(10)))), 16);
});
test("WebP validates RIFF sizes, nested chunks and animation constraints", () => {
  const { convert } = standalone();
  const noImage = chunk("note", Buffer.alloc(6));
  const wrongForm = riff(noImage);
  wrongForm.write("WAVE", 8);
  assert.equal(convert(wrongForm), -415);
  const wrongLength = riff(noImage);
  wrongLength.writeUInt32LE(52, 4);
  assert.equal(convert(wrongLength), -400);
  assert.equal(convert(riff(chunk("VP8L", Buffer.of(47, 255, 255, 255, 15, 0)))), -413);
  assert.equal(convert(riff(canvas(3000, 3000, 2), anim, frame(lossless))), -413);
  const alpha = chunk("ALPH", Buffer.of(0, 1, 2, 3, 4));
  const truncated = chunk("note", Buffer.alloc(7)).subarray(0, -1);
  const nested = chunk("note", Buffer.alloc(6));
  nested.writeUInt32LE(99, 4);
  const invalid = [
    riff(noImage),
    riff(noImage, Buffer.of(0)),
    riff(truncated),
    riff(noImage, canvas(2, 2)),
    riff(animated),
    riff(anim),
    riff(frame(lossless)),
    riff(animated, anim, frame(lossless, 1)),
    riff(animated, anim, frame(canvas(2, 2))),
    riff(animated, anim, frame(nested)),
    riff(alpha, alpha),
    riff(alpha, lossless),
    riff(lossless, lossless),
    riff(canvas(3, 2), lossless),
    riff(chunk("VP8L", Buffer.alloc(5))),
    riff(chunk("VP8 ", Buffer.alloc(10))),
    riff(chunk("VP8 ", Buffer.alloc(11, 1))),
    riff(chunk("VP8 ", Buffer.alloc(11))),
    riff(chunk("ALPH", Buffer.of(0, 1)), lossy),
    riff(chunk("ALPH", Buffer.of(2, 1)), lossy),
  ];
  for (const b of invalid) assert.throws(() => convert(b), WebAssembly.RuntimeError);
});
test("VP8 alpha reconstructs horizontal, vertical and gradient residuals", () => {
  const { convert, codec, p, put, call } = standalone();
  for (const [filter, expected] of [
    [0, [10, 5, 2, 1]],
    [1, [10, 15, 12, 13]],
    [2, [10, 15, 12, 16]],
    [3, [10, 15, 12, 18]],
  ] as const) {
    const alpha = chunk("ALPH", Buffer.of(filter << 2, 10, 5, 2, 1));
    assert.equal(convert(riff(canvas(2, 2, 16), alpha, lossy)), 16);
    const data = new Uint8Array(codec.memory.buffer, p, 16);
    assert.deepEqual([...data.filter((_, i) => i % 4 === 3)], [...expected]);
  }
  assert.throws(() => call("alphaFlags", put(Buffer.of(0)), 3, 4), WebAssembly.RuntimeError);
  for (const reserved of [2, 32, 64, 128])
    assert.throws(
      () => call("alphaFlags", put(Buffer.of(reserved)), 5, 4),
      WebAssembly.RuntimeError,
    );
});
test("VP8 partition setup validates strip geometry and the first partition boundary", () => {
  const { put, call } = standalone();
  for (const [size, w, h, strip] of [
    [9, 2, 2, 2],
    [12, 0, 1, 1],
    [12, 2, 1, 2],
    [12, 2, 2, 2],
  ]) {
    put(Buffer.alloc(12));
    assert.throws(() => call("vpPrepare", size, w, h, strip, 0), WebAssembly.RuntimeError);
  }
  put(Buffer.of(0xf0, 255, 255, 0, 0, 0, 0, 0, 0, 0));
  assert.throws(() => call("vpPrepare", 10, 2, 2, 2, 0), WebAssembly.RuntimeError);
});
