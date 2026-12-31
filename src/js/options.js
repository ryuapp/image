import { invalidOption, exceedsLimit } from "./errors.js";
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

export function transformOptions(codec, options) {
  const settings = { ...options };
  const { dpr = 1 } = settings;
  if (!Number.isFinite(dpr) || dpr <= 0 || dpr > 2) throw invalidOption("Invalid dpr");
  for (const key of ["width", "height"]) {
    const n = settings[key];
    if (n === undefined) continue;
    if (!Number.isInteger(n) || n < 1 || n > 16384)
      throw invalidOption("Invalid transform dimensions");
    settings[key] = codec.edgeDimension(n, dpr);
    if (settings[key] > 16384) throw invalidOption("Invalid transform dimensions");
  }
  return settings;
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

function distance(codec, value, fraction) {
  let state = 0;
  if (typeof value === "string" && value.length) {
    for (let i = 0; i < value.length; i++) {
      state = codec.edgeChar(state, value.charCodeAt(i), i, value.length);
      if (state < 0) throw invalidOption("Invalid pixel count");
    }
    value = Number(value.slice(0, codec.edgeLength.value));
  }
  const result = codec.edgeValue(typeof value === "number" ? value : NaN, 0, 1, fraction, state);
  if (result < 0) throw invalidOption(result === -2 ? "Invalid percentage" : "Invalid pixel count");
  return [value, Number(state === 4)];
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
  return sharp;
}

function validatePosition(start, end) {
  if (
    (start !== undefined && end !== undefined) ||
    (start !== undefined && !Number.isSafeInteger(start)) ||
    (end !== undefined && !Number.isSafeInteger(end))
  )
    throw invalidOption("Invalid draw position");
}

// Fixed byte offsets shared with flow/*.wat. The leading u32 is zero for
// transforms or a child job id for draws. Both variants use the same stride.
export const stepBytes = 192;

export function drawRecord(view, id, options) {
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
  view.setUint32(0, id, true);
  view.setUint8(4, mode);
  view.setUint8(5, axes);
  // NaN distinguishes an absent position from an explicit zero.
  view.setFloat64(8, left ?? NaN, true);
  view.setFloat64(16, right ?? NaN, true);
  view.setFloat64(24, top ?? NaN, true);
  view.setFloat64(32, bottom ?? NaN, true);
  view.setFloat64(40, opacity, true);
}
export function transformRecord(view, codec, options) {
  const {
    width,
    height,
    fit = "scale-down",
    trim,
    border,
    dpr = 1,
    gamma = 1,
    gravity = "center",
    zoom = 0,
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
  const smart = gravity === "face" ? 2 : Number(gravity === "auto");
  range("zoom", zoom, 0, 1);
  if (zoom && smart !== 2) throw invalidOption("Zoom requires face gravity");
  const point = gravityPoint(codec, smart ? "center" : gravity);
  if (fit === "pad") {
    if (!width || !height) throw invalidOption("pad requires width and height");
    if (codec.rasterClass(width, height) > 1) throw exceedsLimit("Canvas exceeds 16 Mi-pixels");
  }
  if (!fits.includes(fit)) throw invalidOption("Unsupported fit");
  if (![0, 90, 180, 270].includes(rotate)) throw invalidOption("Invalid rotation");
  if (flip !== undefined && !["h", "v", "hv"].includes(flip)) throw invalidOption("Invalid flip");
  const sharp = paintOptions({ brightness, contrast, saturation, gamma, blur, sharpen });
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
  view.setUint16(4, width ?? 0, true);
  view.setUint16(6, height ?? 0, true);
  view.setUint8(8, rotate / 90);
  view.setUint8(9, [undefined, "h", "v", "hv"].indexOf(flip));
  view.setUint8(10, fits.indexOf(fit));
  view.setUint8(11, smart);
  view.setUint8(12, Number(background !== undefined));
  view.setUint8(15, Number(explicit));
  view.setUint8(16, blur);
  view.setUint8(17, sharp?.threshold ?? 0);
  view.setInt32(20, pixel, true);
  // Bytes 40..47 are reserved for band radius and resolved background.
  view.setFloat64(48, point[0], true);
  view.setFloat64(56, point[1], true);
  view.setFloat64(64, dpr, true);
  view.setFloat64(72, zoom, true);
  view.setFloat64(80, gamma, true);
  view.setFloat64(88, brightness, true);
  view.setFloat64(96, contrast, true);
  view.setFloat64(104, saturation, true);
  view.setFloat64(112, sharp?.amount ?? 0, true);
  view.setFloat64(120, sharp?.sigma ?? 0, true);
  encodeEdges(codec, view, trim, border, dpr);
}

function encodeEdges(codec, view, trim, border, dpr) {
  const edges = (offset, flags, values, fraction = false) => {
    for (const [i, v] of values.entries()) {
      const [value, percent] = distance(codec, v, fraction);
      view.setFloat64(offset + i * 8, value, true);
      view.setUint8(flags + i, percent);
    }
  };
  if (trim !== undefined) {
    const options = trim === "color" ? { mode: "color" } : trim;
    if (!options || typeof options !== "object" || Array.isArray(options))
      throw invalidOption("Invalid trim");
    if (options.mode === "color") {
      const { mode, color, keep = 0, tolerance = 255, ...other } = options;
      if (Object.keys(other).length || !Number.isInteger(tolerance) || !Number.isInteger(keep))
        throw invalidOption("Invalid color trim");
      range("tolerance", tolerance, 0, 255);
      const pad = codec.edgeValue(keep, 0, dpr, false, 0);
      if (pad < 0) throw invalidOption("Invalid pixel count");
      const pixel = color === undefined ? 0 : colorValue(codec, color);

      view.setUint8(13, 2);
      view.setUint8(128, Number(color === undefined));
      view.setUint8(129, tolerance);
      view.setUint32(132, pad, true);
      view.setInt32(24, pixel, true);
    } else {
      const { mode = "area", left = 0, right, top = 0, bottom, width, height, ...other } = options;
      const rect = width !== undefined || height !== undefined;
      if (
        mode !== "area" ||
        Object.keys(other).length ||
        (rect && (right !== undefined || bottom !== undefined))
      )
        throw invalidOption("Invalid area trim");

      view.setUint8(13, 1);
      view.setUint8(18, Number(width !== undefined));
      view.setUint8(19, Number(height !== undefined));
      edges(
        128,
        32,
        [
          left,
          top,
          width === undefined ? (right === undefined ? 0 : right) : width,
          height === undefined ? (bottom === undefined ? 0 : bottom) : height,
        ],
        !rect,
      );
    }
  }
  if (border !== undefined) {
    const options = border;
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

    view.setUint8(14, 1);
    view.setInt32(28, colorValue(codec, color), true);
    edges(160, 36, [left, top, right, bottom]);
  }
}
