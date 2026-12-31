// The returned spans are borrowed until the next transfer.
export async function* inflate(chunks, codec, collect = false) {
  codec.inflateOpen(collect);
  function* transfer(part) {
    let pos = 0;
    for (;;) {
      const [n, ptr] = codec.inflateTransfer(part ? part.length - pos : 0, !part);
      if (!n) return;
      const span = new Uint8Array(codec.memory.buffer, ptr, Math.abs(n));
      if (n < 0) yield span;
      else {
        span.set(part.subarray(pos, pos + n));
        pos += n;
      }
    }
  }
  for await (const part of chunks) yield* transfer(part);
  yield* transfer();
}
