import { crc32, inflateSync } from "node:zlib";

import { oracleProperty, differs, pass } from "@tanstack/oracles";
import * as fc from "fast-check";
import { assert } from "vite-plus/test";

import { errorKind } from "../src/js/errors.js";
import { Image } from "../src/js/index.js";
import { byteStream, type Bytes, type ByteStream } from "./bytes.ts";
import { createCodec } from "./codec.ts";
import { fixtures, rasterFixtures } from "./fixtures.ts";
import { outputBytes } from "./output.ts";
import { sha256 } from "./sha256.ts";

const corpus = [...fixtures, ...rasterFixtures].map(({ src }) => Buffer.from(src, "base64"));
const gifIndex = corpus.length;
corpus.push(
  Buffer.from("47494638396101000100800000000000ffffff2c00000000010001000002024401003b", "hex"),
);
const formats = ["png", "jpeg", "webp", "gif"] as const;
const byte = fc.integer({ min: 0, max: 255 });
const index = fc.integer({ min: 0, max: corpus.length - 1 });
const edit = fc.record({ at: fc.nat(2047), mask: fc.integer({ min: 1, max: 255 }) });

// Preserve enough structure to reach entropy decoders instead of always
// failing on the file signature, container size or PNG checksum.
type Generated<A> = A extends fc.Arbitrary<infer T> ? T : never;
function mutate({
  sample,
  kind,
  edits,
  bytes,
}: {
  sample: number;
  kind: string;
  edits: Generated<typeof edit>[];
  bytes: number[];
}) {
  const src = corpus[sample];
  const at = edits[0].at % src.length;
  if (kind === "random") return Buffer.from(bytes);
  if (kind === "truncate") return src.subarray(0, at);
  if (kind === "insert")
    return Buffer.concat([src.subarray(0, at), Buffer.from(bytes), src.subarray(at)]);
  const out = Buffer.from(src);
  let start = 0,
    size = src.length;
  if (kind === "payload") {
    if (sample < 2) start = sample === 1 ? 25 : 21;
    else if (sample < 4) start = src.indexOf(Buffer.from([255, 218])) + 2;
    else if (sample === gifIndex) start = 31;
    else start = src.indexOf("IDAT") + 4;
    size = sample === 4 ? src.readUInt32BE(start - 8) : src.length - start;
  }
  for (const e of edits) out[start + (e.at % size)] ^= e.mask;
  if (kind === "payload" && sample === 4)
    out.writeUInt32BE(crc32(out.subarray(start - 4, start + size)), start + size);
  return out;
}

// Independent checks on the returned PNG. Do not ask the decoder
// under test whether its own encoder produced a valid zlib stream.
async function checkPng(data: Bytes, source: Bytes) {
  const b = Buffer.from(data);
  assert.strictEqual(b.subarray(0, 8).toString("hex"), "89504e470d0a1a0a");
  const width = b.readUInt32BE(16),
    height = b.readUInt32BE(20);
  // The streaming writer can exceed the contiguous file API's canvas.
  // No transform was requested. Orientation can swap the two axes.
  assert.ok(width > 0 && height > 0 && width * height <= 100_000_000);
  using probe = new Image();
  const info = await probe.input(byteStream(source)).info();
  assert.ok(
    (width === info.width && height === info.height) ||
      (width === info.height && height === info.width),
    `Unexpected PNG dimensions ${width} × ${height} for ${info.width} × ${info.height}`,
  );
  const depth = b[24],
    type = b[25];
  assert.ok({ 0: [1, 2, 4, 8], 2: [8], 3: [1, 2, 4, 8], 4: [8], 6: [8] }[type]?.includes(depth));
  assert.deepEqual([...b.subarray(26, 29)], [0, 0, 0]);
  const stride = Math.ceil((width * depth * [1, 0, 3, 1, 2, 0, 4][type]) / 8) + 1;
  const chunks = [];
  let pos = 8;
  while (pos < b.length) {
    const end = pos + 8 + b.readUInt32BE(pos);
    assert.ok(end + 4 <= b.length);
    assert.strictEqual(b.readUInt32BE(end), crc32(b.subarray(pos + 4, end)));
    if (b.toString("ascii", pos + 4, pos + 8) === "IDAT") chunks.push(b.subarray(pos + 8, end));
    pos = end + 4;
  }
  assert.strictEqual(b.toString("ascii", b.length - 8, b.length - 4), "IEND");
  const expected = stride * height;
  const raw = inflateSync(Buffer.concat(chunks), { maxOutputLength: expected });
  assert.strictEqual(raw.length, expected);
  for (let i = 0; i < raw.length; i += stride) assert.ok(raw[i] <= 4);
}

const shared = new Image();
const known = await Promise.all(
  corpus.map(async (src) => sha256(await outputBytes(new Image(), byteStream(src)))),
);
oracleProperty({
  id: "decoder-recovery",
  owns: [
    "index.js",
    "decoder.js",
    "png.js",
    "jpeg.js",
    "webp.js",
    "wat/vp8/reader.wat",
    "wat/gif-input.wat",
    "wat/gif.wat",
  ],
  law: {
    statement:
      "Every mutated input yields a bounded PNG or a documented input error. The next valid conversion is unchanged.",
    authority: "README input limits and reuse of an Image instance",
    limits:
      "A mutation can still be a legal image. This checks structure and state isolation, not its visual fidelity.",
  },
  histories: {
    arbitrary: fc.record({
      sample: index,
      next: index,
      kind: fc.constantFrom("payload", "payload", "xor", "insert", "truncate", "random"),
      edits: fc.array(edit, { minLength: 1, maxLength: 6 }),
      bytes: fc.array(byte, { maxLength: 128 }),
    }),
    measured: [
      "success",
      "invalid",
      "limit",
      "unsupported",
      "payload",
      "xor",
      "insert",
      "truncate",
      "random",
    ],
    // Match ten reference variants across the fixed and random seed campaigns.
    runs: Math.max(500, 5 * Number(process.env.DIFFERENTIAL ?? 0)),
    fixedSeeds: [91371],
  },
  model: ({ next }) => known[next],
  async driver(plan, observe) {
    const bad = mutate(plan);
    const original = await sha256(bad);
    const body = fragmented(bad, 1 + (plan.edits[0].at % 127));
    let outcome = "success";
    let output: Bytes | undefined;
    try {
      const pipeline = shared.input(body);
      if (plan.edits[0].at & 1) await pipeline.info();
      output = await new Response(await pipeline.output({ format: "png" })).bytes();
    } catch (e) {
      outcome = errorKind(e);
      if (!["invalid", "limit", "unsupported"].includes(outcome)) throw e;
    }
    if (output) await checkPng(output, bad);
    assert.strictEqual(body.locked, false);
    if (plan.kind === "truncate") assert.notStrictEqual(outcome, "success");
    assert.strictEqual(await sha256(bad), original);
    observe("recovery", await sha256(await outputBytes(shared, byteStream(corpus[plan.next]))));
    observe("reach", plan.kind);
    observe("reach", outcome);
  },
  check: (_, trace, expected) => differs("recovery", "reuse", trace[0]?.value, expected) ?? pass,
});

const job = fc.record({
  sample: index,
  format: fc.constantFrom(...formats),
  width: fc.integer({ min: 1, max: 17 }),
  step: fc.integer({ min: 0, max: 64 }),
});
function fragmented(bytes: Bytes, step: number) {
  let pos = 0;
  return new ReadableStream({
    pull(controller) {
      if (pos >= bytes.length) return controller.close();
      if (pos === 0) controller.enqueue(new Uint8Array());
      controller.enqueue(bytes.subarray(pos, pos + step));
      pos += step;
    },
  });
}
async function convert(image: Image, { sample, format, width, step }: Generated<typeof job>) {
  const input = step ? fragmented(corpus[sample], step) : byteStream(corpus[sample]);
  const pipeline = image.input(input);
  if (step) await pipeline.info();
  const resultHash = await pipeline
    .transform({ width, fit: "contain" })
    .output({ format, quality: 80 })
    .then((stream: ByteStream) => new Response(stream).bytes())
    .then(sha256);
  assert.strictEqual(input.locked, false);
  return resultHash;
}

oracleProperty({
  id: "parallel-isolation",
  owns: [
    "index.js",
    "source.js",
    "jpeg.js",
    "webp.js",
    "wat/vp8/reader.wat",
    "png.js",
    "transform.js",
  ],
  law: {
    statement:
      "Concurrent fragmented streams match isolated single-chunk streams and release their readers.",
    authority: "README reuse and ownership of results",
    limits:
      "The reference uses the same codecs in separate instances and only detects interference.",
  },
  histories: {
    arbitrary: fc.array(job, { minLength: 2, maxLength: 8 }),
    measured: ["2-4", "5-8"],
    runs: 50,
    fixedSeeds: [7711],
  },
  reached: (jobs) => [jobs.length <= 4 ? "2-4" : "5-8"],
  model: (_, trace) => trace[0]?.value,
  async driver(jobs, observe) {
    const expected = [];
    for (const task of jobs) expected.push(await convert(new Image(), { ...task, step: 0 }));
    observe("isolated", expected);
    observe("parallel", await Promise.all(jobs.map((task) => convert(shared, task))));
  },
  check: (_, trace, expected) =>
    differs("parallel", "isolation", trace[1]?.value, expected) ?? pass,
});

// Exercise long matches, overlapping references, incompressible tails and
// checksum/block transitions without depending on an image parser.
const codec = createCodec();
oracleProperty({
  id: "deflate-roundtrip",
  owns: ["png.js"],
  law: {
    statement:
      "Inflating the WAT zlib stream with an independent implementation recovers the input exactly.",
    authority: "RFC 1950 and RFC 1951",
    limits: "Round-trip identity does not establish optimal compression or speed.",
  },
  histories: {
    arbitrary: fc.record({
      length: fc.oneof(
        fc.constantFrom(0, 1, 3, 258, 1024, 5552, 32768, 65535, 65536, 131071),
        fc.nat(400000),
      ),
      pattern: fc.array(byte, { minLength: 1, maxLength: 256 }),
      seed: fc.nat(0x7fffffff),
      noise: fc.integer({ min: 0, max: 256 }),
    }),
    measured: ["single-block", "multi-block"],
    runs: 100,
    fixedSeeds: [123456789],
  },
  resolve: ({ length, pattern, seed, noise }) => {
    const data = Buffer.alloc(length);
    for (let i = 0; i < length; i++) {
      seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0;
      data[i] = seed >>> 24 < noise ? seed >>> 16 : pattern[i % pattern.length];
    }
    return data;
  },
  reached: (data) => [data.length > 65535 ? "multi-block" : "single-block"],
  model: (data) => data.toHex(),
  driver(data, observe) {
    const p = codec.input.value;
    const src = p + codec.pngGap.value;
    codec.prepare(codec.pngGap.value + data.length);
    new Uint8Array(codec.memory.buffer, src, data.length).set(data);
    const n = codec.pngDeflate(data.length);
    const stream = new Uint8Array(codec.memory.buffer, p, n);
    observe("inflate", inflateSync(stream, { maxOutputLength: Math.max(1, data.length) }).toHex());
  },
  check: (_, trace, expected) => differs("inflate", "roundtrip", trace[0]?.value, expected) ?? pass,
});
