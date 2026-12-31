import { assert, test } from "vite-plus/test";

import { standalone } from "./standalone.ts";

function profile(space: string, tag: string, body: Buffer, pcs = "XYZ ") {
  const b = Buffer.alloc(144 + body.length);
  b.writeUInt32BE(b.length);
  b.write(space, 16);
  b.write(pcs, 20);
  b.write("acsp", 36);
  b.writeUInt32BE(1, 128);
  b.write(tag, 132);
  b.writeUInt32BE(144, 136);
  b.writeUInt32BE(body.length, 140);
  b.set(body, 144);
  return b;
}
function curve(kind: number) {
  const b = Buffer.alloc(40);
  if (kind < 0) {
    b.write("curv");
    const count = -kind;
    b.writeUInt32BE(count, 8);
    if (count === 1) b.writeUInt16BE(256, 12);
    else
      for (let i = 0; i < count; i++)
        b.writeUInt16BE(Math.round((65535 * i) / (count - 1)), 12 + 2 * i);
  } else {
    b.write("para");
    b.writeUInt16BE(kind, 8);
    // Identity on both sides of the threshold.
    for (const [i, x] of [1, 1, 0, kind >= 3 ? 1 : 0, 0.5, 0, 0].entries())
      b.writeInt32BE(x * 65536, 12 + 4 * i);
  }
  return b;
}
function colors(samples = Buffer.from([0, 0, 0, 33, 128, 128, 128, 100, 255, 255, 255, 211])) {
  const { call, p, put, codec } = standalone();
  function apply(data: Buffer, cmyk = false) {
    put(samples);
    return call("iccProfile", put(data, p + 256), data.length, samples.length, Number(cmyk));
  }
  return { apply, pixels: new Uint8Array(codec.memory.buffer, p, samples.length) };
}
test("ICC sampled and parametric gray curves agree at endpoints and midtones", () => {
  const { apply, pixels } = colors();
  for (const kind of [-1, -2, -3, 0, 1, 2, 3, 4]) {
    assert.equal(apply(profile("GRAY", "kTRC", curve(kind))), 1);
    assert.deepEqual([...pixels], [0, 0, 0, 33, 188, 188, 188, 100, 255, 255, 255, 211]);
  }
});
test("ICC validates directory size, color space, tags and transfer curve ranges", () => {
  const { apply } = colors();
  const gray = () => profile("GRAY", "kTRC", curve(1));
  for (const [at, value] of [
    [0, 100],
    [36, 0],
    [128, 513],
    [136, 32],
    [144, 0],
    [156, 0x80000000],
  ]) {
    const b = gray();
    b.writeUInt32BE(value, at);
    assert.equal(apply(b), 0);
  }
  const long = curve(-1);
  long.writeUInt32BE(524289, 8);
  const offset = curve(2);
  offset.writeUInt32BE(65536, 24);
  for (const b of [
    Buffer.alloc(131),
    profile("GRAY", "kTRC", long),
    profile("GRAY", "kTRC", offset),
    profile("GRAY", "kTRC", curve(5)),
    profile("GRAY", "kTRC", curve(0).subarray(0, 8)),
    profile("GRAY", "A2B0", curve(0)),
    profile("RGB ", "rTRC", curve(0)),
    profile("RGB ", "D2B0", curve(0)),
    profile("CMYK", "kTRC", curve(0)),
  ])
    assert.equal(apply(b), 0);
});

function lut(step: number, channels: number, axis = 0) {
  const header = Buffer.alloc(step === 1 ? 48 : 52);
  header.write("mft" + step);
  header.set([channels, 3, 2], 8);
  if (step === 2) header.set([0, 2, 0, 2], 48);
  const table =
    step === 1
      ? Buffer.from(Array.from({ length: 256 }, (_, i) => i))
      : Buffer.from([0, 0, 255, 255]);
  const grid = Buffer.alloc((1 << channels) * 3 * step);
  // Vary Lab lightness along one input axis and keep chroma neutral.
  for (let i = 0; i < 1 << channels; i++)
    for (let j = 0; j < 3; j++) {
      const x = j ? 128 : ((i >> (channels - 1 - axis)) & 1) * 255;
      grid.fill(x, (3 * i + j) * step, (3 * i + j + 1) * step);
    }
  return Buffer.concat([header, ...Array<Buffer>(channels).fill(table), grid, table, table, table]);
}
test("ICC LUT8 and LUT16 accept RGB and CMYK grids with Lab PCS", () => {
  const { apply, pixels } = colors();
  for (const step of [1, 2])
    for (const channels of [3, 4]) {
      const cmyk = channels === 4;
      assert.equal(
        apply(profile(cmyk ? "CMYK" : "RGB ", "A2B0", lut(step, channels), "Lab "), cmyk),
        1,
      );
      assert.ok(pixels[0] < 8 && pixels[8] > 240, JSON.stringify([step, channels, ...pixels]));
      assert.equal(pixels[3], cmyk ? 255 : 33);
    }
});
test("ICC interpolation gives the same ramp on the red, blue and black axes", () => {
  const ramp = [0, 37, 128, 219, 255];
  const red = colors(Buffer.from(ramp.flatMap((v) => [v, 0, 0, 255])));
  const blue = colors(Buffer.from(ramp.flatMap((v) => [57, 183, v, 255])));
  const black = colors(Buffer.from(ramp.flatMap((v) => [57, 183, 92, v])));
  for (const step of [1, 2]) {
    assert.equal(red.apply(profile("RGB ", "A2B0", lut(step, 3), "Lab ")), 1);
    assert.equal(blue.apply(profile("RGB ", "A2B0", lut(step, 3, 2), "Lab ")), 1);
    assert.equal(black.apply(profile("CMYK", "A2B0", lut(step, 4, 3), "Lab "), true), 1);
    assert.deepEqual([...blue.pixels], [...red.pixels]);
    assert.deepEqual([...black.pixels], [...red.pixels]);
  }
});

function mab() {
  const b = Buffer.alloc(132);
  b.write("mAB ");
  b.set([3, 3], 8);
  b.writeUInt32BE(32, 12);
  for (const pos of [32, 44, 56]) b.write("curv", pos);
  return b;
}
test("ICC validates optional multi-stage LUT sections and truncated color tables", () => {
  const { apply, pixels } = colors();
  const rgb = (b: Buffer) => apply(profile("RGB ", "A2B0", b));
  assert.equal(rgb(mab()), 1);
  assert.equal(pixels[3], 33);
  for (const [at, value] of [
    [16, 68],
    [12, 120],
    [16, 104],
    [24, 116],
  ]) {
    const b = mab();
    b.writeUInt32BE(value, at);
    if (at === 16 && value === 104) b.writeUInt32BE(32, 20);
    if (at === 24) b.writeUInt32BE(32, 28);
    assert.equal(rgb(b), 0);
  }
  const bad = mab();
  bad.writeUInt32BE(68, 24);
  bad.writeUInt32BE(32, 28);
  bad.set([2, 2, 2], 68);
  bad[84] = 3;
  assert.equal(rgb(bad), 0);
  const four = mab();
  four[8] = 4;
  assert.equal(apply(profile("CMYK", "A2B0", four), true), 0);
  const good = lut(2, 3);
  for (const [at, v] of [
    [0, 0],
    [8, 1],
    [10, 1],
    [10, 64],
    [49, 1],
  ]) {
    const b = Buffer.from(good);
    b[at] = v;
    assert.equal(rgb(b), 0);
  }
  for (const b of [good.subarray(0, 50), good.subarray(0, -2)]) assert.equal(rgb(b), 0);
});

test("CMYK fallback combines ink coverage and black without changing pixel order", () => {
  const { call, put, p, codec } = standalone();
  put(Uint8Array.of(0, 255, 255, 0, 0, 0, 0, 128, 0, 0, 0, 255));
  call("cmyk", 12);
  assert.deepEqual(
    [...new Uint8Array(codec.memory.buffer, p, 12)],
    [255, 0, 0, 255, 127, 127, 127, 255, 0, 0, 0, 255],
  );
});
