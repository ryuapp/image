import { constants, crc32, deflateSync, inflateSync } from "node:zlib";

import { assert, expect, test } from "vite-plus/test";

import { Image } from "../src/js/index.js";
import { byteStream, type Bytes } from "./bytes.ts";
import { createCodec } from "./codec.ts";
import { rasterFixtures } from "./fixtures.ts";
import { outputBytes } from "./output.ts";
import { collect, encodePng, readPixels } from "./pixels.ts";
import { decodeImage } from "./reference/decoder.js";

const codec = createCodec();
const images = new Image();
const options = { format: "png" } as const;
const adam = rasterFixtures.find((f) => f.name === "Adam7");
assert.ok(adam);
const adam7 = Buffer.from(adam.src, "base64");

function stream(bytes: Bytes, step: number) {
  let pos = 0;
  return new ReadableStream({
    pull(controller) {
      if (pos >= bytes.length) return controller.close();
      controller.enqueue(bytes.subarray(pos, pos + step));
      pos += step;
    },
  });
}

function chunk(tag: string, data: Bytes) {
  const out = Buffer.alloc(12 + data.length);
  out.writeUInt32BE(data.length);
  out.write(tag, 4);
  out.set(data, 8);
  out.writeUInt32BE(crc32(out.subarray(4, -4)), out.length - 4);
  return out;
}

function checkRefills(compressed: Buffer, input: Buffer, from = 0) {
  const z = createCodec();
  const start = z.inflateInput.value;
  const out = z.inflateOutput.value;
  for (let split = from; split <= compressed.length; split++) {
    z.inflateStart();
    const memory = new Uint8Array(z.memory.buffer);
    memory.set(compressed.subarray(0, split), start);
    const first = z.inflateStep(split, 0);
    const head = memory.slice(out, out + first);
    const keep = z.inflateKeep.value;
    memory.set(compressed.subarray(split), start + keep);
    const last = z.inflateStep(keep + compressed.length - split, 1);
    assert.deepEqual(Buffer.concat([head, memory.subarray(out, out + last)]), input);
  }
}

test("inflate resumes at every byte boundary of stored, fixed and dynamic blocks", () => {
  const input = Buffer.from("abcabccabdabc".repeat(19));
  for (const settings of [
    { level: 0 },
    { strategy: constants.Z_FIXED },
    { strategy: constants.Z_HUFFMAN_ONLY },
  ]) {
    checkRefills(deflateSync(input, settings), input);
  }
});

function longMatch(prefix: number) {
  // Build a valid dynamic block with the longest length and distance
  // codes. The prefix consists of zero literals, each encoded by one bit.
  const bits: number[] = [];
  function put(value: number, width: number) {
    for (let i = 0; i < width; i++) bits.push((value >>> i) & 1);
  }
  put(5, 3);
  put(285 - 257, 5);
  put(29 - 1, 5);
  put(19 - 4, 4);
  // Code lengths 0..15 all have 4-bit codes. No repeat codes.
  for (let i = 0; i < 19; i++) put(i < 3 ? 0 : 4, 3);
  function length(n: number) {
    for (let i = 3; i >= 0; i--) put(n >>> i, 1);
  }
  for (let i = 0; i < 285; i++) length(i < 13 ? i + 1 : i === 256 ? 14 : i >= 283 ? 15 : 0);
  for (let i = 0; i < 29; i++) length(i < 14 ? i + 1 : i >= 27 ? 15 : 0);
  for (let i = 0; i < prefix; i++) put(0, 1);
  put(0x7fff, 15); // 284, length 227 plus five extra bits
  put(0, 5);
  put(0x7fff, 15); // 28, distance 16385 plus thirteen extra bits
  put(0, 13);
  put(0x1fff, 14); // end of block
  const input = Buffer.alloc(2 + Math.ceil(bits.length / 8) + 4);
  input.set([0x78, 0x01]);
  for (const [i, value] of bits.entries()) input[2 + (i >>> 3)] |= value << (i & 7);
  // Adler-32 of a run of zero bytes shorter than the modulus.
  input.writeUInt32BE((prefix + 227) * 65536 + 1, input.length - 4);
  return input;
}

test("inflate resumes around a 48-bit match at each bit alignment", () => {
  for (let prefix = 16385; prefix < 16393; prefix++) {
    const compressed = longMatch(prefix);
    const expected = Buffer.alloc(prefix + 227);
    assert.deepEqual(inflateSync(compressed), expected);
    checkRefills(compressed, expected, compressed.length - 20);
  }
});

test("split signatures, palette, IDAT, CRC and end markers", async () => {
  const start = adam7.indexOf("IDAT") - 4;
  const end = start + 8 + adam7.readUInt32BE(start);
  const parts = [
    adam7.subarray(0, start),
    chunk("IDAT", adam7.subarray(start + 8, start + 9)),
    chunk("IDAT", Buffer.alloc(0)),
    chunk("IDAT", adam7.subarray(start + 9, end)),
    adam7.subarray(end + 4),
  ];
  const split = Buffer.concat(parts);
  const expected = await outputBytes(images, byteStream(adam7), options);
  for (const n of [1, 2, 7, 13, 31]) {
    const body = stream(split, n);
    assert.deepEqual(await outputBytes(images, body, options), expected);
    assert.strictEqual(body.locked, false);
  }
  parts[2] = chunk("paDd", Buffer.alloc(0));
  const broken = Buffer.from(split);
  broken[broken.length - 1] ^= 1;
  for (const bytes of [
    Buffer.concat(parts),
    broken,
    split.subarray(0, -1),
    split.subarray(0, -12),
  ] as const) {
    const body = stream(bytes, 3);
    await expect(outputBytes(images, body)).rejects.toMatchObject({ name: "Error" });
    assert.strictEqual(body.locked, false);
  }
});

test("Adam7 resets Up prediction and resumes 16-bit rows larger than the inflate window", async () => {
  const width = 16384;
  const height = 5;
  const header = Buffer.alloc(13);
  header.writeUInt32BE(width);
  header.writeUInt32BE(height, 4);
  header.set([16, 6, 0, 0, 1], 8);
  const rows = [];
  const expected = new Uint8Array(width * height * 4);
  for (const [x, y, dx, dy] of [
    [0, 0, 8, 8],
    [4, 0, 8, 8],
    [0, 4, 4, 8],
    [2, 0, 4, 4],
    [0, 2, 2, 4],
    [1, 0, 2, 2],
    [0, 1, 1, 2],
  ]) {
    // The last pass has 131072 bytes of samples plus the filter byte.
    const count = Math.ceil((width - x) / dx);
    for (let j = y; j < height; j += dy) {
      const row = Buffer.alloc(1 + 8 * count);
      row[0] = 2;
      const red = 20 * j + x;
      const delta = j === y ? red : 20 * dy;
      const alpha = j === y ? 255 : 0;
      row.fill(Buffer.from([delta, delta, 0, 0, 0, 0, alpha, alpha]), 1);
      rows.push(row);
      for (let i = x; i < width; i += dx) {
        const p = 4 * (j * width + i);
        expected[p] = red;
        expected[p + 3] = 255;
      }
    }
  }
  const png = Buffer.concat([
    adam7.subarray(0, 8),
    chunk("IHDR", header),
    chunk("IDAT", deflateSync(Buffer.concat(rows))),
    chunk("IEND", Buffer.alloc(0)),
  ]);
  const out = await outputBytes(images, stream(png, 13), options);
  assert.deepEqual((await readPixels(byteStream(out))).data, expected);
});

test("late PNG records can grow memory after the last packed RGB row", async () => {
  const w = 513,
    h = 199;
  const pixels = Uint8Array.from({ length: w * h * 4 }, (_, i) =>
    i % 4 === 3 ? 255 : (i * 23 + (i >>> (8 + (i & 3)))) & 255,
  );
  const png = collect(encodePng(codec, w, h, pixels));
  assert.equal(png[25], 2);
  const withTrailer = Buffer.concat([
    png.subarray(0, -12),
    chunk("paDd", Buffer.alloc(131073)),
    chunk("eXIf", Buffer.alloc(256 * 1024)),
    png.subarray(-12),
  ]);
  const decoded = await readPixels(stream(withTrailer, 4093));
  assert.deepEqual(decoded.data, pixels);
  withTrailer[withTrailer.length - 13] ^= 1;
  await expect(outputBytes(images, stream(withTrailer, 4093), options)).rejects.toThrow();
  const result = await outputBytes(images, stream(png, 511), options);
  assert.equal(result[25], 2);
  assert.deepEqual((await decodeImage(result, { codec })).data, pixels);
  assert.deepEqual(result, await outputBytes(images, byteStream(png), options));
});

test("input limit counts bytes after IEND and cancels the source", async () => {
  let cancelled = false;
  const body = new ReadableStream({
    start(controller) {
      controller.enqueue(adam7);
      controller.enqueue(new Uint8Array(32 * 1024 * 1024));
    },
    cancel() {
      cancelled = true;
    },
  });
  await expect(outputBytes(images, body)).rejects.toBeInstanceOf(RangeError);
  assert.ok(cancelled);
  assert.strictEqual(body.locked, false);
});

test("concurrent row restoration and overlapping Deflate preserve RGBA across blocks", async () => {
  const width = 513,
    height = 257;
  let state = 42;
  const pixels = Uint8Array.from({ length: width * height * 4 }, () => {
    state = (Math.imul(state, 1664525) + 1013904223) >>> 0;
    return state >>> 24;
  });
  const png = collect(encodePng(codec, width, height, pixels));
  const [out, palette, other] = await Promise.all([
    outputBytes(images, stream(png, 1031), options),
    outputBytes(images, stream(adam7, 1), options),
    outputBytes(images, stream(png, 16381), options),
  ]);
  assert.deepEqual(other, out);
  assert.deepEqual(palette, await outputBytes(images, byteStream(adam7), options));
  // A streamed PNG may split the same deflate payload over multiple IDATs.
  const chunks = [];
  const view = new DataView(out.buffer, out.byteOffset, out.byteLength);
  for (let pos = 8; pos < out.length;) {
    const size = view.getUint32(pos);
    if (view.getUint32(pos + 4) === 0x49444154) chunks.push(out.subarray(pos + 8, pos + 8 + size));
    pos += size + 12;
  }
  const compressed = Buffer.concat(chunks);
  assert.ok(chunks.length > 1);
  assert.strictEqual(inflateSync(compressed).length, pixels.length + height);
  assert.deepEqual((await decodeImage(out, { codec })).data, pixels);
});

test("a bad deflate header aborts a pending read without waiting for EOF", async () => {
  const prefix = adam7.subarray(0, adam7.indexOf("IDAT") - 4);
  let cancelled = false;
  const body = new ReadableStream({
    start(controller) {
      controller.enqueue(Buffer.concat([prefix, chunk("IDAT", Buffer.alloc(64))]));
    },
    cancel() {
      cancelled = true;
    },
  });
  await expect(outputBytes(images, body)).rejects.toMatchObject({ name: "Error" });
  assert.ok(cancelled);
  assert.strictEqual(body.locked, false);
}, 3000);

test("PNG failure releases a tee branch while the other consumer is idle", async () => {
  const prefix = adam7.subarray(0, adam7.indexOf("IDAT") - 4);
  const [input, idle] = new ReadableStream({
    start(controller) {
      controller.enqueue(Buffer.concat([prefix, chunk("IDAT", Buffer.alloc(64))]));
    },
  }).tee();
  try {
    await expect(readPixels(input)).rejects.toMatchObject({ name: "Error" });
    assert.strictEqual(input.locked, false);
  } finally {
    await idle.cancel();
  }
}, 3000);

test("SIMD Average and Paeth match scalar prediction across four-pixel boundaries", () => {
  const filters = new Set<number>();
  for (const width of [1, 4, 5, 6, 7, 8, 9, 17, 513]) {
    const stride = width * 4;
    const rgba = Uint8Array.from(
      { length: stride * 16 },
      (_, i) => (i * 73 + (i >>> 3) * 91 + (i % 13) ** 3) & 255,
    );
    const out = collect(encodePng(codec, width, 16, rgba));
    const rows = inflateSync(out.subarray(41, -16));
    let pos = 0;
    for (let y = 0; y < 16; y++) {
      const filter = rows[pos++];
      filters.add(filter);
      assert.ok(y ? filter === 3 || filter === 4 : filter === 1);
      for (let x = 0; x < stride; x++) {
        const i = y * stride + x;
        const a = x >= 4 ? rgba[i - 4] : 0;
        const b = y ? rgba[i - stride] : 0;
        const c = y && x >= 4 ? rgba[i - stride - 4] : 0;
        const p = a + b - c;
        const da = Math.abs(p - a),
          db = Math.abs(p - b),
          dc = Math.abs(p - c);
        const paeth = da <= db && da <= dc ? a : db <= dc ? b : c;
        const pred = filter === 3 ? (a + b) >>> 1 : paeth;
        assert.strictEqual(rows[pos++], (rgba[i] - pred) & 255);
      }
    }
  }
  assert.deepEqual(filters, new Set([1, 3, 4]));
});

test("RGB8 expansion preserves the last pixel and honors tRNS", async () => {
  const header = Buffer.alloc(13);
  header.writeUInt32BE(2);
  header.writeUInt32BE(1, 4);
  header.set([8, 2], 8);
  for (const transparent of [false, true] as const) {
    const png = Buffer.concat([
      adam7.subarray(0, 8),
      chunk("IHDR", header),
      ...(transparent ? [chunk("tRNS", Buffer.from([0, 4, 0, 5, 0, 6]))] : []),
      chunk("IDAT", deflateSync(Buffer.from([0, 1, 2, 3, 4, 5, 6]))),
      chunk("IEND", Buffer.alloc(0)),
    ]);
    const { data } = await decodeImage(png, { codec });
    assert.deepEqual([...data], [1, 2, 3, 255, 4, 5, 6, transparent ? 0 : 255]);
  }
});

test("streamed row records keep resize, blur, turn and padding state separate", async () => {
  const width = 173;
  const height = 349;
  const pixels = Uint8Array.from({ length: width * height * 4 }, (_, i) =>
    i % 4 === 3 ? 255 : (i * 83 + (i >>> 7)) & 255,
  );
  const png = collect(encodePng(codec, width, height, pixels));
  const steps = [
    { width: 130, height: 269, fit: "squeeze" },
    { blur: 3 },
    { rotate: 90 },
    { width: 214, height: 153, fit: "pad", background: "#123456" },
  ] as const;
  let combined = images.input(stream(png, 1031));
  for (const step of steps) combined = combined.transform(step);
  const output = await new Response(await combined.output(options)).bytes();
  let separate: Bytes = png;
  for (const step of steps) {
    const pipe = images.input(byteStream(separate)).transform(step);
    separate = await new Response(await pipe.output(options)).bytes();
  }
  const actual = await readPixels(byteStream(output));
  assert.strictEqual(actual.width, 214);
  assert.strictEqual(actual.height, 153);
  assert.deepEqual(actual.data, (await readPixels(byteStream(separate))).data);
});
