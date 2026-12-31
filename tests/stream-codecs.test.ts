import { assert, expect, test } from "vite-plus/test";

import { type ImageTransformer, Image } from "../src/js/index.js";
import worker from "../src/js/worker.js";
import { byteStream, type Bytes, type ByteStream } from "./bytes.ts";
import { createCodec } from "./codec.ts";
import { outputBytes } from "./output.ts";
import { type Fixture, scanJpeg, fixture, readPixels } from "./pixels.ts";
import { Source } from "./reference/source.js";
import { streamPlane } from "./reference/webp.js";
import { sha256 } from "./sha256.ts";

const images = new Image();
const limit = 32 * 1024 * 1024;
function stream(bytes: Bytes, step = 8191) {
  let pos = 0;
  return new ReadableStream({
    pull(controller) {
      if (pos >= bytes.length) return controller.close();
      controller.enqueue(bytes.subarray(pos, pos + step));
      pos += step;
    },
  });
}

function noise(width: number, height: number) {
  let seed = 42;
  const data = new Uint8Array(width * height * 4);
  for (let i = 0; i < data.length; i++) {
    seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0;
    data[i] = seed >>> 24;
  }
  return { width, height, data };
}

const input = noise(513, 509);

test("JPEG and PNG publish a strip before EOF and cancel the unfinished source", async () => {
  const src = fixture(input, { format: "png" });
  for (const format of ["jpeg", "png"] as const) {
    let offset = 0;
    let cancelled = false;
    const source = new ReadableStream<Uint8Array<ArrayBuffer>>(
      {
        pull(controller) {
          assert.ok(offset < src.length / 2, "read past the first half before publishing");
          controller.enqueue(src.slice(offset, offset + 8192));
          offset += 8192;
        },
        cancel() {
          cancelled = true;
        },
      },
      { highWaterMark: 0 },
    );
    const reader = (
      await images.input(source).transform({ width: 400 }).output({ format })
    ).getReader();
    const header = await reader.read();
    assert.equal(header.value?.[0], format === "jpeg" ? 0xff : 0x89);
    const bytesRead = offset;
    await Promise.resolve();
    assert.equal(offset, bytesRead);
    await reader.cancel();
    assert.ok(cancelled);
    assert.isFalse(source.locked);
  }
});

test("input and output require streams for every format", async () => {
  const src = fixture(input);
  for (const value of [src, src.buffer, null] as const) {
    // @ts-expect-error Exercise invalid JavaScript arguments.
    assert.throws(() => images.input(value), TypeError);
    const body = stream(src);
    // @ts-expect-error Exercise invalid JavaScript arguments.
    assert.throws(() => images.input(body).draw(value), TypeError);
    assert.strictEqual(body.locked, false);
    await body.cancel();
  }
  for (const format of ["jpeg", "png", "webp"] as const) {
    const output = await images.input(stream(src)).transform({ width: 400 }).output({ format });
    assert.ok(output instanceof ReadableStream);
    const bytes = await new Response(output).bytes();
    assert.ok(bytes instanceof Uint8Array);
    assert.strictEqual(bytes.byteOffset, 0);
    assert.strictEqual(bytes.byteLength, bytes.buffer.byteLength);
    assert.strictEqual((await images.input(byteStream(bytes)).info()).width, 400);
  }
  const body = byteStream(src);
  for (const render of ["bytes", "arrayBuffer", "stream"] as const) {
    // @ts-expect-error Exercise invalid JavaScript arguments.
    await expect(images.input(body).output({ format: "png", render })).rejects.toBeInstanceOf(
      TypeError,
    );
  }
  assert.strictEqual(body.locked, false);
  await (await images.input(body).output({ format: "png" })).cancel();
});

test("output rejects codec options without reading the input", async () => {
  const src = stream(fixture(noise(13, 11), { format: "png" }));
  for (const options of [
    { format: "jpeg", subsampling: "4:2:0" },
    { format: "jpeg", progressive: false },
    { format: "png", png: { filter: 0 } },
    { format: "webp", webp: { method: 5 } },
    { format: "webp", targetSize: 100 },
  ] as const) {
    await expect(images.input(src).output(options)).rejects.toBeInstanceOf(TypeError);
    assert.strictEqual(src.locked, false);
  }
  await (await images.input(src).output({ format: "png" })).cancel();
});

test("automatic JPEG sampling respects chroma edges and quality", async () => {
  const width = 65,
    height = 49;
  for (const [pixel, quality, sampling] of [
    [() => [88, 88, 88], 85, "gray"],
    [() => [80, 120, 200], undefined, "4:2:0"],
    [() => [80, 120, 200], 90, "4:4:4"],
    [(_x: number, y: number) => [255, 0, (y & 1) * 255], 80, "4:2:2"],
    [(x: number) => [255, 0, (x & 1) * 255], 80, "4:4:4"],
  ] as const) {
    const data = new Uint8Array(width * height * 4);
    for (let y = 0; y < height; y++)
      for (let x = 0; x < width; x++) data.set([...pixel(x, y), 255], (y * width + x) * 4);
    const src = fixture({ width, height, data }, { format: "png" });
    const output = await images.input(stream(src)).output({ format: "jpeg", quality });
    const bytes = Buffer.from(await new Response(output).bytes());
    const sof = bytes.indexOf(Buffer.from([255, 192]));
    assert.ok(sof > 0);
    assert.strictEqual(bytes[sof + 9], sampling === "gray" ? 1 : 3);
    assert.strictEqual(
      bytes[sof + 11],
      { gray: 17, "4:4:4": 17, "4:2:2": 33, "4:2:0": 34 }[sampling],
    );
  }
});

// Band boundaries change entropy tables and restart markers. Check decoded
// quality against the independent whole-frame writer, including every alpha.
async function compareBands(
  raw: ReturnType<typeof noise>,
  actual: Bytes,
  expected: Bytes,
  lossless: boolean,
) {
  const a = await readPixels(byteStream(actual));
  const b = await readPixels(byteStream(expected));
  assert.deepEqual([a.width, a.height], [raw.width, raw.height]);
  if (lossless) {
    assert.strictEqual(await sha256(a.data), await sha256(b.data));
    return;
  }
  let error = 0,
    reference = 0;
  for (let i = 0; i < raw.data.length; i++) {
    if (i % 4 === 3) {
      if (a.data[i] !== b.data[i]) assert.fail("alpha changed at byte " + i);
    } else {
      error += (a.data[i] - raw.data[i]) ** 2;
      reference += (b.data[i] - raw.data[i]) ** 2;
    }
  }
  assert.ok(error <= reference * 1.025, "band MSE " + error + " vs " + reference);
}

test("large output is pulled in bounded chunks and preserves decoded quality", async () => {
  const raw = noise(385, 287);
  const source = fixture(raw, { format: "png" });
  for (const options of [
    { format: "jpeg" },
    { format: "jpeg", quality: 95 },
    { format: "webp" },
    { format: "webp", quality: 82 },
    { format: "png" },
  ] as const) {
    const expected = fixture(raw, options);
    const output = await images.input(stream(source)).output(options);
    const chunks = [];
    for await (const part of output) {
      assert.ok(part instanceof Uint8Array && part.length > 0 && part.length <= 512 * 432);
      chunks.push(part);
    }
    assert.ok(chunks.length > 2);
    const bytes = Buffer.concat(chunks);
    if (options.format === "png") {
      // Multiple IDAT chunks add framing but must preserve the filtered image.
      assert.strictEqual(
        await sha256((await readPixels(byteStream(bytes))).data),
        await sha256(raw.data),
      );
    } else await compareBands(raw, bytes, expected, options.format === "jpeg");
    assert.strictEqual(
      await sha256(bytes),
      await sha256(await outputBytes(images, byteStream(source), options)),
    );
  }
});

test("WebP RIFF sizes and bitstreams match for uniform, tiled and noisy inputs", async () => {
  const opaque = noise(521, 385);
  for (let i = 3; i < opaque.data.length; i += 4) opaque.data[i] = 255;
  const tiled = noise(263, 289);
  const period = 4 * tiled.width * 5;
  for (let i = period; i < tiled.data.length; i++) tiled.data[i] = tiled.data[i % period];
  const solid = noise(7, 9);
  solid.data.fill(91);
  const ramp = noise(301, 221);
  for (let i = 0; i < ramp.data.length; i += 4) ramp.data[i + 3] = (i >> 10) & 255;
  for (const raw of [solid, tiled, opaque, ramp] as const) {
    const src = fixture(raw, { format: "png" });
    for (const quality of [100, 99, 50, 0]) {
      const options = { format: "webp", quality } as const;
      const expected = fixture(raw, options);
      const body = await images.input(stream(src)).output(options);
      const actual = Buffer.from(await new Response(body).bytes());
      assert.strictEqual(actual.readUInt32LE(4), actual.length - 8);
      await compareBands(raw, actual, expected, quality === 100);
      assert.strictEqual(
        await sha256(actual),
        await sha256(await outputBytes(images, byteStream(src), options)),
      );
    }
  }
});

test("VP8 detects alpha in every SIMD lane and the final partial vector", async () => {
  const raw = noise(31, 1);
  for (let i = 3; i < raw.data.length; i += 4) raw.data[i] = 255;
  for (let i = 0; i < raw.width; i++) {
    const pos = i * 4 + 3;
    raw.data[pos] = 254;
    const src = fixture(raw, { format: "png" });
    const out = await images.input(stream(src)).output({ format: "webp", quality: 80 });
    const { data } = await readPixels(out);
    assert.strictEqual(data[pos], 254);
    raw.data[pos] = 255;
  }
});

test("VP8 preserves compressed ALPH emission with automatic settings", async () => {
  const raw = noise(289, 257);
  for (let i = 3; i < raw.data.length; i += 4) raw.data[i] = (i >> 12) * 3;
  const src = fixture(raw, { format: "png" });
  const options = { format: "webp", quality: 80 } as const;
  const expected = fixture(raw, options);
  const out = await images.input(stream(src)).output(options);
  const actual = await new Response(out).bytes();
  assert.strictEqual(actual[38], 1);
  await compareBands(raw, actual, expected, false);
});

test("partially read streams stay isolated until EOF or cancel", async () => {
  const src = fixture(input, { format: "png" });
  const expected = await outputBytes(images, byteStream(src), {
    format: "webp",
    quality: 80,
  });
  const reader = (
    await images.input(stream(src)).output({ format: "webp", quality: 80 })
  ).getReader();
  const first = (await reader.read()).value;
  assert.ok(first);
  const chunks = [first];
  const other = (await images.input(stream(src)).output({ format: "jpeg" })).getReader();
  await other.read();
  await other.cancel();
  for (;;) {
    const { value, done } = await reader.read();
    if (done) break;
    chunks.push(value);
  }
  assert.strictEqual(await sha256(Buffer.concat(chunks)), await sha256(expected));
});

test("reject unsupported JPEG before waiting for EOF and unlock the request", async () => {
  for (const marker of [0xc3, 0xc9, 0xca, 0xcb]) {
    let cancelled = false;
    const body = new ReadableStream({
      start(controller) {
        controller.enqueue(Uint8Array.of(255, 216, 255, marker, 0, 11, 8, 0));
      },
      cancel() {
        cancelled = true;
      },
    });
    const result = await worker.fetch(
      new Request("https://test/webp", {
        method: "POST",
        body,
        duplex: "half",
      }),
    );
    assert.strictEqual(result.status, 415);
    assert.ok(cancelled);
    assert.strictEqual(body.locked, false);
  }
}, 3000);

test("GIF compositing crosses staging windows on non-aligned rows", async () => {
  const width = 513;
  const height = 257;
  const frames = [0, 1].map((phase) => {
    const data = new Uint8Array(width * height * 4);
    for (let i = 0; i < data.length; i += 4) {
      if ((i / 4 + phase) % 3 === 0) continue;
      data[i + phase] = 255;
      data[i + 3] = 255;
    }
    return { data, duration: 100 };
  });
  const animation = { width, height, loop: 3, frames };
  const src = stream(fixture(animation, { format: "gif" }), 127);
  const result = await readPixels(src, { animated: true });
  assert.deepEqual(result, animation);
  assert.strictEqual(src.locked, false);
});

test("lossy animated WebP preserves alpha without a prior transform", async () => {
  const width = 211;
  const height = 133;
  const frames = [0, 1, 2].map((phase) => {
    const data = new Uint8Array(width * height * 4);
    for (let y = 0; y < height; y++) {
      for (let x = 0; x < width; x++) {
        const i = (y * width + x) * 4;
        data[i] = x * 3 + y + phase;
        data[i + 1] = (y + 3 * phase) * 4;
        data[i + 2] = (x ^ y) * 3;
        data[i + 3] = x + 2 * y + phase * 5;
      }
    }
    return { data, duration: 40 + phase * 10 };
  });
  const source = fixture({ width, height, loop: 4, frames }, { format: "png" });
  using encoder = new Image();
  const encoded = await outputBytes(encoder, stream(source, 57345), {
    format: "webp",
    quality: 85,
    animated: true,
  });
  using decoder = new Image();
  const png = await outputBytes(decoder, stream(encoded, 997), { format: "png", animated: true });
  const decoded = await readPixels(byteStream(png), { animated: true });
  assert.strictEqual(decoded.frames.length, frames.length);
  const alpha = (data: Uint8Array) => data.filter((_, i) => i % 4 === 3);
  for (const [index, frame] of decoded.frames.entries()) {
    assert.deepEqual(alpha(frame.data), alpha(frames[index].data));
  }
});

test("APNG reads split IDAT and fdAT alongside ordinary PNGs with animated enabled", async () => {
  const format = "png";
  const second = noise(input.width, input.height);
  second.data.reverse();
  const animation = {
    width: input.width,
    height: input.height,
    loop: 3,
    frames: [input, second].map(({ data }) => ({ data, duration: 100 })),
  };
  const bytes = fixture(animation, { format });
  const body = stream(bytes, 997);
  assert.deepEqual(await readPixels(body, { animated: true }), animation);
  assert.strictEqual(body.locked, false);
  const roundtrip = await outputBytes(images, stream(bytes, 4093), { format, animated: true });
  assert.deepEqual(await readPixels(byteStream(roundtrip), { animated: true }), animation);
  for (const options of [
    { format: "png" },
    { format: "webp" },
    { format: "webp", quality: 80 },
  ] as const) {
    const out = await images.input(stream(bytes)).output(options);
    const decoded = await readPixels(out, { animated: true });
    const expected = await readPixels(byteStream(fixture(animation, options)), {
      animated: true,
    });
    assert.deepEqual(
      await Promise.all(decoded.frames.map((f) => sha256(f.data))),
      await Promise.all(expected.frames.map((f) => sha256(f.data))),
    );
    assert.strictEqual(decoded.loop, animation.loop);
  }
  const broken = bytes.slice();
  const offset = Buffer.from(broken).indexOf("fdAT");
  assert.ok(offset > 0);
  const length = new DataView(broken.buffer).getUint32(offset - 4);
  assert.ok(length > 32768);
  broken[offset + 4 + length] ^= 1;
  await expect(readPixels(stream(broken), { animated: true })).rejects.toMatchObject({
    name: "Error",
  });
  const still = fixture(noise(7, 11), { format });
  const result = await outputBytes(images, stream(still, 1), { format, animated: true });
  assert.deepEqual(await readPixels(byteStream(result)), noise(7, 11));
});

const variant = (
  raw: Fixture,
  options: { format: string; quality?: number; progressive?: boolean },
) => (options.progressive ? scanJpeg(raw.width, raw.height) : fixture(raw, options));
const variants = [
  { format: "jpeg", quality: 95 },
  { format: "jpeg", quality: 95, progressive: true },
  { format: "webp", quality: 94 },
  { format: "webp", quality: 100 },
];

for (const options of variants) {
  test("stream refills " + JSON.stringify(options), async () => {
    const bytes = variant(input, options);
    assert.ok(bytes.length > 131072);
    const expected = await readPixels(byteStream(bytes));
    const before = await sha256(expected.data);
    const body = stream(bytes);
    const result = await readPixels(body);
    assert.strictEqual(await sha256(result.data), before);
    assert.strictEqual(body.locked, false);
    assert.deepEqual(
      await images.input(stream(bytes)).info(),
      await images.input(byteStream(bytes)).info(),
    );
    await expect(readPixels(stream(bytes.subarray(0, bytes.length >> 1)))).rejects.toMatchObject({
      name: "Error",
    });
    assert.strictEqual(await sha256((await readPixels(stream(bytes, 65537))).data), before);
  });
}

test("32 MiB valid JPEG and WebP containers, plus one byte", async () => {
  for (const options of variants) {
    const bytes = variant(input, options);
    const full = Buffer.alloc(limit + 1);
    if (options.format === "jpeg") {
      full.set(bytes.subarray(0, 2));
      let offset = 2;
      let left = limit - bytes.length;
      while (left) {
        const n = left > 65537 ? Math.min(left - 4, 65537) : left;
        full.writeUInt16BE(0xfffe, offset);
        full.writeUInt16BE(n - 2, offset + 2);
        offset += n;
        left -= n;
      }
      full.set(bytes.subarray(2), offset);
    } else {
      full.set(bytes);
      full.writeUInt32LE(limit - 8, 4);
      full.write("JUNK", bytes.length);
      full.writeUInt32LE(limit - bytes.length - 8, bytes.length + 4);
    }
    const src = full.subarray(0, limit);
    const pipeline = images.input(stream(full, 65536));
    assert.strictEqual((await pipeline.info()).width, input.width);
    await expect(
      pipeline.output({ format: "png" }).then((body) => new Response(body).bytes()),
    ).rejects.toBeInstanceOf(RangeError);
    assert.strictEqual(
      await sha256((await readPixels(stream(src, 65536))).data),
      await sha256((await readPixels(byteStream(bytes))).data),
    );
    await expect(readPixels(stream(full, 65536))).rejects.toBeInstanceOf(RangeError);
  }
});

test("overlapping refills stay isolated on one Image", async () => {
  const files = variants.map((options) => variant(input, options));
  const render = async (body: ByteStream) =>
    sha256(await outputBytes(images, body, { format: "png" }));
  const expected = [];
  for (const bytes of files) expected.push(await render(byteStream(bytes)));
  const actual = await Promise.all(files.map((bytes, i) => render(stream(bytes, 2047 + i * 4096))));
  assert.deepEqual(actual, expected);
});

test("VP8L entropy tiles follow the absolute row over two history slides", async () => {
  // 1025 x 1553, a 3 x 4 checkerboard of 512-pixel tiles. Each group
  // uses a single leaf per channel. Neither slide is a tile boundary.
  const bytes = Buffer.from(
    "524946462a000000574542505650384c1d0000002f00048401bc09284001fa5f00556d44a39ad8ff0234ba514dec7f010000",
    "hex",
  );
  const out = await readPixels(stream(bytes, 7));
  assert.strictEqual(out.width, 1025);
  assert.strictEqual(out.height, 1553);
  for (let y = 0; y < out.height; y++) {
    for (const x of [0, 511, 512, 1023, 1024]) {
      const pixel = (y * out.width + x) * 4;
      const green = ((x >> 9) ^ (y >> 9)) & 1 ? 209 : 17;
      assert.strictEqual(out.data[pixel + 1], green);
    }
  }
});

test("VP8L keeps only the required history across slides", async () => {
  const raw = noise(1281, 1123);
  const bytes = fixture(raw, { quality: 100 });
  assert.strictEqual(
    await sha256((await readPixels(stream(bytes))).data),
    await sha256((await readPixels(byteStream(bytes))).data),
  );
});

test("WebP frame boundaries and compositing survive split input", async () => {
  for (const quality of [100, 85]) {
    const second = noise(input.width, input.height);
    second.data.reverse();
    const bytes = fixture(
      {
        ...input,
        loop: 3,
        frames: [input, second].map(({ data }, i) => ({ data, duration: 100 + i })),
      },
      { format: "webp", quality },
    );
    const expected = await readPixels(byteStream(bytes), { animated: true });
    const actual = await readPixels(stream(bytes), { animated: true });
    assert.deepEqual(actual, expected);
    assert.deepEqual(
      await readPixels(stream(bytes), { animated: false }),
      await readPixels(byteStream(bytes), { animated: false }),
    );
    assert.deepEqual(
      await outputBytes(images, stream(bytes), { animated: true }),
      await outputBytes(images, byteStream(bytes), { animated: true }),
    );
  }
});

test("info stops at the header and resumes without changing output", async () => {
  const raw = noise(49, 37);
  for (let i = 3; i < raw.data.length; i += 4) raw.data[i] = 255;
  for (const options of [
    { format: "jpeg" },
    { format: "jpeg", progressive: true },
    { format: "png" },
    { format: "webp" },
    { format: "webp", quality: 80 },
    { format: "png", animation: true },
    { format: "webp", animation: true },
  ] as const) {
    const { format, animation } = options;
    const pixels = animation
      ? {
          width: raw.width,
          height: raw.height,
          loop: 0,
          frames: [raw, noise(49, 37)].map(({ data }) => ({ data, duration: 40 })),
        }
      : raw;
    const bytes = Buffer.from(variant(pixels, options));
    let end = 33;
    if (format === "jpeg") {
      const marker = bytes.indexOf(Buffer.from([255, options.progressive ? 194 : 192]));
      assert.ok(marker > 0);
      end = marker + 2 + bytes.readUInt16BE(marker + 2);
    } else if (format === "webp") end = bytes.toString("ascii", 12, 16) === "VP8L" ? 25 : 30;
    let sent = false,
      resume = false;
    const body = new ReadableStream(
      {
        pull(controller) {
          if (!sent) {
            sent = true;
            controller.enqueue(bytes.subarray(0, end));
            return;
          }
          assert.ok(resume, "requested pixels before output");
          controller.enqueue(bytes.subarray(end));
          controller.close();
        },
      },
      { highWaterMark: 0 },
    );
    const pipeline = images.input(body);
    const [a, b] = await Promise.all([pipeline.info(), pipeline.info()]);
    assert.deepEqual(a, { format, width: 49, height: 37 });
    a.width = 0;
    assert.deepEqual(await pipeline.info(), b);
    assert.strictEqual(body.locked, false);
    resume = true;
    const render = async (p: ImageTransformer) =>
      new Response(await p.transform({ width: 17 }).output({ format: "png" })).bytes();
    assert.deepEqual(await render(pipeline), await render(images.input(stream(bytes))));
    assert.strictEqual(body.locked, false);
    await expect(pipeline.output({ format: "png" })).rejects.toBeInstanceOf(TypeError);
  }
});

test("info supports cancellation, failed headers and overlapping output", async () => {
  const bytes = fixture(noise(37, 29), { format: "jpeg" });
  let cancelled = 0;
  for (const data of [bytes, new Uint8Array(8)] as const) {
    const body = new ReadableStream({
      start(c) {
        c.enqueue(data);
      },
      cancel() {
        cancelled++;
      },
    });
    const pipeline = images.input(body);
    if (data === bytes) {
      await pipeline.info();
      await body.cancel();
    } else await expect(pipeline.info()).rejects.toBeInstanceOf(TypeError);
    assert.strictEqual(body.locked, false);
  }
  assert.strictEqual(cancelled, 2);
  const p = images.input(stream(bytes, 1));
  const [info, out] = await Promise.all([p.info(), p.output({ format: "png" })]);
  assert.strictEqual(info.width, 37);
  assert.deepEqual(
    await new Response(out).bytes(),
    await outputBytes(images, stream(bytes), { format: "png" }),
  );
});

test("decode failure in buffered data cancels the paused input", async () => {
  const bytes = Buffer.from(fixture(noise(37, 29), { format: "jpeg" }));
  const marker = bytes.indexOf(Buffer.from([255, 192]));
  assert.ok(marker > 0);
  bytes[marker + 2 + bytes.readUInt16BE(marker + 2)] = 0;
  let cancelled = false;
  const body = new ReadableStream({
    start(c) {
      c.enqueue(bytes);
    },
    cancel() {
      cancelled = true;
    },
  });
  const pipeline = images.input(body);
  assert.strictEqual((await pipeline.info()).width, 37);
  await expect(pipeline.output({ format: "png" })).rejects.toMatchObject({ name: "Error" });
  assert.ok(cancelled);
  assert.strictEqual(body.locked, false);
});

test("VP8 sliding planes preserve prediction, filtering and chroma at band edges", async () => {
  const width = 511,
    height = 959;
  const data = Uint8Array.from({ length: width * height * 4 }, (_, i) =>
    i % 4 === 3 ? 255 : ((i * 31) ^ (i >> 11)) & 255,
  );
  const file = Buffer.from(fixture({ width, height, data }, { format: "webp", quality: 80 }));
  const expected = await readPixels(stream(file, 2047));
  const start = file.indexOf("VP8 ") + 8;
  const actual = new Uint8Array(data.length);
  const codec = createCodec();
  new Uint8Array(codec.memory.buffer, codec.input.value, 10).set(file.subarray(start, start + 10));
  await streamPlane(
    new Source(file.subarray(start + 10)).bind(codec),
    codec,
    6,
    file.readUInt32LE(start - 4),
    width,
    height,
    {
      bind() {},
      row(src: Bytes, y: number) {
        actual.set(src, y * width * 4);
      },
      image: { data: actual },
    },
  );
  assert.strictEqual(Buffer.compare(actual, expected.data), 0);
});

test("input ring retains a wrapped suffix across codec growth and migration", async () => {
  const data = noise(512, 100).data;
  const codec = createCodec();
  const source = Source.open(stream(data, 997)).bind(codec);
  assert.deepEqual(await source.peek(65536), data.subarray(0, 65536));
  source.drop(65529);
  codec.prepare(2 << 20);
  assert.deepEqual(await source.peek(20), data.subarray(65529, 65549));
  source.detach();
  const other = Source.open(byteStream(new Uint8Array(128))).bind(codec);
  await other.peek(128);
  await other.close();
  source.bind(createCodec());
  assert.deepEqual(await source.peek(65536), data.subarray(65529, 131065));
  source.drop(65536);
  assert.deepEqual(await source.take(70000), data.subarray(131065, 201065));
  assert.deepEqual(await source.peek(65536), data.subarray(201065));
  await source.close();
});

test("cancelling a partially drained AVIF queue cannot leak spans into the next output", async () => {
  const image = new Image();
  const png = fixture(noise(1536, 1024), { format: "png" });
  const expected = await outputBytes(image, byteStream(png), { format: "avif", quality: 95 });
  assert.ok(expected.length > 16 * 65536);
  const reader = (
    await image.input(stream(png)).output({ format: "avif", quality: 95 })
  ).getReader();
  const first = await reader.read();
  assert.ok(first.value && first.value.length > 0 && first.value.length <= 65536);
  await reader.cancel();
  const actual = await outputBytes(image, byteStream(png), { format: "avif", quality: 95 });
  assert.deepEqual(actual, expected);
  assert.deepEqual(first.value, expected.subarray(0, first.value.length));
});

test("JPEG inspection resumes across a maximum comment and split marker fill", async () => {
  const jpeg = fixture(noise(31, 29), { format: "jpeg" });
  const body = Buffer.concat([
    jpeg.subarray(0, 2),
    Buffer.from([255, 254, 255, 255]),
    Buffer.alloc(65533, 42),
    Buffer.alloc(8193, 255),
    jpeg.subarray(2),
  ]);
  const image = new Image();
  for (const step of [4093, 65536]) {
    const pipeline = image.input(stream(body, step));
    assert.deepEqual(await pipeline.info(), { format: "jpeg", width: 31, height: 29 });
    assert.deepEqual(
      await new Response(await pipeline.output({ format: "png" })).bytes(),
      await outputBytes(image, byteStream(jpeg), { format: "png" }),
    );
  }
});

test("inspection replays saved bytes before the rest of an oversized input chunk", async () => {
  using image = new Image();
  const bytes = fixture(noise(320, 240), { format: "png" });
  assert.ok(bytes.length > 2 * 65536);
  const source = stream(bytes, bytes.length);
  const pipeline = image.input(source);
  assert.strictEqual((await pipeline.info()).width, 320);
  assert.strictEqual(source.locked, false);
  const output = await pipeline.output({ format: "webp", quality: 80 });
  assert.deepEqual(
    await new Response(output).bytes(),
    await outputBytes(image, stream(bytes, 4093), { format: "webp", quality: 80 }),
  );
  assert.strictEqual(source.locked, false);
});

test("PNG and JPEG accept empty chunks between partial refills and a final short window", async () => {
  using image = new Image();
  for (const format of ["png", "jpeg"] as const) {
    const bytes = fixture(noise(37, 23), { format });
    let offset = 0;
    const source = new ReadableStream<Uint8Array>({
      pull(controller) {
        controller.enqueue(new Uint8Array(0));
        if (offset === bytes.length) return controller.close();
        const next = Math.min(offset + 7, bytes.length);
        controller.enqueue(bytes.subarray(offset, next));
        offset = next;
      },
    });
    const expected = await outputBytes(image, byteStream(bytes), { format: "png" });
    const pipeline = image.input(source);
    assert.deepEqual(await pipeline.info(), { format, width: 37, height: 23 });
    const output = await pipeline.output({ format: "png" });
    assert.deepEqual(await new Response(output).bytes(), expected);
  }
});

test("all readers resume after one-byte header inspection on a shared instance", async () => {
  const image = new Image();
  const png = fixture(noise(13, 9), { format: "png" });
  for (const format of ["gif", "jpeg", "png", "webp"] as const) {
    const encoded = await outputBytes(image, byteStream(png), { format });
    const pipeline = image.input(stream(encoded, 1));
    assert.deepEqual(await pipeline.info(), { format, width: 13, height: 9 });
    const expected = await outputBytes(image, byteStream(encoded), { format: "png" });
    const out = await pipeline.output({ format: "png" });
    assert.deepEqual(await new Response(out).bytes(), expected);
  }
});

test("the last animation descriptor survives fragmented reads and info replay", async () => {
  const frames = Array.from({ length: 256 }, (_, i) => ({
    data: Uint8Array.of(i, 7, 13, 255),
    duration: 10 + i,
  }));
  for (const format of ["png", "webp"] as const) {
    const encoded = fixture({ width: 1, height: 1, frames }, { format });
    // PNG streams each known frame immediately. WebP retains the output
    // descriptors until the final RIFF size is known.
    for (const output of ["png", "webp"] as const) {
      const pipeline = images.input(stream(encoded, 17));
      await pipeline.info();
      const body = await pipeline.output({ format: output, quality: 100 });
      const out = await readPixels(body, { animated: true });
      assert.deepEqual(
        out.frames.map((f) => f.duration),
        frames.map((f) => f.duration),
      );
      if (format === "png") assert.deepEqual(out.frames, frames);
    }
  }
});
