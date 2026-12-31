import { Image, type Format, type ImageTransformer } from "@ryuapp/image";

using images = new Image();
declare const source: ReadableStream<Uint8Array>;
const pipeline: ImageTransformer = images.input(source);
const gif: Format = "gif";
await images.input(source).output({ format: gif, animated: true });
// @ts-expect-error Input has a fixed byte limit.
images.input(source, { maxBytes: 1024 });
// @ts-expect-error Only short format names are accepted.
await pipeline.output({ format: "image/webp" });
const info = await pipeline.info();
const { format }: { format: Format } = info;
// @ts-expect-error Header inspection cannot report the full encoded length.
export type FileSize = typeof info.fileSize;
// @ts-expect-error Inspection belongs to the pipeline.
images.info(source);
// @ts-expect-error Raw pixel APIs are not exposed.
images.decode(source);
// @ts-expect-error Raw pixel APIs are not exposed.
images.encode({});
await images.input(source).output({ format: "avif", animated: false });
pipeline.transform({ width: 320, height: 180, fit: "aspect-crop", gravity: "auto" });
pipeline.transform({ width: 640, fit: "scale-up" });
pipeline.transform({ blur: 250, sharpen: { mode: "box", amount: 2 } });
pipeline.transform({ sharpen: { mode: "gaussian", amount: 1, sigma: 1.5, threshold: 8 } });
// @ts-expect-error Gaussian sharpening requires sigma.
pipeline.transform({ sharpen: { mode: "gaussian", amount: 1 } });
// @ts-expect-error Named corners are unsupported.
pipeline.transform({ gravity: "top-left" });
const stamp = images.input(source).transform({ trim: "color", gamma: 0.8, dpr: 2 });
pipeline
  .transform({
    width: 300,
    height: 200,
    fit: "squeeze",
    border: { width: "10p", color: "#fff" },
    trim: { mode: "area", top: 2, left: "5p" },
  })
  .draw(stamp, { right: 0, bottom: 0, repeat: "x", composite: "atop" });
// @ts-expect-error Unknown compositing operator.
pipeline.draw(source, { composite: "multiply" });
pipeline.transform({ width: 1280 }).draw(source, { opacity: 0.5 });
export const response = new Response(await pipeline.output({ format, animated: false }));
// @ts-expect-error Input is stream-only.
images.input(new Uint8Array(4));
// @ts-expect-error The stream API does not expose codec-specific knobs.
await pipeline.output({ format: "png", png: { filter: 1 } });
// @ts-expect-error The buffered conversion shortcut was removed.
images.optimize(source);

// @ts-expect-error Use trim for a rectangular selection.
pipeline.transform({ crop: { left: 10 } });
// @ts-expect-error Resampling is automatic.
pipeline.transform({ kernel: "auto" });
// @ts-expect-error Use saturation: 0.
pipeline.transform({ grayscale: true });
// @ts-expect-error Custom convolution is not supported.
pipeline.transform({ convolve: [0, 0, 0, 0, 1, 0, 0, 0, 0] });
// @ts-expect-error Hue rotation is not supported.
pipeline.transform({ hue: 90 });
// @ts-expect-error Color inversion is not supported.
pipeline.transform({ invert: true });
