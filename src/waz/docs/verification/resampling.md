# Resampling proofs

Run `mise run prove:resize` from the repository root with Z3 on PATH.
From `src/waz`, the equivalent command is
`zig build prove-resize -Doptimize=ReleaseSafe --summary all`.
The task reads the current WAT files on every run. It builds the proof
harness and never instantiates the image module.

[The harness](../../src/proof_resample.zig) checks selected instruction
trees in `transform.wat`, `layout.wat`, `pipeline.wat`, `bands.wat`,
`lanczos.wat` and `thumbnail.wat`. It lowers selected integer expressions
to Waz's proof IR.
The [numeric checker](../../src/proof_numeric.zig) asks Z3 for a witness
to the assumptions, then for a counterexample. Only `sat` followed by
`unsat` passes. The fixed rounding example has no variables and needs
only the second check. Negative controls exercise a wrong origin and an
inconsistent domain. A timeout or unsupported expression fails the task.

## Coordinates and weights

Let `N` be the input extent, `S` the scaled extent before cropping, `o`
the crop offset in half pixels and `i` the output index on one axis.
Use a valid crop with `0 <= o` and `o + 2(i+1) <= 2S`. Raster axes are
1 through 16384. The phase check allows a virtual scaled axis up to
2^28. The area checks assume both scaled axes are at most 16384.

* **Phase.** For a strip starting at row `y`, local row `j` has phase
  `2j + 1 + (o + 2y) = 2(y+j) + 1 + o`. The ring consumes one row at a
  time with the corresponding offset. Z3 checks the 32-bit expressions
  and the strict upper bound `2S`. Equal phases give the same binary64
  calculation of `phase * N / (2S) - 0.5` on the same unpadded grid.
* **Area.** In units of `1/(2S)`, the first footprint starts at `o*N`
  and subsequent footprints advance by `2N`. For a footprint `[l,h)`
  define `P(x) = min(h,max(l,x))-l`. For each intersecting source cell
  `[a,b)`, both overlap formulas give `P(b)-P(a) > 0`. Z3 checks the
  origin, step, terminal partial cell, difference and endpoint identities.
  Summing contiguous cells cancels adjacent terms, giving mass `2N`
  on each axis and `4*width*height` in two dimensions.
* **Bilinear.** Clamp the lower coordinate to zero and repeat the last
  sample at the far edge. Treating the stored fractions as real numbers
  in [0,1], Z3 checks that the four products of fractions and complements
  sum to one. Their binary32 roundoff is handled separately.
* **Rows.** For ideal source edges `[a,b)` of a whole strip, the clipped
  range `[floor(a-1),ceil(b)+1)` covers every overlapping area row and
  both bilinear neighbors. The one-row ring uses `[floor(lo),ceil(hi))`
  for an area footprint `[lo,hi)` and up to two rows from the lower
  bilinear neighbor. Z3 checks these statements over reals and integers.
* **Lanczos3.** Assume zero padding correction, `12 <= N <= 16384`
  and `1/2 <= s = S/N <= 1` on each axis. For centers in [0,N-1] the
  clipped window from `ceil(center-3/s)` up to, excluding,
  `ceil(center+3/s)` is monotone, includes the bracketing samples
  and has 1 to 12 taps in ideal geometry. The kernel uses the actual
  folded polynomial for `sinc(x)*sinc(x/3)`, followed by normalization.

## Constant RGBA8 and rounding

Assume the same input byte tuple at every contributing pixel, alpha
between 1 and 255, round-to-nearest ties-to-even arithmetic, and the
checked premultiplication, summation and packing order. The target is
the byte after adding 0.5 in binary32, truncating and saturating. Zero
alpha can discard hidden RGB and yields transparent black in these
weighted paths.

[Area and bilinear bounds](../../src/proof_resample_error.zig) use
upper-rounded integer multiples of the binary32 unit roundoff 2^-24.
For area, each axis has two possibly partial ends and full interior
cells. A bound on the sum of exact prefix sums is affine in those two
ends. The checker covers all four vertices for each length through
16384. It then propagates the errors through normalization, division
by alpha and packing. Bilinear uses the operation count on each of the
four nonnegative terms. These bounds assume exact zeros and normal
finite nonzero results. The final error including the addition of 0.5
must be strictly below half a byte.

[The Lanczos checker](../../src/proof_resample_lanczos.zig) reads the six
polynomial constants and encloses the kernel on 384 closed intervals
covering [0,3], each expanded by 2^-30. It uses outward binary64 bounds
and includes both nearest-integer choices at half-integers. At spacing
at least 1/2 there are at most two taps per side strictly between
distances 1 and 2. Either the closest distance is at most 5/16, or two
bracketing distances are at most 1/2 and 11/16. Z3 checks these geometric
inequalities. The interval checks bound negative mass, show that the
exact sum of the stored unnormalized taps exceeds 1/8 and bound the ratio
of absolute mass to signed mass by 16. They propagate binary32 errors
through both passes, division by alpha and packing.

The coordinate allowance is an analytical premise of the interval check.
For the Lanczos range above, the center numerator is an exact integer
below 2^29. Division and subtraction at magnitude at most 2^14 give a
combined center error at most 2^-38. The scale error is at most 2^-53.
The radius is at most 6 and the resulting error in a retained tap's
scaled distance is less than 2^-36, inside the expansion. The checker
assumes a clipped window retaining the bracketing taps with at most
12 taps. The real geometry checks do not model every binary64 branch.

A separate Z3 floating-point query fixes the nonconstant case of 61
opaque and 61 transparent pixels reduced from 122 by 1 to 1 by 1 with
area sampling. The exact alpha accumulator is 62220. Multiplying by
the binary32 result of `0.25 / 122` and adding 0.5 before truncation
gives **127**. Real arithmetic with half-up rounding gives **128**.
Constant preservation does not imply exact real rounding for mixtures.

## Separate 2 by 2 reduction

For four correctly paired RGBA8 pixels with positive alpha sum `d`,
the scalar and SIMD paths divide the same biased channel numerator by
`d`. For each `d` from 1 to 1020 and each quotient `q` from 0 to 255,
the checker verifies binary32 division and truncation at both endpoints
of the integer range `[q*d,(q+1)*d-1]`. Numerators and denominators
convert exactly. Monotonicity covers the interior. A constant channel
`q` gives `q*d+floor(d/2)`, which stays in that range. Constant alpha
`A` gives `floor((4*A+2)/4) = A`. This argument assumes matching lane
extraction and excludes the zero denominator. The scalar right edge
repeats the last input column when the width is odd.

## Scope of equivalence

For identical source pixels, crop, filter, padding correction, windows
and tap order, equal phases and footprints give the same operations for
each output pixel. The strip comparison covers area and bilinear.
Lanczos compares the full and ring grids under the zero correction
assumption. Reduced JPEG sampling can use a different correction.
Repeated 2 by 2 reduction changes edge weights and rounds at each stage.
A mixed-axis pipeline needs the same intermediate RGBA8 pixels.

These are local proofs with explicit models. The harness checks selected
WAT expressions and uses mathematical induction and error bounds to
compose them. It does not verify all control flow, lane routing, row
delivery, filter selection, decoding, encoding or the compiled module.
No equality of complete image files is claimed.
