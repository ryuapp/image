  ;; Return the number of equal pixels at two positions. One SIMD comparison
  ;; tests four RGBA pixels; clamped callers can compare overlapping strings.
  (func $match (param $p i32) (param $q i32) (param $end i32) (result i32)
    (local $start i32) (local $mask i32)
    (local.set $start (local.get $p))
    (block $done
      (block $short (loop $wide
        (br_if $short (i32.gt_u (i32.add (local.get $p) (i32.const 64)) (local.get $end)))
        (br_if $short (v128.any_true (v128.or
          (v128.or (v128.xor (v128.load (local.get $p)) (v128.load (local.get $q)))
                   (v128.xor (v128.load offset=16 (local.get $p)) (v128.load offset=16 (local.get $q))))
          (v128.or (v128.xor (v128.load offset=32 (local.get $p)) (v128.load offset=32 (local.get $q)))
                   (v128.xor (v128.load offset=48 (local.get $p)) (v128.load offset=48 (local.get $q)))))))
        (local.set $p (i32.add (local.get $p) (i32.const 64)))
        (local.set $q (i32.add (local.get $q) (i32.const 64))) (br $wide)))
      (loop $vectors
        (if (i32.le_u (i32.add (local.get $p) (i32.const 16)) (local.get $end)) (then
          (local.set $mask (i32x4.bitmask (i32x4.ne (v128.load (local.get $p)) (v128.load (local.get $q)))))
          (if (local.get $mask) (then
            (local.set $p (call $addr (local.get $p) (i32.ctz (local.get $mask)))) (br $done)))
          (local.set $p (i32.add (local.get $p) (i32.const 16)))
          (local.set $q (i32.add (local.get $q) (i32.const 16))) (br $vectors))))
      (loop $tail
        (br_if $done (i32.ge_u (local.get $p) (local.get $end)))
        (br_if $done (i32.ne (i32.load (local.get $p)) (i32.load (local.get $q))))
        (local.set $p (i32.add (local.get $p) (i32.const 4)))
        (local.set $q (i32.add (local.get $q) (i32.const 4))) (br $tail)))
    (i32.shr_u (i32.sub (local.get $p) (local.get $start)) (i32.const 2)))

  ;; Mode 12 clamps left + top - topLeft to [0,255]. At most one of the
  ;; positive and negative parts of left - topLeft is nonzero in each lane.
  (func $gradient (param $left v128) (param $top v128) (param $corner v128) (result v128)
    (i8x16.sub_sat_u (i8x16.add_sat_u (local.get $top) (i8x16.sub_sat_u (local.get $left) (local.get $corner)))
      (i8x16.sub_sat_u (local.get $corner) (local.get $left))))

  ;; Estimate the number of magnitude bits in a wrapped green residual.
  (func $resCost (param $d i32) (result i32)
    (local.set $d (i32.shr_s (i32.shl (local.get $d) (i32.const 24)) (i32.const 24)))
    (i32.sub (i32.const 32) (i32.clz (select (local.get $d)
      (i32.sub (i32.const 0) (local.get $d)) (i32.gt_s (local.get $d) (i32.const 0))))))

  ;; Sample the odd rows and columns of each 16x16 tile. Reuse the two
  ;; prediction costs to estimate how much texture the residuals contain.
  (func $planTiles (param $map i32) (param $stride i32) (param $bytes i32) (result i32)
    (local $y i32) (local $x i32) (local $i i32) (local $j i32)
    (local $p i32) (local $q i32) (local $g i32) (local $a i32) (local $b i32) (local $c i32)
    (local $grad i32) (local $avg i32) (local $n i32) (local $score i32)
    (local $sum i32) (local $k i32) (local $height i32)
    (local $tiles i32)
    (local.set $height (i32.div_u (local.get $bytes) (local.get $stride)))
    (local.set $tiles (i32.mul (call $ceilShift (local.get $stride) (i32.const 6))
      (call $ceilShift (local.get $height) (i32.const 4))))
    (call $webpSpan (local.get $map) (local.get $tiles))
    (loop $rows
      (local.set $x (i32.const 0))
      (loop $cols
        (local.set $avg (i32.const 0)) (local.set $grad (i32.const 0)) (local.set $n (i32.const 0))
        (local.set $j (i32.const 1))
        (block $done (loop $sampleRows
          (br_if $done (i32.ge_u (i32.add (local.get $y) (local.get $j)) (local.get $height)))
          (local.set $i (i32.const 4))
          (block $next (loop $samples
            (br_if $next (i32.ge_u (i32.add (local.get $x) (local.get $i)) (local.get $stride)))
            (local.set $p (i32.add (global.get $input) (i32.add (i32.add (local.get $x) (local.get $i))
              (i32.mul (local.get $stride) (i32.add (local.get $y) (local.get $j))))))
            (local.set $q (i32.sub (local.get $p) (local.get $stride)))
            (local.set $g (i32.load8_u offset=1 (local.get $p)))
            (local.set $a (i32.load8_u (i32.sub (local.get $p) (i32.const 3))))
            (local.set $b (i32.load8_u offset=1 (local.get $q)))
            (local.set $c (i32.load8_u (i32.sub (local.get $q) (i32.const 3))))
            (local.set $avg (i32.add (local.get $avg) (call $resCost
              (i32.sub (local.get $g) (i32.shr_u (i32.add (local.get $a) (local.get $b)) (i32.const 1))))))
            (local.set $grad (i32.add (local.get $grad) (call $resCost
              (i32.sub (i32.add (local.get $g) (local.get $c)) (i32.add (local.get $a) (local.get $b))))))
            (local.set $n (i32.add (local.get $n) (i32.const 1)))
            (br_if $samples (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 8))) (i32.const 64)))))
          (br_if $sampleRows (i32.lt_u (local.tee $j (i32.add (local.get $j) (i32.const 2))) (i32.const 16)))))
        (local.set $score (i32.div_u (i32.shl (select (local.get $avg) (local.get $grad)
          (i32.lt_u (local.get $avg) (local.get $grad))) (i32.const 4))
          (select (local.get $n) (i32.const 1) (local.get $n))))
        (if (i32.gt_u (local.get $score) (i32.const 127)) (then (local.set $score (i32.const 127))))
        (local.set $sum (i32.add (local.get $sum) (local.get $score)))
        (if (i32.ge_u (local.get $k) (local.get $tiles)) (then unreachable))
        (i32.store8 (i32.add (local.get $map) (local.get $k))
          (i32.or (i32.shl (local.get $score) (i32.const 1)) (i32.ge_u (local.get $avg) (local.get $grad))))
        (local.set $k (i32.add (local.get $k) (i32.const 1)))
        (br_if $cols (i32.lt_u (local.tee $x (i32.add (local.get $x) (i32.const 64))) (local.get $stride))))
      (br_if $rows (i32.lt_u (local.tee $y (i32.add (local.get $y) (i32.const 16))) (local.get $height))))
    (i32.div_u (local.get $sum) (local.get $k)))

  ;; The green symbol selects the predictor or Huffman group. Other
  ;; channels and the distance tree have a single symbol and cost no bits.
  (func $writeMap (param $map i32) (param $size i32) (param $groups i32)
    (local $end i32)
    (call $put (i32.const 0) (i32.const 1))
    (call $put (i32.const 7) (i32.const 3))
    (call $put (select (i32.const 0) (i32.const 7) (local.get $groups)) (i32.const 8))
    (call $put (select (i32.const 1) (i32.const 12) (local.get $groups)) (i32.const 8))
    (call $one (i32.const 0)) (call $one (i32.const 0))
    (call $one (i32.const 255)) (call $one (i32.const 0))
    (local.set $end (i32.add (local.get $map) (local.get $size)))
    (loop $tiles
      (call $put (i32.and (i32.const 1) (i32.load8_u (local.get $map))) (i32.const 1))
      (br_if $tiles (i32.lt_u (local.tee $map (i32.add (local.get $map) (i32.const 1))) (local.get $end)))))

  ;; The prediction and entropy maps contain one byte per 16x16 tile.
  (func $tileByte (param $map i32) (param $index i32) (result i32)
    (local $p i32)
    (local.set $p (i32.add (local.get $map) (local.get $index)))
    (call $webpSpan (local.get $p) (i32.const 1))
    (i32.load8_u (local.get $p)))

  (func $choosePrediction (param $map i32) (param $x i32) (param $l v128) (param $t v128) (param $c v128) (result v128)
    (if (local.get $map) (then
      (if (i32.eqz (i32.and (call $tileByte (local.get $map) (i32.shr_u (local.get $x) (i32.const 6))) (i32.const 1))) (then
        (return (i8x16.sub (i8x16.avgr_u (local.get $l) (local.get $t))
          (v128.and (v128.xor (local.get $l) (local.get $t)) (i8x16.splat (i32.const 1)))))))))
    (call $gradient (local.get $l) (local.get $t) (local.get $c)))

  ;; Column zero predicts from above, row zero from the left, and the
  ;; first pixel from opaque black. Residuals wrap modulo 256.
  (func $predict (param $p i32) (param $dst i32) (param $stride i32) (param $end i32) (param $map i32)
    (local $start i32) (local $first i32) (local $y i32)
    (local $rowEnd i32) (local $prev i32)
    (local $top i32) (local $prediction v128) (local $firstRow i32) (local $out i32)
    (if (i32.lt_u (local.get $stride) (i32.const 4)) (then unreachable))
    (if (i32.and (local.get $stride) (i32.const 3)) (then unreachable))
    ;; Start vectors at x=0 to keep them inside a tile. The first column
    ;; is overwritten with the required vertical prediction after each row.
    (local.set $prev (i32.const 0xff000000))
    (local.set $firstRow (i32.const 1))
    (loop $rows
      (call $webpSpan (local.get $dst) (local.get $stride))
      (local.set $out (local.get $dst))
      (local.set $rowEnd (i32.add (local.get $p) (local.get $stride)))
      (local.set $start (local.get $p))
      (local.set $first (i32x4.extract_lane 0 (i8x16.sub
        (v128.load32_zero (local.get $p)) (i32x4.splat (local.get $prev)))))
      (local.set $prev (i32.load (local.get $p)))
      (loop $vec
        (if (i32.le_u (i32.add (local.get $p) (i32.const 16)) (local.get $rowEnd)) (then
          (local.set $prediction (v128.load (i32.sub (local.get $p) (i32.const 4))))
          (if (i32.eqz (local.get $firstRow)) (then
            (local.set $top (i32.sub (local.get $p) (local.get $stride)))
            (local.set $prediction (call $choosePrediction (local.get $map) (i32.sub (local.get $p) (local.get $start)) (local.get $prediction) (v128.load (local.get $top))
              (v128.load (i32.sub (local.get $top) (i32.const 4)))))))
          (v128.store (i32.add (local.get $out) (i32.sub (local.get $p) (local.get $start))) (i8x16.sub (v128.load (local.get $p)) (local.get $prediction)))
          (local.set $p (i32.add (local.get $p) (i32.const 16)))
          (br $vec))))
      (loop $tail
        (if (i32.lt_u (local.get $p) (local.get $rowEnd)) (then
          (local.set $prediction (v128.load32_zero (i32.sub (local.get $p) (i32.const 4))))
          (if (i32.eqz (local.get $firstRow)) (then
            (local.set $top (i32.sub (local.get $p) (local.get $stride)))
            (local.set $prediction (call $choosePrediction (local.get $map) (i32.sub (local.get $p) (local.get $start)) (local.get $prediction) (v128.load32_zero (local.get $top))
              (v128.load32_zero (i32.sub (local.get $top) (i32.const 4)))))))
          (i32.store (i32.add (local.get $out) (i32.sub (local.get $p) (local.get $start))) (i32x4.extract_lane 0
            (i8x16.sub (v128.load32_zero (local.get $p)) (local.get $prediction))))
          (local.set $p (i32.add (local.get $p) (i32.const 4)))
          (br $tail))))
      (i32.store (local.get $out) (local.get $first))
      (local.set $dst (i32.add (local.get $out) (local.get $stride)))
      (local.set $y (i32.add (local.get $y) (i32.const 1)))
      (if (local.get $map) (then
        (if (i32.eqz (i32.and (local.get $y) (i32.const 15))) (then
          (local.set $map (i32.add (local.get $map) (call $ceilShift (local.get $stride) (i32.const 6))))))))
      (local.set $firstRow (i32.const 0))
      (br_if $rows (i32.lt_u (local.get $p) (local.get $end)))))

  (func $gradientHeader
    (call $put (i32.const 57) (i32.const 6)) ;; predictor transform, largest tile size
    (call $put (i32.const 0) (i32.const 1)) ;; subimage has no color cache
    (call $one (i32.const 12)) (call $one (i32.const 0)) (call $one (i32.const 0))
    (call $one (i32.const 255)) (call $one (i32.const 0)))

  (func $usePredictor (param $src i32) (param $end i32) (param $allowFlat i32) (result i32)
    (local $p i32) (local $step i32) (local $smooth i32) (local $n i32) (local $equal i32)
    (local.set $p (i32.add (local.get $src) (i32.const 4)))
    (local.set $step (i32.add (i32.const 4) (i32.and (i32.shr_u
      (i32.sub (local.get $end) (local.get $src)) (i32.const 8)) (i32.const -4))))
    (loop $sample
      (if (i32.lt_u (local.get $p) (local.get $end)) (then
        (local.set $equal (i32.add (local.get $equal)
          (i32.eq (i32.load (local.get $p)) (i32.load (i32.sub (local.get $p) (i32.const 4))))))
        (local.set $smooth (i32.add (local.get $smooth) (i32.lt_u
          (i32.and (i32.add (i32.const 8) (i32.sub (i32.load8_u offset=1 (local.get $p))
            (i32.load8_u (i32.sub (local.get $p) (i32.const 3))))) (i32.const 255)) (i32.const 17))))
        (local.set $n (i32.add (local.get $n) (i32.const 1)))
        (local.set $p (i32.add (local.get $p) (local.get $step))) (br $sample))))
    (i32.and (i32.gt_u (local.get $smooth) (i32.shr_u (local.get $n) (i32.const 1)))
      (i32.or (local.get $allowFlat)
        (i32.lt_u (i32.mul (local.get $equal) (i32.const 5)) (i32.mul (local.get $n) (i32.const 4))))))

  ;; Apply subtract-green to residuals when it removes more nonzeros than it adds.
  (func $useSubtractGreen (param $src i32) (param $bytes i32) (result i32)
    (local $p i32) (local $end i32) (local $step i32) (local $score i32)
    (local $g i32) (local $r i32) (local $b i32)
    (local.set $end (i32.add (local.get $src) (local.get $bytes)))
    (local.set $step (i32.add (i32.const 4) (i32.and (i32.shr_u (local.get $bytes) (i32.const 10)) (i32.const -4))))
    (local.set $p (local.get $src))
    (loop $sample
      (local.set $r (i32.load8_u (local.get $p)))
      (local.set $g (i32.load8_u offset=1 (local.get $p)))
      (local.set $b (i32.load8_u offset=2 (local.get $p)))
      (local.set $score (i32.add (local.get $score) (i32.sub
        (i32.add (i32.eq (local.get $r) (local.get $g)) (i32.eq (local.get $b) (local.get $g)))
        (i32.add (i32.eqz (local.get $r)) (i32.eqz (local.get $b))))))
      (br_if $sample (i32.lt_u (local.tee $p (i32.add (local.get $p) (local.get $step))) (local.get $end))))
    (i32.gt_s (local.get $score) (i32.const 0)))

  (func $subtractGreenBytes (param $src i32) (param $bytes i32)
    (local $p i32) (local $end i32) (local $v v128)
    (local.set $end (i32.add (local.get $src) (local.get $bytes)))
    (local.set $p (local.get $src))
    ;; The final vector may overlap the as-yet unused token arena.
    (loop $transform
      (local.set $v (v128.load (local.get $p)))
      (v128.store (local.get $p) (i8x16.sub (local.get $v)
        (i8x16.shuffle 1 16 1 16 5 16 5 16 9 16 9 16 13 16 13 16
          (local.get $v) (v128.const i32x4 0 0 0 0))))
      (br_if $transform (i32.lt_u (local.tee $p (i32.add (local.get $p) (i32.const 16))) (local.get $end)))))

  ;; Store zero-based length and distance indices in match tokens.
  ;; Both prefix selection and extra bits use these fields directly.
  (func $prefix (param $v i32) (result i32)
    (local $msb i32)
    (if (i32.lt_u (local.get $v) (i32.const 4)) (then (return (local.get $v))))
    (local.set $msb (i32.sub (i32.const 31) (i32.clz (local.get $v))))
    (i32.add (i32.shl (local.get $msb) (i32.const 1))
      (i32.and (i32.shr_u (local.get $v) (i32.sub (local.get $msb) (i32.const 1))) (i32.const 1))))
  (func $count (param $base i32) (param $sym i32)
    (local $p i32)
    (local.set $p (call $addr (local.get $base) (local.get $sym)))
    (i32.store (local.get $p) (i32.add (i32.load (local.get $p)) (i32.const 1))))
  (func $emit (param $base i32) (param $sym i32)
    (local $v i32)
    (local.set $v (i32.load (call $addr (local.get $base) (local.get $sym))))
    (call $put (i32.shr_u (local.get $v) (i32.const 5)) (i32.and (local.get $v) (i32.const 31))))

  ;; Two Huffman symbols fit in a single 30-bit write.
  (func $pair (param $a i32) (param $b i32)
    (local $n i32)
    (local.set $n (i32.and (local.get $a) (i32.const 31)))
    (call $put (i32.or (i32.shr_u (local.get $a) (i32.const 5))
      (i32.shl (i32.shr_u (local.get $b) (i32.const 5)) (local.get $n)))
      (i32.add (local.get $n) (i32.and (local.get $b) (i32.const 31)))))

  ;; Look for vertically tiled input. Probe row starts and verify a candidate
  ;; only once, so near-repetitions cannot cause quadratic work.
  (func $period (param $src i32) (param $end i32) (param $stride i32) (result i32)
    (local $p i32) (local $limit i32) (local $first i64) (local $changed i32)
    (local.set $limit (i32.add (local.get $src) (i32.shr_u (i32.sub (local.get $end) (local.get $src)) (i32.const 1))))
    (local.set $first (i64.load (local.get $src)))
    (local.set $p (i32.add (local.get $src) (local.get $stride)))
    (block $none (loop $rows
      (br_if $none (i32.gt_u (local.get $p) (local.get $limit)))
      (br_if $none (i32.gt_u (i32.sub (local.get $p) (local.get $src)) (i32.const 4193820)))
      (if (i64.ne (local.get $first) (i64.load (local.get $p)))
        (then (local.set $changed (i32.const 1)))
        (else (if (local.get $changed) (then
          (br_if $none (i32.ne (call $addr (local.get $p) (call $match (local.get $p) (local.get $src) (local.get $end))) (local.get $end)))
          (return (i32.sub (local.get $p) (local.get $src)))))))
      (local.set $p (i32.add (local.get $p) (local.get $stride))) (br $rows)))
    (i32.const 0))

  ;; Record only copies (offset, length and distance). Literal spans stay in
  ;; the source and need no token storage. Each record covers >= 4 pixels.
  ;; Prediction is complete. Reuse each tile byte for its Huffman group.
  ;; Avoid a second set of tree headers when the spread is low or either
  ;; group would cover fewer than 48 tiles.
  (func $splitTiles (param $map i32) (param $tiles i32) (param $mean i32) (result i32)
    (local $i i32) (local $p i32) (local $v i32) (local $count i32) (local $spread i32) (local $d i32)
    (loop $classify
      (local.set $p (i32.add (local.get $map) (local.get $i)))
      (local.set $v (i32.load8_u (local.get $p)))
      (local.set $d (i32.sub (i32.shr_u (local.get $v) (i32.const 1)) (local.get $mean)))
      (if (i32.gt_s (local.get $d) (i32.const 0)) (then
        (local.set $count (i32.add (local.get $count) (i32.const 1)))
        (local.set $spread (i32.add (local.get $spread) (local.get $d)))))
      (i32.store8 (local.get $p) (i32.gt_s (local.get $d) (i32.const 0)))
      (br_if $classify (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (local.get $tiles))))
    (select (local.get $map) (i32.const 0)
      (i32.and (i32.gt_u (local.get $spread) (i32.mul (local.get $tiles) (i32.const 3)))
        (i32.and (i32.ge_u (local.get $count) (i32.const 48))
          (i32.ge_u (i32.sub (local.get $tiles) (local.get $count)) (i32.const 48))))))

  ;; LZ matches use the tree at the start of the match, even across tiles.
  (global $tileStop (mut i32) (i32.const 0))
  (func $groupOffset (param $map i32) (param $src i32) (param $p i32) (param $stride i32) (result i32)
    (local $x i32) (local $y i32) (local $next i32)
    (local.set $y (i32.div_u (i32.sub (local.get $p) (local.get $src)) (local.get $stride)))
    (local.set $x (i32.sub (i32.sub (local.get $p) (local.get $src)) (i32.mul (local.get $y) (local.get $stride))))
    (local.set $next (i32.add (i32.and (local.get $x) (i32.const -64)) (i32.const 64)))
    (global.set $tileStop (i32.add (i32.sub (local.get $p) (local.get $x))
      (select (local.get $next) (local.get $stride) (i32.lt_u (local.get $next) (local.get $stride)))))
    (select (i32.const 4384) (i32.const 0) (call $tileByte (local.get $map)
      (i32.add (i32.shr_u (local.get $x) (i32.const 6))
        (i32.mul (i32.shr_u (local.get $y) (i32.const 4)) (call $ceilShift (local.get $stride) (i32.const 6)))))))

  (func $parse (param $src i32) (param $end i32) (param $stride i32) (param $tokens i32) (param $period i32) (param $map i32)
    (result i32)
    (local $group i32)
    (local $p i32) (local $v i32) (local $limit i32) (local $len i32)
    (local $above i32) (local $distanceIndex i32) (local $slot i32) (local $prior i32) (local $found i32)
    (local $tileEnd i32)
    (global.set $tileStop (select (local.get $src) (local.get $end) (local.get $map)))
    (local.set $p (local.get $src))
    (local.set $tileEnd (local.get $end))
    (if (local.get $period) (then
      (local.set $tileEnd (i32.add (local.get $src) (local.get $period)))))
    (loop $scan
      (if (i32.ge_u (local.get $p) (global.get $tileStop)) (then
        (local.set $group (call $groupOffset (local.get $map) (local.get $src) (local.get $p) (local.get $stride)))))
      (local.set $v (i32.load (local.get $p)))
      (local.set $limit (i32.add (local.get $p) (i32.const 16384)))
      (block $matched
      (if (i32.ge_u (local.get $p) (local.get $tileEnd)) (then
        (local.set $distanceIndex (i32.add (i32.const 119) (i32.shr_u (local.get $period) (i32.const 2))))
        (local.set $len (select (i32.const 4096) (i32.shr_u (i32.sub (local.get $end) (local.get $p)) (i32.const 2))
          (i32.le_u (local.get $limit) (local.get $end))))
        (br $matched)))
      (if (i32.gt_u (local.get $limit) (local.get $tileEnd)) (then (local.set $limit (local.get $tileEnd))))
      (local.set $len (i32.const 0))
      (br_if $matched (i32.lt_u (i32.sub (local.get $limit) (local.get $p)) (i32.const 16)))
      (local.set $distanceIndex (i32.const 1))
      ;; Both the left and the previous row require an earlier pixel.
      ;; Compare the stride with the number of bytes already scanned.
      (if (i32.gt_u (local.get $p) (local.get $src)) (then
        (if (i32.eqz (v128.any_true (v128.xor (v128.load (local.get $p)) (v128.load (i32.sub (local.get $p) (i32.const 4)))))) (then
          (local.set $len (call $match (local.get $p) (i32.sub (local.get $p) (i32.const 4)) (local.get $limit)))))
        (if (i32.ge_u (i32.sub (local.get $p) (local.get $src)) (local.get $stride)) (then
          (if (i32.eqz (v128.any_true (v128.xor (v128.load (local.get $p)) (v128.load (i32.sub (local.get $p) (local.get $stride)))))) (then
            (local.set $above (call $match (local.get $p) (i32.sub (local.get $p) (local.get $stride)) (local.get $limit)))
            (if (i32.gt_u (local.get $above) (local.get $len)) (then
              (local.set $len (local.get $above)) (local.set $distanceIndex (i32.const 0))))))))))
      ;; Keep one previous position per two-pixel hash. Matching is always
      ;; verified against the source; a collision only loses an opportunity.
      ;; Empty slots hold UINT32_MAX. Only earlier pixels can be candidates.
      (if (i32.lt_u (local.get $len) (i32.const 4096)) (then
        (local.set $slot (call $addr (global.get $losslessHash) (i32.shr_u (i32.mul
          (i32.xor (i32.mul (local.get $v) (i32.const 0x9e3779b1)) (i32.load offset=4 (local.get $p)))
          (i32.const 0x85ebca77)) (i32.const 20))))
        (local.set $prior (i32.load (local.get $slot)))
        (i32.store (local.get $slot) (local.get $p))
        (if (i32.and (i32.lt_u (local.get $prior) (local.get $p))
                     (i32.le_u (i32.sub (local.get $p) (local.get $prior)) (i32.const 4193820))) (then
          (if (i32.eqz (v128.any_true (v128.xor (v128.load (local.get $prior)) (v128.load (local.get $p))))) (then
            (local.set $found (call $match (local.get $p) (local.get $prior) (local.get $limit)))
            (if (i32.gt_u (local.get $found) (i32.add (local.get $len) (i32.const 2))) (then
              (local.set $len (local.get $found))
              (local.set $distanceIndex (i32.add (i32.const 119) (i32.shr_u
                (i32.sub (local.get $p) (local.get $prior)) (i32.const 2)))))))))))))
      (if (i32.ge_u (local.get $len) (i32.const 4)) (then
        (call $webpSpan (local.get $tokens) (i32.const 8))
        (i32.store (local.get $tokens) (local.get $p))
        (i32.store offset=4 (local.get $tokens) (i32.or (i32.shl (i32.sub (local.get $len) (i32.const 1)) (i32.const 20)) (local.get $distanceIndex)))
        (local.set $tokens (i32.add (local.get $tokens) (i32.const 8)))
        (call $count (i32.add (local.get $group) (global.get $losslessAlphabets)) (i32.add (i32.const 256) (call $prefix (i32.sub (local.get $len) (i32.const 1)))))
        (call $count (i32.add (local.get $group) (i32.add (global.get $losslessAlphabets) (i32.const 4224))) (call $prefix (local.get $distanceIndex)))
        (local.set $p (call $addr (local.get $p) (local.get $len))))
      (else
        (call $count (i32.add (local.get $group) (global.get $losslessAlphabets)) (i32.load8_u offset=1 (local.get $p)))
        (call $count (i32.add (local.get $group) (i32.add (global.get $losslessAlphabets) (i32.const 1152))) (i32.and (local.get $v) (i32.const 255)))
        (call $count (i32.add (local.get $group) (i32.add (global.get $losslessAlphabets) (i32.const 2176))) (i32.load8_u offset=2 (local.get $p)))
        (call $count (i32.add (local.get $group) (i32.add (global.get $losslessAlphabets) (i32.const 3200))) (i32.shr_u (local.get $v) (i32.const 24)))
        (local.set $p (i32.add (local.get $p) (i32.const 4)))))
      (br_if $scan (i32.lt_u (local.get $p) (local.get $end))))
    (call $webpSpan (local.get $tokens) (i32.const 4))
    (i32.store (local.get $tokens) (local.get $end))
    (i32.add (local.get $tokens) (i32.const 4)))

  ;; A streaming pass keeps the trees, residuals and match records, but
  ;; reserves only header space and a bounded output window.
  (global $lBodyBits (mut i32) (i32.const 0))
  (global $lStreaming (mut i32) (i32.const 0))
  (global $lStart (mut i32) (i32.const 0))
  (global $lEnd (mut i32) (i32.const 0))
  (global $lPos (mut i32) (i32.const 0))
  (global $lTokens (mut i32) (i32.const 0))
  (global $lCursor (mut i32) (i32.const 0))
  (global $lMap (mut i32) (i32.const 0))
  (global $lStride (mut i32) (i32.const 0))
  (global $lPending (mut i64) (i64.const 0))
  (global $lBits (mut i32) (i32.const 0))
  (global $lBuffer (mut i32) (i32.const 0))

  (func $image (param $src i32) (param $end i32) (param $tokens i32) (param $map i32) (param $stride i32)
    (param $p i32) (param $batchEnd i32)
    (local $group i32) (local $limit i32)
    (local $stop i32) (local $token i32) (local $lengthIndex i32)
    (local $prefix i32) (local $extra i32) (local $distanceIndex i32)
    (global.set $tileStop (select (local.get $src) (local.get $end) (local.get $map)))
    (block $done (loop $spans
      (call $webpSpan (local.get $tokens) (i32.const 4))
      (local.set $stop (i32.load (local.get $tokens)))
      (loop $tiles
        (br_if $done (i32.ge_u (local.get $p) (local.get $batchEnd)))
        (if (i32.ge_u (local.get $p) (global.get $tileStop)) (then
          (local.set $group (call $groupOffset (local.get $map) (local.get $src) (local.get $p) (local.get $stride)))))
        (local.set $limit (select (local.get $stop) (global.get $tileStop)
          (i32.lt_u (local.get $stop) (global.get $tileStop))))
        (if (i32.gt_u (local.get $limit) (local.get $batchEnd)) (then (local.set $limit (local.get $batchEnd))))
        (if (i32.lt_u (local.get $p) (local.get $limit)) (then
          (loop $literals
            (call $pair
              (i32.load (call $addr (i32.add (local.get $group) (global.get $losslessAlphabets)) (i32.load8_u offset=1 (local.get $p))))
              (i32.load (call $addr (i32.add (local.get $group) (i32.add (global.get $losslessAlphabets) (i32.const 1152))) (i32.load8_u (local.get $p)))))
            (call $pair
              (i32.load (call $addr (i32.add (local.get $group) (i32.add (global.get $losslessAlphabets) (i32.const 2176))) (i32.load8_u offset=2 (local.get $p))))
              (i32.load (call $addr (i32.add (local.get $group) (i32.add (global.get $losslessAlphabets) (i32.const 3200))) (i32.load8_u offset=3 (local.get $p)))))
            (br_if $literals (i32.lt_u (local.tee $p (i32.add (local.get $p) (i32.const 4))) (local.get $limit))))
          (br $tiles))))
      (call $webpSpan (local.get $tokens) (i32.const 8))
      (local.set $token (i32.load offset=4 (local.get $tokens)))
      (local.set $lengthIndex (i32.shr_u (local.get $token) (i32.const 20)))
      (local.set $prefix (call $prefix (local.get $lengthIndex)))
      (call $emit (i32.add (local.get $group) (global.get $losslessAlphabets)) (i32.add (i32.const 256) (local.get $prefix)))
      (local.set $extra (i32.sub (i32.shr_u (local.get $prefix) (i32.const 1)) (i32.const 1)))
      (call $put (i32.and (local.get $lengthIndex)
        (i32.sub (i32.shl (i32.const 1) (local.get $extra)) (i32.const 1))) (local.get $extra))
      (local.set $distanceIndex (i32.and (local.get $token) (i32.const 0xfffff)))
      (local.set $prefix (call $prefix (local.get $distanceIndex)))
      (call $emit (i32.add (local.get $group) (i32.add (global.get $losslessAlphabets) (i32.const 4224))) (local.get $prefix))
      (if (i32.ge_u (local.get $prefix) (i32.const 4)) (then
        (local.set $extra (i32.sub (i32.shr_u (local.get $prefix) (i32.const 1)) (i32.const 1)))
        (call $put (i32.and (local.get $distanceIndex)
          (i32.sub (i32.shl (i32.const 1) (local.get $extra)) (i32.const 1))) (local.get $extra))))
      (local.set $p (call $addr (local.get $p) (i32.add (local.get $lengthIndex) (i32.const 1))))
      (local.set $tokens (i32.add (local.get $tokens) (i32.const 8))) (br $spans)))
    (global.set $lPos (local.get $p)) (global.set $lCursor (local.get $tokens)))

  ;; For noise-like RGB, estimating a full model costs more than it saves.
  ;; Check the high nibbles of all three channels and their adjacent deltas.
  (func $isNoise (param $end i32) (result i32)
    (local $p i32) (local $v i32) (local $step i32) (local $c i32)
    (local $a v128) (local $bin i32) (local $i i32) (local $close i32) (local $gray i32)
    (if (i32.lt_u (i32.sub (local.get $end) (global.get $input)) (i32.const 65536)) (then (return (i32.const 0))))
    (memory.fill (global.get $sampleBins) (i32.const 0) (i32.const 192))
    (local.set $step (i32.or (i32.and (i32.shr_u (i32.sub (local.get $end) (global.get $input))
      (i32.const 10)) (i32.const -4)) (i32.const 4)))
    (local.set $p (i32.add (global.get $input) (i32.const 4)))
    (loop $sample
      (local.set $c (i32.const 0))
      (local.set $gray (i32.add (local.get $gray)
        (i32.eq (i32.load8_u (local.get $p)) (i32.load8_u offset=1 (local.get $p)))))
      (loop $channels
        (local.set $v (i32.load8_u (i32.add (local.get $p) (local.get $c))))
        (local.set $bin (i32.add (i32.shl (local.get $c) (i32.const 4)) (i32.shr_u (local.get $v) (i32.const 4))))
        (call $count (global.get $sampleBins) (local.get $bin))
        (local.set $close (i32.add (local.get $close) (i32.lt_u (i32.and (i32.const 255)
          (i32.sub (i32.add (local.get $v) (i32.const 8))
            (i32.load8_u (i32.sub (i32.add (local.get $p) (local.get $c)) (i32.const 4))))) (i32.const 17))))
        (br_if $channels (i32.lt_u (local.tee $c (i32.add (local.get $c) (i32.const 1))) (i32.const 3))))
      (br_if $sample (i32.lt_u (local.tee $p (i32.add (local.get $p) (local.get $step))) (local.get $end))))
    (if (i32.gt_u (local.get $close) (i32.const 340)) (then (return (i32.const 0))))
    (if (i32.gt_u (local.get $gray) (i32.const 64)) (then (return (i32.const 0))))
    (loop $bins
      (if (i32.gt_u (i32.sub (call $webp.sampleBins.i32.load (local.get $i)) (i32.const 28)) (i32.const 74)) (then (return (i32.const 0))))
      (br_if $bins (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 4))) (i32.const 192))))
    (local.set $p (global.get $input))
    (local.set $a (i32x4.splat (i32.and (i32.load (local.get $p)) (i32.const 0xff000000))))
    (loop $alpha
      (if (i32.le_u (i32.add (local.get $p) (i32.const 16)) (local.get $end)) (then
        (if (v128.any_true (v128.and (v128.xor (v128.load (local.get $p)) (local.get $a))
            (i32x4.splat (i32.const 0xff000000)))) (then (return (i32.const 0))))
        (local.set $p (i32.add (local.get $p) (i32.const 16))) (br $alpha))))
    (loop $tail
      (if (i32.lt_u (local.get $p) (local.get $end)) (then
        (if (i32.ne (i32.load8_u offset=3 (local.get $p)) (i32.load8_u offset=3 (global.get $input))) (then (return (i32.const 0))))
        (local.set $p (i32.add (local.get $p) (i32.const 4))) (br $tail))))
    (i32.const 1))

  (func $uniformTree (param $green i32)
    (local $i i32)
    ;; 0 and 8 have one-bit codes, then 256 eight-bit leaves.
    (call $put (i32.const 16) (i32.const 5))
    (call $put (i32.const 64) (i32.const 18))
    (call $put (i32.const 32768) (i32.const 18))
    (call $put (i32.const 0) (i32.const 1))
    (loop $ones
      (call $put (i32.const 65535) (i32.const 16))
      (br_if $ones (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (i32.const 16))))
    (if (local.get $green) (then (call $put (i32.const 0) (i32.const 24)))))

  (func $noise (param $end i32)
    (if (i32.eqz (global.get $lStreaming)) (then
      (call $mmReserve (local.get $end) (i32.add (i32.const 256) (i32.sub (local.get $end) (global.get $input))))))
    (call $put (i32.const 0) (i32.const 3))
    (call $uniformTree (i32.const 1)) (call $uniformTree (i32.const 0)) (call $uniformTree (i32.const 0))
    (call $one (i32.load8_u offset=3 (global.get $input))) (call $put (i32.const 1) (i32.const 4))
    ;; 936 header bits, so four pixels can be emitted as 12 whole bytes.
    (call $webpSpan (global.get $dst) (i32.const 4))
    (i64.store32 (global.get $dst) (global.get $pending))
    (global.set $dst (i32.add (global.get $dst) (i32.const 1)))
    (global.set $pending (i64.const 0)) (global.set $bits (i32.const 0))
    (if (global.get $lStreaming) (then
      (global.set $lStart (global.get $input)) (global.set $lEnd (local.get $end)) (return)))
    (call $noiseBody (global.get $input) (local.get $end)))

  (func $noiseBody (param $p i32) (param $end i32)
    (local $v v128) (local $lut v128) (local $mask v128)
    (local.set $lut (v128.const i8x16 0 8 4 12 2 10 6 14 1 9 5 13 3 11 7 15))
    (local.set $mask (i8x16.splat (i32.const 15)))
    (call $webpSpan (local.get $p) (i32.sub (local.get $end) (local.get $p)))
    (loop $pack
      (if (i32.le_u (i32.add (local.get $p) (i32.const 16)) (local.get $end)) (then
        (local.set $v (v128.load (local.get $p)))
        (local.set $v (v128.or
          (i8x16.shl (i8x16.swizzle (local.get $lut) (v128.and (local.get $v) (local.get $mask))) (i32.const 4))
          (i8x16.swizzle (local.get $lut) (i8x16.shr_u (local.get $v) (i32.const 4)))))
        (call $webpSpan (global.get $dst) (i32.const 16))
        (v128.store (global.get $dst) (i8x16.shuffle 1 0 2 5 4 6 9 8 10 13 12 14 3 7 11 15 (local.get $v) (local.get $v)))
        (global.set $dst (i32.add (global.get $dst) (i32.const 12)))
        (local.set $p (i32.add (local.get $p) (i32.const 16))) (br $pack))))
    (loop $tail
      (if (i32.lt_u (local.get $p) (local.get $end)) (then
        (call $put (call $reverse (i32.load8_u offset=1 (local.get $p)) (i32.const 8)) (i32.const 8))
        (call $put (call $reverse (i32.load8_u (local.get $p)) (i32.const 8)) (i32.const 8))
        (call $put (call $reverse (i32.load8_u offset=2 (local.get $p)) (i32.const 8)) (i32.const 8))
        (local.set $p (i32.add (local.get $p) (i32.const 4))) (br $tail)))))

  (func $encodePixels (param $out i32) (param $stride i32) (param $method i32)
    (local $bytes i32) (local $src i32) (local $tokens i32) (local $period i32)
    (local $map i32) (local $tiles i32) (local $avg i32) (local $space i32)
    (local.set $bytes (i32.sub (local.get $out) (global.get $input)))
    (local.set $src (global.get $input))
    (if (i32.eq (call $match (i32.add (local.get $src) (i32.const 4)) (local.get $src) (local.get $out))
         (i32.sub (i32.shr_u (local.get $bytes) (i32.const 2)) (i32.const 1))) (then
      (call $put (i32.const 0) (i32.const 3))
      (call $one (i32.load8_u offset=1 (local.get $src))) (call $one (i32.load8_u (local.get $src)))
      (call $one (i32.load8_u offset=2 (local.get $src))) (call $one (i32.load8_u offset=3 (local.get $src)))
      (call $put (i32.const 1) (i32.const 4)) (return)))
    (local.set $period (call $period (local.get $src) (local.get $out) (local.get $stride)))
    (if (i32.eqz (local.get $period)) (then
      (if (call $isNoise (local.get $out)) (then (call $noise (local.get $out)) (return)))))
    ;; The two tile maps fit in the four spare bits per literal. Reserve
    ;; 64 bits per pixel (up to 60 for literals), tree headers and the
    ;; final store, then optionally a residual image followed by match records.
    (local.set $tokens (i32.add (i32.add (local.get $out) (i32.shl (local.get $bytes) (i32.const 1))) (i32.const 2048)))
    (if (global.get $lStreaming) (then
      (local.set $tokens (i32.add (local.get $out) (i32.const 196608)))))
    (if (i32.eqz (local.get $period)) (then
      (if (if (result i32) (local.get $method) (then (i32.const 0))
          (else (call $usePredictor (local.get $src) (local.get $out) (i32.const 0)))) (then
        ;; Large residuals borrow the unused output area before bit emission.
        (if (i32.and (i32.eqz (global.get $lStreaming)) (i32.gt_u (local.get $bytes) (i32.const 12582912)))
          (then (local.set $src (i32.add (local.get $out) (i32.const 32))))
          (else (local.set $src (local.get $tokens))
            (local.set $tokens (i32.add (local.get $tokens) (local.get $bytes)))))))))
    (local.set $space (i32.add (i32.add (local.get $tokens) (i32.shr_u (local.get $bytes) (i32.const 1))) (i32.const 16)))
    (call $reserve (local.get $space))
    (if (i32.ne (local.get $src) (global.get $input)) (then
      (if (i32.ge_u (local.get $bytes) (i32.const 262144)) (then
        (local.set $map (local.get $space))
        (local.set $tiles (i32.mul (call $ceilShift (local.get $stride) (i32.const 6))
          (call $ceilShift (i32.div_u (local.get $bytes) (local.get $stride)) (i32.const 4))))
        (call $mmReserve (local.get $map) (local.get $tiles))
        (local.set $avg (call $planTiles (local.get $map) (local.get $stride) (local.get $bytes)))
        ;; Near-zero residuals cost less with a single mode and no tile map.
        (if (i32.lt_u (local.get $avg) (i32.const 8)) (then (local.set $map (i32.const 0))))))
      (call $predict (global.get $input) (local.get $src) (local.get $stride) (local.get $out) (local.get $map))
      (if (i32.and (i32.eqz (global.get $lStreaming)) (i32.lt_u (local.get $src) (i32.add (local.get $out) (local.get $bytes)))) (then
        (memory.copy (global.get $input) (local.get $src) (local.get $bytes))
        (local.set $src (global.get $input))))
      (if (local.get $map)
        (then
          (call $put (i32.const 17) (i32.const 6))
          (call $writeMap (local.get $map) (local.get $tiles) (i32.const 0)))
        (else (call $gradientHeader)))
      (if (call $useSubtractGreen (local.get $src) (local.get $bytes)) (then
        (call $put (i32.const 5) (i32.const 3))
        (call $subtractGreenBytes (local.get $src) (local.get $bytes))))))
    (if (local.get $map) (then
      (local.set $map (call $splitTiles (local.get $map) (local.get $tiles) (local.get $avg)))))
    (if (local.get $map)
      (then (call $put (i32.const 20) (i32.const 6))
        (call $writeMap (local.get $map) (local.get $tiles) (i32.const 1)))
      (else (call $put (i32.const 0) (i32.const 3))))
    (memory.fill (global.get $losslessGroups) (i32.const 0) (select (i32.const 8768) (i32.const 4384) (local.get $map)))
    (memory.fill (global.get $losslessHash) (i32.const 255) (i32.const 16384))
    (call $parse (local.get $src) (i32.add (local.get $src) (local.get $bytes))
      (local.get $stride) (local.get $tokens) (local.get $period) (local.get $map)) drop
    ;; Tree construction replaces counts with codes. The match hash is
    ;; dead after parsing, so use it to save the original frequencies.
    (if (global.get $lStreaming) (then
      (memory.copy (global.get $losslessSnapshot) (global.get $losslessGroups)
        (select (i32.const 8768) (i32.const 4384) (local.get $map)))))
    (call $writeGroup (i32.const 0))
    (if (local.get $map) (then (call $writeGroup (i32.const 4384))))
    (if (global.get $lStreaming) (then
      (global.set $lBodyBits (call $groupBits (i32.const 0)))
      (if (local.get $map) (then
        (global.set $lBodyBits (i32.add (global.get $lBodyBits) (call $groupBits (i32.const 4384))))))
      (global.set $lStart (local.get $src))
      (global.set $lEnd (i32.add (local.get $src) (local.get $bytes)))
      (global.set $lTokens (local.get $tokens))
      (global.set $lMap (local.get $map))
      (global.set $lStride (local.get $stride))
      (return)))
    (call $image (local.get $src) (i32.add (local.get $src) (local.get $bytes)) (local.get $tokens)
      (local.get $map) (local.get $stride) (local.get $src) (i32.add (local.get $src) (local.get $bytes))))

  ;; Sum frequency * (code length + extra bits) for each alphabet entry.
  ;; Length symbols start at 256, distance symbols at 1056. Both use
  ;; max(0, prefix / 2 - 1) extra bits. Single-symbol trees cost zero.
  (func $groupBits (param $group i32) (result i32)
    (local $i i32) (local $p i32) (local $extra i32) (local $total i32)
    (local.set $p (i32.add (local.get $group) (global.get $losslessGroups)))
    (loop $symbols
      (local.set $extra (i32.const 0))
      (if (i32.lt_u (i32.sub (local.get $i) (i32.const 260)) (i32.const 20)) (then
        (local.set $extra (i32.shr_u (i32.sub (local.get $i) (i32.const 258)) (i32.const 1)))))
      (if (i32.ge_u (local.get $i) (i32.const 1060)) (then
        (local.set $extra (i32.shr_u (i32.sub (local.get $i) (i32.const 1058)) (i32.const 1)))))
      (local.set $total (i32.add (local.get $total) (i32.mul (call $losslessFrequency (local.get $p))
        (i32.add (local.get $extra) (i32.and (i32.load (local.get $p)) (i32.const 31))))))
      (local.set $p (i32.add (local.get $p) (i32.const 4)))
      (br_if $symbols (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (i32.const 1096))))
    (local.get $total))

  (func $losslessBodySize (result i32)
    (i32.shr_u (i32.add (i32.add (global.get $lBits) (global.get $lBodyBits)) (i32.const 7)) (i32.const 3)))

  (func $losslessBegin (param $w i32) (param $h i32) (result i32)
    (global.set $lBuffer (call $addr (global.get $input) (i32.mul (local.get $w) (local.get $h))))
    (call $mmReserve (global.get $lBuffer) (i32.const 196608))
    (global.set $lStart (i32.const 0)) (global.set $lEnd (i32.const 0))
    (global.set $lTokens (i32.const 0))
    (global.set $lBodyBits (i32.const 0))
    (global.set $dst (global.get $lBuffer))
    (global.set $pending (i64.const 0)) (global.set $bits (i32.const 0))
    (global.set $lStreaming (i32.const 1))
    (call $encodePixels (global.get $lBuffer) (i32.shl (local.get $w) (i32.const 2)) (i32.const 0))
    (global.set $lStreaming (i32.const 0))
    ;; Uniform RGB codes use 24 bits per pixel. Constant images have no body.
    (if (i32.eqz (global.get $lTokens)) (then
      (global.set $lBodyBits (i32.mul (i32.sub (global.get $lEnd) (global.get $lStart)) (i32.const 6)))))
    (global.set $lPending (global.get $pending)) (global.set $lBits (global.get $bits))
    (i32.sub (global.get $dst) (global.get $lBuffer)))

  (func $losslessRewind
    (global.set $pending (global.get $lPending)) (global.set $bits (global.get $lBits))
    (global.set $lPos (global.get $lStart)) (global.set $lCursor (global.get $lTokens)))

  (func $losslessNext (result i32)
    (local $limit i32)
    (if (i32.gt_u (global.get $lPos) (global.get $lEnd)) (then (return (i32.const -1))))
    (global.set $dst (global.get $lBuffer))
    ;; Stop at 128 KiB plus at most 8192 literals * 60 bits and a flush.
    (loop $batch
      (local.set $limit (i32.add (global.get $lPos) (i32.const 32768)))
      (if (i32.gt_u (local.get $limit) (global.get $lEnd)) (then (local.set $limit (global.get $lEnd))))
      (if (global.get $lTokens)
        (then (call $image (global.get $lStart) (global.get $lEnd) (global.get $lCursor)
          (global.get $lMap) (global.get $lStride) (global.get $lPos) (local.get $limit)))
        (else (call $noiseBody (global.get $lPos) (local.get $limit))
          (global.set $lPos (local.get $limit))))
      (br_if $batch (i32.and (i32.lt_u (global.get $lPos) (global.get $lEnd))
        (i32.lt_u (global.get $dst) (i32.add (global.get $lBuffer) (i32.const 131072))))))
    (if (i32.eq (global.get $lPos) (global.get $lEnd)) (then
      (call $webpSpan (global.get $dst) (i32.const 4))
      (i64.store32 (global.get $dst) (global.get $pending))
      (global.set $dst (i32.add (global.get $dst) (i32.shr_u (i32.add (global.get $bits) (i32.const 7)) (i32.const 3))))
      (global.set $lPos (i32.add (global.get $lPos) (i32.const 1)))))
    (i32.sub (global.get $dst) (global.get $lBuffer)))

  (func $writeGroup (param $group i32)
    (call $tree (i32.add (local.get $group) (global.get $losslessAlphabets)) (i32.const 280))
    (call $tree (i32.add (local.get $group) (i32.add (global.get $losslessAlphabets) (i32.const 1152))) (i32.const 256))
    (call $tree (i32.add (local.get $group) (i32.add (global.get $losslessAlphabets) (i32.const 2176))) (i32.const 256))
    (call $tree (i32.add (local.get $group) (i32.add (global.get $losslessAlphabets) (i32.const 3200))) (i32.const 256))
    (call $tree (i32.add (local.get $group) (i32.add (global.get $losslessAlphabets) (i32.const 4224))) (i32.const 40)))

  (func $encodeLossless (param $w i32) (param $h i32) (result i32)
    (local $out i32) (local $size i32)
    (local.set $out (call $addr (global.get $input) (i32.mul (local.get $w) (local.get $h))))
    (i32.store (local.get $out) (i32.const 0x46464952))
    (i32.store offset=8 (local.get $out) (i32.const 0x50424557))
    (i32.store offset=12 (local.get $out) (i32.const 0x4c385056))
    (i32.store8 offset=20 (local.get $out) (i32.const 0x2f))
    (i32.store offset=21 (local.get $out) (i32.or (i32.const 0x10000000)
      (i32.or (i32.sub (local.get $w) (i32.const 1)) (i32.shl (i32.sub (local.get $h) (i32.const 1)) (i32.const 14)))))
    (global.set $dst (i32.add (local.get $out) (i32.const 25)))
    (global.set $pending (i64.const 0)) (global.set $bits (i32.const 0))
    (global.set $lStreaming (i32.const 0))
    (call $encodePixels (local.get $out) (i32.shl (local.get $w) (i32.const 2)) (i32.const 1))
    (call $webpSpan (global.get $dst) (i32.const 4))
    (i64.store32 (global.get $dst) (global.get $pending))
    (local.set $size (i32.add (i32.sub (global.get $dst) (local.get $out))
      (i32.shr_u (i32.add (global.get $bits) (i32.const 7)) (i32.const 3))))
    (i32.store offset=16 (local.get $out) (i32.sub (local.get $size) (i32.const 20)))
    ;; The final store may use all four bytes, leaving the RIFF pad untouched.
    (if (i32.and (local.get $size) (i32.const 1)) (then
      (i32.store8 (i32.add (local.get $out) (local.get $size)) (i32.const 0))))
    (local.set $size (i32.and (i32.add (local.get $size) (i32.const 1)) (i32.const -2)))
    (i32.store offset=4 (local.get $out) (i32.sub (local.get $size) (i32.const 8)))
    (local.get $size))

  ;; VP8L transforms apply to the whole frame. A flat opening strip can
  ;; still precede detailed content, so allow prediction on flat samples.
  (global $bandGradient (mut i32) (i32.const 0))
  (global $bandGreen (mut i32) (i32.const 0))

  ;; The first row of each later strip needs the previous strip's last
  ;; unfiltered row. Prepend it and discard its residuals. Writing two
  ;; rows behind the source keeps both the top and top-left pixels live.
  (func $predictBand (param $stride i32) (param $bytes i32) (param $first i32) (result i32)
    (local $src i32) (local $dst i32) (local $end i32)
    (local.set $dst (i32.add (global.get $input) (local.get $stride)))
    (local.set $src (i32.add (local.get $dst) (i32.shl (local.get $stride) (i32.const 1))))
    (local.set $end (i32.add (local.get $src) (local.get $bytes)))
    (if (local.get $first) (then
      (global.set $bandGradient (call $usePredictor (local.get $src) (local.get $end) (i32.const 1)))))
    (if (i32.eqz (global.get $bandGradient)) (then
      (memory.copy (local.get $dst) (local.get $src) (local.get $bytes))
      (return (local.get $dst))))
    (if (local.get $first)
      (then (call $predict (local.get $src) (local.get $dst) (local.get $stride) (local.get $end) (i32.const 0)))
      (else
        (local.set $src (i32.sub (local.get $src) (local.get $stride)))
        (memory.copy (local.get $src) (global.get $input) (local.get $stride))
        (call $predict (local.get $src) (global.get $input) (local.get $stride) (local.get $end) (i32.const 0))))
    (memory.copy (global.get $input) (i32.sub (local.get $end) (local.get $stride)) (local.get $stride))
    (local.get $dst))

  ;; One codebook for the frame. Seed every legal literal, length and
  ;; distance so later strips can introduce arbitrary new symbols.
  ;; Mode 0 encodes raw pixels, 1 measures them, 2 encodes predicted rows.
  (func $losslessBand (param $stride i32) (param $bytes i32)
      (param $first i32) (param $last i32) (param $mode i32) (result i32)
    (local $src i32)
    (local $end i32) (local $tokens i32) (local $p i32) (local $output i32)
    (local $tokenBytes i32) (local $total i32)
    ;; Parse into the space after the tree header. Each 8-byte match
    ;; replaces at least four pixels. Only the recorded matches survive.
    (if (i32.gt_u (local.get $bytes) (global.get $memoryLimit)) (then unreachable))
    (local.set $src (global.get $input))
    (if (i32.eq (local.get $mode) (i32.const 2)) (then
      (local.set $src (call $predictBand (local.get $stride) (local.get $bytes) (local.get $first)))))
    (local.set $end (i32.add (local.get $src) (local.get $bytes)))
    (call $prepare (i32.add (i32.sub (local.get $end) (global.get $input))
      (i32.add (i32.const 8192) (i32.shr_u (local.get $bytes) (i32.const 1)))))
    (if (i32.eq (local.get $mode) (i32.const 2)) (then
      (if (local.get $first) (then
        (global.set $bandGreen (call $useSubtractGreen (local.get $src) (local.get $bytes)))))
      (if (global.get $bandGreen) (then (call $subtractGreenBytes (local.get $src) (local.get $bytes))))))
    (local.set $tokens (i32.add (local.get $end) (i32.const 8192)))
    (global.set $dst (local.get $end))
    (memory.fill (global.get $bandCounts) (i32.const 0) (i32.const 4384))
    (memory.fill (global.get $losslessHash) (i32.const 255) (i32.const 16384))
    (local.set $tokenBytes (i32.sub (call $parse (local.get $src) (local.get $end)
      (local.get $stride) (local.get $tokens) (i32.const 0) (i32.const 0)) (local.get $tokens)))
    (memory.copy (global.get $losslessSnapshot) (global.get $bandCounts) (i32.const 4384))
    (if (local.get $first)
      (then
        (global.set $pending (i64.const 0)) (global.set $bits (i32.const 0))
        (if (i32.eq (local.get $mode) (i32.const 2)) (then
          (if (global.get $bandGradient) (then (call $gradientHeader)))
          (if (global.get $bandGreen) (then (call $put (i32.const 5) (i32.const 3))))))
        (call $put (i32.const 0) (i32.const 3))
        (local.set $p (global.get $bandCounts))
        (loop $seed
          (i32.store (local.get $p) (i32.add (i32.load (local.get $p)) (i32.const 1)))
          (br_if $seed (i32.lt_u (local.tee $p (i32.add (local.get $p) (i32.const 4))) (i32.const 8480))))
        (call $writeGroup (i32.const 0))
        (memory.copy (global.get $bandCodes) (global.get $bandCounts) (i32.const 4384)))
      (else (memory.copy (global.get $bandCounts) (global.get $bandCodes) (i32.const 4384))))
    ;; Include the unflushed bits from the preceding strip. The size pass
    ;; only needs the bit count, including the final partial byte.
    (local.set $total (i32.add (global.get $bits) (call $groupBits (i32.const 0))))
    (if (i32.eq (local.get $mode) (i32.const 1)) (then
      (global.set $bits (i32.and (local.get $total) (i32.const 31)))
      (return (i32.add (i32.sub (global.get $dst) (local.get $end))
        (select (i32.shr_u (i32.add (local.get $total) (i32.const 7)) (i32.const 3))
          (i32.shl (i32.shr_u (local.get $total) (i32.const 5)) (i32.const 2)) (local.get $last))))))
    ;; Leave room for the writer's 8-byte flush before the first match.
    (local.set $output (i32.add (global.get $dst) (i32.add (i32.const 8)
      (i32.shr_u (i32.add (local.get $total) (i32.const 7)) (i32.const 3)))))
    (if (i32.gt_u (local.get $output) (local.get $tokens)) (then
      (call $mmReserve (local.get $output) (local.get $tokenBytes))
      (memory.copy (local.get $output) (local.get $tokens) (local.get $tokenBytes))
      (local.set $tokens (local.get $output))))
    (call $image (local.get $src) (local.get $end) (local.get $tokens)
      (i32.const 0) (local.get $stride) (local.get $src) (local.get $end))
    (if (local.get $last) (then
      (call $webpSpan (global.get $dst) (i32.const 8))
      (i64.store (global.get $dst) (global.get $pending))
      (global.set $dst (i32.add (global.get $dst) (i32.shr_u (i32.add (global.get $bits) (i32.const 7)) (i32.const 3))))))
    (i32.sub (global.get $dst) (local.get $end)))
