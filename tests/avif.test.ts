import { assert, expect, test } from "vite-plus/test";

import { Image } from "../src/js/index.js";
import worker from "../src/js/worker.js";
import { byteStream } from "./bytes.ts";
import { outputBytes } from "./output.ts";
import { fixture, readPixels } from "./pixels.ts";
import { sha256 } from "./sha256.ts";

function pixels(width: number, height: number) {
  const data = Uint8Array.from({ length: width * height * 4 }, (_, i) => i * 59 + (i >> 7));
  return { width, height, data };
}

test("AVIF retains alpha and restores shared scratch between codecs", async () => {
  using images = new Image();
  const raw = pixels(13, 17);
  const png = fixture(raw, { format: "png" });
  // The lossless stream and auxiliary alpha plane must remain exact.
  for (const [quality, hash] of [
    [100, "68b0a0812230202643e571bc66b7c984f9359163db1e141b072af2613f8ab755"],
    [80, "deb349037f10adebd12a8cbc81d9ad01a6ad85ae2aac4f00a78a854ee32f5a7b"],
    [0, "e3ccfa4260a7d7d352c3294324fa924606eb07996674b31e10a7d9cf57f6b414"],
  ] as const) {
    const stream = await images.input(byteStream(png)).output({ format: "avif", quality });
    const bytes = await new Response(stream).bytes();
    assert.strictEqual(await sha256(bytes), hash);
    assert.deepEqual(
      fixture(raw, {
        format: "avif",
        quality,
      }),
      bytes,
    );
    assert.deepEqual(await readPixels(byteStream(png)), raw);
  }
});

test("AVIF stream copies bounded chunks and supports cancellation", async () => {
  using images = new Image();
  const raw = pixels(321, 234);
  const src = fixture(raw, { format: "png" });
  const output = () => images.input(byteStream(src)).output({ format: "avif" });
  const reader = (await output()).getReader();
  const first = (await reader.read()).value;
  assert.ok(first);
  assert.strictEqual(first.length, 65536);
  await reader.cancel();
  await outputBytes(images, byteStream(src), { format: "jpeg" });
  const bytes = await new Response(await output()).bytes();
  assert.deepEqual(first, bytes.subarray(0, first.length));
  assert.deepEqual(bytes, fixture(raw, { format: "avif" }));
});

test("Worker accepts AVIF stills and requires explicit animation flattening", async () => {
  const { width, height, data } = pixels(17, 19);
  const frame = { data, duration: 100 };
  const body = fixture({ width, height, frames: [frame, frame], loop: 0 }, { format: "png" });
  const post = (query: string) =>
    worker.fetch(new Request("https://example.org/avif" + query, { method: "POST", body }));
  assert.strictEqual((await post("")).status, 400);
  const result = await post("?animated=false&width=9&quality=80");
  assert.strictEqual(result.status, 200);
  assert.strictEqual(result.headers.get("content-type"), "image/avif");
  const bytes = await result.bytes();
  assert.strictEqual(new TextDecoder().decode(bytes.subarray(4, 12)), "ftypavif");
  assert.strictEqual(new DataView(bytes.buffer, bytes.byteOffset).getUint32(241), 9);
});

test("AVIF respects per-side and quality limits", async () => {
  using images = new Image();
  const output = (w: number, h: number, quality?: number) => {
    const png = fixture(pixels(w, h), { format: "png" });
    return images.input(byteStream(png)).output({ format: "avif", quality });
  };
  await expect(output(16385, 1)).rejects.toBeInstanceOf(RangeError);
  await expect(output(1, 16385)).rejects.toBeInstanceOf(RangeError);
  await expect(output(1, 1, 101)).rejects.toBeInstanceOf(TypeError);
  assert.ok((await new Response(await output(4096, 1)).bytes()).length);
});

function pattern(kind: string, width: number, height: number, alpha = false) {
  const data = new Uint8Array(width * height * 4);
  for (let y = 0, i = 0; y < height; y++) {
    for (let x = 0; x < width; x++, i += 4) {
      const v = x < 64 ? 80 : (x + y) % 96;
      const delta =
        kind === "gray" ? 0 : kind === "422" ? 80 * (y % 2) : kind === "444" ? 80 * (x % 2) : 24;
      data.set([v, v + delta, v + 2 * delta, alpha ? (x + y) % 256 : 255], i);
    }
  }
  return { width, height, data };
}

test("AVIF selects monochrome or chroma sampling and preserves fine edges", async () => {
  using images = new Image();
  for (const [kind, quality, alpha, profile, flags] of [
    ["420", 80, false, 0, 12],
    ["422", 80, false, 2, 8],
    ["444", 80, false, 1, 0],
    ["gray", 100, true, 0, 28],
    ["gray", 80, false, 0, 28],
    ["420", 90, false, 1, 0],
    ["420", 80, true, 1, 0],
    ["420", 100, false, 1, 0],
  ] as const) {
    const raw = pattern(kind, 131, 65, alpha);
    const bytes = Buffer.from(fixture(raw, { format: "avif", quality }));
    const config = bytes.indexOf("av1C") + 4;
    assert.strictEqual(bytes[config + 1] >> 5, profile);
    assert.strictEqual(bytes[config + 2], flags);
    assert.strictEqual(bytes[bytes.indexOf("pixi") + 8], kind === "gray" ? 1 : 3);
    const offset = bytes.readUInt32BE(109);
    assert.strictEqual(offset, bytes.indexOf("mdat") + 4);
    assert.strictEqual(bytes[offset + 2] >> 5, profile);
    assert.strictEqual(
      offset + bytes.readUInt32BE(113),
      alpha ? bytes.readUInt32BE(123) : bytes.length,
    );
    assert.deepEqual(
      bytes,
      Buffer.from(
        await outputBytes(images, byteStream(fixture(raw, { format: "png" })), {
          format: "avif",
          quality,
        }),
      ),
    );
  }
});

test("AVIF alpha coding is independent of color and quality", () => {
  let expected;
  for (const [kind, quality] of [
    ["gray", 100],
    ["444", 80],
    ["420", 0],
    ["422", 100],
  ] as const) {
    const raw = pattern(kind, 127, 131, true);
    const bytes = Buffer.from(fixture(raw, { format: "avif", quality }));
    const alpha = bytes.subarray(bytes.readUInt32BE(123));
    assert.strictEqual(alpha.length, bytes.readUInt32BE(127));
    expected ??= alpha;
    assert.deepEqual(alpha, expected);
  }
});

function intraPattern(diagonal: boolean) {
  // Cross superblock boundaries with incomplete right and bottom edges.
  const width = 259,
    height = 137;
  const data = new Uint8Array(width * height * 4);
  for (let y = 0; y < height; y++)
    for (let x = 0; x < width; x++) {
      const axis = x < 128 ? x + y : x - y + 256;
      const v = diagonal ? 40 + ((axis * 19) % 160) : 80 + ((x + y) >> 4) + (x % 8) + (y % 8);
      data.set([v, v + 15, v, 255], 4 * (y * width + x));
    }
  return { width, height, data };
}

test("AVIF compresses both diagonal directions and smooth 8x8 ramps", () => {
  // Before diagonal prediction and the low-frequency 8x8 transform these
  // inputs used 14917 and 1782 bytes respectively.
  assert.ok(fixture(intraPattern(true), { format: "avif", quality: 85 }).length < 12000);
  assert.ok(fixture(intraPattern(false), { format: "avif", quality: 85 }).length < 1100);
});

test("AVIF rolling edges preserve partial superblocks across successive images", async () => {
  using images = new Image();
  for (const [diagonal, hash] of [
    [true, "6ee4b1a508a162814647884386fee0d83560d398f683c8dda8c18a76f62f6b21"],
    [false, "6ab3ec8546143b7e5ae9364bbac763b62ec699b83f56d6e36b0a3509e501ff3f"],
  ] as const) {
    const input = fixture(intraPattern(diagonal), { format: "png" });
    const output = await outputBytes(images, byteStream(input), { format: "avif", quality: 85 });
    assert.strictEqual(await sha256(output), hash);
  }
});

test("grid AVIF streams padded cells with alpha and preserves raw pixels", async () => {
  using images = new Image();
  const raw = pixels(4097, 257);
  const png = fixture(raw, { format: "png" });
  const pipe = images.input(byteStream(png));
  assert.strictEqual((await pipe.info()).width, raw.width);
  const result = await pipe.output({ format: "avif", quality: 100 });
  const chunks = [];
  for await (const chunk of result) {
    assert.ok(chunk.length <= 65536);
    chunks.push(chunk);
  }
  const file = Buffer.concat(chunks);
  assert.ok(file.includes("grid"));
  assert.ok(file.includes("auxl"));
  assert.strictEqual(
    file.compare(
      await new Response(
        await images.input(byteStream(png)).output({ format: "avif", quality: 100 }),
      ).bytes(),
    ),
    0,
  );
});
