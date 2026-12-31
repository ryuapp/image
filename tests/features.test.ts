import { assert, expect, test } from "vite-plus/test";

import { type ImageTransformer, type TransformOptions, Image } from "../src/js/index.js";
import worker from "../src/js/worker.js";
import { byteStream, type Pixels } from "./bytes.ts";
import { fixture, readPixels } from "./pixels.ts";

const im = new Image();
const red = [255, 0, 0, 255],
  blue = [0, 0, 255, 255];
function solid(width: number, height: number, color = red) {
  return {
    width,
    height,
    data: Uint8Array.from({ length: width * height * 4 }, (_, i) => color[i % 4]),
  };
}
function stream(raw: Pixels) {
  return byteStream(fixture(raw, { format: "png" }));
}
function pixel(image: Pixels, x = 0, y = 0) {
  const start = (y * image.width + x) * 4;
  return [...image.data.subarray(start, start + 4)];
}
async function render(pipeline: ImageTransformer) {
  return readPixels(await pipeline.output({ format: "png" }));
}
async function apply(raw: Pixels, options: TransformOptions) {
  return render(im.input(stream(raw)).transform(options));
}

test("fixed command slots preserve the last border edge and adjacent draw coordinates", async () => {
  const pipeline = im.input(stream(solid(260, 4, blue)));
  await pipeline.info();
  const result = await render(
    pipeline
      .transform({
        width: 258,
        height: 4,
        fit: "squeeze",
        border: { bottom: "25p", color: "#00ff00" },
      })
      .draw(stream(solid(1, 1)), { right: 0, bottom: 0 })
      .draw(stream(solid(1, 1)), { left: 0, top: 0 }),
  );
  assert.deepEqual([result.width, result.height], [258, 5]);
  assert.deepEqual(pixel(result), red);
  assert.deepEqual(pixel(result, 256, 3), blue);
  assert.deepEqual(pixel(result, 256, 4), [0, 255, 0, 255]);
  assert.deepEqual(pixel(result, 257, 4), red);
});

test("band filter scratch does not overwrite the right border percentage", async () => {
  for (const blur of [0, 1]) {
    const result = await apply(solid(260, 12, blue), {
      blur,
      border: { right: "10p", color: "#ff0000" },
    });
    assert.equal(result.width, 286);
    assert.deepEqual(pixel(result, 259), blue);
    assert.deepEqual(pixel(result, 285), red);
  }
});

test("desaturation interpolates in linear light and preserves alpha", async () => {
  const raw = solid(256, 1);
  for (let i = 0; i < 256; i++) raw.data.set([i, 255 - i, (73 * i) & 255, i], i * 4);
  function linear(byte: number) {
    const x = byte / 255;
    return x <= 0.04045 ? x / 12.92 : ((x + 0.055) / 1.055) ** 2.4;
  }
  for (const saturation of [0, 0.25, 0.5, 0.75]) {
    const result = await apply(raw, { saturation });
    for (let i = 0; i < 256; i++) {
      const [r, g, b] = pixel(raw, i).map(linear);
      const y = 0.2126 * r + 0.7152 * g + 0.0722 * b;
      const actual = pixel(result, i);
      assert.equal(actual[3], i);
      for (const [c, v] of [r, g, b].entries()) {
        const x = y + saturation * (v - y);
        const encoded = x <= 0.0031308 ? x * 12.92 : 1.055 * x ** (1 / 2.4) - 0.055;
        // The output transfer table has 8193 linear samples.
        assert.ok(Math.abs(actual[c] - Math.round(255 * encoded)) <= 1);
      }
    }
  }
});

test("saturation preserves neutral grays and limits chroma at the gamut boundary", async () => {
  const raw = solid(256, 1);
  for (let i = 0; i < 256; i++) raw.data.set([i, i, i, 255 - i], i * 4);
  for (const saturation of [0, 0.5, 1, 2, 3, 10])
    assert.deepEqual(await apply(raw, { saturation }), raw);

  const color = solid(1, 1, [199, 207, 209, 139]);
  assert.deepEqual(await apply(color, { saturation: 1 }), color);
  assert.deepEqual(pixel(await apply(color, { saturation: 2 })), [187, 210, 216, 139]);
  assert.deepEqual(pixel(await apply(color, { saturation: 10 })), [88, 226, 255, 139]);
});

test("saturation follows brightness and contrast in a combined transform", async () => {
  const raw = solid(2, 1, [208, 70, 62, 211]);
  raw.data.set([60, 145, 222, 168], 4);
  const tone = { brightness: 1.2, contrast: 1.3 };
  const expected = await apply(await apply(raw, tone), { saturation: 1.5 });
  assert.deepEqual(await apply(raw, { ...tone, saturation: 1.5 }), expected);
});

test("gamma uses reciprocal powers across all 256 levels and preserves alpha", async () => {
  const raw = solid(256, 1);
  for (let i = 0; i < 256; i++) raw.data.set([i, i, i, 123], i * 4);
  for (const gamma of [0, Number.MIN_VALUE, 0.5, 0.8, 1, 1.2, 2, 2.2, Number.MAX_VALUE]) {
    const result = await apply(raw, { gamma });
    for (let i = 0; i < 256; i++) {
      const c =
        gamma === 0 || gamma === 1 || i === 255
          ? i
          : Math.min(255, Math.floor(256 * (i / 255) ** (1 / gamma)));
      assert.deepEqual(pixel(result, i), [c, c, c, 123]);
    }
  }
});

test("border leaves the original alpha intact and scales only pixel edges with dpr", async () => {
  const raw = solid(4, 4, [0, 0, 255, 90]);
  const out = await apply(raw, {
    dpr: 2,
    border: { color: "rgba(255,0,0,0.5)", width: 1, left: 0, top: "25p" },
  });
  assert.deepEqual([out.width, out.height], [6, 7]);
  assert.deepEqual(pixel(out), [255, 0, 0, 128]);
  assert.deepEqual(pixel(out, 0, 1), pixel(raw));
  assert.deepEqual(pixel(out, 4, 4), pixel(out));
  assert.deepEqual(await apply(out, { trim: "color" }), raw);
});

test("Wasm color keywords match their explicit RGBA spelling", async () => {
  const raw = solid(2, 2);
  for (const [name, hex] of Object.entries({
    transparent: "00000000",
    white: "ffffff",
    black: "000000",
    red: "ff0000",
    green: "008000",
    blue: "0000ff",
    yellow: "ffff00",
    gray: "808080",
    grey: "808080",
    cyan: "00ffff",
    magenta: "ff00ff",
    orange: "ffa500",
    purple: "800080",
  })) {
    const border = (color: string) => apply(raw, { border: { color, width: 1 } });
    assert.deepEqual(await border(name.toUpperCase()), await border("#" + hex));
  }
});

test("color tokens, alpha rounding and fractional edges", async () => {
  const raw = solid(8, 4);
  for (const color of ["#f008", "F008", "#ff000088", "rgba(255, 0, 0, .53333)"]) {
    const out = await apply(raw, { border: { color, left: "12.5p" } });
    assert.equal(out.width, 9);
    assert.deepEqual(pixel(out), [255, 0, 0, 136]);
  }
  for (const color of [" RGB( 100%\t0 0 / 50% ) ", "rgba(255\u00a00 0 .5)"]) {
    const out = await apply(raw, { border: { color, width: 1 } });
    assert.deepEqual(pixel(out), [255, 0, 0, 128]);
  }
  for (const color of [
    "#123:",
    "#red",
    "rgb(0,,0)",
    "rgb(1 2 3,)",
    "rgb(1 2 3 4 5)",
    "rgb(1. 2 3)",
    "rgb(1%2 3 4)",
    "rgb(1e1 2 3)",
    "rgb(256 0 0)",
    "rgba(1 2 3 / 101%)",
    "#ffzz",
    "rgb(" + " ".repeat(65536) + ")",
  ])
    await expect(apply(raw, { border: { color, width: 1 } })).rejects.toBeInstanceOf(TypeError);
  for (const left of ["1e2p", ".5p", "-1p", "101p"] as const)
    await expect(apply(raw, { border: { left } })).rejects.toBeInstanceOf(TypeError);
});

test("automatic trim, explicit similarity, transparent corners, keep and flat images", async () => {
  const raw = solid(7, 7, [10, 20, 40, 0]);
  raw.data.set([123, 30, 40, 0], 0);
  raw.data.set(blue, 4 * (7 * 3 + 3));
  assert.deepEqual(await apply(raw, { trim: "color" }), solid(1, 1, blue));
  const kept = await apply(raw, { trim: { mode: "color", keep: 1 } });
  assert.deepEqual([kept.width, kept.height], [3, 3]);
  assert.deepEqual(pixel(kept, 1, 1), blue);
  const white = solid(5, 5, [250, 255, 255, 255]);
  assert.deepEqual(await apply(white, { trim: "color" }), white);
  white.data.set(red, 4 * 12);
  assert.deepEqual(
    await apply(white, { trim: { mode: "color", color: "#fff", tolerance: 250 } }),
    solid(1, 1),
  );
});

test("area trim uses source axes before rotation, and supports sides and rectangles", async () => {
  const raw = solid(10, 8);
  raw.data.set(blue, 4 * 22);
  const out = await apply(raw, {
    trim: { left: 0.2, right: "20p", top: "25p", bottom: 2 },
    rotate: 90,
  });
  assert.deepEqual([out.width, out.height], [4, 6]);
  assert.deepEqual(pixel(out, 3, 0), blue);
  const rect = await apply(raw, {
    trim: { mode: "area", left: 1, top: 1, width: "60p", height: 2 },
    dpr: 2,
    rotate: 90,
  });
  assert.deepEqual(rect, out);
});

test("Worker and library agree on trim, squeeze, dpr, gamma and border", async () => {
  const raw = solid(8, 4, [128, 128, 128, 255]);
  const options: TransformOptions = {
    fit: "squeeze",
    width: 2,
    height: 3,
    trim: { left: 1 },
    gamma: 2,
    dpr: 2,
    border: { width: 1, color: "#f00" },
  };
  const expected = await apply(raw, options);
  assert.deepEqual([expected.width, expected.height], [8, 10]);
  assert.deepEqual(pixel(expected), red);
  assert.deepEqual(pixel(expected, 2, 2), [181, 181, 181, 255]);
  const response = await worker.fetch(
    new Request(
      "https://test/png?trim=(left=1)&fit=squeeze&width=2&height=3&dpr=2&gamma=2&border=(color=rgb(255,0,0),width=1)",
      { method: "POST", body: stream(raw), duplex: "half" },
    ),
  );
  assert.strictEqual(response.status, 200);
  assert.ok(response.body);
  assert.deepEqual(await readPixels(response.body), expected);
});

test("child pipeline renders once with no intermediate encoding, including after info", async () => {
  const child = im.input(stream(solid(8, 4, blue))).transform({ width: 2 });
  assert.strictEqual((await child.info()).width, 8);
  const out = await render(im.input(stream(solid(6, 4))).draw(child, { bottom: 0, right: 1 }));
  assert.deepEqual(pixel(out, 3, 3), blue);
  assert.deepEqual(pixel(out, 4, 3), blue);
  assert.deepEqual(pixel(out, 5, 3), red);
  await expect(child.output({ format: "png" })).rejects.toThrow(/already started/);
});

test("nested draw jobs release scratch without overwriting earlier siblings", async () => {
  const green = [0, 255, 0, 255];
  const first = im.input(stream(solid(512, 256, blue))).transform({ width: 16 });
  const inner = im.input(stream(solid(193, 193, blue))).transform({ width: 4 });
  const second = im
    .input(stream(solid(384, 192, green)))
    .transform({ width: 16 })
    .draw(inner, { top: 1, left: 1 });
  await first.info();
  const result = await render(
    im
      .input(stream(solid(40, 10)))
      .draw(first, { left: 0, top: 0 })
      .draw(second, { left: 20, top: 0 }),
  );
  assert.deepEqual(pixel(result, 0, 0), blue);
  assert.deepEqual(pixel(result, 15, 7), blue);
  assert.deepEqual(pixel(result, 16, 7), red);
  assert.deepEqual(pixel(result, 20, 0), green);
  assert.deepEqual(pixel(result, 21, 1), blue);
  assert.deepEqual(pixel(result, 35, 7), green);
});

test("draw centers by default, clips and tiles on each axis", async () => {
  const base = solid(5, 5);
  const overlay = solid(2, 1, blue);
  overlay.data.set([0, 255, 0, 255], 4);
  for (const repeat of [false, true, "x", "y"] as const) {
    const out = await render(im.input(stream(base)).draw(stream(overlay), { repeat }));
    assert.deepEqual(pixel(out, 1, 2), blue);
    assert.deepEqual(pixel(out, 0, 2), repeat === true || repeat === "x" ? [0, 255, 0, 255] : red);
    assert.deepEqual(pixel(out, 1, 0), repeat === true || repeat === "y" ? blue : red);
  }
  const out = await render(im.input(stream(base)).draw(stream(overlay), { left: -1, top: 0 }));
  assert.deepEqual(pixel(out), [0, 255, 0, 255]);
});

test("Porter-Duff operators affect only the overlay rectangle", async () => {
  const base = solid(3, 1, [255, 0, 0, 128]);
  const overlay = solid(1, 1, [0, 0, 255, 128]);
  const cases = {
    over: [85, 0, 170, 192],
    in: [0, 0, 255, 64],
    atop: [127, 0, 128, 128],
    out: [0, 0, 255, 64],
    xor: [128, 0, 128, 127],
    lighter: [128, 0, 128, 255],
  };
  for (const composite of ["over", "in", "atop", "out", "xor", "lighter"] as const) {
    const expected = cases[composite];
    const out = await render(im.input(stream(base)).draw(stream(overlay), { composite }));
    assert.deepEqual(pixel(out), pixel(base));
    assert.deepEqual(pixel(out, 1), expected, composite);
  }
});

test("invalid dimensions, edges, colors and conflicting draw positions are rejected", async () => {
  const base = solid(4, 4);
  for (const opts of [
    { dpr: 0 },
    { dpr: 3 },
    { gamma: -1 },
    { border: { width: -1 } },
    { border: { color: "unknown" } },
    { trim: { left: "101p" } },
    { trim: { top: 4 } },
    { trim: { width: 2, right: 2 } },
    { trim: { mode: "color", tolerance: 256 } },
  ] as const)
    await expect(apply(base, opts)).rejects.toBeInstanceOf(TypeError);
  for (const opts of [
    { left: 0, right: 0 },
    { top: 1, bottom: 1 },
    { repeat: 1 },
    { composite: "oops" },
  ] as const)
    // @ts-expect-error Exercise invalid draw options from JavaScript.
    await expect(render(im.input(stream(base)).draw(stream(base), opts))).rejects.toBeInstanceOf(
      TypeError,
    );
});

test("squeeze reduces the long axis first on extreme aspect changes", async () => {
  for (const [width, height] of [
    [1, 16384],
    [16384, 1],
  ] as const) {
    const result = await apply(solid(height, width, blue), { width, height, fit: "squeeze" });
    assert.deepEqual(result, solid(width, height, blue));
  }
});

test("DPR determines JPEG reduction before resampling", async () => {
  const data = Uint8Array.from({ length: 256 * 128 * 4 }, (_, i) =>
    i % 4 === 3 ? 255 : (i * 13 + (i >> 8)) & 255,
  );
  const jpeg = fixture({ width: 256, height: 128, data }, { format: "jpeg" });
  const run = (options: TransformOptions) => render(im.input(byteStream(jpeg)).transform(options));
  assert.deepEqual(await run({ width: 64, dpr: 2 }), await run({ width: 128 }));
});
