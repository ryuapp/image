import { assert, expect, test } from "vite-plus/test";

import { Image } from "../src/js/index.js";
import { type Bytes } from "./bytes.ts";
import { createCodec } from "./codec.ts";
import { readPixels } from "./pixels.ts";
import { transform } from "./reference/transform.js";

// One million 8x8 grayscale blocks without a 64 MP raw fixture. Each DC
// difference alternates between +1 and -1, AC ends immediately. Separate
// the DC and AC scans for SOF2 so both entropy cursors span many bands.
function largeJpeg(progressive: boolean, width = 8000, height = 8000) {
  const parts = [Buffer.from([255, 216])];
  function marker(id: number, ...payload: number[]) {
    const n = payload.length + 2;
    parts.push(Buffer.from([255, id, n >> 8, n & 255, ...payload]));
  }
  marker(219, 0, ...Array(64).fill(128));
  marker(
    progressive ? 194 : 192,
    8,
    height >> 8,
    height & 255,
    width >> 8,
    width & 255,
    1,
    1,
    17,
    0,
  );
  const blocks = Math.ceil(width / 8) * Math.ceil(height / 8);
  const counts = [1, ...Array(15).fill(0)];
  marker(196, 0, ...counts, 1, 16, ...counts, 0);
  marker(218, 1, 1, 0, 0, progressive ? 0 : 63, 0);
  if (progressive) {
    parts.push(Buffer.alloc(blocks / 4, 0x44));
    marker(218, 1, 1, 0, 1, 63, 0);
    parts.push(Buffer.alloc(blocks / 8));
  } else {
    // 010 000 repeated four times.
    parts.push(Buffer.alloc((blocks * 3) / 8, Buffer.from([0x41, 0x04, 0x10])));
  }
  parts.push(Buffer.from([255, 217]));
  return Buffer.concat(parts);
}

function split(bytes: Bytes) {
  let pos = 0;
  return new ReadableStream({
    pull(controller) {
      if (pos >= bytes.length) controller.close();
      else controller.enqueue(bytes.subarray(pos, (pos += 997)));
    },
  });
}

test("auto crop preserves JPEG strip geometry after info for both scan modes", async () => {
  using image = new Image();
  let previous;
  for (const progressive of [false, true]) {
    const pipeline = image.input(split(largeJpeg(progressive, 6144, 4096)));
    assert.equal((await pipeline.info()).width, 6144);
    const result = await pipeline
      .transform({ width: 768, height: 384, fit: "cover", gravity: "auto" })
      .output({ format: "png" });
    const { width, height, data } = await readPixels(result);
    assert.deepEqual([width, height], [768, 384]);
    // Crop removes rows only. Each column corresponds to one 8x8 DC block.
    const row = Buffer.alloc(768 * 4, Buffer.from([144, 144, 144, 255, 128, 128, 128, 255]));
    assert.equal(Buffer.compare(data, Buffer.alloc(data.length, row)), 0);
    if (previous) assert.deepEqual(data, previous);
    previous = data;
  }
});

test("full-resolution JPEG smart crops match the canvas across scan modes", async () => {
  using image = new Image();
  // An odd number of blocks per row shifts the pattern across band boundaries.
  // The target height rules out a reduced IDCT even for the narrow crop.
  for (const progressive of [false, true]) {
    const input = largeJpeg(progressive, 2305, 1856);
    const options = { width: 383, height: 1141, fit: "crop", gravity: "auto" } as const;
    const full = await image
      .input(split(input))
      .transform({})
      .transform(options)
      .output({ format: "png" });
    const expected = await new Response(full).bytes();
    const pipe = image.input(split(input));
    if (progressive) assert.equal((await pipe.info()).height, 1856);
    const cropped = await pipe.transform(options).output({ format: "png" });
    assert.deepEqual(await new Response(cropped).bytes(), expected);
  }
});

test("lossless WebP size and payload agree across JPEG replays", async () => {
  using image = new Image();
  for (const progressive of [false, true]) {
    const input = largeJpeg(progressive, 2305, 1856);
    const pipe = image.input(split(input));
    if (progressive) assert.equal((await pipe.info()).width, 2305);
    const webp = await new Response(await pipe.output({ format: "webp", quality: 100 })).bytes();
    assert.equal(new DataView(webp.buffer, webp.byteOffset).getUint32(4, true), webp.length - 8);
    // A multi-step pipeline retains its encoded partitions in one pass.
    const expected = await image
      .input(split(input))
      .transform({})
      .transform({})
      .output({ format: "webp", quality: 100 });
    assert.equal(Buffer.compare(webp, await new Response(expected).bytes()), 0);
  }
});

test("64 MP sequential and progressive JPEG produce identical reduced samples", async () => {
  using image = new Image();
  let expected;
  for (const progressive of [false, true] as const) {
    const input = split(largeJpeg(progressive));
    const pipe = image.input(input);
    assert.deepEqual(await pipe.info(), { format: "jpeg", width: 8000, height: 8000 });
    const output = await pipe.transform({ width: 1000 }).output({ format: "png" });
    const decoded = await readPixels(output);
    assert.strictEqual(input.locked, false);
    assert.strictEqual(decoded.width, 1000);
    assert.strictEqual(decoded.height, 1000);
    assert.deepEqual([...decoded.data.subarray(0, 8)], [144, 144, 144, 255, 128, 128, 128, 255]);
    expected ??= Buffer.alloc(decoded.data.length, decoded.data.subarray(0, 8));
    assert.strictEqual(expected.compare(decoded.data), 0);
  }
});

test("large scans reject truncation and oversized frames, then recover on the same instance", async () => {
  using image = new Image();
  for (const progressive of [false, true] as const) {
    const src = largeJpeg(progressive);
    const broken = split(src.subarray(0, src.length - 17));
    await expect(
      image
        .input(broken)
        .transform({ width: 640 })
        .output({ format: "jpeg" })
        .then((body) => new Response(body).bytes()),
    ).rejects.toMatchObject({ name: "Error" });
    assert.strictEqual(broken.locked, false);
    await expect(
      image.input(split(largeJpeg(progressive, 16000, 12501))).info(),
    ).rejects.toBeInstanceOf(RangeError);
    await expect(
      image.input(split(largeJpeg(progressive, 10000, 10016))).output({ format: "webp" }),
    ).rejects.toBeInstanceOf(RangeError);
  }
  const result = await image
    .input(split(largeJpeg(true)))
    .transform({ width: 1280 })
    .output({ format: "webp", quality: 80 });
  const decoded = await readPixels(result);
  assert.strictEqual(decoded.width, 1280);
  assert.strictEqual(decoded.height, 1280);
});

test("large reduced IDCT strips keep filter coordinates across band boundaries", async () => {
  using image = new Image();
  // Compare against a single, uninterrupted resample. Even constant
  // columns can round differently at different sampling positions.
  const codec = createCodec();
  const bars = Buffer.alloc(32, 255);
  for (let i = 0; i < 8; i++) bars.fill(i < 4 ? 144 : 128, i * 4, i * 4 + 3);
  const reference = { width: 4000, height: 2120, data: Buffer.alloc(4000 * 2120 * 4, bars) };
  const options = { width: 2001 };
  const pipe = image.input(split(largeJpeg(true, 8000, 4240)));
  const stream = await pipe.transform(options).output({ format: "png" });
  const { data, width, height } = await readPixels(stream);
  assert.strictEqual(width, 2001);
  assert.strictEqual(height, 1061);
  const expected = transform(codec, reference, options);
  assert.strictEqual(Buffer.compare(data, expected.data), 0);
});

test("JPEG windows preserve alternating block rows through a fractional resize", async () => {
  using image = new Image();
  // An odd number of blocks flips the pattern on every MCU row.
  // Dropping or repeating even one scanline changes the filtered result.
  const width = 2052;
  const height = 1536;
  const tile = Buffer.alloc(width * 8 * 4, 255);
  for (let y = 0; y < 8; y++) {
    for (let x = 0; x < width; x++) {
      const p = (y * width + x) * 4;
      tile.fill((x ^ y) & 4 ? 128 : 144, p, p + 3);
    }
  }
  const options = { width: 1281 };
  const reference = { width, height, data: Buffer.alloc(width * height * 4, tile) };
  const expected = transform(createCodec(), reference, options);
  for (const progressive of [false, true]) {
    const input = split(largeJpeg(progressive, width * 2, height * 2));
    const output = await image.input(input).transform(options).output({ format: "png" });
    const actual = await readPixels(output);
    assert.strictEqual(Buffer.compare(actual.data, expected.data), 0);
  }
});

test("200 MP class JPEG scans resume after inspection", async () => {
  using image = new Image();
  let expected;
  for (const progressive of [false, true] as const) {
    const bytes = largeJpeg(progressive, 16000, 12496);
    const pipe = image.input(split(bytes));
    assert.strictEqual((await pipe.info()).height, 12496);
    const result = await pipe.transform({ width: 1280 }).output({ format: "png" });
    const out = await readPixels(result);
    assert.strictEqual(out.width, 1280);
    assert.strictEqual(out.height, 1000);
    expected ??= Buffer.from(out.data);
    assert.strictEqual(expected.compare(out.data), 0);
  }
});

test.runIf(process.env.LARGE_VERIFY === "1")(
  "100 MP sequential and progressive JPEG produce the same full-size WebP",
  async () => {
    using image = new Image();
    let expected;
    for (const progressive of [false, true] as const) {
      const src = split(largeJpeg(progressive, 12500, 8000));
      const out = await image.input(src).output({ format: "webp" });
      const file = Buffer.from(await new Response(out).arrayBuffer());
      assert.strictEqual(src.locked, false);
      assert.deepEqual(await image.input(split(file)).info(), {
        width: 12500,
        height: 8000,
        format: "webp",
      });
      expected ??= file;
      assert.strictEqual(file.compare(expected), 0);
    }
  },
  30000,
);
