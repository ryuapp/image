  ;; Shared by Lanczos RGBA columns and AV1 coefficient transforms.
  (func $transpose4x4 (param $a v128) (param $b v128) (param $c v128) (param $d v128)
    (result v128 v128 v128 v128) (local $p v128) (local $q v128) (local $r v128) (local $s v128)
    (local.set $p (i8x16.shuffle 0 1 2 3 16 17 18 19 4 5 6 7 20 21 22 23 (local.get $a) (local.get $b)))
    (local.set $q (i8x16.shuffle 8 9 10 11 24 25 26 27 12 13 14 15 28 29 30 31 (local.get $a) (local.get $b)))
    (local.set $r (i8x16.shuffle 0 1 2 3 16 17 18 19 4 5 6 7 20 21 22 23 (local.get $c) (local.get $d)))
    (local.set $s (i8x16.shuffle 8 9 10 11 24 25 26 27 12 13 14 15 28 29 30 31 (local.get $c) (local.get $d)))
    (i8x16.shuffle 0 1 2 3 4 5 6 7 16 17 18 19 20 21 22 23 (local.get $p) (local.get $r))
    (i8x16.shuffle 8 9 10 11 12 13 14 15 24 25 26 27 28 29 30 31 (local.get $p) (local.get $r))
    (i8x16.shuffle 0 1 2 3 4 5 6 7 16 17 18 19 20 21 22 23 (local.get $q) (local.get $s))
    (i8x16.shuffle 8 9 10 11 12 13 14 15 24 25 26 27 28 29 30 31 (local.get $q) (local.get $s)))

  ;; RGBA8 pixels expand to four floating-point lanes. The alpha lane of
  ;; a weighted sample holds its own weight for straight-alpha output.
  (func $transformSpan (param $p i32) (param $bytes i32)
    (call $requireSpan (local.get $p) (local.get $bytes) (i32.shl (memory.size) (i32.const 16))))

  (func $rgbaSpan (param $p i32) (param $pixels i32)
    (if (i32.gt_u (local.get $pixels) (i32.const 0x3fffffff)) (then unreachable))
    (call $transformSpan (local.get $p) (i32.shl (local.get $pixels) (i32.const 2))))

  (func $unpackF (param $rgba v128) (result v128)
    (f32x4.convert_i32x4_s (i32x4.extend_low_i16x8_u (i16x8.extend_low_i8x16_u (local.get $rgba)))))
  (func $pixelF (param $p i32) (result v128)
    (call $transformSpan (local.get $p) (i32.const 4))
    (call $unpackF (v128.load32_zero (local.get $p))))

  (func $packF (param $v v128) (result i32)
    (local.set $v (i32x4.trunc_sat_f32x4_s (f32x4.add (local.get $v) (f32x4.splat (f32.const 0.5)))))
    (local.set $v (i16x8.narrow_i32x4_s (local.get $v) (local.get $v)))
    (i32x4.extract_lane 0 (i8x16.narrow_i16x8_u (local.get $v) (local.get $v))))

  (func $weighted (param $p i32) (param $w f32) (result v128)
    (call $weightedPixel (call $pixelF (local.get $p)) (local.get $w)))
  (func $weightedPixel (param $v v128) (param $w f32) (result v128)
    (f32x4.mul (f32x4.replace_lane 3 (local.get $v) (f32.const 1))
      (f32x4.splat (f32.mul (local.get $w) (f32x4.extract_lane 3 (local.get $v))))))

  (func $straight (param $v v128) (result v128)
    (local $a f32)
    (local.set $a (f32x4.extract_lane 3 (local.get $v)))
    (if (f32.le (local.get $a) (f32.const 0)) (then (return (v128.const i32x4 0 0 0 0))))
    (f32x4.replace_lane 3 (f32x4.div (local.get $v) (f32x4.splat (local.get $a))) (local.get $a)))

  (func $orient (export "orient") (param $dst i32) (param $w i32) (param $h i32) (param $rotation i32) (param $flip i32)
    (local $x i32) (local $y i32) (local $src i32) (local $row i32) (local $i i32)
    (local $count i32) (local $dx i32) (local $dy i32) (local $swapped i32)
    (if (i32.or (i32.eqz (local.get $w)) (i32.eqz (local.get $h))) (then (return)))
    (if (i32.gt_u (local.get $w) (i32.div_u (i32.const 0x3fffffff) (local.get $h))) (then unreachable))
    (local.set $count (i32.mul (local.get $w) (local.get $h)))
    (call $rgbaSpan (local.get $dst) (local.get $count))
    ;; A quarter turn exchanges axes. Reverse the corresponding input
    ;; axes once so each scanline needs only a signed destination step.
    (local.set $swapped (i32.and (local.get $rotation) (i32.const 1)))
    (local.set $dx (select (local.get $h) (i32.const 1) (local.get $swapped)))
    (local.set $dy (select (i32.const 1) (local.get $w) (local.get $swapped)))
    (if (i32.eq (local.get $rotation) (i32.const 1)) (then (local.set $flip (i32.xor (local.get $flip) (i32.const 2)))))
    (if (i32.eq (local.get $rotation) (i32.const 2)) (then (local.set $flip (i32.xor (local.get $flip) (i32.const 3)))))
    (if (i32.eq (local.get $rotation) (i32.const 3)) (then (local.set $flip (i32.xor (local.get $flip) (i32.const 1)))))
    (if (i32.and (local.get $flip) (i32.const 1)) (then
      (local.set $row (i32.mul (i32.sub (local.get $w) (i32.const 1)) (local.get $dx)))
      (local.set $dx (i32.sub (i32.const 0) (local.get $dx)))))
    (if (i32.and (local.get $flip) (i32.const 2)) (then
      (local.set $row (i32.add (local.get $row) (i32.mul (i32.sub (local.get $h) (i32.const 1)) (local.get $dy))))
      (local.set $dy (i32.sub (i32.const 0) (local.get $dy)))))
    (local.set $src (global.get $input))
    (loop $rows
      (call $rgbaSpan (local.get $src) (local.get $w))
      (local.set $i (local.get $row))
      (local.set $x (i32.const 0))
      (loop $pixels
        (if (i32.ge_u (local.get $i) (local.get $count)) (then unreachable))
        (i32.store (call $addr (local.get $dst) (local.get $i))
          (i32.load (call $addr (local.get $src) (local.get $x))))
        (local.set $i (i32.add (local.get $i) (local.get $dx)))
        (br_if $pixels (i32.lt_u (local.tee $x (i32.add (local.get $x) (i32.const 1))) (local.get $w))))
      (local.set $row (i32.add (local.get $row) (local.get $dy)))
      (local.set $src (call $addr (local.get $src) (local.get $w)))
      (br_if $rows (i32.lt_u (local.tee $y (i32.add (local.get $y) (i32.const 1))) (local.get $h)))))

  (func $resamplePosition (param $i i32) (param $size i32) (param $scaled i32) (param $offset i32) (result f64)
    (f64.max (f64.const 0) (f64.sub (f64.div
      (f64.mul (f64.convert_i32_u (i32.add (i32.add (i32.mul (local.get $i) (i32.const 2)) (i32.const 1)) (local.get $offset))) (f64.convert_i32_u (local.get $size)))
      (f64.convert_i32_u (i32.mul (local.get $scaled) (i32.const 2)))) (f64.const 0.5))))

  ;; Area reduction integrates each destination footprint. Edges use
  ;; integer coordinates in units of 1/(2*scaled), including half-pixel crops.
  (func $overlap (param $lo i32) (param $hi i32) (param $i i32) (param $step i32) (result f32)
    (local $a i32) (local $b i32)
    (local.set $a (i32.mul (local.get $i) (local.get $step)))
    (local.set $b (i32.add (local.get $a) (local.get $step)))
    (f32.convert_i32_u (i32.sub
      (select (local.get $b) (local.get $hi) (i32.lt_u (local.get $b) (local.get $hi)))
      (select (local.get $a) (local.get $lo) (i32.gt_u (local.get $a) (local.get $lo))))))

  (func $area (export "area") (param $dst i32) (param $w i32) (param $h i32)
    (param $sw i32) (param $sh i32) (param $width i32) (param $height i32) (param $ox i32) (param $oy i32)
    (call $areaFrom (global.get $input) (local.get $dst) (local.get $w) (local.get $h)
      (local.get $sw) (local.get $sh) (local.get $width) (local.get $height) (local.get $ox) (local.get $oy) (i32.const 0)))

  (func $areaFrom (export "areaFrom") (param $src i32) (param $dst i32) (param $w i32) (param $h i32)
    (param $sw i32) (param $sh i32) (param $width i32) (param $height i32) (param $ox i32) (param $oy i32)
    (param $cmyk i32) (local $weight f32)
    (local $first i32) (local $end i32) (local $edge i32) (local $left i32)
    (local $x i32) (local $y i32) (local $l i32) (local $r i32) (local $t i32) (local $b i32)
    (local $i i32) (local $j i32) (local $p i32) (local $dx i32) (local $dy i32)
    (local $row v128) (local $sum v128) (local $norm v128)
    (local.set $dx (i32.mul (local.get $sw) (i32.const 2)))
    (local.set $dy (i32.mul (local.get $sh) (i32.const 2)))
    (local.set $norm (f32x4.splat (f32.div (f32.const 0.25)
      (f32.convert_i32_u (i32.mul (local.get $w) (local.get $h))))))
    (local.set $t (i32.mul (local.get $oy) (local.get $h)))
    (if (i32.eqz (local.get $width)) (then (return)))
    (loop $rows
      (call $rgbaSpan (local.get $dst) (local.get $width))
      (local.set $b (i32.add (local.get $t) (i32.mul (local.get $h) (i32.const 2))))
      (local.set $l (i32.mul (local.get $ox) (local.get $w)))
      (local.set $x (i32.const 0))
      (loop $columns
        (local.set $r (i32.add (local.get $l) (i32.mul (local.get $w) (i32.const 2))))
        ;; Each scanline shares the same horizontal footprint.
        (local.set $first (i32.div_u (local.get $l) (local.get $dx)))
        (local.set $left (i32.sub (i32.mul (i32.add (local.get $first) (i32.const 1)) (local.get $dx)) (local.get $l)))
        (local.set $j (i32.div_u (local.get $t) (local.get $dy)))
        (local.set $sum (v128.const i32x4 0 0 0 0))
        (loop $scan
          (local.set $i (local.get $first))
          (local.set $p (call $addr (local.get $src) (i32.add (local.get $i) (i32.mul (local.get $j) (local.get $w)))))
          (local.set $row (v128.const i32x4 0 0 0 0))
          (local.set $edge (local.get $left))
          (local.set $end (i32.sub (local.get $r) (local.get $l)))
          (loop $samples
            (local.set $weight (f32.convert_i32_s (call $minU (local.get $edge) (local.get $end))))
            ;; For JPEG CMYK the fourth lane is black ink, not opacity.
            (local.set $row (f32x4.add (local.get $row) (if (result v128) (local.get $cmyk)
              (then (f32x4.mul (call $pixelF (local.get $p)) (f32x4.splat (local.get $weight))))
              (else (call $weighted (local.get $p) (local.get $weight))))))
            (local.set $p (i32.add (local.get $p) (i32.const 4)))
            (local.set $end (i32.sub (local.get $end) (local.get $edge)))
            (local.set $edge (local.get $dx))
            (br_if $samples (i32.gt_s (local.get $end) (i32.const 0))))
          (local.set $sum (f32x4.add (local.get $sum) (f32x4.mul (local.get $row)
            (f32x4.splat (call $overlap (local.get $t) (local.get $b) (local.get $j) (local.get $dy))))))
          (local.set $j (i32.add (local.get $j) (i32.const 1)))
          (br_if $scan (i32.lt_u (i32.mul (local.get $j) (local.get $dy)) (local.get $b))))
        (if (local.get $cmyk)
          (then (i32.store (call $addr (local.get $dst) (local.get $x)) (call $packF (f32x4.mul (local.get $sum) (local.get $norm)))))
          (else
            (i32.store (call $addr (local.get $dst) (local.get $x)) (call $packF (f32x4.replace_lane 3 (call $straight (local.get $sum)) (f32.mul (f32x4.extract_lane 3 (local.get $sum)) (f32x4.extract_lane 3 (local.get $norm))))))))
        (local.set $l (local.get $r))
        (br_if $columns (i32.lt_u (local.tee $x (i32.add (local.get $x) (i32.const 1))) (local.get $width))))
      (local.set $t (local.get $b))
      (local.set $dst (call $addr (local.get $dst) (local.get $width)))
      (br_if $rows (i32.lt_u (local.tee $y (i32.add (local.get $y) (i32.const 1))) (local.get $height)))))

  (func $resize (export "resize") (param $dst i32) (param $w i32) (param $h i32) (param $sw i32) (param $sh i32) (param $width i32) (param $height i32) (param $ox i32) (param $oy i32)
    (call $resizeFrom (global.get $input) (local.get $dst) (local.get $w) (local.get $h)
      (local.get $sw) (local.get $sh) (local.get $width) (local.get $height) (local.get $ox) (local.get $oy)))

  (func $resizeFrom (param $src i32) (param $dst i32) (param $w i32) (param $h i32) (param $sw i32) (param $sh i32) (param $width i32) (param $height i32) (param $ox i32) (param $oy i32)
    (local $x i32) (local $y i32) (local $x0 i32) (local $y0 i32) (local $p i32) (local $dx i32) (local $dy i32)
    (local $u f64) (local $v f64) (local $fx f32) (local $fy f32) (local $ax f32) (local $ay f32)
    (local $sum v128)
    (if (i32.eqz (local.get $width)) (then (return)))
    (loop $rows
      (call $rgbaSpan (local.get $dst) (local.get $width))
      (local.set $v (call $resamplePosition (local.get $y) (local.get $h) (local.get $sh) (local.get $oy)))
      (local.set $y0 (i32.trunc_f64_u (local.get $v)))
      (local.set $dy (select (i32.mul (local.get $w) (i32.const 4)) (i32.const 0) (i32.lt_u (i32.add (local.get $y0) (i32.const 1)) (local.get $h))))
      (local.set $fy (f32.demote_f64 (f64.sub (local.get $v) (f64.convert_i32_u (local.get $y0)))))
      (local.set $ay (f32.sub (f32.const 1) (local.get $fy)))
      (local.set $x (i32.const 0))
      (loop $pixels
        (local.set $u (call $resamplePosition (local.get $x) (local.get $w) (local.get $sw) (local.get $ox)))
        (local.set $x0 (i32.trunc_f64_u (local.get $u)))
        (local.set $dx (select (i32.const 4) (i32.const 0) (i32.lt_u (i32.add (local.get $x0) (i32.const 1)) (local.get $w))))
        (local.set $fx (f32.demote_f64 (f64.sub (local.get $u) (f64.convert_i32_u (local.get $x0)))))
        (local.set $ax (f32.sub (f32.const 1) (local.get $fx)))
        (local.set $p (call $addr (local.get $src) (i32.add (i32.mul (local.get $y0) (local.get $w)) (local.get $x0))))
        (local.set $sum (f32x4.add (call $weighted (local.get $p) (f32.mul (local.get $ax) (local.get $ay)))
          (call $weighted (i32.add (local.get $p) (local.get $dx)) (f32.mul (local.get $fx) (local.get $ay)))))
        (local.set $p (i32.add (local.get $p) (local.get $dy)))
        (local.set $sum (f32x4.add (local.get $sum) (f32x4.add (call $weighted (local.get $p) (f32.mul (local.get $ax) (local.get $fy)))
          (call $weighted (i32.add (local.get $p) (local.get $dx)) (f32.mul (local.get $fx) (local.get $fy))))))
        (i32.store (call $addr (local.get $dst) (local.get $x)) (call $packF (call $straight (local.get $sum))))
        (br_if $pixels (i32.lt_u (local.tee $x (i32.add (local.get $x) (i32.const 1))) (local.get $width))))
      (local.set $dst (call $addr (local.get $dst) (local.get $width)))
      (br_if $rows (i32.lt_u (local.tee $y (i32.add (local.get $y) (i32.const 1))) (local.get $height)))))

  (func $colorMatrix (param $count i32) (param $gain f32) (param $bias f32)
    (local $p i32) (local $v v128) (local $sum v128)
    (local.set $p (global.get $input))
    (loop $apply
      (local.set $v (call $pixelF (local.get $p)))
      (local.set $sum (f32x4.add (f32x4.splat (local.get $bias))
        (f32x4.mul (f32x4.splat (local.get $gain)) (local.get $v))))
      (i32.store (local.get $p) (call $packF (f32x4.replace_lane 3 (local.get $sum) (f32x4.extract_lane 3 (local.get $v)))))
      (local.set $p (i32.add (local.get $p) (i32.const 4)))
      (br_if $apply (local.tee $count (i32.sub (local.get $count) (i32.const 1))))))

  ;; Separable Gaussian with clamped edges. Each pass uses the same
  ;; premultiplied sampling rule as resize. The original stays intact.
  (func $gaussian (export "gaussian") (param $src i32) (param $dst i32) (param $lines i32) (param $size i32) (param $step i32) (param $stride i32) (param $radius i32)
    (local $x i32) (local $i i32) (local $k i32) (local $p i32)
    (local $sum v128)
    (local $last i32) (local $pos i32) (local $rgba v128) (local $span i32)
    ;; The normalized f32 taps occupy bytes 4096..4608.
    (if (i32.gt_u (local.get $radius) (i32.const 63)) (then unreachable))
    (if (i32.or (i32.eqz (local.get $size)) (i32.eqz (local.get $lines))) (then (return)))
    ;; Keep the farthest tap representable before clamping it to the
    ;; final pixel. Both horizontal and vertical passes use byte offsets.
    (if (i32.lt_u (local.get $step) (i32.const 4)) (then unreachable))
    (if (i32.gt_u (local.get $size) (i32.div_u (i32.const -1) (local.get $step))) (then unreachable))
    (if (i32.gt_u (i32.add (local.get $size) (local.get $radius)) (i32.div_u (i32.const -1) (local.get $step))) (then unreachable))
    (local.set $last (i32.mul (i32.sub (local.get $size) (i32.const 1)) (local.get $step)))
    (local.set $span (i32.add (local.get $last) (i32.const 4)))
    (if (i32.lt_u (local.get $span) (i32.const 4)) (then unreachable))
    (loop $line
      (call $transformSpan (local.get $src) (local.get $span))
      (call $transformSpan (local.get $dst) (local.get $span))
      (local.set $pos (i32.const 0))
      (local.set $x (i32.const 0))
      (block $done (loop $pixel
        (br_if $done (i32.gt_u (local.get $pos) (local.get $last)))
        (local.set $sum (v128.const i32x4 0 0 0 0))
        (local.set $i (i32.const 0))
        (loop $tap
          (local.set $k (i32.sub (i32.add (local.get $x) (local.get $i)) (local.get $radius)))
          (if (i32.lt_s (local.get $k) (i32.const 0)) (then (local.set $k (i32.const 0))))
          (local.set $p (call $minU (i32.mul (local.get $k) (local.get $step)) (local.get $last)))
          (local.set $rgba (v128.load32_zero (i32.add (local.get $src) (local.get $p))))
          (local.set $sum (f32x4.add (local.get $sum) (call $weightedPixel (call $unpackF (local.get $rgba))
            (f32.load (call $addr (global.get $gaussianTaps) (local.get $i))))))
          (br_if $tap (i32.le_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (i32.mul (local.get $radius) (i32.const 2)))))
        (i32.store (i32.add (local.get $dst) (local.get $pos)) (call $packF (call $straight (local.get $sum))))
        (local.set $x (i32.add (local.get $x) (i32.const 1)))
        (local.set $pos (i32.add (local.get $pos) (local.get $step)))
        (br $pixel)))
      (local.set $src (i32.add (local.get $src) (local.get $stride))) (local.set $dst (i32.add (local.get $dst) (local.get $stride)))
      (br_if $line (local.tee $lines (i32.sub (local.get $lines) (i32.const 1))))))

  (func $unsharp (param $src i32) (param $blurred i32) (param $count i32) (param $amount f32) (param $threshold f32)
    (local $v v128) (local $delta v128)
    (loop $pixel
      (local.set $v (call $pixelF (local.get $src)))
      (local.set $delta (f32x4.sub (local.get $v) (call $pixelF (local.get $blurred))))
      (local.set $delta (v128.and (local.get $delta)
        (f32x4.ge (f32x4.abs (local.get $delta)) (f32x4.splat (local.get $threshold)))))
      (i32.store (local.get $src) (call $packF (f32x4.add (local.get $v) (f32x4.mul (local.get $delta)
        (f32x4.replace_lane 3 (f32x4.splat (local.get $amount)) (f32.const 0))))))
      (local.set $src (i32.add (local.get $src) (i32.const 4))) (local.set $blurred (i32.add (local.get $blurred) (i32.const 4)))
      (br_if $pixel (local.tee $count (i32.sub (local.get $count) (i32.const 1))))))

  ;; Porter-Duff source and destination factors. Both weighted vectors
  ;; carry premultiplied RGB and coverage in the range 0..255.
  (func $composePixel (param $p i32) (param $front v128) (param $mode i32)
    (local $a f32) (local $b f32) (local $back v128) (local $sum v128)
    (local $pixel v128)
    (local.set $pixel (call $pixelF (local.get $p)))
    (local.set $a (f32.div (f32x4.extract_lane 3 (local.get $front)) (f32.const 255)))
    (local.set $b (f32.div (f32x4.extract_lane 3 (local.get $pixel)) (f32.const 255)))
    (if (i32.eq (local.get $mode) (i32.const 5)) (then
      ;; lighter clamps the summed alpha before unpremultiplication.
      (local.set $sum (f32x4.add (local.get $front) (call $weightedPixel (local.get $pixel) (f32.const 1))))
      (local.set $sum (f32x4.replace_lane 3 (local.get $sum)
        (f32.min (f32.const 255) (f32x4.extract_lane 3 (local.get $sum))))))
    (else
      ;; in / atop use destination coverage, out / xor use its inverse.
      (if (i32.gt_u (local.get $mode) (i32.const 2))
        (then (local.set $b (f32.sub (f32.const 1) (local.get $b)))))
      (if (i32.eqz (i32.and (local.get $mode) (i32.const 1)))
        (then (local.set $back (call $weightedPixel (local.get $pixel) (f32.sub (f32.const 1) (local.get $a))))))
      (local.set $sum (f32x4.add (f32x4.mul (local.get $front) (f32x4.splat (local.get $b))) (local.get $back)))))
    (i32.store (local.get $p) (call $packF (call $straight (local.get $sum)))))

  (func $composite (export "composite") (param $dst i32) (param $src i32) (param $w i32) (param $h i32) (param $dstStride i32) (param $srcStride i32) (param $opacity f32) (param $mode i32)
    (local $x i32) (local $p i32) (local $q i32)
    (local $front v128) (local $back v128)
    (loop $rows
      (local.set $x (i32.const 0))
      (loop $pixels
        (local.set $p (call $addr (local.get $dst) (local.get $x))) (local.set $q (call $addr (local.get $src) (local.get $x)))
        (local.set $front (call $weighted (local.get $q) (local.get $opacity)))
        (if (local.get $mode)
          (then (call $composePixel (local.get $p) (local.get $front) (local.get $mode)))
          (else
            (local.set $back (call $weighted (local.get $p) (f32.sub (f32.const 1)
              (f32.div (f32x4.extract_lane 3 (local.get $front)) (f32.const 255)))))
            (if (f32.gt (f32x4.extract_lane 3 (local.get $front)) (f32.const 0))
              (then (i32.store (local.get $p) (call $packF (call $straight (f32x4.add (local.get $front) (local.get $back)))))))))
        (br_if $pixels (i32.lt_u (local.tee $x (i32.add (local.get $x) (i32.const 1))) (local.get $w))))
      (local.set $dst (i32.add (local.get $dst) (local.get $dstStride))) (local.set $src (i32.add (local.get $src) (local.get $srcStride)))
      (br_if $rows (local.tee $h (i32.sub (local.get $h) (i32.const 1))))))


  ;; Lookup tables at 4096, 8192, 12288 contain linear sRGB contributions.
  (func $iccGamma (param $v f32) (result i32)
    (local $i i32)
    (local.set $i (i32.trunc_sat_f32_u (f32.nearest (f32.mul (local.get $v) (f32.const 8192)))))
    (call $transform.iccGammaMap.i32.load8_u (call $minU (local.get $i) (i32.const 8192))))
  (func $storeRgb (param $p i32) (param $rgb v128) (param $hdr f32)
      (call $transformSpan (local.get $p) (i32.const 3))
      ;; Apply one shoulder to all three linear channels to preserve hue.
      (if (f32.gt (local.get $hdr) (f32.const 0)) (then
        (local.set $rgb (f32x4.mul (local.get $rgb) (f32x4.splat
          (f32.div (local.get $hdr) (f32.add (f32.const 1)
            (f32.max (f32x4.extract_lane 0 (local.get $rgb)) (f32.max
              (f32x4.extract_lane 1 (local.get $rgb)) (f32x4.extract_lane 2 (local.get $rgb)))))))))))
      (i32.store8 (local.get $p) (call $iccGamma (f32x4.extract_lane 0 (local.get $rgb))))
      (i32.store8 offset=1 (local.get $p) (call $iccGamma (f32x4.extract_lane 1 (local.get $rgb))))
      (i32.store8 offset=2 (local.get $p) (call $iccGamma (f32x4.extract_lane 2 (local.get $rgb))))
  )
  ;; Interpolate between adjacent transfer samples before rounding to RGBA8.
  (func $hdrChannel (param $p i32) (param $base i32) (result v128)
    (local $sample i32) (local $index i32) (local $a v128)
    (local.set $sample (call $read16be (local.get $p)))
    (local.set $index (i32.div_u (local.get $sample) (i32.const 257)))
    (local.set $p (i32.add (local.get $base) (i32.shl (local.get $index) (i32.const 4))))
    (local.set $a (v128.load (local.get $p)))
    (if (i32.eq (local.get $index) (i32.const 255)) (then (return (local.get $a))))
    (f32x4.add (local.get $a) (f32x4.mul (f32x4.sub (v128.load offset=16 (local.get $p)) (local.get $a))
      (f32x4.splat (f32.div (f32.convert_i32_u (i32.rem_u (local.get $sample) (i32.const 257))) (f32.const 257))))))
  (func $hdrRow (export "hdrRow") (param $src i32) (param $dst i32) (param $count i32) (param $step i32) (param $hdr f32)
    (call $hdrPass (local.get $src) (local.get $dst) (local.get $count) (local.get $step) (local.get $hdr) (i32.const 4)))
  (func $hdrPass (param $src i32) (param $dst i32) (param $count i32) (param $step i32) (param $hdr f32) (param $stride i32)
    (local $delta i32)
    (local.set $delta (select (i32.const 2) (i32.const 0) (i32.ge_u (local.get $step) (i32.const 6))))
    (loop $pixels
      (call $storeRgb (local.get $dst) (f32x4.add (call $hdrChannel (local.get $src) (global.get $linearRed))
        (f32x4.add (call $hdrChannel (i32.add (local.get $src) (local.get $delta)) (global.get $linearGreen))
          (call $hdrChannel (i32.add (local.get $src) (i32.mul (local.get $delta) (i32.const 2))) (global.get $linearBlue)))) (local.get $hdr))
      (local.set $src (i32.add (local.get $src) (local.get $step)))
      (local.set $dst (i32.add (local.get $dst) (local.get $stride)))
      (br_if $pixels (local.tee $count (i32.sub (local.get $count) (i32.const 1))))))
  (func $icc (export "icc") (param $bytes i32) (param $hdr f32)
    (local $p i32) (local $rgb v128)
    (local $src i32) (local $i i32)
    (local.set $src (global.get $input))
    (if (i32.and (local.get $bytes) (i32.const 3)) (then unreachable))
    (call $transformSpan (local.get $src) (local.get $bytes))
    (block $done (loop $pixels
      (br_if $done (i32.ge_u (local.get $i) (local.get $bytes)))
      (local.set $p (i32.add (local.get $src) (local.get $i)))
      (local.set $rgb (f32x4.add
        (call $transform.linearRed.v128.load (i32.shl (i32.load8_u (local.get $p)) (i32.const 4)))
        (f32x4.add
          (call $transform.linearGreen.v128.load (i32.shl (i32.load8_u offset=1 (local.get $p)) (i32.const 4)))
          (call $transform.linearBlue.v128.load (i32.shl (i32.load8_u offset=2 (local.get $p)) (i32.const 4))))))
      (call $storeRgb (local.get $p) (local.get $rgb) (local.get $hdr))
      (local.set $i (i32.add (local.get $i) (i32.const 4)))
      (br $pixels))))


  ;; Visible crop is a window into the scaled image. Keep its origin in
  ;; half-pixels so cover need not allocate the whole scaled canvas.
  (func $alignPoint (export "alignPoint") (param $space i32) (param $gravity f64) (result i32)
    (i32.trunc_f64_s (f64.floor (f64.add (f64.const 0.5)
      (f64.mul (f64.convert_i32_s (local.get $space)) (local.get $gravity))))))

  ;; Round an aspect-constrained edge to the nearest pixel, minimum one.
  (func $aspectEdge (param $edge i32) (param $num i32) (param $den i32) (result i32)
    (local.set $edge (i32.div_u (i32.add (i32.mul (local.get $edge) (local.get $num))
      (i32.shr_u (local.get $den) (i32.const 1))) (local.get $den)))
    (select (local.get $edge) (i32.const 1) (local.get $edge)))

  ;; limit: 0 unrestricted, 1 down only, 2 up only, 3 aspect-crop.
  (func $fitImage (export "fitImage") (param $p i32) (param $w i32) (param $h i32)
    (param $tw i32) (param $th i32) (param $crop i32) (param $limit i32)
    (param $gx f64) (param $gy f64)
    (local $x f64) (local $y f64) (local $scale f64) (local $scaled i32) (local $visible i32)
    (local.set $x (f64.div (f64.convert_i32_u (local.get $tw)) (f64.convert_i32_u (local.get $w))))
    (local.set $y (f64.div (f64.convert_i32_u (local.get $th)) (f64.convert_i32_u (local.get $h))))
    (local.set $scale (select (f64.max (local.get $x) (local.get $y)) (f64.min (local.get $x) (local.get $y))
      (i32.or (local.get $crop) (i32.or (i32.eqz (local.get $tw)) (i32.eqz (local.get $th))))))
    ;; When cover would enlarge, shrink the requested rectangle to fit
    ;; inside the original. One specified dimension has no ratio to enforce.
    (if (i32.and (i32.eq (local.get $limit) (i32.const 3))
      (i32.and (f64.gt (local.get $scale) (f64.const 1))
        (i32.and (i32.ne (local.get $tw) (i32.const 0)) (i32.ne (local.get $th) (i32.const 0))))) (then
      (if (f64.gt (local.get $x) (local.get $y))
        (then
          (local.set $th (call $aspectEdge (local.get $w) (local.get $th) (local.get $tw)))
          (local.set $tw (local.get $w)))
        (else
          (local.set $tw (call $aspectEdge (local.get $h) (local.get $tw) (local.get $th)))
          (local.set $th (local.get $h))))))
    (if (i32.and (local.get $limit) (i32.const 1))
      (then (local.set $scale (f64.min (local.get $scale) (f64.const 1)))))
    (if (i32.eq (local.get $limit) (i32.const 2))
      (then (local.set $scale (f64.max (local.get $scale) (f64.const 1)))))
    (local.set $scaled (call $alignPoint (local.get $w) (local.get $scale)))
    (if (i32.eqz (local.get $scaled)) (then (local.set $scaled (i32.const 1))))
    (local.set $visible (select (local.get $tw) (local.get $scaled)
      (i32.and (local.get $crop) (i32.lt_u (i32.sub (local.get $tw) (i32.const 1)) (local.get $scaled)))))
    (i32.store offset=0 (local.get $p) (local.get $scaled))
    (i32.store offset=8 (local.get $p) (local.get $visible))
    (i32.store offset=16 (local.get $p) (call $alignPoint
      (i32.shl (i32.sub (local.get $scaled) (local.get $visible)) (i32.const 1)) (local.get $gx)))
    (local.set $scaled (call $alignPoint (local.get $h) (local.get $scale)))
    (if (i32.eqz (local.get $scaled)) (then (local.set $scaled (i32.const 1))))
    (local.set $visible (select (local.get $th) (local.get $scaled)
      (i32.and (local.get $crop) (i32.lt_u (i32.sub (local.get $th) (i32.const 1)) (local.get $scaled)))))
    (i32.store offset=4 (local.get $p) (local.get $scaled))
    (i32.store offset=12 (local.get $p) (local.get $visible))
    (i32.store offset=20 (local.get $p) (call $alignPoint
      (i32.shl (i32.sub (local.get $scaled) (local.get $visible)) (i32.const 1)) (local.get $gy))))

  (func $drawTile (param $dst i32) (param $src i32) (param $w i32) (param $h i32)
    (param $ow i32) (param $oh i32) (param $left f64) (param $top f64) (param $opacity f32) (param $mode i32)
    (local $x i32) (local $y i32) (local $sx i32) (local $sy i32) (local $cw i32) (local $ch i32)
    (if (i32.or (f64.ge (local.get $left) (f64.convert_i32_u (local.get $w)))
      (f64.le (local.get $left) (f64.neg (f64.convert_i32_u (local.get $ow))))) (then (return)))
    (local.set $x (i32.trunc_f64_u (f64.max (local.get $left) (f64.const 0))))
    (local.set $sx (i32.trunc_f64_u (f64.max (f64.neg (local.get $left)) (f64.const 0))))
    (local.set $cw (i32.sub (local.get $w) (local.get $x)))
    (if (i32.gt_u (local.get $cw) (i32.sub (local.get $ow) (local.get $sx)))
      (then (local.set $cw (i32.sub (local.get $ow) (local.get $sx)))))
    (if (i32.or (f64.ge (local.get $top) (f64.convert_i32_u (local.get $h)))
      (f64.le (local.get $top) (f64.neg (f64.convert_i32_u (local.get $oh))))) (then (return)))
    (local.set $y (i32.trunc_f64_u (f64.max (local.get $top) (f64.const 0))))
    (local.set $sy (i32.trunc_f64_u (f64.max (f64.neg (local.get $top)) (f64.const 0))))
    (local.set $ch (i32.sub (local.get $h) (local.get $y)))
    (if (i32.gt_u (local.get $ch) (i32.sub (local.get $oh) (local.get $sy)))
      (then (local.set $ch (i32.sub (local.get $oh) (local.get $sy)))))
    (call $composite
      (call $addr (local.get $dst) (i32.add (i32.mul (local.get $y) (local.get $w)) (local.get $x)))
      (call $addr (local.get $src) (i32.add (i32.mul (local.get $sy) (local.get $ow)) (local.get $sx)))
      (local.get $cw) (local.get $ch) (i32.shl (local.get $w) (i32.const 2)) (i32.shl (local.get $ow) (i32.const 2))
      (local.get $opacity) (local.get $mode)))

  ;; The host normalizes each repeating origin to (-tileSize, 0].
  (func $drawImage (export "drawImage") (param $dst i32) (param $src i32) (param $w i32) (param $h i32)
    (param $ow i32) (param $oh i32) (param $left f64) (param $top f64) (param $opacity f32)
    (param $mode i32) (param $repeat i32)
    (local $x f64)
    (if (i32.or (i32.eqz (local.get $ow)) (i32.eqz (local.get $oh))) (then unreachable))
    (loop $rows
      (local.set $x (local.get $left))
      (loop $cols
        (call $drawTile (local.get $dst) (local.get $src) (local.get $w) (local.get $h)
          (local.get $ow) (local.get $oh) (local.get $x) (local.get $top) (local.get $opacity) (local.get $mode))
        (local.set $x (f64.add (local.get $x) (f64.convert_i32_u (local.get $ow))))
        (br_if $cols (i32.and (local.get $repeat) (f64.lt (local.get $x) (f64.convert_i32_u (local.get $w))))))
      (local.set $top (f64.add (local.get $top) (f64.convert_i32_u (local.get $oh))))
      (br_if $rows (i32.and (i32.shr_u (local.get $repeat) (i32.const 1))
        (f64.lt (local.get $top) (f64.convert_i32_u (local.get $h)))))))
