import { exceedsLimit, invalidImage } from "../../src/js/errors.js";
import { thumbnail } from "./decoder.js";
import { hdrTables } from "./metadata.js";

export async function decodePng(input, checkSize, codec, meta = {}, grid) {
  const stream = input.pngStream;
  let chunk = new Uint8Array(),
    pos = 0,
    n = 0;
  let width, height, data, small, memory;
  codec.pngBegin();
  try {
    for (;;) {
      const [op, ptr, offset, size, capacity] = codec.pngDrive(n, data?.length);
      n = 0;
      if (!op) {
        while (!(await stream.next()).done) {}
        return small?.image ?? { width, height, data };
      }
      if (op === 4) {
        while (pos === chunk.length) {
          const next = await stream.next();
          if (next.done) throw invalidImage("Truncated image");
          chunk = next.value;
          pos = 0;
        }
        n = Math.min(size, chunk.length - pos);
        new Uint8Array(codec.memory.buffer, ptr, n).set(chunk.subarray(pos, pos + n));
        pos += n;
      } else if (op === 5) input.source?.charge();
      else if (op === 6) {
        width = ptr;
        height = offset;
        checkSize(width, height, codec);
      } else if (op === 9) meta.orientation = ptr;
      else if (op === 7)
        (meta.fields ??= [])[offset] = new Uint8Array(codec.memory.buffer, ptr, size).slice();
      else if (op === 8) {
        const hdr = offset && hdrTables(meta, codec);
        const sink = grid?.(width, height, !!ptr, meta, codec);
        const [dest, grow, length, scratch, mapped] = codec.pngBind(
          !!sink,
          typeof ArrayBuffer.prototype.resize === "function",
          sink?.image.data?.length,
          hdr,
        );
        meta.toneMapped = mapped;
        if (dest < 0) throw exceedsLimit("Adam7 workspace exceeds limit");
        if (dest === 2) await sink.prepare();
        small = dest === 2 ? sink : dest === 3 ? thumbnail(width, height, codec) : null;
        small?.bind(scratch);
        data =
          dest === 1
            ? sink.image.data
            : small
              ? small.image.data
              : new Uint8Array(grow ? new ArrayBuffer(0, { maxByteLength: length }) : length);
      } else {
        if (memory?.buffer !== codec.memory.buffer) memory = new Uint8Array(codec.memory.buffer);
        if (capacity) data.buffer.resize(capacity);
        if (op === 3) memory.set(data.subarray(offset, offset + size), ptr);
        else if (op === 2) {
          const pending = small.row(memory.subarray(ptr, ptr + size), offset);
          if (pending) await pending;
        } else data.set(memory.subarray(ptr, ptr + size), offset);
      }
    }
  } catch (error) {
    await input.abort?.();
    throw error;
  } finally {
    await stream.return();
  }
}
