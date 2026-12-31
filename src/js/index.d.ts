/// <reference lib="esnext.disposable" />

/** Input formats detected from the encoded bytes. Animated PNG uses `"png"`. */
export type Format = "jpeg" | "png" | "webp" | "gif";

/** Formats available for encoding. AVIF and JPEG XL are output-only. */
type OutputFormat = Format | "avif" | "jxl";

/** A readable stream of encoded image bytes, such as a request body. */
type Input = ReadableStream<Uint8Array>;

/** One chunk of encoded output backed by an ArrayBuffer. */
type Bytes = Uint8Array<ArrayBuffer>;

/** Image dimensions in pixels. */
interface Dimensions {
  /** Number of pixels across the image. */
  width: number;
  /** Number of pixels down the image. */
  height: number;
}

/** Format and dimensions of the input before any queued operations. */
export interface ImageInfo extends Dimensions {
  /** Format detected from the input header. */
  format: Format;
}

/**
 * A nonnegative pixel count up to 16384 or a percentage from `"0p"` to `"100p"`.
 * Percentages use the image width for horizontal distances and height for vertical distances.
 */
type Edge = number | `${number}p`;

/** Independent border thicknesses or distances to trim from each side. */
type Edges = {
  /** Distance from the left edge. */
  left?: Edge;
  /** Distance from the top edge. */
  top?: Edge;
  /** Distance from the right edge. */
  right?: Edge;
  /** Distance from the bottom edge. */
  bottom?: Edge;
};

/** Geometry, color, and filtering options for one call to {@link ImageTransformer.transform}. */
export interface TransformOptions {
  /**
   * Adjust midtones with a nonnegative gamma value. Values above 1 lighten midtones
   * and values between 0 and 1 darken them. Both 0 and the default 1 leave them unchanged.
   */
  gamma?: number;
  /** Pixel ratio applied to target dimensions and pixel-based trim and border distances. Must be greater than 0 and at most 2. Defaults to 1. */
  dpr?: number;
  /** Add a border around the image. Individual sides override the shared width. */
  border?: Edges & {
    /** Border color, such as `"#fff"` or `"rgba(0,0,0,0.5)"`. Defaults to black. */
    color?: string;
    /** Thickness for any side without an explicit value. Defaults to 0. */
    width?: Edge;
  };
  /**
   * Trim the input before rotation. Use `"color"` to infer the background from the corners.
   * For an area, specify side distances or a rectangle starting at `left` and `top`.
   * When trimming by sides alone, numbers between 0 and 1 are fractions of the corresponding dimension.
   */
  trim?:
    | "color"
    | {
        /** Remove outer rows and columns that match a background color. */
        mode: "color";
        /** Background color to remove. Omit to sample the image corners. */
        color?: string;
        /** Minimum channel similarity from 0 to 255. The default of 255 requires an exact match. */
        tolerance?: number;
        /** Whole pixels of margin to retain around the detected content. Defaults to 0. */
        keep?: number;
      }
    | (Edges & {
        /** Trim by edge distances or keep a rectangular area. This is the default for a trim object. */
        mode?: "area";
        /** Width to keep from the left offset. Omit both `right` and `bottom` when specifying a rectangle. */
        width?: Edge;
        /** Height to keep from the top offset. Omit both `right` and `bottom` when specifying a rectangle. */
        height?: Edge;
      });
  /** Target width in whole pixels before applying `dpr`. Both the requested and scaled values must be 1–16384. */
  width?: number;
  /** Target height in whole pixels before applying `dpr`. Both the requested and scaled values must be 1–16384. */
  height?: number;
  /**
   * How to fit the image into the requested dimensions.
   *
   * - `"scale-down"` (default) shrinks the image to fit without enlarging it.
   * - `"scale-up"` enlarges the image to fit without shrinking it.
   * - `"contain"` fits the whole image inside the target while preserving its aspect ratio.
   * - `"cover"` fills the target and crops any overflow.
   * - `"crop"` fills as much of the target as possible without enlarging the image.
   * - `"aspect-crop"` preserves the target aspect ratio even when the source is smaller.
   * - `"squeeze"` stretches the image to the specified width and height.
   * - `"pad"` fits the image inside a canvas with both dimensions specified.
   */
  fit?:
    | "scale-down"
    | "scale-up"
    | "contain"
    | "cover"
    | "crop"
    | "aspect-crop"
    | "squeeze"
    | "pad";
  /**
   * Anchor for cropping or padding. Defaults to `"center"`.
   * Use `"auto"` to follow the subject or `"face"` to frame detected faces, falling back to `"auto"`.
   */
  gravity?:
    | "auto"
    | "face"
    | "center"
    | "left"
    | "right"
    | "top"
    | "bottom"
    | {
        /** Horizontal anchor from 0 (left) to 1 (right). */
        x: number;
        /** Vertical anchor from 0 (top) to 1 (bottom). */
        y: number;
      };
  /** With `gravity: "face"`, zoom from 0 (default, no extra crop) to 1 (tight face bounds). */
  zoom?: number;
  /** Color behind transparent pixels and in padded areas, such as `"#fff"` or `"transparent"`. */
  background?: string;
  /** Clockwise rotation in degrees after flipping. Defaults to 0. */
  rotate?: 0 | 90 | 180 | 270;
  /** Mirror horizontally (`"h"`), vertically (`"v"`), or in both directions (`"hv"`). */
  flip?: "h" | "v" | "hv";
  /** Brightness multiplier from 0 to 10. The default of 1 leaves brightness unchanged. */
  brightness?: number;
  /** Contrast multiplier from 0 to 10. The default of 1 leaves contrast unchanged. */
  contrast?: number;
  /** Color saturation from 0 (grayscale) to 10. The default of 1 preserves the original colors. */
  saturation?: number;
  /** Integer blur radius in pixels from 0 to 250. Defaults to 0. */
  blur?: number;
  /** Sharpen edges after blurring. A number from 0 to 10 sets the box filter strength. Defaults to 0 (off). */
  sharpen?:
    | number
    | {
        /** Use a 3×3 box filter to isolate detail. This is the default mode. */
        mode?: "box";
        /** Strength of the detail added back to the image, from 0 to 10. */
        amount: number;
      }
    | {
        /** Use a Gaussian filter to isolate detail. */
        mode: "gaussian";
        /** Strength of the detail added back to the image, from 0 to 10. */
        amount: number;
        /** Standard deviation in pixels, greater than 0 and at most 5. */
        sigma: number;
        /** Minimum absolute difference per color channel to sharpen. Integer from 0 to 255, default 0. */
        threshold?: number;
      };
}

/**
 * Placement and blending for one overlay. Each axis defaults to centered.
 * Choose at most one offset per axis. Negative offsets can place the overlay partly outside the image.
 */
export interface DrawOptions {
  /** Whole-pixel offset from the right edge. Mutually exclusive with `left`. */
  right?: number;
  /** Whole-pixel offset from the bottom edge. Mutually exclusive with `top`. */
  bottom?: number;
  /** Tile horizontally (`"x"`), vertically (`"y"`), or in both directions (`true`). Defaults to `false`. */
  repeat?: boolean | "x" | "y";
  /** Compositing operator with the overlay as the source. Defaults to `"over"`. */
  composite?: "over" | "in" | "atop" | "out" | "xor" | "lighter";
  /** Whole-pixel offset from the left edge. Mutually exclusive with `right`. */
  left?: number;
  /** Whole-pixel offset from the top edge. Mutually exclusive with `bottom`. */
  top?: number;
  /** Multiplier for the overlay's alpha, from 0 (transparent) to 1 (original opacity, the default). */
  opacity?: number;
}

/** Encoding options for {@link ImageTransformer.output}. */
export interface OutputOptions {
  /** Destination format. Use a short name such as `"jpeg"` or `"webp"`. */
  format: OutputFormat;
  /** Quality from 0 to 100. JPEG, WebP, AVIF, and JPEG XL default to 85. Use 100 for lossless WebP, AVIF, or JPEG XL. */
  quality?: number;
  /** Preserve animation by default. Set to `false` to encode only the first frame, including for JPEG, AVIF, or JPEG XL. */
  animated?: boolean;
}

/** A single-use image pipeline. Each transform or draw appends an operation in call order. */
export interface ImageTransformer {
  /**
   * Inspect the original input before calling `output()`. Repeated calls reuse the header.
   * @returns The original format and dimensions, regardless of queued transformations.
   */
  info(): Promise<ImageInfo>;
  /**
   * Append a transformation to this pipeline.
   * @param options Geometry, color, and filtering settings for this step.
   * @returns This pipeline for chaining.
   */
  transform(options: TransformOptions): this;
  /**
   * Composite an overlay onto the current image.
   * @param overlay An encoded image stream or another pipeline consumed when output starts.
   * @param options Placement, tiling, opacity, and compositing settings.
   * @returns This pipeline for chaining.
   */
  draw(overlay: Input | ImageTransformer, options?: DrawOptions): this;
  /**
   * Start encoding the queued operations. Call once per pipeline.
   * @param options Output format, quality, and animation settings.
   * @returns A stream of encoded bytes suitable for a response body.
   */
  output(options: OutputOptions): Promise<ReadableStream<Bytes>>;
}

/**
 * A reusable image processing workspace. Each input creates a separate pipeline.
 *
 * @example
 * ```ts
 * using image = new Image();
 * const output = await image.input(stream).transform({ width: 640 }).output({ format: "webp" });
 * ```
 */
export class Image {
  /** Prevent new operations and release the workspace once pending work finishes. */
  [Symbol.dispose](): void;
  /**
   * Create a pipeline for an encoded image.
   * @param input A stream of JPEG, PNG, WebP, or GIF bytes, up to 32 MiB.
   * @returns A new transformer that reads the stream when inspected or encoded.
   */
  input(input: Input): ImageTransformer;
}
