import {
  exceedsLimit,
  invalidImage,
  invalidOption,
  unsupportedFormat,
} from "../../src/js/errors.js";

// One upstream chunk plus a bounded lookahead window. Never retain a list
// of tiny network views. Callers consume lookahead before the next refill.
export class Source {
  static open(input) {
    if (input instanceof ArrayBuffer) input = new Uint8Array(input);
    if (input instanceof Uint8Array) return new Source(input);
    if (!input?.getReader)
      throw new TypeError("Expected Uint8Array, ArrayBuffer or ReadableStream");
    // Acquire the reader only on the first pull. Returning an unstarted
    // async generator does not execute its finally block.
    const source = new Source();
    source.chunks = readChunks(input, source);
    source.abort = () => {
      // Cancellation immediately settles pending reads, but its completion
      // can depend on a different consumer of a tee'd input.
      (source.reader ?? input).cancel().catch(() => {});
    };
    return source;
  }

  // Header inspection pauses between reads. Keep the window, the unused
  // part of the current chunk and the generator's byte budget intact.
  pause() {
    this.reader?.releaseLock();
    this.reader = undefined;
  }

  async close() {
    await this.chunks?.return();
  }

  charge(units) {
    const token = this.codec.inputCharge(this.budget.token, units);
    if (token < 0) throw exceedsLimit("Image exceeds parsing budget");
    this.budget.token = token;
  }

  checkLength(n) {
    if (n > this.limit) throw exceedsLimit("Input exceeds 32 MiB");
  }

  constructor(input, budget = {}) {
    this.budget = budget;
    const bytes = input instanceof Uint8Array;
    this.chunks = bytes ? null : input;
    this.pending = bytes ? input : new Uint8Array();
  }

  // info() may resume on a different instance. Park only unread bytes.
  detach() {
    if (!this.codec) return;
    this.saved = this.view(this.ready).slice();
    this.codec = undefined;
  }

  bind(codec) {
    this.codec = codec;
    this.limit = codec.inputLimit.value;
    this.checkLength(this.pending.length);
    codec.inputOpen(this.saved?.length ?? 0);
    if (this.saved) {
      this.view(this.saved.length).set(this.saved);
      this.saved = undefined;
    }
    return this;
  }

  get ready() {
    return this.codec?.inputReady() ?? 0;
  }

  view(n) {
    return new Uint8Array(this.codec.ioMemory.buffer, this.codec.inputHead(), n);
  }

  drop(n) {
    this.codec.inputDrop(n);
  }

  async run(decode) {
    try {
      const image = await decode();
      await this.finish();
      return image;
    } finally {
      await this.close();
    }
  }

  async transfer(n, dst, offset = 0) {
    let copied = 0;
    while (copied < n) {
      if (!this.pending.length) {
        if (!this.chunks) break;
        const { done, value } = await this.chunks.next();
        if (done) break;
        this.pending = value;
      }
      const count = Math.min(this.pending.length, n - copied);
      if (dst) dst.set(this.pending.subarray(0, count), offset + copied);
      this.pending = this.pending.subarray(count);
      copied += count;
    }
    return copied;
  }

  async fill(n) {
    const ready = this.ready;
    if (ready < n) {
      const at = this.codec.inputReserve(n);
      const dst = new Uint8Array(this.codec.ioMemory.buffer, at, n - ready);
      this.codec.inputCommit(await this.transfer(dst.length, dst));
    }
    return Math.min(this.ready, n);
  }

  async record(n, offset = 0) {
    if (this.ready < n && (await this.fill(n)) !== n) throw invalidImage("Truncated record");
    return this.codec.decoderTake(n, offset);
  }

  async peek(n) {
    return this.view(await this.fill(n));
  }

  consume(n, dst, offset = 0) {
    this.checkLength(n);
    const count = Math.min(n, this.ready);
    if (count) {
      if (dst) dst.set(this.view(count), offset);
      this.drop(count);
    }
    if (count === n) return;
    if (!this.chunks) {
      const left = n - count;
      if (left > this.pending.length) throw invalidImage("Truncated image");
      if (dst) dst.set(this.pending.subarray(0, left), offset + count);
      this.pending = this.pending.subarray(left);
      return;
    }
    return this.transfer(n - count, dst, offset + count).then((copied) => {
      if (copied !== n - count) throw invalidImage("Truncated image");
    });
  }

  async take(n) {
    this.checkLength(n);
    if (!this.chunks && !this.ready) {
      if (n > this.pending.length) throw invalidImage("Truncated image");
      const part = this.pending.subarray(0, n);
      this.pending = this.pending.subarray(n);
      return part;
    }
    const bytes = new Uint8Array(n);
    await this.consume(n, bytes);
    return bytes;
  }

  async finish() {
    if (!this.chunks) return;
    while (!(await this.chunks.next()).done) {
      // Drain trailing data under the same byte limit.
    }
  }

  async *parts(prefix) {
    try {
      if (prefix) yield* prefix;
      if (this.saved?.length) yield this.saved;
      if (this.ready) yield this.view(this.ready);
      if (this.pending.length) yield this.pending;
      if (this.chunks) yield* this.chunks;
    } finally {
      await this.close();
    }
  }
}

async function* readChunks(input, source) {
  let size = 0,
    empty = 0,
    done = false;
  try {
    for (;;) {
      source.reader ??= input.getReader();
      const chunk = await source.reader.read();
      if (chunk.done) {
        done = true;
        return;
      }
      if (!(chunk.value instanceof Uint8Array)) throw invalidOption("Expected a byte stream");
      if (!chunk.value.length) {
        if (++empty > 64) throw invalidImage("Too many empty chunks");
        continue;
      }
      empty = 0;
      size += chunk.value.byteLength;
      source.checkLength(size);
      yield chunk.value;
    }
  } finally {
    // A tee's cancellation promise may wait for its other branch.
    if (!done) source.abort();
    source.pause();
  }
}

export async function readImage(input, codec, inspect = false) {
  const source = Source.open(input).bind(codec);
  try {
    await source.fill(codec.inputPrefix.value);
    const format = codec.inputKind();
    if (format) return { source, format };
    if (!inspect) await source.finish();
    throw unsupportedFormat("Expected PNG, JPEG, WebP or GIF");
  } catch (e) {
    await source.close();
    throw e;
  }
}
