import { assert, test } from "vite-plus/test";

import { scanJpeg } from "./pixels.ts";
import { standalone } from "./standalone.ts";

const soi = Buffer.of(255, 216),
  eoi = Buffer.of(255, 217);
function segment(id: number, data: Uint8Array = Buffer.alloc(0)) {
  const size = data.length + 2;
  return Buffer.concat([Buffer.of(255, id, size >> 8, size & 255), data]);
}
// Each table has one 1-bit code: zero DC change or AC end of block.
const table = Buffer.alloc(17);
table[0] = 1;
const huffman = segment(196, Buffer.concat([Buffer.of(0), table, Buffer.of(16), table]));
const quant = segment(219, Buffer.concat([Buffer.of(0), Buffer.alloc(64, 1)]));
function frame(sampling: number[], precision = 8) {
  return segment(
    precision === 8 ? 192 : 193,
    Buffer.from([
      precision,
      0,
      8,
      0,
      8,
      sampling.length,
      ...sampling.flatMap((s, i) => [i + 1, s, 0]),
    ]),
  );
}
function scan(n: number) {
  return segment(
    218,
    Buffer.from([n, ...Array.from({ length: n }, (_, i) => [i + 1, 0]).flat(), 0, 63, 0]),
  );
}
function adobe(transform: number) {
  const data = Buffer.alloc(12);
  data.write("Adobe");
  data[11] = transform;
  return segment(238, data);
}
function neutral(sampling: number[], ...metadata: Buffer[]) {
  const count = sampling.reduce((n, x) => n + (x >> 4) * (x & 15), 0);
  return Buffer.concat([
    soi,
    ...metadata,
    quant,
    huffman,
    frame(sampling),
    scan(sampling.length),
    Buffer.alloc(Math.ceil(count / 4)),
    eoi,
  ]);
}
test("JPEG preserves symbol offsets across the ten-bit lookup boundary", () => {
  const { convert, codec, p } = standalone();
  assert.equal(convert(neutral([17])), 256);
  const reference = new Uint8Array(codec.memory.buffer, p, 256).slice();
  for (const bits of [3, 9, 10, 11, 16]) {
    // One shorter code, then two codes of length bits. The last one
    // (canonical code 3) denotes zero DC change, followed by a 1-bit EOB.
    const counts = Buffer.alloc(16);
    counts[bits - 2] = 1;
    counts[bits - 1] = 2;
    const dht = segment(196, Buffer.concat([Buffer.of(0), counts, Buffer.of(1, 2, 0, 16), table]));
    const padding = (7 - (bits % 8)) % 8;
    const code = (6 << padding) | ((1 << padding) - 1);
    const entropy = Buffer.alloc(Math.ceil((bits + 1) / 8));
    entropy.writeUIntBE(code, 0, entropy.length);
    const file = Buffer.concat([soi, quant, dht, frame([17]), scan(1), entropy, eoi]);
    assert.equal(convert(file), 256);
    assert.deepEqual(new Uint8Array(codec.memory.buffer, p, 256), reference);
  }
});

test("JPEG decodes neutral four-channel frames with and without Adobe transforms", () => {
  const { convert, p, codec } = standalone();
  for (const tags of [[], [adobe(0)], [adobe(2)]]) {
    assert.equal(convert(neutral([17, 17, 17, 17], ...tags)), 256);
    const rgba = new Uint8Array(codec.memory.buffer, p, 256);
    assert.ok(rgba.every((x, i) => (i % 4 === 3 ? x === 255 : Math.abs(x - 64) <= 1)));
  }
});
test("JPEG addresses all four quantizers independently in one DQT segment", () => {
  const { convert, codec, p } = standalone();
  const dc = Buffer.from(table);
  dc[16] = 4;
  const dht = segment(196, Buffer.concat([Buffer.of(0), dc, Buffer.of(16), table]));
  const values = [3, 17, 29, 51];
  const tables = values.map((value, id) => {
    const wide = id % 2 === 1;
    const data = Buffer.alloc(wide ? 129 : 65);
    data[0] = (wide ? 16 : 0) | id;
    for (let k = 0; k < 64; k++) {
      if (wide) data.writeUInt16BE(value + k * 5, 1 + k * 2);
      else data[1 + k] = value + k;
    }
    return data;
  });
  const dqt = segment(219, Buffer.concat(tables));
  for (const [id, value] of values.entries()) {
    const sof = segment(193, Buffer.of(8, 0, 8, 0, 8, 1, 1, 17, id));
    // DC difference +8, then EOB. Each pixel is shifted by the selected DC step.
    const file = Buffer.concat([soi, dqt, dht, sof, scan(1), Buffer.of(0x43), eoi]);
    assert.equal(convert(file), 256);
    const rgba = new Uint8Array(codec.memory.buffer, p, 256);
    assert.ok(rgba.every((x, i) => x === (i % 4 === 3 ? 255 : 128 + value)));
  }
});

test("JPEG supports asymmetric chroma sampling and extended precision IDCT", () => {
  const { convert, call } = standalone();
  for (const sampling of [
    [33, 17, 33],
    [49, 33, 33],
    [49, 17, 17],
  ]) {
    assert.equal(convert(neutral(sampling)), 256);
  }
  const wide = Buffer.alloc(129);
  wide[0] = 16;
  for (let i = 2; i < 129; i += 2) wide[i] = 1;
  const bytes = Buffer.concat([
    soi,
    segment(219, wide),
    huffman,
    frame([17], 12),
    scan(1),
    Buffer.of(63),
    eoi,
  ]);
  assert.equal(convert(bytes), 256);
  assert.doesNotThrow(() => call("jpegPixels", 1, -1));
});

test("JPEG skips fill, restart interval, unknown APP payloads and incomplete ICC sets", () => {
  const { convert, codec, p } = standalone();
  const file = scanJpeg(8, 8, false);
  const icc = (seq: number) =>
    segment(226, Buffer.concat([Buffer.from("ICC_PROFILE\0"), Buffer.of(seq, 2, 42)]));
  for (const extra of [
    [icc(1)],
    [icc(1), icc(1)],
    [segment(226, Buffer.alloc(16)), segment(225, Buffer.alloc(9)), segment(238, Buffer.alloc(12))],
  ]) {
    assert.equal(
      convert(
        Buffer.concat([
          soi,
          Buffer.of(255),
          segment(221, Buffer.of(0, 1)),
          ...extra,
          file.subarray(2),
        ]),
      ),
      256,
    );
    const result = new Uint8Array(codec.memory.buffer, p, 256).slice();
    assert.equal(convert(file), 256);
    assert.deepEqual(result, new Uint8Array(codec.memory.buffer, p, 256));
  }
});
test("JPEG rejects incomplete markers, malformed tables and inconsistent frame declarations", () => {
  const { convert } = standalone();
  assert.equal(convert(Buffer.concat([soi, segment(195, Buffer.alloc(2)), eoi])), -415);
  const invalid = [
    segment(224, Buffer.alloc(2)),
    Buffer.concat([segment(224, Buffer.alloc(2)), Buffer.of(1)]),
    Buffer.concat([segment(224, Buffer.alloc(2)), Buffer.of(255, 219)]),
    Buffer.concat([eoi, Buffer.alloc(4)]),
    segment(221, Buffer.of(0)),
    segment(196),
    segment(219),
    segment(219, Buffer.of(0, 1)),
    segment(196, Buffer.alloc(2)),
    segment(196, Buffer.alloc(17)),
    segment(192, Buffer.of(8, 0, 1, 0, 1)),
    segment(192, Buffer.of(8, 0, 1, 0, 1, 1)),
    segment(192, Buffer.of(10, 0, 1, 0, 1, 1, 1, 17, 0)),
    segment(192, Buffer.of(8, 0, 1, 0, 0, 1, 1, 17, 0)),
    segment(192, Buffer.of(8, 0, 1, 0, 1, 3, 1, 17, 0, 1, 17, 0, 2, 17, 0)),
    frame([17]),
  ];
  for (const [i, b] of invalid.entries()) {
    const data = Buffer.concat([soi, b, ...(i < 4 ? [] : [eoi])]);
    assert.throws(() => convert(data), WebAssembly.RuntimeError);
  }
});

test("JPEG requires scan tables, legal approximation, unique levels and bounded MCU size", () => {
  const { convert, call } = standalone();
  call("jpegStart");
  assert.throws(() => call("jpegPixels", 0, 0), WebAssembly.RuntimeError);
  for (const parts of [
    [segment(219, Buffer.alloc(65)), huffman, frame([17]), scan(1)],
    [quant, frame([17]), scan(1)],
    [quant, segment(196, Buffer.concat([Buffer.of(0), table])), frame([17]), scan(1)],
    [huffman, frame([17]), scan(1)],
    [quant, huffman, frame([34, 34, 34]), scan(3)],
  ])
    assert.throws(
      () => convert(Buffer.concat([soi, ...parts, Buffer.of(0), eoi])),
      WebAssembly.RuntimeError,
    );
  const progressive = scanJpeg(8, 8);
  const sos = Buffer.of(255, 218);
  for (const [start, end, approx] of [
    [0, 1, 0],
    [0, 0, 14],
    [0, 0, 0],
  ]) {
    const b = Buffer.from(progressive);
    const offset = (approx || end ? b.indexOf(sos) : b.lastIndexOf(sos)) + 7;
    b.set([start, end, approx], offset);
    assert.throws(() => convert(b), WebAssembly.RuntimeError);
  }
});
test("JPEG entropy reader distinguishes escapes, restarts, fill and split markers", () => {
  const { call, put } = standalone();
  for (const [bytes, expected] of [
    [[4, 255, 0, 8, 255, 217], 4],
    [[255, 255, 208, 9, 255, 218], 4],
    [[8, 255], ~1],
  ] as const) {
    put(Uint8Array.from(bytes));
    assert.equal(call("jpegEntropy", bytes.length), expected);
  }
});
