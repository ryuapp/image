import { crc32, deflateSync } from "node:zlib";

import { assert, test } from "vite-plus/test";

import { standalone } from "./standalone.ts";

function words(...values: number[]) {
  const b = Buffer.alloc(values.length * 4);
  for (const [i, v] of values.entries()) b.writeUInt32BE(v, i * 4);
  return b;
}
function chunk(name: string, data: Uint8Array = Buffer.alloc(0)) {
  const body = Buffer.concat([Buffer.from(name), data]);
  return Buffer.concat([words(data.length), body, words(crc32(body))]);
}
const signature = Buffer.from("89504e470d0a1a0a", "hex");
function header(type = 2, depth = 8, w = 1, h = 1, compression = 0, interlace = 0) {
  return Buffer.concat([
    signature,
    chunk(
      "IHDR",
      Buffer.concat([words(w, h), Buffer.from([depth, type, compression, 0, interlace])]),
    ),
  ]);
}
const end = chunk("IEND");
function image(head: Buffer, raw: number[], ...chunks: Buffer[]) {
  return Buffer.concat([head, ...chunks, chunk("IDAT", deflateSync(Buffer.from(raw))), end]);
}
const srgb = [31270, 32900, 64000, 33000, 30000, 60000, 15000, 6000];
test("PNG checks color parameters and maps linear and video transfer functions", () => {
  const { call, put, p, codec } = standalone();
  function color(primaries: number, transfer: number, matrix = 0, range = 1) {
    return call("pngColor", put(Uint8Array.of(primaries, transfer, matrix, range)), 0, 0, 0, 0);
  }
  assert.equal(color(1, 8), 0);
  const half = new DataView(codec.memory.buffer).getFloat32(4096 + 128 * 16, true);
  assert.ok(Math.abs(half - 128 / 255) < 1e-6);
  assert.equal(color(12, 1), 0);
  assert.equal(color(9, 13), 0);
  for (const value of [color(2, 13), color(1, 0), color(1, 13, 1, 0), color(1, 13, 0, 2)])
    assert.equal(value, -1);
  const chroma = (x: number, y: number) =>
    call("pngColor", 0, 0, put(words(x, y, ...srgb.slice(2))), 0, 0);
  for (const [x, y] of [
    [31270, 32900],
    [10000, 45000],
    [70000, 20000],
    [64000, 33000],
    [30000, 60000],
    [15000, 6000],
  ])
    assert.equal(chroma(x, y), 0);
  assert.equal(call("pngColor", 0, put(words(0)), 0, 0, 0), 0);
  for (const n of [0, 1000000]) {
    put(words(0, 0, 0, 0, n), p + 16);
    assert.ok(call("pngColor", put(Uint8Array.of(9, 16, 0, 1)), 0, 0, 0, p + 16) > 1);
  }
});
test("PNG literal pairs retain both halves of the lookup table across rows", () => {
  const { convert, codec, p } = standalone();
  const width = 192;
  const height = 96;
  const pixels = Buffer.alloc(width * height * 4);
  const rows = Buffer.alloc(pixels.length + height);
  for (let y = 0; y < height; y++) {
    for (let x = 0; x < width; x++) {
      const i = (y * width + x) * 4;
      pixels[i] = x * 5 + y;
      pixels[i + 1] = y * 4;
      pixels[i + 2] = (x ^ y) * 3;
      pixels[i + 3] = 255;
    }
    const start = y * width * 4;
    rows.set(pixels.subarray(start, start + width * 4), start + y + 1);
  }
  assert.equal(convert(image(header(6, 8, width, height), [...rows])), pixels.length);
  assert.deepEqual(Buffer.from(codec.memory.buffer, p, pixels.length), pixels);
});

test("standalone PNG applies gAMA, cHRM, sRGB precedence and HDR metadata", () => {
  const { convert, p, codec } = standalone();
  const gamma = chunk("gAMA", words(100000)),
    chrm = chunk("cHRM", words(...srgb));
  for (const useSrgb of [false, true]) {
    const data = image(
      header(),
      [0, 128, 128, 128],
      gamma,
      chrm,
      ...(useSrgb ? [chunk("sRGB", Buffer.of(0))] : []),
    );
    assert.equal(convert(data), 4);
    assert.equal(new Uint8Array(codec.memory.buffer)[p], useSrgb ? 128 : 188);
  }
  const hdr = image(
    header(2, 16),
    [0, 0, 0, 0, 0, 0, 0],
    chunk("cICP", Buffer.of(9, 16, 0, 1)),
    chunk("mDCV", words(0, 0, 0, 0, 10000000, 0)),
    chunk("cLLI", words(10000000, 0)),
    chunk("eXIf", Buffer.alloc(10)),
  );
  assert.equal(convert(hdr), 4);
  assert.deepEqual([...new Uint8Array(codec.memory.buffer, p, 4)], [0, 0, 0, 255]);
});

test("PNG profile names, compression methods and checksum fallback", () => {
  const { call, put, convert, p, codec } = standalone();
  for (const b of [
    Buffer.alloc(5),
    Buffer.alloc(9),
    Buffer.alloc(100, 65),
    Buffer.from("name\0\x01payload"),
  ])
    assert.equal(call("profileStart", put(b), b.length), 0);
  const stream = deflateSync(Buffer.alloc(256));
  stream[stream.length - 1] ^= 1;
  const tag = (b: Buffer) => chunk("iCCP", Buffer.concat([Buffer.from("p\0\0"), b]));
  for (const meta of [chunk("iCCP"), tag(stream), tag(deflateSync(Buffer.alloc(1048577)))]) {
    assert.equal(convert(image(header(), [0, 20, 40, 60], meta, tag(stream))), 4);
    assert.deepEqual([...new Uint8Array(codec.memory.buffer, p, 4)], [20, 40, 60, 255]);
  }
});
test("indexed, gray and RGB transparency preserve the exact transparent sample", () => {
  const { convert, p, codec } = standalone();
  const palette = chunk("PLTE", Buffer.of(10, 20, 30, 20, 30, 40));
  for (const [type, data, key, expected] of [
    [0, [0, 10], [0, 10], [10, 10, 10, 0]],
    [2, [0, 10, 20, 30], [0, 10, 0, 20, 0, 30], [10, 20, 30, 0]],
    [3, [0, 1], [0, 123], [20, 30, 40, 123]],
  ] as const) {
    const input = image(
      header(type),
      [...data],
      ...(type === 3 ? [palette] : []),
      chunk("tRNS", Buffer.from(key)),
    );
    assert.equal(convert(input), 4);
    assert.deepEqual([...new Uint8Array(codec.memory.buffer, p, 4)], [...expected]);
  }
  assert.equal(convert(image(header(2, 8, 1, 1, 0, 1), [0, 11, 22, 33])), 4);
});
test("PNG header and chunk validators enforce type, order, bounds and CRC", () => {
  const { call, put, convert } = standalone();
  for (const [t, d] of [
    [7, 8],
    [1, 8],
    [0, 3],
    [2, 4],
  ])
    assert.equal(call("pngShape", t, d), 0);
  for (const bad of [header(2, 8, 1, 1, 1), header(2, 8, 1, 1, 0, 2), header(3, 16)])
    assert.equal(convert(bad), -400);
  assert.equal(convert(header(2, 8, 16385, 1)), -413);
  const rgb = header();
  const broken = chunk("tEXt");
  broken[8] ^= 1;
  const z = deflateSync(Buffer.of(0, 10, 20, 30));
  z[z.length - 1] ^= 1;
  for (const part of [
    broken,
    chunk("IDAT", z),
    chunk("IDAT", Buffer.of(1)),
    Buffer.concat([words(1000), Buffer.alloc(8)]),
  ])
    assert.equal(convert(Buffer.concat([rgb, part, end])), -400);
  const record = (name: string, n: number) => call("pngRecord", put(chunk(name, Buffer.alloc(n))));
  for (const [type, tag, n] of [
    [3, "PLTE", 9],
    [3, "PLTE", 4],
    [3, "tRNS", 1],
    [2, "tRNS", 3],
    [2, "tRNS", 0],
    [2, "IEND", 0],
    [2, "ABCD", 1],
  ] as const) {
    assert.equal(call("pngHeader", put(header(type, type === 3 ? 1 : 8))), 0);
    assert.throws(() => record(tag, n), WebAssembly.RuntimeError);
  }
  call("pngHeader", put(header(3)));
  assert.equal(record("PLTE", 3), 3);
  assert.throws(() => record("PLTE", 3), WebAssembly.RuntimeError);
  assert.throws(
    () => convert(image(header(3), [0, 1], chunk("PLTE", Buffer.alloc(3)))),
    WebAssembly.RuntimeError,
  );
  assert.throws(() => convert(image(rgb, [5, 0, 0, 0])), WebAssembly.RuntimeError);
});
test("PNG expands overlapping rows backwards without growing the prepared frame", () => {
  const { codec, put, p } = standalone();
  const stride = 16384 * 4;
  const rows = 5;
  const pixels = Uint8Array.from({ length: stride * rows }, (_, i) => (i * 37) ^ (i >>> 15));
  put(pixels);
  const capacity = codec.memory.buffer.byteLength;
  const start = codec.pngFilter(stride, rows, 4, 0);
  assert.ok(start > p && start < p + pixels.length);
  assert.equal(codec.memory.buffer.byteLength, capacity);
  for (let i = 0; i < rows; i++) {
    const record = new Uint8Array(codec.memory.buffer, start + i * (stride + 1), stride + 1);
    assert.equal(record[0], 0);
    assert.deepEqual(record.subarray(1), pixels.subarray(i * stride, (i + 1) * stride));
  }
});
test("PNG filters roundtrip aligned and partial SIMD rows including first-row predictors", () => {
  const { p, put, codec } = standalone();
  for (const width of [4, 5, 28, 29, 30, 53])
    for (const filter of [-1, 0, 1, 2, 3, 4]) {
      const n = width * 4;
      const pixels = Uint8Array.from({ length: 2 * n }, (_, i) => i * 73);
      put(pixels);
      const pos =
        filter === -1 ? codec.pngFilter(width, 2, 0, 0) : codec.pngFilter(n, 2, 4, filter);
      for (const y of [0, 1]) {
        const row = pos + 1 + y * (n + 1);
        codec.pngRow(row, y ? pos + 1 : 0, n, 4, p + y * n, width, 4, 6, 8, 4, 0, -1, -1, -1);
      }
      assert.deepEqual(new Uint8Array(codec.memory.buffer, p, n * 2), pixels);
    }
});
test("PNG SIMD conversion rounds every 16-bit sample including alpha", () => {
  const { p, put, codec } = standalone();
  const row = Buffer.alloc(1 + 2 * 65536);
  const expected = new Uint8Array(65536);
  for (let i = 0; i < expected.length; i++) {
    row.writeUInt16BE(i, 1 + 2 * i);
    expected[i] = Math.round(i / 257);
  }
  put(row);
  const dst = p + row.length;
  codec.pngRow(p + 1, 0, row.length - 1, 8, dst, 16384, 4, 6, 16, 4, 0, -1, -1, -1);
  assert.deepEqual(new Uint8Array(codec.memory.buffer, dst, expected.length), expected);
});
test("PNG gray and RGB expansion matches scalar rows at SIMD boundaries", () => {
  const { p, put, codec } = standalone();
  // prepare reserves an extra 64 bytes. Align the reservation with the last page.
  const memoryEnd = codec.memory.buffer.byteLength;
  codec.prepare(memoryEnd - p - 64);
  assert.equal(codec.memory.buffer.byteLength, memoryEnd);
  for (const [type, channels] of [
    [0, 1],
    [4, 2],
    [2, 3],
    [6, 4],
  ]) {
    for (const depth of [8, 16]) {
      for (const width of [1, 2, 3, 4, 5, 7, 8, 15, 16, 17, 33]) {
        const stride = channels * (depth / 8);
        const size = width * stride;
        put(Uint8Array.from({ length: size + 1 }, (_, i) => i * 73));
        const dst = p + size + 1;
        codec.pngRow(p + 1, 0, size, stride, dst, width, 4, type, depth, channels, 0, -1, -1, -1);
        const view = new DataView(codec.memory.buffer);
        // An Adam7 pass needs no padding after its final RGBA pixel.
        for (const step of [8, 16, 32]) {
          const ref = memoryEnd - 4 - (width - 1) * step;
          codec.pngRow(
            p + 1,
            0,
            size,
            stride,
            ref,
            width,
            step,
            type,
            depth,
            channels,
            0,
            -1,
            -1,
            -1,
          );
          for (let i = 0; i < width; i++)
            assert.equal(view.getUint32(dst + 4 * i), view.getUint32(ref + step * i));
        }
      }
    }
  }
});
test("standalone conversion validates limits and rounds extreme aspect ratios to one pixel", () => {
  const { codec, convert } = standalone();
  const bytes = header();
  assert.equal(convert(bytes, 0, 0, 0, 101), -400);
  assert.equal(convert(bytes, 16385), -400);
  assert.equal(codec.convert(33554433, 0, 0, 0, 80), -413);
  assert.equal(convert(Buffer.alloc(12)), -415);
  for (const [w, h] of [
    [1, 20],
    [20, 1],
  ]) {
    const img = image(header(0, 8, w, h), Array((w + 1) * h).fill(0));
    assert.equal(convert(img, 1, 1), 4);
  }
});
test("PNG parser enforces IDAT contiguity, transparency and critical chunk rules", () => {
  const { convert } = standalone();
  const idat = chunk("IDAT", deflateSync(Buffer.from([0, 0, 0, 0])));
  const alpha = chunk("tRNS", Buffer.alloc(6));
  for (const chunks of [
    [header(), idat, chunk("tEXt"), idat],
    [header(), idat, chunk("IEND", words(1))],
    [header(), chunk("PLTE", Buffer.alloc(4))],
    [header(), alpha, alpha],
    [header(3), chunk("tRNS", Buffer.alloc(1))],
    [header(6), alpha],
  ]) {
    assert.throws(() => convert(Buffer.concat([...chunks, end])), WebAssembly.RuntimeError);
  }
  for (const name of ["XXXX", "ab1D"])
    assert.throws(
      () => convert(Buffer.concat([header(), chunk(name), idat, end])),
      WebAssembly.RuntimeError,
    );
});
test("palette output preserves tRNS and HDR input accepts the last lookup entry", () => {
  const { convert, codec, call, p, put } = standalone();
  const raw = [0, ...Array.from({ length: 128 }, (_, i) => [1, 2, 3, i % 2 ? 255 : 32]).flat()];
  const n = convert(image(header(6, 8, 128), raw), 0, 0, 1);
  assert.ok(n > 0);
  assert.ok(Buffer.from(codec.memory.buffer, codec.output.value, n).includes("tRNS"));
  call("pngColor", put(Uint8Array.of(1, 8, 0, 1)), 0, 0, 0, 0);
  put(Buffer.alloc(6, 255));
  call("hdrRow", p, p + 8, 1, 6, 0);
  assert.deepEqual([...new Uint8Array(codec.memory.buffer, p + 8, 3)], [255, 255, 255]);
});

test("PNG leaves room for iCCP after large ancillary records", () => {
  const { convert } = standalone();
  const profile = chunk(
    "iCCP",
    Buffer.concat([Buffer.from("p\0\0"), deflateSync(Buffer.alloc(256))]),
  );
  assert.equal(
    convert(image(header(), [0, 20, 40, 60], profile, chunk("tEXt", Buffer.alloc(200000)))),
    4,
  );
});

test.runIf(process.env.LARGE_VERIFY === "1")(
  "PNG rejects a combined IDAT, 16-bit row and canvas allocation beyond the heap",
  () => {
    const { convert } = standalone();
    const data = Buffer.concat([
      header(6, 16, 2048, 2048),
      chunk("IDAT", Buffer.alloc(13 << 20)),
      end,
    ]);
    assert.equal(convert(data), -413);
  },
);
