import { crc32, deflateSync } from "node:zlib";

import { type Bytes, type ByteStream, type Pixels } from "./bytes.ts";
import { createCodec } from "./codec.ts";
import { isAnimation, readAnimation, writeAnimation } from "./reference/animation.js";
import { decodeImage } from "./reference/decoder.js";
// Test-only adapters invoke individual kernels independently of the stream engine.
import { encodeImage, formats } from "./reference/encode.js";
import { readImage } from "./reference/source.js";

interface Animation {
  width: number;
  height: number;
  background?: number[];
  loop?: number;
  frames: { data: Bytes; duration?: number }[];
}
export type Fixture = Pixels | Animation;

export function collect(parts: Iterable<Uint8Array>) {
  return new Uint8Array(Buffer.concat([...parts]));
}

export function encodePng(
  codec: ReturnType<typeof createCodec>,
  width: number,
  height: number,
  data: Uint8Array,
) {
  return encodeImage(
    codec,
    { width, height, data },
    { format: formats.indexOf("png"), quality: 85 },
  );
}
export function encodeJpeg(
  codec: ReturnType<typeof createCodec>,
  width: number,
  height: number,
  data: Uint8Array,
  quality: number,
) {
  return encodeImage(codec, { width, height, data }, { format: formats.indexOf("jpeg"), quality });
}

export function fixture(image: Fixture, { format = "webp", quality = 85 } = {}) {
  const codec = createCodec();
  const kind = formats.indexOf(format.startsWith("image/") ? format.slice(6) : format);
  const encode = (frame: Pixels) =>
    encodeImage(codec, frame, { format: kind, quality }, 0, "frames" in image);
  return collect("frames" in image ? writeAnimation(codec, image, kind, encode) : encode(image));
}

export function readPixels(
  input: ByteStream,
  options: { animated: true },
): Promise<Omit<Animation, "frames"> & { frames: { data: Bytes; duration: number }[] }>;
export function readPixels(input: ByteStream, options?: { animated?: false }): Promise<Pixels>;
export async function readPixels(input: ByteStream, { animated = false } = {}) {
  const codec = createCodec();
  const bytes = await readImage(input, codec);
  if (animated) {
    if (!(await isAnimation(bytes, codec))) throw new TypeError("Expected an animation");
    return readAnimation(bytes, codec);
  }
  return decodeImage(bytes, { codec, anim: false });
}

// Independent, unfiltered PNG rows for HDR and packed input fixtures.
interface PngSamples {
  color: number;
  depth?: number;
  palette?: Uint8Array;
  trns?: Uint8Array;
  cicp?: Uint8Array;
  mdcv?: Uint8Array;
  clli?: Uint8Array;
}

export function samplePng(
  { width, height, data }: Pixels,
  { color, depth = 8, palette, trns, cicp, mdcv, clli }: PngSamples,
) {
  const header = Buffer.alloc(13);
  header.writeUInt32BE(width);
  header.writeUInt32BE(height, 4);
  header[8] = depth;
  header[9] = color;
  const row = data.length / height;
  const rows = Buffer.alloc(data.length + height);
  for (let y = 0; y < height; y++)
    rows.set(data.subarray(y * row, (y + 1) * row), y * (row + 1) + 1);
  const parts = [Buffer.from("89504e470d0a1a0a", "hex")];
  for (const [type, bytes] of Object.entries({
    IHDR: header,
    cICP: cicp,
    mDCV: mdcv,
    cLLI: clli,
    PLTE: palette,
    tRNS: trns,
    IDAT: deflateSync(rows),
    IEND: Buffer.alloc(0),
  })) {
    if (!bytes) continue;
    const part = Buffer.alloc(bytes.length + 12);
    part.writeUInt32BE(bytes.length);
    part.write(type, 4);
    part.set(bytes, 8);
    part.writeUInt32BE(crc32(part.subarray(4, -4)), part.length - 4);
    parts.push(part);
  }
  return Buffer.concat(parts);
}

// Independent JPEG with long AC scans. Use the same coefficients
// for SOF0 and SOF2 so refill tests can compare the two decode paths.
export function scanJpeg(
  width: number,
  height: number,
  progressive = true,
  components: 1 | 3 | 4 = 1,
) {
  const ids = Array.from({ length: components }, (_, index) => index + 1);
  const parts = [Buffer.from([255, 216])];
  function marker(id: number, ...payload: number[]) {
    const n = payload.length + 2;
    parts.push(Buffer.from([255, id, n >> 8, n & 255, ...payload]));
  }
  marker(219, 0, ...Array(64).fill(4));
  marker(
    progressive ? 194 : 192,
    8,
    height >> 8,
    height & 255,
    width >> 8,
    width & 255,
    components,
    ...ids.flatMap((id) => [id, 17, 0]),
  );
  const blocks = Math.ceil(width / 8) * Math.ceil(height / 8);
  const counts = [1, ...Array(15).fill(0)];
  marker(196, 0, ...counts, 0, 16, ...counts, 4);
  function scan(planes: number[], start: number, end: number, bits: string) {
    marker(218, planes.length, ...planes.flatMap((id) => [id, 0]), start, end, 0);
    const data = bits.repeat(blocks * planes.length);
    const bytes = Buffer.alloc(Math.ceil(data.length / 8));
    for (let i = 0; i < bytes.length; i++)
      bytes[i] = Number.parseInt(data.slice(i * 8, i * 8 + 8).padEnd(8, "1"), 2);
    parts.push(bytes);
  }
  const ac = "01000".repeat(63);
  if (progressive) {
    scan(ids, 0, 0, "0");
    for (const id of ids) scan([id], 1, 63, ac);
  } else scan(ids, 0, 63, "0" + ac);
  parts.push(Buffer.from([255, 217]));
  return Buffer.concat(parts);
}
