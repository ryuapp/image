import { assert, expect, test } from "vite-plus/test";

import {
  type ImageTransformer,
  type Format,
  type TransformOptions,
  Image,
} from "../src/js/index.js";
import imageModule from "../src/js/module.js";
import { byteStream, type Bytes, type Pixels } from "./bytes.ts";
import { createCodec } from "./codec.ts";
import { fixtures, rasterFixtures } from "./fixtures.ts";
import { outputBytes } from "./output.ts";
import { collect, encodePng } from "./pixels.ts";
import { decodeImage } from "./reference/decoder.js";
import { sha256 } from "./sha256.ts";

for (const { name, src, digest } of fixtures) {
  test(name + " is decoded and re-encoded with the requested quality", async () => {
    const images = new Image();
    const input = Uint8Array.fromBase64(src);
    const codec = createCodec();
    const [lossless, lossy] = await Promise.all([
      outputBytes(images, byteStream(input), { quality: 100 }),
      outputBytes(images, byteStream(input), { quality: 70 }),
    ]);
    assert.strictEqual(new TextDecoder().decode(lossless.subarray(12, 16)), "VP8L");
    assert.ok(new TextDecoder().decode(lossy).includes("VP8 "));
    const original: Pixels = await decodeImage(lossless, { codec });
    assert.strictEqual(await sha256(original.data), digest);
    const compressed: Pixels = await decodeImage(lossy, { codec });
    assert.deepEqual(
      compressed.data.filter((_, i) => i % 4 === 3),
      original.data.filter((_, i) => i % 4 === 3),
    );
  });
}

test("stream input and ordered transforms return encoded bytes", async () => {
  const images = new Image();
  const input = Uint8Array.fromBase64(fixtures[0].src);
  const result = await images
    .input(byteStream(input))
    .transform({ rotate: 90 })
    .transform({ width: 5, height: 3, fit: "cover" })
    .output({ format: "webp", quality: 80 });
  assert.ok(result instanceof ReadableStream);
  const bytes = await new Response(result).bytes();
  assert.deepEqual(await images.input(byteStream(bytes)).info(), {
    width: 5,
    height: 3,
    format: "webp",
  });
});

test("truncated WebP payloads fail even with matching container lengths", async () => {
  const images = new Image();
  const input = Uint8Array.fromBase64(fixtures[1].src).subarray(0, 30);
  const view = new DataView(input.buffer, input.byteOffset, input.length);
  view.setUint32(4, input.length - 8, true);
  view.setUint32(16, input.length - 20, true);
  await expect(outputBytes(images, byteStream(input))).rejects.toMatchObject({
    name: "Error",
  });
  const valid = Uint8Array.fromBase64(fixtures[1].src);
  assert.deepEqual(
    await outputBytes(images, byteStream(valid)),
    await outputBytes(new Image(), byteStream(valid)),
  );
});

test("VP8L expands packed palette rows and reverses prediction in shared memory", async () => {
  // ImageMagick lossless encodes of 19x9 repeating colors. The odd width
  // leaves unused indices at the end of each packed row.
  const inputs = [
    [2, "UklGRjQAAABXRUJQVlA4TCcAAAAvEgACAA8wK3Px9//5Dx4oaNuG6RvEkizSQYjoP8EkTbUds6m93wkA"],
    [4, "UklGRjgAAABXRUJQVlA4TCwAAAAvEgACAB8wK3Px9//5D54ZKAQAtDHoKiSRRHIpRnJ2ECL6vwjVLJtGAx//bQ=="],
    [
      16,
      "UklGRoYAAABXRUJQVlA4THkAAAAvEgACAH+gqG0bqMfYhD+7/TYQBAIUjQj//xlBkG0jNX+CuxTh878I4scw9sO4/xhgVdtKrDfPQwQXDehAAzvQgA5UoIIVrGAFK1jBPzpE9L8JKJZrB8ZFU2khbqRnrh0YxfLTQtxIU2k/sPO6kfMs5nyk4nzX7vwBAA==",
    ],
    [
      32,
      "UklGRlYAAABXRUJQVlA4TEoAAAAvEgACALmM6H/sCl/4SvQ/YCQAEv+Q/D+B5CdAfUCQbTPJyZ3yBhMIJAz5U0x4qE3bgEmbnEeKkYN7ZVGieY+hVI+x/2OoB7KDCA==",
    ],
  ] as const;
  const codec = createCodec();
  const decoded = await Promise.all(
    inputs.map(([, src]) => decodeImage(Uint8Array.fromBase64(src), { codec })),
  );
  for (const [index, { data }] of decoded.entries()) {
    const expected = new Uint8Array(19 * 9 * 4);
    for (let i = 0; i < 19 * 9; i++) {
      const j = i % inputs[index][0];
      expected.set([j * 23, j * 43, 255 - j * 17, 255], i * 4);
    }
    assert.deepEqual(data, expected);
  }
});

const shared = createCodec();
const decode = (bytes: Bytes): Promise<Pixels> => decodeImage(bytes, { codec: shared });
for (const { name, src, digest } of rasterFixtures) {
  test(name + " matches the reference and survives lossless transcoding", async () => {
    const input = Uint8Array.fromBase64(src);
    const images = new Image();
    const original = await decode(input);
    assert.strictEqual(await sha256(original.data), digest);
    const [png, webp, jpeg] = await Promise.all(
      (["png", "webp", "jpeg"] as const).map((format) =>
        outputBytes(images, byteStream(input), {
          format,
          quality: format === "webp" ? 100 : undefined,
        }),
      ),
    );
    assert.deepEqual((await decode(png)).data, original.data);
    assert.deepEqual((await decode(webp)).data, original.data);
    assert.deepEqual(await images.input(byteStream(jpeg)).info(), {
      width: 17,
      height: 19,
      format: "jpeg",
    });
    assert.strictEqual((await decode(jpeg)).data.length, 17 * 19 * 4);
    await expect(outputBytes(images, byteStream(input.subarray(0, -10)))).rejects.toMatchObject({
      name: "Error",
    });
  });
}

async function pixels(pipeline: ImageTransformer, format: Format = "png", quality?: number) {
  const result = await pipeline.output({ format, quality });
  assert.ok(result instanceof ReadableStream);
  return (await decode(await new Response(result).bytes())).data;
}

async function rgba(width: number, data: number[]) {
  return collect(encodePng(shared, width, data.length / (width * 4), Uint8Array.from(data)));
}

test("JPEG quality, white matte and odd edge padding", async () => {
  const images = new Image();
  const clear = await rgba(1, [255, 0, 0, 0]);
  assert.deepEqual(
    [...(await pixels(images.input(byteStream(clear)), "jpeg", 100))],
    [255, 255, 255, 255],
  );
  const photo = Uint8Array.fromBase64(rasterFixtures[0].src);
  const original = (await decode(photo)).data;
  const error = async (q: number) =>
    (await pixels(images.input(byteStream(photo)), "jpeg", q)).reduce(
      (sum, v: number, i: number) => sum + (v - original[i]) ** 2,
      0,
    );
  assert.ok((await error(100)) < (await error(0)));
});

test("SIMD transforms preserve alpha and respect operation order", async () => {
  const images = new Image();
  const red = [255, 0, 0, 255],
    blue = [0, 0, 255, 0];
  const src = await rgba(2, [...red, ...blue]);
  const run = (options: TransformOptions) =>
    pixels(images.input(byteStream(src)).transform(options));
  assert.deepEqual([...(await run({ width: 1 }))], [255, 0, 0, 128]);
  assert.deepEqual([...(await run({ rotate: 90, flip: "h" }))], [...blue, ...red]);
  assert.deepEqual([...(await run({ saturation: 0 }))], [127, 127, 127, 255, 76, 76, 76, 0]);
  assert.deepEqual([...(await run({ brightness: 0 }))], [0, 0, 0, 255, 0, 0, 0, 0]);
  const blurred = await run({ blur: 1 });
  assert.deepEqual(blurred.subarray(4, 7), Uint8Array.of(255, 0, 0));
  assert.ok(blurred[7] > 0 && blurred[7] < 128);
  const gray = await rgba(3, [50, 50, 50, 255, 150, 150, 150, 255, 50, 50, 50, 255]);
  const sharp = await pixels(images.input(byteStream(gray)).transform({ sharpen: 1 }));
  assert.ok(sharp[4] > 150 && sharp[0] < 50);
  const overlay = await rgba(1, [0, 0, 255, 255]);
  const drawn = await pixels(
    images
      .input(byteStream(src))
      .draw(byteStream(overlay), { opacity: 0.5 })
      .transform({ flip: "h" }),
  );
  assert.deepEqual([...drawn], [...blue, 128, 0, 128, 255]);
  await expect(run({ blur: Infinity })).rejects.toBeInstanceOf(TypeError);
});

test("package exports only Image and the Wasm module has no host imports", async () => {
  assert.deepEqual(Object.keys(await import("@ryuapp/image")), ["Image"]);
  assert.deepEqual(WebAssembly.Module.imports(imageModule), []);
});

test("WAT Deflate round-trips fixed, dynamic, stored and mixed blocks through DecompressionStream", async () => {
  const codec = createCodec();
  const p = codec.input.value;
  let seed = 0x12345678;
  const noise = (n: number) =>
    Uint8Array.from({ length: n }, () => {
      seed ^= seed << 13;
      seed ^= seed >>> 17;
      seed ^= seed << 5;
      return seed & 255;
    });
  async function checkStream(input: Bytes) {
    codec.prepare(input.length);
    new Uint8Array(codec.memory.buffer, p, input.length).set(input);
    const length = codec.deflate(p, input.length);
    const output = new Uint8Array(codec.memory.buffer, p + input.length, length);
    const decoded = byteStream(output).pipeThrough(new DecompressionStream("deflate"));
    assert.deepEqual(await new Response(decoded).bytes(), input);
    assert.ok(length <= input.length + 6 + Math.max(1, Math.ceil(input.length / 65535)) * 5);
    return (output[2] >>> 1) & 3;
  }
  assert.strictEqual(await checkStream(new Uint8Array(512).fill(42)), 1);
  assert.strictEqual(await checkStream(new Uint8Array(65535).fill(255)), 2);
  assert.strictEqual(await checkStream(noise(65535)), 0);
  for (const n of [
    0, 1, 2, 3, 4, 7, 8, 15, 16, 17, 257, 258, 259, 1023, 1024, 1025, 5551, 5552, 5553, 32767,
    32768, 32769, 65534, 65535, 65536, 131070, 131071,
  ]) {
    await checkStream(noise(n));
    await checkStream(new Uint8Array(n).fill(255));
  }
  const history = noise(32768);
  await checkStream(await new Blob([history, history, history]).bytes());
  // Exercise rollback to stored blocks at non-byte-aligned offsets.
  for (let i = 0; i < 8; i++) {
    const first = new Uint8Array(65535).fill(i);
    first.set(noise(101 + i));
    await checkStream(await new Blob([first, noise(65535), first, noise(513)]).bytes());
  }
});
