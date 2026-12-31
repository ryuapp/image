  ;; Dequantize and transform a block in place. Basis[u][x] at 5000,
  ;; row pass at 7200, quantizers at 7000. Keep double precision and
  ;; accumulation order to match the original JS rounding on half values.
  (func $jpegClamp (param $x f64) (result i32)
    (i32.trunc_sat_f64_u (f64.min (f64.const 255) (f64.add (local.get $x) (f64.const 0.5)))))

  ;; Combine the low two lanes after each conversion. Signed word and
  ;; unsigned byte saturation give the same clipping as jpegClamp.
  (func $jPack (param $a v128) (param $b v128) (result v128)
    (i8x16.shuffle 0 1 2 3 4 5 6 7 16 17 18 19 20 21 22 23
      (i32x4.trunc_sat_f64x2_s_zero (f64x2.add (local.get $a) (v128.const f64x2 0.5 0.5)))
      (i32x4.trunc_sat_f64x2_s_zero (f64x2.add (local.get $b) (v128.const f64x2 0.5 0.5)))))

  ;; Each bit represents one nonzero coefficient. Saturation preserves
  ;; zero even when the original coefficient is outside the byte range.
  (func $jRows (param $p i32) (result i32)
    (i8x16.bitmask (i8x16.ne
      (i8x16.narrow_i16x8_s (v128.load (local.get $p)) (v128.load offset=16 (local.get $p)))
      (v128.const i32x4 0 0 0 0))))

  (func $jPack8 (param $a v128) (param $b v128) (param $c v128) (param $d v128) (result v128)
    (i16x8.narrow_i32x4_s (call $jPack (local.get $a) (local.get $b)) (call $jPack (local.get $c) (local.get $d))))

  ;; Reduced transforms keep the low-frequency square of each DCT block.
  (global $jShift (mut i32) (i32.const 0))
  (func $jpegIDCT (export "jpegIDCT") (param $p i32) (param $blocks i32) (param $shift i32) (param $cols i32)
    (local $x i32) (local $y i32) (local $output i32) (local $stride i32) (local $dst i32) (local $n i32)
    (local $mask i32) (local $limit i64) (local $rows i64) (local $side i32) (local $active i32)
    (local $row i32) (local $u i32) (local $i i32) (local $value i32)
    (local $w v128) (local $t v128)
    (local $a2 v128) (local $b2 v128) (local $c2 v128) (local $d2 v128)
    (local $a v128) (local $b v128) (local $c v128) (local $d v128) (local $v v128)
    (local $index i32) (local $src i32)
    (if (i32.gt_u (local.get $shift) (i32.const 3)) (then unreachable))
    (if (i32.gt_u (local.get $blocks) (i32.const 0x1ffffff)) (then unreachable))
    (call $jSpan (local.get $p) (i32.shl (local.get $blocks) (i32.const 7)))
    (global.set $jShift (local.get $shift))
    (local.set $side (i32.shr_u (i32.const 64) (local.get $shift)))
    (local.set $n (i32.shr_u (local.get $side) (i32.const 3)))
    ;; Broadcast the retained columns, then mask away unused rows.
    (local.set $limit (i64.and
      (i64.mul (i64.const 0x0101010101010101)
        (i64.extend_i32_u (i32.sub (i32.shl (i32.const 1) (local.get $n)) (i32.const 1))))
      (i64.shr_u (i64.const -1) (i64.extend_i32_u (i32.sub (i32.const 64) (local.get $side))))))
    (local.set $output (local.get $p))
    (local.set $stride (i32.shl (call $ceilShift (local.get $cols) (local.get $shift)) (i32.const 7)))
    (loop $block
      (if (i32.ge_u (local.get $index) (local.get $blocks)) (then return))
      (local.set $src (i32.add (local.get $p) (i32.shl (local.get $index) (i32.const 7))))
      (local.set $rows (i64.extend_i32_u (i32.or (call $jRows (local.get $src))
        (i32.shl (call $jRows (i32.add (local.get $src) (i32.const 32))) (i32.const 16)))))
      (if (i32.eq (local.get $n) (i32.const 8)) (then
        (local.set $rows (i64.or (local.get $rows) (i64.shl (i64.extend_i32_u
          (i32.or (call $jRows (i32.add (local.get $src) (i32.const 64)))
            (i32.shl (call $jRows (i32.add (local.get $src) (i32.const 96))) (i32.const 16)))) (i64.const 32))))))
      (local.set $rows (i64.and (local.get $rows) (local.get $limit)))
      ;; One row even for an empty block. Count in 64-byte scratch rows.
      (local.set $active (i32.shl (i32.sub (i32.const 8)
        (i32.shr_u (i32.wrap_i64 (i64.clz (i64.or (local.get $rows) (i64.const 1)))) (i32.const 3))) (i32.const 6)))
      (local.set $row (i32.const 0))
      (loop $horizontal
        (local.set $a (v128.const i32x4 0 0 0 0))
        (local.set $b (local.get $a)) (local.set $c (local.get $a)) (local.set $d (local.get $a))
        ;; A four-column transform can dequantize its entire row in one
        ;; multiply. Keep the same ascending f64 accumulation order.
        (if (i32.eq (local.get $n) (i32.const 4))
          (then
            (local.set $i (i32.shr_u (local.get $row) (i32.const 2)))
            (local.set $t (i32x4.mul (v128.load16x4_s (i32.add (local.get $src) (local.get $i)))
              (call $jpeg.jpegSteps.v128.load16x4_u (local.get $i))))
            (local.set $v (f64x2.splat (f64.convert_i32_s (i32x4.extract_lane 0 (local.get $t)))))
            (local.set $a (f64x2.add (local.get $a) (f64x2.mul (local.get $v) (v128.load (global.get $dctBasis)))))
            (local.set $b (f64x2.add (local.get $b) (f64x2.mul (local.get $v) (v128.load (i32.add (global.get $dctBasis) (i32.const 16))))))
            (local.set $v (f64x2.splat (f64.convert_i32_s (i32x4.extract_lane 1 (local.get $t)))))
            (local.set $a (f64x2.add (local.get $a) (f64x2.mul (local.get $v) (v128.load (i32.add (global.get $dctBasis) (i32.const 64))))))
            (local.set $b (f64x2.add (local.get $b) (f64x2.mul (local.get $v) (v128.load (i32.add (global.get $dctBasis) (i32.const 80))))))
            (local.set $v (f64x2.splat (f64.convert_i32_s (i32x4.extract_lane 2 (local.get $t)))))
            (local.set $a (f64x2.add (local.get $a) (f64x2.mul (local.get $v) (v128.load (i32.add (global.get $dctBasis) (i32.const 128))))))
            (local.set $b (f64x2.add (local.get $b) (f64x2.mul (local.get $v) (v128.load (i32.add (global.get $dctBasis) (i32.const 144))))))
            (local.set $v (f64x2.splat (f64.convert_i32_s (i32x4.extract_lane 3 (local.get $t)))))
            (local.set $a (f64x2.add (local.get $a) (f64x2.mul (local.get $v) (v128.load (i32.add (global.get $dctBasis) (i32.const 192))))))
            (local.set $b (f64x2.add (local.get $b) (f64x2.mul (local.get $v) (v128.load (i32.add (global.get $dctBasis) (i32.const 208)))))))
          (else
            (local.set $mask (i32.and (i32.wrap_i64 (local.get $rows)) (i32.const 255)))
            (local.set $rows (i64.shr_u (local.get $rows) (i64.const 8)))
            (block $done (loop $freq
              (br_if $done (i32.eqz (local.get $mask)))
              (local.set $u (i32.shl (i32.ctz (local.get $mask)) (i32.const 3)))
              (local.set $i (i32.shr_u (i32.add (local.get $row) (local.get $u)) (i32.const 2)))
              (local.set $value (i32.load16_s (i32.add (local.get $src) (local.get $i))))
              (local.set $v (f64x2.splat (f64.convert_i32_s (i32.mul (local.get $value) (call $jpeg.jpegSteps.i32.load16_u (local.get $i))))))
              (local.set $i (i32.shl (local.get $u) (i32.const 3)))
              (local.set $a (f64x2.add (local.get $a) (f64x2.mul (local.get $v) (call $jpeg.dctBasis.v128.load (local.get $i)))))
              (local.set $b (f64x2.add (local.get $b) (f64x2.mul (local.get $v) (call $jpeg.dctBasis.v128.load.16 (local.get $i)))))
              (if (i32.eq (local.get $n) (i32.const 8)) (then
                (local.set $c (f64x2.add (local.get $c) (f64x2.mul (local.get $v) (call $jpeg.dctBasis.v128.load.32 (local.get $i)))))
                (local.set $d (f64x2.add (local.get $d) (f64x2.mul (local.get $v) (call $jpeg.dctBasis.v128.load.48 (local.get $i)))))))
              (local.set $mask (i32.and (local.get $mask) (i32.sub (local.get $mask) (i32.const 1))))
              (br $freq)))))
        (call $jpeg.dctScratch.v128.store (local.get $row) (local.get $a))
        (call $jpeg.dctScratch.v128.store.16 (local.get $row) (local.get $b))
        (if (i32.eq (local.get $n) (i32.const 8)) (then
          (call $jpeg.dctScratch.v128.store.32 (local.get $row) (local.get $c))
          (call $jpeg.dctScratch.v128.store.48 (local.get $row) (local.get $d))))
        (br_if $horizontal (i32.lt_u (local.tee $row (i32.add (local.get $row) (i32.const 64))) (local.get $active))))
      (local.set $row (i32.const 0))
      ;; Reduced 4x4, 2x2 and 1x1 results occupy successive parts of
      ;; a single 8x8 tile. The destination never overtakes unread blocks.
      (local.set $dst (local.get $src))
      (if (local.get $cols) (then
        (local.set $dst (i32.add (local.get $output)
          (i32.add (i32.shl (i32.shr_u (local.get $x) (i32.const 3)) (i32.const 7))
            (i32.or (i32.and (local.get $x) (i32.const 7)) (i32.shl (local.get $y) (i32.const 3))))))
        (local.set $x (i32.add (local.get $x) (local.get $n)))
        (if (i32.eq (local.get $x) (i32.mul (local.get $n) (local.get $cols))) (then
          (local.set $x (i32.const 0))
          (local.set $y (i32.add (local.get $y) (local.get $n)))
          (if (i32.eq (local.get $y) (i32.const 8)) (then
            (local.set $y (i32.const 0))
            (local.set $output (i32.add (local.get $output) (local.get $stride)))))))))
      ;; Only overwrite bytes from the blocks already consumed.
      (if (i32.lt_u (local.get $dst) (local.get $p)) (then unreachable))
      (if (i32.gt_u (local.get $dst) (i32.add (local.get $src) (i32.const 64))) (then unreachable))
      (loop $vertical
        ;; Pair adjacent output rows so each horizontal vector is reused
        ;; without changing the order of the f64 frequency sums.
        (local.set $a (v128.const f64x2 128 128))
        (local.set $b (local.get $a)) (local.set $c (local.get $a)) (local.set $d (local.get $a))
        (local.set $a2 (v128.const f64x2 128 128))
        (local.set $b2 (local.get $a2)) (local.set $c2 (local.get $a2)) (local.set $d2 (local.get $a2))
        (local.set $u (i32.const 0))
        (loop $acc
          (local.set $v (call $jpeg.dctBasis.v128.load64_splat (i32.add (local.get $u) (local.get $row))))
          (local.set $w (call $jpeg.dctBasis.v128.load64_splat.8 (i32.add (local.get $u) (local.get $row))))
          (local.set $t (call $jpeg.dctScratch.v128.load (local.get $u)))
          (local.set $a (f64x2.add (local.get $a) (f64x2.mul (local.get $t) (local.get $v))))
          (local.set $a2 (f64x2.add (local.get $a2) (f64x2.mul (local.get $t) (local.get $w))))
          (local.set $t (call $jpeg.dctScratch.v128.load.16 (local.get $u)))
          (local.set $b (f64x2.add (local.get $b) (f64x2.mul (local.get $t) (local.get $v))))
          (local.set $b2 (f64x2.add (local.get $b2) (f64x2.mul (local.get $t) (local.get $w))))
          (if (i32.eq (local.get $n) (i32.const 8)) (then
            (local.set $t (call $jpeg.dctScratch.v128.load.32 (local.get $u)))
            (local.set $c (f64x2.add (local.get $c) (f64x2.mul (local.get $t) (local.get $v))))
            (local.set $c2 (f64x2.add (local.get $c2) (f64x2.mul (local.get $t) (local.get $w))))
            (local.set $t (call $jpeg.dctScratch.v128.load.48 (local.get $u)))
            (local.set $d (f64x2.add (local.get $d) (f64x2.mul (local.get $t) (local.get $v))))
            (local.set $d2 (f64x2.add (local.get $d2) (f64x2.mul (local.get $t) (local.get $w))))))
          (br_if $acc (i32.lt_u (local.tee $u (i32.add (local.get $u) (i32.const 64))) (local.get $active))))
        (local.set $i (i32.add (local.get $dst) (local.get $row)))
        ;; Pack both rows together. Reduced blocks share a tile with
        ;; neighbours, so store only the live lanes of each row.
        (if (i32.eq (local.get $n) (i32.const 8))
          (then
            (local.set $t (i8x16.narrow_i16x8_u
              (call $jPack8 (local.get $a) (local.get $b) (local.get $c) (local.get $d))
              (call $jPack8 (local.get $a2) (local.get $b2) (local.get $c2) (local.get $d2))))
            (v128.store (local.get $i) (local.get $t)))
          (else
            (local.set $t (i8x16.narrow_i16x8_u
              (call $jPack8 (local.get $a) (local.get $b) (local.get $a2) (local.get $b2))
              (v128.const i32x4 0 0 0 0)))
            (if (i32.eq (local.get $n) (i32.const 4))
              (then (v128.store32_lane 0 (local.get $i) (local.get $t))
                (v128.store32_lane offset=8 1 (local.get $i) (local.get $t)))
              (else (if (i32.eq (local.get $n) (i32.const 2))
                (then (v128.store16_lane 0 (local.get $i) (local.get $t))
                  (v128.store16_lane offset=8 2 (local.get $i) (local.get $t)))
                (else (v128.store8_lane 0 (local.get $i) (local.get $t))))))))
        (br_if $vertical (i32.lt_u (local.tee $row (i32.add (local.get $row) (i32.const 16))) (local.get $side))))
      (local.set $index (i32.add (local.get $index) (i32.const 1)))
      (br $block)))

  ;; Each 128-byte coefficient block now holds an 8x8 sample tile.
  (func $jAt (param $c i32) (param $x i32) (param $y i32) (result f64)
    (local.set $x (i32.shl (local.get $x) (global.get $jShift)))
    (local.set $y (i32.shl (local.get $y) (global.get $jShift)))
    (local.set $c (call $jGuideBlock (local.get $c) (i32.add (i32.load (local.get $c))
      (i32.shl (i32.add (i32.mul (i32.shr_u (local.get $y) (i32.const 3)) (i32.load offset=4 (local.get $c)))
        (i32.shr_u (local.get $x) (i32.const 3))) (i32.const 7)))))
    (call $jSpan (local.get $c) (i32.const 64))
    (f64.convert_i32_u (i32.load8_u (i32.add (local.get $c)
      (i32.or (i32.shl (i32.shr_u (i32.and (local.get $y) (i32.const 7)) (global.get $jShift)) (i32.const 3))
        (i32.shr_u (i32.and (local.get $x) (i32.const 7)) (global.get $jShift)))))))

  (func $jCoord (param $x i32) (param $scale f64) (param $size i32) (result f64)
    (f64.max (f64.const 0) (f64.min (f64.convert_i32_u (i32.sub (local.get $size) (i32.const 1)))
      (f64.sub (f64.mul (f64.add (f64.convert_i32_u (local.get $x)) (f64.const 0.5)) (local.get $scale)) (f64.const 0.5)))))

  (func $jMix (param $a f64) (param $b f64) (param $t f64) (result f64)
    (f64.add (f64.mul (local.get $a) (f64.sub (f64.const 1) (local.get $t))) (f64.mul (local.get $b) (local.get $t))))

  ;; At half resolution each pixel lies a quarter sample from its nearest
  ;; chroma centre. Clamp the other tap at the two image boundaries.
  (func $jNeighbour (param $pos i32) (param $size i32) (result i32)
    (local $n i32)
    (local.set $n (i32.add (i32.shr_u (local.get $pos) (i32.const 1))
      (select (i32.const 1) (i32.const -1) (i32.and (local.get $pos) (i32.const 1)))))
    (select (local.get $n) (i32.shr_u (local.get $pos) (i32.const 1))
      (i32.lt_u (local.get $n) (local.get $size))))

  (func $jSample (param $c i32) (param $x i32) (param $y i32) (result f64)
    (local $u f64) (local $v f64) (local $r i32) (local $b i32)
    (if (i32.and (f64.eq (f64.load offset=16 (local.get $c)) (f64.const 1))
                 (f64.eq (f64.load offset=24 (local.get $c)) (f64.const 1)))
      (then (return (call $jAt (local.get $c) (local.get $x) (local.get $y)))))
    ;; Match the integral replication used for 4:1 horizontal subsampling.
    (if (f64.eq (f64.load offset=16 (local.get $c)) (f64.const 0.25))
      (then (return (call $jAt (local.get $c) (i32.shr_u (local.get $x) (i32.const 2))
        (i32.trunc_f64_u (f64.mul (f64.convert_i32_u (local.get $y)) (f64.load offset=24 (local.get $c))))))))
    (local.set $u (call $jCoord (local.get $x) (f64.load offset=16 (local.get $c)) (i32.load offset=8 (local.get $c))))
    (local.set $x (i32.trunc_f64_u (local.get $u)))
    (local.set $r (i32.trunc_f64_u (f64.ceil (local.get $u))))
    (local.set $u (f64.sub (local.get $u) (f64.convert_i32_u (local.get $x))))
    (local.set $v (call $jCoord (local.get $y) (f64.load offset=24 (local.get $c)) (i32.load offset=12 (local.get $c))))
    (local.set $y (i32.trunc_f64_u (local.get $v)))
    (local.set $b (i32.trunc_f64_u (f64.ceil (local.get $v))))
    (local.set $v (f64.sub (local.get $v) (f64.convert_i32_u (local.get $y))))
    (f64.floor (f64.add (f64.const 0.5) (call $jMix
      (call $jMix (call $jAt (local.get $c) (local.get $x) (local.get $y)) (call $jAt (local.get $c) (local.get $r) (local.get $y)) (local.get $u))
      (call $jMix (call $jAt (local.get $c) (local.get $x) (local.get $b)) (call $jAt (local.get $c) (local.get $r) (local.get $b)) (local.get $u))
      (local.get $v)))))

  ;; Cb and Cr have identical tile offsets in 4:2:0. Keep them in
  ;; separate 16-bit lanes of a word until both interpolation passes finish.
  (func $jUV (param $x i32) (param $y i32) (result i32)
    (local $p i32) (local $u i32) (local $v i32)
    (local.set $p (i32.add
      (i32.shl (i32.add (i32.mul (i32.shr_u (local.get $y) (i32.const 3)) (i32.load offset=36 (global.get $jpegScanPlanes)))
        (i32.shr_u (local.get $x) (i32.const 3))) (i32.const 7))
      (i32.or (i32.shl (i32.and (local.get $y) (i32.const 7)) (i32.const 3)) (i32.and (local.get $x) (i32.const 7)))))
    (local.set $u (i32.add (i32.load offset=32 (global.get $jpegScanPlanes)) (local.get $p)))
    (local.set $v (i32.add (i32.load offset=64 (global.get $jpegScanPlanes)) (local.get $p)))
    (call $jSpan (local.get $u) (i32.const 1))
    (call $jSpan (local.get $v) (i32.const 1))
    (i32.or (i32.load8_u (local.get $u)) (i32.shl (i32.load8_u (local.get $v)) (i32.const 16))))

  (func $jVertical (param $x i32) (param $y i32) (param $other i32) (result i32)
    (i32.add (i32.mul (call $jUV (local.get $x) (i32.shr_u (local.get $y) (i32.const 1))) (i32.const 3))
      (call $jUV (local.get $x) (local.get $other))))

  (func $jHalf (param $c i32) (result i32)
    (i32.and (f64.eq (f64.load offset=16 (local.get $c)) (f64.const 0.5))
             (f64.eq (f64.load offset=24 (local.get $c)) (f64.const 0.5))))

  ;; Q22 approximation of 0.344136 U + 0.714136 V. A rounding bias
  ;; of 2^21 + 32 rounds both exact half steps upward. For all other
  ;; byte pairs the biased result stays on the same side of the threshold.
  ;; Split both Q22 coefficients at bit 10 so each half fits a
  ;; signed 16-bit dot product. Lanes are U0,V0,U1,V1,...
  (func $jpegGreen4 (param $pairs v128) (result v128)
    (i32x4.shr_s (i32x4.sub (i32x4.splat (i32.const 2097184))
      (i32x4.add
        (i32x4.shl (i32x4.dot_i16x8_s (local.get $pairs)
          (v128.const i16x8 1409 2925 1409 2925 1409 2925 1409 2925)) (i32.const 10))
        (i32x4.dot_i16x8_s (local.get $pairs)
          (v128.const i16x8 595 103 595 103 595 103 595 103)))) (i32.const 22)))

  ;; JPEG full-range YCbCr and VP8 studio-range YUV have different rounding
  ;; and clipping. Keep the clipped channels in SIMD lanes, never a full
  ;; RGBA raster. Only horizontal chroma sums survive to the next scanline.
  (func $jYuv8 (param $block i32) (param $scratch i32) (param $x i32) (param $y i32)
    (param $r v128) (param $g v128) (param $b v128)
    (local $ra v128) (local $rb v128) (local $ga v128) (local $gb v128) (local $pos i32)
    (local.set $pos (i32.add (i32.shl (i32.and (local.get $y) (i32.const 15)) (i32.const 4))
      (i32.and (local.get $x) (i32.const 8))))
    (local.set $ra (i8x16.shuffle 0 1 16 17 2 3 18 19 4 5 20 21 6 7 22 23 (local.get $r) (local.get $b)))
    (local.set $rb (i8x16.shuffle 8 9 24 25 10 11 26 27 12 13 28 29 14 15 30 31 (local.get $r) (local.get $b)))
    (local.set $ga (i32x4.extend_low_i16x8_u (local.get $g)))
    (local.set $gb (i32x4.extend_high_i16x8_u (local.get $g)))
    (v128.store64_lane 0 (i32.add (local.get $block) (local.get $pos))
      (i8x16.shuffle 0 4 8 12 16 20 24 28 0 0 0 0 0 0 0 0
        (call $vpLuma4 (local.get $ra) (local.get $ga)) (call $vpLuma4 (local.get $rb) (local.get $gb))))
    (local.set $r (call $vpPairSum (local.get $ra) (local.get $rb)))
    (local.set $g (i32x4.extadd_pairwise_i16x8_u (local.get $g)))
    (local.set $scratch (i32.add (local.get $scratch)
      (i32.shl (i32.and (local.get $x) (i32.const 8)) (i32.const 2))))
    (if (i32.and (local.get $y) (i32.const 1))
      (then
        (call $vpStoreUV (i32.add (i32.add (local.get $block) (i32.const 256))
            (i32.add (i32.and (i32.shr_u (local.get $pos) (i32.const 2)) (i32.const 56))
              (i32.shr_u (i32.and (local.get $x) (i32.const 8)) (i32.const 1))))
          (i16x8.add (local.get $r) (v128.load (local.get $scratch)))
          (i16x8.add (local.get $g) (v128.load offset=16 (local.get $scratch)))))
      (else
        (v128.store (local.get $scratch) (local.get $r))
        (v128.store offset=16 (local.get $scratch) (local.get $g)))))

  (func $jWrite8 (param $dst i32) (param $scratch i32) (param $x i32) (param $y i32) (param $count i32)
    (param $r v128) (param $g v128) (param $b v128)
    (local $mask v128)
    (if (i32.eqz (local.get $scratch)) (then
      (call $storeRgb8 (call $addr (local.get $dst) (local.get $x)) (local.get $count)
        (local.get $r) (local.get $g) (local.get $b))
      (return)))
    ;; Each 16-pixel column owns one macroblock and two pairs of
    ;; chroma accumulators. Both halves share these same origins.
    (local.set $dst (i32.add (local.get $dst) (i32.mul (i32.shr_u (local.get $x) (i32.const 4)) (i32.const 384))))
    (local.set $scratch (i32.add (local.get $scratch) (i32.shl (i32.and (local.get $x) (i32.const -16)) (i32.const 2))))
    (call $jSpan (local.get $dst) (i32.const 384))
    (call $jSpan (local.get $scratch) (i32.const 64))
    (local.set $r (i16x8.min_s (i16x8.splat (i32.const 255)) (i16x8.max_s (v128.const i32x4 0 0 0 0) (local.get $r))))
    (local.set $g (i16x8.min_s (i16x8.splat (i32.const 255)) (i16x8.max_s (v128.const i32x4 0 0 0 0) (local.get $g))))
    (local.set $b (i16x8.min_s (i16x8.splat (i32.const 255)) (i16x8.max_s (v128.const i32x4 0 0 0 0) (local.get $b))))
    ;; Replicate the last pixel to the edge of the 16x16 macroblock.
    (if (i32.lt_u (local.get $count) (i32.const 8)) (then
      (local.set $mask (i8x16.add (v128.const i8x16 0 1 0 1 0 1 0 1 0 1 0 1 0 1 0 1)
        (i8x16.min_u (v128.const i8x16 0 0 2 2 4 4 6 6 8 8 10 10 12 12 14 14)
          (i8x16.splat (i32.shl (i32.sub (local.get $count) (i32.const 1)) (i32.const 1))))))
      (local.set $r (i8x16.swizzle (local.get $r) (local.get $mask)))
      (local.set $g (i8x16.swizzle (local.get $g) (local.get $mask)))
      (local.set $b (i8x16.swizzle (local.get $b) (local.get $mask)))))
    (call $jYuv8 (local.get $dst) (local.get $scratch) (local.get $x) (local.get $y)
      (local.get $r) (local.get $g) (local.get $b))
    (if (i32.and (i32.le_u (local.get $count) (i32.const 8)) (i32.eqz (i32.and (local.get $x) (i32.const 8)))) (then
      (call $jYuv8 (local.get $dst) (local.get $scratch) (i32.add (local.get $x) (i32.const 8)) (local.get $y)
        (i16x8.splat (i16x8.extract_lane_u 7 (local.get $r)))
        (i16x8.splat (i16x8.extract_lane_u 7 (local.get $g)))
        (i16x8.splat (i16x8.extract_lane_u 7 (local.get $b)))))))

  (func $jpegRgb8 (param $dst i32) (param $scratch i32) (param $x i32) (param $y i32) (param $count i32) (param $l v128) (param $uv v128)
    (local $u v128) (local $v v128) (local $r v128) (local $b v128) (local $g v128)
    (local.set $u (i16x8.sub (i16x8.extend_low_i8x16_u (local.get $uv)) (i16x8.splat (i32.const 128))))
    (local.set $v (i16x8.sub (i16x8.extend_high_i8x16_u (local.get $uv)) (i16x8.splat (i32.const 128))))
    ;; Q15 for the fractional channel offsets. 0.772 rounds down at
    ;; U=125 in Q15, so add one on that exact half step.
    (local.set $r (i16x8.add (local.get $v) (i16x8.q15mulr_sat_s (local.get $v) (i16x8.splat (i32.const 13173)))))
    (local.set $b (i16x8.sub
      (i16x8.add (local.get $u) (i16x8.q15mulr_sat_s (local.get $u) (i16x8.splat (i32.const 25296))))
      (i16x8.eq (local.get $u) (i16x8.splat (i32.const 125)))))
    (local.set $g (i16x8.add (local.get $l) (i16x8.narrow_i32x4_s
      (call $jpegGreen4 (i8x16.shuffle 0 1 16 17 2 3 18 19 4 5 20 21 6 7 22 23 (local.get $u) (local.get $v)))
      (call $jpegGreen4 (i8x16.shuffle 8 9 24 25 10 11 26 27 12 13 28 29 14 15 30 31 (local.get $u) (local.get $v))))))
    ;; The original two f64 subtractions round one half-step just below
    ;; the tie for Y=111..146. Apply its -1 correction in all lanes.
    (local.set $g (i16x8.add (local.get $g) (v128.and
      (i16x8.lt_u (i16x8.sub (local.get $l) (i16x8.splat (i32.const 111))) (i16x8.splat (i32.const 36)))
      (i16x8.eq (i8x16.shuffle 0 8 1 9 2 10 3 11 4 12 5 13 6 14 7 15 (local.get $uv) (local.get $uv))
        (i16x8.splat (i32.const 0xb24e))))))
    (call $jWrite8 (local.get $dst) (local.get $scratch) (local.get $x) (local.get $y) (local.get $count)
      (i16x8.add (local.get $l) (local.get $r)) (local.get $g) (i16x8.add (local.get $l) (local.get $b))))

  (func $jChromaRow (param $y i32) (result i32)
    (i32.add (i32.shl (i32.mul (i32.shr_u (local.get $y) (i32.const 3))
      (i32.load offset=36 (global.get $jpegScanPlanes))) (i32.const 7)) (i32.shl (i32.and (local.get $y) (i32.const 7)) (i32.const 3))))

  (func $jRenderTiles (export "jpegTiles") (param $dst i32) (param $w i32) (param $h i32) (param $layout i32) (param $y i32) (param $scratch i32)
    (local $row i32) (local $end i32) (local $plane0 i32) (local $plane1 i32) (local $plane2 i32)
    (local $half i32) (local $l v128) (local $x i32) (local $base i32) (local $chroma i32)
    (local $dy i32) (local $prev v128) (local $cur v128) (local $next v128) (local $uv v128)
    (local $lumaRow i32) (local $cbRow i32) (local $crRow i32) (local $span i32)
    ;; Input coordinates include the decoder halo. Output coordinates
    ;; restart at the beginning of the borrowed window.
    (if (i32.ge_u (local.get $y) (local.get $h)) (then (return)))
    (local.set $end (i32.sub (local.get $h) (local.get $y)))
    (if (local.get $scratch) (then
      (local.set $end (i32.and (i32.add (local.get $end) (i32.const 15)) (i32.const -16)))))
    ;; Each horizontal step reads eight bytes from the next 128-byte tile.
    (if (i32.gt_u (i32.sub (local.get $w) (i32.const 1)) (i32.const 65534)) (then unreachable))
    (local.set $span (i32.add (i32.shl (i32.and (i32.sub (local.get $w) (i32.const 1)) (i32.const -8))
      (i32.const 4)) (i32.const 8)))
    ;; 1 YCbCr 4:4:4, 2 4:2:0, 3 4:2:2, 4 gray, 5 RGB.
    ;; Gray repeats the same plane in every RGB channel.
    (local.set $plane0 (i32.load (global.get $jpegScanPlanes)))
    (local.set $plane1 (select (local.get $plane0) (i32.load offset=32 (global.get $jpegScanPlanes)) (i32.eq (local.get $layout) (i32.const 4))))
    (local.set $plane2 (select (local.get $plane0) (i32.load offset=64 (global.get $jpegScanPlanes)) (i32.eq (local.get $layout) (i32.const 4))))
    (local.set $half (i32.or (i32.eq (local.get $layout) (i32.const 2)) (i32.eq (local.get $layout) (i32.const 3))))
    (loop $rows
      (local.set $base (i32.add (i32.shl (i32.mul (i32.shr_u (local.get $y) (i32.const 3))
        (i32.load offset=4 (global.get $jpegScanPlanes))) (i32.const 7)) (i32.shl (i32.and (local.get $y) (i32.const 7)) (i32.const 3))))
      (if (local.get $half) (then
        ;; 4:2:2 uses a single chroma row, i.e. zero vertical offset.
        (local.set $chroma (call $jChromaRow (i32.shr_u (local.get $y) (i32.eq (local.get $layout) (i32.const 2)))))
        ;; With only one or two chroma samples per row, libjpeg uses
        ;; replication along both axes instead of interpolating neighbours.
        (if (i32.and (i32.eq (local.get $layout) (i32.const 2)) (i32.gt_u (local.get $w) (i32.const 4))) (then
          (local.set $dy (i32.sub (call $jChromaRow (call $jNeighbour (local.get $y) (i32.load offset=44 (global.get $jpegScanPlanes)))) (local.get $chroma)))))
        (local.set $cur (call $vertical420 (i32.add (local.get $plane1) (local.get $chroma))
          (i32.add (local.get $plane2) (local.get $chroma)) (local.get $dy)))
        (local.set $prev (i8x16.shuffle 0 1 0 1 0 1 0 1 8 9 8 9 8 9 8 9 (local.get $cur) (local.get $cur)))))
      (local.set $lumaRow (i32.add (local.get $plane0) (local.get $base)))
      (call $jSpan (local.get $lumaRow) (local.get $span))
      ;; Subsampled chroma uses its own vertical window. The direct
      ;; tile readers share one extent for all full-resolution planes.
      (local.set $cbRow (i32.add (select (local.get $plane0) (local.get $plane1) (local.get $half)) (local.get $base)))
      (local.set $crRow (i32.add (select (local.get $plane0) (local.get $plane2) (local.get $half)) (local.get $base)))
      (call $jSpan (local.get $cbRow) (local.get $span))
      (call $jSpan (local.get $crRow) (local.get $span))
      (local.set $base (i32.const 0))
      (local.set $x (i32.const 0))
      (loop $pixels
        (if (i32.gt_u (i32.add (local.get $base) (i32.const 8)) (local.get $span)) (then unreachable))
        (local.set $l (v128.load8x8_u (i32.add (local.get $lumaRow) (local.get $base))))
        (if (local.get $half)
          (then
            (if (i32.lt_u (i32.add (local.get $x) (i32.const 8)) (local.get $w)) (then
              (local.set $chroma (i32.add (local.get $chroma) (select (i32.const 124) (i32.const 4) (i32.and (local.get $x) (i32.const 8)))))
              (local.set $next (call $vertical420 (i32.add (local.get $plane1) (local.get $chroma))
                (i32.add (local.get $plane2) (local.get $chroma)) (local.get $dy)))))
            (local.set $uv (if (result v128) (i32.le_u (local.get $w) (i32.const 4))
              (then (local.set $uv (i16x8.shr_u (local.get $cur) (i32.const 2)))
                (i8x16.shuffle 0 0 2 2 4 4 6 6 8 8 10 10 12 12 14 14 (local.get $uv) (local.get $uv)))
              (else (call $slide420 (local.get $prev) (local.get $cur) (local.get $next) (i32.sub (local.get $w) (local.get $x))))))
            (local.set $prev (local.get $cur))
            (local.set $cur (local.get $next)))
          (else
            (local.set $uv (v128.load64_lane 1 (i32.add (local.get $crRow) (local.get $base))
              (v128.load64_zero (i32.add (local.get $cbRow) (local.get $base)))))))
        (if (i32.ge_u (local.get $layout) (i32.const 4))
          (then (call $jWrite8 (local.get $dst) (local.get $scratch) (local.get $x) (local.get $row) (i32.sub (local.get $w) (local.get $x))
            (local.get $l) (i16x8.extend_low_i8x16_u (local.get $uv)) (i16x8.extend_high_i8x16_u (local.get $uv))))
          (else (call $jpegRgb8 (local.get $dst) (local.get $scratch) (local.get $x) (local.get $row) (i32.sub (local.get $w) (local.get $x))
            (local.get $l) (local.get $uv))))
        (local.set $base (i32.add (local.get $base) (i32.const 128)))
        (br_if $pixels (i32.lt_u (local.tee $x (i32.add (local.get $x) (i32.const 8))) (local.get $w))))
      (local.set $row (i32.add (local.get $row) (i32.const 1)))
      (if (i32.lt_u (i32.add (local.get $y) (i32.const 1)) (local.get $h)) (then
        (local.set $y (i32.add (local.get $y) (i32.const 1)))))
      (if (local.get $scratch)
        (then (if (i32.eqz (i32.and (local.get $row) (i32.const 15))) (then
          (local.set $dst (i32.add (local.get $dst) (i32.mul (call $ceilShift (local.get $w) (i32.const 4)) (i32.const 384)))))))
        (else (local.set $dst (call $addr (local.get $dst) (local.get $w)))))
      (br_if $rows (i32.lt_u (local.get $row) (local.get $end)))))

  (func $jpegRender (export "jpegRender") (param $dst i32) (param $w i32) (param $h i32)
    (param $count i32) (param $transform i32) (param $adobe i32) (param $layout i32) (param $y i32)
    (call $jpegRegion (local.get $dst) (local.get $w) (local.get $h) (local.get $count)
      (local.get $transform) (local.get $adobe) (local.get $layout) (local.get $y) (i32.const 0)))

  (func $jpegRegion (param $dst i32) (param $w i32) (param $h i32)
    (param $count i32) (param $transform i32) (param $adobe i32) (param $layout i32) (param $y i32) (param $left i32)
    (local $pos i32) (local $bytes i32) (local $x i32) (local $r f64) (local $g f64) (local $b f64)
    (local $cb f64) (local $cr f64) (local $k f64)
    (local $half i32) (local $other i32) (local $prev i32) (local $cur i32) (local $next i32) (local $uv i32)
    (if (local.get $layout) (then (call $jRenderTiles (local.get $dst) (local.get $w) (local.get $h) (local.get $layout) (local.get $y) (i32.const 0)) (return)))
    (if (i32.and (i32.eqz (i32.or (global.get $jShift) (global.get $jCache))) (i32.ge_u (local.get $count) (i32.const 3))) (then
      (local.set $half (i32.and (call $jHalf (i32.add (global.get $jpegScanPlanes) (i32.const 32))) (call $jHalf (i32.add (global.get $jpegScanPlanes) (i32.const 64)))))))
    (if (i32.ge_u (local.get $left) (local.get $w)) (then unreachable))
    (local.set $bytes (i32.shl (i32.sub (local.get $w) (local.get $left)) (i32.const 2)))
    (loop $rows
      (call $jSpan (local.get $dst) (local.get $bytes))
      (local.set $pos (i32.const 0))
      (if (local.get $half) (then
        (local.set $other (call $jNeighbour (local.get $y) (i32.load offset=44 (global.get $jpegScanPlanes))))
        (local.set $next (call $jVertical (i32.const 0) (local.get $y) (local.get $other)))
        (local.set $cur (local.get $next))))
      (local.set $x (local.get $left))
      (loop $pixels
        (local.set $r (call $jSample (global.get $jpegScanPlanes) (local.get $x) (local.get $y)))
        (local.set $g (local.get $r)) (local.set $b (local.get $r))
        (if (i32.gt_u (local.get $count) (i32.const 1)) (then
          (if (local.get $half)
            (then
              ;; Slide by one chroma sample every two pixels. Each lane
              ;; peaks at 16*255+8, so the additions cannot carry across.
              (if (i32.eqz (i32.and (local.get $x) (i32.const 1))) (then
                (local.set $prev (local.get $cur))
                (local.set $cur (local.get $next))
                (if (i32.lt_u (i32.add (local.get $x) (i32.const 2)) (local.get $w)) (then
                  (local.set $next (call $jVertical (i32.add (i32.shr_u (local.get $x) (i32.const 1)) (i32.const 1))
                    (local.get $y) (local.get $other)))))))
              (local.set $uv (i32.add (i32.const 0x80008) (i32.add (i32.mul (local.get $cur) (i32.const 3))
                (select (local.get $next) (local.get $prev) (i32.and (local.get $x) (i32.const 1))))))
              (local.set $g (f64.convert_i32_u (i32.and (i32.shr_u (local.get $uv) (i32.const 4)) (i32.const 255))))
              (local.set $b (f64.convert_i32_u (i32.shr_u (local.get $uv) (i32.const 20)))))
            (else
              (local.set $g (call $jSample (i32.add (global.get $jpegScanPlanes) (i32.const 32)) (local.get $x) (local.get $y)))
              (local.set $b (call $jSample (i32.add (global.get $jpegScanPlanes) (i32.const 64)) (local.get $x) (local.get $y)))))
          (if (local.get $transform) (then
            (local.set $cb (f64.sub (local.get $g) (f64.const 128)))
            (local.set $cr (f64.sub (local.get $b) (f64.const 128)))
            (local.set $g (f64.sub (f64.sub (local.get $r) (f64.mul (f64.const 0.344136) (local.get $cb)))
              (f64.mul (f64.const 0.714136) (local.get $cr))))
            (local.set $b (f64.add (local.get $r) (f64.mul (f64.const 1.772) (local.get $cb))))
            (local.set $r (f64.add (local.get $r) (f64.mul (f64.const 1.402) (local.get $cr))))))
          (if (i32.eq (local.get $count) (i32.const 4)) (then
            (local.set $k (call $jSample (i32.add (global.get $jpegScanPlanes) (i32.const 96)) (local.get $x) (local.get $y)))
            (if (i32.eq (local.get $adobe) (i32.const -1)) (then (local.set $k (f64.sub (f64.const 255) (local.get $k)))))
            ;; Expose non-inverted CMYK to the ICC conversion stage.
            (local.set $k (f64.sub (f64.const 255) (local.get $k)))
            (if (i32.eqz (local.get $adobe)) (then
              (local.set $r (f64.sub (f64.const 255) (local.get $r)))
              (local.set $g (f64.sub (f64.const 255) (local.get $g)))
              (local.set $b (f64.sub (f64.const 255) (local.get $b)))))))))
        (if (i32.gt_u (i32.add (local.get $pos) (i32.const 4)) (local.get $bytes)) (then unreachable))
        (i32.store (i32.add (local.get $dst) (local.get $pos))
          (i32.or
            (i32.or (call $jpegClamp (local.get $r)) (i32.shl (call $jpegClamp (local.get $g)) (i32.const 8)))
            (i32.or (i32.shl (call $jpegClamp (local.get $b)) (i32.const 16))
              (select (i32.shl (call $jpegClamp (local.get $k)) (i32.const 24)) (i32.const 0xff000000)
                (i32.eq (local.get $count) (i32.const 4))))))
        (local.set $pos (i32.add (local.get $pos) (i32.const 4)))
        (br_if $pixels (i32.lt_u (local.tee $x (i32.add (local.get $x) (i32.const 1))) (local.get $w))))
      (local.set $dst (i32.add (local.get $dst) (local.get $bytes)))
      (br_if $rows (i32.lt_u (local.tee $y (i32.add (local.get $y) (i32.const 1))) (local.get $h)))))
