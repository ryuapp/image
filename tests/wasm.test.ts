import { crc32, deflateSync, constants } from "node:zlib";

import { assert, expect, test } from "vite-plus/test";

import { Image } from "../src/js/index.js";
import imageModule from "../src/js/module.js";
import { byteStream, type Bytes } from "./bytes.ts";
import { createCodec } from "./codec.ts";
import { rasterFixtures } from "./fixtures.ts";
import { fixture, readPixels } from "./pixels.ts";
import { inflate } from "./reference/inflate.js";

test("APNG state survives split records and resets after a bad sequence", async () => {
  using images = new Image();
  const durations = [1000 / 24, 1000 / 60, 0, 65535000];
  const animation = {
    width: 3,
    height: 2,
    loop: 7,
    frames: durations.map((duration, i) => ({
      data: Uint8Array.from({ length: 24 }, (_, j) => (j % 4 === 3 ? 255 : i * 50 + j)),
      duration,
    })),
  };
  const valid = fixture(animation, { format: "png" });
  const broken = Buffer.from(valid);
  const tag = broken.indexOf("fdAT");
  assert.ok(tag > 0);
  const end = tag + 4 + broken.readUInt32BE(tag - 4);
  broken.writeUInt32BE(999, tag + 4);
  broken.writeUInt32BE(crc32(broken.subarray(tag, end)), end);
  function split(bytes: Bytes) {
    let pos = 0;
    return new ReadableStream({
      pull(controller) {
        if (pos === bytes.length) controller.close();
        else controller.enqueue(bytes.subarray(pos, ++pos));
      },
    });
  }
  await expect(readPixels(split(broken), { animated: true })).rejects.toMatchObject({
    name: "Error",
  });
  const roundtrip = await images.input(split(valid)).output({ format: "png", animated: true });
  assert.deepEqual(await readPixels(roundtrip, { animated: true }), animation);
});

function converter() {
  const c = createCodec();
  return (src: Bytes, format: number, width = 0, height = 0, quality = 80) => {
    c.prepare(src.length);
    new Uint8Array(c.memory.buffer, c.input.value, src.length).set(src);
    const n = c.convert(src.length, width, height, format, quality);
    if (n <= 0) throw new Error("convert " + n);
    return {
      width: c.width.value,
      height: c.height.value,
      data: new Uint8Array(c.memory.buffer, c.output.value, n).slice(),
    };
  };
}

test("standalone wasm reads and writes still images without host imports", async () => {
  assert.deepEqual(WebAssembly.Module.imports(imageModule), []);
  const convert = converter();
  for (const [width, height, alpha] of [
    [1, 1, false],
    [35, 19, true],
    [128, 91, false],
  ] as const) {
    const data = Uint8Array.from({ length: width * height * 4 }, (_, i) =>
      i % 4 === 3 ? (alpha ? (i >> 4) & 255 : 255) : (i * 73 + (i >> 8)) & 255,
    );
    const input = fixture({ width, height, data }, { format: "png" });
    assert.deepEqual(convert(input, 0).data, data);
    assert.deepEqual(
      convert(input, 5).data,
      fixture({ width, height, data }, { format: "avif", quality: 80 }),
    );
    for (const format of [1, 2, 3, 4]) {
      const encoded = convert(input, format);
      const expected = await readPixels(byteStream(encoded.data));
      const actual = convert(encoded.data, 0);
      assert.deepEqual(actual.data, expected.data);
      if (format <= 2) assert.deepEqual(actual.data, data);
      assert.strictEqual(actual.width, width);
      assert.strictEqual(actual.height, height);
      const small = convert(encoded.data, 1, 9);
      assert.strictEqual(small.width, Math.min(width, 9));
      assert.strictEqual(convert(small.data, 0).height, small.height);
    }
    const webp = fixture({ width, height, data }, { format: "webp", quality: 80 });
    assert.deepEqual(convert(webp, 0).data, (await readPixels(byteStream(webp))).data);
  }
});

test("standalone wasm rejects damaged input and can be reused", () => {
  const convert = converter();
  const raw = { width: 3, height: 2, data: new Uint8Array(24).fill(255) };
  const src = fixture(raw, { format: "png" });
  const damaged = src.slice();
  damaged[30] ^= 1;
  assert.throws(() => convert(damaged, 0));
  assert.throws(() => convert(src, 6));
  assert.throws(() => convert(src, 3, 0, 0, 101));
  for (const format of [1, 2, 3, 4]) {
    const b = convert(src, format).data;
    for (const n of [0, 8, 14, b.length >> 1, b.length - 1] as const) {
      assert.throws(() => convert(b.subarray(0, n), 0));
    }
    assert.deepEqual(convert(src, 0).data, raw.data);
  }
});

test("standalone wasm decodes interlaced PNG passes", async () => {
  const adam = rasterFixtures.find((f) => f.name === "Adam7");
  assert.ok(adam);
  const input = Buffer.from(adam.src, "base64");
  const expected = await readPixels(byteStream(input));
  assert.deepEqual(converter()(input, 0).data, expected.data);
});

test("streaming inflate retains the dictionary across input and output boundaries", async () => {
  const codec = createCodec();
  async function unpack(input: Bytes, size: number, collect = false) {
    const chunks = [];
    function* parts() {
      for (let i = 0; i < input.length; i += size) yield input.subarray(i, i + size);
    }
    for await (const chunk of inflate(parts(), codec, collect)) chunks.push(Buffer.from(chunk));
    if (collect) assert.strictEqual(chunks.length, 1);
    return Buffer.concat(chunks);
  }
  const profile = Buffer.alloc(1048576, 123);
  await expect(unpack(deflateSync(Buffer.alloc(1048577)), 71, true)).rejects.toThrow(
    WebAssembly.RuntimeError,
  );
  assert.deepEqual(await unpack(deflateSync(profile), 71, true), profile);
  const src = Buffer.alloc(480193);
  let seed = 717;
  for (let i = 0; i < src.length; i++) {
    seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0;
    src[i] = i % 65536 < 33000 ? seed >>> 24 : src[i - 31000];
  }
  for (const options of [{ level: 0 }, { strategy: constants.Z_FIXED }, { level: 9 }] as const) {
    const compressed = deflateSync(src, options);
    for (const size of [503, 65536, 131071, 131072, 131073, src.length] as const)
      assert.deepEqual(await unpack(compressed, size), src);
    await expect(unpack(compressed.subarray(0, -1), 71)).rejects.toThrow();
    const corrupt = Buffer.from(compressed);
    corrupt[corrupt.length - 1] ^= 4;
    await expect(unpack(corrupt, 32768)).rejects.toThrow();
  }
  const run = Buffer.alloc(1048577, 37);
  assert.deepEqual(await unpack(deflateSync(run), 1), run);
  // Short literal pairs, sparse long codes and a full alphabet in successive blocks.
  const literals = Buffer.alloc(131087);
  for (let i = 0; i < literals.length; i++) {
    literals[i] = i % 32768 < 16384 && i % 97 !== 0 ? i & 7 : i & 255;
  }
  const mixed = deflateSync(literals, { strategy: constants.Z_HUFFMAN_ONLY });
  for (const size of [127, 32767, mixed.length])
    assert.deepEqual(await unpack(mixed, size), literals);
  // Short matches span both sides of the word-copy boundary. Vary the
  // distance and length independently, including across stream refills.
  const matches = Buffer.from(src.subarray(0, 98317));
  for (let i = 16384; i + 10 < matches.length; i += 11) {
    const distance = [1, 3, 7, 8, 9, 33, 257, 8193, 16384][i % 9];
    for (let j = 0; j < 3 + (i % 8); j++) matches[i + j] = matches[i + j - distance];
  }
  for (const strategy of [constants.Z_DEFAULT_STRATEGY, constants.Z_FIXED]) {
    const packed = deflateSync(matches, { strategy });
    for (const size of [257, packed.length]) assert.deepEqual(await unpack(packed, size), matches);
  }
  assert.deepEqual(
    await unpack(deflateSync(src.subarray(0, 2000), { level: 0 }), 1),
    src.subarray(0, 2000),
  );
});

test("standalone JPEG respects every EXIF orientation and clears state between files", async () => {
  const convert = converter();
  const raw = { width: 13, height: 7, data: Uint8Array.from({ length: 364 }, (_, i) => i * 73) };
  const plain = fixture(raw, { format: "jpeg" });
  for (const n of [8, 2, 3, 4, 5, 6, 7, 1]) {
    const app = Buffer.from(
      "ffe1001e45786966000049492a00080000000100120103000100000000000000",
      "hex",
    );
    app[28] = n;
    const src = Buffer.concat([plain.subarray(0, 2), app, plain.subarray(2)]);
    const expected = await readPixels(byteStream(src));
    const actual = convert(src, 0);
    assert.strictEqual(actual.width, n >= 5 ? 7 : 13);
    assert.deepEqual(actual.data, expected.data);
    assert.strictEqual(convert(plain, 0).width, 13);
  }
});

test("standalone still conversion uses the animation's default image", async () => {
  const convert = converter();
  for (const format of ["png", "webp"] as const) {
    const src = fixture(
      {
        width: 23,
        height: 15,
        frames: [11, 91].map((n) => ({
          data: Uint8Array.from({ length: 23 * 15 * 4 }, (_, i) => n + i),
          duration: 75,
        })),
      },
      { format },
    );
    assert.deepEqual(convert(src, 0).data, (await readPixels(byteStream(src))).data);
  }
});

test("inflate stops literal batches at the declared output boundary", () => {
  const codec = createCodec();
  const input = Buffer.from(Array.from({ length: 257 }, (_, i) => (i * 151) & 255));
  for (const compressed of [
    deflateSync(input, { strategy: constants.Z_FIXED }),
    deflateSync(
      input.map((v) => v & 7),
      { strategy: constants.Z_HUFFMAN_ONLY },
    ),
  ]) {
    const start = codec.inflateInput.value;
    const output = start + compressed.length;
    if (codec.memory.buffer.byteLength < output + input.length)
      codec.memory.grow(
        Math.ceil((output + input.length - codec.memory.buffer.byteLength) / 65536),
      );
    const bytes = new Uint8Array(codec.memory.buffer);
    bytes.set(compressed, start);
    for (const size of [0, 1, 2, 3, 4, 5, 7, 8, 9, 63, 64, 65]) {
      bytes.fill(0xa5, output, output + size + 4);
      assert.throws(() => codec.inflate(compressed.length, size), WebAssembly.RuntimeError);
      assert.deepEqual(bytes.slice(output + size, output + size + 4), new Uint8Array(4).fill(0xa5));
    }
  }
});

test("standalone inflate checks output length, truncation and Adler-32 across compression strategies", () => {
  const codec = createCodec();
  const { memory, inflateInput } = codec;
  function unpack(compressed: Bytes, expected: number) {
    const offset = inflateInput.value + compressed.length;
    const end = offset + expected;
    if (end > memory.buffer.byteLength)
      memory.grow(Math.ceil((end - memory.buffer.byteLength) / 65536));
    const bytes = new Uint8Array(memory.buffer);
    bytes.set(compressed, inflateInput.value);
    const checksum = new DataView(memory.buffer).getUint32(offset - 4);
    assert.strictEqual(codec.inflate(compressed.length, expected) >>> 0, checksum);
    return bytes.subarray(offset, end);
  }
  let seed = 7321;
  const random = () => (seed = (Math.imul(1664525, seed) + 1013904223) >>> 0) >>> 24;
  for (const length of [0, 1, 3, 257, 32768, 65535, 131073]) {
    for (const mask of [0, 7, 255]) {
      const input = Buffer.from(Uint8Array.from({ length }, () => random() & mask));
      for (const options of [
        { level: 0 },
        { strategy: constants.Z_FIXED },
        { level: 6 },
        { level: 9, strategy: constants.Z_HUFFMAN_ONLY },
      ] as const) {
        const z = deflateSync(input, options);
        assert.ok(input.equals(unpack(z, length)));
        assert.throws(() => unpack(z.subarray(0, -1), length));
        assert.throws(() => unpack(z, length + 1));
        if (length) assert.throws(() => unpack(z, length - 1));
        z[z.length - 1] ^= 1;
        assert.throws(() => unpack(z, length));
      }
    }
  }
});
