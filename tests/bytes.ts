export type Bytes = Uint8Array<ArrayBuffer>;
export type ByteStream = ReadableStream<Bytes>;
export interface Pixels {
  width: number;
  height: number;
  data: Bytes;
}

export function byteStream(input: BodyInit): ByteStream {
  const { body } = new Response(input);
  if (!body) throw new Error("Expected a response body");
  return body;
}

// Dax permits shared buffers, but Web APIs require an ArrayBuffer-backed view.
export function asBytes(bytes: Uint8Array): Bytes {
  return bytes.buffer instanceof ArrayBuffer
    ? new Uint8Array(bytes.buffer, bytes.byteOffset, bytes.byteLength)
    : bytes.slice();
}
