import { assert, expect, test } from "vite-plus/test";

import { type OutputOptions, Image } from "../src/js/index.js";
import worker from "../src/js/worker.js";
import { byteStream, type Bytes } from "./bytes.ts";
import { outputBytes } from "./output.ts";
import { fixture, readPixels } from "./pixels.ts";

const image = new Image();
const stream = (bytes: Bytes) => byteStream(bytes);
const convert = (bytes: Bytes, format: OutputOptions["format"], options = {}) =>
  outputBytes(image, stream(bytes), { format, ...options });
const red = [255, 0, 0, 255],
  blue = [0, 0, 255, 255],
  clear = [0, 0, 0, 0];
const header = [71, 73, 70, 56, 57, 97, 2, 0, 1, 0, 128, 0, 0, 255, 0, 0, 0, 0, 255];
function tile(x: number, index: number, flags = 0) {
  return [33, 249, 4, flags, 7, 0, 0, 0, 44, x, 0, 0, 0, 1, 0, 1, 0, 0, 2, 2, 68 + index * 8, 1, 0];
}
const still = Uint8Array.of(...header, ...tile(0, 1), 59);

test("single-byte transparent pixel and opaque 256-color animation", async () => {
  const pixel = Uint8Array.fromBase64("R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7");
  assert.deepEqual((await readPixels(stream(pixel))).data, Uint8Array.from(clear));
  const raw = pattern(128, 128, 256);
  const frames = [40, 80].map((duration) => ({ data: raw.data, duration }));
  const gif = await convert(fixture({ ...raw, frames }, { format: "png" }), "gif");
  assert.deepEqual((await readPixels(stream(gif), { animated: true })).frames, frames);
});

test("animation frame storage survives strip boundaries and late transparency", async () => {
  const width = 67;
  const height = 131;
  const frames = Array.from({ length: 12 }, (_, i) => {
    const { data } = pattern(width, height, 7);
    data.set(i % 2 ? red : blue, i * 4);
    if (i > 3) data.set(clear, data.length - 4);
    return { data, duration: 40 + i * 10 };
  });
  const body = fixture({ width, height, frames, loop: 3 }, { format: "png" });
  const gif = await convert(body, "gif");
  const webp = await convert(body, "webp", { quality: 100 });
  for (const [input, format] of [
    [body, "png"],
    [webp, "png"],
    [gif, "png"],
    [gif, "webp"],
    [gif, "gif"],
  ] as const) {
    const out = await convert(input, format, { quality: 100 });
    const result = await readPixels(stream(out), { animated: true });
    assert.strictEqual(result.loop, 3);
    assert.strictEqual(result.frames.length, frames.length);
    for (const [i, frame] of result.frames.entries()) {
      assert.strictEqual(frame.duration, frames[i].duration);
      assert.strictEqual(Buffer.compare(frame.data, frames[i].data), 0);
    }
  }
});

test("GIF87a and GIF89a headers, fragmented data, first frame and Worker", async () => {
  for (const version of [55, 57]) {
    const bytes = still.with(4, version);
    const source = new ReadableStream({
      start(controller) {
        for (const byte of bytes) controller.enqueue(Uint8Array.of(byte));
        controller.close();
      },
    });
    const pipeline = image.input(source);
    assert.deepEqual(await pipeline.info(), { format: "gif", width: 2, height: 1 });
    const png = await pipeline.output({ format: "png" });
    assert.deepEqual((await readPixels(png)).data, Uint8Array.of(...blue, ...red));
    assert.strictEqual(source.locked, false);
    const response = await worker.fetch(
      new Request("https://test/gif", { method: "POST", body: bytes }),
    );
    assert.strictEqual(response.headers.get("Content-Type"), "image/gif");
    assert.ok(response.body);
    assert.deepEqual((await readPixels(response.body)).data, Uint8Array.of(...blue, ...red));
  }
});

test("GIF continuation survives an overlay using the same decoder", async () => {
  const bytes = Uint8Array.of(...header, ...tile(0, 1), ...tile(1, 1, 12), ...tile(0, 0), 59);
  const output = await image
    .input(stream(bytes))
    .draw(stream(still), { left: 1, top: 0 })
    .output({ format: "png" });
  const { frames } = await readPixels(output, { animated: true });
  assert.deepEqual(
    frames.map((frame) => frame.data),
    [blue, blue, red].map((first) => Uint8Array.of(...first, ...blue)),
  );
});

test("partial frames, transparent indices, restore previous and background", async () => {
  const bytes = Uint8Array.of(
    ...header,
    33,
    254,
    2,
    65,
    66,
    0,
    ...tile(0, 1),
    ...tile(1, 1, 12),
    ...tile(0, 1, 9),
    ...tile(1, 1, 1),
    59,
  );
  const expected = [
    [blue, red],
    [blue, blue],
    [blue, red],
    [clear, blue],
  ];
  for (const format of ["gif", "png", "webp"] as const) {
    const output = await convert(bytes, format, { quality: 100 });
    const { frames, loop } = await readPixels(stream(output), { animated: true });
    assert.strictEqual(loop, 1);
    assert.strictEqual(frames.length, expected.length);
    for (const [i, frame] of frames.entries()) {
      assert.strictEqual(frame.duration, 70);
      assert.deepEqual(frame.data, Uint8Array.from(expected[i].flat()));
    }
  }
  await expect(convert(bytes, "jpeg")).rejects.toBeInstanceOf(TypeError);
  await expect(convert(bytes, "avif")).rejects.toBeInstanceOf(TypeError);
  for (const format of ["jpeg", "avif"] as const)
    assert.ok((await convert(bytes, format, { animated: false })).length);
});

test("animation conversion keeps finite and infinite loops, local palettes and timing", async () => {
  for (const loop of [0, 1, 5]) {
    const frames = [red, blue].map((color, i) => ({
      duration: 40 + i * 30,
      data: Uint8Array.of(...color, ...clear),
    }));
    const animation = { width: 2, height: 1, frames, loop };
    for (const format of ["png", "webp"] as const) {
      const input = fixture(animation, { format, quality: 100 });
      const gif = await convert(input, "gif");
      const result = await readPixels(stream(gif), { animated: true });
      assert.strictEqual(result.loop, loop);
      assert.deepEqual(result.frames, frames);
      const pipeline = image.input(stream(gif)).transform({ width: 1 });
      const resized = await readPixels(await pipeline.output({ format: "gif" }), {
        animated: true,
      });
      assert.strictEqual(resized.width, 1);
      assert.strictEqual(resized.frames.length, 2);
    }
  }
});

function pattern(width: number, height: number, count: number) {
  const data = new Uint8Array(width * height * 4);
  let seed = 111;
  for (let p = 0; p < data.length; p += 4) {
    seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0;
    const rgb = ((seed >> 8) & 0xffffff) % count;
    data[p] = rgb;
    data[p + 1] = rgb >> 8;
    data[p + 2] = rgb >> 16;
    data[p + 3] = 255;
  }
  return { width, height, data };
}

test("GIF LZW width changes, clear codes, sub-block boundaries and exact palettes", async () => {
  for (const count of [1, 2, 3, 4, 5, 16, 128, 255, 256]) {
    const raw = pattern(379, 203, count);
    const encoded = await convert(fixture(raw, { format: "png" }), "gif");
    assert.deepEqual((await readPixels(stream(encoded))).data, raw.data);
  }
});

test("GIF reuses complete sub-block windows for RGBA rows without touching the raster", async () => {
  const raw = pattern(256, 512, 256);
  const encoded = await convert(fixture(raw, { format: "png" }), "gif");
  assert.ok(encoded.length > 2 * 65536);
  assert.deepEqual((await readPixels(stream(encoded))).data, raw.data);
});

test("large GIF rows preserve exact colors, late transparency and palette overflow", async () => {
  using images = new Image();
  const width = 2049;
  const height = 2048;
  const data = new Uint8Array(width * height * 4);
  const pixels = new Uint32Array(data.buffer);
  for (let i = 0; i < pixels.length; i++) pixels[i] = 0xff000000 | (i % 255);
  pixels[pixels.length - 1] = 0;
  for (const overflow of [false, true]) {
    // Transparency occupies one slot, so the last opaque color may force
    // a histogram after almost the entire image used exact indices.
    if (overflow) pixels[pixels.length - 2] = 0xff00ffff;
    const png = fixture({ width, height, data }, { format: "png" });
    const encode = async (resident: boolean) => {
      const pipe = images.input(stream(png));
      const body = await (resident ? pipe.transform({}).transform({}) : pipe).output({
        format: "gif",
      });
      return new Response(body).bytes();
    };
    const gif = await encode(false);
    assert.equal(Buffer.compare(gif, await encode(true)), 0);
    const resize = async (resident: boolean) => {
      const pipe = images.input(stream(gif));
      if (!resident) assert.equal((await pipe.info()).width, width);
      const body = await (resident ? pipe.transform({}) : pipe)
        .transform({ width: 723 })
        .output({ format: "png" });
      return new Response(body).bytes();
    };
    assert.equal(Buffer.compare(await resize(false), await resize(true)), 0);
  }
});

test("GIF palette preserves blue shades and handles transparency in the next chunk", async () => {
  const width = 256,
    height = 129;
  const data = new Uint8Array(width * height * 4);
  for (let i = 0; i < width * height; i++) data.set([10, 20, i % 255, 255], i * 4);
  data.set(clear, data.length - 4);
  const encode = () => convert(fixture({ width, height, data }, { format: "png" }), "gif");
  assert.deepEqual((await readPixels(stream(await encode()))).data, data);
  data.set([10, 20, 255, 255], 0);
  const reduced = await readPixels(stream(await encode()));
  assert.deepEqual([...reduced.data.slice(-4)], clear);
  for (let i = 0; i < data.length - 4; i += 4)
    if (Math.abs(data[i + 2] - reduced.data[i + 2]) > 7) assert.fail("blue outside histogram bin");
});

test("GIF partitions all 32768 occupied bins and assigns their mean colors", async () => {
  const width = 256,
    height = 128;
  const data = new Uint8Array(width * height * 4);
  for (let bin = 0; bin < width * height; bin++) {
    data.set([(bin & 31) * 8, ((bin >> 5) & 31) * 8, (bin >> 10) * 8, 255], bin * 4);
  }
  const gif = await convert(fixture({ width, height, data }, { format: "png" }), "gif");
  const reduced = await readPixels(stream(gif));
  const groups = new Map<number, { sums: number[]; count: number }>();
  for (let p = 0; p < data.length; p += 4) {
    const rgb = reduced.data[p] | (reduced.data[p + 1] << 8) | (reduced.data[p + 2] << 16);
    const group = groups.get(rgb) ?? { sums: [0, 0, 0], count: 0 };
    for (let c = 0; c < 3; c++) group.sums[c] += data[p + c];
    group.count++;
    groups.set(rgb, group);
  }
  assert.equal(groups.size, 256);
  for (const [rgb, group] of groups) {
    for (let c = 0; c < 3; c++) {
      assert.equal((rgb >> (8 * c)) & 255, Math.round(group.sums[c] / group.count));
    }
  }
});

test("bad GIF lengths, indices, dimensions, dictionaries and frame budgets reject and release", async () => {
  for (const bad of [
    still.subarray(0, -1),
    still.with(27, 42),
    still.with(28, 2),
    still.with(37, 9),
    still.with(39, 124),
    still.with(39, 84),
    still.with(40, 0),
    Uint8Array.of(...header, ...Array(257).fill(tile(0, 1)).flat(), 59),
    still.with(7, 255),
  ] as const) {
    const body = stream(bad);
    await expect(outputBytes(image, body, { format: "gif" })).rejects.toThrow();
    assert.strictEqual(body.locked, false);
  }
  const reader = (await image.input(stream(still)).output({ format: "gif" })).getReader();
  await reader.read();
  await reader.cancel();
  assert.ok((await convert(still, "png")).length);
});

test("GIF block windows preserve the descriptor after a long comment and fragmented LZW codes", async () => {
  const comment = Buffer.alloc(256 * 270, 65);
  for (let i = 0; i < comment.length; i += 256) comment[i] = 255;
  const bytes = Buffer.concat([
    Uint8Array.of(...header, 33, 254),
    comment,
    Uint8Array.of(0, ...tile(0, 1), ...tile(1, 1), 59),
  ]);
  const expected = await convert(bytes, "png");
  for (const n of [257, 4093, 65535]) {
    let pos = 0;
    const body = new ReadableStream<Bytes>({
      pull(controller) {
        if (pos === bytes.length) return controller.close();
        const end = bytes.length - pos < 128 ? pos + 1 : Math.min(pos + n, bytes.length - 64);
        controller.enqueue(bytes.subarray(pos, end));
        pos = end;
      },
    });
    assert.deepEqual(await outputBytes(image, body, { format: "png" }), expected);
  }
});
