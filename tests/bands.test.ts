import { assert, test } from "vite-plus/test";

import { Image } from "../src/js/index.js";
import { byteStream, type ByteStream } from "./bytes.ts";
import { createCodec } from "./codec.ts";
import { samplePng } from "./pixels.ts";
import { canvasGrid, decodeImage } from "./reference/decoder.js";
import { canvasPixels, draw, orient, transform } from "./reference/transform.js";
import { copyFrame } from "./reference/webp.js";

// Read every output row without the thumbnail reduction used for small outputs.
async function unpack(
  stream: ByteStream,
): Promise<{ width: number; height: number; data: Buffer }> {
  const bytes = new Uint8Array(await new Response(stream).arrayBuffer());
  const grid = (width: number, height: number) => {
    const data = Buffer.alloc(width * height * 4);
    return {
      image: { width, height, data, grid: true },
      prepare() {},
      bind() {},
      row(pixels: Uint8Array, y: number) {
        data.set(pixels, y * width * 4);
      },
    };
  };
  return decodeImage(bytes, { grid });
}

function pattern(width: number, height: number) {
  const data = Buffer.alloc(width * height * 4);
  for (let y = 0; y < height; y++) {
    for (let x = 0; x < width; x++) {
      const i = (y * width + x) * 4;
      data[i] = x + 2 * y;
      data[i + 1] = y;
      data[i + 2] = x ^ y;
      data[i + 3] = 128 + ((x + y) & 127);
    }
  }
  return { width, height, data };
}

test("growing a row plan preserves pending input and subsequent refills", async () => {
  using images = new Image();
  const input = pattern(241, 141);
  const bytes = samplePng(input, { color: 6 });
  assert.ok(bytes.length > 57344);
  const pipe = images.input(byteStream(bytes));
  for (let i = 0; i < 64; i++) pipe.transform({ flip: "h" });
  const result = await unpack(await pipe.output({ format: "png" }));
  assert.deepEqual(result.data, input.data);
});

test("lossless WebP matches repeated PNG rows across pixel and band boundaries", async () => {
  using images = new Image();
  for (const width of [1, 3, 4, 5, 16, 17, 257]) {
    const input = pattern(width, 131);
    const stride = width * 4;
    for (let y = 1; y < input.height; y++) {
      if (y % 13 !== 0) input.data.copyWithin(y * stride, (y - 1) * stride, y * stride);
    }
    const stream = await images
      .input(byteStream(samplePng(input, { color: 6 })))
      .output({ format: "webp", quality: 100 });
    const result = await unpack(stream);
    assert.equal(result.width, width);
    assert.equal(result.height, input.height);
    assert.deepEqual(result.data, input.data);
  }
});

test("PNG to lossless WebP keeps the same transforms through a one-row final strip", async () => {
  using images = new Image();
  for (const step of [1, 97, 1]) {
    const input = pattern(257, 129);
    const { data, width } = input;
    // Grayscale in the first strip, then independent RGB and alpha.
    for (let i = 0; i < 64 * width; i++) {
      const gray = (i % width) * step + Math.floor(i / width);
      data.fill(gray & 255, 4 * i, 4 * i + 3);
    }
    const pipe = images.input(byteStream(samplePng(input, { color: 6 })));
    await pipe.info();
    const stream = await pipe.output({ format: "webp", quality: 100 });
    assert.deepEqual((await unpack(stream)).data, data);
  }
});

test("lossless WebP keeps a smooth PNG alpha ramp compact across strips", async () => {
  using images = new Image();
  const input = pattern(513, 257);
  for (let i = 0; i < input.width * input.height; i++) {
    input.data.fill(255, 4 * i, 4 * i + 3);
    input.data[4 * i + 3] = (i % input.width) + Math.floor(i / input.width);
  }
  const stream = await images
    .input(byteStream(samplePng(input, { color: 6 })))
    .output({ format: "webp", quality: 100 });
  const bytes = await new Response(stream).bytes();
  // The RIFF writer retains the compressed payload until its length is known.
  assert.ok(bytes.length < (input.width * input.height) / 8);
  assert.deepEqual((await unpack(byteStream(bytes))).data, input.data);
});

test("ordinary row resizes match canvas pixels across ring wraps and mixed axes", async () => {
  const codec = createCodec();
  using images = new Image();
  for (const [w, h, width, height] of [
    [321, 257, 193, 159],
    [113, 11, 44, 52],
    [21, 399, 44, 52],
  ] as const) {
    const input = pattern(w, h);
    const options = { width, height, fit: "squeeze" } as const;
    const stream = await images
      .input(byteStream(samplePng(input, { color: 6 })))
      .transform(options)
      .output({ format: "png" });
    const result = await unpack(stream);
    const expected = transform(codec, input, options);
    assert.deepEqual(result.data, expected.data);
  }
});

test("chained transforms retain Wasm pixels through resize, crop and paint", () => {
  const codec = createCodec();
  const reference = createCodec();
  const steps = [
    { rotate: 90, flip: "hv", width: 89, height: 37, fit: "squeeze" },
    {
      trim: { left: 2, right: 1, top: 1 },
      width: 56,
      height: 34,
      fit: "cover",
      gravity: "auto",
      gamma: 1.2,
    },
    { blur: 2, sharpen: 1, background: "#22446688", border: { width: 2, color: "#880044" } },
    { trim: { mode: "color", color: "#880044" }, rotate: 270 },
  ];
  let live = pattern(72, 55);
  let expected = pattern(72, 55);
  for (const step of steps) {
    live = transform(codec, live, step, undefined, true);
    expected = transform(reference, expected, step);
    assert.ok("ptr" in live);
    assert.ok(!("data" in live));
    assert.deepEqual(canvasPixels(codec, live), expected);
  }
});

test("padding after an unchanged resize and paint uses the expanded canvas", () => {
  const codec = createCodec();
  const input = pattern(37, 25);
  const result = transform(codec, input, {
    width: 37,
    height: 45,
    fit: "pad",
    brightness: 0.8,
    background: "red",
  });
  assert.equal(result.width, 37);
  assert.equal(result.height, 45);
  assert.equal(result.data.length, 37 * 45 * 4);
  assert.deepEqual([...result.data.subarray(0, 4)], [255, 0, 0, 255]);
});

test("large paint tiles agree with whole-image kernels across seams and edges", async () => {
  const codec = createCodec();
  const input = pattern(2111, 1991);
  const overlay = pattern(73, 81);
  const options = {
    gamma: 1.1,
    blur: 7,
    sharpen: { mode: "gaussian", amount: 1.5, sigma: 1.4 },
  } as const;
  const paint = { right: 3, bottom: 55, opacity: 0.6, repeat: "y" } as const;
  const pipeline = new Image().input(byteStream(samplePng(input, { color: 6 })));
  const result = await unpack(
    await pipeline
      .transform(options)
      .draw(byteStream(samplePng(overlay, { color: 6 })), paint)
      .output({ format: "png" }),
  );
  const stride = input.width * 4;
  for (const y of [0, 960, input.height - 256] as const) {
    const data = Buffer.from(input.data.subarray(y * stride, (y + 256) * stride));
    const expected = transform(codec, { width: input.width, height: 256, data }, options);
    draw(codec, expected, overlay, {
      right: 3,
      top: input.height - 55 - overlay.height - y,
      opacity: 0.6,
      repeat: "y",
    });
    const a = y ? 16 : 0,
      b = y + 256 === input.height ? 256 : 240;
    assert.strictEqual(
      data.compare(result.data, (y + a) * stride, (y + b) * stride, a * stride, b * stride),
      0,
    );
  }
}, 15000);

test("large rectangular rotations keep the final partial strip and flip order", async () => {
  const codec = createCodec();
  const input = pattern(2111, 1991);
  const png = samplePng(input, { color: 6 });
  for (const [rotate, flip] of [[90], [180, "v"], [270, "h"]] as const) {
    const expected = orient(codec, input, rotate, flip);
    const pipeline = new Image().input(byteStream(png));
    const actual = await unpack(
      await pipeline.transform({ rotate, flip }).output({ format: "png" }),
    );
    assert.strictEqual(actual.width, expected.width);
    assert.strictEqual(actual.height, expected.height);
    assert.strictEqual(actual.data.compare(expected.data), 0);
  }
}, 15000);

test("large padded resize keeps global filter coordinates", async () => {
  const codec = createCodec();
  const input = pattern(143, 97);
  const width = 2111,
    height = 1991;
  const png = samplePng(input, { color: 6 });
  const result = await unpack(
    await new Image()
      .input(byteStream(png))
      .transform({ width, height, fit: "pad" })
      .output({ format: "png" }),
  );
  const h = Math.round((input.height * width) / input.width);
  const base = codec.input.value,
    dst = base + input.data.length;
  codec.prepare(input.data.length + width * h * 4);
  new Uint8Array(codec.memory.buffer, base, input.data.length).set(input.data);
  codec.resize(dst, input.width, input.height, width, h, width, h, 0, 0);
  const ref = new Uint8Array(codec.memory.buffer, dst, width * h * 4);
  const top = codec.alignPoint(height - h, 0.5) * width * 4;
  assert.strictEqual(result.data.subarray(top, top + ref.length).compare(ref), 0);
  assert.ok(result.data.subarray(0, top).every((x) => x === 0));
});

test("automatic crop samples the same model input above the inline limit", async () => {
  const codec = createCodec();
  const image = pattern(2111, 1991);
  const bytes = samplePng(image, { color: 6 });
  const png = await new Image()
    .input(byteStream(bytes))
    .transform({ width: 1024, height: 1991, fit: "cover", gravity: "auto" })
    .output({ format: "png" });
  const out = await unpack(png);
  const samples = new Uint8Array(48 * 48 * 4);
  for (let i = 0; i < 48 * 48; i++) {
    const x = Math.floor((((i % 48) + 0.5) * image.width) / 48);
    const y = Math.floor(((Math.floor(i / 48) + 0.5) * image.height) / 48);
    const pos = (y * image.width + x) * 4;
    samples.set(image.data.subarray(pos, pos + 4), i * 4);
  }
  new Uint8Array(codec.memory.buffer, codec.input.value, samples.length).set(samples);
  const left = codec.smartOffset(48, 48, 0, 2111, 1024);
  for (let i = 0; i < 1991; i += 61) {
    const p = (i * 2111 + left) * 4;
    assert.strictEqual(out.data.compare(image.data, p, p + 4096, i * 4096, (i + 1) * 4096), 0);
  }
});

for (const format of ["png", "jpeg"] as const) {
  test(`automatic crop drains every ${format} strip above the inline limit`, async () => {
    const bytes = samplePng(pattern(8, 8), { color: 6 });
    const stream = await new Image()
      .input(byteStream(bytes))
      .transform({ width: 2049, height: 2048, fit: "cover", gravity: "auto" })
      .output({ format });
    const out = await decodeImage(new Uint8Array(await new Response(stream).arrayBuffer()), {
      grid: canvasGrid,
    });
    assert.deepEqual([out.width, out.height], [2049, 2048]);
    assert.ok((out.data.at(-1) ?? 0) > 0);
  });
}

test("partial frames snapshot before disposal across strip boundaries", () => {
  const codec = createCodec();
  for (const width of [128, 2049]) {
    const height = 2048;
    const canvas = { width, height, data: new Uint8Array(width * height * 4) };
    const rect = { x: 3, y: 7, width: 11, height: 65, blend: false, dispose: 1 };
    const data = new Uint8Array(rect.width * rect.height * 4).fill(255);
    const bg = [1, 2, 3, 255];
    function place(dispose: number, initial: boolean) {
      const color = codec.rgbaPixel(bg[0], bg[1], bg[2], bg[3]);
      const [allocation, before, after] = codec.frameOpen(
        width,
        height,
        rect.x,
        rect.y,
        rect.width,
        rect.height,
        rect.blend,
        dispose,
        color,
        initial,
      );
      return copyFrame(codec, canvas, data, color, allocation, before, after);
    }
    const first = place(rect.dispose, true);
    const offset = ((rect.y + 64) * width + rect.x) * 4;
    assert.deepEqual([...first.subarray(offset, offset + 4)], [255, 255, 255, 255]);
    assert.deepEqual([...canvas.data.subarray(offset, offset + 4)], bg);
    assert.deepEqual([...canvas.data.subarray(-4)], bg);
    canvas.data[offset] = 42;
    const second = place(2, false);
    assert.strictEqual(second[offset], 255);
    assert.strictEqual(canvas.data[offset], 42);
  }
});

test("band stages reuse the owner's instance across overlays, cancellation and repeated runs", async () => {
  const input = samplePng(pattern(2111, 1991), { color: 6 });
  const overlay = samplePng(pattern(17, 37), { color: 6 });
  const Original = WebAssembly.Instance;
  let instances = 0;
  WebAssembly.Instance = new Proxy(Original, {
    construct(target, args) {
      instances++;
      return Reflect.construct(target, args);
    },
  });
  try {
    const owner = new Image();
    const chain = () =>
      owner
        .input(byteStream(input))
        .transform({ width: 2150, height: 2000, fit: "squeeze", gamma: 1.2 })
        .draw(byteStream(overlay), { repeat: true, opacity: 0.3 })
        .transform({ rotate: 90, width: 2049, height: 2051, fit: "squeeze", contrast: 1.1 })
        .transform({ rotate: 270, brightness: 0.8 });
    const render = async () =>
      new Response(await chain().output({ format: "webp", quality: 85 })).bytes();
    const a = await render();
    await (await chain().output({ format: "png" })).cancel();
    const b = await render();
    assert.strictEqual(Buffer.compare(a, b), 0);
    assert.strictEqual(instances, 1);
  } finally {
    WebAssembly.Instance = Original;
  }
}, 20000);
