import { crc32, deflateSync } from "node:zlib";

import { assert, expect, test } from "vite-plus/test";

import { type Format, Image } from "../src/js/index.js";
import { byteStream, type Bytes } from "./bytes.ts";
import { createCodec } from "./codec.ts";
import { outputBytes } from "./output.ts";
import { fixture, readPixels } from "./pixels.ts";

const images = new Image();
const input = {
  width: 3,
  height: 2,
  data: Uint8Array.from([
    10, 15, 20, 255, 40, 15, 20, 255, 80, 15, 20, 255, 130, 15, 20, 255, 180, 15, 20, 255, 220, 15,
    20, 255,
  ]),
};
function pngChunk(name: string, payload: Uint8Array) {
  const c = Buffer.alloc(12 + payload.length);
  c.writeUInt32BE(payload.length);
  c.write(name, 4);
  c.set(payload, 8);
  c.writeUInt32BE(crc32(c.subarray(4, -4)), c.length - 4);
  return c;
}
function app(id: number, payload: Uint8Array) {
  const b = Buffer.alloc(payload.length + 4);
  b.set([255, id]);
  b.writeUInt16BE(payload.length + 2, 2);
  b.set(payload, 4);
  return b;
}
function attach(format: Format, bytes: Bytes, ...[exif, icc]: [Uint8Array] | [null, Uint8Array]) {
  const b = Buffer.from(bytes);
  if (format === "png")
    return Buffer.concat([
      b.subarray(0, 33),
      exif
        ? pngChunk("eXIf", exif)
        : pngChunk("iCCP", Buffer.concat([Buffer.from([65, 0, 0]), deflateSync(icc)])),
      b.subarray(33),
    ]);
  if (format === "jpeg") {
    const part = (i: number, p: Uint8Array) =>
      app(226, Buffer.concat([Buffer.from("ICC_PROFILE\0"), Buffer.from([i, 2]), p]));
    const chunks = exif
      ? [app(225, Buffer.concat([Buffer.from("Exif\0\0"), exif]))]
      : [part(2, icc.subarray(70)), part(1, icc.subarray(0, 70))];
    return Buffer.concat([b.subarray(0, 2), ...chunks, b.subarray(2)]);
  }
  const data = exif || icc;
  const chunk = Buffer.alloc(8 + data.length + (data.length & 1));
  chunk.write(exif ? "EXIF" : "ICCP");
  chunk.writeUInt32LE(data.length, 4);
  chunk.set(data, 8);
  const vp8x = Buffer.alloc(18);
  vp8x.write("VP8X");
  vp8x[4] = 10;
  vp8x[8] = exif ? 8 : 32;
  vp8x[12] = 2;
  vp8x[15] = 1;
  const result = Buffer.concat([
    b.subarray(0, 12),
    vp8x,
    ...(exif ? [b.subarray(12), chunk] : [chunk, b.subarray(12)]),
  ]);
  result.writeUInt32LE(result.length - 8, 4);
  return result;
}

// A matrix profile with sRGB colorants adapted to D50, but a linear TRC.
function linear() {
  const b = Buffer.alloc(336);
  b.writeUInt32BE(b.length);
  b.write("RGB XYZ ", 16);
  b.write("acsp", 36);
  b.writeUInt32BE(6, 128);
  for (const [i, k] of ["r", "g", "b"].entries()) {
    const pos = 132 + 24 * i,
      xyz = 204 + 20 * i;
    b.write(k + "XYZ", pos);
    b.writeUInt32BE(xyz, pos + 4);
    b.writeUInt32BE(20, pos + 8);
    b.write(k + "TRC", pos + 12);
    b.writeUInt32BE(264, pos + 16);
    b.writeUInt32BE(12, pos + 20);
    b.write("XYZ ", xyz);
    const values = [
      [0.436075, 0.222505, 0.013932],
      [0.385065, 0.716879, 0.097105],
      [0.14308, 0.060617, 0.714173],
    ][i];
    values.forEach((v, j) => b.writeInt32BE(Math.round(v * 65536), xyz + 8 + j * 4));
  }
  b.write("curv", 264);
  return b;
}
for (const format of ["png", "jpeg", "webp"] as const) {
  test(format + " applies TIFF orientation before resize and drops metadata", async () => {
    const bytes = fixture(input, { format, quality: 100 });
    const original = await readPixels(byteStream(bytes));
    const orders = ["012345", "210543", "543210", "345012", "031425", "304152", "524130", "251403"];
    for (let n = 1; n <= 8; n++) {
      const tiff = Buffer.from(
        n % 2
          ? "49492a0008000000010012010300010000000000000000000000"
          : "4d4d002a00000008000101120003000000010000000000000000",
        "hex",
      );
      tiff[n % 2 ? 18 : 19] = n;
      const src = attach(format, bytes, Buffer.concat([tiff, Buffer.from("private-GPS")]));
      const { width, height, data } = await readPixels(byteStream(src));
      assert.strictEqual(width, n >= 5 ? 2 : 3);
      assert.strictEqual(height, n >= 5 ? 3 : 2);
      const pipeline = images.input(byteStream(src));
      assert.strictEqual((await pipeline.info()).width, format === "jpeg" ? width : input.width);
      const expected = Array.from(orders[n - 1], (i) =>
        original.data.subarray(4 * Number(i), 4 * Number(i) + 4),
      );
      assert.ok(Buffer.concat(expected).equals(data));
      const out = await new Response(await pipeline.output({ format })).bytes();
      assert.ok(!Buffer.from(out).includes("private-GPS"));
      assert.strictEqual((await images.input(byteStream(out)).info()).width, width);
    }
  });
  test(format + " converts a linear ICC profile to sRGB", async () => {
    const bytes = fixture(input, { format, quality: 100 });
    const original = await readPixels(byteStream(bytes));
    const src = attach(format, bytes, null, linear());
    const { data } = await readPixels(byteStream(src));
    const codec = createCodec();
    codec.prepare(src.length);
    new Uint8Array(codec.memory.buffer, codec.input.value, src.length).set(src);
    const n = codec.convert(src.length, 0, 0, 0, 0);
    assert.deepEqual(new Uint8Array(codec.memory.buffer, codec.output.value, n), data);
    for (let i = 0; i < data.length; i++) {
      const x = original.data[i] / 255;
      const target =
        i % 4 === 3
          ? original.data[i]
          : Math.round(255 * (x <= 0.0031308 ? 12.92 * x : 1.055 * x ** (1 / 2.4) - 0.055));
      assert.ok(Math.abs(data[i] - target) <= 1, [data[i], target].join(" vs "));
    }
    assert.ok(
      !Buffer.from(await outputBytes(images, byteStream(src), { format })).includes("acsp"),
    );
  });
}

test("PNG face zoom fallback preserves ICC conversion and EXIF orientation", async () => {
  const png = fixture(input, { format: "png" });
  const profile = attach("png", png, null, linear());
  const rotate = Buffer.from("49492a0008000000010012010300010000000600000000000000", "hex");
  const source = attach("png", profile, rotate);
  const expected = await readPixels(byteStream(source));
  assert.equal(expected.width, 2);
  assert.equal(expected.height, 3);
  assert.isAbove(expected.data[0], input.data[12]);
  const result = await images
    .input(byteStream(source))
    .transform({ gravity: "face", zoom: 0.4, width: 2, height: 3, fit: "cover" })
    .output({ format: "png" });
  assert.deepEqual(await readPixels(result), expected);
});

test("ICC staging accepts a maximum-length PNG name and a full JPEG part directory", async () => {
  const profile = linear();
  const png = Buffer.from(fixture(input, { format: "png" }));
  const jpeg = Buffer.from(fixture(input, { format: "jpeg", quality: 100 }));
  const longName = Buffer.concat([
    png.subarray(0, 33),
    pngChunk(
      "iCCP",
      Buffer.concat([Buffer.alloc(79, 65), Buffer.from([0, 0]), deflateSync(profile)]),
    ),
    png.subarray(33),
  ]);
  const parts = Array.from({ length: 255 }, (_, i) => {
    const payload = profile.subarray(i, i === 254 ? profile.length : i + 1);
    return app(
      226,
      Buffer.concat([Buffer.from("ICC_PROFILE\0"), Buffer.from([i + 1, 255]), payload]),
    );
  });
  const fragmented = Buffer.concat([jpeg.subarray(0, 2), ...parts.toReversed(), jpeg.subarray(2)]);
  const render = async (bytes: Bytes) => {
    const stream = await images
      .input(byteStream(bytes))
      .transform({ width: 11, height: 7, fit: "cover" })
      .output({ format: "png" });
    return new Response(stream).bytes();
  };
  for (const [format, plain, staged] of [
    ["jpeg", jpeg, fragmented],
    ["png", png, longName],
  ] as const) {
    const expected = await render(attach(format, plain, null, profile));
    assert.notDeepEqual(expected, await render(plain));
    assert.deepEqual(await render(staged), expected);
  }
});

test("JPEG inspection compacts overlapping profile records before decoding resumes", async () => {
  const jpeg = Buffer.from(fixture(input, { format: "jpeg", quality: 100 }));
  const profile = linear();
  const expected = await images
    .input(byteStream(attach("jpeg", jpeg, null, profile)))
    .output({ format: "png" });
  const reference = await new Response(expected).bytes();
  const size = 48 * 1024;
  const padded = Buffer.alloc(3 * size);
  profile.copy(padded);
  padded.writeUInt32BE(padded.length);
  const parts = [2, 0, 1].map((i) =>
    app(
      226,
      Buffer.concat([
        Buffer.from("ICC_PROFILE\0"),
        Buffer.of(i + 1, 3),
        padded.subarray(i * size, (i + 1) * size),
      ]),
    ),
  );
  const source = Buffer.concat([jpeg.subarray(0, 2), ...parts, jpeg.subarray(2)]);
  const pipe = images.input(byteStream(source));
  assert.equal((await pipe.info()).width, input.width);
  const output = await pipe.output({ format: "png" });
  assert.deepEqual(await new Response(output).bytes(), reference);
});

test("split JPEG profiles leave the entire row of Lanczos coefficients intact", async () => {
  const data = new Uint8Array(256 * 128 * 4).fill(255);
  const jpeg = fixture({ width: 256, height: 128, data }, { format: "jpeg", quality: 100 });
  const src = attach("jpeg", jpeg, null, linear());
  const stream = await images
    .input(byteStream(src))
    .transform({ width: 192 })
    .output({ format: "png" });
  const result = await readPixels(stream);
  assert.equal(result.width, 192);
  assert.ok(result.data.every((value) => value >= 253));
});

test("PNG applies ICC at the expansion limit and skips larger profiles", async () => {
  const format = "png";
  const bytes = fixture(input, { format });
  const original = await readPixels(byteStream(bytes));
  const expected = await readPixels(byteStream(attach(format, bytes, null, linear())));
  assert.notDeepEqual(original.data, expected.data);
  for (const size of [1048576, 1048577]) {
    const profile = Buffer.alloc(size);
    linear().copy(profile);
    profile.writeUInt32BE(size);
    for (let i = 336; i < size; i++) profile[i] = i & 255;
    const result = await readPixels(byteStream(attach(format, bytes, null, profile)));
    assert.deepEqual(result.data, size === 1048576 ? expected.data : original.data);
  }
});

test("JPEG sampling, partial MCU boundaries and WebP alpha", async () => {
  const width = 101,
    height = 71,
    data = Uint8Array.from({ length: width * height * 4 }, (_, i) =>
      i % 4 === 3 ? (i >> 9) & 255 : i * 7,
    );
  for (const subsampling of ["4:2:0", "4:4:4"] as const) {
    const jpeg = Buffer.from(
      fixture(
        {
          width,
          height,
          data: new Uint8Array(data.length).fill(85).map((v, i) => (i % 4 === 0 ? 130 : v)),
        },
        { format: "jpeg", quality: subsampling === "4:2:0" ? 80 : 95 },
      ),
    );
    assert.strictEqual(
      jpeg[jpeg.indexOf(Buffer.from([255, 192])) + 11],
      subsampling === "4:2:0" ? 34 : 17,
    );
    assert.strictEqual((await readPixels(byteStream(jpeg))).data.length, data.length);
  }
  const webp = fixture({ width, height, data }, { quality: 80 });
  assert.strictEqual(webp[38], 1);
  const decoded = await readPixels(byteStream(webp));
  for (let i = 3; i < data.length; i += 4) assert.strictEqual(decoded.data[i], data[i]);
});

test("100 MP limit applies before allocating the output", async () => {
  const width = 2048,
    height = 2048;
  const png = fixture(
    { width, height, data: new Uint8Array(width * height * 4) },
    { format: "png" },
  );
  assert.strictEqual((await readPixels(byteStream(png))).data.length, width * height * 4);
  await expect(
    images
      .input(byteStream(png))
      .transform({ width: 10000, height: 10001, fit: "squeeze" })
      .output({ format: "png" }),
  ).rejects.toBeInstanceOf(RangeError);
});

test("ICC v4 mAB with A, CLUT, M, matrix and B stages matches linear RGB", async () => {
  const ref = linear(),
    format = "png",
    encoded = fixture(input, { format });
  const decode = async (profile: Bytes) =>
    (await readPixels(byteStream(attach(format, encoded, null, profile)))).data;
  const expected = await decode(ref);
  for (const grid of [false, true] as const) {
    const profile = Buffer.alloc(144 + 160);
    profile.writeUInt32BE(profile.length);
    profile[8] = 4;
    profile.write("RGB XYZ ", 16);
    profile.write("acsp", 36);
    profile.writeUInt32BE(1, 128);
    profile.write("A2B0", 132);
    profile.writeUInt32BE(144, 136);
    profile.writeUInt32BE(160, 140);
    const b = profile.subarray(144);
    b.write("mAB ");
    b[8] = b[9] = 3;
    for (const [i, p] of [32, 68, 32, grid ? 116 : 0, grid ? 32 : 0].entries())
      b.writeUInt32BE(p, 12 + i * 4);
    for (let i = 0; i < 3; i++) {
      b.write("curv", 32 + i * 12);
      for (let j = 0; j < 3; j++)
        b.writeInt32BE(
          Math.round((ref.readInt32BE(212 + j * 20 + i * 4) * 32768) / 65535),
          68 + (i * 3 + j) * 4,
        );
    }
    if (grid) {
      b.set([2, 2, 2], 116);
      b[132] = 1;
      for (let i = 0; i < 8; i++)
        b.set([(i >> 2) * 255, ((i >> 1) & 1) * 255, (i & 1) * 255], 136 + i * 3);
    }
    const actual = await decode(profile);
    assert.ok(actual.every((v, i) => Math.abs(v - expected[i]) <= 1));
    b.writeUInt32BE(159, 16);
    assert.deepEqual(await decode(profile), input.data);
  }
});

test("grayscale kTRC maps a neutral sample to sRGB without changing alpha", async () => {
  const profile = Buffer.alloc(156);
  profile.writeUInt32BE(156);
  profile.write("GRAYXYZ ", 16);
  profile.write("acsp", 36);
  profile.writeUInt32BE(1, 128);
  profile.write("kTRC", 132);
  profile.writeUInt32BE(144, 136);
  profile.writeUInt32BE(12, 140);
  profile.write("curv", 144);
  const format = "png",
    b = fixture({ width: 1, height: 1, data: Uint8Array.of(128, 128, 128, 99) }, { format });
  const actual = await readPixels(byteStream(attach(format, b, null, profile)));
  assert.deepEqual(actual.data, Uint8Array.of(188, 188, 188, 99));
});

test("large Exif orientation runs before cropping and removes metadata", async () => {
  const tiff = Buffer.from("49492a0008000000010012010300010000000600000000000000", "hex");
  const width = 2111,
    height = 1991;
  const src = images.input(byteStream(fixture(input, { format: "png" })));
  const up = await src.transform({ width, height, fit: "squeeze" }).output({ format: "png" });
  const file = Buffer.from(await new Response(up).arrayBuffer());
  const tagged = attach("png", file, tiff);
  const pipe = images.input(byteStream(tagged));
  const out = await pipe
    .transform({ trim: { left: 0, top: width - 2, width: 2, height: 2 } })
    .output({ format: "png" });
  const data = Buffer.from(await new Response(out).arrayBuffer());
  assert.ok(!data.includes("eXIf"));
  const result = await readPixels(byteStream(data));
  assert.deepEqual([...result.data.subarray(0, 4)], [220, 15, 20, 255]);
});

test("JPEG inspection carries split ICC records and orientation across instance reuse", async () => {
  const jpeg = fixture(input, { format: "jpeg", quality: 100 });
  const rotated = attach(
    "jpeg",
    jpeg,
    Buffer.from("49492a0008000000010012010300010000000600000000000000", "hex"),
  );
  const tagged = attach("jpeg", rotated, null, linear());
  const job = images.input(byteStream(tagged));
  assert.deepEqual(await job.info(), { format: "jpeg", width: 2, height: 3 });
  const expected = await outputBytes(images, byteStream(tagged), { format: "png" });
  const plain = await outputBytes(images, byteStream(rotated), { format: "png" });
  assert.notDeepEqual(plain, expected);
  assert.deepEqual(await new Response(await job.output({ format: "png" })).bytes(), expected);
});
