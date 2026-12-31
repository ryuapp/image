import { errorKind, invalidImage, exceedsLimit } from "../../src/js/errors.js";
import { checkCanvas, canvasGrid, retainFrame, firstFrame, nextFrame } from "./decoder.js";
import { applyMetadata } from "./metadata.js";
import { decodePng } from "./png.js";
import { Source } from "./source.js";
import { copyFrame, streamWebP } from "./webp.js";

function valid(ok) {
  if (!ok) throw invalidImage("Invalid animation");
}
function bounds(codec, width, height, n) {
  valid(Number.isInteger(width) && Number.isInteger(height) && width > 0 && height > 0 && n > 0);
  checkCanvas(width, height, codec);
  if (!codec.frameBudget(width, height, n)) throw exceedsLimit("Animation exceeds frame budget");
}
// Only retain supported pre-IDAT fields while deciding whether animated input
// should pass the input to the static PNG decoder or the frame reader.
export async function isAnimation(input, codec) {
  const { source, format } = input;
  try {
    const [probe, need] = (input.probe = codec.probeStart(format));
    if (!probe) return false;
    if (probe === 3) return (await firstFrame(input, codec)).more;
    if (probe === 2) {
      return (await source.fill(need)) === need && !!codec.decoderAnimated();
    }
    input.prefix = [await source.take(need)];
    const [, animated] = await scan(source, codec, 0, input.prefix);
    return !!animated;
  } catch (error) {
    await source.close();
    if (errorKind(error)) throw error;
    throw invalidImage("Invalid animation header");
  }
}

async function scan(source, codec, mode, shared, meta) {
  for (;;) {
    const event = codec.apScan(mode, meta?.frames.length, shared.length);
    const [op, p, n, slot] = event;
    if (op > 0) valid((await source.fill(op)) === op);
    else if (op === -1) source.charge();
    else if (op === -12) throw exceedsLimit("Animation exceeds frame budget");
    else {
      if (op === -2) shared.push(new Uint8Array(codec.memory.buffer, p, n).slice());
      else if (op === -5)
        (meta.fields ??= [])[slot] = new Uint8Array(codec.memory.buffer, p, n).slice();
      else if (op === -6) meta.orientation = p;
      else if (op === -9) meta.loop = p >>> 0;
      else if (op) return event;
      if (mode === 2) return event;
    }
  }
}

async function parseApng(source, meta, codec, need) {
  valid((await source.fill(need)) === need);
  const [width, height] = codec.apCanvas();
  checkCanvas(width, height, codec);
  const shared = [];
  async function* frameStream(poster = false) {
    codec.apStreamOpen(poster);
    for (;;) {
      const [op, ptr, size] = codec.apStream();
      if (!op) return;
      if (op > 0) valid((await source.fill(op)) === op);
      else if (op === -1) await scan(source, codec, 2, shared, meta);
      else if (op === -2) {
        yield new Uint8Array(codec.memory.buffer, ptr, size).slice();
        yield* shared;
      } else if (op === -3) source.charge();
      else if (op === -4) yield new Uint8Array(codec.ioMemory.buffer, ptr, size);
      else yield new Uint8Array(codec.memory.buffer, ptr, size).slice();
    }
  }

  for (;;) {
    const [op] = await scan(source, codec, 1, shared, meta);
    if (op === -7) {
      for await (const _ of frameStream(true)) {
      }
      continue;
    }
    if (op === -8) return { width, height };
    let decoded;
    if (op === -11) {
      // Keep the compressed frame until composition. Later ancillary
      // records can still change the colour profile or orientation.
      const parts = [];
      for await (const part of frameStream())
        parts.push(part.buffer === codec.ioMemory.buffer ? part.slice() : part);
      decoded = () =>
        decodePng(
          {
            pngStream: (async function* () {
              yield* parts;
            })(),
          },
          checkCanvas,
          codec,
          {},
          meta.frameGrid,
        );
    } else {
      decoded = await decodePng(
        { pngStream: frameStream(), abort: source.abort },
        checkCanvas,
        codec,
      );
    }
    meta.frames.push(decoded);
  }
}

export async function readAnimation(input, codec, mapFrame, pack) {
  const { source, prefix, probe: [probe, need] = codec.probeStart(input.format) } = input;
  try {
    if (probe === 3) return await source.run(() => streamFrames(input, codec, mapFrame, pack));
    let reusable;
    const meta = {
      frames: [],
      frameGrid: (w, h) => canvasGrid(w, h, false, null, codec, reusable),
    };
    let info;
    if (probe === 2) {
      info = await source.run(() => streamWebP(source, codec, checkCanvas, true, meta));
    } else {
      valid(probe === 1);
      if (prefix) source.detach();
      const png = prefix ? new Source(source.parts(prefix), source.budget).bind(codec) : source;
      png.abort = source.abort;
      info = await png.run(() => parseApng(png, meta, codec, need));
    }
    valid(info && meta.frames.length);
    const { width, height } = info;
    bounds(codec, width, height, meta.frames.length);
    const canvas = { width, height },
      frames = [];
    codec.timelineOpen(meta.frames.length, !!pack);
    let w, h;
    const color = meta.background ? codec.rgbaPixel(...meta.background) : 0;
    for (;;) {
      const [index, duration, plan, bytes, allocation, before, after] = codec.timelineCursor(
        width,
        height,
        color,
      );
      if (index < 0) break;
      const slot = meta.frames[index];
      const deferred = typeof slot === "function";
      const image = deferred ? await slot() : slot;
      reusable = undefined;
      meta.frames[index] = undefined;
      let data;
      if (plan) {
        data = image.data;
        // A transformed frame must not alter the previous canvas for blending.
        canvas.data = plan === 2 ? data.slice() : undefined;
      } else {
        canvas.data ??= new Uint8Array(bytes);
        data = copyFrame(codec, canvas, image.data, color, allocation, before, after);
      }
      let out = await applyMetadata({ width, height, data }, meta, codec);
      if (mapFrame) out = mapFrame(out);
      w = out.width;
      h = out.height;
      retainFrame(codec, frames, out, duration, pack);
      if (deferred && canvas.data !== image.data && frames.at(-1).data !== image.data)
        reusable = image.data;
    }
    return {
      width: w,
      height: h,
      loop: meta.loop,
      frames,
      ...(color ? { background: meta.background } : {}),
    };
  } catch (e) {
    if (errorKind(e)) throw e;
    throw invalidImage("Invalid animation");
  } finally {
    await source.close();
  }
}

export function* writeAnimation(codec, image, format, encode) {
  const { width, height, loop = 0, background = [0, 0, 0, 0] } = image;
  const frames = image.frames ?? [image];
  valid(Array.isArray(frames));
  bounds(codec, width, height, frames.length);
  const bg =
    Array.isArray(background) && background.length === 4
      ? background.map((v) => (typeof v === "number" ? v : NaN))
      : [];
  const status = codec.sequenceOpen(
    format,
    width,
    height,
    frames.length,
    typeof loop === "number" ? loop : NaN,
    !!image.frames,
    ...bg,
  );
  if (status === -2) throw exceedsLimit("GIF loop count exceeds limit");
  valid(!status);
  function control(n) {
    return new Uint8Array(codec.memory.buffer, codec.writePtr.value, n).slice();
  }
  let size = 0,
    ms = 0;
  for (;;) {
    const [event, ptr, start, end] = codec.sequenceNext(size, ms);
    if (!event) return;
    if (event > 0) {
      yield control(event);
      continue;
    }
    if (event === -3) throw exceedsLimit("GIF frame duration exceeds limit");
    const { data, packed, duration: raw } = frames[codec.timelineIndex.value];
    const duration = codec.sequenceDuration(raw !== undefined, typeof raw === "number" ? raw : NaN);
    if (event === -5) {
      ms = duration;
      continue;
    }
    if (event === -4) {
      new Uint8Array(codec.memory.buffer, ptr, end - start).set(data.subarray(start, end));
      continue;
    }
    const bytes = packed ?? encode({ width, height, data });
    size = bytes.frameSize;
    if (event === -1) continue;

    const n = codec.timelineControl(duration, size);
    valid(n);
    yield control(n);
    if (!packed) yield* bytes;
    else
      for (const part of packed) {
        const address = codec.sequenceBuffer(part.length);
        if (!address) yield part;
        else {
          new Uint8Array(codec.memory.buffer, address, part.length).set(part);
          const length = codec.timelinePart(part.length);
          if (length) yield length < 0 ? part : control(length);
        }
      }
  }
}
async function streamFrames(input, codec, mapFrame, pack) {
  let frame = await firstFrame(input, codec);
  const state = input.storage;
  state.first = undefined;
  const frames = [];
  codec.timelineOpen(0, !!pack);
  let width, height;
  for (;;) {
    const { duration, more } = frame;
    const out = mapFrame ? mapFrame(frame) : frame;
    ({ width, height } = out);
    retainFrame(codec, frames, out, duration, pack);
    if (!more) break;
    frame = await nextFrame(input, codec);
  }
  return { width, height, frames, loop: state.loop };
}
