  ;; For lo <= c <= hi the nearest neighbor of a+b-c changes at the
  ;; two trisection points. Outside the interval the far endpoint wins.
  ;; Inclusive comparisons give a and b precedence over c on ties.
  (func $paeth (param $a i32) (param $b i32) (param $c i32) (result i32)
    (local $lo i32) (local $hi i32) (local $t i32)
    (local.set $lo (select (local.get $a) (local.get $b) (i32.lt_u (local.get $a) (local.get $b))))
    (local.set $hi (select (local.get $b) (local.get $a) (i32.lt_u (local.get $a) (local.get $b))))
    (local.set $t (i32.sub (i32.mul (local.get $c) (i32.const 3)) (i32.add (local.get $a) (local.get $b))))
    (select (local.get $hi)
      (select (local.get $lo) (local.get $c) (i32.ge_s (local.get $t) (local.get $hi)))
      (i32.le_s (local.get $t) (local.get $lo))))

  ;; The scalar tail and Adam7 passes use the same exclusive row end.
  ;; Packed samples never cross a byte boundary (depth 1, 2 or 4).
  (func $pngSample (param $row i32) (param $end i32) (param $i i32) (param $depth i32) (result i32)
    (local $bit i32) (local $p i32) (local $v i32)
    (local.set $bit (i32.mul (local.get $i) (local.get $depth)))
    (local.set $p (i32.add (local.get $row) (i32.shr_u (local.get $bit) (i32.const 3))))
    (if (i32.ge_u (local.get $p) (local.get $end)) (then unreachable))
    (if (i32.eq (local.get $depth) (i32.const 16)) (then
      (if (i32.ge_u (i32.add (local.get $p) (i32.const 1)) (local.get $end)) (then unreachable))
      (return (call $read16be (local.get $p)))))
    (call $pngSpan (local.get $p) (i32.const 1))
    (local.set $v (i32.load8_u (local.get $p)))
    (if (i32.eq (local.get $depth) (i32.const 8)) (then (return (local.get $v))))
    (i32.and (i32.shr_u (local.get $v) (i32.sub (i32.sub (i32.const 8) (local.get $depth))
      (i32.and (local.get $bit) (i32.const 7)))) (i32.sub (i32.shl (i32.const 1) (local.get $depth)) (i32.const 1))))

  (func $pngScale (param $v i32) (param $max i32) (result i32)
    (i32.div_u (i32.add (i32.mul (local.get $v) (i32.const 255)) (i32.shr_u (local.get $max) (i32.const 1))) (local.get $max)))

  ;; Each lane collects bytes of the same channel at distances s, 2s, 4s, 8s.
  ;; Unsigned underflow gives an out-of-range swizzle (zero padding).
  (func $pngSub (param $row i32) (param $bytes i32) (param $stride i32)
    (local $p i32) (local $i i32)
    (local $idx v128) (local $s v128) (local $s2 v128) (local $s4 v128) (local $s8 v128)
    (local $carry v128) (local $last v128) (local $v v128)
    (if (i32.gt_u (i32.sub (local.get $stride) (i32.const 1)) (i32.const 7)) (then unreachable))
    (call $pngSpan (local.get $row) (local.get $bytes))
    (if (i32.ge_u (local.get $bytes) (i32.const 16)) (then
      (local.set $idx (v128.const i8x16 0 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15))
      (local.set $s (i8x16.splat (local.get $stride)))
      (local.set $s2 (i8x16.add (local.get $s) (local.get $s)))
      (local.set $s4 (i8x16.add (local.get $s2) (local.get $s2)))
      (local.set $s8 (i8x16.add (local.get $s4) (local.get $s4)))
      ;; Repeat the preceding vector's final pixel, even when stride does not divide 16.
      (local.set $carry (i8x16.min_u (local.get $idx) (i8x16.sub (local.get $idx) (local.get $s8))))
      (local.set $carry (i8x16.min_u (local.get $carry) (i8x16.sub (local.get $carry) (local.get $s4))))
      (local.set $carry (i8x16.min_u (local.get $carry) (i8x16.sub (local.get $carry) (local.get $s2))))
      (local.set $carry (i8x16.min_u (local.get $carry) (i8x16.sub (local.get $carry) (local.get $s))))
      (local.set $carry (i8x16.add (local.get $carry) (i8x16.sub (i8x16.splat (i32.const 16)) (local.get $s))))
      (local.set $s (i8x16.sub (local.get $idx) (local.get $s)))
      (local.set $s2 (i8x16.sub (local.get $idx) (local.get $s2)))
      (local.set $s4 (i8x16.sub (local.get $idx) (local.get $s4)))
      (local.set $s8 (i8x16.sub (local.get $idx) (local.get $s8)))
      (loop $vectors
        (local.set $p (i32.add (local.get $row) (local.get $i)))
        (local.set $v (v128.load (local.get $p)))
        (local.set $v (i8x16.add (local.get $v) (i8x16.swizzle (local.get $v) (local.get $s))))
        (local.set $v (i8x16.add (local.get $v) (i8x16.swizzle (local.get $v) (local.get $s2))))
        (local.set $v (i8x16.add (local.get $v) (i8x16.swizzle (local.get $v) (local.get $s4))))
        (local.set $v (i8x16.add (local.get $v) (i8x16.swizzle (local.get $v) (local.get $s8))))
        (local.set $last (i8x16.add (local.get $v) (i8x16.swizzle (local.get $last) (local.get $carry))))
        (v128.store (local.get $p) (local.get $last))
        (local.set $i (i32.add (local.get $i) (i32.const 16)))
        (br_if $vectors (i32.le_u (i32.add (local.get $i) (i32.const 16)) (local.get $bytes)))))
      (else (local.set $i (local.get $stride))))
    ;; The scalar tail always has a complete pixel to its left.
    (if (i32.lt_u (local.get $i) (local.get $stride)) (then unreachable))
    (block $done (loop $tail
      (br_if $done (i32.ge_u (local.get $i) (local.get $bytes)))
      (local.set $p (i32.add (local.get $row) (local.get $i)))
      (i32.store8 (local.get $p) (i32.add (i32.load8_u (local.get $p))
        (i32.load8_u (i32.add (local.get $row) (i32.sub (local.get $i) (local.get $stride))))))
      (local.set $i (i32.add (local.get $i) (i32.const 1)))
      (br $tail))))

  ;; Select the PNG predictor once per scanline. Without an upper row,
  ;; Up reduces to None and Paeth to Sub. The first pixel has no left neighbor.
  (func $restorePng (param $row i32) (param $prev i32) (param $bytes i32) (param $stride i32) (param $filter i32)
    (local $i i32) (local $j i32) (local $p i32) (local $q i32) (local $b i32)
    (local $window v128) (local $shift v128) (local $left v128) (local $upLeft v128) (local $up v128) (local $hi v128)
    (local $lo v128) (local $t v128) (local $mask v128)
    (if (i32.eq (local.get $filter) (i32.const 2)) (then
      (if (i32.eqz (local.get $prev)) (then return))
      (block $tail (loop $up
        (br_if $tail (i32.gt_u (i32.add (local.get $i) (i32.const 16)) (local.get $bytes)))
        (local.set $p (i32.add (local.get $row) (local.get $i)))
        (v128.store (local.get $p) (i8x16.add (v128.load (local.get $p))
          (v128.load (i32.add (local.get $prev) (local.get $i)))))
        (local.set $i (i32.add (local.get $i) (i32.const 16)))
        (br $up)))
      (if (i32.eq (local.get $i) (local.get $bytes)) (then return))
      (local.set $stride (local.get $bytes))))
    (if (i32.and (i32.ne (local.get $filter) (i32.const 1)) (i32.ne (local.get $prev) (i32.const 0))) (then
      (block $done (loop $first
        (br_if $done (i32.ge_u (local.get $i) (local.get $stride)))
        (local.set $p (i32.add (local.get $row) (local.get $i)))
        (local.set $b (i32.load8_u (i32.add (local.get $prev) (local.get $i))))
        (i32.store8 (local.get $p) (i32.add (i32.load8_u (local.get $p))
          (i32.shr_u (local.get $b) (i32.eq (local.get $filter) (i32.const 3)))))
        (local.set $i (i32.add (local.get $i) (i32.const 1)))
        (br $first)))))
    (if (i32.ge_u (local.get $stride) (local.get $bytes)) (then return))
    ;; On the first row Paeth has only a left neighbour.
    (if (i32.or (i32.eq (local.get $filter) (i32.const 1))
          (i32.and (i32.eqz (local.get $prev)) (i32.eq (local.get $filter) (i32.const 4)))) (then
      (call $pngSub (local.get $row) (local.get $bytes) (local.get $stride))
      (return)))
    ;; The same byte index selects both left neighbors. The two taps
    ;; on the right are one pixel farther into their respective rows.
    (local.set $i (i32.const 0))
    ;; Slide the raw input window so no load overlaps an earlier store.
    (local.set $shift (i8x16.add (v128.const i8x16 0 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15) (i8x16.splat (local.get $stride))))
    (local.set $mask (i16x8.lt_u (v128.const i16x8 0 1 2 3 4 5 6 7) (i16x8.splat (local.get $stride))))
    ;; Advance one pixel per iteration. Only its first stride lanes feed
    ;; the next prediction. Keep the following filtered bytes untouched.
    (block $tail (br_if $tail (i32.gt_u (i32.add (local.get $stride) (i32.const 16)) (local.get $bytes)))
      (if (local.get $prev) (then (local.set $upLeft (v128.load8x8_u (local.get $prev)))))
      (local.set $left (v128.load8x8_u (local.get $row)))
      (local.set $window (v128.load64_zero (i32.add (local.get $row) (local.get $stride))))
      (loop $pixel
        (local.set $j (i32.add (local.get $i) (local.get $stride)))
        (br_if $tail (i32.gt_u (i32.add (local.get $j) (i32.const 16)) (local.get $bytes)))
        (local.set $p (i32.add (local.get $row) (local.get $j)))
        (if (local.get $prev) (then
          (local.set $up (v128.load8x8_u (i32.add (local.get $prev) (local.get $j))))))
        (if (i32.eq (local.get $filter) (i32.const 3))
          (then (local.set $left (i16x8.shr_u (i16x8.add (local.get $left) (local.get $up)) (i32.const 1))))
          (else
            (local.set $lo (i16x8.min_s (local.get $left) (local.get $up)))
            (local.set $hi (i16x8.max_s (local.get $left) (local.get $up)))
            (local.set $t (i16x8.sub (i16x8.sub (i16x8.mul (local.get $upLeft) (i16x8.splat (i32.const 3)))
              (local.get $up)) (local.get $left)))
            (local.set $left (v128.bitselect
              (v128.bitselect (local.get $upLeft) (local.get $lo) (i16x8.lt_s (local.get $t) (local.get $hi)))
              (local.get $hi) (i16x8.gt_s (local.get $t) (local.get $lo))))))
        (local.set $left (i8x16.add (v128.and (local.get $left) (local.get $mask)) (i16x8.extend_low_i8x16_u (local.get $window))))
        (local.set $window (i8x16.swizzle (v128.load64_lane offset=8 1 (local.get $p) (local.get $window)) (local.get $shift)))
        (v128.store64_lane 0 (local.get $p) (i8x16.narrow_i16x8_u (local.get $left) (local.get $left)))
        (local.set $upLeft (local.get $up))
        (local.set $i (local.get $j))
        (br $pixel)))
    (if (i32.or (i32.eqz (local.get $prev)) (i32.eq (local.get $filter) (i32.const 3))) (then
      (loop $avg
        (local.set $j (i32.add (local.get $i) (local.get $stride)))
        (if (i32.ge_u (local.get $j) (local.get $bytes)) (then return))
        (local.set $p (i32.add (local.get $row) (local.get $j)))
        (if (local.get $prev) (then (local.set $b (i32.load8_u (i32.add (local.get $prev) (local.get $j))))))
        (i32.store8 (local.get $p) (i32.add (i32.load8_u (local.get $p))
          (i32.shr_u (i32.add (i32.load8_u (i32.add (local.get $row) (local.get $i))) (local.get $b)) (i32.const 1))))
        (local.set $i (i32.add (local.get $i) (i32.const 1)))
        (br $avg))))
    (loop $paethRow
      (local.set $j (i32.add (local.get $i) (local.get $stride)))
      (if (i32.ge_u (local.get $j) (local.get $bytes)) (then return))
      (local.set $p (i32.add (local.get $row) (local.get $j)))
      (local.set $q (i32.add (local.get $prev) (local.get $j)))
      (i32.store8 (local.get $p) (i32.add (i32.load8_u (local.get $p))
        (call $paeth (i32.load8_u (i32.add (local.get $row) (local.get $i))) (i32.load8_u (local.get $q))
          (i32.load8_u (i32.add (local.get $prev) (local.get $i))))))
      (local.set $i (i32.add (local.get $i) (i32.const 1)))
      (br $paethRow)))

  ;; Round unsigned big-endian 16-bit samples to the nearest multiple of
  ;; 257. For t = min(sample + 128, 65535), floor(t / 257) equals
  ;; (t - (t >> 8)) >> 8, including the saturated upper endpoint.
  (func $pngScale8 (param $v v128) (result v128)
    (local.set $v (i16x8.add_sat_u
      (i8x16.shuffle 1 0 3 2 5 4 7 6 9 8 11 10 13 12 15 14 (local.get $v) (local.get $v))
      (i16x8.splat (i32.const 128))))
    (i16x8.shr_u (i16x8.sub (local.get $v) (i16x8.shr_u (local.get $v) (i32.const 8))) (i32.const 8)))

  ;; Expand an unfiltered row or a contiguous run of staged RGB pixels.
  (func $pngRgb8 (param $p i32) (param $dst i32) (param $count i32) (param $step i32)
    (local $cap i32) (local $end i32) (local $last i32)
    ;; RGB staging and decoded rows share this expansion. Validate the
    ;; packed triples and the strided output once, outside both loops.
    (if (i32.eqz (local.get $count)) (then return))
    (local.set $cap (i32.shl (memory.size) (i32.const 16)))
    (if (i32.gt_u (local.get $count) (i32.shr_u (local.get $cap) (i32.const 2))) (then unreachable))
    (if (i32.gt_u (i32.sub (local.get $step) (i32.const 4)) (i32.const 28)) (then unreachable))
    (if (i32.gt_u (local.get $p) (local.get $cap)) (then unreachable))
    (if (i32.gt_u (local.get $dst) (local.get $cap)) (then unreachable))
    (local.set $end (i32.add (local.get $p) (i32.mul (local.get $count) (i32.const 3))))
    (local.set $last (i32.add (local.get $dst)
      (i32.add (i32.mul (i32.sub (local.get $count) (i32.const 1)) (local.get $step)) (i32.const 4))))
    (if (i32.gt_u (local.get $end) (local.get $cap)) (then unreachable))
    (if (i32.gt_u (local.get $last) (local.get $cap)) (then unreachable))
    ;; Expand four RGB triples per shuffle. Keep the 16-byte load in bounds.
    (if (i32.eq (local.get $step) (i32.const 4)) (then
      (block $tail (loop $four
        (br_if $tail (i32.lt_u (local.get $count) (i32.const 6)))
        (v128.store (local.get $dst)
          (i8x16.shuffle 0 1 2 16 3 4 5 16 6 7 8 16 9 10 11 16
            (v128.load (local.get $p)) (i8x16.splat (i32.const 255))))
        (local.set $p (i32.add (local.get $p) (i32.const 12)))
        (local.set $dst (i32.add (local.get $dst) (i32.const 16)))
        (local.set $count (i32.sub (local.get $count) (i32.const 4)))
        (br $four)))))
    (block $last (loop $rgb
      (br_if $last (i32.lt_u (local.get $count) (i32.const 2)))
      (i32.store (local.get $dst) (i32.or (i32.load (local.get $p)) (i32.const 0xff000000)))
      (local.set $p (i32.add (local.get $p) (i32.const 3)))
      (local.set $dst (i32.add (local.get $dst) (local.get $step)))
      (local.set $count (i32.sub (local.get $count) (i32.const 1)))
      (br $rgb)))
    (if (local.get $count) (then
      (i32.store16 (local.get $dst) (i32.load16_u (local.get $p)))
      (i32.store16 offset=2 (local.get $dst) (i32.or (i32.load8_u offset=2 (local.get $p)) (i32.const 0xff00))))))

  ;; Standalone scanlines and the contiguous decoder use the whole memory.
  (func $pngRow (export "pngRow") (param i32 i32 i32 i32 i32 i32 i32 i32 i32 i32 i32 i32 i32 i32)
    (call $pngUnpack (local.get 0) (local.get 1) (local.get 2) (local.get 3)
      (local.get 4) (local.get 5) (local.get 6) (local.get 7) (local.get 8)
      (local.get 9) (local.get 10) (local.get 11) (local.get 12) (local.get 13)
      (i32.shl (memory.size) (i32.const 16))))

  (func $pngUnpack (param $row i32) (param $prev i32) (param $bytes i32) (param $stride i32)
    (param $dst i32) (param $count i32) (param $step i32) (param $type i32) (param $depth i32)
    (param $channels i32) (param $colors i32) (param $tr i32) (param $tg i32) (param $tb i32) (param $limit i32)
    (local $indices v128) (local $alpha v128) (local $samples v128)
    (local $filter i32) (local $i i32) (local $a i32) (local $b i32)
    (local $r i32) (local $g i32) (local $max i32)
    (local $cap i32) (local $last i32) (local $end i32)
    ;; A suspended row may resume with a different previous scanline.
    ;; Check both full windows before the filter modifies the current row.
    (local.set $cap (i32.shl (memory.size) (i32.const 16)))
    (if (i32.eqz (local.get $row)) (then unreachable))
    (if (i32.gt_u (local.get $row) (local.get $cap)) (then unreachable))
    (if (i32.gt_u (local.get $prev) (local.get $cap)) (then unreachable))
    (if (i32.gt_u (local.get $bytes) (local.get $cap)) (then unreachable))
    (local.set $end (i32.add (local.get $row) (local.get $bytes)))
    (if (i32.gt_u (local.get $end) (local.get $cap)) (then unreachable))
    (if (i32.gt_u (i32.add (local.get $prev) (local.get $bytes)) (local.get $cap)) (then unreachable))
    (if (i32.eqz (local.get $stride)) (then unreachable))
    (if (i32.gt_u (local.get $stride) (local.get $bytes)) (then unreachable))
    (local.set $filter (i32.load8_u (i32.sub (local.get $row) (i32.const 1))))
    (if (i32.gt_u (local.get $filter) (i32.const 4)) (then unreachable))
    (if (local.get $filter) (then
      (call $restorePng (local.get $row) (local.get $prev) (local.get $bytes) (local.get $stride) (local.get $filter))))
    ;; Null destination requests only unfiltering for packed RGB staging.
    (if (i32.eqz (local.get $dst)) (then return))
    (if (i32.and (i32.eq (local.get $type) (i32.const 6))
      (i32.and (i32.eq (local.get $depth) (i32.const 8)) (i32.eq (local.get $step) (i32.const 4))))
      (then
        (if (i32.gt_u (local.get $dst) (local.get $cap)) (then unreachable))
        (if (i32.gt_u (i32.add (local.get $dst) (local.get $bytes)) (local.get $limit)) (then unreachable))
        (memory.copy (local.get $dst) (local.get $row) (local.get $bytes))
        (return)))
    ;; Opaque RGB8 needs neither sample scaling nor a transparency comparison.
    (if (i32.and (i32.and (i32.eq (local.get $type) (i32.const 2)) (i32.eq (local.get $depth) (i32.const 8)))
                 (i32.eq (local.get $tr) (i32.const -1))) (then
      (call $pngRgb8 (local.get $row) (local.get $dst) (local.get $count) (local.get $step))
      (return)))
    ;; Adam7 can end immediately after the last pixel, with no trailing gap.
    (if (i32.eqz (local.get $count)) (then unreachable))
    (if (i32.gt_u (local.get $count) (i32.shr_u (local.get $cap) (i32.const 2))) (then unreachable))
    (if (i32.gt_u (i32.sub (local.get $step) (i32.const 4)) (i32.const 28)) (then unreachable))
    (if (i32.gt_u (local.get $dst) (local.get $cap)) (then unreachable))
    (local.set $last (i32.add (local.get $dst) (i32.mul (i32.sub (local.get $count) (i32.const 1)) (local.get $step))))
    (if (i32.gt_u (local.get $last) (i32.sub (local.get $limit) (i32.const 4))) (then unreachable))
    ;; Expand gray, gray-alpha and 16-bit rows to four contiguous RGBA
    ;; pixels. Color keys must compare original samples before rounding.
    (if (i32.and (i32.and (i32.eq (local.get $step) (i32.const 4)) (i32.eq (local.get $tr) (i32.const -1)))
        (i32.and (i32.ne (local.get $type) (i32.const 3)) (i32.ge_u (local.get $depth) (i32.const 8)))) (then
      (local.set $indices (select
        (select (v128.const i8x16 0 0 0 1 2 2 2 3 4 4 4 5 6 6 6 7)
                (v128.const i8x16 0 0 0 0 1 1 1 1 2 2 2 2 3 3 3 3) (i32.eq (local.get $channels) (i32.const 2)))
        (select (v128.const i8x16 0 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15)
                (v128.const i8x16 0 1 2 2 3 4 5 5 6 7 8 8 9 10 11 11) (i32.eq (local.get $channels) (i32.const 4)))
        (i32.lt_u (local.get $channels) (i32.const 3))))
      (if (i32.and (local.get $channels) (i32.const 1)) (then
        (local.set $alpha (i32x4.splat (i32.const 0xff000000)))))
      (block $tail (loop $batch
        (br_if $tail (i32.gt_u (i32.add (local.get $dst) (i32.const 12)) (local.get $last)))
        (if (i32.eq (local.get $depth) (i32.const 16))
          (then
            (br_if $tail (i32.gt_u (i32.add (local.get $row) (i32.const 32)) (local.get $end)))
            (local.set $samples (i8x16.narrow_i16x8_u
              (call $pngScale8 (v128.load (local.get $row)))
              (call $pngScale8 (v128.load offset=16 (local.get $row))))))
          (else
            (br_if $tail (i32.gt_u (i32.add (local.get $row) (i32.const 8)) (local.get $end)))
            (local.set $samples (v128.load64_zero (local.get $row)))))
        (v128.store (local.get $dst) (v128.or (i8x16.swizzle (local.get $samples) (local.get $indices)) (local.get $alpha)))
        (local.set $row (i32.add (local.get $row) (i32.shl (local.get $stride) (i32.const 2))))
        (local.set $dst (i32.add (local.get $dst) (i32.const 16)))
        (br $batch)))))
    (local.set $max (i32.sub (i32.shl (i32.const 1) (local.get $depth)) (i32.const 1)))
    (local.set $i (i32.const 0))
    (loop $pixels
      (if (i32.gt_u (local.get $dst) (local.get $last)) (then return))
      (local.set $r (call $pngSample (local.get $row) (local.get $end) (local.get $i) (local.get $depth)))
      (if (i32.eq (local.get $type) (i32.const 3))
        (then
          (if (i32.ge_u (local.get $r) (local.get $colors)) (then unreachable))
          (i32.store (local.get $dst) (i32.load (call $addr (global.get $pngPaletteRGBA) (local.get $r)))))
        (else
          (local.set $g (local.get $r)) (local.set $b (local.get $r))
          (if (i32.and (local.get $type) (i32.const 2)) (then
            (local.set $g (call $pngSample (local.get $row) (local.get $end) (i32.add (local.get $i) (i32.const 1)) (local.get $depth)))
            (local.set $b (call $pngSample (local.get $row) (local.get $end) (i32.add (local.get $i) (i32.const 2)) (local.get $depth)))))
          (local.set $a (select (i32.const 0) (local.get $max) (i32.and (i32.eq (local.get $r) (local.get $tr))
            (i32.and (i32.eq (local.get $g) (local.get $tg)) (i32.eq (local.get $b) (local.get $tb))))))
          (if (i32.and (local.get $type) (i32.const 4)) (then
            (local.set $a (call $pngSample (local.get $row) (local.get $end) (i32.sub (i32.add (local.get $i) (local.get $channels)) (i32.const 1)) (local.get $depth)))))
          (i32.store8 offset=0 (local.get $dst) (call $pngScale (local.get $r) (local.get $max)))
          (i32.store8 offset=1 (local.get $dst) (call $pngScale (local.get $g) (local.get $max)))
          (i32.store8 offset=2 (local.get $dst) (call $pngScale (local.get $b) (local.get $max)))
          (i32.store8 offset=3 (local.get $dst) (call $pngScale (local.get $a) (local.get $max)))))
      (local.set $dst (i32.add (local.get $dst) (local.get $step)))
      (local.set $i (i32.add (local.get $i) (local.get $channels)))
      (br $pixels)))

  ;; As in $paeth, choose the far endpoint in the outer thirds.
  ;; u and v are distances from the diagonal to the lower and upper
  ;; endpoints, clamped at zero. u <= sat(v - u) tests 2*u <= v
  ;; without widening the bytes, including when the diagonal lies outside.
  (func $paeth16 (param $a v128) (param $b v128) (param $c v128) (result v128)
    (local $lo v128) (local $hi v128) (local $u v128) (local $v v128)
    (local.set $lo (i8x16.min_u (local.get $a) (local.get $b)))
    (local.set $hi (i8x16.max_u (local.get $a) (local.get $b)))
    (local.set $u (i8x16.sub_sat_u (local.get $c) (local.get $lo)))
    (local.set $v (i8x16.sub_sat_u (local.get $hi) (local.get $c)))
    (v128.bitselect (local.get $hi)
      (v128.bitselect (local.get $lo) (local.get $c)
        (i8x16.le_u (local.get $v) (i8x16.sub_sat_u (local.get $u) (local.get $v))))
      (i8x16.le_u (local.get $u) (i8x16.sub_sat_u (local.get $v) (local.get $u)))))

  ;; Work backwards so each output byte lands above unread pixels. Leave
  ;; 192 KiB ahead of the scanlines for overlapping Deflate output.
  (global $pngGap (export "pngGap") i32 (i32.const 196608))
  (func $pngAverage16 (param $a v128) (param $b v128) (result v128)
    (v128.not (i8x16.avgr_u (v128.not (local.get $a)) (v128.not (local.get $b)))))

  (func $pngResidualCost (param $v v128) (result v128)
    ;; Reward exact predictions without letting a few zeros outweigh
    ;; the magnitude of the remaining residuals on photographic rows.
    (i16x8.extadd_pairwise_i8x16_u (i8x16.add (i8x16.abs (local.get $v))
      (v128.and (i8x16.ne (local.get $v) (v128.const i32x4 0 0 0 0)) (i8x16.splat (i32.const 4))))))

  ;; Choose Sub on the first row and compare Average and Paeth thereafter.
  ;; Compare residuals at sparse vector positions. Paeth wins ties on
  ;; repeated rows and flat areas. Average often predicts noisy photos better.
  (func $pngRowMode (param $p i32) (param $above i32) (param $stride i32) (param $step i32) (result i32)
    (local $i i32) (local $delta v128) (local $x v128) (local $a v128) (local $b v128) (local $c v128)
    (local.set $i (local.get $step))
    (block $done (loop $sample
      (br_if $done (i32.gt_u (i32.add (local.get $i) (i32.const 16)) (local.get $stride)))
      (local.set $x (v128.load (i32.add (local.get $p) (local.get $i))))
      (local.set $a (v128.load (i32.add (local.get $p) (i32.sub (local.get $i) (local.get $step)))))
      (local.set $b (v128.load (i32.add (local.get $above) (local.get $i))))
      (local.set $c (v128.load (i32.add (local.get $above) (i32.sub (local.get $i) (local.get $step)))))
      (local.set $delta (i32x4.add (local.get $delta) (i32x4.extadd_pairwise_i16x8_s
        (i16x8.sub
          (call $pngResidualCost (i8x16.sub (local.get $x) (call $paeth16 (local.get $a) (local.get $b) (local.get $c))))
          (call $pngResidualCost (i8x16.sub (local.get $x) (call $pngAverage16 (local.get $a) (local.get $b))))))))
      ;; Sample one vector per six to cover more of each row.
      (local.set $i (i32.add (local.get $i) (i32.const 96))) (br $sample)))
    (select (i32.const 3) (i32.const 4) (i32.gt_s (call $sum32 (local.get $delta)) (i32.const 0))))

  ;; The first row uses itself as the (unused) previous row.
  (func $pngFilterRow (param $p i32) (param $above i32) (param $out i32)
    (param $stride i32) (param $step i32) (param $mode i32)
    (local $x i32) (local $left i32) (local $a i32) (local $b i32) (local $c i32)
    ;; The caller reserved complete records, including the filter byte.
    (if (i32.eq (local.get $mode) (i32.const -1)) (then
      (local.set $mode (if (result i32) (i32.ne (local.get $p) (local.get $above))
        (then (call $pngRowMode (local.get $p) (local.get $above) (local.get $stride) (local.get $step)))
        (else (i32.const 1))))))
    (local.set $x (local.get $stride))
    ;; Leave the first pixel (no left neighbour) and the tail to scalar code.
    (if (i32.ne (local.get $p) (local.get $above)) (then
      (if (i32.eq (local.get $mode) (i32.const 3)) (then
        (block $tail (loop $avg
          (br_if $tail (i32.lt_u (local.get $x) (i32.add (local.get $step) (i32.const 16))))
          (local.set $x (i32.sub (local.get $x) (i32.const 16)))
          (local.set $left (i32.sub (local.get $x) (local.get $step)))
          (v128.store offset=1 (i32.add (local.get $out) (local.get $x))
            (i8x16.sub (v128.load (i32.add (local.get $p) (local.get $x)))
              (call $pngAverage16 (v128.load (i32.add (local.get $p) (local.get $left)))
                (v128.load (i32.add (local.get $above) (local.get $x))))))
          (br $avg))))
      (else
        (if (i32.eq (local.get $mode) (i32.const 4)) (then
          (block $tail (loop $vector
            (br_if $tail (i32.lt_u (local.get $x) (i32.add (local.get $step) (i32.const 16))))
            (local.set $x (i32.sub (local.get $x) (i32.const 16)))
            (local.set $left (i32.sub (local.get $x) (local.get $step)))
            (v128.store offset=1 (i32.add (local.get $out) (local.get $x))
              (i8x16.sub (v128.load (i32.add (local.get $p) (local.get $x)))
                (call $paeth16 (v128.load (i32.add (local.get $p) (local.get $left)))
                  (v128.load (i32.add (local.get $above) (local.get $x)))
                  (v128.load (i32.add (local.get $above) (local.get $left))))))
            (br $vector)))))))))
    (if (i32.gt_u (local.get $x) (local.get $stride)) (then unreachable))
    ;; Walk backwards to preserve unread input. Subtracting one from
    ;; zero leaves the row, so the same bound also ends the loop.
    (block $done (loop $byte
      (local.set $x (i32.sub (local.get $x) (i32.const 1)))
      (br_if $done (i32.ge_u (local.get $x) (local.get $stride)))
      (local.set $b (i32.const 0)) (local.set $a (i32.const 0)) (local.set $c (i32.const 0))
      (if (i32.ne (local.get $p) (local.get $above)) (then
        (local.set $b (i32.load8_u (i32.add (local.get $above) (local.get $x))))))
      (if (i32.ge_u (local.get $x) (local.get $step)) (then
        (local.set $left (i32.sub (local.get $x) (local.get $step)))
        (local.set $a (i32.load8_u (i32.add (local.get $p) (local.get $left))))
        (if (i32.ne (local.get $p) (local.get $above)) (then
          (local.set $c (i32.load8_u (i32.add (local.get $above) (local.get $left))))))))
      (if (i32.eq (local.get $mode) (i32.const 4)) (then
        (local.set $a (call $paeth (local.get $a) (local.get $b) (local.get $c)))))
      (if (i32.eq (local.get $mode) (i32.const 3)) (then
        (local.set $a (i32.shr_u (i32.add (local.get $a) (local.get $b)) (i32.const 1)))))
      (if (i32.eq (local.get $mode) (i32.const 2)) (then (local.set $a (local.get $b))))
      (if (i32.eqz (local.get $mode)) (then (local.set $a (i32.const 0))))
      (i32.store8 offset=1 (i32.add (local.get $out) (local.get $x))
        (i32.sub (i32.load8_u (i32.add (local.get $p) (local.get $x))) (local.get $a)))
      (br $byte)))
    (i32.store8 (local.get $out) (local.get $mode)))

  (func $pngFilter (export "pngFilter") (param $stride i32) (param $h i32) (param $step i32) (param $filter i32) (result i32)
    (local $p i32) (local $out i32) (local $y i32) (local $pitch i32) (local $bytes i32)
    (if (i32.eqz (local.get $step)) (then
      (if (i32.gt_u (local.get $stride) (i32.const 0x3fffffff)) (then unreachable))
      (local.set $stride (i32.shl (local.get $stride) (i32.const 2)))
      (local.set $step (i32.const 4)) (local.set $filter (i32.const -1))))
    (if (i32.gt_u (local.get $step) (local.get $stride)) (then unreachable))
    (if (i32.eqz (local.get $h)) (then unreachable))
    ;; The input and its expanded records share one scratch frame.
    ;; Check the product before narrowing it to a memory32 byte count.
    (if (i32.eqz (local.tee $pitch (i32.add (local.get $stride) (i32.const 1)))) (then unreachable))
    (local.set $bytes (i32.add (global.get $pngGap) (call $mmBytes (local.get $pitch) (local.get $h))))
    (call $pngSpan (global.get $input) (local.get $bytes))
    (call $mmReserve (global.get $input) (local.get $bytes))
    (local.set $out (i32.add (global.get $input) (global.get $pngGap)))
    (local.set $y (local.get $h))
    (loop $row
      (local.set $y (i32.sub (local.get $y) (i32.const 1)))
      (local.set $p (i32.add (global.get $input) (i32.mul (local.get $stride) (local.get $y))))
      (call $pngFilterRow (local.get $p)
        (select (i32.sub (local.get $p) (local.get $stride)) (local.get $p) (local.get $y))
        (i32.add (local.get $out) (i32.mul (local.get $pitch) (local.get $y)))
        (local.get $stride) (local.get $step) (local.get $filter))
      (br_if $row (local.get $y)))
    (local.get $out))
