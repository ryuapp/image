import { assert, test } from "vite-plus/test";

import { byteStream } from "./bytes.ts";
import { fixture, readPixels } from "./pixels.ts";
import { standalone } from "./standalone.ts";

test("GIF interlace maps odd heights in display order and preserves transparency", () => {
  const { codec, call, p, gifRaster, put } = standalone();
  const dst = 65549;
  const output = new Uint8Array(codec.memory.buffer, dst, 4);
  for (let height = 1; height <= 13; height++) {
    const rows = [];
    for (const [start, step] of [
      [0, 8],
      [4, 8],
      [2, 4],
      [1, 2],
    ] as const)
      for (let row = start; row < height; row += step) rows.push(row);
    put(Uint8Array.from(rows), gifRaster);
    put(
      Uint8Array.from({ length: height * 3 }, (_, i) => i),
      p,
    );
    call("gifPalette", height);
    for (let row = 0; row < height; row++) {
      output.fill(7);
      assert.equal(call("gifLine", 1, height, row, 64, 2, height, dst), 1);
      assert.deepEqual(
        [...output],
        row === 2 ? [7, 7, 7, 7] : [3 * row, 3 * row + 1, 3 * row + 2, 255],
      );
    }
  }
  put(Uint8Array.of(12), gifRaster);
  assert.equal(call("gifLine", 1, 1, 0, 0, -1, 12, dst), 0);
});

test("ICC fragment offsets reject conflicting headers and stay inside the profile budget", () => {
  const { codec, call, p } = standalone();
  const headers = new Uint32Array(codec.memory.buffer, p, 255 * 3);
  const offsets = new Uint32Array(codec.memory.buffer, 36864, 256);
  for (let i = 0; i < 255; i++) headers.set([255 - i, 255, 4], 3 * i);
  assert.equal(call("iccOffsets", 255), 1020);
  assert.equal(offsets[1], 0);
  assert.equal(offsets[255], 1016);
  assert.equal(call("iccOffsets", 256), 0);
  for (const bad of [
    [0, 2],
    [1, 2],
    [2, 3],
    [3, 2],
  ]) {
    headers.set([...bad, 10, 1, 2, 4]);
    assert.equal(call("iccOffsets", 2), 0);
  }
  for (let i = 0; i < 17; i++) headers.set([i + 1, 17, 65519], 3 * i);
  assert.equal(call("iccOffsets", 17), 0);
  headers.set([2, 2, 12, 1, 2, 0]);
  assert.equal(call("iccOffsets", 2), 12);
  assert.equal(offsets[2], 0);
});

test("frame limits and snapshot decisions preserve the next blend or restore operation", () => {
  const { call } = standalone();
  assert.equal(call("frameBudget", 4096, 4096, 2), 1);
  assert.equal(call("frameBudget", 4096, 4096, 3), 0);
  assert.equal(call("frameBudget", 1, 1, 0xffffffff), 0);
  assert.equal(call("framePlan", 8, 8, 7, 8, 0, 0, 8, 8, 0, 0), 0);
  assert.equal(call("framePlan", 8, 8, 8, 8, 0, 0, 8, 8, 0, 0), 1);
  for (const next of [
    [7, 8, 0, 0],
    [8, 8, 1, 0],
    [8, 8, 0, 2],
  ])
    assert.equal(call("framePlan", 8, 8, 8, 8, 0, 0, ...next), 2);
});

test("fit planning preserves live scratch and VP8 carry crosses a full window", () => {
  const { codec, call } = standalone();
  const scratch = new Uint8Array(codec.memory.buffer, 3680, 32);
  scratch.fill(255);
  assert.deepEqual(codec.fitPlan(16, 8, 4, 4, 1, 0, 0.5, 0.5), [8, 4, 4, 4, 4, 0]);
  assert.ok(scratch.every((v) => v === 255));
  assert.equal(call("vpCarry", 32), 1);
  assert.ok(scratch.every((v) => v === 0));
  scratch.set([1, 2, 255]);
  assert.equal(call("vpCarry", 3), 0);
  assert.deepEqual([...scratch.slice(0, 3)], [1, 3, 0]);
});

test("JPEG distinguishes unsupported coding processes, fill and application markers", () => {
  const { call, put } = standalone();
  for (const [status, markers] of [
    [-1, [0xdc]],
    [-2, [0xc3, 0xcb]],
    [-3, [0xc9, 0xca, 0xcc]],
    [-4, [0xde, 0xdf, 0xc5, 0xc6, 0xc7, 0xcd, 0xce, 0xcf]],
    [0, [0xfe, 0xe0, 0xef]],
  ] as const)
    for (const marker of markers)
      assert.equal(call("jpegAction", put(Uint8Array.of(marker))), status);
  assert.throws(() => call("jpegAction", put(Uint8Array.of(0))), WebAssembly.RuntimeError);
  assert.throws(() => call("jpegSof", put(Uint8Array.of(12)), 192), WebAssembly.RuntimeError);
  put(Buffer.alloc(32, 255));
  assert.equal(call("jpegFill", 32), 32);
  assert.equal(call("jpegScale", 24, 36, 0, 0, 1), 0);
  for (const [marker, tag, n, status] of [
    [225, "Exif\0\0", 6, 1],
    [226, "ICC_PROFILE\0", 14, 513],
    [238, "Adobe", 12, 2],
  ] as const) {
    const b = Buffer.alloc(n);
    b.write(tag);
    if (marker === 226) b.set([1, 2], 12);
    if (marker === 238) b[11] = 2;
    put(b);
    assert.equal(call("jpegApp", marker, n), status);
    b[0] = 0;
    put(b);
    assert.equal(call("jpegApp", marker, n), -1);
  }
  assert.equal(call("jpegFill", 1), 0);
});

test("TIFF orientation ignores unrelated tags and invalid values in either byte order", () => {
  const { call, put } = standalone();
  for (const le of [true, false]) {
    const b = Buffer.alloc(34);
    b.write(le ? "II" : "MM");
    const d = new DataView(b.buffer, b.byteOffset);
    d.setUint16(2, 42, le);
    d.setUint32(4, 8, le);
    d.setUint16(8, 2, le);
    d.setUint16(10, 270, le);
    d.setUint16(22, 274, le);
    d.setUint16(24, 3, le);
    d.setUint32(26, 1, le);
    d.setUint16(30, 8, le);
    assert.equal(call("exifOrientation", put(b), 34), 8);
    assert.equal(call("webIfd", put(b), 34), 8);
    assert.equal(call("webIfd", put(Buffer.concat([Buffer.from("Exif\0\0"), b])), 40), 14);
    d.setUint16(30, 9, le);
    assert.equal(call("exifOrientation", put(b), 34), 1);
    d.setUint32(4, 42, le);
    assert.equal(call("exifOrientation", put(b), 34), 1);
    assert.equal(call("webIfd", put(b), 34), 0);
  }
  for (const b of [Buffer.alloc(9), Buffer.from("Exif\0\0short"), Buffer.alloc(16)])
    assert.equal(call("exifOrientation", put(b), b.length), 1);
});

test("WebP record dispatch enforces canvas, alpha, padding and animation order", () => {
  const { call, put } = standalone();
  function action(
    tag: string,
    size: number,
    flags: {
      first?: number;
      nested?: number;
      anim?: number;
      bg?: number;
      image?: number;
      alpha?: number;
      canvas?: number;
    } = {},
  ) {
    const b = Buffer.alloc(12);
    b.write(tag);
    b.writeUInt32LE(size, 4);
    const { first = 1, nested = 0, anim = 0, bg = 0, image = 0, alpha = 0, canvas = 1 } = flags;
    return call("webAction", put(b), 100, first, nested, 0, anim, bg, image, alpha, canvas);
  }
  assert.equal(action("VP8X", 10, { nested: 1 }), 0);
  assert.equal(action("note", 4, { nested: 1 }), 0);
  for (const invalid of [
    () => action("VP8X", 10, { first: 0 }),
    () => action("VP8L", 8, { alpha: 1 }),
    () => action("VP8 ", 20, { anim: 1 }),
    () => action("VP8 ", 10),
    () => action("ALPH", 4, { canvas: 0 }),
    () => action("ANIM", 6, { anim: 1, bg: 1 }),
    () => action("ANMF", 16),
    () => call("webRecord", put(Uint8Array.of(65, 66, 67, 68, 1, 0, 0, 0)), 9),
  ])
    assert.throws(invalid, WebAssembly.RuntimeError);
});

test("APNG validates frame dimensions, offsets, blend and disposal before placement", () => {
  const { p, put, call } = standalone();
  const control = Buffer.alloc(26);
  control.writeUInt32BE(4, 4);
  control.writeUInt32BE(4, 8);
  for (const [index, value] of [
    [7, 0],
    [7, 3],
    [15, 1],
    [11, 0],
    [11, 3],
    [19, 1],
    [24, 3],
    [25, 2],
  ]) {
    const b = Buffer.from(control);
    b[index] = value;
    call("apStart");
    assert.throws(() => call("pngFrame", put(b), 4, 4), WebAssembly.RuntimeError);
  }
  for (const [x, w] of [
    [0, 0],
    [1, 4],
  ])
    assert.throws(
      () => call("place", p, p + 64, 4, 4, x, 0, w, 4, 0, 0, 0),
      WebAssembly.RuntimeError,
    );
  for (const duration of [Math.PI, Math.SQRT2, 1000 / 65536, 1000 / 100001]) {
    call("pngControl", p, 0, 4, 4, duration);
    call("apStart");
    assert.ok(Math.abs(call("pngFrame", p, 4, 4) - duration) < 0.01);
  }
});

test("APNG control chunks reject duplicate headers and out-of-order payloads", () => {
  const { put, call, p } = standalone();
  function record(name: string, n: number, fn = "apRecord", state = 0) {
    const b = Buffer.alloc(8);
    b.writeUInt32BE(n);
    b.write(name, 4);
    return call(fn, put(b), state);
  }
  call("pngStart");
  call("apStart");
  for (const [tag, n] of [
    ["acTL", 7],
    ["IEND", 0],
    ["IDAT", 1],
    ["fcTL", 26],
    ["fdAT", 4],
  ] as const)
    assert.throws(() => record(tag, n), WebAssembly.RuntimeError);
  put(Uint8Array.of(0, 0, 0, 1));
  assert.equal(call("apCount", p), 1);
  assert.equal(record("IDAT", 1), 1);
  assert.throws(() => record("IDAT", 1, "apPayload"), WebAssembly.RuntimeError);
  assert.throws(() => record("fdAT", 3, "apPayload"), WebAssembly.RuntimeError);
  assert.equal(record("tEXt", 0, "apPayload"), 0);
  assert.equal(record("IDAT", 1, "apPayload", 1), 1);
  assert.throws(() => record("IDAT", 1), WebAssembly.RuntimeError);
});

test("WAT rejects a missing overlay without consuming the next step", () => {
  const { call } = standalone();
  const next = (overlay = 0, ready = 0) => call("routeNext", overlay, ready, 0);
  call("routeOpen", 2, 2, 85, 1);
  assert.throws(() => next(1), WebAssembly.RuntimeError);
  assert.equal(next(1, 1), 3);
  assert.equal(next(), 1);
  assert.equal(next(), -3);
  call("routeReset");
  assert.equal(next(1, 1), 3);
  assert.equal(next(), 1);
  assert.equal(next(), -6);
  for (const format of [1, 2, 3, 4, 5, 6]) {
    call("routeOpen", format, 0, 85, 0);
    assert.equal(next(), -3);
    assert.equal(call("routeNext", 0, 0, 1), -5);
  }
  call("routeOpen", 0, 0, 85, 0);
  assert.equal(next(), -1);
});

test("PNG probing isolates records between streams and bounds retained fields", () => {
  const { put, call } = standalone();
  function record(tag: string, n: number) {
    const b = Buffer.alloc(8);
    b.writeUInt32BE(n);
    b.write(tag, 4);
    return call("probeRecord", put(b));
  }
  call("probeStart", 2);
  assert.equal(record("iCCP", 1048577), 0);
  assert.equal(record("iCCP", 1048576), 1);
  assert.equal(record("iCCP", 10), 0);
  assert.equal(record("tRNS", 1), 1);
  assert.equal(record("tRNS", 1), -1);
  call("probeStart", 2);
  assert.equal(record("tRNS", 1), 1);
  assert.equal(record("acTL", 8), 3);
  call("probeStart", 2);
  assert.equal(record("PLTE", 769), -1);
  assert.equal(record("IDAT", 3), 2);
});

test("stream lease rejects stale input, output and cancelled resumes", () => {
  const { call } = standalone();
  const claim = () => call("streamClaim");
  const step = () => call("streamStep");
  assert.throws(step, WebAssembly.RuntimeError);
  claim();
  assert.throws(claim, WebAssembly.RuntimeError);
  call("streamOpen", 1, 64);
  assert.equal(step(), 1);
  assert.throws(step, WebAssembly.RuntimeError);
  assert.throws(() => call("streamAccept"), WebAssembly.RuntimeError);
  assert.throws(() => call("streamSupply", 0, 0), WebAssembly.RuntimeError);
  assert.equal(call("engineState"), 1);
  assert.throws(() => call("streamSupply", 57345, 0), WebAssembly.RuntimeError);
  call("streamClose");
  assert.equal(call("engineState"), 0);
  assert.throws(() => call("streamSupply", 1, 0), WebAssembly.RuntimeError);
  assert.throws(step, WebAssembly.RuntimeError);
});

test("the stream cursor checks each section against the requested job bytes", () => {
  for (const [size, steps, checkpoint] of [
    [63, 0, 0],
    [255, 1, 0],
    [71, 0, 1],
    [263, 1, 1],
  ] as const) {
    const { call, codec } = standalone();
    call("streamClaim");
    const at = call("streamOpen", 1, size);
    new Float64Array(codec.transport.buffer, at, 7).set([0, 85, 0, steps, 0, 0, checkpoint]);
    assert.throws(() => call("streamStep"), WebAssembly.RuntimeError);
    assert.equal(call("streamError"), 2);
    call("streamClose");
  }
});

test("the binary stream pump replays a prepared overlay across animation frames", async () => {
  const { call, codec } = standalone();
  const pixel = { width: 1, height: 1, data: Uint8Array.of(10, 60, 20, 255) };
  const inputs = [
    fixture(pixel, { format: "png" }),
    fixture(
      {
        ...pixel,
        frames: [
          { ...pixel, duration: 100 },
          { ...pixel, data: Uint8Array.of(12, 4, 5, 255), duration: 200 },
        ],
      },
      { format: "png" },
    ),
  ];
  call("streamClaim");
  const at = call("streamOpen", 2, 320);
  const jobs = new Float64Array(codec.transport.buffer, at, 40);
  jobs.set([0, 85, 0, 0, 0, 0, 0]);
  jobs.set([2, 85, 1, 1, 0, 0, 0], 8);
  new DataView(codec.transport.buffer, at + 128).setUint32(0, 1, true);
  jobs.set([NaN, NaN, NaN, NaN, 1], 17);
  const sent = [false, false];
  const chunks = [];
  for (;;) {
    const event = call("streamStep");
    if (event === 3) break;
    assert.throws(() => call("streamClaim"), WebAssembly.RuntimeError);
    if (event === 2) {
      const [ptr, n, resident] = codec.streamSpan();
      chunks.push(
        new Uint8Array((resident ? codec.memory : codec.transport).buffer, ptr, n).slice(),
      );
      assert.throws(() => call("streamStep"), WebAssembly.RuntimeError);
      call("streamAccept");
      continue;
    }
    const index = call("streamIndex");
    const bytes = inputs[index];
    if (sent[index]) call("streamSupply", 0, 1);
    else {
      assert.equal(event, 1);
      new Uint8Array(codec.channel.buffer, 0, bytes.length).set(bytes);
      call("streamSupply", bytes.length, 0);
      sent[index] = true;
    }
  }
  assert.deepEqual(sent, [true, true]);
  call("streamClose");
  const result = await readPixels(byteStream(Buffer.concat(chunks)), { animated: true });
  assert.deepEqual(
    result.frames.map((f) => f.duration),
    [100, 200],
  );
  for (const frame of result.frames) assert.deepEqual(frame.data, pixel.data);
});

test("IO rejects oversized input, overconsumption and overwriting pending output", () => {
  const { call } = standalone();
  call("inputOpen", 0);
  assert.throws(() => call("inputReserve", 65537), WebAssembly.RuntimeError);
  call("inputReserve", 65536);
  call("inputCommit", 65536);
  assert.throws(() => call("inputCommit", 1), WebAssembly.RuntimeError);
  assert.throws(() => call("inputDrop", 65537), WebAssembly.RuntimeError);
  assert.equal(call("inputReady"), 65536);
  assert.equal(call("outHost", 65537), 65536);
  assert.throws(() => call("outHost", 1), WebAssembly.RuntimeError);
  assert.equal(call("outNext"), 1);
  assert.equal(call("outNext"), 0);
});

test("the output cursor yields adjacent chunks until the borrowed span is exhausted", () => {
  const { call, codec } = standalone();
  const size = 65536;
  for (const bytes of [1, size, 2 * size, 19 * size + 7]) {
    let offset = 0;
    for (let n = call("outHost", bytes); n; n = call("outNext")) {
      assert.equal(codec.writePtr.value, offset);
      assert.equal(n, Math.min(bytes - offset, size));
      offset += n;
    }
    assert.equal(offset, bytes);
  }
});

test("reader leases validate format and completion before reuse", () => {
  const { call } = standalone();
  const plan = (format: number, inspect = 0) => call("readerPlan", format, inspect, 0, 0, 1, 0);
  assert.throws(() => plan(1), WebAssembly.RuntimeError);
  assert.equal(call("readerClaim"), 1);
  assert.equal(call("readerClaim"), 0);
  assert.throws(() => plan(4), WebAssembly.RuntimeError);
  plan(1);
  assert.throws(() => call("readerFinish", 6, 0, 1), WebAssembly.RuntimeError);
  assert.deepEqual(call("readerFinish", 5, 1, 1, 8, 9), [2, 8, 9]);
  assert.throws(() => call("readerFinish", 5, 0, 1), WebAssembly.RuntimeError);
  call("readerRelease");
  assert.equal(call("readerClaim"), 1);
  plan(1, 1);
  assert.deepEqual(call("readerFinish", 1, 0, 6, 8, 9), [3, 9, 8]);
  call("readerRelease");
  assert.throws(() => call("readerRelease"), WebAssembly.RuntimeError);
});

test("a truncated decoder record leaves the ring intact", () => {
  const { call } = standalone();
  call("inputOpen", 8);
  assert.throws(() => call("decoderTake", 9, 0), WebAssembly.RuntimeError);
  assert.equal(call("inputReady"), 8);
  assert.throws(() => call("decoderTake", 1, 2), WebAssembly.RuntimeError);
  call("decoderTake", 8, 0);
  assert.equal(call("inputReady"), 0);
});
