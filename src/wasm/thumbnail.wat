  (func $halfScratch (param $w i32) (result i32)
    (call $alloc (i32.shl (local.get $w) (i32.const 2))))

  ;; Alpha-weighted average of a 2x2 cell.
  (func $averagePixels (param $out i32) (param $a i32) (param $b i32) (param $c i32) (param $d i32)
    (local $wa i32) (local $wb i32) (local $wc i32) (local $wd i32)
    (local $sum i32) (local $bias i32) (local $k i32)
    (local.set $wa (i32.shr_u (local.get $a) (i32.const 24)))
    (local.set $wb (i32.shr_u (local.get $b) (i32.const 24)))
    (local.set $wc (i32.shr_u (local.get $c) (i32.const 24)))
    (local.set $wd (i32.shr_u (local.get $d) (i32.const 24)))
    (local.set $sum (i32.add (i32.add (local.get $wa) (local.get $wb)) (i32.add (local.get $wc) (local.get $wd))))
    (if (i32.eqz (local.get $sum)) (then (i32.store (local.get $out) (i32.const 0)) return))
    (local.set $bias (i32.shr_u (local.get $sum) (i32.const 1)))
    (loop $rgb
      (i32.store8 (i32.add (local.get $out) (local.get $k))
        (i32.div_u (i32.add (local.get $bias) (i32.add
          (i32.add (i32.mul (local.get $wa) (i32.and (local.get $a) (i32.const 255)))
                   (i32.mul (local.get $wb) (i32.and (local.get $b) (i32.const 255))))
          (i32.add (i32.mul (local.get $wc) (i32.and (local.get $c) (i32.const 255)))
                   (i32.mul (local.get $wd) (i32.and (local.get $d) (i32.const 255)))))) (local.get $sum)))
      (local.set $a (i32.shr_u (local.get $a) (i32.const 8)))
      (local.set $b (i32.shr_u (local.get $b) (i32.const 8)))
      (local.set $c (i32.shr_u (local.get $c) (i32.const 8)))
      (local.set $d (i32.shr_u (local.get $d) (i32.const 8)))
      (br_if $rgb (i32.lt_u (local.tee $k (i32.add (local.get $k) (i32.const 1))) (i32.const 3))))
    (i32.store8 offset=3 (local.get $out) (i32.shr_u (i32.add (local.get $sum) (i32.const 2)) (i32.const 2))))

  ;; Four independent 2x2 cells. The largest biased numerator is 260610.
  ;; All operands are exact in f32 and a non-integral quotient is at least
  ;; 1/1020 from an integer. Truncation therefore matches unsigned division.
  ;; A fully transparent cell gives 0/0, which trunc_sat converts to zero.
  (func $halfChannel (param $a v128) (param $b v128) (param $wa v128) (param $wb v128)
    (param $bias v128) (param $denom v128) (result v128)
    (i32x4.trunc_sat_f32x4_s (f32x4.div
      (f32x4.convert_i32x4_s (i32x4.add (local.get $bias)
        (i32x4.add (i32x4.dot_i16x8_s (local.get $a) (local.get $wa))
                   (i32x4.dot_i16x8_s (local.get $b) (local.get $wb)))))
      (local.get $denom))))

  (func $halfFour (param $a v128) (param $b v128) (param $c v128) (param $d v128) (result v128)
    (local $rg v128) (local $ba v128) (local $rg2 v128) (local $ba2 v128)
    (local $wa v128) (local $wb v128) (local $bias v128) (local $denom v128)
    (local $r v128) (local $g v128) (local $blue v128) (local $sum v128)
    (local.set $rg (i8x16.shuffle 0 1 4 5 8 9 12 13 16 17 20 21 24 25 28 29 (local.get $a) (local.get $b)))
    (local.set $ba (i8x16.shuffle 2 3 6 7 10 11 14 15 18 19 22 23 26 27 30 31 (local.get $a) (local.get $b)))
    (local.set $rg2 (i8x16.shuffle 0 1 4 5 8 9 12 13 16 17 20 21 24 25 28 29 (local.get $c) (local.get $d)))
    (local.set $ba2 (i8x16.shuffle 2 3 6 7 10 11 14 15 18 19 22 23 26 27 30 31 (local.get $c) (local.get $d)))
    (local.set $wa (i16x8.shr_u (local.get $ba) (i32.const 8)))
    (local.set $wb (i16x8.shr_u (local.get $ba2) (i32.const 8)))
    (local.set $sum (i32x4.dot_i16x8_s (i16x8.add (local.get $wa) (local.get $wb)) (i16x8.splat (i32.const 1))))
    (local.set $bias (i32x4.shr_u (local.get $sum) (i32.const 1)))
    (local.set $denom (f32x4.convert_i32x4_s (local.get $sum)))
    (local.set $r (call $halfChannel
      (v128.and (local.get $rg) (i16x8.splat (i32.const 255)))
      (v128.and (local.get $rg2) (i16x8.splat (i32.const 255)))
      (local.get $wa) (local.get $wb) (local.get $bias) (local.get $denom)))
    (local.set $g (call $halfChannel
      (i16x8.shr_u (local.get $rg) (i32.const 8)) (i16x8.shr_u (local.get $rg2) (i32.const 8))
      (local.get $wa) (local.get $wb) (local.get $bias) (local.get $denom)))
    (local.set $blue (call $halfChannel
      (v128.and (local.get $ba) (i16x8.splat (i32.const 255)))
      (v128.and (local.get $ba2) (i16x8.splat (i32.const 255)))
      (local.get $wa) (local.get $wb) (local.get $bias) (local.get $denom)))
    (v128.or (v128.or (local.get $r) (i32x4.shl (local.get $g) (i32.const 8)))
      (v128.or (i32x4.shl (local.get $blue) (i32.const 16))
        (i32x4.shl (i32x4.shr_u (i32x4.add (local.get $sum) (i32x4.splat (i32.const 2))) (i32.const 2))
          (i32.const 24)))))

  ;; Even/even pixels arrive first, then the odd columns, then complete
  ;; odd rows. Keep horizontal averages in the reduced canvas itself.
  (func $adamHalf (param $dst i32) (param $src i32) (param $w i32)
    (param $x i32) (param $dx i32) (param $count i32) (param $sample i32)
    (local $p i32) (local $q i32) (local $i i32)
    (local $top i32) (local $pixel i32)
    (local.set $w (call $ceilDiv (local.get $w) (local.get $sample)))
    (local.set $x (i32.div_u (local.get $x) (local.get $sample)))
    (local.set $dx (i32.div_u (local.get $dx) (local.get $sample)))
    (call $requireSpan (local.get $src) (call $rgbaRowBytes (local.get $count)) (call $mainLimit))
    (call $requireSpan (local.get $dst) (call $rgbaRowBytes (call $ceilDiv (local.get $w) (i32.const 2))) (call $mainLimit))
    (block $done (loop $pixel
      (br_if $done (i32.ge_u (local.get $i) (local.get $count)))
      (if (i32.ge_u (local.get $x) (local.get $w)) (then unreachable))
      (local.set $p (call $addr (local.get $dst) (i32.shr_u (local.get $x) (i32.const 1))))
      (local.set $pixel (i32.load (call $addr (local.get $src) (local.get $i))))
      (local.set $i (i32.add (local.get $i) (i32.const 1)))
      (if (i32.eq (local.get $dx) (i32.const 1))
        (then
          ;; The last pass contributes an entire row. Replicate the
          ;; unpaired pixel at an odd edge without advancing past it.
          (local.set $q (local.get $pixel))
          (if (i32.lt_u (local.get $i) (local.get $count)) (then
            (local.set $q (i32.load (call $addr (local.get $src) (local.get $i))))
            (local.set $i (i32.add (local.get $i) (i32.const 1)))))
          (local.set $top (i32.load (local.get $p)))
          (call $averagePixels (local.get $p) (local.get $top) (local.get $top) (local.get $pixel) (local.get $q))
          (local.set $x (i32.add (local.get $x) (i32.const 2))))
        (else
          (if (i32.and (local.get $x) (i32.const 1))
            (then
              (local.set $top (i32.load (local.get $p)))
              (call $averagePixels (local.get $p) (local.get $top) (local.get $top) (local.get $pixel) (local.get $pixel)))
            (else (i32.store (local.get $p) (local.get $pixel))))
          (local.set $x (i32.add (local.get $x) (local.get $dx)))))
      (br $pixel))))

  ;; An Adam7 pass writes one RGBA pixel at each horizontal step.
  ;; Treat it as a strided view, including just the last pixel.
  (func $adamScatter (param $dst i32) (param $src i32) (param $x i32)
    (param $dx i32) (param $count i32)
    (local $i i32) (local $start i32) (local $step i32)
    (if (i32.eqz (local.get $count)) (then return))
    (local.set $start (call $rgbaRowBytes (local.get $x)))
    (local.set $step (call $rgbaRowBytes (local.get $dx)))
    (call $requireSpan (local.get $src) (call $rgbaRowBytes (local.get $count)) (call $mainLimit))
    (call $requireSpan (local.get $dst) (local.get $start) (call $mainLimit))
    (local.set $dst (i32.add (local.get $dst) (local.get $start)))
    (call $canvasSpan (local.get $dst) (i32.const 4) (local.get $count) (local.get $step))
    (loop $pixels
      (if (i32.ge_u (local.get $i) (local.get $count)) (then return))
      (i32.store (i32.add (local.get $dst) (i32.mul (local.get $i) (local.get $step)))
        (i32.load (call $addr (local.get $src) (local.get $i))))
      (local.set $i (i32.add (local.get $i) (i32.const 1)))
      (br $pixels)))

  ;; Keep pending rows of the smaller levels after the input ring.
  ;; Their widths form a geometric series bounded by the source width.
  (func $halfPlan (param $w i32) (param $h i32) (result i32 i32)
    (local $bytes i32)
    (loop $next
      (local.set $w (call $ceilShift (local.get $w) (i32.const 1)))
      (local.set $h (call $ceilShift (local.get $h) (i32.const 1)))
      (if (call $largeRaster (local.get $w) (local.get $h)) (then
        (local.set $bytes (i32.add (local.get $bytes) (i32.shl (local.get $w) (i32.const 2))))
        (br $next))))
    (if (i32.gt_u (local.get $bytes) (i32.const 65408)) (then unreachable))
    (if (local.get $bytes) (then (call $ioEnsure (i32.const 2))))
    (local.get $w) (local.get $h))

  ;; One pixel index drives both inputs. Each vector consumes eight
  ;; pixels and replaces the first four, so the output can reuse buf.
  (func $halfLevel (param $buf i32) (param $pair i32) (param $w i32)
    (local $x i32) (local $right i32) (local $bytes i32)
    (local.set $bytes (call $rgbaRowBytes (local.get $w)))
    (call $requireSpan (local.get $buf) (local.get $bytes) (call $mainLimit))
    (call $requireSpan (local.get $pair) (local.get $bytes) (call $ioLimit))
    (block $tail (loop $vectors
      (br_if $tail (i32.gt_u (i32.add (local.get $x) (i32.const 8)) (local.get $w)))
      (v128.store (i32.add (local.get $buf) (i32.shl (local.get $x) (i32.const 1)))
        (call $halfFour
          (v128.load $io (call $addr (local.get $pair) (local.get $x)))
          (v128.load $io offset=16 (call $addr (local.get $pair) (local.get $x)))
          (v128.load (call $addr (local.get $buf) (local.get $x)))
          (v128.load offset=16 (call $addr (local.get $buf) (local.get $x)))))
      (local.set $x (i32.add (local.get $x) (i32.const 8)))
      (br $vectors)))
    (loop $pixel
      (if (i32.ge_u (local.get $x) (local.get $w)) (then return))
      (local.set $right (call $minU (i32.add (local.get $x) (i32.const 1))
        (i32.sub (local.get $w) (i32.const 1))))
      (call $averagePixels (i32.add (local.get $buf) (i32.shl (local.get $x) (i32.const 1)))
        (i32.load $io (call $addr (local.get $pair) (local.get $x)))
        (i32.load $io (call $addr (local.get $pair) (local.get $right)))
        (i32.load (call $addr (local.get $buf) (local.get $x)))
        (i32.load (call $addr (local.get $buf) (local.get $right))))
      (local.set $x (i32.add (local.get $x) (i32.const 2)))
      (br $pixel)))

  (func $halfPush (param $top i32) (param $src i32)
    (param $w i32) (param $h i32) (param $y i32) (result i32)
    (local $pair i32) (local $bytes i32)
    (if (i32.eqz (i32.and (local.get $y) (i32.const 1))) (then
      (memory.copy (call $copySpan (local.get $top) (local.get $src) (call $rgbaRowBytes (local.get $w))
        (call $mainLimit) (call $mainLimit)))
      (if (i32.lt_u (i32.add (local.get $y) (i32.const 1)) (local.get $h)) (then (return (i32.const -1))))
      (local.set $src (local.get $top))))
    (call $halfRow (local.get $top) (local.get $src) (local.get $w))
    (local.set $pair (global.get $pendingRows))
    (loop $next
      (local.set $w (call $ceilShift (local.get $w) (i32.const 1)))
      (local.set $h (call $ceilShift (local.get $h) (i32.const 1)))
      (local.set $y (i32.shr_u (local.get $y) (i32.const 1)))
      (if (i32.eqz (call $largeRaster (local.get $w) (local.get $h))) (then (return (local.get $y))))
      (local.set $bytes (call $rgbaRowBytes (local.get $w)))
      (if (i32.eqz (i32.and (local.get $y) (i32.const 1))) (then
        (memory.copy $io 0 (call $copySpan (local.get $pair) (local.get $top) (local.get $bytes) (call $ioLimit) (call $mainLimit)))
        (if (i32.lt_u (i32.add (local.get $y) (i32.const 1)) (local.get $h)) (then (return (i32.const -1))))))
      (call $halfLevel (local.get $top) (local.get $pair) (local.get $w))
      (local.set $pair (i32.add (local.get $pair) (local.get $bytes)))
      (br $next))
    unreachable)

  (func (export "previewOpen") (param $w i32) (param $h i32) (param $external i32)
    (result i32 i32 i32 i32 i32)
    (local $x i32) (local $y i32) (local $top i32)
    (if (i32.eqz (call $largeRaster (local.get $w) (local.get $h))) (then
      (return (i32.const 0) (i32.const 0) (i32.const 0) (i32.const 0) (i32.const 0))))
    (if (local.get $external) (then
      (call $prepare (call $rxBytes (local.get $w) (i32.const 2)))
      (local.set $top (call $addr (global.get $input) (local.get $w)))))
    (call $halfPlan (local.get $w) (local.get $h)) (local.set $y) (local.set $x)
    (local.get $x) (local.get $y) (local.get $top)
    (call $rxBytes (local.get $x) (local.get $y)) (call $rxBytes (local.get $x) (i32.const 1)))

  (func (export "previewRow") (param $top i32) (param $src i32) (param $w i32)
    (param $h i32) (param $y i32) (param $stride i32) (result i32)
    (local $row i32)
    (local.set $row (call $halfPush (local.get $top) (local.get $src) (local.get $w) (local.get $h) (local.get $y)))
    (select (i32.const -1) (i32.mul (local.get $row) (local.get $stride)) (i32.lt_s (local.get $row) (i32.const 0))))
