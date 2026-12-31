import { createHash } from "node:crypto";

import { $ } from "dax";
import { type V4ModuleDefinition, Miniflare, convertV4MiniflareOptions } from "miniflare";
import { assert } from "vite-plus/test";

import { compatibilityDate } from "../cloudflare.config.ts";
import { asBytes, type Bytes } from "./bytes.ts";
import { makeInput } from "./memory-input.ts";

// Optional experiment: cap active conversions inside the test isolate while
// still submitting the entire burst. Wait before consuming request bodies.
const activeLimit = Number(process.env.ACTIVE_LIMIT ?? 0);
assert.ok(Number.isInteger(activeLimit) && activeLimit >= 0 && activeLimit <= 16);
const MiB = 1024 * 1024;
const format = process.env.IMAGE_FORMAT ?? "png";
assert.ok(["png", "webp", "jpeg"].includes(format));
const buffered = process.env.BUFFERED === "1";
const resize = process.env.IMAGE_WIDTH ? "&width=" + Number(process.env.IMAGE_WIDTH) : "";
const modules: V4ModuleDefinition[] = [{ type: "ESModule", path: "src/js/worker.js" }];
for await (const file of $.path("src/js").readDirFilePaths()) {
  if (file.basename().endsWith(".js") && file.basename() !== "worker.js")
    modules.push({ type: "ESModule", path: "src/js/" + file.basename() });
}
modules.push({ type: "CompiledWasm", path: "waz-out/image.wasm" });

// CDP backingStorageSize counts ArrayBuffers but omits Wasm linear memory.
// Only the in-memory test modules expose its size, never the deployed Worker.
for (const module of modules) {
  if (module.path === "src/js/stream.js")
    module.contents = (await $.path(module.path).readText()).replaceAll(
      "codec.streamClose();",
      "globalThis.maxWasm = Math.max(globalThis.maxWasm ?? 0, Object.values(codec).reduce((n,v) => n + (v instanceof WebAssembly.Memory ? v.buffer.byteLength : 0), 0)); codec.streamClose();",
    );
  if (module.path === "src/js/worker.js")
    module.contents = (await $.path(module.path).readText())
      .replace(
        "return new Response(result,",
        buffered
          ? "return new Response(await new Response(result).bytes(),"
          : "return new Response(result,",
      )
      .replace(
        "async fetch(request) {",
        'async fetch(request) { if (request.method === "GET") return new Response(String(globalThis.maxWasm));',
      );
}

if (activeLimit) {
  modules.unshift({
    type: "ESModule",
    path: "limited.js",
    contents: `
    import worker from "./src/js/worker.js";
    let free = ${activeLimit};
    export default {
      async fetch(request) {
        // Keep the wait local to this workerd request context.
        while (!free) await scheduler.wait(1);
        free--;
        let released = false;
        function release() {
          if (!released) free++;
          released = true;
        }
        try {
          const response = await worker.fetch(request);
          const reader = response.body.getReader();
          return new Response(new ReadableStream({
            async pull(controller) {
              try {
                const item = await reader.read();
                if (item.done) {
                  controller.close();
                  release();
                } else controller.enqueue(item.value);
              } catch (error) {
                release();
                throw error;
              }
            },
            cancel(reason) { return reader.cancel(reason).finally(release); }
          }), response);
        } catch (error) {
          release();
          throw error;
        }
      }
    };
  `,
  });
}

async function inspector(mf: Miniflare) {
  const url = await mf.getInspectorURL();
  url.protocol = "http:";
  const targets = await (await fetch(new URL("/json/list", url))).json();
  const target = targets.find((t: { webSocketDebuggerUrl: string }) =>
    t.webSocketDebuggerUrl.endsWith("/core:user:image"),
  );
  assert.ok(target, "Worker inspector target unavailable");
  const ws = new WebSocket(target.webSocketDebuggerUrl);
  await new Promise((resolve, reject) => {
    ws.addEventListener("open", resolve, { once: true });
    ws.addEventListener("error", reject, { once: true });
  });
  let id = 0;
  function sample(): Promise<{
    total: number;
    usedSize: number;
    backingStorageSize: number;
    embedderHeapUsedSize: number;
  }> {
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        ws.removeEventListener("message", onMessage);
        reject(new Error("Inspector timeout"));
      }, 15000);
      function onMessage(event: MessageEvent) {
        const message = JSON.parse(event.data);
        if (message.id !== id) return;
        ws.removeEventListener("message", onMessage);
        clearTimeout(timer);
        if (message.error) return reject(new Error(message.error.message));
        const { usedSize, backingStorageSize, embedderHeapUsedSize } = message.result;
        const total = usedSize + backingStorageSize + embedderHeapUsedSize;
        if (!Number.isFinite(total)) return reject(new Error("Incomplete memory statistics"));
        resolve({ total, usedSize, backingStorageSize, embedderHeapUsedSize });
      }
      ws.addEventListener("message", onMessage);
      ws.send(JSON.stringify({ id: ++id, method: "Runtime.getHeapUsage" }));
    });
  }
  return { sample, close: () => ws.close() };
}

// Measure a fresh workerd isolate for each batch, never the load generator's RSS.
async function batch(input: Bytes, count: number) {
  const mf = new Miniflare(
    convertV4MiniflareOptions({
      inspectorPort: 0,
      workers: [{ name: "image", compatibilityDate, modules }],
    }),
  );
  let monitor;
  try {
    const origin = await mf.ready;
    monitor = await inspector(mf);
    const request = async (variant: number) => {
      const response = await fetch(
        new URL("/" + format + "?brightness=" + (variant ? 0.8 : 1) + resize, origin),
        {
          method: "POST",
          body: input,
        },
      );
      assert.equal(response.status, 200);
      const hash = createHash("sha256");
      if (!response.body) throw new Error("Missing output");
      for await (const bytes of response.body) hash.update(bytes);
      return {
        digest: hash.digest("hex"),
      };
    };
    // Each request owns its workspace, including the two warmup requests.
    const expected = [await request(0), await request(1)];
    // PNG and animation encoders can grow memory after sending the headers.
    const maxWasm = async () => Number(await (await fetch(new URL("/wasm", origin))).text());
    const wasm = await maxWasm();
    assert.ok(wasm > 0, "Wasm instrumentation missing");
    const budget = wasm * Math.min(activeLimit || count, count);
    const before = await monitor.sample();
    const monitorStop = new AbortController();
    let peak = before,
      samples = 0;
    let monitorError;
    const polling = (async () => {
      do {
        const usage = await monitor.sample();
        samples++;
        if (usage.total > peak.total) peak = usage;
        await new Promise((resolve) => setTimeout(resolve, 3));
      } while (!monitorStop.signal.aborted);
    })().catch((error) => {
      monitorError = error;
    });
    const results = [];
    for (let round = 0; round < 3; round++) {
      const started = performance.now();
      const requests = Array.from({ length: count }, async (_, i) => {
        const result = await request(i % 2);
        assert.equal(result.digest, expected[i % 2].digest, "Response changed under concurrency");
        return Math.round(performance.now() - started);
      });
      results.push(...(await Promise.allSettled(requests)));
    }
    monitorStop.abort();
    await polling;
    assert.equal(await maxWasm(), wasm, "Wasm grew beyond the warmup budget");
    if (monitorError) throw monitorError;
    const after = await monitor.sample();
    if (after.total > peak.total) peak = after;
    const errors = results.filter((r) => r.status === "rejected");
    const mb = (n: number) => +(n / MiB).toFixed(2);
    console.log({
      count,
      format,
      buffered,
      requests: results.length,
      samples,
      baselineMiB: mb(before.total),
      peakMiB: mb(peak.total + budget),
      wasmPerRequestMiB: mb(wasm),
      wasmBudgetMiB: mb(budget),
      heapMiB: mb(peak.usedSize),
      backingMiB: mb(peak.backingStorageSize),
      afterMiB: mb(after.total),
      maxMs: Math.max(...results.map((r) => (r.status === "fulfilled" ? r.value : 0))),
      errors: errors.map((e) => String(e.reason)),
    });
    if (peak.total + budget >= 128 * MiB) console.warn("Observed estimate exceeds 128 MiB");
    if (errors.length) process.exitCode = 1;
  } finally {
    monitor?.close();
    await mf.dispose();
  }
}

const input = process.env.IMAGE_FILE
  ? await $.path(process.env.IMAGE_FILE).readBytes().then(asBytes)
  : makeInput(2048, 1536, true);
console.log("Input bytes:", input.length, "active limit:", activeLimit || "none");
const counts = process.argv.slice(2).map(Number);
for (const n of counts.length ? counts : [1, 2, 4, 8]) {
  assert.ok(Number.isInteger(n) && n >= 1 && n <= 16);
  await batch(input, n);
}
