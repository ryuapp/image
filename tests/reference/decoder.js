import { errorKind, invalidImage, exceedsLimit } from "../../src/js/errors.js";
import { createCodec } from "../codec.ts";
import { streamJpeg } from "./jpeg.js";
import { applyMetadata } from "./metadata.js";
import { decodePng } from "./png.js";
import { readImage } from "./source.js";
import { fits } from "./transform.js";
import { streamWebP } from "./webp.js";

function checkSize(width, height, codec) {
  const kind = codec.rasterClass(width, height);
  if (kind === -2) throw invalidImage("Empty image");
  if (kind) throw exceedsLimit("Image dimensions exceed limit");
}

export function checkCanvas(width, height, codec) {
  const kind = checkSource(width, height, codec);
  if (kind === 2) throw exceedsLimit("Canvas exceeds 16 Mi-pixels");
  return kind;
}

export function fillPixels(codec, data, color, scratch = 0) {
  if (!data.length) return;
  const [ptr, bytes] = codec.solidSpan(scratch, data.length, color);
  const span = new Uint8Array(codec.memory.buffer, ptr, bytes);
  for (let i = 0; i < data.length; i += bytes) data.set(span.subarray(0, data.length - i), i);
}

// A transfer may reserve a larger workspace. Borrow the current view only
// until the next suspension. An owned span must survive the next call.
export function transferFrame(codec, next, canvas, output, source) {
  let memory;
  for (;;) {
    const [op, ptr, offset, size] = next();
    if (!op) return output;
    if (op < 0) throw invalidImage("Invalid GIF palette index");
    if (memory?.buffer !== codec.memory.buffer) memory = new Uint8Array(codec.memory.buffer);
    if (op === 1 || op === 4)
      memory.set((op === 1 ? canvas : source).subarray(offset, offset + size), ptr);
    else if (op === 5) output = memory.slice(ptr, ptr + size);
    else (op === 2 ? output : canvas).set(memory.subarray(ptr, ptr + size), offset);
  }
}

// The timeline admits each frame before retaining pixels or encoded parts.
export function retainFrame(codec, frames, image, duration, pack) {
  const { width, height } = image;
  checkCanvas(width, height, codec);
  const action = codec.timelineAccept(width, height);
  if (action === -1) throw invalidImage("Inconsistent animation dimensions");
  if (action === -2) throw exceedsLimit("Animation exceeds frame budget");
  if (!action) frames.push({ data: image.data, duration });
  else {
    const parts = pack(image);
    frames.push({ packed: Object.assign([...parts], { frameSize: parts.frameSize }), duration });
  }
}

// Retain original rows only for operations needing random access. The
// decoder keeps its bounded Wasm workspace, including progressive scans.
export function canvasGrid(width, height, _alpha, _meta, codec, reuse) {
  if (!checkCanvas(width, height, codec)) return;
  const size = codec.pixelBytes(width, height);
  const data = reuse?.length === size ? reuse : new Uint8Array(size);
  let pos = 0;
  const write = (src) => {
    data.set(src, pos);
    pos += src.length;
  };
  return {
    image: { width, height, data, grid: true },
    prepare() {},
    bind() {},
    row: write,
    write,
  };
}

function checkSource(width, height, codec) {
  const kind = codec.rasterClass(width, height);
  if (kind === -2) throw invalidImage("Empty image");
  if (kind < 0) throw exceedsLimit("Image dimensions exceed input limit");
  return kind;
}

// Accumulate two scanlines in premultiplied space without a full-size RGBA canvas.
export function thumbnail(width, height, codec, external = false) {
  const [w, h, start, length, stride] = codec.previewOpen(width, height, external);
  if (!length) return;
  let top = start;
  const data = new Uint8Array(length);
  function bind(ptr) {
    top = ptr;
  }
  function row(src, y) {
    const memory = new Uint8Array(codec.memory.buffer);
    let ptr = src.byteOffset;
    if (src.buffer !== memory.buffer) {
      ptr = codec.input.value;
      memory.set(src, ptr);
    }
    const index = codec.previewRow(top, ptr, width, height, y, stride);
    if (index < 0) return;
    const pixels = memory.subarray(top, top + stride);
    data.set(pixels, index);
  }
  return {
    row,
    bind,
    image: {
      width: w,
      height: h,
      data,
      sourceWidth: width,
      sourceHeight: height,
    },
  };
}

// Only host stream handles and callbacks cross the asynchronous boundary.
const limits = [checkSize, checkSource, checkCanvas];
const readers = [
  ({ source, meta }, codec, _, { vp8, grid }, target) =>
    source.run(() => streamJpeg(source, checkSource, codec, meta, target, vp8, grid)),
  ({ source, prefix, meta }, codec, limit, { grid }) =>
    decodePng(
      { pngStream: source.parts(prefix), source, abort: source.abort },
      limit,
      codec,
      meta,
      grid,
    ),
  ({ source, meta }, codec, limit, { anim, grid }) =>
    source.run(() => streamWebP(source, codec, limit, anim, meta, grid)),
  (bytes, codec) => bytes.source.run(() => firstFrame(bytes, codec)),
];

export async function decodeImage(bytes, options = {}) {
  const { target, grid } = options;
  // Standalone parallel reads can arrive with the same requested codec.
  let { codec } = options;
  if (!codec?.readerClaim()) {
    codec = createCodec();
    codec.readerClaim();
  }
  try {
    if (bytes instanceof Uint8Array) bytes = await readImage(bytes, codec);
    const { format } = bytes;
    const meta = (bytes.meta ??= {});
    const [action, host, limit, reduce] = codec.readerHost(
      format,
      false,
      target?.trim !== undefined,
      fits.indexOf(target?.fit),
      target?.width,
      target?.height,
      !!grid,
    );
    const image = await readers[host](
      bytes,
      codec,
      limits[limit],
      options,
      reduce ? target : undefined,
    );
    const [finish] = codec.readerFinish(
      action,
      image.grid === true ? 1 : image.grid ? 2 : 0,
      meta.orientation,
      image.width,
      image.height,
    );
    if (!finish) return image;
    if (finish === 2) delete image.grid;
    return await applyMetadata(image, meta, codec);
  } catch (error) {
    if (errorKind(error)) throw error;
    throw invalidImage("Invalid image");
  } finally {
    codec.readerRelease();
  }
}

// The reader owns the continuation. Retained slots are opaque byte buffers
// because a nested stream may borrow the same instance between frames.
export async function nextFrame({ source, storage }, codec) {
  const { slots } = storage;
  codec.frameResume(...storage.checkpoint);
  let n = 0,
    data;
  for (;;) {
    const [op, a, b, c] = codec.frameRead(n);
    if (op === -2) throw exceedsLimit("Animation exceeds frame budget");
    if (op < 0) throw invalidImage("Invalid frame");
    if (!op) {
      const [more, loop] = codec.frameStatus();
      storage.loop = loop;
      if (more) storage.checkpoint = codec.frameSave();
      else storage.canvas = undefined;
      return { width: a, height: b, duration: c, data, more: !!more };
    }
    if (op === 1) await source.record(a, b);
    else if (op === 2) {
      source.charge(b);
      if (!source.ready && !(await source.fill(1))) throw invalidImage("Truncated frame");
      n = await source.fill(Math.min(a, source.ready + source.pending.length));
    } else if (op === 3) slots[c] = new Uint8Array(codec.memory.buffer, a, b).slice();
    else if (op === 4) source.charge(a);
    else if (op === 5) new Uint8Array(codec.memory.buffer, a, slots[b].length).set(slots[b]);
    else if (op === 6) {
      storage.canvas = new Uint8Array(a);
      if (b) fillPixels(codec, storage.canvas, b, c);
    } else {
      const { canvas } = storage;
      data = transferFrame(codec, codec.frameBlit, canvas, a ? canvas.slice() : canvas);
      if (b) data = data.slice();
    }
  }
}

export async function firstFrame(input, codec) {
  if (!input.storage) {
    input.storage = { slots: [], checkpoint: [] };
    input.storage.first = await nextFrame(input, codec);
  }
  return input.storage.first;
}
