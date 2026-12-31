import {
  exceedsLimit,
  invalidImage,
  invalidOption,
  unsupportedEncoding,
  unsupportedFormat,
} from "./errors.js";
import { stepBytes } from "./options.js";

export const formats = [undefined, "jpeg", "png", "webp", "avif", "gif", "jxl"];
const empty = new Uint8Array();
const windowBytes = 57344;
class Input {
  pending = empty;
  saved = empty;
  total = 0;
  done = false;
  constructor(stream, limit) {
    this.stream = stream;
    this.limit = limit;
  }
  pause() {
    this.reader?.releaseLock();
    this.reader = undefined;
  }
  close() {
    if (!this.done) (this.reader ?? this.stream).cancel().catch(() => {});
    this.pause();
  }
  accept({ value, done }, drain) {
    if (done) {
      this.done = true;
      this.pause();
      return;
    }
    if (!(value instanceof Uint8Array)) throw invalidOption("Expected a byte stream");
    this.total += value.length;
    if (this.total > this.limit) throw exceedsLimit("Input exceeds 32 MiB");
    this.pending = drain ? empty : value;
  }
  supply(target) {
    // Replay unread inspection bytes before the rest of the source chunk.
    const replay = this.saved.length !== 0;
    const bytes = replay ? this.saved : this.pending;
    const n = Math.min(bytes.length, windowBytes);
    target.set(n === bytes.length ? bytes : bytes.subarray(0, n));
    const rest = n === bytes.length ? empty : bytes.subarray(n);
    if (replay) this.saved = rest;
    else this.pending = rest;
    return n;
  }
}
function inspect(source, codec) {
  const [format, width, height, token, p, n, q, remaining] = codec.streamInfo();
  const bytes = new Uint8Array(codec.transport.buffer);
  source.token = token;
  source.format = format;
  if (n) source.checkpoint = bytes.slice(p, p + n);
  source.saved = bytes.slice(q, q + remaining);
  source.pause();
  return { bytes: source, info: { format: formats[format], width, height } };
}

function failure(code, format) {
  if (code >= 20 && code <= 23) return unsupportedEncoding(code - 20);
  if (code === 8) return unsupportedFormat("Expected PNG, JPEG, WebP or GIF");
  if (code === 12)
    return invalidOption("Use animated: false for " + formats[format].toUpperCase() + " output");
  if (code === 15) return invalidOption("Crop outside image");
  const message = {
    2: "Image workspace exceeds limit",
    3: "Image exceeds parsing budget",
    4: "Image dimensions exceed input limit",
    5: "Canvas exceeds 16 Mi-pixels",
    6: "Input exceeds 32 MiB",
    7: "AVIF dimensions exceed limit",
    9: "JPEG workspace exceeds limit",
    10: "Too many JPEG scans",
    11: "Adam7 workspace exceeds limit",
    13: "Animation exceeds frame budget",
    14: "Output dimensions exceed limit",
    16: "Resize window exceeds workspace",
    17: "Large orientation transform exceeds limit",
    18: "Rotation exceeds 16 Mi-pixels",
    19: "WebP mode partition exceeds limit",
    24: "GIF loop count exceeds limit",
    25: "GIF frame duration exceeds limit",
  }[code];
  return message ? exceedsLimit(message) : invalidImage("Invalid image");
}

// Header, options and an opaque inspection checkpoint. No image data is
// accessed through this view after handing the records to the engine.
function open(codec, jobs) {
  let total = 0;
  for (const job of jobs) {
    job.size =
      64 + job.records.byteLength + 8 * Math.ceil((job.source.checkpoint?.length ?? 0) / 8);
    total += job.size;
  }
  const at = codec.streamOpen(jobs.length, total);
  const buffer = codec.transport.buffer;
  const values = new Float64Array(buffer, at, total / 8);
  const bytes = new Uint8Array(buffer, at, total);
  let i = 0;
  for (const { format, quality, animated, records, source, size } of jobs) {
    values.set(
      [
        format,
        quality,
        Number(animated),
        records.byteLength / stepBytes,
        source.format,
        source.token,
        source.checkpoint?.length,
      ],
      i,
    );
    const pos = i * 8 + 64;
    bytes.set(records, pos);
    if (source.checkpoint) bytes.set(source.checkpoint, pos + records.byteLength);
    i += size / 8;
  }
}

export async function outputStream(codec, jobs, release) {
  let inputView = empty;
  let closed = false,
    ready = false,
    active;
  const close = () => {
    if (closed) return;
    closed = true;
    for (const job of jobs) job.source?.close();
    codec.streamClose();
    release();
  };
  const isOpen = () => !closed;
  const pump = async () => {
    while (isOpen()) {
      let state;
      try {
        state = codec.streamStep();
      } catch (error) {
        if (!(error instanceof WebAssembly.RuntimeError)) throw error;
        if (codec.streamRecover()) continue;
        throw failure(codec.streamError(), jobs.at(-1).format);
      }
      if (state === 2) return true;
      if (state === 3) return false;
      const source = jobs[codec.streamIndex()].source;
      const drain = state === 4;
      let skipped = 0;
      if (drain) {
        source.saved = empty;
        source.pending = empty;
      }
      while (!source.done && !source.saved.length && !source.pending.length) {
        source.reader ??= source.stream.getReader();
        const chunk = await source.reader.read();
        if (closed) return false;
        source.accept(chunk, drain);
        if (chunk.value?.length) skipped = 0;
        else if (!source.done && ++skipped > 64) throw invalidImage("Too many empty chunks");
      }
      // Growing the row plan can replace the channel buffer.
      const buffer = codec.channel.buffer;
      if (inputView.buffer !== buffer) inputView = new Uint8Array(buffer, 0, windowBytes);
      codec.streamSupply(drain ? 0 : source.supply(inputView), source.done);
    }
    return false;
  };
  try {
    for (const job of jobs)
      job.source =
        job.input instanceof ReadableStream
          ? new Input(job.input, codec.inputLimit.value)
          : await job.input;
    open(codec, jobs);
    ready = await pump();
    if (jobs[0].format === -1) {
      const info = inspect(jobs[0].source, codec);
      codec.streamClose();
      release();
      return info;
    }
    return new ReadableStream(
      {
        async pull(controller) {
          try {
            if (!ready && !(await (active = pump()))) {
              if (!closed) controller.close();
              close();
              return;
            }
            ready = false;
            const [ptr, n, resident] = codec.streamSpan();
            controller.enqueue(
              new Uint8Array((resident ? codec.memory : codec.transport).buffer, ptr, n).slice(),
            );
            codec.streamAccept();
          } catch (error) {
            close();
            throw error;
          }
        },
        cancel() {
          close();
          return active?.catch(() => {});
        },
      },
      { highWaterMark: 0 },
    );
  } catch (error) {
    close();
    throw error;
  }
}
