import { assert, expect, test } from "vite-plus/test";

import { type TransformOptions, Image } from "../src/js/index.js";
import worker from "../src/js/worker.js";
import { byteStream, type Pixels } from "./bytes.ts";
import { fixture as makeInput, readPixels } from "./pixels.ts";

const im = new Image();
function fixture(width: number, height: number) {
  const data = Uint8Array.from(
    { length: width * height * 4 },
    (_, i) => (i * 43 + (i >> 4) * 73) & 255,
  );
  return { width, height, data };
}
const encode = (raw: Pixels) => makeInput(raw, { format: "png" });
async function apply(raw: Pixels, options: TransformOptions) {
  const pipeline = im.input(byteStream(encode(raw)));
  return readPixels(await pipeline.transform(options).output({ format: "png" }));
}

// Independent reference: enumerate every clamped tap, including repeated
// edge pixels. The production implementation only updates rolling sums.
function box({ width, height, data }: Pixels, radius: number) {
  const out = new Uint8Array(data.length);
  for (let y = 0; y < height; y++) {
    for (let x = 0; x < width; x++) {
      const sum = [0, 0, 0, 0];
      for (let j = -radius; j <= radius; j++) {
        const row = Math.min(height - 1, Math.max(0, y + j)) * width;
        for (let i = -radius; i <= radius; i++) {
          const p = (row + Math.min(width - 1, Math.max(0, x + i))) * 4;
          const a = data[p + 3];
          for (let c = 0; c < 3; c++) sum[c] += data[p + c] * a;
          sum[3] += a;
        }
      }
      const p = (y * width + x) * 4;
      for (let c = 0; c < 3; c++) out[p + c] = Math.round(sum[c] / (sum[3] || 1));
      out[p + 3] = Math.round(sum[3] / (2 * radius + 1) ** 2);
    }
  }
  return { width, height, data: out };
}

test("blur applies two alpha-weighted boxes, smaller first, through radius 250", async () => {
  for (const [w, h, radius] of [
    [1, 1, 250],
    [1, 9, 19],
    [8, 1, 100],
    [7, 5, 250],
    [9, 7, 249],
    [27, 17, 10],
    [15, 11, 7],
    [10, 7, 3],
    [3, 4, 2],
    [2, 2, 1],
    [1, 2, 0],
  ] as const) {
    const raw = fixture(w, h);
    const first = radius > 1 ? box(raw, Math.floor(radius / 2)) : raw;
    const expected = radius ? box(first, Math.ceil(radius / 2)) : raw;
    assert.deepEqual(await apply(raw, { blur: radius }), expected);
  }
});

test("wide blur rounds weighted channels without losing the half-step to f32", async () => {
  const raw = fixture(2, 1);
  raw.data.set([98, 8, 73, 18, 190, 103, 243, 225]);
  const expected = box(box(raw, 125), 125);
  assert.equal(expected.data[2], 231);
  assert.deepEqual(await apply(raw, { blur: 250 }), expected);
});

test("wide blur preserves opaque white, very low alpha and uniform color", async () => {
  for (const pixel of [
    [255, 255, 255, 255],
    [255, 17, 39, 1],
    [100, 200, 50, 99],
  ] as const) {
    const raw = fixture(180, 182);
    for (let i = 0; i < raw.data.length; i += 4) raw.data.set(pixel, i);
    assert.deepEqual(await apply(raw, { blur: 250 }), raw);
  }
});

test("numeric sharpen applies a 3x3 box mask to RGB and retains alpha", async () => {
  const raw = fixture(13, 9);
  const smooth = box(raw, 1);
  const expected = raw.data.map((v, i) =>
    i % 4 === 3 ? v : Math.min(255, Math.max(0, Math.round(v + (v - smooth.data[i]) * 0.5))),
  );
  for (const sharpen of [0.5, { mode: "box", amount: 0.5 }, { amount: 0.5 }] as const)
    assert.deepEqual((await apply(raw, { sharpen })).data, expected);
});

test("Gaussian sharpening respects threshold, amount and Worker syntax", async () => {
  const raw = fixture(19, 11);
  const sharpen = { mode: "gaussian" as const, amount: 2, sigma: 1.5 };
  const full = await apply(raw, { sharpen });
  const strong = await apply(raw, { sharpen: { ...sharpen, threshold: 80 } });
  assert.notDeepEqual(full.data, strong.data);
  assert.notDeepEqual(raw.data, strong.data);
  assert.deepEqual(await apply(raw, { sharpen: { ...sharpen, threshold: 255 } }), raw);
  assert.deepEqual(await apply(raw, { sharpen: { ...sharpen, amount: 0 } }), raw);
  const response = await worker.fetch(
    new Request("https://test/png?sharpen=(mode=gaussian,amount=2,sigma=1.5,threshold=80)", {
      method: "POST",
      body: encode(raw),
    }),
  );
  assert.strictEqual(response.status, 200);
  assert.ok(response.body);
  assert.deepEqual(await readPixels(response.body), strong);
  const max = await apply(raw, { sharpen: { mode: "gaussian", sigma: 5, amount: 10 } });
  assert.ok(max.data.every((v, i) => i % 4 !== 3 || v === raw.data[i]));
});

test("rejects invalid radii, modes, strengths, sigmas and thresholds", async () => {
  const raw = fixture(2, 3);
  for (const blur of [-1, 0.25, 251, NaN] as const)
    await expect(apply(raw, { blur })).rejects.toBeInstanceOf(TypeError);
  const gaussian = { mode: "gaussian", amount: 1, sigma: 1 };
  for (const sharpen of [
    -1,
    11,
    NaN,
    {},
    null,
    { mode: "other", amount: 1 },
    { mode: "box", amount: 3, sigma: 1 },
    { mode: "gaussian", amount: 1 },
    { ...gaussian, sigma: 0 },
    { ...gaussian, sigma: 5.1 },
    { ...gaussian, threshold: -1 },
    { ...gaussian, threshold: 2.5 },
    { ...gaussian, threshold: 256 },
  ] as const)
    // @ts-expect-error Exercise invalid sharpening options from JavaScript.
    await expect(apply(raw, { sharpen })).rejects.toBeInstanceOf(TypeError);
});
