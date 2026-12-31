import { errorKind, invalidOption, exceedsLimit } from "./errors.js";
import { Image } from "./index.js";

function number(params, key) {
  const value = params.get(key);
  if (value === null) return undefined;
  if (!value.trim() || !Number.isFinite(Number(value))) throw invalidOption("Invalid " + key);
  return Number(value);
}

// Grouped query values, e.g. border=(color=red,width=2).
function group(params, key) {
  const raw = params.get(key);
  if (raw === null) return;
  if (key === "trim" && raw === "color") return raw;
  if (!raw.startsWith("(") || !raw.endsWith(")")) throw invalidOption("Invalid " + key);
  const options = Object.create(null);
  let start = 1;
  for (let end = 1; end < raw.length; end++) {
    if (end !== raw.length - 1) {
      if (raw[end] !== ",") continue;
      let next = end + 1;
      while (raw[next] >= "a" && raw[next] <= "z") next++;
      if (next === end + 1 || raw[next] !== "=") continue;
    }
    const field = raw.slice(start, end);
    start = end + 1;
    const pos = field.indexOf("=");
    const name = field.slice(0, pos),
      value = field.slice(pos + 1);
    if (pos < 1 || !value || Object.hasOwn(options, name)) throw invalidOption("Invalid " + key);
    options[name] =
      name === "mode" || name === "color" || value.endsWith("p") ? value : Number(value);
  }
  return options;
}

function boolean(params, key) {
  const value = params.get(key);
  if (value === null) return undefined;
  if (value !== "true" && value !== "false") throw invalidOption("Invalid " + key);
  return value === "true";
}

export default {
  async fetch(request) {
    const { pathname, searchParams } = new URL(request.url);
    if (!["/webp", "/jpeg", "/png", "/avif", "/gif", "/jxl"].includes(pathname))
      return new Response("Not found", { status: 404 });
    if (request.method !== "POST")
      return new Response("POST image bytes", { status: 405, headers: { Allow: "POST" } });
    try {
      const length = request.headers.get("content-length");
      if (length !== null) {
        if (!length) throw invalidOption("Invalid Content-Length");
        for (const digit of length)
          if (digit < "0" || digit > "9") throw invalidOption("Invalid Content-Length");
        if (Number(length) > 32 * 1024 ** 2) throw exceedsLimit("Input exceeds 32 MiB");
      }
      if (!request.body) throw invalidOption("Missing image");
      for (const key of [
        "compression",
        "colors",
        "interlace",
        "filter",
        "nearLossless",
        "alphaQuality",
        "method",
        "targetSize",
        "progressive",
        "subsampling",
      ]) {
        if (searchParams.has(key)) throw invalidOption("Unsupported output option: " + key);
      }
      for (const key of [
        "hue",
        "invert",
        "kernel",
        "grayscale",
        "convolve",
        "crop",
        "left",
        "top",
        "cropWidth",
        "cropHeight",
      ]) {
        if (searchParams.has(key)) throw invalidOption("Unsupported transform option: " + key);
      }
      using images = new Image();
      const result = await images
        .input(request.body)
        .transform({
          width: number(searchParams, "width"),
          height: number(searchParams, "height"),
          dpr: number(searchParams, "dpr"),
          gamma: number(searchParams, "gamma"),
          border: group(searchParams, "border"),
          trim: group(searchParams, "trim"),
          fit: searchParams.get("fit") ?? undefined,
          gravity: searchParams.get("gravity") ?? undefined,
          zoom: number(searchParams, "zoom"),
          background: searchParams.get("background") ?? undefined,
          rotate: number(searchParams, "rotate"),
          flip: searchParams.get("flip") ?? undefined,
          brightness: number(searchParams, "brightness"),
          contrast: number(searchParams, "contrast"),
          saturation: number(searchParams, "saturation"),
          blur: number(searchParams, "blur"),
          sharpen: searchParams.get("sharpen")?.startsWith("(")
            ? group(searchParams, "sharpen")
            : number(searchParams, "sharpen"),
        })
        .output({
          animated: boolean(searchParams, "animated"),
          format: pathname.slice(1),
          quality: number(searchParams, "quality"),
        });
      return new Response(result, {
        headers: {
          "Content-Type": "image" + pathname,
          "X-Content-Type-Options": "nosniff",
        },
      });
    } catch (error) {
      const kind = errorKind(error);
      if (kind) {
        if (request.body && !request.body.locked && !request.bodyUsed)
          await request.body.cancel().catch(() => {});
        const status = kind === "limit" ? 413 : kind === "unsupported" ? 415 : 400;
        return new Response(error.message, { status });
      }
      throw error;
    }
  },
};
