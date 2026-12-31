# Image arithmetic checks

With Z3 on PATH, run `mise run prove:image` from the repository root or
`zig build prove-image -Doptimize=ReleaseSafe --summary all` from `src/waz`.
This runs [resampling](resampling.md) and the
[image arithmetic suite](../../src/proof_image.zig). Both read the current
source on each run. Neither builds or executes an image module. To run
only the new cases and see individual names, use the following command
from `src/waz`.

```sh
zig test src/proof_image.zig -OReleaseSafe --test-filter "image math "
```

## What passing means

The [WAT matcher](../../src/proof_wat_math.zig) selects folded expressions
and reads literals, shuffles or tables. Some expressions are lowered to
[Waz proof IR](../../src/proof_numeric.zig). Others are checked against
the instruction trees assumed by a separate arithmetic model. Changes
to those trees require review. The matching covers selected operations
and leaves control flow and data routing outside the proof unless stated.

| Evidence | Interpretation |
| --- | --- |
| Symbolic proof | Z3 finds an input meeting the assumptions and proves that a counterexample is impossible in the stated model. |
| Exhaustive proof | All elements of a finite domain, or every endpoint of a monotone or affine partition, are checked. |
| Error bound | The checker verifies a numerical inequality under the stated model. A small error can still change a byte at a rounding threshold. |
| Sampled test | Only the listed grid is checked. No guarantee between samples follows. |

The unit of error for color and coverage is one step on the 0 to 255
scale. Floating-point models assume strict IEEE arithmetic with rounding
to nearest, ties to even. The distinction between computations on
stored floating-point inputs and exact real formulas matters.

## Shared operations

[Geometry](../../src/proof_image_geometry.zig) checks the two signed scan
steps and initial row offset in `transform.wat`. Z3 verifies all 16
combinations of input-axis flips followed by clockwise quarter turns
for every pixel in rectangles with axes from 1 through 16384. On each
axis reflection stays on the axis and is its own inverse. Swapping
the axes and composing these reflections gives a bijection. The proof
uses the closed form of the two constant-step recurrences. It assumes
a complete scan of the original raster.

The packed `$exifAxes` constants are decoded for all eight values of
[TIFF Orientation, tag 274](https://pdfa.org/wp-content/uploads/2020/07/TIFF6.pdf#page=36).
For `$transpose4x4`, distinct labels follow all 64 input bytes through
the actual shuffle indices. Each 32-bit lane reaches the transposed
position with byte order intact, independent of its contents.

[Compositing](../../src/proof_image_alpha.zig) checks the option order
in `src/js/options.js`, premultiplication, the mode branches, division
by alpha and byte packing. The reference decomposes a pixel into source
only, destination only and overlap according to
[Porter-Duff compositing](https://www.w3.org/TR/compositing-1/#porterduffcompositingoperators).

* **Symbolic proof.** In exact arithmetic, `over`, `in`, `atop`, `out`,
  `xor` and `lighter` produce the reference premultiplied color and
  coverage for all normalized channels and effective alphas. Lighter
  caps alpha before unpremultiplying. The color saturates on packing.
* **Exhaustive proof and bound.** At opacity 1, all 65536 alpha pairs
  in every mode produce the exact nearest alpha byte. For positive
  output coverage, three scaled coefficient errors are each at most
  2^-22 times the computed denominator. Propagating them through
  binary32 color arithmetic bounds the absolute channel error including
  the rounding of the 0.5 bias by 2^-11 before truncation. This allows a
  one-byte difference at a tie. Over with zero source coverage skips the
  write, preserving any hidden destination color.
* **Sampled test.** For eight opacities on a grid of 1/256, 13 choices
  per alpha and eight choices per color, the packed channel and alpha
  stay within one byte of the rational reference. The hidden-color
  skip is excluded. Arbitrary fractional opacity in binary32 remains
  unproved.

## Color conversion

[Matrix checks](../../src/proof_image_color.zig) start with the stated
samples after any lane extraction, pairing or spatial interpolation.

* **JPEG inverse, exhaustive.** For all 256³ input byte triples, the
  fixed-point SIMD result matches the binary64 scalar expression after
  clipping and packing. With the library's six-decimal green coefficients
  treated as exact decimals, 36 green results are one lower than half-up
  rounding. Those triples have Cb = 78, Cr = 178 and Y from 111 through
  146. Against the five-decimal green coefficients printed in
  [JFIF 1.02, page 4](https://www.w3.org/Graphics/JPEG/jfif3.pdf#page=4),
  4952 triples differ by one. These are two separate comparisons.
* **JPEG forward, exhaustive on neutral pixels.** All 256² gray and
  alpha pairs composited on white have chroma numerators below 10^-12
  in magnitude. Rounding luma at this stage agrees with the exact
  rational matte. This says nothing about subsequent lossy encoding.
* **VP8, bounds.** Using the [BT.601](https://www.itu.int/rec/R-REC-BT.601-7-201103-I/en)
  studio-range matrix, affine extrema for the forward RGB and 2 by 2
  sum calculations bound the error below 0.25 before rounding and
  below 0.75 after it. Y lies in 16 to 235 and U,V in 16 to 240.
  Neutral inputs have chroma 128. The inverse checks each possible
  input byte for each summand and adds absolute residual bounds.
  Error against the clipped real reference is below 0.6.

## JPEG transforms and quantization

[The JPEG checker](../../src/proof_image_jpeg.zig) reads the full and
reduced basis tables from WAT and uses the cosine normalization in
[ITU-T T.81, Annex A.3](https://www.w3.org/Graphics/JPEG/itu-t81.pdf#page=31).
It checks the zigzag order, transpose expression and representative
dot-product lanes. These results assume correct block layout, table
selection and ordered separable passes.

* **Basis bounds.** Integer square roots enclose half-angle cosines
  on a 2^-56 grid. Each of the 64 full basis entries differs from the
  ideal by less than 2^-46. Exact integer dot products verify both
  Gram matrices against `(n/8) I` with entry error below 2^-46 for
  n = 8, 4, 2 and 1. The reduced tables are checked against the
  corresponding full basis entries.
* **Arithmetic bounds.** An individual coefficient or reconstructed
  sample contains up to 64 weighted terms. Each pair of basis factors
  differs from its ideal product by less than 2^-46. At most 18
  binary64 roundings affect each term. With normal or zero intermediates
  the combined error is below 2^-32 for FDCT input magnitude at most
  128 and below 2^-16 for IDCT input magnitude at most 32768 times
  255. Each comparison uses the same input to the real and floating
  transforms. Neither bound includes quantization loss or byte packing.
* **Quantization, endpoint proof.** For binary64 levels from -2048 to
  2048, the bias trick operates in a binade with spacing one. Every
  half-integer and its two adjacent floats are checked. The result
  rounds to nearest even. For positive byte steps 1 through 255 the
  strict AC mask agrees with a nonzero quantized level at the two
  transitions. Monotonicity covers the intervals between transitions.
* **Exhaustive constant blocks.** All 256 constant 8-bit values give
  prequantization AC magnitude below 2^-36. For all 255 positive byte
  steps q the reconstructed DC-only sample differs from its original
  by at most q/16 + 2^-32 before packing and q/16 + 0.5 after packing.
  Steps below 8 reproduce the original byte.

## Lossless predictors

[PNG checks](../../src/proof_image_png.zig) use the
[PNG filtering rules](https://www.w3.org/TR/png-3/#9Filters).
The scalar, encoder SIMD and decoder SIMD Paeth formulas agree with
the nearest-neighbor rule and tie order for all 256³ neighbor triples.
Average and modulo-byte residual restoration each cover every byte
pair. The big-endian 16-bit scalar and vector scaling paths give the
nearest byte to `sample/257` for all 65536 values.

[WebP lossless checks](../../src/proof_image_vp8l.zig) use
[RFC 9649, section 3.5.1](https://www.rfc-editor.org/rfc/rfc9649.html#section-3.5.1).
Z3 proves independent floor averages in four channels for every
pair of packed ARGB words. The mode 7 encoder average covers every
byte pair. The dispatch tree is checked for modes 0 through 13.
For Select, each channel's distance is checked on all 256³ triples.
The four terms total at most 1020, and ties choose the top pixel.
The full gradient covers all triples. The half gradient checks every
midpoint and corner pair, including negative odd differences.

## Remaining gaps

The suite assumes correct neighbor delivery, valid filter modes,
sample formats, lane routing outside the checked shuffles, and
consistent color spaces. It does not establish end-to-end correctness
of row scheduling, chroma interpolation, ICC or HDR processing,
entropy coding, other codec transforms, or the output of a compiled
module. The checks do not run a decoder, encoder or full image pipeline.
