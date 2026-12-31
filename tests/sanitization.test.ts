import { crc32, deflateSync } from "node:zlib";

import * as fc from "fast-check";
import { assert, test } from "vite-plus/test";

import { errorKind } from "../src/js/errors.js";
import { Image } from "../src/js/index.js";
import worker from "../src/js/worker.js";
import { byteStream, type Bytes } from "./bytes.ts";
import { fixtures, rasterFixtures } from "./fixtures.ts";
import { outputBytes } from "./output.ts";
import { fixture, readPixels } from "./pixels.ts";

const sources = {
  png: Buffer.from(rasterFixtures[2].src, "base64"),
  jpeg: Buffer.from(rasterFixtures[1].src, "base64"),
  webp: Buffer.from(fixtures[0].src, "base64"),
  gif: Buffer.from("47494638396101000100800000000000ffffff2c00000000010001000002024401003b", "hex"),
};
const outputs = ["png", "jpeg", "webp", "gif", "avif"] as const;
const inputs = ["png", "jpeg", "webp", "gif"] as const;
type Input = (typeof inputs)[number];

function exif(text: Buffer) {
  // Little-endian TIFF, one ImageDescription ASCII entry.
  const header = Buffer.from("49492a000800000001000e010200000000001a00000000000000", "hex");
  header.writeUInt32LE(text.length + 1, 14);
  return Buffer.concat([Buffer.from("Exif\0\0"), header, text, Buffer.of(0)]);
}

function inject(format: Input, text: Buffer, kind: number, src = sources[format]) {
  function insert(at: number, block: Buffer) {
    return Buffer.concat([src.subarray(0, at), block, src.subarray(at)]);
  }
  switch (format) {
    case "png": {
      const data = [
        Buffer.concat([Buffer.from("tEXtComment\0"), text]),
        Buffer.concat([Buffer.from("iTXtComment\0\0\0\0\0"), text]),
        Buffer.concat([Buffer.from("zTXtComment\0\0"), deflateSync(text)]),
      ][kind];
      const len = Buffer.alloc(4),
        crc = Buffer.alloc(4);
      len.writeUInt32BE(data.length - 4);
      crc.writeUInt32BE(crc32(data));
      return insert(33, Buffer.concat([len, data, crc]));
    }
    case "jpeg": {
      const payload =
        kind === 0
          ? text
          : kind === 1
            ? exif(text)
            : Buffer.concat([Buffer.from("http://ns.adobe.com/xap/1.0/\0"), text]);
      const head = Buffer.of(255, kind === 0 ? 254 : 225, 0, 0);
      head.writeUInt16BE(payload.length + 2, 2);
      return insert(2, Buffer.concat([head, payload]));
    }
    case "webp": {
      const payload = kind === 1 ? exif(text) : text;
      const head = Buffer.alloc(8);
      head.write(kind === 1 ? "EXIF" : "XMP ");
      head.writeUInt32LE(payload.length, 4);
      const riff = Buffer.concat([src, head, payload, Buffer.alloc(payload.length & 1)]);
      riff[20] |= kind === 1 ? 8 : 4;
      riff.writeUInt32LE(riff.length - 8, 4);
      return riff;
    }
    case "gif": {
      const split = 1 + Math.floor((text.length * kind) / 3);
      // Skip the logical screen descriptor and optional global palette.
      const tableBytes = src[10] & 128 ? 6 << (src[10] & 7) : 0;
      return insert(
        13 + tableBytes,
        Buffer.concat([
          Buffer.of(33, 254, split),
          text.subarray(0, split),
          Buffer.of(text.length - split),
          text.subarray(split),
          Buffer.of(0),
        ]),
      );
    }
  }
}

function stream(bytes: Bytes, step: number) {
  let pos = 0;
  return new ReadableStream<Bytes>({
    pull(controller) {
      if (pos >= bytes.length) return controller.close();
      controller.enqueue(bytes.subarray(pos, pos + step));
      pos += step;
    },
  });
}
async function reject(image: Image, bytes: Bytes, step: number) {
  const input = stream(bytes, step);
  try {
    await outputBytes(image, input, { format: "png" });
  } catch (e) {
    assert.include(["invalid", "unsupported", "limit"], errorKind(e));
    assert.isFalse(input.locked);
    return;
  }
  assert.fail("accepted invalid input with " + bytes.length + " bytes");
}

const rounds = Number(process.env.DIFFERENTIAL) || 12;
for (const input of inputs) {
  test(
    "untrusted " + input + " metadata and trailing bytes never reach the output",
    async () => {
      using image = new Image();
      const clean = sources[input];
      const expected = new Map<string, Buffer>();
      for (const format of outputs) {
        expected.set(
          format,
          Buffer.from(await outputBytes(new Image(), byteStream(clean), { format })),
        );
      }
      const plans = fc.sample(
        fc.record({
          seed: fc.nat(),
          step: fc.constantFrom(1, 3, 8, 31, 256, 65536),
          cut: fc.nat(),
        }),
        { seed: Number(process.env.DIFFERENTIAL_SEED ?? 81209), numRuns: rounds },
      );
      for (const [i, { seed, step, cut }] of plans.entries()) {
        const format = outputs[i % outputs.length];
        // Inert text, never loaded into a browser or passed to the native decoder.
        const marker = Buffer.from(
          '<script type="text/plain">image-test-' + seed + "-" + i + "</script>",
        );
        const modified = inject(input, marker, i % 3);
        await reject(image, modified.subarray(0, cut % modified.length), step);
        await reject(image, Buffer.concat([marker, clean]), step);
        for (const bytes of [modified, Buffer.concat([clean, marker])]) {
          const body = stream(bytes, step);
          const data = Buffer.from(await outputBytes(image, body, { format }));
          assert.isFalse(body.locked);
          assert.isFalse(data.includes(marker));
          assert.isTrue(
            data.equals(expected.get(format) ?? Buffer.alloc(0)),
            input + " to " + format + " changed at iteration " + i,
          );
        }
      }
    },
    Math.max(120000, rounds * 100),
  );
}
test("rejects markup and plain scripts as image sources", async () => {
  const image = new Image();
  for (const src of [
    "<svg xmlns='http://www.w3.org/2000/svg'></svg>",
    "<!doctype html><title>image-test</title>",
    "/* image-test */",
    "data:image/png;base64,AA==",
  ]) {
    await reject(image, Buffer.from(src), 1);
  }
});
test("animated GIF, APNG and WebP strip comments and metadata without changing frames", async () => {
  const marker = Buffer.from('<script type="text/plain">animation-test</script>');
  const frames = [11, 79, 127].map((seed) => ({
    duration: 100,
    data: Uint8Array.from({ length: 8 * 8 * 4 }, (_, i) => (i % 4 === 3 ? 255 : (i * seed) & 255)),
  }));
  const variants = ["gif", "png", "webp"] as const;
  for (const input of variants) {
    const clean = Buffer.from(fixture({ width: 8, height: 8, frames }, { format: input }));
    const modified = inject(input, marker, 0, clean);
    for (const format of variants) {
      const ref = await outputBytes(new Image(), byteStream(clean), { format });
      const result = await outputBytes(new Image(), stream(modified, 7), { format });
      assert.deepEqual(result, ref);
      assert.isFalse(Buffer.from(result).includes(marker));
      const animation = await readPixels(byteStream(result), { animated: true });
      assert.deepEqual(
        animation.frames.map((f) => f.duration),
        [100, 100, 100],
      );
    }
  }
});
test("Worker ignores an untrusted request MIME type and serves only the requested image type", async () => {
  const marker = Buffer.from('<script type="text/plain">image-test</script>');
  for (const format of outputs) {
    const send = (body: Bytes) =>
      worker.fetch(
        new Request("https://test/" + format, {
          method: "POST",
          headers: { "Content-Type": "text/html" },
          body,
        }),
      );
    const reply = await send(inject("png", marker, 0));
    assert.equal(reply.status, 200);
    assert.equal(reply.headers.get("content-type"), "image/" + format);
    assert.equal(reply.headers.get("x-content-type-options"), "nosniff");
    assert.isFalse(Buffer.from(await reply.bytes()).includes(marker));
    const invalid = await send(marker);
    assert.equal(invalid.status, 415);
    assert.isFalse(Buffer.from(await invalid.bytes()).includes(marker));
  }
});
