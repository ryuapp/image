  (func $vpClip (param $v i32) (result i32)
    (select (select (i32.const 255) (local.get $v) (i32.gt_s (local.get $v) (i32.const 255))) (i32.const 0) (i32.gt_s (local.get $v) (i32.const 0))))

  ;; Decode one plane at a time. One top row and one left column
  ;; surround the prediction tile. The pitch also leaves room for the
  ;; four extra samples used by the rightmost split prediction.
  ;; Keep the corner at byte 31, the top row at 32 and the first
  ;; reconstructed pixel at 64. Both rows start on SIMD boundaries.

  (func $vpGather (param $edgeBase i32) (param $stride i32) (param $side i32) (result i32)
    (local $i i32) (local $sum i32) (local $left i32)
    (memory.copy (i32.add (global.get $vpRecon) (i32.const 31))
      (i32.sub (local.get $edgeBase) (local.get $stride))
      (i32.add (local.get $side) (i32.const 5)))
    (loop $edge
      (local.set $left (i32.load8_u (local.get $edgeBase)))
      (i32.store8 (i32.add (i32.add (global.get $vpRecon) (i32.const 63))
        (i32.shl (local.get $i) (i32.const 5))) (local.get $left))
      (local.set $sum (i32.add (local.get $sum) (local.get $left)))
      (local.set $edgeBase (i32.add (local.get $edgeBase) (local.get $stride)))
      (local.set $i (i32.add (local.get $i) (i32.const 1)))
      (br_if $edge (local.tee $side (i32.sub (local.get $side) (i32.const 1)))))
    (local.get $sum))

  (func $vpScatter (param $edgeBase i32) (param $stride i32) (param $side i32)
    (local $p i32) (local $rows i32)
    (local.set $p (i32.add (global.get $vpRecon) (i32.const 64)))
    (local.set $rows (local.get $side))
    (loop $row
      (if (i32.eq (local.get $side) (i32.const 16))
        (then (v128.store offset=1 (local.get $edgeBase) (v128.load (local.get $p))))
        (else (v128.store64_lane offset=1 0 (local.get $edgeBase) (v128.load (local.get $p)))))
      (local.set $edgeBase (i32.add (local.get $edgeBase) (local.get $stride)))
      (local.set $p (i32.add (local.get $p) (i32.const 32)))
      (br_if $row (local.tee $rows (i32.sub (local.get $rows) (i32.const 1))))))

  (func $vpSmall (param $p i32) (param $mode i32) (param $col i32) (result v128)
    (local $top i32) (local $left i32)
    (local.set $top (i32.sub (local.get $p) (i32.const 32)))
    (local.set $left (i32.sub (local.get $p) (i32.const 1)))
    (i32.store8 (global.get $vpLeftPixels) (i32.load8_u (local.get $left)))
    (i32.store8 offset=1 (global.get $vpLeftPixels) (i32.load8_u offset=32 (local.get $left)))
    (i32.store8 offset=2 (global.get $vpLeftPixels) (i32.load8_u offset=64 (local.get $left)))
    (i32.store8 offset=3 (global.get $vpLeftPixels) (i32.load8_u offset=96 (local.get $left)))
    (call $vpCandidates (local.get $top) (global.get $vpLeftPixels)
      (i32.load8_u (i32.sub (local.get $top) (i32.const 1)))
      (i32.load (select (i32.add (global.get $vpRecon) (i32.const 48))
        (i32.add (local.get $top) (i32.const 4)) (i32.eq (local.get $col) (i32.const 3)))))
    (call $vpRaster (call $webp.vpPredictionTile.v128.load (i32.shl (local.get $mode) (i32.const 4)))))

  (func $vpPlane (param $size i32) (param $mode i32) (param $x i32) (param $y i32) (param $sum i32)
    (local $top v128) (local $corner v128) (local $left v128) (local $row v128)
    (local $count i32) (local $p i32) (local $last i32)
    (local.set $top (if (result v128) (i32.eq (local.get $size) (i32.const 8))
      (then (v128.load64_zero (i32.add (global.get $vpRecon) (i32.const 32)))) (else (v128.load (i32.add (global.get $vpRecon) (i32.const 32))))))
    (local.set $corner (i8x16.splat (i32.load8_u offset=31 (global.get $vpRecon))))
    (local.set $row (local.get $top))
    (if (i32.eqz (local.get $mode)) (then
      (if (i32.eqz (local.get $x)) (then (local.set $sum (i32.const 0))))
      (if (local.get $y) (then
        (local.set $sum (i32.add (local.get $sum) (call $total (i16x8.extadd_pairwise_i8x16_u (local.get $top)))))))
      (local.set $count (i32.mul (local.get $size)
        (i32.add (i32.ne (local.get $x) (i32.const 0)) (i32.ne (local.get $y) (i32.const 0)))))
      (local.set $row (i8x16.splat (if (result i32) (local.get $count)
        (then (i32.div_u (i32.add (local.get $sum) (i32.shr_u (local.get $count) (i32.const 1))) (local.get $count)))
        (else (i32.const 128)))))))
    (local.set $p (i32.add (global.get $vpRecon) (i32.const 64)))
    (local.set $last (i32.add (local.get $p) (i32.shl (local.get $size) (i32.const 5))))
    (loop $rows
      (if (i32.ge_u (local.get $mode) (i32.const 2)) (then
        (local.set $left (i8x16.splat (i32.load8_u (i32.sub (local.get $p) (i32.const 1)))))
        (local.set $row (if (result v128) (i32.eq (local.get $mode) (i32.const 2))
          (then (local.get $left))
          (else (call $tmRow (local.get $top) (local.get $left) (local.get $corner)))))))
      (v128.store (local.get $p) (local.get $row))
      (br_if $rows (i32.lt_u (local.tee $p (i32.add (local.get $p) (i32.const 32))) (local.get $last)))))

  ;; The inverse transform returns four rows of signed i32 deltas.
  ;; Saturating at i16 first cannot change the final clamp to [0,255].
  (func $vpAddResidual (param $v v128) (result v128)
    (i8x16.narrow_i16x8_u
      (i16x8.add_sat_s (i16x8.extend_low_i8x16_u (local.get $v))
        (i16x8.narrow_i32x4_s (v128.load (global.get $vpCoeffs4)) (v128.load (i32.add (global.get $vpCoeffs4) (i32.const 16)))))
      (i16x8.add_sat_s (i16x8.extend_high_i8x16_u (local.get $v))
        (i16x8.narrow_i32x4_s (v128.load (i32.add (global.get $vpCoeffs4) (i32.const 32))) (v128.load (i32.add (global.get $vpCoeffs4) (i32.const 48)))))))

  (func $vpReadBlock (param $p i32) (result v128)
    (v128.load32_lane offset=96 3 (local.get $p)
      (v128.load32_lane offset=64 2 (local.get $p)
        (v128.load32_lane offset=32 1 (local.get $p) (v128.load32_zero (local.get $p))))))

  (func $vpWriteBlock (param $p i32) (param $v v128)
    (v128.store32_lane 0 (local.get $p) (local.get $v))
    (v128.store32_lane offset=32 1 (local.get $p) (local.get $v))
    (v128.store32_lane offset=64 2 (local.get $p) (local.get $v))
    (v128.store32_lane offset=96 3 (local.get $p) (local.get $v)))
