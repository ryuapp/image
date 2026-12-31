import { crc32, inflateSync } from "node:zlib";

import { assert, test } from "vite-plus/test";

import { Image } from "../src/js/index.js";
import worker from "../src/js/worker.js";
import { byteStream } from "./bytes.ts";
import { createCodec } from "./codec.ts";
import { samplePng, fixture, readPixels } from "./pixels.ts";
import { sha256 } from "./sha256.ts";

test("streaming PNG retains packed samples and converts 16-bit inputs to RGBA8", async () => {
  using images = new Image();
  for (const [color, channels] of [
    [0, 1],
    [2, 3],
    [4, 2],
    [6, 4],
  ] as const) {
    const data = Uint8Array.from({ length: 37 * 11 * channels * 2 }, (_, i) => (i >> 1) * 47);
    const input = samplePng({ width: 37, height: 11, data }, { color, depth: 16 });
    const output = await images.input(byteStream(input)).output({ format: "png" });
    const result = await readPixels(output);
    for (let i = 0; i < 37 * 11; i++) {
      const p = i * channels * 2;
      const rgb = channels < 3 ? [data[p], data[p], data[p]] : [data[p], data[p + 2], data[p + 4]];
      const alpha = channels % 2 ? 255 : data[p + channels * 2 - 2];
      assert.deepEqual([...result.data.subarray(i * 4, i * 4 + 4)], [...rgb, alpha]);
    }
  }
  const input = samplePng(
    { width: 3, height: 2, data: Uint8Array.of(0x18, 0xe4) },
    {
      color: 3,
      depth: 2,
      palette: Uint8Array.of(1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12),
      trns: Uint8Array.of(0, 42),
    },
  );
  const output = await images.input(byteStream(input)).output({ format: "png" });
  assert.deepEqual(
    [...(await readPixels(output)).data],
    [1, 2, 3, 0, 4, 5, 6, 42, 7, 8, 9, 255, 10, 11, 12, 255, 7, 8, 9, 255, 4, 5, 6, 42],
  );
});

test("PNG CRC matches zlib across unaligned chunks and all sixteen-byte tails", () => {
  const bytes = Uint8Array.from({ length: 521 }, (_, i) => (i * 137) ^ (i >> 2));
  const codec = createCodec();
  codec.crcInit();
  const start = 30752;
  new Uint8Array(codec.memory.buffer, start, bytes.length).set(bytes);
  const expected = crc32(bytes);
  for (let offset = 0; offset <= bytes.length; offset++) {
    const crc = codec.crcUpdate(-1, start, offset);
    assert.strictEqual(
      ~codec.crcUpdate(crc, start + offset, bytes.length - offset) >>> 0,
      expected,
    );
  }
});

test("Deflate preserves block boundaries and codes with automatic compression", async () => {
  const codec = createCodec();
  const p = codec.input.value;
  const gap = codec.pngGap.value;
  const chunks = [];
  for (const length of [65533, 65534, 65535, 65536, 131071]) {
    const input = Buffer.from(
      Uint8Array.from({ length }, (_, i) => ((i * 73) ^ (i >> 7) ^ (i >> 9)) & 31),
    );
    codec.prepare(length + gap);
    new Uint8Array(codec.memory.buffer, p + gap, length).set(input);
    const size = codec.pngDeflate(length);
    const stream = new Uint8Array(codec.memory.buffer, p, size);
    assert.deepEqual(inflateSync(stream), input);
    chunks.push(stream.slice());
  }
  assert.strictEqual(
    await sha256(chunks),
    "79432b6b612bbdc91c892fc2e84324fe22ca78973d20d59757368ce9a685fa56",
  );
});

test("Mixed literal groups retain partial bytes across block and code-length boundaries", () => {
  const codec = createCodec();
  const p = codec.input.value;
  const gap = codec.pngGap.value;
  // Mix runs of one-bit codes with groups of four rare symbols.
  const input = Buffer.alloc(65535 * 2 + 7);
  for (let i = 0; i < 2; i++) {
    const start = i * 65535;
    input.fill(1, start + 32768, start + 49152);
    for (let j = 0; j < 128; j++) input[start + 49152 + j] = j + 2;
  }
  codec.prepare(gap + input.length);
  new Uint8Array(codec.memory.buffer, p + gap, input.length).set(input);
  const length = codec.pngDeflate(input.length);
  assert.deepEqual(inflateSync(new Uint8Array(codec.memory.buffer, p, length)), input);
});

test("Grayscale bit depth ignores bytes beyond the last pixel", () => {
  const codec = createCodec();
  const p = codec.input.value;
  codec.prepare(64);
  const bytes = new Uint8Array(codec.memory.buffer, p, 64);
  for (let n = 1; n <= 8; n++) {
    bytes.fill(1);
    bytes.fill(255, 0, n * 4);
    for (let v = 0; v < 256; v++) {
      bytes.fill(v, n * 4 - 4, n * 4 - 1);
      const depth = v % 17 ? 8 : v % 85 ? 4 : v % 255 ? 2 : 1;
      assert.strictEqual(codec.pngGrayDepth(p, n * 4), depth);
    }
  }
});

test("PNG channel detection and packing include the last partial SIMD group", () => {
  const codec = createCodec();
  const p = codec.input.value;
  codec.prepare(256);
  for (let pixels = 1; pixels <= 17; pixels++) {
    for (let n = 1; n <= 4; n++) {
      const rgba = new Uint8Array(codec.memory.buffer, p, 4 * pixels);
      const expected = [];
      for (let i = 0; i < pixels; i++) {
        const b = n >= 3 && i === pixels - 1 ? 93 : i;
        const a = n % 2 === 0 && i === pixels - 1 ? 128 : 255;
        rgba.set([i, i, b, a], i * 4);
        expected.push(...(n === 2 ? [i, a] : [i, i, b, a].slice(0, n)));
      }
      assert.strictEqual(codec.pngChannels(p, rgba.length), n);
      if (n < 4) codec.pngPack(pixels, 1, n, 8, Number(n === 1));
      assert.deepEqual(rgba.subarray(0, expected.length), Uint8Array.from(expected));
    }
  }
});

test("PNG bit packing keeps partial bytes local to each row", () => {
  const codec = createCodec();
  const p = codec.input.value;
  codec.prepare(512);
  const canvas = new Uint8Array(codec.memory.buffer, p, 512);
  for (const depth of [1, 2, 4, 8]) {
    for (const gray of [0, 1]) {
      for (let w = 1; w <= 19; w++) {
        const stride = Math.ceil((w * depth) / 8);
        const expected = new Uint8Array(stride * 5);
        canvas.fill(0xa5);
        for (let y = 0; y < 5; y++) {
          for (let x = 0; x < w; x++) {
            const sample = (x * 7 + y * 3) % (1 << depth);
            canvas[(y * w + x) * 4] = gray ? sample << (8 - depth) : sample;
            const i = y * stride + Math.floor((x * depth) / 8);
            expected[i] |= sample << (8 - depth - ((x * depth) % 8));
          }
        }
        codec.pngPack(w, 5, 1, depth, gray);
        assert.deepEqual(canvas.subarray(0, expected.length), expected);
        assert.strictEqual(canvas[w * 5 * 4], 0xa5);
      }
    }
  }
});

const format = "png";
function raw(width: number, height: number, pixel: (i: number) => number[]) {
  const data = new Uint8Array(width * height * 4);
  for (let i = 0; i < width * height; i++) data.set(pixel(i), i * 4);
  return { width, height, data };
}

test("automatic PNG packing preserves every channel, including hidden RGB and odd-width tails", async () => {
  for (const [colors, depth] of [
    [2, 1],
    [4, 2],
    [16, 4],
    [256, 8],
  ] as const) {
    for (const gray of [false, true] as const) {
      const input = raw(101, 31, (i: number) => {
        const v = (i % colors) * (255 / (colors - 1));
        return gray ? [v, v, v, 255] : [v, 19, 233, v];
      });
      const encoded = fixture(input, { format });
      assert.deepEqual([...encoded.slice(24, 26)], [depth, gray ? 0 : 3]);
      assert.deepEqual((await readPixels(byteStream(encoded))).data, input.data);
    }
  }
  for (const [type, pixel] of [
    [2, (i: number) => [i, i >> 8, 5, 255]],
    [4, (i: number) => [i, i, i, 77]],
    [6, (i: number) => [i, i >> 8, 5, i]],
  ] as const) {
    const input = raw(63, 83, pixel);
    const encoded = fixture(input, { format });
    assert.strictEqual(encoded[25], type);
    assert.deepEqual((await readPixels(byteStream(encoded))).data, input.data);
  }
});

test("Worker rejects removed PNG query parameters", async () => {
  const input = raw(137, 161, (i: number) => [i, i >> 8, i >> 2, 255]);
  const body = fixture(input, { format });
  for (const query of ["filter=4&compression=best", "filter=5", "compression=x"] as const) {
    const r = await worker.fetch(
      new Request("https://example.org/png?" + query, { method: "POST", body }),
    );
    assert.strictEqual(r.status, 400);
  }
});
