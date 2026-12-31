import { invalidOption, exceedsLimit } from "../../src/js/errors.js";
import { checkCanvas } from "./decoder.js";

function stage(codec, data) {
  codec.prepare(data.length);
  const src = codec.input.value;
  new Uint8Array(codec.memory.buffer, src, data.length).set(data);
  return src;
}

// Synchronous Wasm kernels yield only for a transfer to or from an external buffer.
function raster(codec, next, data, out, overlay) {
  for (;;) {
    const [id, ptr, offset, bytes, pitch, rows, stride] = next();
    if (!id) return;
    if (id === -2) throw exceedsLimit("Resize window exceeds workspace");
    const memory = new Uint8Array(codec.memory.buffer);
    if (id < 0) transferRows(out, offset, pitch, memory, ptr, stride || bytes, bytes, rows);
    else transferRows(memory, ptr, bytes, id === 1 ? data : overlay, offset, pitch, bytes, rows);
  }
}

export function orient(codec, image, rotate, flip, exif) {
  const { width: w, height: h, data } = image;
  const [width, height, sourceWidth, sourceHeight] = codec.rotateOpen(
    w,
    h,
    [0, 90, 180, 270].indexOf(rotate),
    [undefined, "h", "v", "hv"].indexOf(flip),
    exif,
    image.sourceWidth,
    image.sourceHeight,
  );
  const out = new Uint8Array(data.length);
  raster(codec, codec.rotateSpan, data, out);
  return { ...(sourceWidth ? { sourceWidth, sourceHeight } : {}), width, height, data: out };
}

function gravityPoint(codec, gravity) {
  const index = ["center", "left", "right", "top", "bottom"].indexOf(gravity);
  if (index >= 0) return codec.anchor(index);
  if (gravity && typeof gravity === "object") {
    range("gravity.x", gravity.x, 0, 1);
    range("gravity.y", gravity.y, 0, 1);
    return [gravity.x, gravity.y];
  }
  throw invalidOption("Invalid gravity");
}

export function colorValue(codec, color) {
  if (typeof color !== "string") throw invalidOption("Invalid color");
  color = color.trim().toLowerCase();
  codec.colorStart();
  for (let i = 0; i < color.length; i++) {
    const [start, end] = codec.colorChar(
      color[i].trim() ? color.charCodeAt(i) : 32,
      i,
      i + 1 === color.length,
    );
    if (start < 0 || (end && !codec.colorNumber(Number(color.slice(start, end)))))
      throw invalidOption("Invalid color");
  }
  const [ok, pixel] = codec.colorEnd();
  if (!ok) throw invalidOption("Invalid color");
  return pixel;
}

function distance(codec, value, extent, dpr, fraction = false) {
  let state = 0;
  if (typeof value === "string" && value.length) {
    for (let i = 0; i < value.length; i++) {
      state = codec.edgeChar(state, value.charCodeAt(i), i, value.length);
      if (state < 0) throw invalidOption("Invalid pixel count");
    }
    value = Number(value.slice(0, codec.edgeLength.value));
  }
  const result = codec.edgeValue(
    typeof value === "number" ? value : NaN,
    extent,
    dpr,
    fraction,
    state,
  );
  if (result < 0) throw invalidOption(result === -2 ? "Invalid percentage" : "Invalid pixel count");
  return result;
}

export function borderBox(codec, image, options, dpr) {
  if (!options || typeof options !== "object" || Array.isArray(options))
    throw invalidOption("Invalid border");
  const {
    color = "black",
    width = 0,
    left = width,
    right = width,
    top = width,
    bottom = width,
    ...other
  } = options;
  if (Object.keys(other).length) throw invalidOption("Invalid border");
  const [x, y, w, h] = codec.edgeBox(
    image.width,
    image.height,
    distance(codec, left, image.width, dpr),
    distance(codec, top, image.height, dpr),
    distance(codec, right, image.width, dpr),
    distance(codec, bottom, image.height, dpr),
    false,
    false,
    true,
  );
  checkCanvas(w, h, codec);
  const pixel = colorValue(codec, color);
  return { width: w, height: h, left: x, top: y, pixel };
}

function trimOptions(codec, image, options, dpr) {
  if (options === "color") options = { mode: "color" };
  if (!options || typeof options !== "object" || Array.isArray(options))
    throw invalidOption("Invalid trim");
  if (options.mode === "color") {
    const { mode, color, keep = 0, tolerance = 255, ...other } = options;
    if (Object.keys(other).length || !Number.isInteger(tolerance) || !Number.isInteger(keep))
      throw invalidOption("Invalid color trim");
    range("tolerance", tolerance, 0, 255);
    const pad = distance(codec, keep, 0, dpr);
    const pixel = color === undefined ? 0 : colorValue(codec, color);
    return { left: color === undefined, top: tolerance, width: 0, height: pad, pixel };
  }
  return trimRect(codec, image, options, dpr);
}

export function trimRect(codec, image, options, dpr) {
  const { width: w, height: h } = image;
  const { mode = "area", left = 0, right, top = 0, bottom, width, height, ...other } = options;
  const rect = width !== undefined || height !== undefined;
  if (
    mode !== "area" ||
    Object.keys(other).length ||
    (rect && (right !== undefined || bottom !== undefined))
  )
    throw invalidOption("Invalid area trim");
  const [x, y, ow, oh] = codec.edgeBox(
    w,
    h,
    distance(codec, left, w, dpr, !rect),
    distance(codec, top, h, dpr, !rect),
    distance(codec, width === undefined ? (right === undefined ? 0 : right) : width, w, dpr, !rect),
    distance(
      codec,
      height === undefined ? (bottom === undefined ? 0 : bottom) : height,
      h,
      dpr,
      !rect,
    ),
    width !== undefined,
    height !== undefined,
    false,
  );
  if (!ow || !oh) throw invalidOption("Crop outside image");
  return { left: x, top: y, width: ow, height: oh };
}

export const fits = [
  "scale-down",
  "scale-up",
  "contain",
  "cover",
  "crop",
  "aspect-crop",
  "squeeze",
  "pad",
];

function range(key, value, min, max) {
  if (!Number.isFinite(value) || value < min || value > max) throw invalidOption("Invalid " + key);
}

function sharpening(value) {
  if (typeof value === "number") value = { amount: value };
  if (!value || typeof value !== "object" || Array.isArray(value))
    throw invalidOption("Invalid sharpen");
  const { mode = "box", amount, sigma, threshold = 0, ...other } = value;
  range("sharpen amount", amount, 0, 10);
  if (Object.keys(other).length || (mode !== "box" && mode !== "gaussian"))
    throw invalidOption("Invalid sharpen mode");
  if (mode === "box") {
    if (sigma !== undefined || value.threshold !== undefined)
      throw invalidOption("Box sharpening only accepts amount");
  } else {
    if (!Number.isFinite(sigma) || sigma <= 0 || sigma > 5)
      throw invalidOption("Invalid sharpen sigma");
    if (!Number.isInteger(threshold) || threshold < 0 || threshold > 255)
      throw invalidOption("Invalid sharpen threshold");
  }
  return { amount, sigma, threshold };
}

// Copy strided host buffers across the Wasm boundary without a tile-sized JS scratch.
export function transferRows(dst, to, pitch, src, from, stride, bytes, rows) {
  if (pitch === bytes && stride === bytes) {
    dst.set(src.subarray(from, from + bytes * rows), to);
    return;
  }
  for (let i = 0; i < rows; i++, to += pitch, from += stride)
    dst.set(src.subarray(from, from + bytes), to);
}

function paintOptions({
  gamma = 1,
  brightness = 1,
  contrast = 1,
  saturation = 1,
  blur = 0,
  sharpen = 0,
}) {
  if (!Number.isInteger(blur) || blur < 0 || blur > 250) throw invalidOption("Invalid blur radius");
  const sharp = sharpen === 0 ? null : sharpening(sharpen);
  for (const [key, value] of Object.entries({ brightness, contrast, saturation }))
    range(key, value, 0, 10);
  range("gamma", gamma, 0, Number.MAX_VALUE);
  return {
    args: [
      gamma,
      brightness,
      contrast,
      saturation,
      blur,
      sharp?.amount ?? 0,
      sharp?.sigma ?? 0,
      sharp?.threshold ?? 0,
    ],
  };
}

function validatePosition(start, end) {
  if (
    (start !== undefined && end !== undefined) ||
    (start !== undefined && !Number.isSafeInteger(start)) ||
    (end !== undefined && !Number.isSafeInteger(end))
  )
    throw invalidOption("Invalid draw position");
}

export function draw(codec, image, overlay, options, offset = 0, canvasHeight = image.height) {
  const {
    left,
    top,
    right,
    bottom,
    opacity = 1,
    repeat = false,
    composite = "over",
    ...other
  } = options;
  const mode = ["over", "in", "atop", "out", "xor", "lighter"].indexOf(composite);
  const axes = [false, "x", "y", true].indexOf(repeat);
  if (Object.keys(other).length || mode < 0 || axes < 0)
    throw invalidOption("Invalid draw options");
  validatePosition(left, right);
  validatePosition(top, bottom);
  range("opacity", opacity, 0, 1);
  codec.drawOpen(
    image.width,
    image.height,
    overlay.width,
    overlay.height,
    left,
    right,
    top,
    bottom,
    canvasHeight,
    offset,
    opacity,
    mode,
    axes,
  );
  raster(codec, codec.drawSpan, image.data, image.data, overlay.data);
  return image;
}

// An inline result can stay in the codec across synchronous transform calls.
export function canvasPixels(codec, image) {
  if (!image.ptr) return image;
  const { ptr, target, ...result } = image;
  const pixels = new Uint8Array(
    codec.memory.buffer,
    ptr,
    codec.pixelBytes(image.width, image.height),
  );
  if (target) {
    target.data.set(pixels);
    return target;
  }
  result.data = pixels.slice();
  return result;
}

export function transformPlan(codec, options, work) {
  const {
    width,
    height,
    fit = "scale-down",
    trim,
    border,
    dpr = 1,
    gamma = 1,
    gravity = "center",
    background,
    rotate = 0,
    flip,
    brightness = 1,
    contrast = 1,
    saturation = 1,
    blur = 0,
    sharpen = 0,
    ...other
  } = options;
  if (Object.keys(other).length) throw invalidOption("Unsupported transform option");
  for (const n of [width, height]) {
    if (n !== undefined && (!Number.isInteger(n) || n < 1 || n > 16384))
      throw invalidOption("Invalid transform dimensions");
  }
  const auto = gravity === "auto";
  const point = gravityPoint(codec, auto ? "center" : gravity);
  if (fit === "pad") {
    if (!width || !height) throw invalidOption("pad requires width and height");
    checkCanvas(width, height, codec);
  }
  if (!fits.includes(fit)) throw invalidOption("Unsupported fit");
  if (![0, 90, 180, 270].includes(rotate)) throw invalidOption("Invalid rotation");
  if (flip !== undefined && !["h", "v", "hv"].includes(flip)) throw invalidOption("Invalid flip");
  const plan = paintOptions({ brightness, contrast, saturation, gamma, blur, sharpen });
  const pixel = background === undefined ? 0 : colorValue(codec, background);
  const explicit = [
    options.gamma,
    options.brightness,
    options.contrast,
    options.saturation,
    options.blur,
    options.sharpen,
    background,
  ].some((value) => value !== undefined);
  const [radius, pad] = (work ?? codec).transformSetup(
    !!work,
    trim !== undefined,
    rotate,
    !!flip,
    width,
    height,
    fits.indexOf(fit),
    background !== undefined,
    pixel,
    border !== undefined,
    explicit,
    ...plan.args,
  );
  plan.radius = radius;
  if (background !== undefined) plan.pixel = pad;
  return {
    turn: [0, 90, 180, 270].indexOf(rotate),
    axes: [undefined, "h", "v", "hv"].indexOf(flip),
    fitId: fits.indexOf(fit),
    point,
    auto,
    pixel,
    plan,
  };
}

export function transform(codec, image, options, workspace, keep = false) {
  const { turn, axes, fitId, point, auto, pixel, plan } = transformPlan(codec, options);
  const { width, height, trim, border, dpr = 1 } = options;
  let target, box;
  codec.surfaceStart();
  for (;;) {
    const [op, ptr, w, h, sourceWidth, sourceHeight, ow, oh, from, pitch, bytes] =
      codec.surfaceStep(
        image.width,
        image.height,
        image.sourceWidth,
        image.sourceHeight,
        image.ptr,
        turn,
        axes,
        width,
        height,
        fitId,
        ...point,
        auto,
        pixel,
        ...plan.args,
        box?.left,
        box?.top,
        box?.width,
        box?.height,
        box?.pixel,
      );
    if (op < 0) {
      if (op === -2) target = image;
      image = { width: w, height: h, ptr: stage(codec, image.data), sourceWidth, sourceHeight };
      continue;
    }
    if (ptr)
      image = sourceWidth
        ? { width: w, height: h, ptr, sourceWidth, sourceHeight }
        : { width: w, height: h, ptr };
    if (!op) {
      if (target) image.target = target;
      return keep ? image : canvasPixels(codec, image);
    }
    if (op === 5 || op === 6) {
      box = op === 5 ? trimOptions(codec, image, trim, dpr) : borderBox(codec, image, border, dpr);
      continue;
    }
    if (op === 7) checkCanvas(ow, oh, codec);
    image = canvasPixels(codec, image);
    if (op === 1) {
      raster(codec, codec.surfaceSpan, image.data);
      continue;
    }
    const reuse = op === 3 && workspace?.pixels;
    const size = codec.pixelBytes(ow, oh);
    const data =
      reuse && reuse.length === size && reuse !== image.data ? reuse : new Uint8Array(size);
    if (op === 3 && workspace) workspace.pixels = data;
    if (op === 4) transferRows(data, 0, bytes, image.data, from, pitch, bytes, oh);
    else raster(codec, codec.surfaceSpan, image.data, data);
    image = sourceWidth
      ? { width: ow, height: oh, data, sourceWidth, sourceHeight }
      : { width: ow, height: oh, data };
  }
}
