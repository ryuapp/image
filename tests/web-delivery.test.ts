import { assert, expect, test } from "vite-plus/test";

import { type TransformOptions, Image } from "../src/js/index.js";
import worker from "../src/js/worker.js";
import { byteStream, type Bytes } from "./bytes.ts";
import { createCodec } from "./codec.ts";
import { outputBytes } from "./output.ts";
import { fixture, readPixels, samplePng } from "./pixels.ts";
import { decodeImage, thumbnail } from "./reference/decoder.js";
const im = new Image();
test("stream and Worker outputs default to quality 85", async () => {
  const raw = { width: 96, height: 48, data: subject(96, 48, 0.8, 0.5) };
  const body = fixture(raw, { format: "png" });
  for (const format of ["webp", "avif", "jpeg"] as const) {
    const expected = await outputBytes(im, byteStream(body), { format, quality: 85 });
    assert.deepEqual(await outputBytes(im, byteStream(body), { format }), expected);
    const response = await worker.fetch(
      new Request("https://test/" + format, { method: "POST", body }),
    );
    assert.strictEqual(response.status, 200);
    assert.deepEqual(await response.bytes(), expected);
  }
});

test("animated WebP defaults to quality 85 for every frame", async () => {
  const frames = [0.2, 0.8].map((x) => ({ data: subject(48, 24, x, 0.5), duration: 50 }));
  const animation = { width: 48, height: 24, frames };
  const body = fixture(animation, { format: "png" });
  assert.deepEqual(
    await outputBytes(im, byteStream(body)),
    await outputBytes(im, byteStream(body), { quality: 85 }),
  );
});

test("short format names preserve encoded bytes and response MIME types", async () => {
  const raw = { width: 1, height: 1, data: Uint8Array.of(30, 60, 90, 255) };
  const input = fixture(raw);
  const pipeline = im.input(byteStream(input));
  for (const format of ["png", "jpeg", "webp", "avif"] as const)
    // @ts-expect-error MIME strings are invalid output formats.
    await expect(pipeline.output({ format: "image/" + format })).rejects.toBeInstanceOf(TypeError);
  await pipeline.output({ format: "png" }).then((stream) => stream.cancel());
  for (const format of ["png", "jpeg", "webp"] as const) {
    const mime = "image/" + format;
    const expected = await outputBytes(im, byteStream(input), { format });
    const info = await im.input(byteStream(expected)).info();
    assert.strictEqual(info.format, format);
    const result = await im.input(byteStream(input)).output({ format: info.format });
    assert.ok(result instanceof ReadableStream);
    assert.deepEqual(await new Response(result).bytes(), expected);
    const response = await worker.fetch(
      new Request("https://test/" + format, {
        method: "POST",
        body: input,
      }),
    );
    assert.strictEqual(response.headers.get("content-type"), mime);
    assert.strictEqual(response.headers.get("x-content-type-options"), "nosniff");
    assert.deepEqual(new Uint8Array(await response.arrayBuffer()), expected);
    if (format !== "jpeg") {
      const animation = { ...raw, frames: [{ data: raw.data, duration: 50 }] };
      assert.deepEqual(fixture(animation, { format }), fixture(animation, { format: mime }));
    }
  }
  await expect(
    // @ts-expect-error Reject unknown output formats at runtime.
    outputBytes(im, byteStream(input), { format: "webpp" }),
  ).rejects.toBeInstanceOf(TypeError);
});
const png = "png",
  webp = "webp";
async function resize(width: number, height: number, data: Bytes, opts: TransformOptions) {
  const input = fixture({ width, height, data }, { format: png });
  const r = await im.input(byteStream(input)).transform(opts).output({ format: png });
  return readPixels(r);
}
test("area downsampling integrates stripes and ignores RGB behind transparent pixels", async () => {
  const stripes = Uint8Array.from({ length: 100 * 100 * 4 }, (_, i) =>
    i % 4 === 3 || (i >> 2) & 1 ? 255 : 0,
  );
  const out = await resize(100, 100, stripes, { width: 10 });
  assert.ok(out.data.every((v, i) => v === (i % 4 === 3 ? 255 : 128)));
  const source = Uint8Array.of(255, 0, 0, 0, 0, 0, 255, 255, 255, 0, 0, 0);
  assert.deepEqual((await resize(3, 1, source, { width: 1 })).data, Uint8Array.of(0, 0, 255, 85));
  const odd = await resize(
    5,
    1,
    Uint8Array.from({ length: 20 }, (_, i) => (i % 4 === 3 ? 255 : i < 8 ? 0 : 200)),
    { width: 2 },
  );
  assert.deepEqual([...odd.data], [40, 40, 40, 255, 200, 200, 200, 255]);
});
test("moderate reductions match the normalized Lanczos3 kernel including clipped edges", async () => {
  const sinc = (x: number) => (x === 0 ? 1 : Math.sin(Math.PI * x) / (Math.PI * x));
  function tap(i: number, j: number, scale: number) {
    const x = (i + 0.5) * scale - (j + 0.5);
    return Math.abs(x) < 3 ? sinc(x) * sinc(x / 3) : 0;
  }
  // Lanczos starts at 12 pixels per axis. Cover each SIMD tail length
  // and a full twelve-tap window between the clipped edges.
  for (const [width, height, w, h] of [
    [12, 12, 6, 6],
    [13, 12, 7, 6],
    [14, 12, 7, 6],
    [15, 12, 8, 6],
    [30, 24, 15, 12],
    [30, 24, 20, 16],
    [30, 24, 29, 18],
  ] as const) {
    const data = Uint8Array.from({ length: width * height * 4 }, (_, i) =>
      i % 4 === 3 ? 255 : ((i >> 2) * 59) % 256,
    );
    const result = await resize(width, height, data, { width: w, height: h, fit: "squeeze" });
    for (let y = 0; y < h; y++)
      for (let x = 0; x < w; x++) {
        let sum = 0,
          weight = 0;
        for (let j = 0; j < height; j++)
          for (let i = 0; i < width; i++) {
            const k = tap(i, x, w / width) * tap(j, y, h / height);
            sum += data[4 * (j * width + i)] * k;
            weight += k;
          }
        const expected = Math.min(255, Math.max(0, Math.round(sum / weight)));
        assert.ok(Math.abs(result.data[4 * (y * w + x)] - expected) <= 1);
        assert.strictEqual(result.data[4 * (y * w + x) + 3], 255);
      }
  }
});

test("Lanczos3 crop keeps hidden RGB out of translucent edges", async () => {
  const data = new Uint8Array(32 * 24 * 4);
  for (let i = 0; i < 32 * 24; i++)
    data.set(i % 32 < 16 ? [255, 0, 0, 0] : [0, 0, 255, 255], i * 4);
  const result = await resize(32, 24, data, { width: 13, height: 15, fit: "cover" });
  let partial = false;
  for (let i = 0; i < result.data.length; i += 4) {
    const a = result.data[i + 3];
    if (a && a < 255) partial = true;
    assert.strictEqual(result.data[i], 0);
    assert.strictEqual(result.data[i + 2], a ? 255 : 0);
  }
  assert.ok(partial);
});
test("HDR shoulder preserves linear color ratios and honors content peak", async () => {
  const linear = (x: number) => ((x / 255 + 0.055) / 1.055) ** 2.4;
  for (const transfer of [16, 18]) {
    const read = async (peak: number) => {
      const clli = new Uint8Array(8);
      new DataView(clli.buffer).setUint32(0, peak * 10000);
      const b = samplePng(
        { width: 1, height: 1, data: Uint8Array.of(190, 170, 150, 89) },
        { color: 6, cicp: Uint8Array.of(1, transfer, 0, 1), clli },
      );
      return (await readPixels(byteStream(b))).data;
    };
    const a = await read(0),
      b = await read(2000);
    assert.strictEqual(a[3], 89);
    assert.ok(a[0] > a[1] && a[1] > a[2]);
    assert.ok(Math.abs(linear(a[1]) / linear(a[0]) - linear(b[1]) / linear(b[0])) < 0.02);
    assert.notStrictEqual(a[0], b[0]);
  }
});
test("Worker animated=true transcodes all frames, including interlace and fractional timing", async () => {
  const frames = Array.from({ length: 6 }, (_, i) => ({
    duration: 1000 / 60,
    data: Uint8Array.from({ length: 64 }, (_byte, j) => (j % 4 === 3 ? 255 : i * 32)),
  }));
  const src = fixture({ width: 4, height: 4, loop: 3, frames }, { format: png });
  const post = (path: string, body: BodyInit) =>
    worker.fetch(new Request("https://test/" + path, { method: "POST", body }));
  const result = await post("webp?quality=100&width=2&brightness=0.5", src);
  assert.strictEqual(result.status, 200);
  assert.strictEqual(result.headers.get("X-Content-Type-Options"), "nosniff");
  const b = new Uint8Array(await result.arrayBuffer());
  const a = await readPixels(byteStream(b), { animated: true });
  assert.strictEqual(
    a.frames.reduce((n, f) => n + f.duration, 0),
    100,
  );
  assert.strictEqual(a.loop, 3);
  assert.strictEqual(a.width, 2);
  for (const [i, f] of a.frames.entries()) assert.strictEqual(f.data[0], i * 16);
  for (const query of ["animated=true&interlace=true", "invert=true", "hue=90"] as const)
    assert.strictEqual((await post("png?" + query, b)).status, 400);
  const again = await post("png?animated=true", b);
  assert.strictEqual(again.status, 200);
  const bytes = new Uint8Array(await again.arrayBuffer());
  assert.strictEqual(bytes[28], 0);
  assert.deepEqual(await readPixels(byteStream(bytes), { animated: true }), a);
  assert.strictEqual((await post("jpeg?animated=true", src)).status, 400);
  assert.strictEqual((await post("jpeg?animated=false", b)).status, 200);
});
test("each output selects animation independently and preserves it by default", async () => {
  const frames = [12, 99].map((r) => ({ data: Uint8Array.of(r, 0, 0, 255), duration: 50 }));
  for (const format of [png, webp] as const) {
    const bytes = fixture({ width: 1, height: 1, frames }, { quality: 100, format });
    const pipeline = () => im.input(byteStream(bytes));
    const still = await pipeline().output({ quality: 100, format, animated: false });
    assert.deepEqual((await readPixels(still)).data, frames[0].data);
    const result = await new Response(await pipeline().output({ quality: 100, format })).bytes();
    assert.deepEqual((await readPixels(byteStream(result), { animated: true })).frames, frames);
    assert.deepEqual(
      await new Response(await pipeline().output({ quality: 100, format, animated: true })).bytes(),
      result,
    );
    assert.deepEqual(await outputBytes(im, byteStream(bytes), { quality: 100, format }), result);
    await expect(
      // @ts-expect-error Only boolean animation flags are accepted.
      pipeline().output({ quality: 100, format, animated: "false" }),
    ).rejects.toBeInstanceOf(TypeError);
  }
});
test("animated=true keeps still images still and applies a stream overlay to each frame", async () => {
  const data = Uint8Array.of(2, 3, 4, 255),
    source = { width: 1, height: 1, data };
  const still = await outputBytes(im, byteStream(fixture(source, { quality: 100 })), {
    animated: true,
    format: png,
  });
  assert.deepEqual(await readPixels(byteStream(still)), source);
  const b = fixture({ ...source, frames: [{ data }, { data }] }, { quality: 100 });
  const result = await im
    .input(byteStream(b))
    .transform({ brightness: 0 })
    .draw(byteStream(still))
    .output({ format: webp, quality: 100 });
  for (const frame of (await readPixels(result, { animated: true })).frames)
    assert.deepEqual(frame.data, data);
});

test("JPEG fast color conversion agrees with the generic sampler at tile boundaries", async () => {
  const generic = createCodec();
  const codec: typeof generic = {
    ...generic,
    testJpegSurface() {
      generic.testJpegSurface();
      generic.testJpegLayout.value = 0;
      return 0;
    },
  };
  for (const [width, height] of [
    [1, 1],
    [2, 3],
    [7, 9],
    [8, 16],
    [17, 33],
    [65, 51],
  ] as const) {
    const data = Uint8Array.from({ length: width * height * 4 }, (_, i) =>
      i % 4 === 3 ? 255 : (i * 197 + i * i) % 256,
    );
    for (const quality of [80, 95]) {
      const b = fixture({ width, height, data }, { format: "jpeg", quality });
      assert.deepEqual(await readPixels(byteStream(b)), await decodeImage(b, { codec }));
    }
  }
});
test("packed RGB expansion survives concurrent reads at strip and row boundaries", async () => {
  const width = 513,
    height = 355;
  const data = Uint8Array.from({ length: width * height * 4 }, (_, i) =>
    i % 4 === 3 ? 255 : (i * 17 + (i % 4) * (i >> 9)) % 256,
  );
  const b = fixture({ width, height, data }, { format: png });
  assert.strictEqual(b[25], 2);
  await Promise.all(
    [257, 4093, 16384].map(async (step) => {
      let p = 0;
      const input = new ReadableStream({
        pull(controller) {
          if (p >= b.length) return controller.close();
          controller.enqueue(b.subarray(p, p + step));
          p += step;
        },
      });
      const result = await readPixels(input);
      assert.deepEqual(result.data, data);
    }),
  );
});

test("pixel crop, gravity, pad and background work on the Worker and library", async () => {
  const data = Uint8Array.from([10, 20, 30, 40, 50, 60, 70, 80].flatMap((r) => [r, 0, 0, 255]));
  for (const [gravity, first] of [
    ["left", 10],
    ["center", 20],
    ["right", 30],
    [{ x: 1, y: 0 }, 30],
  ] as const) {
    const out = await resize(4, 2, data, { width: 2, height: 2, fit: "cover", gravity });
    assert.deepEqual(Array.from(out.data.filter((_, i) => i % 4 === 0)), [
      first,
      first + 10,
      first + 40,
      first + 50,
    ]);
  }
  const down = await resize(4, 2, data, {
    width: 1,
    height: 1,
    fit: "cover",
    gravity: "right",
  });
  assert.strictEqual(down.data[0], 55);
  const out = await resize(4, 2, data, {
    trim: { left: 2, top: 1 },
    width: 2,
    height: 3,
    fit: "pad",
    gravity: "bottom",
    background: "#0f8",
  });
  assert.deepEqual([...out.data.slice(0, 4)], [0, 255, 136, 255]);
  assert.deepEqual([...out.data.slice(-8)], [70, 0, 0, 255, 80, 0, 0, 255]);
  const body = fixture({ width: 4, height: 2, data }, { quality: 100 });
  const response = await worker.fetch(
    new Request(
      "https://test/png?trim=(left=2,top=1,width=2,height=1)&width=2&height=3&fit=pad&gravity=bottom&background=%230f8",
      { method: "POST", body },
    ),
  );
  assert.strictEqual(response.status, 200);
  assert.ok(response.body);
  assert.deepEqual(await readPixels(response.body), out);
  const blended = await resize(1, 1, Uint8Array.of(255, 0, 0, 128), { background: "#0000ff" });
  assert.deepEqual([...blended.data], [128, 0, 127, 255]);
  for (const options of [
    { trim: { left: 4 } },
    { gravity: "bogus" },
    ...["top-left", "top-right", "bottom-left", "bottom-right"].map((gravity) => ({ gravity })),
    { gravity: { x: 2, y: 0 } },
    { background: "blueish" },
    { fit: "pad", width: 1 },
    { hue: 90 },
    { invert: true },
    { kernel: "auto" },
    { crop: { left: 1 } },
    { grayscale: true },
    { convolve: [0, 0, 0, 0, 1, 0, 0, 0, 0] },
  ] as const)
    // @ts-expect-error Exercise unsupported transform options.
    await expect(resize(4, 2, data, options)).rejects.toBeInstanceOf(TypeError);
});
test("Automatic resize normalizes edges, uses premultiplied alpha and handles single rows", async () => {
  for (const [w, h, width, height] of [
    [1, 1, 7, 7],
    [333, 1, 3, 1],
    [7, 13, 93, 61],
    [601, 339, 77, 45],
  ] as const) {
    const data = Uint8Array.from({ length: w * h * 4 }, (_, i) => [34, 78, 178, 123][i % 4]);
    const out = await resize(w, h, data, { width, height, fit: "cover" });
    assert.strictEqual(out.width, width);
    assert.strictEqual(out.height, height);
    assert.ok(out.data.every((v, i) => v === data[i % 4]));
  }
  const out = await resize(2, 1, Uint8Array.of(255, 0, 0, 0, 0, 0, 255, 255), {
    width: 9,
    fit: "contain",
  });
  assert.ok(out.data.every((v, i) => i % 4 !== 0 || !v));
  assert.strictEqual(out.data[4 * 4 + 2], 255);
});
test("16-bit HDR is tone mapped before quantization", async () => {
  const pngOptions = { color: 0, depth: 16, cicp: Uint8Array.of(1, 16, 0, 1) };
  const data = Uint8Array.from({ length: 512 }, (_, i) => (i % 2 ? i >> 1 : 100));
  const source = { width: 256, height: 1, data };
  const bytes = samplePng(source, pngOptions);
  const decoded = await readPixels(byteStream(bytes));
  assert.ok(new Set(decoded.data.filter((_, i) => i % 4 === 0)).size > 1);
});

test("scaled JPEG decoding preserves bands across scratch buffer boundaries", async () => {
  const width = 1024,
    height = 1024;
  const data = new Uint8Array(width * height * 4);
  for (let i = 0; i < data.length; i += 4) {
    const level = Math.floor(i / (width * 4 * 128)) * 30;
    data.fill(level, i, i + 3);
    data[i + 3] = 255;
  }
  const input = fixture({ width, height, data }, { format: "jpeg", quality: 95 });
  const result = await im
    .input(byteStream(input))
    .transform({ width: 512 })
    .output({ format: png });
  const out = await readPixels(result);
  assert.strictEqual(out.height, 512);
  for (let y = 0; y < 512; y++)
    assert.ok(Math.abs(out.data[y * 512 * 4] - Math.floor(y / 64) * 30) <= 3, "row " + y);
});

test("large thumbnails retain alpha weights and replicate odd edges across reused rows", () => {
  const width = 2049,
    height = 2049;
  const reduced = thumbnail(width, height, createCodec(), true);
  assert.ok(reduced);
  const { row, image } = reduced;
  const src = new Uint8Array(width * 4);
  src.set([255, 0, 0, 255, 0, 0, 255, 0, 55, 23, 2, 0, 33, 4, 55, 0]);
  src.set([0, 100, 255, 2], src.length - 4);
  row(src, 0);
  src.fill(0);
  src.set([0, 255, 0, 127, 0, 0, 255, 128]);
  src.set([0, 200, 0, 1], src.length - 4);
  row(src, 1);
  assert.deepEqual([...image.data.slice(0, 8)], [128, 64, 64, 128, 0, 0, 0, 0]);
  const end = image.width * 4;
  assert.deepEqual([...image.data.slice(end - 4, end)], [0, 133, 170, 2]);
  src.set([1, 2, 3, 0, 17, 18, 19, 1]);
  row(src, height - 1);
  assert.deepEqual([...image.data.slice(-end, -end + 4)], [17, 18, 19, 1]);
  assert.deepEqual([...image.data.slice(-4)], [0, 200, 0, 1]);
});

function subject(width: number, height: number, cx: number, cy: number) {
  const data = new Uint8Array(width * height * 4).fill(255);
  for (let y = 0; y < height; y++)
    for (let x = 0; x < width; x++)
      if (Math.hypot(x - width * cx, y - height * cy) < Math.min(width, height) / 5)
        data.set([220, 30, 20, 255], (y * width + x) * 4);
  return data;
}

test("auto crop samples the same subject before row reduction and after frame composition", async () => {
  using images = new Image();
  const width = 385,
    height = 257;
  const frames = [0.2, 0.8].map((x) => ({ data: subject(width, height, x, 0.5), duration: 50 }));
  for (const format of ["png", "webp", "gif"] as const) {
    for (const animated of [false, true]) {
      const source = fixture(
        animated ? { width, height, frames } : { width, height, data: frames[0].data },
        { format: "png" },
      );
      const input = await outputBytes(images, byteStream(source), { format, animated });
      for (const rotate of [0, 90] as const) {
        const options = {
          width: 64,
          height: 48,
          fit: "cover",
          gravity: "auto",
          rotate,
          flip: "h",
        } as const;
        const convert = async (resident: boolean) => {
          const pipe = images.input(byteStream(input));
          // A separate identity transform forces a full canvas before the crop.
          const output = await (resident ? pipe.transform({}) : pipe)
            .transform(options)
            .output({ format: "png", animated });
          return new Response(output).bytes();
        };
        assert.deepEqual(
          await convert(false),
          await convert(true),
          format + " " + rotate + " " + animated,
        );
      }
    }
  }
});

test("reduced JPEG crops track a subject across rotation and odd dimensions", async () => {
  using images = new Image();
  const width = 769,
    height = 513;
  const input = fixture(
    { width, height, data: subject(width, height, 0.8, 0.5) },
    { format: "jpeg", quality: 95 },
  );
  const full = await readPixels(byteStream(input));
  const fullPng = fixture(full, { format: "png" });
  for (const rotate of [0, 90, 180, 270] as const) {
    const convert = async (bytes: Bytes) =>
      readPixels(
        await images
          .input(byteStream(bytes))
          .transform({ width: 96, height: 96, fit: "cover", gravity: "auto", rotate, flip: "h" })
          .output({ format: "png" }),
      );
    const actual = await convert(input);
    const reference = await convert(fullPng);
    assert.deepEqual([actual.width, actual.height], [96, 96]);
    // Track the centroid of the red subject against a full-resolution decode.
    function center(data: Uint8Array) {
      let sx = 0,
        sy = 0,
        total = 0;
      for (let i = 0; i < data.length; i += 4) {
        const weight = Math.max(0, data[i] - data[i + 1]);
        sx += ((i / 4) % 96) * weight;
        sy += Math.floor(i / 384) * weight;
        total += weight;
      }
      assert.ok(total > 0);
      return [sx / total, sy / total];
    }
    const [x, y] = center(actual.data);
    const [u, v] = center(reference.data);
    assert.ok(Math.hypot(x - u, y - v) < 1, JSON.stringify({ rotate, x, y, u, v }));
  }
});

function portraitPixels(profile: boolean, radius: number) {
  const pixels = new Uint8Array(48 * 48 * 4);
  for (let i = 0; i < 48 * 48; i++) {
    const x = ((i % 48) - 14) / radius;
    const y = (Math.floor(i / 48) - 18) / radius;
    let rgb = [70, 100, 140];
    if (y > 1 && Math.abs(x) < 1.4) rgb = [40, 45, 65];
    if (x * x + y * y * 0.65 < 1) rgb = [60, 35, 20];
    if (x * x + y * y * 0.7 < 0.8 && y > -0.75 && (!profile || x < 0.15 + y * 0.3))
      rgb = [230, 175, 139];
    if (profile) {
      if (Math.hypot(x + 0.5, y + 0.16) < 0.15) rgb = [42, 32, 25];
      if (Math.hypot(x + 0.84, y - 0.13) < 0.16) rgb = [225, 165, 125];
      if (Math.abs(x + 0.55) < 0.18 && Math.abs(y - 0.5) < 0.1) rgb = [145, 42, 44];
    } else {
      if (Math.hypot(Math.abs(x) - 0.39, y + 0.16) < 0.15) rgb = [42, 32, 25];
      if (Math.hypot(x, y - 0.18) < 0.15) rgb = [192, 120, 99];
      if (Math.abs(x) < 0.32 && Math.abs(y - 0.57) < 0.1) rgb = [145, 42, 44];
    }
    pixels.set([...rgb, 255], i * 4);
  }
  return pixels;
}

test("face gravity refines portrait and profile centers on both axes", async () => {
  for (const [profile, radius, x, y] of [
    [false, 12, 15, 19],
    [true, 12, 10, 18],
    [true, 7, 12, 19],
  ] as const) {
    const pixels = portraitPixels(profile, radius);
    for (const [width, height, left, top] of [
      [20, 48, x - 10, 0],
      [48, 20, 0, y - 10],
    ] as const) {
      const options = { width, height, fit: "cover" } as const;
      const actual = await resize(48, 48, pixels, { ...options, gravity: "face" });
      const expected = await resize(48, 48, pixels, { trim: { left, top, width, height } });
      assert.deepEqual(actual, expected);
    }
  }
});

test("face gravity centers the outer bounds of a group on either axis", async () => {
  const portrait = portraitPixels(false, 12);
  for (const vertical of [false, true]) {
    const width = vertical ? 96 : 256;
    const height = vertical ? 256 : 96;
    const data = new Uint8Array(width * height * 4);
    for (let i = 0; i < data.length; i += 4) data.set(portrait.subarray(0, 4), i);
    for (const start of [60, 120]) {
      for (let y = 0; y < 48; y++) {
        const row = (y + (vertical ? start : 24)) * width;
        data.set(portrait.subarray(y * 192, (y + 1) * 192), (row + (vertical ? 24 : start)) * 4);
      }
    }
    const result = await resize(width, height, data, {
      width: vertical ? 96 : 128,
      height: vertical ? 128 : 96,
      fit: "cover",
      gravity: "face",
    });
    // Both faces should land about 30 pixels to either side of the midpoint.
    for (const center of [34, 94]) {
      const index = vertical ? center * 96 + 38 : 42 * 128 + center;
      assert.ok(result.data[index * 4] > 170);
    }
  }
});

test("face zoom frames the group before resize and works in Worker queries", async () => {
  const data = portraitPixels(false, 12);
  const options = { gravity: "face", fit: "cover", width: 48, height: 48 } as const;
  const original = await resize(48, 48, data, options);
  assert.deepEqual(await resize(48, 48, data, { ...options, zoom: 0 }), original);
  const close = await resize(48, 48, data, { ...options, zoom: 1 });
  assert.strictEqual(close.width, 48);
  assert.strictEqual(close.height, 48);
  const skin = (pixels: Bytes) => pixels.filter((v, i) => i % 4 === 0 && v > 170).length;
  assert.ok(skin(close.data) > 2 * skin(original.data));
  const response = await worker.fetch(
    new Request("https://test/png?width=48&height=48&fit=cover&gravity=face&zoom=1", {
      method: "POST",
      body: fixture({ width: 48, height: 48, data }, { format: "png" }),
    }),
  );
  assert.ok(response.body);
  assert.deepEqual(await readPixels(response.body), close);
  const scene = subject(48, 48, 0.8, 0.5);
  assert.deepEqual(
    await resize(48, 48, scene, { ...options, width: 20, zoom: 0.4 }),
    await resize(48, 48, scene, { ...options, width: 20, gravity: "auto" }),
  );
  for (const zoom of [-0.1, 1.1, NaN, Infinity])
    await expect(resize(48, 48, data, { ...options, zoom })).rejects.toBeInstanceOf(TypeError);
  await expect(resize(48, 48, data, { zoom: 0.4 })).rejects.toBeInstanceOf(TypeError);
});

test("banded JPEG face zoom matches a full canvas before and after inspection", async () => {
  using images = new Image();
  const width = 2305;
  const height = 1821;
  const portrait = portraitPixels(false, 12);
  const data = new Uint8Array(width * height * 4);
  const pixels = new Uint32Array(data.buffer);
  const source = new Uint32Array(portrait.buffer);
  pixels.fill(source[0]);
  const scale = 9;
  for (let y = 0; y < 48 * scale; y++) {
    for (let x = 0; x < 48 * scale; x++) {
      const index = Math.floor(y / scale) * 48 + Math.floor(x / scale);
      pixels[(y + 717) * width + 1503 + x] = source[index];
    }
  }
  const input = fixture({ width, height, data }, { format: "jpeg", quality: 95 });
  const options = { width: 512, height: 640, fit: "crop", gravity: "face" } as const;
  const compare = async (bytes: Bytes, zoom: number, inspect: boolean) => {
    // An identity step forces full resolution before face detection.
    const expected = await readPixels(
      await images
        .input(byteStream(bytes))
        .transform({})
        .transform({ ...options, zoom })
        .output({ format: "png" }),
    );
    let offset = 0;
    const pipe = images.input(
      new ReadableStream<Bytes>({
        pull(controller) {
          if (offset >= bytes.length) return controller.close();
          controller.enqueue(bytes.subarray(offset, offset + 997));
          offset += 997;
        },
      }),
    );
    if (inspect) assert.strictEqual((await pipe.info()).width, width);
    const actual = await readPixels(
      await pipe.transform({ ...options, zoom }).output({ format: "png" }),
    );
    assert.deepEqual(actual, expected);
    return actual.width;
  };
  assert.ok((await compare(input, 1, false)) < options.width);
  assert.strictEqual(await compare(input, 0.15, true), options.width);
  const scene = fixture(
    { width, height, data: subject(width, height, 0.8, 0.5) },
    { format: "jpeg" },
  );
  assert.strictEqual(await compare(scene, 1, false), options.width);
});

test("full-resolution JPEG face crops use the same detector samples as the canvas", async () => {
  using images = new Image();
  // Each guide sample lands in the middle of a solid block of the portrait.
  const portrait = new Uint32Array(portraitPixels(false, 12).buffer);
  const size = 48 * 48;
  const data = new Uint8Array(size * size * 4);
  const pixels = new Uint32Array(data.buffer);
  for (let y = 0; y < size; y++) {
    for (let x = 0; x < 48; x++) {
      const start = y * size + x * 48;
      pixels.fill(portrait[Math.floor(y / 48) * 48 + x], start, start + 48);
    }
  }
  const input = fixture({ width: size, height: size, data }, { format: "jpeg" });
  const crop = async (gravity: "auto" | "face", resident: boolean) => {
    const pipe = images.input(byteStream(input));
    const body = await (resident ? pipe.transform({}) : pipe)
      .transform({ width: 640, height: 1536, fit: "crop", gravity })
      .output({ format: "png" });
    return new Response(body).bytes();
  };
  const expected = await crop("face", true);
  assert.notDeepEqual(expected, await crop("auto", true));
  assert.deepEqual(await crop("face", false), expected);
});

test("portrait JPEG face misses preserve the vertical auto window with and without zoom", async () => {
  using images = new Image();
  const width = 1821;
  const height = 2305;
  const input = fixture(
    { width, height, data: subject(width, height, 0.5, 0.8) },
    { format: "jpeg" },
  );
  // The smaller scaled image fits alongside the face guide. The larger
  // one needs a replay that samples only the selected window.
  for (const [target, zoom] of [
    [641, 0.35],
    [1301, 0.35],
    [1301, 0],
  ]) {
    const options = {
      width: target,
      height: 281,
      fit: "cover",
      gravity: "face",
      zoom,
    } as const;
    const crop = async (resident: boolean) => {
      const pipe = images.input(byteStream(input));
      const body = await (resident ? pipe.transform({}) : pipe)
        .transform(options)
        .output({ format: "png" });
      return new Response(body).bytes();
    };
    assert.deepEqual(await crop(false), await crop(true));
  }
});

test("face crops keep the aspect ratio across the 1024px inference limit", async () => {
  const portrait = portraitPixels(false, 12);
  for (const [width, height, scale] of [
    [1024, 512, 2],
    [512, 1024, 2],
    [2048, 1024, 4],
  ] as const) {
    const data = new Uint8Array(width * height * 4);
    const background = portrait.subarray(0, 4);
    for (let i = 0; i < data.length; i += 4) data.set(background, i);
    const left = Math.floor(width * 0.625);
    const top = Math.floor(height * 0.6);
    for (let y = 0; y < 48 * scale; y++) {
      for (let x = 0; x < 48 * scale; x++) {
        const index = (Math.floor(y / scale) * 48 + Math.floor(x / scale)) * 4;
        data.set(portrait.subarray(index, index + 4), ((top + y) * width + left + x) * 4);
      }
    }
    const { data: result } = await resize(width, height, data, {
      width: 128,
      height: 128,
      fit: "cover",
      gravity: "face",
    });
    let total = 0;
    let sum = 0;
    for (let i = 0; i < result.length; i += 4) {
      if (result[i] > 170 && result[i + 1] > 120) {
        total++;
        sum += width > height ? (i / 4) % 128 : Math.floor(i / 512);
      }
    }
    assert.ok(total > 0 && Math.abs(sum / total - 64) < 5, width + "x" + height);
  }
});

test("JPEG auto and face crops keep the subject for integer and filtered windows", async () => {
  using images = new Image();
  const width = 768;
  const height = 512;
  const input = fixture(
    { width, height, data: subject(width, height, 0.8, 0.5) },
    { format: "jpeg" },
  );
  // The half-size JPEG is 384 x 256. The first window only copies rows,
  // while the second needs Lanczos taps from the same source.
  for (const h of [256, 199]) {
    const crop = async (gravity: "auto" | "face") =>
      readPixels(
        await images
          .input(byteStream(input))
          .transform({ width: 160, height: h, fit: "crop", gravity })
          .output({ format: "png" }),
      );
    const auto = await crop("auto");
    assert.deepEqual(await crop("face"), auto);
    const center = (Math.floor(h / 2) * 160 + 80) * 4;
    assert.ok(auto.data[center] - auto.data[center + 1] > 150);
  }
});

test("reduced face crops preserve the auto guide on a miss", async () => {
  using images = new Image();
  const width = 769;
  const height = 513;
  const data = subject(width, height, 0.8, 0.5);
  for (const format of ["jpeg", "png", "webp"] as const) {
    const input = fixture({ width, height, data }, { format });
    for (const rotate of [0, 90] as const) {
      const crop = async (gravity: "auto" | "face") =>
        new Response(
          await images
            .input(byteStream(input))
            .transform({ width: 64, height: 64, fit: "cover", gravity, rotate, flip: "h" })
            .output({ format: "png" }),
        ).bytes();
      assert.deepEqual(await crop("face"), await crop("auto"), format + " " + rotate);
    }
  }
});

test("face gravity ignores a shirt collar and tie", async () => {
  const pixels = new Uint8Array(48 * 48 * 4);
  for (let i = 0; i < 48 * 48; i++) {
    const x = Math.abs((i % 48) - 12);
    const y = Math.floor(i / 48);
    const collar = 6 * (1 - y / 24);
    let rgb = [20, 28, 42];
    if (x < collar + 5) rgb = [40, 50, 64];
    if (x < collar) rgb = [240, 240, 235];
    if (x < 2 + y / 20) rgb = [170, 30, 40];
    pixels.set([...rgb, 255], i * 4);
  }
  const options = { width: 20, height: 48, fit: "cover" } as const;
  assert.deepEqual(
    await resize(48, 48, pixels, { ...options, gravity: "face" }),
    await resize(48, 48, pixels, { ...options, gravity: "auto" }),
  );
});

test("face gravity falls back to auto on non-face scenes after a portrait", async () => {
  for (const [width, height] of [
    [20, 48],
    [48, 20],
  ] as const) {
    const options = { width, height, fit: "cover" } as const;
    await resize(48, 48, portraitPixels(true, 12), { ...options, gravity: "face" });
    const scene = subject(48, 48, 0.8, 0.5);
    assert.deepEqual(
      await resize(48, 48, scene, { ...options, gravity: "face" }),
      await resize(48, 48, scene, { ...options, gravity: "auto" }),
    );
  }
});

test("face fallback restores the full crop workspace for narrow images", async () => {
  const options = { width: 40, height: 29, fit: "cover" } as const;
  for (const [width, height] of [
    [1, 25],
    [25, 1],
  ] as const) {
    const stripe = Uint8Array.from({ length: width * height * 4 }, (_, i) =>
      i % 4 === 3 ? 255 : (i >> 2) * 10,
    );
    const actual = await resize(width, height, stripe, { ...options, gravity: "face" });
    assert.deepEqual(actual, await resize(width, height, stripe, { ...options, gravity: "auto" }));
  }
});

test("auto gravity matches crop32b integer windows on both axes", async () => {
  // Reference positions from the standalone model, including the mirrored cases.
  for (const [w, h, x, y, left, top] of [
    [96, 48, 0.2, 0.5, 10, 0],
    [96, 48, 0.8, 0.5, 54, 0],
    [48, 96, 0.5, 0.2, 0, 10],
    [48, 96, 0.5, 0.8, 0, 54],
  ] as const) {
    const data = subject(w, h, x, y);
    const width = w > h ? 32 : w,
      height = h > w ? 32 : h;
    const expected = await resize(w, h, data, { trim: { left, top, width, height } });
    for (const fit of ["cover", "crop"] as const) {
      const actual = await resize(w, h, data, { width, height, fit, gravity: "auto" });
      assert.deepEqual(actual, expected);
    }
  }
});

test("auto gravity composes with orientation, resizing and Worker queries", async () => {
  const data = subject(96, 48, 0.8, 0.5);
  const pngBody = fixture({ width: 96, height: 48, data }, { format: "png" });
  const options = { width: 16, height: 24 };
  const expected = await resize(96, 48, data, {
    ...options,
    fit: "cover",
    gravity: { x: 27 / 32, y: 0 },
  });
  const result = await worker.fetch(
    new Request("https://test/png?width=16&height=24&fit=cover&gravity=auto", {
      method: "POST",
      body: pngBody,
    }),
  );
  assert.strictEqual(result.status, 200);
  assert.ok(result.body);
  assert.deepEqual(await readPixels(result.body), expected);
  const rotated = await resize(96, 48, data, {
    rotate: 90,
    width: 48,
    height: 32,
    fit: "cover",
    gravity: "auto",
  });
  const manual = im
    .input(byteStream(pngBody))
    .transform({ rotate: 90 })
    .transform({ trim: { left: 0, top: 54, width: 48, height: 32 } });
  assert.deepEqual(rotated, await readPixels(await manual.output({ format: "png" })));
});

test("auto gravity leaves the default fit and non-cropping transforms unchanged", async () => {
  const data = subject(96, 48, 0.8, 0.5);
  const expected = await resize(96, 48, data, { width: 32, height: 32, fit: "scale-down" });
  assert.deepEqual([expected.width, expected.height], [32, 16]);
  for (const options of [
    { width: 32 },
    { width: 32, height: 32 },
    { width: 32, fit: "cover" },
  ] as const)
    assert.deepEqual(await resize(96, 48, data, { ...options, gravity: "auto" }), expected);
  for (const fit of ["scale-down", "contain", "pad"] as const) {
    const options = { width: 32, height: 32, fit };
    assert.deepEqual(
      await resize(96, 48, data, { ...options, gravity: "auto" }),
      await resize(96, 48, data, options),
    );
  }
  const result = await worker.fetch(
    new Request("https://test/png?width=32&height=32&gravity=auto", {
      method: "POST",
      body: fixture({ width: 96, height: 48, data }, { format: "png" }),
    }),
  );
  assert.ok(result.body);
  assert.deepEqual(await readPixels(result.body), expected);
});

test("aspect-crop scales down to cover and crops smaller sources without enlarging", async () => {
  const portrait = subject(612, 613, 0.5, 0.8);
  const out = await resize(612, 613, portrait, {
    width: 1920,
    height: 1120,
    fit: "aspect-crop",
    gravity: "bottom",
  });
  assert.deepEqual(out, await resize(612, 613, portrait, { trim: { top: 256, height: 357 } }));

  const data = subject(96, 48, 0.8, 0.5);
  for (const [width, height] of [
    [64, 96],
    [128, 192],
  ] as const) {
    const actual = await resize(96, 48, data, {
      width,
      height,
      fit: "aspect-crop",
      gravity: "auto",
    });
    assert.deepEqual(actual, await resize(96, 48, data, { trim: { left: 54, width: 32 } }));
  }
  const opts: TransformOptions = { width: 16, height: 9, gravity: "right" };
  assert.deepEqual(
    await resize(96, 48, data, { ...opts, fit: "aspect-crop" }),
    await resize(96, 48, data, { ...opts, fit: "cover" }),
  );
  assert.deepEqual(await resize(96, 48, data, { width: 192, fit: "aspect-crop" }), {
    width: 96,
    height: 48,
    data,
  });
  const stripe = Uint8Array.from([10, 40, 80, 120].flatMap((r) => [r, 0, 0, 255]));
  const centered = await resize(4, 1, stripe, { width: 6, height: 2, fit: "aspect-crop" });
  assert.deepEqual(centered.data, stripe.slice(4));
  const tiny = await resize(96, 48, data, { width: 1, height: 2000, fit: "aspect-crop" });
  assert.deepEqual([tiny.width, tiny.height], [1, 48]);
});

test("scale-up fits inside larger bounds and never reduces a source, including JPEG", async () => {
  const raw = { width: 96, height: 48, data: subject(96, 48, 0.2, 0.5) };
  for (const format of ["jpeg", "webp", "png"] as const) {
    const bytes = fixture(raw, { format });
    const original = await readPixels(byteStream(bytes));
    for (const options of [
      { width: 8, height: 8 },
      { width: 192, height: 24 },
    ] as const) {
      const stream = await im
        .input(byteStream(bytes))
        .transform({ ...options, fit: "scale-up" })
        .output({ format: "png" });
      assert.deepEqual(await readPixels(stream), original);
    }
  }
  for (const options of [{ width: 192 }, { height: 96 }, { width: 192, height: 192 }] as const) {
    const result = await resize(96, 48, raw.data, { ...options, fit: "scale-up" });
    assert.deepEqual([result.width, result.height], [192, 96]);
  }
});

test("Worker accepts both fit modes and respects top gravity", async () => {
  const body = fixture({ width: 48, height: 96, data: subject(48, 96, 0.5, 0.2) });
  for (const [fit, w, h] of [
    ["aspect-crop", 48, 48],
    ["scale-up", 72, 144],
  ] as const) {
    const result = await worker.fetch(
      new Request("https://test/png?width=144&height=144&fit=" + fit + "&gravity=top", {
        method: "POST",
        body,
      }),
    );
    assert.strictEqual(result.status, 200);
    assert.ok(result.body);
    const out = await readPixels(result.body);
    assert.deepEqual([out.width, out.height], [w, h]);
    if (fit === "aspect-crop")
      assert.deepEqual(out.data, (await readPixels(byteStream(body))).data.slice(0, w * h * 4));
  }
});

test("thumbnail reduction keeps pending odd rows for every level in one instance", () => {
  const codec = createCodec();
  const width = 8193,
    height = 8193;
  const reduced = thumbnail(width, height, codec, true);
  assert.ok(reduced);
  const { row, image } = reduced;
  assert.deepEqual([image.width, image.height], [1025, 1025]);
  const src = new Uint8Array(width * 4);
  for (let i = 0; i < 8; i++) {
    src.fill(255);
    for (let x = 0; x < src.length; x += 4) src[x] = i * 16;
    row(src, i);
  }
  assert.deepEqual([...image.data.slice(0, 4)], [56, 255, 255, 255]);
  src.set([10, 25, 47, 127], src.length - 4);
  row(src, height - 1);
  assert.deepEqual([...image.data.slice(-4)], [10, 25, 47, 127]);
});

test("thumbnail rows match scalar alpha weighting through the last odd pixel", () => {
  const width = 2055;
  const reduced = thumbnail(width, 2049, createCodec(), true);
  assert.ok(reduced);
  const rows = [1, 2].map((seed) =>
    Uint8Array.from({ length: width * 4 }, (_, i) => {
      seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0;
      return i < 8 ? 0 : i < 16 ? 255 : seed >>> 24;
    }),
  );
  const expected = new Uint8Array(reduced.image.width * 4);
  for (let x = 0; x < width; x += 2) {
    const sums = [0, 0, 0];
    let alpha = 0;
    for (const row of rows)
      for (const pos of [x, Math.min(width - 1, x + 1)]) {
        const a = row[pos * 4 + 3];
        alpha += a;
        for (let c = 0; c < 3; c++) sums[c] += row[pos * 4 + c] * a;
      }
    if (alpha)
      for (let c = 0; c < 3; c++)
        expected[x * 2 + c] = Math.floor((sums[c] + (alpha >> 1)) / alpha);
    expected[x * 2 + 3] = (alpha + 2) >> 2;
  }
  reduced.row(rows[0], 0);
  reduced.row(rows[1], 1);
  assert.deepEqual(reduced.image.data.slice(0, expected.length), expected);
});
