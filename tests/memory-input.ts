import { crc32, deflateSync } from "node:zlib";

import type { Bytes } from "./bytes.ts";

function chunk(name: string, bytes: Bytes) {
  const out = Buffer.alloc(bytes.length + 12);
  out.writeUInt32BE(bytes.length);
  out.write(name, 4);
  out.set(bytes, 8);
  out.writeUInt32BE(crc32(out.subarray(4, -4)), out.length - 4);
  return out;
}

// RGB noise fits the full pixel budget. Pad to the compressed byte limit.
export function makeInput(width: number, height: number, pad: boolean) {
  const header = Buffer.alloc(13);
  header.writeUInt32BE(width);
  header.writeUInt32BE(height, 4);
  header.set([8, 2], 8);
  const rows = Buffer.alloc((width * 3 + 1) * height);
  let state = 123456789;
  for (let i = 0; i < rows.length; i++) {
    state ^= state << 13;
    state ^= state >>> 17;
    state ^= state << 5;
    if (i % (width * 3 + 1)) rows[i] = state;
  }
  const parts = [
    Buffer.from("89504e470d0a1a0a", "hex"),
    chunk("IHDR", header),
    chunk("IDAT", deflateSync(rows, { level: 0 })),
    chunk("IEND", Buffer.alloc(0)),
  ];
  if (pad)
    parts.splice(
      2,
      0,
      chunk("paDd", Buffer.alloc(32 * 1024 * 1024 - 12 - parts.reduce((n, b) => n + b.length, 0))),
    );
  return Buffer.concat(parts);
}
