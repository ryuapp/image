import { assert, expect, test } from "vite-plus/test";

import { Image } from "../src/js/index.js";
import worker from "../src/js/worker.js";
import { byteStream } from "./bytes.ts";
import { createCodec } from "./codec.ts";
import { outputBytes } from "./output.ts";
import { fixture } from "./pixels.ts";
import { transform } from "./reference/transform.js";
import { sha256 } from "./sha256.ts";

function pixels(width: number, height: number, channels: number) {
  let state = 31;
  const data = new Uint8Array(width * height * 4);
  for (let p = 0; p < data.length; p += 4) {
    state = Math.imul(state, 1664525) + 1013904223;
    data[p] = state >>> 24;
    data[p + 1] = channels < 3 ? data[p] : state >>> 16;
    data[p + 2] = channels < 3 ? data[p] : state >>> 8;
    data[p + 3] = channels % 2 ? 255 : state;
  }
  return { width, height, data };
}

test("VarDCT preserves sections across ANS growth and workspace reuse", async () => {
  using image = new Image();
  for (const [width, height, hash] of [
    [256, 256, "368805efe0933f9421c39d104ad1e6775e7a63e1af575b6c8be50f84811deaac"],
    [9, 9, "6abc736adff9a369a1ecb4c69022f2cc58b84f17ac657999c894d91b50c0fe6b"],
    [257, 259, "8b2a0453d52ad9b9b0a84399374aee1579f660b520ce7378291c1ba85487f39e"],
    [2049, 37, "1cfb364dee3b4d4aebd46b2967896292a507728c1a71d9e221b89322d0602044"],
    [33, 4105, "d4357fe4f224679618551bebc89efba3a00b3b9af7b8038afc8f355f498560ab"],
  ] as const) {
    const png = fixture(pixels(width, height, 3), { format: "png" });
    const bytes = await outputBytes(image, byteStream(png), { format: "jxl", quality: 99 });
    assert.strictEqual(await sha256(bytes), hash);
  }
});

test("VarDCT preserves wide DC residuals across blocks and LF groups", async () => {
  using image = new Image();
  // These streams were independently decoded with libjxl. Alternate full
  // chroma and luma steps to exercise both predictors on the same instance.
  for (const [width, height, luma, hash] of [
    [65, 3, false, "97e8740466c777a4da0abf719e1313188e110b82076a57a109e2d82faf3293dc"],
    [257, 259, true, "bc79d0d9aa2b81c195abbe02be340004c6893ffbd42f0a683b4c69b3f671b34a"],
    [2049, 17, false, "ae75f7354e9e11d7c338fd1b0947f2ace8d5d34ea4714a75a0f2d0ffef8cb3cd"],
  ] as const) {
    const raw = pixels(width, height, 3);
    for (let p = 0; p < raw.data.length; p += 4) {
      const x = (p / 4) % width;
      const y = Math.floor(p / 4 / width);
      const v = (x ^ (luma ? y : 0)) & 8 ? 255 : 0;
      raw.data[p] = v;
      raw.data[p + 1] = luma ? v : 255 - v;
      raw.data[p + 2] = luma && p === 0 ? 1 : v;
    }
    const png = fixture(raw, { format: "png" });
    const bytes = await outputBytes(image, byteStream(png), { format: "jxl", quality: 99 });
    assert.strictEqual(await sha256(bytes), hash);
  }
});

test("JPEG XL defaults to 85 and supports lossy and lossless output", async () => {
  using image = new Image();
  const raw = pixels(257, 63, 3);
  for (let p = 0; p < raw.data.length; p += 4) {
    const x = (p / 4) % raw.width;
    const y = Math.floor(p / 4 / raw.width);
    raw.data[p] = x;
    raw.data[p + 1] = y * 3;
    raw.data[p + 2] = (x + y) / 2;
  }
  const body = fixture(raw, { format: "png" });
  const encode = (quality?: number) =>
    outputBytes(image, byteStream(body), { format: "jxl", quality });
  const bytes = await encode();
  assert.deepEqual([...bytes.slice(0, 2)], [255, 10]);
  assert.deepEqual(await encode(85), bytes);
  const exact = await encode(100);
  assert.ok(bytes.length < exact.length);
  assert.ok((await encode(0)).length < bytes.length);
  assert.deepEqual(await encode(100), exact);
  for (const q of [-1, 101, NaN]) await expect(encode(q)).rejects.toThrow();
  await expect(outputBytes(image, byteStream(bytes))).rejects.toThrow();
});

test("JPEG XL row reduction matches a full canvas resize including alpha", async () => {
  using image = new Image();
  const raw = pixels(801, 531, 4);
  const options = { width: 263 };
  const resized = transform(createCodec(), raw, options);
  const source = fixture(resized, { format: "png" });
  for (const quality of [85, 100]) {
    const output = { format: "jxl", quality } as const;
    const expected = await outputBytes(image, byteStream(source), output);
    for (const format of ["png", "webp"]) {
      const input = fixture(raw, { format, quality: 100 });
      const stream = await image.input(byteStream(input)).transform(options).output(output);
      assert.strictEqual(Buffer.compare(await new Response(stream).bytes(), expected), 0);
    }
  }
});

test("JPEG XL groups survive cancellation and reuse of the instance", async () => {
  using image = new Image();
  const body = fixture(pixels(513, 257, 4), { format: "png" });
  const output = () => image.input(byteStream(body)).output({ format: "jxl" });
  const reader = (await output()).getReader();
  const first = (await reader.read()).value;
  assert.ok(first);
  await reader.cancel();
  await outputBytes(image, byteStream(body), { format: "jpeg" });
  const bytes = await new Response(await output()).bytes();
  assert.deepEqual(bytes.subarray(0, first.length), first);
  assert.ok(bytes.length > 65536);
});

test("JXL sections and animation frames reuse the stream directory independently", async () => {
  using image = new Image();
  const still = fixture(pixels(513, 259, 3), { format: "png" });
  const { width, height, data } = pixels(17, 19, 4);
  const frame = { data, duration: 100 };
  const frames = [frame, { data: data.toReversed(), duration: 50 }];
  const animated = fixture({ width, height, frames, loop: 0 }, { format: "png" });
  const animation = () =>
    outputBytes(image, byteStream(animated), { format: "png", animated: true });
  const groups = () => outputBytes(image, byteStream(still), { format: "jxl", quality: 85 });
  const expectedFrames = await animation();
  const expectedGroups = await groups();
  assert.strictEqual(Buffer.compare(await animation(), expectedFrames), 0);
  assert.strictEqual(Buffer.compare(await groups(), expectedGroups), 0);
});

test("JPEG XL Worker output requires explicit animation flattening", async () => {
  const { width, height, data } = pixels(17, 19, 4);
  const frame = { data, duration: 100 };
  const body = fixture({ width, height, frames: [frame, frame], loop: 0 }, { format: "png" });
  const post = (query: string) =>
    worker.fetch(new Request("https://example.org/jxl" + query, { method: "POST", body }));
  assert.strictEqual((await post("")).status, 400);
  const result = await post("?animated=false&width=9");
  assert.strictEqual(result.status, 200);
  assert.strictEqual(result.headers.get("content-type"), "image/jxl");
  assert.deepEqual([...(await result.bytes()).slice(0, 2)], [255, 10]);
});

test("Modular planes preserve scalar tails around full groups", async () => {
  using image = new Image();
  // One full group, a seven-pixel right edge and a one-row bottom edge.
  for (const [channels, hash] of [
    [1, "6d3dee2d0f7e3832f16586bbe1828c1305b28ba634c43943d8199fe7938c435f"],
    [2, "65f2f6ea25c4daf3ff9b6835bc47d2df5c0edc2512f58e9d4310ed4c5805c121"],
    [3, "cdbce49f1ee4655424163a6e1f8633532e83d80c9149257cce0e979e6e64b9b7"],
    [4, "fbcc475bde60181e93577e641fe6d2be6fe6bacdc6dab9cf231f42cc0b5e82f0"],
  ] as const) {
    const png = fixture(pixels(263, 257, channels), { format: "png" });
    const data = await outputBytes(image, byteStream(png), { format: "jxl", quality: 100 });
    assert.strictEqual(await sha256(data), hash);
  }
});

test("lossless JPEG XL replays gray stripes when color and alpha arrive late", async () => {
  using image = new Image();
  const late = pixels(65, 769, 1);
  late.data.set([21, 37, 45, 255], 65 * 512 * 4);
  late.data.set([21, 37, 45, 128], late.data.length - 4);
  const encoded = await outputBytes(
    image,
    byteStream(fixture(late, { format: "webp", quality: 100 })),
    {
      format: "jxl",
      quality: 100,
    },
  );
  const png = fixture(late, { format: "png" });
  const expected = await outputBytes(image, byteStream(png), { format: "jxl", quality: 100 });
  assert.deepEqual(encoded, expected);
});
