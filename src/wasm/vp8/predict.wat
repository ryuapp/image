  ;; Packed transfers and per-plane processing share the same tile.

  ;; Regularized correction for the chroma blur introduced by 4:2:0
  ;; interpolation. Clamp the gradient at each 8x8 plane boundary.
  (func $vpChroma (param $p i32)
    (local $rowOffset i32) (local $a v128) (local $b v128) (local $c v128) (local $diff v128)
    (local.set $a (local.tee $b (v128.load8x8_u (local.get $p))))
    (loop $row
      ;; On the last row reuse the current samples without fetching a neighbour.
      (local.set $c (if (result v128) (i32.le_u (local.get $rowOffset) (i32.const 48))
        (then (v128.load8x8_u offset=8 (i32.add (local.get $p) (local.get $rowOffset)))) (else (local.get $b))))
      (local.set $diff (i16x8.sub (i16x8.shl (local.get $b) (i32.const 2))
        (i16x8.add (i16x8.add (local.get $a) (local.get $c))
          (i16x8.add
            (i8x16.shuffle 0 1 0 1 2 3 4 5 6 7 8 9 10 11 12 13 (local.get $b) (local.get $b))
            (i8x16.shuffle 2 3 4 5 6 7 8 9 10 11 12 13 14 15 14 15 (local.get $b) (local.get $b))))))
      (local.set $diff (i16x8.sub (local.get $diff)
        (i16x8.max_s (i16x8.splat (i32.sub (i32.const 0) (i32.const 8))) (i16x8.min_s (i16x8.splat (i32.const 8)) (local.get $diff)))))
      (local.set $a (local.get $b))
      (local.set $b (i16x8.add (local.get $b)
        (i16x8.shr_s (i16x8.add (local.get $diff) (i16x8.splat (i32.shr_u (i32.shl (i32.const 1) (i32.const 3)) (i32.const 1)))) (i32.const 3))))
      (v128.store64_lane 0 (i32.add (local.get $p) (local.get $rowOffset)) (i8x16.narrow_i16x8_u (local.get $b) (local.get $b)))
      (local.set $b (local.get $c))
      (br_if $row (i32.lt_u (local.tee $rowOffset (i32.add (local.get $rowOffset) (i32.const 8))) (i32.const 64)))))

  ;; RGBA bytes form R/B and G/0 pairs for signed dot products. Split
  ;; 33059 * G into -32477 * G plus G after the 16-bit shift.
  (func $vpLuma4 (param $rb v128) (param $g v128) (result v128)
    (i32x4.add (local.get $g) (i32x4.shr_s (i32x4.add (i32x4.splat (i32.const 1081344))
      (i32x4.add (i32x4.dot_i16x8_s (local.get $rb) (v128.const i16x8 16839 6420 16839 6420 16839 6420 16839 6420))
        (i32x4.dot_i16x8_s (local.get $g) (v128.const i16x8 -32477 0 -32477 0 -32477 0 -32477 0)))) (i32.const 16))))

  (func $vpPairSum (param $a v128) (param $b v128) (result v128)
    (i16x8.add
      (i8x16.shuffle 0 1 2 3 8 9 10 11 16 17 18 19 24 25 26 27 (local.get $a) (local.get $b))
      (i8x16.shuffle 4 5 6 7 12 13 14 15 20 21 22 23 28 29 30 31 (local.get $a) (local.get $b))))

  (func $vpStoreUV (param $uv i32) (param $r v128) (param $g v128)
    (local $u v128) (local $v v128) (local $a v128)
    ;; Q16 chroma weights on 2x2 sums. Fold the 128 bias and rounding
    ;; into the accumulator before dividing by 4 * 65536.
    (local.set $u (i32x4.shr_s (i32x4.add (i32x4.splat (i32.const 33685504))
      (i32x4.add (i32x4.dot_i16x8_s (local.get $r) (v128.const i16x8 -9719 28784 -9719 28784 -9719 28784 -9719 28784))
        (i32x4.dot_i16x8_s (local.get $g) (v128.const i16x8 -19065 0 -19065 0 -19065 0 -19065 0)))) (i32.const 18)))
    (local.set $v (i32x4.shr_s (i32x4.add (i32x4.splat (i32.const 33685504))
      (i32x4.add (i32x4.dot_i16x8_s (local.get $r) (v128.const i16x8 28784 -4681 28784 -4681 28784 -4681 28784 -4681))
        (i32x4.dot_i16x8_s (local.get $g) (v128.const i16x8 -24103 0 -24103 0 -24103 0 -24103 0)))) (i32.const 18)))
    (local.set $a (i8x16.shuffle 0 4 8 12 16 20 24 28 0 0 0 0 0 0 0 0 (local.get $u) (local.get $v)))
    (v128.store32_lane 0 (local.get $uv) (local.get $a))
    (v128.store32_lane offset=64 1 (local.get $uv) (local.get $a)))

  (func $vpYuv16 (param $src i32) (param $stride i32)
    (local $dst i32) (local $uv i32) (local $i i32)
    (local $a v128) (local $b v128) (local $ra v128) (local $rb v128) (local $ga v128) (local $gb v128)
    (local $r v128) (local $g v128)
    (local $p i32) (local $row i32)
    ;; A pair of rows produces 32 luma bytes and eight bytes per chroma
    ;; plane. Derive all three offsets from the same pair and half.
    (if (i32.gt_u (local.get $stride) (i32.const 65536)) (then unreachable))
    (call $webpSpan (local.get $src) (i32.add (i32.mul (local.get $stride) (i32.const 15)) (i32.const 64)))
    (loop $rows
      (local.set $i (i32.const 0))
      (loop $columns
        (local.set $p (i32.add (local.get $src) (i32.add
          (i32.mul (local.get $row) (local.get $stride)) (i32.shl (local.get $i) (i32.const 2)))))
        (local.set $dst (i32.add (global.get $vpYPlane) (i32.add (i32.shl (local.get $row) (i32.const 4)) (local.get $i))))
        (local.set $uv (i32.add (global.get $vpUVPlanes) (i32.add (i32.shl (local.get $row) (i32.const 2))
          (i32.shr_u (local.get $i) (i32.const 1)))))
        (local.set $a (v128.load (local.get $p)))
        (local.set $b (v128.load offset=16 (local.get $p)))
        (local.set $ra (v128.and (local.get $a) (i32x4.splat (i32.const 0xff00ff))))
        (local.set $rb (v128.and (local.get $b) (i32x4.splat (i32.const 0xff00ff))))
        (local.set $ga (v128.and (i32x4.shr_u (local.get $a) (i32.const 8)) (i32x4.splat (i32.const 255))))
        (local.set $gb (v128.and (i32x4.shr_u (local.get $b) (i32.const 8)) (i32x4.splat (i32.const 255))))
        (v128.store64_lane offset=0 0 (local.get $dst)
          (i8x16.shuffle 0 4 8 12 16 20 24 28 0 0 0 0 0 0 0 0
            (call $vpLuma4 (local.get $ra) (local.get $ga)) (call $vpLuma4 (local.get $rb) (local.get $gb))))
        (local.set $r (call $vpPairSum (local.get $ra) (local.get $rb)))
        (local.set $g (call $vpPairSum (local.get $ga) (local.get $gb)))
        (local.set $p (i32.add (local.get $p) (local.get $stride)))
        (local.set $a (v128.load (local.get $p)))
        (local.set $b (v128.load offset=16 (local.get $p)))
        (local.set $ra (v128.and (local.get $a) (i32x4.splat (i32.const 0xff00ff))))
        (local.set $rb (v128.and (local.get $b) (i32x4.splat (i32.const 0xff00ff))))
        (local.set $ga (v128.and (i32x4.shr_u (local.get $a) (i32.const 8)) (i32x4.splat (i32.const 255))))
        (local.set $gb (v128.and (i32x4.shr_u (local.get $b) (i32.const 8)) (i32x4.splat (i32.const 255))))
        (v128.store64_lane offset=16 0 (local.get $dst)
          (i8x16.shuffle 0 4 8 12 16 20 24 28 0 0 0 0 0 0 0 0
            (call $vpLuma4 (local.get $ra) (local.get $ga)) (call $vpLuma4 (local.get $rb) (local.get $gb))))
        (local.set $r (i16x8.add (local.get $r) (call $vpPairSum (local.get $ra) (local.get $rb))))
        (local.set $g (i16x8.add (local.get $g) (call $vpPairSum (local.get $ga) (local.get $gb))))
        (call $vpStoreUV (local.get $uv) (local.get $r) (local.get $g))
        (br_if $columns (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 8))) (i32.const 16))))
      (br_if $rows (i32.lt_u (local.tee $row (i32.add (local.get $row) (i32.const 2))) (i32.const 16)))))

  ;; The decoder pins the source window until VP8 finishes the strip.
  (func $borrowDecoderTile (param $ptr i32)
    (call $webpSpan (local.get $ptr) (i32.const 384))
    (memory.copy $bandMemory 0 (global.get $band_vpPackedYUV) (local.get $ptr) (i32.const 384)))

  ;; Packed input contains 256 Y bytes followed by 64 U and 64 V per macroblock.
  (func $yuv (param $packed i32) (param $mb i32) (param $w i32) (param $h i32) (param $x i32) (param $y i32)
    (local $src i32) (local $dst i32) (local $count i32) (local $i i32) (local $last i32)
    (if (local.get $packed) (then
      (if (i32.lt_s (local.get $packed) (i32.const 0)) (then
        (call $borrowDecoderTile (i32.sub (i32.mul (local.get $mb) (i32.const 384)) (local.get $packed)))
        (return)))
      (local.set $src (i32.add (global.get $input) (i32.mul (local.get $mb) (i32.const 384))))
      (call $webpSpan (local.get $src) (i32.const 384))
      (memory.copy (global.get $vpPackedYUV) (local.get $src) (i32.const 384))
      (return)))
    (local.set $src (call $addr (global.get $input) (i32.add (i32.mul (local.get $y) (local.get $w)) (local.get $x))))
    (local.set $count (i32.sub (local.get $w) (local.get $x)))
    (if (i32.and (i32.ge_u (local.get $count) (i32.const 16))
                 (i32.ge_u (i32.sub (local.get $h) (local.get $y)) (i32.const 16))) (then
      (call $vpYuv16 (local.get $src) (i32.shl (local.get $w) (i32.const 2)))
      (return)))
    ;; Pad the last column and row in transform scratch before the DCT.
    (if (i32.gt_u (local.get $count) (i32.const 16)) (then (local.set $count (i32.const 16))))
    (local.set $count (i32.shl (local.get $count) (i32.const 2)))
    (local.set $dst (global.get $vpTransformRows))
    (loop $rows
      (call $webpSpan (local.get $src) (local.get $count))
      (memory.copy (local.get $dst) (local.get $src) (local.get $count))
      (if (i32.lt_u (local.get $count) (i32.const 64)) (then
        (local.set $i (local.get $count))
        (local.set $last (i32.load (i32.sub (i32.add (local.get $dst) (local.get $count)) (i32.const 4))))
        (loop $pad
          (i32.store (i32.add (local.get $dst) (local.get $i)) (local.get $last))
          (br_if $pad (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 4))) (i32.const 64))))))
      (if (i32.lt_u (local.tee $y (i32.add (local.get $y) (i32.const 1))) (local.get $h)) (then
        (local.set $src (call $addr (local.get $src) (local.get $w)))))
      (br_if $rows (i32.lt_u (local.tee $dst (i32.add (local.get $dst) (i32.const 64))) (i32.add (global.get $vpTransformRows) (i32.const 1024)))))
    (call $vpYuv16 (global.get $vpTransformRows) (i32.const 64)))

  ;; Each edge holds 16 Y, 8 U, 8 V samples and 9 nonzero contexts.
  (func $dcPrediction (param $dst i32) (param $side i32) (param $top i32) (param $left i32)
    (param $x i32) (param $y i32) (result i32)
    (local $sum i32) (local $count i32) (local $i i32) (local $mean i32)
    (local.set $mean (i32.const 128))
    (if (local.get $x) (then (local.set $count (local.get $side))))
    (if (local.get $y) (then (local.set $count (i32.add (local.get $count) (local.get $side)))))
    (if (local.get $count) (then
      (loop $edge
        (if (local.get $x) (then (local.set $sum (i32.add (local.get $sum)
          (i32.load8_u (i32.add (local.get $left) (local.get $i)))))))
        (if (local.get $y) (then (local.set $sum (i32.add (local.get $sum)
          (i32.load8_u (i32.add (local.get $top) (local.get $i)))))))
        (br_if $edge (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (local.get $side))))
      (local.set $mean (i32.div_u (i32.add (local.get $sum) (i32.shr_u (local.get $count) (i32.const 1))) (local.get $count)))))
    (memory.fill (local.get $dst) (local.get $mean) (i32.mul (local.get $side) (local.get $side)))
    (local.get $mean))

  ;; Compare luma predictors on alternating rows. Prefer DC on ties.
  (func $sad (param $a v128) (param $b v128) (result v128)
    (i16x8.extadd_pairwise_i8x16_u
      (v128.or (i8x16.sub_sat_u (local.get $a) (local.get $b)) (i8x16.sub_sat_u (local.get $b) (local.get $a)))))
  (func $total (param $v v128) (result i32)
    (local.set $v (i32x4.extadd_pairwise_i16x8_u (local.get $v)))
    (local.set $v (i32x4.add (local.get $v)
      (i8x16.shuffle 8 9 10 11 12 13 14 15 0 1 2 3 4 5 6 7 (local.get $v) (local.get $v))))
    (i32.add (i32x4.extract_lane 0 (local.get $v)) (i32x4.extract_lane 1 (local.get $v))))
  ;; TrueMotion predicts top + left - top_left with clipping.
  (func $tmRow (param $top v128) (param $left v128) (param $corner v128) (result v128)
    (i8x16.sub_sat_u (i8x16.add_sat_u (local.get $top) (i8x16.sub_sat_u (local.get $left) (local.get $corner)))
      (i8x16.sub_sat_u (local.get $corner) (local.get $left))))

  (func $direction (param $top i32) (param $x i32) (param $y i32) (param $mean i32) (result i32)
    (local $i i32) (local $dcSad v128) (local $vSad v128) (local $hSad v128)
    (local $pixels v128) (local $v v128) (local $mode i32) (local $best i32)
    (local $tmSad v128) (local $corner v128) (local $left v128)
    (local.set $v (v128.load (local.get $top)))
    ;; Save the previous row's last sample before reconstruction replaces it.
    (local.set $corner (v128.load8_splat offset=41 (global.get $vpLeftEdge)))
    (i32.store8 offset=41 (global.get $vpLeftEdge) (i8x16.extract_lane_u 15 (local.get $v)))
    (loop $sample
      (local.set $pixels (call $webp.vpYPlane.v128.load (i32.shl (local.get $i) (i32.const 4))))
      (local.set $dcSad (i16x8.add (local.get $dcSad) (call $sad (local.get $pixels) (i8x16.splat (local.get $mean)))))
      (local.set $vSad (i16x8.add (local.get $vSad) (call $sad (local.get $pixels) (local.get $v))))
      (local.set $left (call $webp.vpLeftEdge.v128.load8_splat (local.get $i)))
      (local.set $hSad (i16x8.add (local.get $hSad) (call $sad (local.get $pixels) (local.get $left))))
      (local.set $tmSad (i16x8.add (local.get $tmSad) (call $sad (local.get $pixels)
        (call $tmRow (local.get $v) (local.get $left) (local.get $corner)))))
      (br_if $sample (i32.lt_u (local.tee $i (i32.add (local.get $i) (select (i32.const 1) (i32.const 2) (global.get $vpDetailed)))) (i32.const 16))))
    ;; Detailed trials score every row and reduce the DC preference.
    (local.set $best (i32.shr_u (i32.mul (call $total (local.get $dcSad))
      (select (i32.const 6) (i32.const 4) (global.get $vpDetailed))) (i32.const 3)))
    (if (local.get $y) (then
      (if (i32.lt_u (call $total (local.get $vSad)) (local.get $best)) (then
        (local.set $mode (i32.const 1))
        (local.set $best (call $total (local.get $vSad)))))))
    (if (local.get $x) (then
      (if (i32.lt_u (call $total (local.get $hSad)) (local.get $best)) (then
        (local.set $mode (i32.const 2))
        (local.set $best (call $total (local.get $hSad)))))))
    (if (i32.and (i32.ne (local.get $x) (i32.const 0)) (i32.ne (local.get $y) (i32.const 0))) (then
      (if (i32.lt_u (call $total (local.get $tmSad)) (local.get $best)) (then
        (local.set $mode (i32.const 3))))))
    (if (local.get $mode) (then
      (local.set $i (i32.const 0))
      (loop $predict
        (local.set $left (call $webp.vpLeftEdge.v128.load8_splat (local.get $i)))
        (call $webp.vpPredictY.v128.store (i32.shl (local.get $i) (i32.const 4))
          (if (result v128) (i32.eq (local.get $mode) (i32.const 3))
            (then (call $tmRow (local.get $v) (local.get $left) (local.get $corner)))
            (else (select (local.get $v) (local.get $left) (i32.eq (local.get $mode) (i32.const 1))))))
        (br_if $predict (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (i32.const 16))))))
    (local.get $mode))

  ;; U and V share a prediction mode. Score both 8x8 planes together
  ;; before either reconstructed edge overwrites its neighbour.
  (func $uvDirection (param $top i32) (param $x i32) (param $y i32) (result i32)
    (local $u i32) (local $v i32) (local $i i32) (local $best i32) (local $mode i32)
    (local $pixels v128) (local $dc v128) (local $vert v128) (local $hor v128)
    (local $m i32) (local $j i32) (local $cost i32) (local $corner v128)
    (local.set $u (call $dcPrediction (global.get $vpPredictU) (i32.const 8) (local.get $top) (i32.add (global.get $vpLeftEdge) (i32.const 16)) (local.get $x) (local.get $y)))
    (local.set $v (call $dcPrediction (global.get $vpPredictV) (i32.const 8) (i32.add (local.get $top) (i32.const 8)) (i32.add (global.get $vpLeftEdge) (i32.const 24)) (local.get $x) (local.get $y)))
    (local.set $dc (i8x16.shuffle 0 0 0 0 0 0 0 0 16 16 16 16 16 16 16 16
      (i8x16.splat (local.get $u)) (i8x16.splat (local.get $v))))
    (local.set $vert (v128.load (local.get $top)))
    (local.set $corner (i8x16.shuffle 0 0 0 0 0 0 0 0 1 1 1 1 1 1 1 1 (v128.load (global.get $vpUvCorner)) (local.get $vert)))
    (i32.store8 (global.get $vpUvCorner) (i8x16.extract_lane_u 7 (local.get $vert)))
    (i32.store8 offset=1 (global.get $vpUvCorner) (i8x16.extract_lane_u 15 (local.get $vert)))
    (local.set $best (i32.const 2147483647))
    (loop $candidate
      (block $skip
        (br_if $skip (i32.and (i32.and (local.get $m) (i32.const 1)) (i32.eqz (local.get $y))))
        (br_if $skip (i32.and (i32.shr_u (local.get $m) (i32.const 1)) (i32.eqz (local.get $x))))
        (local.set $i (i32.const 0))
        (loop $rows
          (local.set $hor (i8x16.shuffle 0 0 0 0 0 0 0 0 8 8 8 8 8 8 8 8
            (call $webp.vpLeftEdge.v128.load.16 (i32.shr_u (local.get $i) (i32.const 3))) (v128.const i32x4 0 0 0 0)))
          (local.set $pixels (select
            (select (call $tmRow (local.get $vert) (local.get $hor) (local.get $corner)) (local.get $hor) (i32.eq (local.get $m) (i32.const 3)))
            (select (local.get $vert) (local.get $dc) (local.get $m)) (i32.ge_u (local.get $m) (i32.const 2))))
          (call $webp.vpPredictU.v128.store64_lane.lane0 (local.get $i) (local.get $pixels))
          (call $webp.vpPredictV.v128.store64_lane.lane1 (local.get $i) (local.get $pixels))
          (br_if $rows (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 8))) (i32.const 64))))
        ;; Price UV mode signaling in the same units as tileScore.
        (local.set $cost (i32.mul (i32.const 8)
          (i32.and (i32.shr_u (i32.const 0x190e0c00) (i32.shl (local.get $m) (i32.const 3))) (i32.const 255))))
        (local.set $j (i32.const 0))
        (loop $tiles
          (local.set $cost (i32.add (local.get $cost) (call $tileScore
            (i32.add (i32.shl (i32.and (local.get $j) (i32.const 6)) (i32.const 4))
              (i32.shl (i32.and (local.get $j) (i32.const 1)) (i32.const 2))) (i32.const 8) (i32.const 8))))
          (br_if $skip (i32.ge_u (local.get $cost) (local.get $best)))
          (br_if $tiles (i32.lt_u (local.tee $j (i32.add (local.get $j) (i32.const 1))) (i32.const 8))))
        (local.set $best (local.get $cost))
        (local.set $mode (local.get $m))
        (memory.copy (global.get $vpBestUV) (global.get $vpPredictUV) (i32.const 128)))
      (br_if $candidate (i32.lt_u (local.tee $m (i32.add (local.get $m) (i32.const 1))) (i32.const 4))))
    (memory.copy (global.get $vpPredictUV) (global.get $vpBestUV) (i32.const 128))
    (local.get $mode))

  (func $plane (param $src i32) (param $prediction i32) (param $side i32) (param $top i32) (param $left i32)
    (param $aboveCtx i32) (param $leftCtx i32) (param $x i32) (param $y i32) (param $mb i32)
    (local $i i32) (local $j i32) (local $block i32) (local $pixel i32) (local $dcPtr i32)
    (local $luma i32) (local $last i32) (local $mean i32)
    (global.set $vpChromaCarry (i32.const 0))
    (local.set $luma (i32.eq (local.get $side) (i32.const 16)))
    (if (local.get $luma) (then
      (local.set $mean (call $dcPrediction (global.get $vpPredictY) (local.get $side) (local.get $top) (local.get $left)
        (local.get $x) (local.get $y)))
      (i32.store8 (i32.add (global.get $vpModes) (local.get $mb)) (i32.or (i32.load8_u (i32.add (global.get $vpModes) (local.get $mb)))
        (i32.shl (call $direction (local.get $top) (local.get $x) (local.get $y) (local.get $mean)) (i32.const 1))))))
    (local.set $last (i32.sub (local.get $side) (i32.const 4)))
    (local.set $block (global.get $vpTransformRows))
    (local.set $dcPtr (global.get $vpCoeffs4))
    (loop $rows
      (local.set $i (i32.const 0))
      (loop $cols
        (local.set $pixel (i32.add (i32.mul (local.get $j) (local.get $side)) (local.get $i)))
        (call $forward (i32.add (local.get $src) (local.get $pixel))
          (i32.add (local.get $prediction) (local.get $pixel)) (local.get $side) (local.get $block))
        (i32.store (local.get $dcPtr) (i32.load (local.get $block)))
        (local.set $dcPtr (i32.add (local.get $dcPtr) (i32.const 4)))
        (local.set $block (i32.add (local.get $block) (i32.const 64)))
        (br_if $cols (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 4))) (local.get $side))))
      (br_if $rows (i32.lt_u (local.tee $j (i32.add (local.get $j) (i32.const 4))) (local.get $side))))
    (if (local.get $luma) (then
      (call $walsh (global.get $vpCoeffs4))
      (call $walsh (global.get $vpCoeffs4))
      (call $matrixShift (global.get $vpCoeffs4) (i32.const 1) (i32.const 1))
      (call $coefficients (global.get $vpCoeffs4) (i32.const 1) (i32.add (local.get $aboveCtx) (i32.const 8)) (i32.add (global.get $vpLeftEdge) (i32.const 40)))
      (call $walsh (global.get $vpCoeffs4))
      (call $walsh (global.get $vpCoeffs4))
      (call $matrixShift (global.get $vpCoeffs4) (i32.const 3) (i32.const 3))))
    (local.set $block (global.get $vpTransformRows))
    (local.set $dcPtr (global.get $vpCoeffs4))
    (local.set $j (i32.const 0))
    (loop $encodeRows
      (local.set $i (i32.const 0))
      (loop $encodeCols
        (call $coefficients (local.get $block) (select (i32.const 0) (i32.const 2) (local.get $luma))
          (i32.add (local.get $aboveCtx) (i32.shr_u (local.get $i) (i32.const 2)))
          (i32.add (local.get $leftCtx) (i32.shr_u (local.get $j) (i32.const 2))))
        ;; Interior blocks never contribute to the next prediction.
        (if (i32.or (i32.eq (local.get $i) (local.get $last)) (i32.eq (local.get $j) (local.get $last))) (then
          (if (local.get $luma) (then (i32.store (local.get $block) (i32.load (local.get $dcPtr)))))
          (local.set $pixel (i32.add (local.get $src) (i32.add (i32.mul (local.get $j) (local.get $side)) (local.get $i))))
          (call $reconstruct (local.get $pixel) (local.get $side) (local.get $block))))
        (local.set $dcPtr (i32.add (local.get $dcPtr) (i32.const 4)))
        (local.set $block (i32.add (local.get $block) (i32.const 64)))
        (br_if $encodeCols (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 4))) (local.get $side))))
      (br_if $encodeRows (i32.lt_u (local.tee $j (i32.add (local.get $j) (i32.const 4))) (local.get $side))))
    (local.set $i (i32.const 0))
    (loop $save
      (local.set $src (i32.add (local.get $src) (local.get $side)))
      (i32.store8 (i32.add (local.get $left) (local.get $i)) (i32.load8_u (i32.sub (local.get $src) (i32.const 1))))
      (br_if $save (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (local.get $side))))
    (memory.copy (local.get $top) (i32.sub (local.get $src) (local.get $side)) (local.get $side)))

  ;; Estimate two-dimensional activity in disjoint 2x2 cells. Counting both
  ;; axes keeps strong horizontal edges out of the smooth segment.
  (func $smoothMB (result i32)
    (local $p i32) (local $row v128) (local $sum v128)
    (local.set $p (global.get $vpYPlane))
    (loop $sample
      (local.set $row (v128.load (local.get $p)))
      (local.set $sum (i16x8.add (local.get $sum)
        (i16x8.add
          (call $sad (local.get $row) (i8x16.shuffle 1 0 3 2 5 4 7 6 9 8 11 10 13 12 15 14 (local.get $row) (local.get $row)))
          (call $sad (local.get $row) (v128.load offset=16 (local.get $p))))))
      (br_if $sample (i32.lt_u (local.tee $p (i32.add (local.get $p) (i32.const 32))) (i32.const 4256))))
    (call $total (local.get $sum)))

  ;; Four-pixel differences within each 8x8 quadrant measure broader
  ;; contrast independently of the adjacent-pixel predictor decision.
  (func $contrast (result i32)
    (local $p i32) (local $sum v128) (local $a v128)
    (local.set $p (global.get $vpYPlane))
    (loop $sample
      (local.set $a (v128.load (local.get $p)))
      (local.set $sum (i16x8.add (local.get $sum)
        (i16x8.add
          (call $sad (local.get $a) (i8x16.shuffle 4 5 6 7 0 1 2 3 12 13 14 15 8 9 10 11 (local.get $a) (local.get $a)))
          (call $sad (local.get $a) (v128.load offset=64 (local.get $p))))))
      (local.set $p (i32.add (local.get $p) (select (i32.const 80) (i32.const 16)
        (i32.eq (i32.and (i32.sub (local.get $p) (global.get $vpYPlane)) (i32.const 127)) (i32.const 48)))))
      (br_if $sample (i32.lt_u (local.get $p) (i32.const 4256))))
    (call $total (local.get $sum)))
