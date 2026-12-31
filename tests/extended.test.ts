import { deflateSync, crc32 } from "node:zlib";

import { assert, expect, test } from "vite-plus/test";

import { Image } from "../src/js/index.js";
import { byteStream, type Bytes } from "./bytes.ts";
import { type Fixture, scanJpeg, fixture, readPixels, samplePng } from "./pixels.ts";
const im = new Image();
function pixels(width: number, height: number, seed = 0) {
  const data = Uint8Array.from(
    { length: width * height * 4 },
    (_, i) => (i * 13 + (i >> 5) + seed) % 256,
  );
  return { width, height, data };
}
for (const format of ["png", "webp"] as const)
  test(format + " animation preserves frame timing, loop count and RGBA", async () => {
    const frames = [0, 1, 2].map((i) => ({ data: pixels(51, 39, i * 11).data, duration: 43 + i }));
    const source = { width: 51, height: 39, frames, loop: 5 };
    const bytes = fixture(source, { format, quality: 100 });
    assert.deepEqual(await readPixels(byteStream(bytes), { animated: true }), source);
    assert.deepEqual(
      (await readPixels(byteStream(bytes), { animated: false })).data,
      frames[0].data,
    );
    await expect(readPixels(byteStream(bytes.slice(0, -8)), { animated: true })).rejects.toThrow();
  });
test("APNG control records survive a stream yield at every byte", async () => {
  using images = new Image();
  const frames = [0, 1, 2].map((i) => ({ data: pixels(7, 5, 11 * i).data, duration: 40 + i }));
  const source = { width: 7, height: 5, frames, loop: 3 };
  const bytes = fixture(source, { format: "png", quality: 100 });
  let offset = 0;
  const stream = new ReadableStream<Bytes>({
    pull(controller) {
      if (offset === bytes.length) controller.close();
      else {
        controller.enqueue(bytes.slice(offset, offset + 1));
        offset += 1;
      }
    },
  });
  const output = await images.input(stream).output({ format: "png", animated: true });
  assert.deepEqual(await readPixels(output, { animated: true }), source);
});
test("progressive scans agree with baseline for odd MCU sizes", async () => {
  for (const width of [81, 40, 19, 9]) {
    const render = async (progressive: boolean) =>
      readPixels(
        await im
          .input(byteStream(scanJpeg(81, 65, progressive)))
          .transform({ width })
          .output({ format: "png" }),
      );
    assert.deepEqual(await render(true), await render(false));
  }
});

test("JPEG inspection resumes all component layouts on the same instance", async () => {
  using images = new Image();
  for (const components of [4, 1, 3] as const) {
    const render = async (progressive: boolean, inspect: boolean) => {
      const pipe = images.input(byteStream(scanJpeg(33, 19, progressive, components)));
      if (inspect) assert.deepEqual(await pipe.info(), { format: "jpeg", width: 33, height: 19 });
      return readPixels(await pipe.output({ format: "png" }));
    };
    const expected = await render(false, false);
    assert.deepEqual(await render(false, true), expected);
    assert.deepEqual(await render(true, true), expected);
  }
});

async function unsupported(b: Bytes) {
  const input = () => byteStream(b);
  await expect(readPixels(input())).rejects.toBeInstanceOf(TypeError);
  await expect(im.input(input()).info()).rejects.toBeInstanceOf(TypeError);
}

// Independent ImageMagick encodes of a grayscale ramp (pixel i = i * 23 mod 256).
test("reject arithmetic sequential and progressive JPEG", async () => {
  await Promise.all(
    [
      "/9j/4AAQSkZJRgABAQAAAQABAAD/2wBDAAQDAwQDAwQEBAQFBQQFBwsHBwYGBw4KCggLEA4RERAOEA8SFBoWEhMYEw8QFh8XGBsbHR0dERYgIh8cIhocHRz/yQALCAAJABEBAREA/8wABgAQEAX/2gAIAQEAAD8A/ot0JKbRkw//AOjDCcG4xHaWpFnG+5++UPfIY2K7Oxdl9GWYUW93S79Lm2egANCfMJNSTlFvcn2rHMk9fIv9+MlEggB3YW3/AFWDJDxrNtzmMbCAylSAUxgG/lVQyEXZz6c8hBcYLu2EJpGxDlg7/wCHEp6qf/7k0QelVAuOjj9YDG6L82U7irdtIwLYHLMCVoD/2Q==",
      "/9j/4AAQSkZJRgABAQAAAQABAAD/2wBDAAQDAwQDAwQEBAQFBQQFBwsHBwYGBw4KCggLEA4RERAOEA8SFBoWEhMYEw8QFh8XGBsbHR0dERYgIh8cIhocHRz/ygALCAAJABEBAREA/8wABAAQ/9oACAEBAAAAAfzpAb/Licic/8wABBAF/9oACAEBAAEFAptgza3ONr+9bmEszQ0q7nQo/8wABBAF/9oACAEBAAY/AhRC7OJa0eB+4KAjB3cNbBcgCl67DoyTwS6QW5Euic4fREllQy9SI20NOHarFOKvImnKDimg/8wABBAF/9oACAEBAAE/IfUJEx7cYzY6/wB2rzCkVORRCwBxf1iwZYunYWRI1AFg/9oACAEBAAAAEKD/zAAEEAX/2gAIAQEAAT8Q1yb49ycNONVa9akL1Rxi51LB3Nkj44GezTUCpsOcSP/Z",
    ].map((s) => unsupported(Buffer.from(s, "base64"))),
  );
});

test("12-bit extended sequential JPEG with a category 12 DC difference", async () => {
  const counts = [1, ...Array(15).fill(0)];
  const source = Uint8Array.of(
    255,
    216,
    255,
    219,
    0,
    67,
    0,
    ...Array(64).fill(1),
    255,
    193,
    0,
    11,
    12,
    0,
    8,
    0,
    8,
    1,
    1,
    17,
    0,
    255,
    196,
    0,
    38,
    0,
    ...counts,
    12,
    16,
    ...counts,
    0,
    255,
    218,
    0,
    8,
    1,
    1,
    0,
    0,
    63,
    0,
    0x40,
    0x03,
    255,
    217,
  );
  const out = await readPixels(byteStream(source));
  assert.ok(out.data.every((v, i) => v === (i % 4 === 3 ? 255 : 144)));
  source[75] = 8;
  await expect(readPixels(byteStream(source))).rejects.toThrow();
});

test("4096 square lossless WebP fits the reduced decode path", async () => {
  // Single-symbol trees encode the same opaque green pixel without per-pixel bits.
  const input = Buffer.from(
    "524946461e000000574542505650384c110000002f0000000007d0d6b674aeff8188e87f0000",
    "hex",
  );
  input.writeUInt32LE(4095 | (4095 << 14), 21);
  await expect(readPixels(byteStream(input))).rejects.toBeInstanceOf(RangeError);
  const res = await im
    .input(byteStream(input))
    .transform({ width: 2048 })
    .output({ format: "webp", quality: 100 });
  const out = await readPixels(res);
  assert.strictEqual(out.width, 2048);
  assert.strictEqual(out.height, 2048);
  const color = [45, 173, 115, 255];
  assert.ok(out.data.every((v, i) => v === color[i % 4]));
});

function blackPng(width: number, height: number, interlace = false, level = -1) {
  function chunk(name: string, data: Bytes) {
    const b = Buffer.alloc(data.length + 12);
    b.writeUInt32BE(data.length);
    b.write(name, 4);
    b.set(data, 8);
    b.writeUInt32BE(crc32(b.subarray(4, -4)), b.length - 4);
    return b;
  }
  const header = Buffer.alloc(13);
  header.writeUInt32BE(width);
  header.writeUInt32BE(height, 4);
  header[8] = 1;
  header[12] = +interlace;
  const passes = interlace
    ? [
        [0, 0, 8, 8],
        [4, 0, 8, 8],
        [0, 4, 4, 8],
        [2, 0, 4, 4],
        [0, 2, 2, 4],
        [1, 0, 2, 2],
        [0, 1, 1, 2],
      ]
    : [[0, 0, 1, 1]];
  let size = 0;
  for (const [x, y, dx, dy] of passes)
    size += Math.ceil((height - y) / dy) * (1 + Math.ceil((width - x) / (dx * 8)));
  return Buffer.concat([
    Buffer.from("89504e470d0a1a0a", "hex"),
    chunk("IHDR", header),
    chunk("IDAT", deflateSync(Buffer.alloc(size), { level })),
    chunk("IEND", Buffer.alloc(0)),
  ]);
}

test("16 MP PNG can be reduced, never returned as an oversized raw buffer", async () => {
  const b = blackPng(4096, 4096);
  await expect(readPixels(byteStream(b))).rejects.toBeInstanceOf(RangeError);
  const res = await im.input(byteStream(b)).transform({ width: 500 }).output({ format: "png" });
  const out = await readPixels(res);
  assert.strictEqual(out.width, 500);
  assert.strictEqual(out.height, 500);
  assert.ok(out.data.every((v, i) => v === (i % 4 === 3 ? 255 : 0)));
});

test("reject DNL without reading ahead to the end of the first scan", async () => {
  for (const sof of [192, 194, 195]) {
    const b = Buffer.from(scanJpeg(17, 9, sof === 194));
    const marker = b.indexOf(Buffer.from([255, sof === 194 ? 194 : 192]));
    assert.ok(marker > 0);
    b[marker + 1] = sof;
    b.writeUInt16BE(0, marker + 5);
    const withDnl = Buffer.concat([
      b.subarray(0, -2),
      Buffer.from([255, 220, 0, 4, 0, 9, 255, 217]),
    ]);
    await unsupported(withDnl);
    assert.strictEqual(withDnl.readUInt16BE(marker + 5), 0);
  }
});

test("reject four-component predictive JPEG", async () => {
  const bytes = Uint8Array.of(
    255,
    216,
    255,
    195,
    0,
    20,
    8,
    0,
    1,
    0,
    1,
    4,
    1,
    17,
    0,
    2,
    17,
    0,
    3,
    17,
    0,
    4,
    17,
    0,
    255,
    196,
    0,
    20,
    0,
    1,
    ...Array(15).fill(0),
    0,
    255,
    218,
    0,
    14,
    4,
    1,
    0,
    2,
    0,
    3,
    0,
    4,
    0,
    1,
    0,
    0,
    15,
    255,
    217,
  );
  await unsupported(bytes);
});

test("APNG fractional and long delays survive re-encoding", async () => {
  const durations = [1000 / 60, 1000 / 65535, 0, 65535000, 90000, (1000 * 12345) / 54321];
  const a = {
    width: 1,
    height: 1,
    loop: 1,
    frames: durations.map((duration) => ({ data: Uint8Array.of(1, 2, 3, 255), duration })),
  };
  const encode = (source: Fixture) => fixture(source, { format: "png" });
  const roundtrip = (value: Fixture) => readPixels(byteStream(encode(value)), { animated: true });
  const b = await roundtrip(await roundtrip(a));
  for (let i = 0; i < durations.length; i++)
    assert.ok(Math.abs(b.frames[i].duration - durations[i]) < 1e-9);
});

test("large animated WebP retains background rows on both sides of the first frame", async () => {
  using image = new Image();
  const background = [17, 34, 51, 255];
  const frames = [1, 2].map((v) => ({ data: Uint8Array.of(v, 12, 9, 255), duration: 50 }));
  const bytes = Buffer.from(fixture({ width: 1, height: 1, background, frames }, { quality: 100 }));
  // A 2049-square canvas uses the streamed compositor. Put the first
  // pixel halfway down the canvas and the second at the top.
  bytes.writeUIntLE(2048, 24, 3);
  bytes.writeUIntLE(2048, 27, 3);
  bytes.writeUIntLE(512, bytes.indexOf("ANMF") + 11, 3);
  const output = await image
    .input(byteStream(bytes))
    .transform({ width: 64 })
    .output({ format: "png" });
  const result = await readPixels(output, { animated: true });
  assert.strictEqual(result.frames.length, 2);
  for (const { data } of result.frames) {
    assert.deepEqual([...data.slice(0, 4)], background);
    assert.deepEqual([...data.slice(-4)], background);
  }
});

test("WebP ANIM background is BGRA and applied to partial frames after disposal", async () => {
  const background = [17, 34, 51, 255];
  const b = Buffer.from(
    fixture(
      {
        width: 1,
        height: 1,
        background,
        frames: [1, 2].map((v) => ({ data: Uint8Array.of(v, 12, 9, 255) })),
      },
      { quality: 100 },
    ),
  );
  b[24] = 2; // canvas now three pixels wide
  const first = b.indexOf("ANMF"),
    second = b.indexOf("ANMF", first + 4);
  b[first + 8 + 15] |= 1;
  b[second + 8] = 1; // x offset in pairs
  const a = await readPixels(byteStream(b), { animated: true });
  assert.deepEqual(a.background, background);
  assert.deepEqual([...a.frames[0].data], [1, 12, 9, 255, ...background, ...background]);
  assert.deepEqual([...a.frames[1].data], [...background, ...background, 2, 12, 9, 255]);
  assert.deepEqual((await readPixels(byteStream(b), { animated: false })).data, a.frames[0].data);
});

// FFmpeg ljpeg, 8x6 full-range 4:2:0 with neutral chroma and a luma ramp.
test("reject predictive JPEG with interleaved 2x2 luma MCUs", async () => {
  const b = Buffer.from(
    "/9j//gAQTGF2YzYyLjExLjEwMAD/xAGiAAABBQEBAQEBAQAAAAAAAAAAAQIDBAUGBwgJCgsBAAMBAQEBAQEBAQEAAAAAAAABAgMEBQYHCAkKCxAAAgEDAwIEAwUFBAQAAAF9AQIDAAQRBRIhMUEGE1FhByJxFDKBkaEII0KxwRVS0fAkM2JyggkKFhcYGRolJicoKSo0NTY3ODk6Q0RFRkdISUpTVFVWV1hZWmNkZWZnaGlqc3R1dnd4eXqDhIWGh4iJipKTlJWWl5iZmqKjpKWmp6ipqrKztLW2t7i5usLDxMXGx8jJytLT1NXW19jZ2uHi4+Tl5ufo6erx8vP09fb3+Pn6EQACAQIEBAMEBwUEBAABAncAAQIDEQQFITEGEkFRB2FxEyIygQgUQpGhscEJIzNS8BVictEKFiQ04SXxFxgZGiYnKCkqNTY3ODk6Q0RFRkdISUpTVFVWV1hZWmNkZWZnaGlqc3R1dnd4eXqCg4SFhoeIiYqSk5SVlpeYmZqio6Slpqeoqaqys7S1tre4ubrCw8TFxsfIycrS09TV1tfY2dri4+Tl5ufo6ery8/T19vf4+fr/wwARCAAGAAgDASIAAhEAAxEA/9oADAMBAAIQAxABAAD5/wCr9Y6sOr6vq+rDq+r+KurD4q6vq+rD1jq/lfqw+Kur6vqw6vq+r6sOr6v4q6sPWOr9Y6sOr6v4q6sPirq+r6sOr6vq+rD/2Q==",
    "base64",
  );
  await unsupported(b);
});

test("HDR PNG maps narrow range black and white", async () => {
  const png = {
    depth: 8,
    color: 0,
    cicp: Uint8Array.of(1, 13, 0, 0),
    mdcv: new Uint8Array(24),
    clli: new Uint8Array(8),
  };
  png.mdcv[7] = 173;
  png.clli[2] = 71;
  const source = { width: 2, height: 1, data: Uint8Array.of(16, 235), png };
  const b = samplePng(source, png);
  assert.deepEqual(
    (await readPixels(byteStream(b))).data,
    Uint8Array.of(0, 0, 0, 255, 255, 255, 255, 255),
  );
});

test("reject SOF11 with restart markers", async () => {
  // Start with the midpoint, then positive and negative unit differences.
  const b = Uint8Array.of(
    255,
    216,
    255,
    203,
    0,
    11,
    8,
    0,
    3,
    0,
    1,
    1,
    1,
    17,
    0,
    255,
    221,
    0,
    4,
    0,
    1,
    255,
    218,
    0,
    8,
    1,
    1,
    0,
    1,
    0,
    0,
    0,
    255,
    208,
    0xa6,
    255,
    209,
    0xd4,
    255,
    217,
  );
  await unsupported(b);
});

test("VP8 partial macroblocks match explicit edge replication", () => {
  for (const [width, height] of [
    [1, 1],
    [16, 3],
    [7, 16],
    [31, 33],
  ] as const) {
    const source = pixels(width, height);
    for (let i = 3; i < source.data.length; i += 4) source.data[i] = 255;
    const w = (width + 15) & ~15;
    const h = (height + 15) & ~15;
    const data = Uint8Array.from({ length: w * h * 4 }, (_, i) => {
      const x = Math.min((i >> 2) % w, width - 1);
      const y = Math.min(Math.floor(i / (4 * w)), height - 1);
      return source.data[(y * width + x) * 4 + (i & 3)];
    });
    for (const quality of [0, 80, 99]) {
      // Compare both VP8 partitions after the keyframe dimensions.
      const actual = fixture(source, { quality });
      const padded = fixture({ width: w, height: h, data }, { quality });
      assert.deepEqual(actual.subarray(30), padded.subarray(30));
    }
  }
});

test("VP8L predictor and entropy tiles keep odd edges, alpha and long matches exact", async () => {
  const width = 513,
    height = 275;
  const data = new Uint8Array(width * height * 4);
  let seed = 351;
  for (let y = 0; y < height; y++)
    for (let x = 0; x < width; x++) {
      seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0;
      const p = (y * width + x) * 4;
      const v = x < 256 ? (x + y) >> 2 : (seed >>> 26) + 80;
      data[p] = v;
      data[p + 1] = v + 1;
      data[p + 2] = v + 2;
      data[p + 3] = y % 17 === 0 ? 0 : 255;
    }
  const encoded = fixture({ width, height, data }, { quality: 100 });
  // VP8L starts with a predictor transform using 16x16 tiles.
  assert.strictEqual(encoded[25] & 63, 17);
  const out = await readPixels(byteStream(encoded));
  assert.deepEqual(out.data, data);
  const small = pixels(17, 13);
  assert.deepEqual(
    (await readPixels(byteStream(fixture(small, { quality: 100 })))).data,
    small.data,
  );
});

test("200 MP VP8L uses several reduction stages and rejects excess pixels", async () => {
  const input = Buffer.from(
    "524946461e000000574542505650384c110000002f0000000007d0d6b674aeff8188e87f0000",
    "hex",
  );
  input.writeUInt32LE(15999 | (12499 << 14), 21);
  const pipe = im.input(byteStream(input));
  assert.deepEqual(await pipe.info(), { format: "webp", width: 16000, height: 12500 });
  const result = await readPixels(await pipe.transform({ width: 128 }).output({ format: "png" }));
  assert.strictEqual(result.width, 128);
  assert.strictEqual(result.height, 100);
  assert.deepEqual([...result.data.slice(-4)], [45, 173, 115, 255]);
  input.writeUInt32LE(15999 | (12500 << 14), 21);
  await expect(im.input(byteStream(input)).info()).rejects.toBeInstanceOf(RangeError);
});

for (const interlace of [false, true] as const) {
  test(
    "200 MP PNG reduction, Adam7=" + interlace,
    async () => {
      const pipe = im.input(byteStream(blackPng(16000, 12500, interlace)));
      assert.deepEqual(await pipe.info(), { format: "png", width: 16000, height: 12500 });
      const out = await readPixels(await pipe.transform({ width: 128 }).output({ format: "png" }));
      assert.strictEqual(out.width, 128);
      assert.strictEqual(out.height, 100);
      assert.ok(out.data.every((v, i) => v === (i % 4 === 3 ? 255 : 0)));
    },
    15000,
  );
}

test("8192 square PNG becomes a full-size grid without a full RGBA canvas", async () => {
  const pipe = im.input(byteStream(blackPng(8192, 8192)));
  const file = Buffer.from(
    await new Response(await pipe.output({ format: "avif", quality: 80 })).arrayBuffer(),
  );
  const grid = file.indexOf("mdat") + 4;
  assert.ok(file.includes("grid"));
  assert.strictEqual(file.readUInt16BE(grid + 4), 8192);
  assert.strictEqual(file.readUInt16BE(grid + 6), 8192);
  assert.strictEqual(file.readUInt32BE(grid - 8), file.length - grid + 8);
});

test("all static outputs reject more than 100 MP", async () => {
  const bytes = blackPng(10000, 10001);
  for (const format of ["avif", "webp", "png", "jpeg"] as const) {
    const source = byteStream(bytes);
    await expect(im.input(source).output({ format })).rejects.toBeInstanceOf(RangeError);
    assert.strictEqual(source.locked, false);
  }
});

test("banded resize keeps the last partial strip and compressed alpha", async () => {
  const width = 2051,
    height = 2049;
  const input = samplePng(
    {
      width: 1,
      height: 3,
      data: Uint8Array.of(255, 0, 0, 255, 0, 255, 0, 128, 0, 0, 255, 64),
    },
    { color: 6 },
  );
  let reference;
  for (const [format, quality] of [
    ["png", 85],
    ["webp", 100],
    ["webp", 85],
    ["jpeg", 85],
  ] as const) {
    const result = await im
      .input(byteStream(input))
      .transform({ width, height, fit: "squeeze" })
      .output({ format, quality });
    const bytes = await new Response(result).arrayBuffer();
    const pipe = im.input(byteStream(bytes));
    assert.deepEqual(await pipe.info(), { width, height, format });
    const small = await pipe.transform({ width: 17 }).output({ format: "png" });
    const { data } = await readPixels(small);
    assert.ok(data[0] > 240 && data[data.length - 2] > 240);
    if (format !== "jpeg") {
      assert.strictEqual(data[3], 255);
      assert.strictEqual(data.at(-1), 64);
    }
    if (format === "png") reference = data;
    if (quality === 100) assert.deepEqual(data, reference);
  }
}, 15000);

test("large output cancels upstream reads and reports late input errors", async () => {
  const data = blackPng(2200, 2200, false, 0);
  for (const format of ["png", "jpeg"] as const) {
    let cancelled = false;
    const source = new ReadableStream({
      start(controller) {
        controller.enqueue(data);
      },
      cancel() {
        cancelled = true;
      },
    });
    const reader = (await im.input(source).output({ format })).getReader();
    assert.strictEqual((await reader.read()).done, false);
    await reader.cancel();
    await new Promise((resolve) => setTimeout(resolve, 0));
    assert.strictEqual(cancelled, true);
    assert.strictEqual(source.locked, false);
    const truncated = byteStream(data.subarray(0, -12));
    const result = await im.input(truncated).output({ format });
    await expect(new Response(result).arrayBuffer()).rejects.toMatchObject({ name: "Error" });
  }
});

test.runIf(process.env.LARGE_VERIFY === "1")(
  "196 MP PNG to 100 MP still outputs",
  async () => {
    const data = blackPng(14000, 14000);
    for (const [format, quality] of [
      ["png", 85],
      ["jpeg", 85],
      ["webp", 85],
      ["webp", 100],
      ["avif", 85],
    ] as const) {
      const out = await im
        .input(byteStream(data))
        .transform({ width: 10000 })
        .output({ format, quality });
      const file = Buffer.from(await new Response(out).arrayBuffer());
      if (format === "avif") {
        const grid = file.indexOf("mdat") + 4;
        assert.strictEqual(file.readUInt16BE(grid + 4), 10000);
        assert.strictEqual(file.readUInt16BE(grid + 6), 10000);
      } else {
        const pipe = im.input(byteStream(file));
        assert.deepEqual(await pipe.info(), { format, width: 10000, height: 10000 });
        const small = await pipe.transform({ width: 50 }).output({ format: "png" });
        const { data: samples } = await readPixels(small);
        assert.ok(samples.every((v, i) => (i % 4 === 3 ? v === 255 : v <= 1)));
      }
    }
  },
  90000,
);

test.runIf(process.env.LARGE_VERIFY === "1")(
  "4096 canvas geometry, overlay and Adam7 stay at full resolution",
  async () => {
    const src = blackPng(4096, 4096);
    const overlay = im.input(byteStream(src)).transform({ contrast: 0 });
    const result = await im
      .input(byteStream(src))
      .transform({
        trim: { top: 8, width: 4080, height: 4080 },
        border: { width: 8, color: "red" },
      })
      .draw(overlay, { left: 2048, top: 0 })
      .output({ format: "png" });
    const pipe = im.input(byteStream(await new Response(result).arrayBuffer()));
    assert.deepEqual(await pipe.info(), { format: "png", width: 4096, height: 4096 });
    const out = await readPixels(
      await pipe.transform({ trim: { width: 4096, height: 1, top: 64 } }).output({ format: "png" }),
    );
    assert.deepEqual([...out.data.slice(0, 4)], [255, 0, 0, 255]);
    assert.deepEqual([...out.data.slice(400, 404)], [0, 0, 0, 255]);
    assert.deepEqual([...out.data.slice(-4)], [128, 128, 128, 255]);
    const interlaced = im.input(byteStream(blackPng(4096, 4096, true)));
    const png = await interlaced.transform({ trim: "color" }).output({ format: "png" });
    assert.strictEqual(
      (await im.input(byteStream(await new Response(png).arrayBuffer())).info()).width,
      4096,
    );
  },
  30000,
);

test.runIf(process.env.LARGE_VERIFY === "1")(
  "4096 APNG and animated WebP retain timing, alpha and frame order",
  async () => {
    const frames = [0, 1].map((i) => ({
      data: Uint8Array.of(i * 255, 100, 25, 128),
      duration: 100 + i * 50,
    }));
    const input = fixture({ width: 1, height: 1, frames }, { format: "png" });
    for (const format of ["png", "webp"] as const) {
      const resize = im
        .input(byteStream(input))
        .transform({ width: 4096, height: 4096, fit: "squeeze" });
      const large = await resize.output({ format, quality: 100 });
      const pipe = im.input(byteStream(await new Response(large).arrayBuffer()));
      assert.deepEqual(await pipe.info(), { format, width: 4096, height: 4096 });
      const small = await pipe.transform({ width: 1 }).output({ format: "png" });
      assert.deepEqual((await readPixels(small, { animated: true })).frames, frames);
    }
  },
  60000,
);

test("oversized animation rejects the total frame count before resizing all frames", async () => {
  const frames = Array.from({ length: 3 }, () => ({
    data: Uint8Array.of(255, 0, 0, 255),
    duration: 100,
  }));
  const input = fixture({ width: 1, height: 1, frames }, { format: "png" });
  const pipe = im.input(byteStream(input)).transform({ width: 4096, height: 4096, fit: "squeeze" });
  await expect(pipe.output({ format: "png" })).rejects.toBeInstanceOf(RangeError);
});
