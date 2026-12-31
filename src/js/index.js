/// <reference lib="esnext.modulesource" />
import { invalidOption } from "./errors.js";
import imageModule from "./module.js";
import { drawRecord, stepBytes, transformOptions, transformRecord } from "./options.js";
import { formats, outputStream } from "./stream.js";

const pipelines = new WeakMap();

function describe(codec, jobs, input, steps, format, quality, animated) {
  const records = new Uint8Array(steps.length * stepBytes);
  steps.forEach((step, index) => {
    const view = new DataView(records.buffer, index * stepBytes, stepBytes);
    if (!step.overlay) return transformRecord(view, codec, step.options);
    const child = pipelines.get(step.overlay)?.() ?? { input: step.overlay, steps: [] };
    const id = describe(codec, jobs, child.input, child.steps, 0, quality, false);
    drawRecord(view, id, step.options);
  });
  return jobs.push({ input, records, format, quality, animated });
}

function requireStream(input) {
  if (!(input instanceof ReadableStream)) throw new TypeError("Expected a ReadableStream");
}

export class Image {
  #instance = new WebAssembly.Instance(imageModule);
  #disposed = false;

  [Symbol.dispose]() {
    this.#disposed = true;
    // A returned Response may start pulling after its handler has returned.
    if (!this.#instance?.exports.engineState()) this.#instance = null;
  }

  #assertOpen() {
    if (this.#disposed) throw new ReferenceError("Image has been disposed");
  }

  input(input) {
    if (arguments.length > 1) throw invalidOption("Unsupported input option");
    this.#assertOpen();
    requireStream(input);
    const owner = this;
    const steps = [];
    let preview,
      prepared,
      started = false;
    const info = async () => {
      this.#assertOpen();
      if (!preview && started) throw new TypeError("Output already started");
      preview ??= this.#stream(input, { format: -1 }, []).then((result) => {
        prepared = result.bytes;
        return result.info;
      });
      return { ...(await preview) };
    };
    const begin = () => {
      if (started) throw new TypeError("Output already started");
      started = true;
      return preview
        ? preview.then(() => {
            const bytes = prepared;
            prepared = undefined;
            return bytes;
          })
        : input;
    };
    const output = async ({ format, quality, animated, ...other } = {}) => {
      this.#assertOpen();
      if (!format) throw invalidOption("Missing format");
      if (Object.keys(other).length) throw invalidOption("Unsupported output option");
      if (started) throw new TypeError("Output already started");
      this.#validate(format, quality);
      if (animated !== undefined && typeof animated !== "boolean")
        throw invalidOption("Invalid animated option");
      const snapshot = steps.slice();
      const source = begin();
      return this.#stream(source, { format: formats.indexOf(format), quality, animated }, snapshot);
    };
    const pipeline = {
      info,
      transform(options) {
        owner.#assertOpen();
        steps.push({ options: transformOptions(owner.#instance.exports, options) });
        return this;
      },
      draw(overlay, options = {}) {
        owner.#assertOpen();
        if (!pipelines.has(overlay)) requireStream(overlay);
        if (overlay === pipeline) throw new TypeError("Cannot draw a pipeline on itself");
        steps.push({ overlay, options: { ...options } });
        return this;
      },
      output,
    };
    pipelines.set(pipeline, () => {
      owner.#assertOpen();
      const source = begin();
      const snapshot = steps.slice();
      return { input: source, steps: snapshot };
    });
    return pipeline;
  }

  #validate(format, quality) {
    if (!formats.includes(format)) throw invalidOption("Unsupported output format");
    if (quality !== undefined && (!Number.isFinite(quality) || quality < 0 || quality > 100))
      throw invalidOption("quality must be a number from 0 to 100");
  }

  async #stream(input, options, steps) {
    const codec = this.#instance.exports;
    if (codec.engineState()) return new Image().#stream(input, options, steps);
    const jobs = [];
    describe(
      codec,
      jobs,
      input,
      steps,
      options.format,
      options.quality ?? codec.defaultQuality.value,
      options.animated ?? true,
    );
    codec.streamClaim();
    return outputStream(codec, jobs, () => {
      if (this.#disposed) this.#instance = null;
    });
  }
}
