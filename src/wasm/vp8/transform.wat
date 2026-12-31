  ;; Transpose a 4x4 matrix so the same SIMD butterfly handles both axes.
  (func $transpose (param $p i32) (param $a v128) (param $b v128) (param $c v128) (param $d v128)
    (local $ab v128) (local $cd v128)
    (local.set $ab (i8x16.shuffle 0 1 2 3 16 17 18 19 4 5 6 7 20 21 22 23 (local.get $a) (local.get $b)))
    (local.set $cd (i8x16.shuffle 0 1 2 3 16 17 18 19 4 5 6 7 20 21 22 23 (local.get $c) (local.get $d)))
    (v128.store (local.get $p) (i8x16.shuffle 0 1 2 3 4 5 6 7 16 17 18 19 20 21 22 23 (local.get $ab) (local.get $cd)))
    (v128.store offset=16 (local.get $p) (i8x16.shuffle 8 9 10 11 12 13 14 15 24 25 26 27 28 29 30 31 (local.get $ab) (local.get $cd)))
    (local.set $ab (i8x16.shuffle 8 9 10 11 24 25 26 27 12 13 14 15 28 29 30 31 (local.get $a) (local.get $b)))
    (local.set $cd (i8x16.shuffle 8 9 10 11 24 25 26 27 12 13 14 15 28 29 30 31 (local.get $c) (local.get $d)))
    (v128.store offset=32 (local.get $p) (i8x16.shuffle 0 1 2 3 4 5 6 7 16 17 18 19 20 21 22 23 (local.get $ab) (local.get $cd)))
    (v128.store offset=48 (local.get $p) (i8x16.shuffle 8 9 10 11 12 13 14 15 24 25 26 27 28 29 30 31 (local.get $ab) (local.get $cd))))

  (func $matrixShift (param $p i32) (param $bias i32) (param $bits i32)
    (local $end i32)
    (local.set $end (i32.add (local.get $p) (i32.const 64)))
    (loop $row
      (v128.store (local.get $p) (i32x4.shr_s
        (i32x4.add (v128.load (local.get $p)) (i32x4.splat (local.get $bias))) (local.get $bits)))
      (br_if $row (i32.lt_u (local.tee $p (i32.add (local.get $p) (i32.const 16))) (local.get $end)))))

  (func $walsh (param $p i32)
    (local $a v128) (local $b v128) (local $c v128) (local $d v128)
    (local.set $a (i32x4.add (v128.load (local.get $p)) (v128.load offset=48 (local.get $p))))
    (local.set $b (i32x4.add (v128.load offset=16 (local.get $p)) (v128.load offset=32 (local.get $p))))
    (local.set $c (i32x4.sub (v128.load offset=16 (local.get $p)) (v128.load offset=32 (local.get $p))))
    (local.set $d (i32x4.sub (v128.load (local.get $p)) (v128.load offset=48 (local.get $p))))
    (call $transpose (local.get $p)
      (i32x4.add (local.get $a) (local.get $b)) (i32x4.add (local.get $d) (local.get $c))
      (i32x4.sub (local.get $a) (local.get $b)) (i32x4.sub (local.get $d) (local.get $c))))

  ;; Round each product separately to match VP8 reconstruction exactly.
  (func $cos (param $x v128) (result v128)
    (i32x4.add (local.get $x) (i32x4.shr_s (i32x4.mul (local.get $x)
      (i32x4.splat (i32.const 20091))) (i32.const 16))))
  (func $sin (param $x v128) (result v128)
    (i32x4.shr_s (i32x4.mul (local.get $x) (i32x4.splat (i32.const 35468))) (i32.const 16)))
  (func $idct (param $p i32)
    (local $a v128) (local $b v128) (local $c v128) (local $d v128)
    (local.set $a (i32x4.add (v128.load (local.get $p)) (v128.load offset=32 (local.get $p))))
    (local.set $b (i32x4.sub (v128.load (local.get $p)) (v128.load offset=32 (local.get $p))))
    (local.set $c (i32x4.sub (call $sin (v128.load offset=16 (local.get $p))) (call $cos (v128.load offset=48 (local.get $p)))))
    (local.set $d (i32x4.add (call $cos (v128.load offset=16 (local.get $p))) (call $sin (v128.load offset=48 (local.get $p)))))
    (call $transpose (local.get $p)
      (i32x4.add (local.get $a) (local.get $d)) (i32x4.add (local.get $b) (local.get $c))
      (i32x4.sub (local.get $b) (local.get $c)) (i32x4.sub (local.get $a) (local.get $d))))

  ;; Interleave rows 0/1 and 3/2 so a single add/sub produces
  ;; the paired inputs to both even and odd frequency dot products.
  (func $vpPairs (param $v v128) (result v128)
    (i8x16.shuffle 0 4 1 5 2 6 3 7 12 8 13 9 14 10 15 11 (local.get $v) (local.get $v)))
  (func $vpRaster (param $v v128) (result v128)
    (i8x16.shuffle 0 2 4 6 1 3 5 7 9 11 13 15 8 10 12 14 (local.get $v) (local.get $v)))

  (func $loadTile (param $src i32) (param $stride i32) (result v128)
    (local $v v128)
    (local.set $v (v128.load32_lane 1 (i32.add (local.get $src) (local.get $stride))
      (v128.load32_zero (local.get $src))))
    (local.set $src (i32.add (local.get $src) (i32.shl (local.get $stride) (i32.const 1))))
    (call $vpPairs (v128.load32_lane 3 (i32.add (local.get $src) (local.get $stride))
      (v128.load32_lane 2 (local.get $src) (local.get $v)))))

  (func $vpRound (param $v v128) (result v128)
    (i32x4.shr_s (i32x4.add (local.get $v) (i32x4.splat (i32.const 8))) (i32.const 4)))

  ;; Keep both DCT passes in registers and round before the final transpose.
  (func $forward (param $src i32) (param $prediction i32) (param $stride i32) (param $block i32)
    (drop (call $project (call $loadTile (local.get $src) (local.get $stride))
      (call $loadTile (local.get $prediction) (local.get $stride)) (local.get $block) (i32.const 0))))

  ;; During mode search, score columns directly. Only the chosen prediction
  ;; needs a row-major coefficient matrix for the bitstream.
  (func $project (param $src v128) (param $pred v128) (param $block i32) (param $price i32) (result i32)
    (local $x0 v128) (local $x1 v128) (local $x2 v128) (local $x3 v128)
    (local $a v128) (local $b v128) (local $c v128) (local $d v128)
    (local $ab v128) (local $cd v128)
    ;; Pair rows 0/3 and 1/2. The first pass residuals fit in signed
    ;; 16 bits. Fold the input scale of eight into the rotation shift.
    (local.set $a (i16x8.sub (i16x8.extend_low_i8x16_u (local.get $src))
      (i16x8.extend_low_i8x16_u (local.get $pred))))
    (local.set $b (i16x8.sub (i16x8.extend_high_i8x16_u (local.get $src))
      (i16x8.extend_high_i8x16_u (local.get $pred))))
    (local.set $c (i16x8.add (local.get $a) (local.get $b)))
    (local.set $d (i16x8.sub (local.get $a) (local.get $b)))
    (local.set $x0 (i32x4.dot_i16x8_s (local.get $c) (i16x8.splat (i32.const 8))))
    (local.set $x2 (i32x4.dot_i16x8_s (local.get $c) (v128.const i16x8 8 -8 8 -8 8 -8 8 -8)))
    (local.set $x1 (i32x4.shr_s (i32x4.add (i32x4.splat (i32.const 256))
      (i32x4.dot_i16x8_s (local.get $d) (v128.const i16x8 5352 2217 5352 2217 5352 2217 5352 2217))) (i32.const 9)))
    (local.set $x3 (i32x4.shr_s (i32x4.add (i32x4.splat (i32.const 256))
      (i32x4.dot_i16x8_s (local.get $d) (v128.const i16x8 2217 -5352 2217 -5352 2217 -5352 2217 -5352))) (i32.const 9)))
    ;; Each first-pass coefficient is bounded by 4 * 255 * 8.
    ;; Pair the outer and inner samples without a full 32-bit transpose.
    (local.set $ab (i16x8.narrow_i32x4_s (local.get $x0) (local.get $x1)))
    (local.set $cd (i16x8.narrow_i32x4_s (local.get $x2) (local.get $x3)))
    (local.set $a (i8x16.shuffle 0 1 2 3 8 9 10 11 16 17 18 19 24 25 26 27 (local.get $ab) (local.get $cd)))
    (local.set $b (i8x16.shuffle 6 7 4 5 14 15 12 13 22 23 20 21 30 31 28 29 (local.get $ab) (local.get $cd)))
    (local.set $x0 (i16x8.add (local.get $a) (local.get $b)))
    (local.set $x1 (i16x8.sub (local.get $a) (local.get $b)))
    (local.set $a (call $vpRound (i32x4.dot_i16x8_s (local.get $x0) (i16x8.splat (i32.const 1)))))
    (local.set $c (call $vpRound (i32x4.dot_i16x8_s (local.get $x0)
      (v128.const i16x8 1 -1 1 -1 1 -1 1 -1))))
    ;; ((x + 2048) >> 12) + 8, then >> 4, equals (x + 34816) >> 16.
    (local.set $b (i32x4.shr_s (i32x4.add (i32x4.splat (i32.const 34816))
      (i32x4.dot_i16x8_s (local.get $x1) (v128.const i16x8 5352 2217 5352 2217 5352 2217 5352 2217))) (i32.const 16)))
    (local.set $d (i32x4.shr_s (i32x4.add (i32x4.splat (i32.const 34816))
      (i32x4.dot_i16x8_s (local.get $x1) (v128.const i16x8 2217 -5352 2217 -5352 2217 -5352 2217 -5352))) (i32.const 16)))
    (if (local.get $price) (then
      ;; Luma candidates reuse the transform workspace until selection.
      (if (local.get $block) (then
        (v128.store (local.get $block) (local.get $a))
        (v128.store offset=16 (local.get $block) (local.get $b))
        (v128.store offset=32 (local.get $block) (local.get $c))
        (v128.store offset=48 (local.get $block) (local.get $d))))
      (return (call $scoreColumns (local.get $a) (local.get $b) (local.get $c) (local.get $d) (local.get $price)))))
    (call $transpose (local.get $block) (local.get $a) (local.get $b) (local.get $c) (local.get $d))
    (i32.const 0))

  (func $reconstruct (param $src i32) (param $stride i32) (param $block i32)
    (local $i i32) (local $v v128)
    (call $idct (local.get $block))
    (call $idct (local.get $block))
    (loop $row
      (local.set $v (i32x4.shr_s (i32x4.add (v128.load (i32.add (local.get $block) (local.get $i)))
        (i32x4.splat (i32.const 4))) (i32.const 3)))
      (local.set $v (i16x8.add (v128.load8x8_u offset=400 (local.get $src))
        (i16x8.narrow_i32x4_s (local.get $v) (local.get $v))))
      (v128.store32_lane 0 (local.get $src) (i8x16.narrow_i16x8_u (local.get $v) (local.get $v)))
      (local.set $src (i32.add (local.get $src) (local.get $stride)))
      (br_if $row (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 16))) (i32.const 64)))))
