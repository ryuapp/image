import { invalidImage, unsupportedFormat, exceedsLimit } from "../../src/js/errors.js";
import { thumbnail, checkCanvas, canvasGrid, fillPixels, transferFrame } from "./decoder.js";
import { Source } from "./source.js";

function requireWebP(condition) {
  if (!condition) throw invalidImage("Invalid WebP");
}

// A plane is pumped synchronously until the stream or its consumer blocks.
// Spans are borrowed until the next call, which may grow linear memory.
export async function streamPlane(source, codec, id, length, width, height, sink, auxiliary) {
  codec.planeOpen(id, length, width, height, !!sink, !!sink?.image.grid, auxiliary?.length);
  let data = sink?.image.data,
    memory;
  for (;;) {
    let event;
    try {
      event = codec.planeNext();
    } catch (error) {
      const [size, at] = codec.planeRetry();
      if (!size) throw error;
      await source.consume(size, new Uint8Array(codec.memory.buffer), at);
      continue;
    }
    const [op, ptr, offset, n] = event;
    if (!op) return data;
    if (op === -3) throw exceedsLimit("Output dimensions exceed limit");
    if (memory?.buffer !== codec.memory.buffer) memory = new Uint8Array(codec.memory.buffer);
    if (op < 0) {
      const pending = source.consume(n, op === -1 ? memory : undefined, ptr);
      if (pending) await pending;
    } else if (op === 3 || op === 4)
      memory.set((op === 3 ? data : auxiliary).subarray(offset, offset + n), ptr);
    else if (op === 2) {
      const pending = sink.row(memory.subarray(ptr, ptr + n), offset);
      if (pending) await pending;
    } else if (op === 5) return memory.slice(ptr, ptr + n);
    else if (op === 6) data = new Uint8Array(n);
    else if (op === 7) sink.bind(ptr);
    else data.set(memory.subarray(ptr, ptr + n), offset);
  }
}

// Each invocation owns exactly one RIFF container or ANMF payload.
// Unknown chunks are drained without materializing their contents.
export async function streamWebP(input, codec, limit, anim, meta, grid) {
  let size;
  while ((size = codec.riffBegin()) < 0) {
    if (size === -1) throw exceedsLimit("Input exceeds 32 MiB");
    requireWebP((await input.fill(-size)) === -size);
  }
  let first;
  async function container(left, width, height, nested, decode, source = input) {
    let alpha, image, sink;
    const output = nested ? (meta.frameGrid ?? canvasGrid) : grid;
    codec.riffOpen(left, nested);
    let end;
    for (;;) {
      const [id, n, w, h, x, y, duration, dispose, , action, cost] = codec.riffStep(
        nested,
        decode,
        !!meta.orientation,
        !!meta.icc,
        width,
        height,
        !!meta.frames,
        anim === false,
      );
      if (!id) {
        end = action;
        break;
      }
      if (id < 0) {
        requireWebP((await source.fill(n)) === n);
        continue;
      }
      if (cost) input.charge(cost);
      if (id === 1) {
        width = w;
        height = h;
        meta.hasExif = !!action;
        limit(width, height, codec);
        await source.consume(n);
      } else if (id === 2) {
        meta.loop = action;
        meta.background = [x & 255, (x >>> 8) & 255, (x >>> 16) & 255, x >>> 24];
      } else if (id === 3) {
        checkCanvas(width, height, codec);
        if (action < 0) throw exceedsLimit("Animation exceeds frame budget");
        let decoded;
        if (action === 2) {
          const payload = await source.take(n);
          decoded = () => container(n, w, h, true, true, Source.open(payload).bind(codec));
        } else decoded = await container(n, w, h, true, !!action);
        if (meta.frames) meta.frames.push(decoded);
        else first ??= decoded;
      } else if (id === 4) {
        sink = output?.(width, height, true, meta, codec);
        alpha = await streamPlane(source, codec, id, n, width, height, sink);
      } else if (id === 5) {
        width = w;
        height = h;
        limit(width, height, codec);
        image = { width, height };
        if (!action) await source.consume(n);
        else {
          const small =
            sink ?? output?.(width, height, true, meta, codec) ?? thumbnail(width, height, codec);
          if (small?.image.grid) await small.prepare();
          const data = await streamPlane(source, codec, action, n, width, height, small, alpha);
          image = small?.image ?? { width, height, data };
        }
      } else if (id === 7) {
        if (y) await source.consume(y);
        if (duration) await source.consume(duration, new Uint8Array(codec.memory.buffer), x);
        if (dispose) await source.consume(dispose);
        meta.orientation = codec.exifOrientation(codec.input.value, n);
      } else if (id === 8) {
        meta.icc = await source.take(n);
      } else await source.consume(n);
    }
    if (!end) return image;
    if (end === 1) return { width, height };
    if (end < 0) throw unsupportedFormat("Use animated: false to select the first frame");
    const color = meta.background ? codec.rgbaPixel(...meta.background) : 0;
    const [capacity, allocation, before, after] = codec.riffFirst(width, height, color);
    const data = capacity
      ? copyFrame(
          codec,
          { data: new Uint8Array(capacity) },
          first.data,
          color,
          allocation,
          before,
          after,
        )
      : first.data;
    return { width, height, data };
  }
  return container(size, 0, 0, false, true);
}

export function copyFrame(codec, canvas, data, color, allocation, before, after) {
  let pixels;
  if (allocation) {
    pixels = allocation === 1 ? new Uint8Array(canvas.data.length) : canvas.data.slice();
    if (allocation === 1 && color) {
      fillPixels(codec, pixels, color);
      canvas.data.set(pixels.subarray(0, before));
      canvas.data.set(pixels.subarray(after), after);
    }
  }
  return transferFrame(codec, codec.frameTransfer, canvas.data, pixels, data);
}
