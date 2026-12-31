  ;; Each entry stores the visited nodes in the low half and branch bits
  ;; in the high half, in decoder tree order.

  (data $modePaths "\01\00\00\00\03\00\01\00\07\00\03\00\1f\00\07\00\4f\00\0f\00\3f\00\17\00\3f\00\37\00\cf\00\4f\00\cf\01\cf\00\cf\01\cf\01")
  (global $vpBlocks (mut i32) (i32.const 0))

  ;; The same path is used to price a candidate and to emit its mode.
  (func $vpPath (param $context i32) (param $mode i32) (param $emit i32) (result i32)
    (local $path i32) (local $mask i32) (local $bit i32) (local $p i32) (local $cost i32) (local $node i32)
    (local.set $path (call $webp.vpModePaths.i32.load (i32.shl (local.get $mode) (i32.const 2))))
    (local.set $mask (i32.and (local.get $path) (i32.const 511)))
    (loop $bits
      (local.set $node (i32.ctz (local.get $mask)))
      (local.set $bit (i32.and (i32.shr_u (local.get $path) (i32.add (local.get $node) (i32.const 16))) (i32.const 1)))
      (local.set $p (call $webp.vpModeProbs.i32.load8_u (i32.add (i32.mul (local.get $context) (i32.const 9)) (local.get $node))))
      (if (local.get $emit)
        (then (call $bool (local.get $p) (local.get $bit)))
        (else (local.set $cost (i32.add (local.get $cost)
          (call $vpCost (select (i32.sub (i32.const 256) (local.get $p)) (local.get $p) (local.get $bit)))))))
      (br_if $bits (local.tee $mask (i32.and (local.get $mask) (i32.sub (local.get $mask) (i32.const 1))))))
    (i32.shr_u (i32.add (local.get $cost) (i32.const 64)) (i32.const 7)))

  (func $initSmall (param $ptr i32)
    (local $i i32)
    (memory.init $intraModes (global.get $vpModeProbs) (i32.const 0) (i32.const 900))
    (memory.init $modePaths (global.get $vpModePaths) (i32.const 0) (i32.const 40))
    (global.set $vpBlocks (local.get $ptr))
    (loop $costs
      (call $webp.vpCosts.i32.store8 (local.get $i)
        (call $vpPath (i32.div_u (local.get $i) (i32.const 10)) (i32.rem_u (local.get $i) (i32.const 10)) (i32.const 0)))
      (br_if $costs (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (i32.const 1000)))))

  ;; One 16-bit context/mode pair for each of the 16 tiles.
  (func $smallModes (param $mb i32) (result i32)
    (local $p i32)
    (local.set $p (i32.add (global.get $vpBlocks) (i32.shl (local.get $mb) (i32.const 5))))
    (call $webpSpan (local.get $p) (i32.const 32))
    (local.get $p))

  (func $emitSmall (param $mb i32)
    (local $p i32) (local $v i32) (local $i i32)
    (local.set $p (call $smallModes (local.get $mb)))
    (loop $modes
      (local.set $v (i32.load16_u (i32.add (local.get $p) (local.get $i))))
      (drop (call $vpPath (i32.shr_u (local.get $v) (i32.const 4)) (i32.and (local.get $v) (i32.const 15)) (i32.const 1)))
      (br_if $modes (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 2))) (i32.const 32)))))

  (func $vpTile (param $p i32) (result v128)
    (v128.load32_lane offset=48 3 (local.get $p)
      (v128.load32_lane offset=32 2 (local.get $p)
        (v128.load32_lane offset=16 1 (local.get $p) (v128.load32_zero (local.get $p))))))

  (func $putTile (param $p i32) (param $v v128)
    (call $vpPutRow0 (local.get $p) (local.get $v))
    (call $vpPutRow1 (local.get $p) (local.get $v))
    (call $vpPutRow2 (local.get $p) (local.get $v))
    (call $vpPutRow3 (local.get $p) (local.get $v)))

  ;; Ten predictors follow the edge contexts. The three-tap filter is the
  ;; rounded average of the center and the truncated average of its sides.
  (func $vpCandidates (param $above i32) (param $left i32) (param $corner i32) (param $ext i32)
    (local $a v128) (local $b v128) (local $v v128) (local $two v128) (local $three v128)
    (local $sum i32)
    (local.set $a (v128.load32_zero (local.get $left)))
    (local.set $b (v128.load32_zero (local.get $above)))
    (local.set $sum (call $total (i16x8.extadd_pairwise_i8x16_u (i8x16.shuffle 0 1 2 3 16 17 18 19 4 4 4 4 4 4 4 4 (local.get $a) (local.get $b)))))
    (v128.store (global.get $vpPredictionTile) (i8x16.splat (i32.shr_u (i32.add (local.get $sum) (i32.const 4)) (i32.const 3))))
    (v128.store (i32.add (global.get $vpPredictionTile) (i32.const 16)) (call $tmRow
      (i8x16.shuffle 0 0 1 1 2 2 3 3 0 0 1 1 2 2 3 3 (local.get $b) (local.get $b))
      (i8x16.shuffle 0 1 0 1 0 1 0 1 3 2 3 2 3 2 3 2 (local.get $a) (local.get $a)) (i8x16.splat (local.get $corner))))
    (local.set $b (i32x4.replace_lane 1 (local.get $b) (local.get $ext)))
    (local.set $v (i8x16.replace_lane 5
      (i8x16.shuffle 3 3 2 1 0 0 16 17 18 19 20 21 22 23 23 23 (local.get $a) (local.get $b)) (local.get $corner)))
    (local.set $a (i8x16.shuffle 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 15 (local.get $v) (local.get $v)))
    (local.set $b (i8x16.shuffle 2 3 4 5 6 7 8 9 10 11 12 13 14 15 15 15 (local.get $v) (local.get $v)))
    (local.set $two (i8x16.avgr_u (local.get $a) (local.get $b)))
    (local.set $three (i8x16.avgr_u (local.get $a) (i8x16.sub (i8x16.avgr_u (local.get $v) (local.get $b))
      (v128.and (v128.xor (local.get $v) (local.get $b)) (i8x16.splat (i32.const 1))))))
    ;; Emit modes 2..9 directly in DCT pair order. Indices 0..15
    ;; select three-tap samples, 16..30 two-tap, 31 bottom-left.
    (local.set $two (i8x16.replace_lane 15 (local.get $two) (i8x16.extract_lane_u 0 (local.get $v))))
    (v128.store (i32.add (global.get $vpPredictionTile) (i32.const 32)) (i8x16.shuffle 5 5 6 6 7 7 8 8 5 5 6 6 7 7 8 8 (local.get $three) (local.get $two)))
    (v128.store (i32.add (global.get $vpPredictionTile) (i32.const 48)) (i8x16.shuffle 3 2 3 2 3 2 3 2 0 1 0 1 0 1 0 1 (local.get $three) (local.get $two)))
    (v128.store (i32.add (global.get $vpPredictionTile) (i32.const 64)) (i8x16.shuffle 6 7 7 8 8 9 9 10 9 8 10 9 11 10 12 11 (local.get $three) (local.get $two)))
    (v128.store (i32.add (global.get $vpPredictionTile) (i32.const 80)) (i8x16.shuffle 4 3 5 4 6 5 7 6 1 2 2 3 3 4 4 5 (local.get $three) (local.get $two)))
    (v128.store (i32.add (global.get $vpPredictionTile) (i32.const 96)) (i8x16.shuffle 20 4 21 5 22 6 23 7 2 3 4 20 5 21 6 22 (local.get $three) (local.get $two)))
    (v128.store (i32.add (global.get $vpPredictionTile) (i32.const 112)) (i8x16.shuffle 21 6 22 7 23 8 24 9 7 22 8 23 9 24 11 10 (local.get $three) (local.get $two)))
    (v128.store (i32.add (global.get $vpPredictionTile) (i32.const 128)) (i8x16.shuffle 19 18 4 3 5 19 6 4 16 17 1 2 17 18 2 3 (local.get $three) (local.get $two)))
    (v128.store (i32.add (global.get $vpPredictionTile) (i32.const 144)) (i8x16.shuffle 18 17 2 1 17 16 1 0 31 16 31 0 31 31 31 31 (local.get $three) (local.get $two))))

  ;; Both luma and chroma share a step size. Hoist the reciprocal
  ;; calculation out of the per-candidate transform loop.
  (global $vpInvAC (mut v128) (v128.const i32x4 0 0 0 0))
  (global $vpInvDC (mut v128) (v128.const i32x4 0 0 0 0))
  (global $vpStepAC (mut v128) (v128.const i32x4 0 0 0 0))
  (global $vpStepDC (mut v128) (v128.const i32x4 0 0 0 0))
  (global $vpTailSlope (mut i32) (i32.const 0))
  (func $vpSteps
    ;; Scale the sparse-tail penalty once per macroblock. Use the base AC
    ;; step for every plane, including Y2 which has a larger transform step.
    (global.set $vpTailSlope (call $minU (i32.const 3)
      (i32.shr_u (i32.sub (global.get $ac) (call $minU (global.get $ac) (i32.const 32))) (i32.const 3))))
    (global.set $vpStepAC (i16x8.splat (global.get $ac)))
    (global.set $vpStepDC (i16x8.replace_lane 0 (global.get $vpStepAC) (global.get $dc)))
    (global.set $vpInvAC (i32x4.splat (i32.div_u (i32.const 65536) (global.get $ac))))
    (global.set $vpInvDC (i32x4.replace_lane 0 (global.get $vpInvAC)
      (i32.div_u (i32.const 65536) (global.get $dc)))))

  ;; Compare predictors using transform-domain distortion and estimates of
  ;; the cost of nonzero levels and of scanning up to the last nonzero.
  (func $tileScore (param $offset i32) (param $stride i32) (param $price i32) (result i32)
    (call $project (call $loadTile (i32.add (global.get $vpUVPlanes) (local.get $offset)) (local.get $stride))
      (call $loadTile (i32.add (global.get $vpPredictUV) (local.get $offset)) (local.get $stride)) (i32.const 0) (local.get $price)))

  (func $estimateLevelPlusOne (param $x v128) (param $inv v128) (result v128)
    ;; Magnitudes and reciprocals fit signed words with zero upper halves.
    ;; Fold +1 for the rate estimate into the Q16 rounding bias.
    (i32x4.shr_u (i32x4.add (i32x4.splat (i32.const 89536))
      (i32x4.dot_i16x8_s (local.get $x) (local.get $inv))) (i32.const 16)))

  (func $scoreColumns (param $a v128) (param $b v128) (param $c v128) (param $d v128)
    (param $price i32) (result i32)
    (local $qa v128) (local $qb v128) (local $qc v128) (local $qd v128)
    (local $sum v128) (local $mask i32) (local $ab v128) (local $cd v128)
    (local $cost v128) (local $last i32) (local $nz i32) (local $lambda i32)
    (local.set $a (i32x4.abs (local.get $a)))
    (local.set $qa (call $estimateLevelPlusOne (local.get $a) (global.get $vpInvDC)))
    (local.set $b (i32x4.abs (local.get $b)))
    (local.set $qb (call $estimateLevelPlusOne (local.get $b) (global.get $vpInvAC)))
    (local.set $c (i32x4.abs (local.get $c)))
    (local.set $qc (call $estimateLevelPlusOne (local.get $c) (global.get $vpInvAC)))
    (local.set $d (i32x4.abs (local.get $d)))
    (local.set $qd (call $estimateLevelPlusOne (local.get $d) (global.get $vpInvAC)))
    (local.set $ab (i16x8.narrow_i32x4_s (local.get $qa) (local.get $qb)))
    (local.set $cd (i16x8.narrow_i32x4_s (local.get $qc) (local.get $qd)))
    ;; Transposed zigzag indices. Saturation preserves the q+1 > 1 test.
    (local.set $mask (i8x16.bitmask (i8x16.gt_s
      (i8x16.shuffle 0 4 1 2 5 8 12 9 6 3 7 10 13 14 11 15
        (i8x16.narrow_i16x8_s (local.get $ab) (local.get $cd)) (v128.const i32x4 0 0 0 0))
      (i8x16.splat (i32.const 1)))))
    (local.set $ab (i16x8.sub (local.get $ab) (i16x8.splat (i32.const 1))))
    (local.set $cd (i16x8.sub (local.get $cd) (i16x8.splat (i32.const 1))))
    (local.set $ab (i16x8.sub (i16x8.narrow_i32x4_s (local.get $a) (local.get $b))
      (i16x8.mul (local.get $ab) (global.get $vpStepDC))))
    (local.set $cd (i16x8.sub (i16x8.narrow_i32x4_s (local.get $c) (local.get $d))
      (i16x8.mul (local.get $cd) (global.get $vpStepAC))))
    (local.set $sum (i32x4.add (i32x4.dot_i16x8_s (local.get $ab) (local.get $ab))
      (i32x4.dot_i16x8_s (local.get $cd) (local.get $cd))))
    ;; Float bits approximate log2(1 + level) in Q23 plus the exponent bias.
    (local.set $cost (i32x4.add
      (i32x4.add (f32x4.convert_i32x4_s (local.get $qa)) (f32x4.convert_i32x4_s (local.get $qb)))
      (i32x4.add (f32x4.convert_i32x4_s (local.get $qc)) (f32x4.convert_i32x4_s (local.get $qd)))))
    (local.set $nz (i32.popcnt (local.get $mask)))
    (local.set $last (i32.sub (i32.const 32) (i32.clz (local.get $mask))))
    (local.set $sum (i32x4.add (local.get $sum) (i8x16.shuffle 8 9 10 11 12 13 14 15 0 1 2 3 4 5 6 7 (local.get $sum) (local.get $sum))))
    (local.set $cost (i32x4.add (local.get $cost) (i8x16.shuffle 8 9 10 11 12 13 14 15 0 1 2 3 4 5 6 7 (local.get $cost) (local.get $cost))))
    (local.set $lambda (i32.mul (global.get $ac) (global.get $ac)))
    ;; Distortion in units of step²/1024 plus the estimated rate.
    (i32.add
      (select (i32.const 80) (i32.const 0) (i32.and (local.get $mask) (i32.const 65534)))
      (i32.add
        (i32.div_u (i32.shl (i32.add (i32x4.extract_lane 0 (local.get $sum))
          (i32x4.extract_lane 1 (local.get $sum))) (i32.const 10)) (local.get $lambda))
        (i32.mul (local.get $price)
          (i32.add (i32.add (i32.mul (local.get $last) (i32.const 4)) (i32.mul (local.get $nz) (i32.const 6)))
            ;; -16 * bits(1.0f) modulo 2^32 = 0x08000000.
            (i32.shr_u (i32.add (i32.const 0x08000000) (i32.add (i32x4.extract_lane 0 (local.get $cost))
              (i32x4.extract_lane 1 (local.get $cost)))) (i32.const 19)))))))

  (func $smallPlane (param $top i32) (param $x i32) (param $y i32) (param $mb i32) (param $right i32)
    (local $i i32) (local $u i32) (local $v i32) (local $p i32) (local $a i32) (local $b i32)
    (local $corner i32) (local $ctx i32) (local $m i32) (local $best i32) (local $mode i32)
    (local $pixels v128) (local $pred v128) (local $score i32) (local $entry i32) (local $ext i32)
    (local.set $entry (call $smallModes (local.get $mb)))
    (local.set $corner (select (select (i32.load8_u offset=41 (global.get $vpLeftEdge)) (i32.const 129) (local.get $x)) (i32.const 127) (local.get $y)))
    (i32.store8 offset=41 (global.get $vpLeftEdge) (i32.load8_u offset=15 (local.get $top)))
    (if (i32.eqz (local.get $y)) (then (memory.fill (local.get $top) (i32.const 127) (i32.const 16))))
    (if (i32.eqz (local.get $x)) (then (memory.fill (global.get $vpLeftEdge) (i32.const 129) (i32.const 16))))
    (local.set $ext (if (result i32) (i32.or (local.get $right) (i32.eqz (local.get $y)))
      (then (i32.mul (i32.load8_u offset=15 (local.get $top)) (i32.const 16843009)))
      (else
        (call $webpSpan (local.get $top) (i32.const 52))
        (i32.load offset=48 (local.get $top)))))
    (loop $tiles
      (local.set $u (i32.and (local.get $i) (i32.const 3)))
      (local.set $v (i32.shr_u (local.get $i) (i32.const 2)))
      (local.set $a (call $addr (local.get $top) (local.get $u)))
      (local.set $b (call $addr (global.get $vpLeftEdge) (local.get $v)))
      (local.set $p (i32.add (global.get $vpYPlane) (i32.add (i32.shl (local.get $v) (i32.const 6)) (i32.shl (local.get $u) (i32.const 2)))))
      (if (i32.eqz (local.get $u)) (then
        (if (local.get $v) (then (local.set $corner (i32.load8_u offset=42 (global.get $vpLeftEdge)))))
        (i32.store8 offset=42 (global.get $vpLeftEdge) (i32.load8_u offset=3 (local.get $b)))))
      (call $vpCandidates (local.get $a) (local.get $b) (local.get $corner)
        (select (local.get $ext) (i32.load offset=4 (local.get $a)) (i32.eq (local.get $u) (i32.const 3))))
      (local.set $corner (i32.load8_u offset=3 (local.get $a)))
      (local.set $ctx (i32.add (i32.mul (i32.const 10) (i32.load8_u offset=44 (i32.add (local.get $top) (local.get $u))))
        (call $webp.vpLeftEdge.i32.load8_u.44 (local.get $v))))
      (if (i32.ge_u (local.get $ctx) (i32.const 100)) (then unreachable))
      ;; Compare unsigned packed keys. The greatest legal key has all
      ;; 28 cost bits set and the last candidate in its four mode bits.
      (local.set $best (i32.const 0xfffffff9))
      (local.set $m (i32.const 0))
      (local.set $pixels (call $vpPairs (call $vpTile (local.get $p))))
      (loop $try
        (local.set $score (i32.add
          (call $project (local.get $pixels) (call $webp.vpPredictionTile.v128.load (i32.shl (local.get $m) (i32.const 4)))
            (i32.add (global.get $vpTransformRows) (i32.shl (local.get $m) (i32.const 6))) (i32.const 11))
          (i32.mul (i32.const 13) (call $webp.vpCosts.i32.load8_u (i32.add (i32.mul (local.get $ctx) (i32.const 10)) (local.get $m))))))
        ;; Keep the mode in the low bits so ties select the first prediction.
        (local.set $score (i32.or (i32.shl (local.get $score) (i32.const 4)) (local.get $m)))
        (local.set $best (select (local.get $score) (local.get $best) (i32.lt_u (local.get $score) (local.get $best))))
        (br_if $try (i32.lt_u (local.tee $m (i32.add (local.get $m) (i32.const 1))) (i32.const 10))))
      (local.set $mode (i32.and (local.get $best) (i32.const 15)))
      (i32.store16 (i32.add (local.get $entry) (i32.shl (local.get $i) (i32.const 1))) (i32.or (i32.shl (local.get $ctx) (i32.const 4)) (local.get $mode)))
      (i32.store8 offset=44 (i32.add (local.get $top) (local.get $u)) (local.get $mode))
      (call $webp.vpLeftEdge.i32.store8.44 (local.get $v) (local.get $mode))
      (local.set $pred (call $webp.vpPredictionTile.v128.load (i32.shl (local.get $mode) (i32.const 4))))
      (call $putTile (local.get $p) (call $vpRaster (local.get $pred)))
      ;; Transpose only the selected mode, without repeating the DCT.
      (local.set $m (i32.add (global.get $vpTransformRows) (i32.shl (local.get $mode) (i32.const 6))))
      (call $transpose (global.get $vpTransformRows) (v128.load (local.get $m)) (v128.load offset=16 (local.get $m))
        (v128.load offset=32 (local.get $m)) (v128.load offset=48 (local.get $m)))
      (call $coefficients (global.get $vpTransformRows) (i32.const 3) (i32.add (i32.add (local.get $top) (i32.const 32)) (local.get $u)) (i32.add (i32.add (global.get $vpLeftEdge) (i32.const 32)) (local.get $v)))
      (call $reconstruct (local.get $p) (i32.const 16) (global.get $vpTransformRows))
      (i32.store (local.get $a) (i32.load offset=48 (local.get $p)))
      (local.set $pixels (call $vpTile (local.get $p)))
      (v128.store32_lane 0 (local.get $b) (i8x16.shuffle 3 7 11 15 0 0 0 0 0 0 0 0 0 0 0 0 (local.get $pixels) (local.get $pixels)))
      (br_if $tiles (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (i32.const 16)))))
