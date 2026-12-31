import { assert, test } from "vite-plus/test";

import { byteStream, type Bytes } from "./bytes.ts";
import { createCodec } from "./codec.ts";
import { outputBytes } from "./output.ts";
import { scanJpeg, collect, encodeJpeg, encodePng, fixture, readPixels } from "./pixels.ts";
import { takeResident } from "./reference/encode.js";
import { sha256 } from "./sha256.ts";
const basis = Float64Array.from({ length: 64 }, (_, i) => {
  const frequency = i >> 3;
  return frequency
    ? Math.cos(((2 * (i % 8) + 1) * frequency * Math.PI) / 16) / 2
    : Math.SQRT1_2 / 2;
});
import { type OutputOptions, Image } from "../src/js/index.js";
import { decodeImage } from "./reference/decoder.js";

test("JPEG SIMD output matches separable scalar IDCT including rounding and clipping", () => {
  const codec = createCodec();
  const p = codec.input.value;
  codec.prepare(128);
  const memory = codec.memory.buffer;
  new Float64Array(memory, 5000, 64).set(basis);
  const quant = new Uint16Array(memory, 7000, 64);
  const coeff = new Int16Array(memory, p, 64);
  const tmp = new Float64Array(64);
  const expected = new Uint8Array(64);
  for (let block = 0; block < 32; block++) {
    for (let i = 0; i < 64; i++) {
      quant[i] = 1 + ((i + block) % 12);
      coeff[i] =
        block < 4 ? (i ? 0 : [-1024, -2, 4, 1023][block]) : ((i * 73 + block * 31) % 97) - 48;
    }
    for (let i = 0; i < 64; i++) {
      let sum = 0;
      for (let k = 0; k < 8; k++) {
        const j = (i & ~7) + k;
        sum += coeff[j] * quant[j] * basis[8 * k + (i & 7)];
      }
      tmp[i] = sum;
    }
    for (let i = 0; i < 64; i++) {
      let sum = 128;
      for (let k = 0; k < 8; k++) sum += tmp[8 * k + (i & 7)] * basis[8 * k + (i >> 3)];
      expected[i] = Math.max(0, Math.min(255, Math.round(sum)));
    }
    codec.jpegIDCT(p, 1, 0, 0);
    assert.deepEqual(new Uint8Array(memory, p, 64), expected);
  }
});

test("reduced JPEG IDCT packs odd block grids in place without changing samples", () => {
  const codec = createCodec();
  const p = codec.input.value;
  const cols = 11,
    rows = 9,
    count = cols * rows;
  codec.prepare(count * 128);
  const memory = codec.memory.buffer;
  new Uint16Array(memory, 7000, 64).fill(3);
  const coefficients = Int16Array.from({ length: count * 64 }, (_, i) => ((i * 23) % 127) - 63);
  const blocks = new Int16Array(memory, p, coefficients.length);
  const pixels = new Uint8Array(memory, p, count * 128);
  for (const shift of [1, 2, 3]) {
    const divisor = 1 << shift;
    const side = 8 / divisor;
    new Float64Array(memory, 5000, 64).set(
      basis.map((v, i) =>
        i < 8 ? v : Math.cos(((2 * (i % 8) + 1) * divisor * (i >> 3) * Math.PI) / 16) / 2,
      ),
    );
    blocks.set(coefficients);
    codec.jpegIDCT(p, count, shift, 0);
    const separate = pixels.slice();
    blocks.set(coefficients);
    codec.jpegIDCT(p, count, shift, cols);
    for (let y = 0; y < rows * side; y++) {
      for (let x = 0; x < cols * side; x++) {
        const block = Math.floor(y / side) * cols + Math.floor(x / side);
        const tile = (y >> 3) * Math.ceil(cols / divisor) + (x >> 3);
        assert.strictEqual(
          pixels[tile * 128 + (y % 8) * 8 + (x % 8)],
          separate[block * 128 + (y % side) * 8 + (x % side)],
        );
      }
    }
  }
});

test("JPEG tiles feed VP8 without an RGBA frame and match the pixel encoder", async () => {
  const image = new Image();
  const codec = createCodec();
  for (const [width, height] of [
    [1, 1],
    [8, 9],
    [17, 31],
    [32, 16],
    [47, 35],
  ] as const) {
    const data = Uint8Array.from({ length: width * height * 4 }, (_, i) =>
      i % 4 === 3 ? 255 : (i * 67 + (i >> 3) * 17) & 255,
    );
    for (const pixels of [
      data,
      data.map((_v, i) => (i % 4 === 3 ? 255 : data[i & ~3])),
      data.map((_v, i) =>
        i % 4 === 0 ? 255 : i % 4 === 2 ? (Math.floor(i / (width * 4)) & 1) * 255 : 0,
      ),
      data.map((_v, i) => (i % 4 === 0 ? 255 : 32)),
    ] as const) {
      const jpeg = fixture({ width, height, data: pixels }, { format: "jpeg" });
      const tiles = await decodeImage(jpeg, { codec, vp8: true });
      const length = Math.ceil(width / 16) * Math.ceil(height / 16) * 384;
      assert.strictEqual(takeResident(tiles), length);
      const size = codec.encodeVP8(width, height, 25, 0, length);
      const packed = new Uint8Array(codec.memory.buffer, codec.input.value + length, size);
      const rgba = await readPixels(byteStream(jpeg));
      const expected = fixture(rgba, { format: "webp", quality: 80 });
      assert.deepEqual(packed, expected);
      const stream = await image.input(byteStream(jpeg)).output({ format: "webp", quality: 80 });
      assert.deepEqual(await new Response(stream).bytes(), expected);
    }
  }
});

test("JPEG tiles match RGBA across WebP strips, partial edges and instance reuse", async () => {
  using image = new Image();
  for (const [width, height] of [
    [385, 513],
    [53, 71],
    [9, 17],
  ] as const) {
    const data = Uint8Array.from({ length: width * height * 4 }, (_, i) =>
      i % 4 === 3 ? 255 : (i * 17 + (i >> 5)) & 255,
    );
    const jpeg = fixture({ width, height, data }, { format: "jpeg" });
    for (const input of [jpeg, scanJpeg(width, height)]) {
      const png = await new Response(
        await image.input(byteStream(input)).output({ format: "png" }),
      ).bytes();
      const webp = async (src: Bytes) =>
        new Response(
          await image.input(byteStream(src)).output({ format: "webp", quality: 80 }),
        ).bytes();
      assert.deepEqual(await webp(input), await webp(png));
      if (height > 128) {
        for (const target of [Math.ceil(width / 2), Math.ceil(width / 2) - 1]) {
          const resize = () => image.input(byteStream(input)).transform({ width: target });
          const resized = await new Response(await resize().output({ format: "png" })).bytes();
          const direct = await resize().output({ format: "webp", quality: 80 });
          assert.deepEqual(await new Response(direct).bytes(), await webp(resized));
        }
      }
    }
  }
});

test("AVIF cells and JXL groups outlive partial JPEG windows", async () => {
  using image = new Image();
  const width = 269;
  const height = 519;
  const data = Uint8Array.from({ length: width * height * 4 }, (_, i) =>
    i % 4 === 3 ? 255 : (i * 13 + (i >> 6)) & 255,
  );
  const jpeg = fixture({ width, height, data }, { format: "jpeg" });
  for (const target of [width, Math.ceil(width / 2)]) {
    const resize = () => image.input(byteStream(jpeg)).transform({ width: target });
    const png = await new Response(await resize().output({ format: "png" })).bytes();
    for (const format of ["avif", "jxl"] as const) {
      const options = { format, quality: 80 };
      const expected = await image.input(byteStream(png)).output(options);
      const bytes = await new Response(expected).bytes();
      assert.deepEqual(await new Response(await resize().output(options)).bytes(), bytes);
    }
  }
});

test("JPEG pixel edits invalidate the pending YUV conversion before VP8 encoding", async () => {
  const image = new Image();
  const width = 53,
    height = 39;
  const jpeg = scanJpeg(width, height);
  const options: OutputOptions = { format: "webp", quality: 80 };
  const run = (input: Bytes, format: OutputOptions) =>
    image.input(byteStream(input)).transform({ contrast: 1.1, brightness: 0.8 }).output(format);
  const edited = await new Response(await run(jpeg, { format: "png" })).bytes();
  const expected = fixture(await readPixels(byteStream(edited)), options);
  assert.deepEqual(await new Response(await run(jpeg, options)).bytes(), expected);
});

test("VP8 handles flat and textured neighbours without leaking prior coefficients", async () => {
  const images = new Image();
  const codec = createCodec();
  const w = 129,
    h = 65;
  const pixels = Uint8Array.from({ length: w * h * 4 }, (_, i) => {
    const x = (i >> 2) % w,
      y = Math.floor((i >> 2) / w);
    if (i % 4 === 3) return 255;
    return x & 32 ? 128 : (x * 71 + y * 37 + (i % 4) * 19) & 255;
  });
  const png = collect(encodePng(codec, w, h, pixels));
  for (const quality of [0, 50, 80, 85, 92, 95, 99]) {
    const webp = await outputBytes(images, byteStream(png), { quality });
    const { data } = await decodeImage(webp, { codec });
    assert.strictEqual(data.length, pixels.length);
    for (const x of [48, 112]) {
      for (let y = 0; y < h; y++) {
        const p = 4 * (w * y + x);
        for (let c = 0; c < 3; c++) assert.ok(Math.abs(data[p + c] - 128) <= 12);
      }
    }
  }
});

test("VP8 keeps four-pixel seams small across a smooth two-band ramp", async () => {
  using image = new Image();
  const codec = createCodec();
  const w = 256;
  const h = 128;
  const pixels = Uint8Array.from({ length: w * h * 4 }, (_, i) => {
    const p = i >> 2;
    return i % 4 === 3 ? 255 : Math.floor(40 + (p % w) / 2 + Math.floor(p / w) / 3);
  });
  const png = collect(encodePng(codec, w, h, pixels));
  const webp = await outputBytes(image, byteStream(png), { quality: 50 });
  const { data } = await decodeImage(webp, { codec });
  let energy = 0;
  for (let y = 0; y < h; y++) {
    for (let x = 4; x < w; x += 4) {
      const p = (y * w + x) * 4;
      energy += (data[p] - data[p - 4]) ** 2;
    }
  }
  assert.ok(energy / (h * (w / 4 - 1)) < 1.5);
  assert.ok(data[(w - 1) * 4] - data[0] > 110);
});

test("packed JPEG runs produce stable bitstreams for flat and busy tiles", async () => {
  const codec = createCodec();
  const w = 65,
    h = 51;
  const pixels = Uint8Array.from({ length: w * h * 4 }, (_, i) => {
    const x = (i >> 2) % w,
      y = Math.floor((i >> 2) / w);
    if (i % 4 === 3) return 255;
    return x < 24 ? 128 : (x * 17 + y * 43 + (i % 4) * 19) & 255;
  });
  // Quality 80 uses the photo-tuned tables. Quality 100 still uses unit steps.
  for (const [quality, hash] of [
    [80, "2e6ec61330b8499cd8bad514352064344076322eeb852139d503d6f9024a6b65"],
    [100, "b77d620f5d8ad383c87b09bf8a8ccb3c92401c7de74ee22670c2cca07bf51349"],
  ] as const) {
    const jpeg = collect(encodeJpeg(codec, w, h, pixels, quality));
    assert.strictEqual(await sha256(jpeg), hash);
  }
});

test("JPEG keeps gradual shading at the coarsest quality", async () => {
  const width = 128;
  const height = 128;
  const data = Uint8Array.from({ length: width * height * 4 }, (_, i) => {
    const p = i >> 2;
    return i % 4 === 3 ? 255 : 30 + (p % width) + Math.floor(p / (2 * width));
  });
  const bytes = fixture({ width, height, data }, { format: "jpeg", quality: 1 });
  const decoded = await readPixels(byteStream(bytes));
  let error = 0;
  for (let i = 0; i < data.length; i += 4) error += (decoded.data[i] - data[i]) ** 2;
  assert.ok(error / (width * height) < 30);
});

test("JPEG entropy batches are stable across quality settings", async () => {
  const width = 131,
    height = 81;
  let seed = 1;
  const data = Uint8Array.from({ length: width * height * 4 }, () => {
    seed = Math.imul(seed, 1664525) + 1013904223;
    return seed >>> 24;
  });
  const chunks = [];
  for (const quality of [1, 80, 100]) {
    chunks.push(fixture({ width, height, data }, { format: "jpeg", quality }));
  }
  // Pin entropy coding with the low-frequency scale applied to both tables.
  assert.strictEqual(
    await sha256(chunks),
    "7baf3d881f3679914bef49b9cdb6d744195a2d8e93c2a71ea03017cbdbd5f00c",
  );
});

test("VP8 predicts diagonal luma and both chroma directions on odd-sized ramps", async () => {
  const codec = createCodec();
  const w = 65,
    h = 51;
  for (const [axis, ramp] of [
    ["xy", (x: number, y: number) => [x + y + 32, x + y + 32, x + y + 32]],
    ["x", (x: number) => [3 * x, 90, 200 - 3 * x]],
    ["y", (_: number, y: number) => [4 * y, 90, 200 - 3 * y]],
  ] as const) {
    const pixels = new Uint8Array(w * h * 4);
    for (let y = 0; y < h; y++) {
      for (let x = 0; x < w; x++) pixels.set([...ramp(x, y), 255], (y * w + x) * 4);
    }
    codec.prepare(pixels.length);
    new Uint8Array(codec.memory.buffer, codec.input.value, pixels.length).set(pixels);
    const size = codec.encodeVP8(w, h, 6, 0, 0);
    const memory = new Uint8Array(codec.memory.buffer);
    // Second row, second macroblock has both reconstructed neighbours.
    const mode = memory[16000 + Math.ceil(w / 16) + 1];
    if (axis === "xy") assert.strictEqual((mode >> 1) & 3, 3);
    else assert.strictEqual((mode >> 3) & 3, axis === "x" ? 1 : 2);
    const start = codec.input.value + pixels.length;
    const { data } = await decodeImage(memory.slice(start, start + size), { codec });
    let error = 0;
    for (let i = 0; i < data.length; i++) error += Math.abs(data[i] - pixels[i]);
    assert.ok(error / (w * h * 3) < 3, axis);
  }
});

test("VP8 keeps the mean color of low-saturation gradients", async () => {
  const width = 131,
    height = 91;
  const data = new Uint8Array(width * height * 4);
  for (const sign of [-1, 1]) {
    for (let y = 0; y < height; y++) {
      for (let x = 0; x < width; x++) {
        const g = 80 + ((x + y) >> 1);
        data.set([g + sign * 10, g, g + sign * 14, 255], (y * width + x) * 4);
      }
    }
    for (const quality of [1, 10, 30, 50]) {
      const bytes = fixture({ data, width, height }, { quality });
      const { data: rgb } = await readPixels(byteStream(bytes));
      let red = 0,
        blue = 0;
      for (let i = 0; i < rgb.length; i += 4) {
        red += rgb[i] - rgb[i + 1] - sign * 10;
        blue += rgb[i + 2] - rgb[i + 1] - sign * 14;
      }
      const drift = Math.hypot(red, blue) / (width * height);
      assert.ok(drift < 2.5, `Q${quality} sign ${sign} drift ${drift}`);
    }
  }
});

test("VP8 preserves diagonal chroma edges across a gradual brightness ramp", async () => {
  const width = 129,
    height = 81;
  const data = new Uint8Array(width * height * 4);
  for (let y = 0; y < height; y++) {
    for (let x = 0; x < width; x++) {
      const v = Math.round(140 + x / 4 + y / 3);
      const c = ((x + 2 * y) >> 4) % 2 ? 24 : -24;
      data.set([v + c, v, v - 2 * c, 255], (y * width + x) * 4);
    }
  }
  for (const [quality, limit] of [
    [1, 325],
    [10, 245],
    [20, 185],
    [30, 155],
    [40, 135],
    [50, 125],
    [80, 115],
  ] as const) {
    const bytes = fixture({ data, width, height }, { quality });
    const decoded = await readPixels(byteStream(bytes));
    let error = 0;
    for (let i = 0; i < data.length; i++) error += (data[i] - decoded.data[i]) ** 2;
    const mse = error / (width * height * 3);
    assert.ok(mse < limit, `Q${quality} RGB mean squared error ${mse}`);
    assert.ok(bytes.length < 2200, `encoded bytes ${bytes.length}`);
  }
});

test("VP8 mixes 4x4 and 16x16 predictions at partial edges without disturbing VP8L", async () => {
  const width = 83,
    height = 51;
  const data = new Uint8Array(width * height * 4);
  for (let y = 0; y < height; y++) {
    for (let x = 0; x < width; x++) {
      const v = (x >> 4) % 3 === 1 ? 112 : (x * 7 + y * 9 + ((x ^ y) & 16) * 5) & 255;
      data.set([v, (v * 3) & 255, 255 - v, 255], (y * width + x) * 4);
    }
  }
  const src = { width, height, data };
  const lossless = fixture(src);
  // Pin mode decisions and sparse-tail quantization across the quality range.
  const chunks = [];
  for (const quality of [0, 35, 80, 99]) chunks.push(fixture(src, { quality }));
  assert.strictEqual(
    await sha256(chunks),
    "5b7509fbd0e9fbe881c96cdb8e6f94c66b11bf932c6e462468ed1dd89199837e",
  );
  const encoded = fixture(src, { quality: 80 });
  const decoded = await readPixels(byteStream(encoded));
  // RGBA8 verified independently with libwebp via sharp. Covers transitions
  // between prediction sizes, including the rightmost top extension.
  assert.strictEqual(
    await sha256(decoded.data),
    "9e70dacdba53ff088c7beee9d3dec6226dd1a6320db5e470ff9f9322209e8a48",
  );
  assert.deepEqual(fixture(src), lossless);
});

test("Sub, Up, Average and Paeth match scalar prediction across pixel strides and tails", () => {
  const codec = createCodec();
  codec.prepare(1024);
  const memory = new Uint8Array(codec.memory.buffer);
  const prev = codec.input.value,
    row = prev + 512;
  for (const [filter, above] of [
    [1, 0],
    [1, prev],
    [2, 0],
    [2, prev],
    [3, 0],
    [3, prev],
    [4, 0],
    [4, prev],
  ] as const) {
    for (const stride of [1, 2, 3, 4, 6, 8]) {
      for (let width = 1; width <= 41; width++) {
        const size = width * stride;
        const expected = Uint8Array.from({ length: size }, (_, i) => (i * 73 + width) & 255);
        memory.set(expected, row);
        memory[row - 1] = filter;
        memory[row + size] = 123;
        for (let i = 0; i < size; i++) {
          const a = expected[i - stride] ?? 0;
          const b = above ? (i * i + width * 23) & 255 : 0;
          memory[prev + i] = b;
          const c = i < stride ? 0 : memory[prev + i - stride];
          const p = a + b - c;
          const da = Math.abs(p - a),
            db = Math.abs(p - b),
            dc = Math.abs(p - c);
          const paeth = da <= db && da <= dc ? a : db <= dc ? b : c;
          expected[i] += filter === 1 ? a : filter === 2 ? b : filter === 3 ? (a + b) >> 1 : paeth;
        }
        codec.pngRow(row, above, size, stride, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0);
        assert.deepEqual(memory.subarray(row, row + size), expected);
        assert.strictEqual(memory[row + size], 123);
      }
    }
  }
});

test("JPEG and VP8 produce stable RGBA samples at partial block edges", async () => {
  const chunks = [];
  for (const width of [1, 7, 8, 9, 15, 16, 17, 35]) {
    const height = 19;
    const data = Uint8Array.from({ length: width * height * 4 }, (_, i) =>
      i % 4 === 3 ? 255 : ((i * 313) ^ ((i * i) >> 4)) & 255,
    );
    for (const options of [
      { format: "jpeg", quality: 80 },
      { format: "jpeg", quality: 95 },
      { format: "webp", quality: 78 },
    ] as const) {
      const bytes = fixture({ width, height, data }, options);
      chunks.push((await readPixels(byteStream(bytes))).data);
    }
  }
  assert.strictEqual(
    await sha256(chunks),
    "9159bef05446eda4fd1d0dbe0516815e23669e8ff2b4b5bdab816459c2c845c1",
  );
});

test("JPEG lookahead stops before restart markers and rejects truncated entropy", () => {
  const codec = createCodec();
  codec.prepare(512);
  const memory = codec.memory.buffer;
  const input = codec.input.value;
  const bytes = new Uint8Array(memory, input, 8);
  // One component, two blocks. The sole DC code is 0 and carries 8 bits.
  new Int32Array(memory, codec.testJpegScanPlanes(), 7).set([input + 64, 2, 1, 1, 0, 0, 0]);
  // The lookup stores the combined code and magnitude length.
  new Uint16Array(memory, 8192 + 400, 512).fill((8 << 8) | 9);
  bytes.set([0x7f, 0xff, 0, 0xff, 0xd0, 0x40, 0x7f, 0xff]);
  const scan = () => codec.jpegScan(0, 8, 2, 1, 1, 1, 0, 0, 0, 0, 8, 0, 0);
  assert.strictEqual(scan(), 7);
  assert.strictEqual(new Int16Array(memory, input + 64, 1)[0], 255);
  assert.strictEqual(new Int16Array(memory, input + 192, 1)[0], 128);
  bytes[2] = 0xd0;
  assert.throws(scan, WebAssembly.RuntimeError);
});

test("JPEG decodes two 31-bit DC symbols and rejects a missing magnitude byte", () => {
  const codec = createCodec();
  codec.prepare(512);
  const memory = codec.memory.buffer;
  const input = codec.input.value;
  new Int32Array(memory, codec.testJpegScanPlanes(), 7).set([input + 64, 2, 1, 1, 0, 0, 0]);
  // One 16-bit code (all zeroes) with a 15-bit magnitude in a 12-bit scan.
  new DataView(memory).setUint32(8192 + 16 * 4, 1, true);
  new Uint8Array(memory)[8192 + 136] = 15;
  // +16384 and -16384, two padding bits, and byte stuffing after each FF.
  new Uint8Array(memory, input, 10).set([0, 0, 128, 0, 0, 0, 255, 0, 255, 0]);
  const scan = (size: number) => codec.jpegScan(0, size, 2, 1, 1, 0, 0, 0, 0, 0, 12, 0, 0);
  assert.strictEqual(scan(10), 10);
  assert.strictEqual(new Int16Array(memory, input + 64, 1)[0], 16384);
  assert.strictEqual(new Int16Array(memory, input + 192, 1)[0], 0);
  assert.throws(() => scan(8), WebAssembly.RuntimeError);
});

test("JPEG green preserves half-step rounding across the luma range", () => {
  const codec = createCodec();
  const base = codec.input.value;
  codec.prepare(4096);
  const data = new Uint8Array(codec.memory.buffer);
  for (let i = 0; i < 3; i++) {
    const p = base + 512 * i;
    new Int32Array(data.buffer, codec.testJpegScanPlanes() + 32 * i, 4).set([p, 4, 32, 8]);
    for (let j = 0; j < 256; j++) {
      data[p + (j >> 6) * 128 + (j & 63)] = [j, 78, 178][i];
    }
  }
  const dst = base + 1536;
  codec.jpegRender(dst, 32, 8, 3, 1, -1, 1, 0);
  for (let i = 0; i < 256; i++) {
    const luma = (i & 31) * 8 - (i & 7) * 7 + (i >> 5) * 8;
    assert.strictEqual(
      data[dst + i * 4 + 1],
      Math.max(0, Math.round(luma + 0.344136 * 50 - 0.714136 * 50)),
    );
  }
});

test("JPEG tile output matches scalar sampling across chroma and row boundaries", () => {
  const c = createCodec();
  const base = c.input.value;
  const width = 35,
    height = 19,
    stride = width * 4;
  const dst = base + 3 * 2048;
  c.prepare(3 * 2048 + height * stride);
  const mem = new Uint8Array(c.memory.buffer);
  for (const [layout, count, transform, sx, sy] of [
    [1, 3, 1, 1, 1],
    [2, 3, 1, 2, 2],
    [3, 3, 1, 2, 1],
    [4, 1, 0, 1, 1],
    [5, 3, 0, 1, 1],
  ] as const) {
    for (let i = 0; i < count; i++) {
      const p = base + i * 2048;
      const dx = i ? sx : 1,
        dy = i ? sy : 1;
      const w = Math.ceil(width / dx),
        h = Math.ceil(height / dy);
      new Int32Array(mem.buffer, c.testJpegScanPlanes() + i * 32, 4).set([
        p,
        Math.ceil(w / 8),
        w,
        h,
      ]);
      new Float64Array(mem.buffer, c.testJpegScanPlanes() + 16 + i * 32, 2).set([1 / dx, 1 / dy]);
      for (let j = 0; j < 2048; j++) mem[p + j] = (j * 137 + i * 29 + (j >> 7)) & 255;
    }
    c.jpegRender(dst, width, height, count, transform, -1, 0, 0);
    const expected = mem.slice(dst, dst + height * stride);
    mem.fill(42, dst, dst + height * stride);
    c.jpegRender(dst, width, 9, count, transform, -1, layout, 0);
    c.jpegRender(dst + 9 * stride, width, height, count, transform, -1, layout, 9);
    assert.deepEqual(mem.subarray(dst, dst + height * stride), expected);
  }
});
test("narrow JPEG tiles replicate chroma horizontally and vertically like libjpeg", () => {
  const c = createCodec();
  const base = c.input.value;
  const dst = base + 384;
  c.prepare(512);
  const mem = new Uint8Array(c.memory.buffer);
  mem.fill(128, base, dst);
  for (const [layout, dy] of [
    [2, 2],
    [3, 1],
  ]) {
    for (const width of [1, 2, 3, 4]) {
      for (let i = 0; i < 3; i++) {
        new Int32Array(mem.buffer, c.testJpegScanPlanes() + 32 * i, 4).set([
          base + i * 128,
          1,
          i ? Math.ceil(width / 2) : width,
          i ? 4 / dy : 4,
        ]);
      }
      for (let y = 0; y < 4; y++) mem.set([100 + y * 8, 140 + y * 8], base + 128 + y * 8);
      c.jpegRender(dst, width, 4, 3, 1, -1, layout, 0);
      for (let y = 0; y < 4; y++)
        for (let x = 0; x < width; x++) {
          const cb = (x < 2 ? 100 : 140) + Math.floor(y / dy) * 8 - 128;
          assert.equal(mem[dst + 4 * (y * width + x) + 2], Math.round(128 + 1.772 * cb));
        }
    }
  }
});
