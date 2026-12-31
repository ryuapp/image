import { $ } from "dax";
import { Miniflare, convertV4MiniflareOptions } from "miniflare";
import { assert } from "vite-plus/test";

import { compatibilityDate } from "../cloudflare.config.ts";
import { asBytes } from "./bytes.ts";
import { makeInput } from "./memory-input.ts";

// vp run test:memory:limit. Set IMAGE_FILE for a local photo, IMAGE_FORMAT
// to select one encoder, and HOLD_MS to delay consumption of the output.
const input = process.env.IMAGE_FILE
  ? asBytes(await $.path(process.env.IMAGE_FILE).readBytes())
  : makeInput(2048, 1536, false);
const formats = process.env.IMAGE_FORMAT ? [process.env.IMAGE_FORMAT] : ["webp", "avif", "jxl"];
const hold = Number(process.env.HOLD_MS ?? 0);
const width = Number(process.env.IMAGE_WIDTH ?? 1280);
const rounds = Number(process.env.ROUNDS ?? 3);
const maximum = Number(process.env.MAX_CONCURRENCY ?? 8);
const minimum = Number(process.env.MIN_CONCURRENCY ?? 1);
assert.ok(Number.isInteger(hold) && hold >= 0 && hold <= 10000);
assert.ok(Number.isInteger(width) && width > 0);
assert.ok(Number.isInteger(rounds) && rounds >= 1 && rounds <= 10);
assert.ok(Number.isInteger(maximum) && maximum >= 1 && maximum <= 32);
assert.ok(Number.isInteger(minimum) && minimum >= 1 && minimum <= maximum);

// Only this test wrapper keeps an isolate ID. The real Worker still owns
// the request body, transform pipeline, and lifetime of the output stream.
const wrapper = `
import worker from "./src/js/worker.js";
let id;
export default {
  async fetch(request) {
    id ??= crypto.randomUUID();
    if (request.method === "GET") return new Response(id);
    const response = await worker.fetch(request);
    if (response.ok && ${hold}) await scheduler.wait(${hold});
    return response;
  }
};`;

async function probe(format: string) {
  assert.ok(["webp", "avif", "jxl", "jpeg", "png", "gif"].includes(format));
  let pressure = false;
  const mf = new Miniflare(
    convertV4MiniflareOptions({
      unsafeRuntimeEnv: { WORKERD_ISOLATE_MEMORY_MB: "128" },
      handleStructuredLogs({ message }) {
        if (
          message.includes("Terminating Worker isolate due to memory pressure") &&
          message.includes("core:user:image") &&
          message.includes("limit = 134217728")
        ) {
          pressure = true;
          console.log(message);
        } else if (!message.includes("Worker has exceeded memory limit")) console.warn(message);
      },
      workers: [
        {
          name: "image",
          compatibilityDate,
          modules: [
            { type: "ESModule", path: "probe.js", contents: wrapper },
            ...["worker", "index", "module", "options", "stream", "errors"].map((name) => ({
              type: "ESModule" as const,
              path: "src/js/" + name + ".js",
            })),
            { type: "CompiledWasm", path: "waz-out/image.wasm" },
          ],
        },
      ],
    }),
  );
  try {
    const origin = await mf.ready;
    async function identity() {
      const res = await fetch(origin, { signal: AbortSignal.timeout(10000) });
      assert.equal(res.status, 200);
      const id = await res.text();
      assert.equal(id.length, 36);
      return id;
    }
    async function convert() {
      const res = await fetch(new URL("/" + format + "?width=" + width + "&quality=85", origin), {
        method: "POST",
        body: input,
        signal: AbortSignal.timeout(60000),
      });
      if (!res.ok) throw new Error("HTTP " + res.status + " " + (await res.text()).slice(0, 100));
      const bytes = await res.arrayBuffer();
      assert.ok(bytes.byteLength > 0);
      return new Uint8Array(await crypto.subtle.digest("SHA-256", bytes));
    }
    const digest = await convert();
    const id = await identity();
    for (let count = 1; count <= maximum; count++) {
      for (let round = 1; round <= rounds; round++) {
        const results = await Promise.allSettled(Array.from({ length: count }, convert));
        const errors = [];
        for (const r of results) {
          if (r.status === "fulfilled")
            assert.deepEqual(r.value, digest, "Conversion output changed");
          else errors.push(String(r.reason));
        }
        const restarted = (await identity()) !== id;
        if (errors.length || restarted || pressure) {
          console.log({
            format,
            count,
            round,
            failed: errors.length,
            restarted,
            errors: [...new Set(errors)],
          });
          assert.ok(pressure && restarted, "Expected a confirmed 128 MiB isolate restart");
          assert.deepEqual(await convert(), digest, "Conversion failed after restart");
          console.log(format, "last passing concurrency", count - 1, "recovery OK");
          assert.ok(count > minimum, "Failed below the required concurrency");
          return;
        }
      }
      console.log(format, count, "passed", rounds, "rounds");
    }
    console.log(format, "passed through", maximum, "(upper bound not reached)");
  } finally {
    await mf.dispose();
  }
}
console.log({ inputBytes: input.length, width, hold, rounds, maximum, limitMiB: 128 });
for (const format of formats) await probe(format);
