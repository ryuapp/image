import { assert, expect, test } from "vite-plus/test";

import * as api from "../src/js/index.js";
import imageModule from "../src/js/module.js";
import worker from "../src/js/worker.js";
import { byteStream } from "./bytes.ts";
import { fixtures, rasterFixtures } from "./fixtures.ts";
import { outputBytes } from "./output.ts";
import { collect, fixture, readPixels } from "./pixels.ts";
import { encodeImage } from "./reference/encode.js";
import { Source } from "./reference/source.js";
import { standalone } from "./standalone.ts";

test("workerd supplies a compiled Wasm module", () => {
  assert.strictEqual(navigator.userAgent, "Cloudflare-Workers");
  assert.ok(imageModule instanceof WebAssembly.Module);
  assert.deepEqual(
    WebAssembly.Module.imports(imageModule).filter((entry) => entry.module === "codec"),
    [],
  );
  const names = WebAssembly.Module.exports(imageModule).map((entry) => entry.name);
  assert.ok(names.includes("streamStep"));
  assert.ok(!names.some((name) => /^(?:_|jpeg|inspect|band\.|work\.|convert$)/.test(name)));
  assert.ok(!names.some((name) => name.startsWith("asyncify_") || name === "__stack_pointer"));
});

test("public surface is limited to the image and pipeline operations", async () => {
  assert.deepEqual(Object.getOwnPropertyNames(api.Image.prototype).toSorted(), [
    "constructor",
    "input",
  ]);
  const image = new api.Image();
  const input = byteStream(Uint8Array.of(1));
  assert.deepEqual(Object.keys(image.input(input)).toSorted(), [
    "draw",
    "info",
    "output",
    "transform",
  ]);
  await input.cancel();
});

test("using disposes the image and existing pipelines without consuming unused inputs", async () => {
  const body = byteStream(Uint8Array.of(1));
  const image = new api.Image();
  const pipeline = image.input(body);
  assert.throws(() => {
    using images = image;
    assert.strictEqual(images, image);
    throw new Error("exit scope");
  }, /exit scope/);
  assert.throws(() => image.input(body), ReferenceError);
  await expect(pipeline.info()).rejects.toBeInstanceOf(ReferenceError);
  await expect(pipeline.output({ format: "png" })).rejects.toBeInstanceOf(ReferenceError);
  assert.throws(() => pipeline.transform({ width: 1 }), ReferenceError);
  assert.throws(() => pipeline.draw(body), ReferenceError);
  image[Symbol.dispose]();
  assert.deepEqual(await new Response(body).bytes(), Uint8Array.of(1));
});

test("using preserves started operations and response streams outside their scope", async () => {
  const raw = { width: 1, height: 1, data: Uint8Array.of(3, 17, 240, 255) };
  let preview, pending, response, cancelled, image;
  {
    using images = new api.Image();
    image = images;
    const bytes = fixture(raw, { format: "png" });
    const pipeline = images.input(byteStream(bytes));
    preview = pipeline.info();
    pending = pipeline.output({ format: "webp", quality: 100 });
    response = new Response(await images.input(byteStream(bytes)).output({ format: "png" }));
    cancelled = await images.input(byteStream(bytes)).output({ format: "jpeg" });
  }
  const output = response.body;
  assert.ok(output);
  assert.throws(() => image.input(output), ReferenceError);
  await cancelled.cancel();
  assert.strictEqual((await preview).width, 1);
  assert.deepEqual(await readPixels(await pending), raw);
  assert.deepEqual(await readPixels(output), raw);
});

test("closing an unstarted source leaves its stream available", async () => {
  const input = byteStream(Uint8Array.of(1, 2, 3));
  const source = Source.open(input);
  await source.close();
  assert.strictEqual(input.locked, false);
  assert.deepEqual(await new Response(input).bytes(), Uint8Array.of(1, 2, 3));
});

test("backpressure pauses the actual WASM writer, and cancellation stops it", async () => {
  const original = WebAssembly.Instance;
  const calls = { pulls: 0, state: (): number => -1 };
  let image;
  try {
    WebAssembly.Instance = new Proxy(original, {
      construct(target, args) {
        const { exports } = Reflect.construct(target, args);
        const wrapped = { ...exports };
        calls.state = exports.engineState;
        wrapped.streamStep = () => {
          if (exports.engineState() === 12) calls.pulls++;
          return exports.streamStep();
        };
        return { exports: wrapped };
      },
    });
    image = new api.Image();
  } finally {
    WebAssembly.Instance = original;
  }
  const data = Uint8Array.from({ length: 512 * 512 * 4 }, (_, i) => (i % 4 === 3 ? 255 : i >> 4));
  const png = fixture({ width: 512, height: 512, data }, { format: "png" });
  for (const options of [
    { format: "png" },
    { format: "jpeg" },
    { format: "webp", quality: 80 },
    { format: "webp", quality: 100 },
  ] as const) {
    const before = calls.pulls;
    const reader = (await image.input(byteStream(png)).output(options)).getReader();
    assert.equal(calls.state(), 13, "first chunk awaits delivery");
    assert.strictEqual(calls.pulls, before, "sizing must not emit the payload");
    const first = await reader.read();
    assert.ok(!first.done);
    const snapshot = first.value.slice();
    await Promise.resolve();
    assert.strictEqual(calls.pulls, before);
    while (calls.pulls === before) assert.strictEqual((await reader.read()).done, false);
    const paused = calls.pulls;
    await reader.cancel();
    assert.equal(calls.state(), 0, "cancel releases the continuation");
    assert.strictEqual(calls.pulls, paused);
    await outputBytes(image, byteStream(png), { format: "jpeg" });
    assert.deepEqual(first.value, snapshot, "delivered chunks survive cancellation and reuse");
  }
});

test("one module, one workspace per request, temporary workspaces only on overlap", async () => {
  assert.deepEqual(Object.keys(api), ["Image"]);
  const jpeg = Buffer.from(rasterFixtures[0].src, "base64");
  const webp = Buffer.from(fixtures[0].src, "base64");
  const memories = new Set();
  const original = WebAssembly.Instance;
  WebAssembly.Instance = new Proxy(original, {
    construct(target, args) {
      const instance = Reflect.construct(target, args);
      if (args[0] === imageModule) memories.add(instance.exports.memory);
      return instance;
    },
  });
  try {
    const images = new api.Image();
    const convert = () => outputBytes(images, byteStream(jpeg), { format: "png" });
    const png = await convert();
    const expected = await outputBytes(images, byteStream(webp));
    const output = await images
      .input(byteStream(png))
      .transform({ width: 4 })
      .draw(byteStream(webp))
      .output({ format: "jpeg" });
    await output.cancel();
    await images.input(byteStream(jpeg)).info();
    await expect(outputBytes(images, byteStream(webp.subarray(0, 32)))).rejects.toThrow();
    assert.deepEqual(await outputBytes(images, byteStream(webp)), expected);
    assert.strictEqual(memories.size, 1);

    const pending = outputBytes(images, byteStream(webp));
    assert.deepEqual(await convert(), png);
    assert.deepEqual(await pending, expected);
    assert.strictEqual(memories.size, 2);

    for (const input of [jpeg, webp, png] as const) {
      const response = await worker.fetch(
        new Request("https://test/webp", {
          method: "POST",
          body: input,
        }),
      );
      assert.strictEqual(response.status, 200);
      await response.arrayBuffer();
    }
    assert.strictEqual(memories.size, 5);
  } finally {
    WebAssembly.Instance = original;
  }
});

test("resident encoder input survives relocation and WebP mask replay", () => {
  const { codec, put, p } = standalone();
  const width = 97,
    height = 73;
  const data = Uint8Array.from({ length: width * height * 4 }, (_, i) => (i * 37 + (i >> 5)) & 255);
  for (const alpha of [true, false]) {
    if (!alpha) for (let i = 3; i < data.length; i += 4) data[i] = 255;
    for (const format of [1, 2, 3, 4]) {
      const settings = { format, quality: 85 };
      const expected = collect(encodeImage(codec, { width, height, data }, settings));
      const ptr = put(data, p + 64);
      const actual = collect(encodeImage(codec, { width, height, ptr, data: undefined }, settings));
      assert.deepEqual(actual, expected);
    }
  }
});

test("writer reset drops a suspended mask and rejects stale resumes", () => {
  const { call, p, put } = standalone();
  put(new Uint8Array(64 * 64 * 4));
  call("streamClaim");
  assert.equal(call("writerOpen", 3, 64, 64, 85, 0, p), -2);
  assert.equal(call("writerResume"), -3);
  call("streamClose");
  assert.equal(call("writerPull"), 0);
  assert.throws(() => call("writerResume"), WebAssembly.RuntimeError);
  assert.throws(() => call("writerFirst", 0), WebAssembly.RuntimeError);
});
