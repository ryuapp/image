import source imageModule from "../dist/wat-unit.wasm";

type Codec = {
  transport: WebAssembly.Memory;
  channel: WebAssembly.Memory;
  streamSpan(): [number, number, number];
  memory: WebAssembly.Memory;
  input: WebAssembly.Global<"i32">;
  output: WebAssembly.Global<"i32">;
  writePtr: WebAssembly.Global<"i32">;
  width: WebAssembly.Global<"i32">;
  height: WebAssembly.Global<"i32">;
  inflateInput: WebAssembly.Global<"i32">;
  inflateOutput: WebAssembly.Global<"i32">;
  inflateKeep: WebAssembly.Global<"i32">;
  inflateStart(): void;
  inflateStep(size: number, final: number): number;
  pngGap: WebAssembly.Global<"i32">;
  prepare(bytes: number): void;
  rgbaPixel(r: number, g: number, b: number, a: number): number;
  frameOpen(
    width: number,
    height: number,
    x: number,
    y: number,
    w: number,
    h: number,
    blend: boolean,
    dispose: number,
    color: number,
    first: boolean,
  ): [number, number, number];
  alignPoint(space: number, gravity: number): number;
  fitPlan(
    w: number,
    h: number,
    tw: number,
    th: number,
    crop: number,
    limit: number,
    gx: number,
    gy: number,
  ): [number, number, number, number, number, number];
  convert(size: number, maxW: number, maxH: number, format: number, quality: number): number;
  crcInit(): void;
  crcUpdate(crc: number, offset: number, length: number): number;
  deflate(src: number, size: number): number;
  inflate(size: number, expected: number): number;
  encodeAvif(width: number, height: number, quality: number): number;
  encodeVP8(w: number, h: number, q: number, detailed: number, packed: number): number;
  testJpegScanPlanes(): number;
  jpegIDCT(p: number, blocks: number, shift: number, cols: number): void;
  testJpegSurface(): number;
  testJpegLayout: WebAssembly.Global<"i32">;
  jpegRender(
    dst: number,
    w: number,
    h: number,
    count: number,
    transform: number,
    adobe: number,
    layout: number,
    y: number,
  ): void;
  jpegScan(
    pos: number,
    size: number,
    cols: number,
    rows: number,
    count: number,
    interval: number,
    start: number,
    end: number,
    high: number,
    low: number,
    precision: number,
    resume: number,
    more: number,
  ): number;
  pngChannels(p: number, bytes: number): number;
  pngDeflate(size: number): number;
  pngFilter(stride: number, h: number, step: number, filter: number): number;
  pngGrayDepth(p: number, bytes: number): number;
  pngPack(w: number, h: number, n: number, depth: number, gray: number): void;
  pngRow(
    row: number,
    prev: number,
    bytes: number,
    stride: number,
    dst: number,
    count: number,
    step: number,
    type: number,
    depth: number,
    channels: number,
    colors: number,
    tr: number,
    tg: number,
    tb: number,
  ): void;
  resize(
    dst: number,
    w: number,
    h: number,
    sw: number,
    sh: number,
    width: number,
    height: number,
    ox: number,
    oy: number,
  ): void;
  smartOffset(w: number, h: number, vertical: number, len: number, size: number): number;
};

export function createCodec(): Codec {
  // oxlint-disable-next-line typescript/no-unsafe-type-assertion -- Wasm exports have no signature information in lib.dom.
  return new WebAssembly.Instance(imageModule).exports as Codec;
}
