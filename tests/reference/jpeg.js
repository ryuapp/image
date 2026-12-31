import { unsupportedEncoding, exceedsLimit } from "../../src/js/errors.js";
import { borrowPixels } from "./encode.js";
import { fits } from "./transform.js";
// JPEG T.81, sequential and progressive DCT.

function check(ok) {
  if (!ok) throw new Error("Invalid JPEG");
}

function render(codec, image) {
  const packed = codec.testJpegSurface();
  return borrowPixels(image, packed ? codec.jpegPack : undefined, () => {
    const [start, length] = codec.testRenderJpeg();
    return new Uint8Array(codec.transport.buffer, start, length).slice();
  });
}

export async function streamJpeg(source, checkSource, codec, meta, target, vp8, grid) {
  // info() releases the instance, so only retain a snapshot of header data.
  const header = source.checkpoint;
  const base = codec.input.value;
  if (header) {
    codec.prepare(header.length);
    new Uint8Array(codec.memory.buffer, base, header.length).set(header);
  }
  codec.jpegBegin(header?.length);
  delete source.checkpoint;
  let frame, sink;
  const scans = [];
  for (;;) {
    const [action, n, marker, length] = codec.jpegStep(source.pending.length);
    if (action === 8) source.charge(n);
    else if (action === 9) check((await source.fill(n)) === n);
    else if (action === 10) await source.fill(n);
    else if (action === 11) scans.push(new Uint8Array(codec.memory.buffer).slice(n, marker));
    else if (action === 12) {
      if (sink) await sink.prepare();
      else frame.data = new Uint8Array(n);
    } else if (action === 13) {
      const strip = new Uint8Array(codec.memory.buffer, n, length);
      if (sink) await sink.write(strip);
      else frame.data.set(strip, marker);
    } else if (action === 14) new Uint8Array(codec.memory.buffer, n, length).set(scans[marker]);
    else if (action === 5) meta.orientation ??= n;
    else if (action === 6) {
      (meta.parts ??= []).push({
        tag: marker,
        data: new Uint8Array(codec.memory.buffer, n, length).slice(),
      });
    } else if (action === 7 || action === 15) {
      check(frame);
      return action === 15 ? render(codec, frame) : (sink?.image ?? frame);
    } else if (action === 1) {
      const w = marker,
        h = length;
      checkSource(w, h, codec);
      meta.cmyk = !!n;
      sink = grid?.(w, h, false, meta, codec);
      const [status, width, height, sourceWidth, sourceHeight] = codec.jpegBind(
        !!sink,
        target?.width,
        target?.height,
        fits.indexOf(target?.fit),
        target?.rotate,
        meta.orientation,
        vp8,
      );
      if (status < 0) throw exceedsLimit("JPEG workspace exceeds limit");
      frame = sourceWidth ? { width, height, sourceWidth, sourceHeight } : { width, height };
    } else {
      if (action === -4) throw exceedsLimit("JPEG workspace exceeds limit");
      if (action === -2) throw exceedsLimit("Too many JPEG scans");
      throw unsupportedEncoding(action === -1 ? 0 : -marker - 1);
    }
  }
}
