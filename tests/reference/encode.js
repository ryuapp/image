import { exceedsLimit } from "../../src/js/errors.js";

// Indexes match the internal format ids in dispatch.wat.
export const formats = [undefined, "jpeg", "png", "webp", "avif", "gif"];

// Each span is borrowed until the next pull. A negative pull asks the
// host to restore the original pixels to the shared workspace.
export function* pullChunks(codec, size, load) {
  const { writePtr, memory, writerPull } = codec;
  if (size) yield new Uint8Array(memory.buffer, writePtr.value, size).slice();
  while ((size = writerPull())) {
    if (size < 0) load();
    else yield new Uint8Array(memory.buffer, writePtr.value, size).slice();
  }
}

export function borrowPixels(image, packed, read) {
  // Private transcodes own this workspace until encoding. Any consumer of
  // RGB pixels (ICC, orientation, transforms) materializes them exactly once.
  if (packed) {
    leases.set(image, packed);
    Object.defineProperty(image, "data", {
      enumerable: true,
      configurable: true,
      get() {
        leases.delete(image);
        const data = read();
        Object.defineProperty(image, "data", { value: data, writable: true, enumerable: true });
        return data;
      },
    });
  } else image.data = read();
  return image;
}

const leases = new WeakMap();

export function takeResident(image) {
  const write = leases.get(image);
  if (!write) return 0;
  leases.delete(image);
  delete image.data; // The encoder now owns the workspace behind the getter.
  return write();
}

export function encodeImage(
  codec,
  image,
  { format, quality },
  packed = takeResident(image),
  frame = false,
) {
  let { width, height, data, ptr = 0 } = image;
  const { input, memory } = codec;
  const load = () => new Uint8Array(memory.buffer, input.value, data.byteLength).set(data);
  let frameSize = codec.writerOpen(format, width, height, quality, packed, ptr);
  while (frameSize < 0) {
    if (frameSize === -2) {
      data ??= new Uint8Array(memory.buffer, input.value, codec.pixelBytes(width, height)).slice();
    } else load();
    frameSize = codec.writerResume();
  }
  function* parts() {
    const n = codec.writerFirst(frame);
    if (n < 0) throw exceedsLimit("AVIF dimensions exceed 4096 pixels per side");
    if (!frameSize && !frame && data?.buffer.resizable) data.buffer.resize(0);
    yield* pullChunks(codec, n, load);
  }
  return frameSize ? Object.assign(parts(), { frameSize }) : parts();
}
