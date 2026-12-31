import { assert, expect, test } from "vite-plus/test";

import { Image } from "../src/js/index.js";
import worker from "../src/js/worker.js";
import { byteStream } from "./bytes.ts";
import { fixture, readPixels } from "./pixels.ts";

const images = new Image();
const limit = 32 * 1024 * 1024;

test("small container records are bounded even below the byte limit", async () => {
  const raw = { width: 1, height: 1, data: Uint8Array.of(1, 2, 3, 255) };
  const png = Buffer.from(fixture(raw, { format: "png" }));
  const webp = Buffer.from(fixture(raw, { format: "webp" }));
  const count = 65536;
  const emptyIdat = Buffer.from("000000004944415435af061e", "hex");
  const junk = Buffer.alloc(8 * count).fill("JUNK\0\0\0\0");
  webp.writeUInt32LE(webp.length - 8 + junk.length, 4);
  for (const bytes of [
    Buffer.concat([
      png.subarray(0, 33),
      Buffer.alloc(12 * count).fill(emptyIdat),
      png.subarray(33),
    ]),
    Buffer.concat([webp, junk]),
    Buffer.concat([
      Buffer.from("GIF89a\x01\0\x01\0\0\0\0"),
      Buffer.alloc(3 * count).fill(Buffer.from([33, 254, 0])),
      Buffer.from([59]),
    ]),
  ]) {
    const pipe = images.input(byteStream(bytes));
    await expect(pipe.output({ format: "png" })).rejects.toThrow("Image exceeds parsing budget");
  }
});

test("JPEG table work is cumulative across info and output and cancels upstream", async () => {
  const raw = { width: 1, height: 1, data: Uint8Array.of(1, 2, 3, 255) };
  const jpeg = Buffer.from(fixture(raw, { format: "jpeg" }));
  const sos = jpeg.indexOf(Buffer.from([255, 218]));
  assert.ok(sos > 2);
  // Each segment contains 512 valid definitions of the same 8-bit table.
  const table = Buffer.alloc(65, 1);
  table[0] = 0;
  const segment = Buffer.alloc(4 + 512 * table.length);
  segment.set([255, 219]);
  segment.writeUInt16BE(segment.length - 2, 2);
  segment.fill(table, 4);
  const tables = Buffer.alloc(4 * segment.length).fill(segment);
  let cancelled = false;
  const body = new ReadableStream<Uint8Array<ArrayBuffer>>({
    start(controller) {
      controller.enqueue(
        Buffer.concat([jpeg.subarray(0, 2), tables, jpeg.subarray(2, sos), tables]),
      );
    },
    cancel() {
      cancelled = true;
    },
  });
  const pipe = images.input(body);
  assert.strictEqual((await pipe.info()).width, 1);
  await expect(pipe.output({ format: "png" })).rejects.toThrow("Image exceeds parsing budget");
  assert.ok(cancelled);
  assert.strictEqual(body.locked, false);
  const result = await images.input(byteStream(jpeg)).output({ format: "png" });
  assert.strictEqual((await readPixels(result)).width, 1);
});

test("Worker cancels invalid requests before pulling the body", async () => {
  for (const [length, query, status] of [
    ["-1", "", 400],
    ["1e3", "", 400],
    [String(limit + 1), "", 413],
    ["1", "?width=Infinity", 400],
  ] as const) {
    let cancelled = false;
    const body = new ReadableStream(
      {
        pull: () => assert.fail("unexpected read"),
        cancel: () => {
          cancelled = true;
        },
      },
      { highWaterMark: 0 },
    );
    const request = new Request("https://test/jpeg" + query, {
      method: "POST",
      body,
      duplex: "half",
      headers: { "Content-Length": length },
    });
    assert.strictEqual((await worker.fetch(request)).status, status);
    assert.ok(cancelled);
  }
});

test("Worker counts actual bytes and stops streams that make no progress", async () => {
  for (const [step, status] of [
    [65536, 413],
    [0, 400],
  ] as const) {
    let pulls = 0,
      cancelled = false;
    const body = new ReadableStream({
      pull(controller) {
        assert.ok(++pulls < 520);
        controller.enqueue(new Uint8Array(step));
      },
      cancel() {
        cancelled = true;
      },
    });
    const request = new Request("https://test/png", {
      method: "POST",
      body,
      duplex: "half",
      headers: { "Content-Length": "1" },
    });
    assert.strictEqual((await worker.fetch(request)).status, status);
    assert.ok(cancelled);
    assert.strictEqual(body.locked, false);
  }
});

test("fragmented JPEG input crosses multiple buffer pages without changing pixels", async () => {
  const width = 512,
    height = 512;
  let seed = 42;
  const data = Uint8Array.from({ length: width * height * 4 }, (_, i) => {
    seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0;
    return i % 4 === 3 ? 255 : seed >>> 24;
  });
  const bytes = fixture({ width, height, data }, { format: "jpeg", quality: 95 });
  assert.ok(bytes.length > 131072);
  let offset = 0;
  const body = new ReadableStream({
    pull(controller) {
      if (offset >= bytes.length) return controller.close();
      controller.enqueue(bytes.subarray(offset, offset + 127));
      offset += 127;
    },
  });
  assert.deepEqual(await readPixels(body), await readPixels(byteStream(bytes)));
  assert.strictEqual(body.locked, false);
});

test("32 MiB limit counts all chunks across info and output", async () => {
  const maxBytes = 32 * 1024 ** 2;
  const raw = { width: 1, height: 1, data: Uint8Array.of(1, 2, 3, 255) };
  const webp = Buffer.from(fixture(raw, { format: "webp", quality: 100 }));
  const header = Buffer.alloc(webp.length + 8);
  header.set(webp);
  header.writeUInt32LE(maxBytes - 8, 4);
  header.write("JUNK", webp.length);
  header.writeUInt32LE(maxBytes - header.length, webp.length + 4);
  function input(extra = 0) {
    const chunk = new Uint8Array(65536);
    let remaining = maxBytes - header.length + extra;
    return new ReadableStream({
      start(controller) {
        controller.enqueue(header);
      },
      pull(controller) {
        if (!remaining) return controller.close();
        const n = Math.min(remaining, chunk.length);
        controller.enqueue(chunk.subarray(0, n));
        remaining -= n;
      },
    });
  }
  const pipe = images.input(input());
  assert.strictEqual((await pipe.info()).width, 1);
  const output = await pipe.output({ format: "png" });
  assert.deepEqual((await readPixels(output)).data, raw.data);
  const oversized = images.input(input(1));
  await oversized.info();
  const result = oversized.output({ format: "png" });
  await expect(result).rejects.toBeInstanceOf(RangeError);
  await expect(result).rejects.toThrow("Input exceeds 32 MiB");
  await expect(result).rejects.not.toHaveProperty("status");
});

test("GIF first-frame output charges trailing stream chunks before releasing the lease", async () => {
  const raw = { width: 1, height: 1, data: Uint8Array.of(0, 0, 0, 255) };
  const gif = fixture(raw, { format: "gif" });
  const chunk = new Uint8Array(65536);
  let count = 0;
  const stream = new ReadableStream({
    start(controller) {
      controller.enqueue(gif);
    },
    pull(controller) {
      if (++count > limit / chunk.length) return controller.close();
      controller.enqueue(chunk);
    },
  });
  await expect(
    images.input(stream).output({ format: "png", animated: false }),
  ).rejects.toBeInstanceOf(RangeError);
  assert.equal(stream.locked, false);
});

test("truncated PNG terminates a partial refill and leaves the instance reusable", async () => {
  const raw = { width: 1, height: 1, data: Uint8Array.of(2, 7, 3, 255) };
  const png = fixture(raw, { format: "png" });
  const incomplete = images.input(byteStream(png.subarray(0, -6)));
  await expect(incomplete.output({ format: "png" })).rejects.toThrow();
  const stream = await images.input(byteStream(png)).output({ format: "png" });
  assert.deepEqual(await readPixels(stream), raw);
});
