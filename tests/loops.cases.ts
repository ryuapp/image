import * as fc from "fast-check";
import { assert, test } from "vite-plus/test";

import { Image } from "../src/js/index.js";
import { byteStream } from "./bytes.ts";
import { fixtures, rasterFixtures } from "./fixtures.ts";
import { original, counters, suite } from "./loop-runtime.ts";
import { outputBytes } from "./output.ts";
import { fixture } from "./pixels.ts";

test("nested loops reset on entry and stop at limit + 1", () => {
  const check = counters();
  const { __limit: limit, __probe: probe } = check.create().exports;
  if (!(limit instanceof WebAssembly.Global) || typeof probe !== "function")
    throw new Error("Missing loop probe");
  limit.value = 5;
  probe(5);
  assert.deepEqual(Array.from(check.values().slice(-2)), [3, 5]);
  assert.throws(() => probe(6), /probe.*inner after 6 iterations/);
  assert.equal(check.faults.length, 1);
});
function uninstrumented() {
  const saved = WebAssembly.Instance;
  try {
    WebAssembly.Instance = original;
    return new Image();
  } finally {
    WebAssembly.Instance = saved;
  }
}
test("valid randomized image streams match the uninstrumented public API", async () => {
  const corpus = [...fixtures, ...rasterFixtures].map(({ src }) => Buffer.from(src, "base64"));
  corpus.push(
    Buffer.from("47494638396101000100800000000000ffffff2c00000000010001000002024401003b", "hex"),
  );
  const runs = 10000;
  const dimension = fc.integer({ min: 1, max: 96 });
  const images = fc.record({
    width: dimension,
    height: dimension,
    seed: fc.nat(),
    format: fc.constantFrom("jpeg", "png", "webp", "gif"),
  });
  using reference = uninstrumented();
  for (const { width, height, seed, format } of fc.sample(images, { seed: 1939, numRuns: 64 })) {
    const data = new Uint8Array(width * height * 4);
    let state = seed;
    for (let i = 0; i < data.length; i++) {
      state = (Math.imul(state, 1664525) + 1013904223) >>> 0;
      data[i] = i % 4 === 3 ? 255 : seed % 2 ? state >>> 24 : (i >>> 4) + seed;
    }
    const png = fixture({ width, height, data }, { format: "png" });
    corpus.push(Buffer.from(await outputBytes(reference, byteStream(png), { format })));
  }
  const { faults } = suite;
  using image = new Image();
  const job = fc.record({
    sample: fc.integer({ min: 0, max: corpus.length - 1 }),
    step: fc.integer({ min: 1, max: 128 }),
    width: fc.integer({ min: 1, max: 96 }),
    quality: fc.integer({ min: 1, max: 100 }),
    format: fc.constantFrom("png", "jpeg", "gif", "webp", "avif", "jxl"),
    inspect: fc.boolean(),
  });
  await fc.assert(
    fc.asyncProperty(job, async ({ sample, step, width, quality, format, inspect }) => {
      const bytes = corpus[sample];
      let pos = 0;
      const source = new ReadableStream<Uint8Array<ArrayBuffer>>({
        pull(controller) {
          if (pos >= bytes.length) return controller.close();
          controller.enqueue(bytes.subarray(pos, pos + step));
          pos += step;
        },
      });
      const pipeline = image.input(source);
      const expected = reference.input(byteStream(bytes));
      if (inspect) assert.deepEqual(await pipeline.info(), await expected.info());
      const options = { format, quality };
      try {
        const actual = await new Response(
          await pipeline.transform({ width }).output(options),
        ).bytes();
        const normal = await new Response(
          await expected.transform({ width }).output(options),
        ).bytes();
        assert.deepEqual(actual, normal);
      } catch (error) {
        if (faults.length) throw new Error(faults[0], { cause: error });
        throw error;
      }
      assert.isEmpty(faults);
    }),
    { seed: 7711, numRuns: runs, endOnFailure: true },
  );
  assert.isTrue(suite.values().some(Boolean));
});
