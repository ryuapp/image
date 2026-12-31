# `@ryuapp/image`

An image processing library for isolate-based JavaScript runtimes such as [Workerd](https://workerd.dev) and [Cloudflare Workers](https://www.cloudflare.com/products/workers/).
Transform and optimize images using Web Streams with no runtime dependencies.

## Example

Send an image in the request body to get a WebP up to 1280 pixels wide.

```js
import { Image } from "@ryuapp/image";

export default {
  async fetch(request) {
    if (!request.body) return new Response("Missing image", { status: 400 });

    using image = new Image();
    const output = await image
      .input(request.body)
      .transform({ width: 1280, fit: "scale-down" })
      .output({ format: "webp", quality: 80 });

    return new Response(output, {
      headers: {
        "Content-Type": "image/webp",
      },
    });
  },
};
```

## Supported formats

⭕ Supported · ❌ Unsupported

| Format     | Input | Output |
| ---------- | :---: | :----: |
| JPEG       |  ⭕   |   ⭕   |
| PNG / APNG |  ⭕   |   ⭕   |
| WebP       |  ⭕   |   ⭕   |
| GIF        |  ⭕   |   ⭕   |
| AVIF       |  ❌   |   ⭕   |
| JPEG XL    |  ❌   |   ⭕   |
| SVG        |  ❌   |   ❌   |
| HEIC       |  ❌   |   ❌   |

PNG, WebP, and GIF support animation.
JPEG XL uses VarDCT for lossy 8-bit RGB photos. Grayscale, transparency, and lossless output use Modular. Alpha is always lossless.

## References

### Methods

Create one `Image` per request. Each call to `input()` returns a new `ImageTransformer`.

| Call                                  | Returns                               | Behavior                                                                       |
| ------------------------------------- | ------------------------------------- | ------------------------------------------------------------------------------ |
| `new Image()`                         | `Image`                               | Creates an isolated WebAssembly instance.                                      |
| `image.input(stream)`                 | `ImageTransformer`                    | Accepts a `ReadableStream<Uint8Array>` such as `request.body`.                 |
| `transformer.info()`                  | `Promise<ImageInfo>`                  | Reads the original `format`, `width`, and `height` from the input header.      |
| `transformer.transform(options)`      | `ImageTransformer`                    | Adds a resize, crop, rotation, or filter to the same transformer.              |
| `transformer.draw(overlay, options?)` | `ImageTransformer`                    | Composites a stream or another `ImageTransformer` onto the image.              |
| `transformer.output(options)`         | `Promise<ReadableStream<Uint8Array>>` | Encodes the result. Call once per transformer.                                 |
| `image[Symbol.dispose]()`             | `void`                                | Prevents new operations and releases the workspace when pending work finishes. |

You can return the output stream in a `Response` even after the handler exits.

### `info()`

Call `info()` before `output()` to inspect the input and reuse the same stream.

```js
using image = new Image();
const transformer = image.input(stream);
const { width, height } = await transformer.info();
const output = await transformer
  .transform({ width: width > height ? 1280 : 800 })
  .output({ format: "webp" });
```

### `transform(options)`

| Options                                         | Values                                                                                                              |
| ----------------------------------------------- | ------------------------------------------------------------------------------------------------------------------- |
| `width`, `height`, `dpr`                        | Target dimensions in pixels and a pixel ratio multiplier (default `1`).                                             |
| `fit`                                           | `"scale-down"` (default), `"scale-up"`, `"contain"`, `"cover"`, `"crop"`, `"aspect-crop"`, `"squeeze"`, or `"pad"`. |
| `gravity`                                       | `"center"` (default), `"auto"`, `"face"`, `"left"`, `"right"`, `"top"`, `"bottom"`, or `{ x, y }`.                  |
| `zoom`                                          | A value from `0` to `1` for face cropping.                                                                          |
| `rotate`, `flip`                                | Rotate by `0`, `90`, `180`, or `270` degrees. Flip with `"h"`, `"v"`, or `"hv"`.                                    |
| `trim`, `border`, `background`                  | Trim by area or color, add a border, or set a background color.                                                     |
| `brightness`, `contrast`, `saturation`, `gamma` | All default to `1`. Gamma above `1` lightens midtones, between `0` and `1` darkens them, and `0` has no effect.     |
| `blur`, `sharpen`                               | Blur radius from `0` to `250` pixels. Sharpen amount from `0` to `10`, with box or Gaussian sharpening.             |

For crops, use `gravity: "auto"` to follow the subject or `gravity: "face"` to
center the crop on the outer bounds of the detected faces. Face detection
preserves the aspect ratio and uses up to 1024 pixels on the longer side.
It works best on upright portraits, may
miss small faces or profiles, and falls back to `"auto"` when confidence is low.

With `gravity: "face"`, set `zoom` from `0` (default, no extra crop) to `1`
(tight framing). For example, `zoom: 0.4` starts with a window 2.5 times the
detected face bounds. Use `fit: "cover"` with both dimensions for a fixed
output size. If no face is detected, zoom is skipped.

### `draw(overlay, options?)`

Position an overlay with `left` or `right` and `top` or `bottom`. Set `opacity` from `0` to `1` (default `1`).
Use `repeat: true` to tile in both directions, or `"x"` or `"y"` for one direction.
`composite` accepts `"over"` (default), `"in"`, `"atop"`, `"out"`, `"xor"`, or `"lighter"`.

```js
using image = new Image();
const logo = image.input(logoStream).transform({ width: 120 });
const output = await image
  .input(photoStream)
  .draw(logo, { right: 16, bottom: 16, opacity: 0.8 })
  .output({ format: "png" });
```

### `output(options)`

| Option     | Behavior                                                                                                            |
| ---------- | ------------------------------------------------------------------------------------------------------------------- |
| `format`   | Required. Use `"jpeg"`, `"png"`, `"webp"`, `"gif"`, `"avif"`, or `"jxl"`.                                           |
| `quality`  | Accepts `0` to `100`. JPEG, WebP, AVIF, and JPEG XL default to `85`. Use `100` for lossless WebP, AVIF, or JPEG XL. |
| `animated` | Defaults to `true`. Set to `false` to convert an animation to a still JPEG, AVIF, or JPEG XL image.                 |

## Limits

- Each input can be up to 32 MiB.
- GIF canvases and JPEG XL output support up to 16,777,216 pixels (e.g. 4096 × 4096).
- Animations can contain up to 256 frames and 33,554,432 pixels across all frames.

## License

[MIT-0](LICENSE)

See [NOTICE.md](NOTICE.md) for third-party licenses and patent notices.
