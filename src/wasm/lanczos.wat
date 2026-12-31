  ;; sinc(x) for |x| <= 3. Fold the sine argument into [-pi/2, pi/2].
  (func $sinc (param $x f64) (result f64)
    (local $n f64) (local $r f64) (local $z f64) (local $p f64)
    (if (f64.eq (local.get $x) (f64.const 0)) (then (return (f64.const 1))))
    (local.set $n (f64.nearest (local.get $x)))
    (local.set $r (f64.sub (local.get $x) (local.get $n)))
    (local.set $z (f64.mul (f64.const 9.869604401089358) (f64.mul (local.get $r) (local.get $r))))
    (local.set $p (f64.sub (f64.const 0.0000027557319224) (f64.mul (local.get $z) (f64.const 0.0000000250521084))))
    (local.set $p (f64.sub (f64.const 0.0001984126984127) (f64.mul (local.get $z) (local.get $p))))
    (local.set $p (f64.sub (f64.const 0.0083333333333333) (f64.mul (local.get $z) (local.get $p))))
    (local.set $p (f64.sub (f64.const 0.1666666666666667) (f64.mul (local.get $z) (local.get $p))))
    (local.set $p (f64.sub (f64.const 1) (f64.mul (local.get $z) (local.get $p))))
    (f64.mul (f64.div (local.get $r) (local.get $x))
      (select (f64.neg (local.get $p)) (local.get $p)
        (i32.and (i32.trunc_f64_s (local.get $n)) (i32.const 1)))))

  ;; Reduced IDCT rounds the allocation up to whole samples. Track the
  ;; unused fraction of the final sample, negative on a reversed axis.
  (global $samplePadX (mut f64) (f64.const 0))
  (global $samplePadY (mut f64) (f64.const 0))
  (func $samplePadding (param $size i32) (param $shift i32) (result f64)
    (local $step i32)
    (local.set $step (i32.shl (i32.const 1) (local.get $shift)))
    (f64.div (f64.convert_i32_u (i32.and (i32.sub (i32.const 0) (local.get $size))
      (i32.sub (local.get $step) (i32.const 1)))) (f64.convert_i32_u (local.get $step))))

  ;; Both axes write up to twelve coefficients at the supplied address.
  ;; The caller stores the horizontal window and consumes the vertical one.
  (func $lanczosWeights (param $entry i32) (param $size i32) (param $scaled i32)
    (param $index i32) (param $offset i32) (param $pad f64) (result i32 i32)
    (local $center f64) (local $scale f64) (local $radius f64) (local $x f64)
    (local $first i32) (local $end i32) (local $count i32) (local $i i32) (local $p i32)
    (local $weight f32) (local $total f32)
    (local $extent f64)
    (local.set $extent (f64.sub (f64.convert_i32_u (local.get $size)) (f64.abs (local.get $pad))))
    (local.set $center (f64.sub (f64.div
      (f64.mul (f64.convert_i32_u (i32.add (i32.add (i32.shl (local.get $index) (i32.const 1))
        (i32.const 1)) (local.get $offset))) (local.get $extent))
      (f64.convert_i32_u (i32.shl (local.get $scaled) (i32.const 1))))
      (f64.add (f64.const 0.5) (f64.min (f64.const 0) (local.get $pad)))))
    (local.set $scale (f64.div (f64.convert_i32_u (local.get $scaled)) (local.get $extent)))
    (local.set $radius (f64.div (f64.const 3) (local.get $scale)))
    ;; Clip both edges in integer space. An empty or inverted window
    ;; produces a zero count and fails the same support check.
    (local.set $end (call $minU (local.get $size)
      (i32.trunc_sat_f64_u (f64.ceil (f64.add (local.get $center) (local.get $radius))))))
    (local.set $first (call $minU (local.get $end)
      (i32.trunc_sat_f64_u (f64.ceil (f64.sub (local.get $center) (local.get $radius))))))
    (local.set $count (i32.sub (local.get $end) (local.get $first)))
    (if (i32.ge_u (i32.sub (local.get $count) (i32.const 1)) (i32.const 12)) (then unreachable))
    (call $transformSpan (local.get $entry) (i32.const 48))
    (local.set $i (i32.const 0))
    (loop $taps
      (local.set $p (call $addr (local.get $entry) (local.get $i)))
      (local.set $x (f64.mul (f64.sub (f64.convert_i32_u (i32.add (local.get $first) (local.get $i))) (local.get $center)) (local.get $scale)))
      (local.set $weight (f32.demote_f64 (f64.mul (call $sinc (local.get $x))
        (call $sinc (f64.div (local.get $x) (f64.const 3))))))
      (f32.store (local.get $p) (local.get $weight))
      (local.set $total (f32.add (local.get $total) (local.get $weight)))
      (br_if $taps (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (local.get $count))))
    (loop $normalize
      (local.set $i (i32.sub (local.get $i) (i32.const 1)))
      (local.set $p (call $addr (local.get $entry) (local.get $i)))
      (f32.store (local.get $p) (f32.div (f32.load (local.get $p)) (local.get $total)))
      (br_if $normalize (local.get $i)))
    (local.get $first) (local.get $count))

  ;; Vertical pass into one row of premultiplied floats. Keep negative
  ;; lobes intact until both axes have been filtered.
  (func $lanczos (export "lanczos") (param $dst i32) (param $w i32) (param $h i32)
    (param $sw i32) (param $sh i32) (param $width i32) (param $height i32) (param $ox i32) (param $oy i32)
    (call $lanczosFrom (i32.const 0) (local.get $dst) (local.get $w) (local.get $h)
      (local.get $sw) (local.get $sh) (local.get $width) (local.get $height) (local.get $ox) (local.get $oy)
      (call $addr (local.get $dst) (i32.mul (local.get $width) (local.get $height)))))

  (func $lanczosFrom (param $source i32) (param $dst i32) (param $w i32) (param $h i32)
    (param $sw i32) (param $sh i32) (param $width i32) (param $height i32) (param $ox i32) (param $oy i32)
    (param $vertical i32)
    (local $base i32) (local $y i32) (local $table i32) (local $first i32) (local $count i32)
    (local $left i32) (local $right i32)
    (local.set $base (select (local.get $source) (global.get $input) (local.get $source)))
    (local.set $table (i32.add (i32.add (local.get $vertical) (i32.const 48)) (i32.shl (local.get $w) (i32.const 4))))
    (call $lanczosColumns (local.get $table) (local.get $w)
      (local.get $sw) (local.get $width) (local.get $ox))
    (local.set $right) (local.set $left)
    (loop $rows
      (call $lanczosWeights (local.get $vertical) (local.get $h) (local.get $sh) (local.get $y) (local.get $oy) (global.get $samplePadY))
      (local.set $count) (local.set $first)
      (call $lanczosRow (local.get $source) (call $addr (local.get $base) (i32.mul (local.get $w) (local.get $first)))
        (local.get $dst) (local.get $w) (local.get $table) (local.get $width) (local.get $count)
        (local.get $vertical) (local.get $left) (local.get $right))
      (local.set $dst (call $addr (local.get $dst) (local.get $width)))
      (br_if $rows (i32.lt_u (local.tee $y (i32.add (local.get $y) (i32.const 1))) (local.get $height)))))

  ;; Store inclusive first and last column indices as two u16s. Both
  ;; indices fit the per-axis raster limit, including on ring resumes.
  ;; Place the packed window after the twelve coefficients so every
  ;; weight is addressed directly from the record base. The column table
  ;; needs only four-byte alignment.
  (func $lanczosColumns (param $table i32) (param $w i32) (param $sw i32)
    (param $width i32) (param $ox i32) (result i32 i32)
    (local $entry i32) (local $x i32) (local $first i32) (local $count i32) (local $left i32)
    (loop $columns
      (local.set $entry (i32.add (local.get $table) (i32.mul (local.get $x) (i32.const 52))))
      (call $transformSpan (local.get $entry) (i32.const 52))
      (call $lanczosWeights (local.get $entry)
        (local.get $w) (local.get $sw) (local.get $x) (local.get $ox) (global.get $samplePadX))
      (local.set $count) (local.set $first)
      (if (i32.eqz (local.get $x)) (then (local.set $left (local.get $first))))
      (i32.store offset=48 (local.get $entry) (i32.or (local.get $first)
        (i32.shl (i32.add (local.get $first) (i32.sub (local.get $count) (i32.const 1))) (i32.const 16))))
      (br_if $columns (i32.lt_u (local.tee $x (i32.add (local.get $x) (i32.const 1))) (local.get $width))))
    (local.get $left) (i32.add (local.get $first) (local.get $count)))

  ;; One group of four taps, with the same summation order as the tail.
  (func $lanczos4 (param $sum v128) (param $p i32) (param $entry i32) (result v128)
    (local.set $sum (f32x4.add (local.get $sum) (f32x4.mul
      (v128.load offset=0 (local.get $p)) (v128.load32_splat offset=0 (local.get $entry)))))
    (local.set $sum (f32x4.add (local.get $sum) (f32x4.mul
      (v128.load offset=16 (local.get $p)) (v128.load32_splat offset=4 (local.get $entry)))))
    (local.set $sum (f32x4.add (local.get $sum) (f32x4.mul
      (v128.load offset=32 (local.get $p)) (v128.load32_splat offset=8 (local.get $entry)))))
    (local.set $sum (f32x4.add (local.get $sum) (f32x4.mul
      (v128.load offset=48 (local.get $p)) (v128.load32_splat offset=12 (local.get $entry)))))
    (local.get $sum))

  (func $lanczos1 (param $sum v128) (param $p i32) (param $entry i32) (result v128)
    (f32x4.add (local.get $sum) (f32x4.mul
      (v128.load (local.get $p)) (v128.load32_splat (local.get $entry)))))

  (func $lanczosRow (param $source i32) (param $base i32) (param $dst i32) (param $w i32)
    (param $coeff i32) (param $width i32) (param $tapsY i32)
    (param $vertical i32) (param $left i32) (param $right i32)
    (local $table i32) (local $band i32) (local $outEnd i32)
    (local $tap i32) (local $sourceBytes i32) (local $poolEnd i32) (local $pitch i32)
    (local $packedRow i32) (local $window i32)
    (local $row i32) (local $entry i32) (local $x i32)
    (local $p i32) (local $cursor i32) (local $until i32) (local $end i32) (local $cap i32) (local $sum v128)
    (local $tableEnd i32) (local $last i32) (local $last4 i32)
    (local $r v128) (local $g v128) (local $b v128) (local $a v128)
    (local $pixels v128) (local $weight v128)
    ;; Reconstitute the live scratch span once, including on ring resumes.
    ;; Coefficients end where the premultiplied row begins.
    (local.set $cap (i32.shl (memory.size) (i32.const 16)))
    (if (i32.gt_u (local.get $vertical) (local.get $cap)) (then unreachable))
    (local.set $row (i32.add (local.get $vertical) (i32.const 48)))
    (if (i32.gt_u (local.get $right) (local.get $w)) (then unreachable))
    (if (i32.gt_u (local.get $w) (i32.shr_u (local.get $cap) (i32.const 4))) (then unreachable))
    (local.set $end (i32.add (local.get $row) (i32.shl (local.get $right) (i32.const 4))))
    (if (i32.gt_u (local.get $end) (local.get $cap)) (then unreachable))
    (if (i32.ge_u (local.get $left) (local.get $right)) (then unreachable))
    (if (i32.gt_u (i32.sub (local.get $tapsY) (i32.const 1)) (i32.const 11)) (then unreachable))
    ;; Vertical taps occupy contiguous source rows in the selected memory.
    (local.set $pitch (i32.shl (local.get $w) (i32.const 2)))
    (local.set $sourceBytes (i32.mul (local.get $pitch) (local.get $tapsY)))
    (local.set $poolEnd (i32.shl (memory.size $pool) (i32.const 16)))
    (if (local.get $source)
      (then
        (call $requireSpan (local.get $base) (local.get $sourceBytes) (local.get $poolEnd)))
      (else (call $transformSpan (local.get $base) (local.get $sourceBytes))))
    (local.set $x (local.get $left))
    ;; Accumulate four columns in parallel, in the same tap order as the tail.
    ;; Each column has its own alpha, but all four share the vertical weight.
    (block $complete (loop $columns4
      (br_if $complete (i32.gt_u (i32.add (local.get $x) (i32.const 4)) (local.get $right)))
      (local.set $cursor (i32.add (local.get $row) (i32.shl (local.get $x) (i32.const 4))))
      (local.set $p (call $addr (local.get $base) (local.get $x)))
      (local.set $tap (i32.const 0))
      (local.set $r (v128.const i32x4 0 0 0 0))
      (local.set $g (local.get $r)) (local.set $b (local.get $r)) (local.set $a (local.get $r))
      (loop $taps
        (local.set $entry (call $addr (local.get $vertical) (local.get $tap)))
        (local.set $pixels (if (result v128) (local.get $source)
          (then
            (call $requireSpan (local.get $p) (i32.const 16) (local.get $poolEnd))
            (v128.load $pool (local.get $p)))
          (else (v128.load (local.get $p)))))
        (local.set $weight (f32x4.mul (v128.load32_splat (local.get $entry))
          (f32x4.convert_i32x4_s (i32x4.shr_u (local.get $pixels) (i32.const 24)))))
        (local.set $a (f32x4.add (local.get $a) (local.get $weight)))
        (local.set $r (f32x4.add (local.get $r) (f32x4.mul (local.get $weight)
          (f32x4.convert_i32x4_s (v128.and (i32x4.splat (i32.const 255))
            (local.get $pixels))))))
        ;; Extract the middle bytes directly into zero-extended dword lanes.
        (local.set $g (f32x4.add (local.get $g) (f32x4.mul (local.get $weight)
          (f32x4.convert_i32x4_s (i8x16.shuffle 1 16 16 16 5 16 16 16 9 16 16 16 13 16 16 16
            (local.get $pixels) (v128.const i32x4 0 0 0 0))))))
        (local.set $b (f32x4.add (local.get $b) (f32x4.mul (local.get $weight)
          (f32x4.convert_i32x4_s (i8x16.shuffle 2 16 16 16 6 16 16 16 10 16 16 16 14 16 16 16
            (local.get $pixels) (v128.const i32x4 0 0 0 0))))))
        (local.set $p (i32.add (local.get $p) (local.get $pitch)))
        (local.set $tap (i32.add (local.get $tap) (i32.const 1)))
        (br_if $taps (i32.lt_u (local.get $tap) (local.get $tapsY))))
      (call $transpose4x4 (local.get $r) (local.get $g) (local.get $b) (local.get $a))
      local.set $a local.set $b local.set $g local.set $r
      (v128.store (local.get $cursor) (local.get $r))
      (v128.store offset=16 (local.get $cursor) (local.get $g))
      (v128.store offset=32 (local.get $cursor) (local.get $b))
      (v128.store offset=48 (local.get $cursor) (local.get $a))
      (local.set $x (i32.add (local.get $x) (i32.const 4)))
      (br $columns4)))
    (local.set $last (i32.sub (local.get $end) (i32.const 16)))
    (if (i32.lt_u (local.get $x) (local.get $right)) (then
      (loop $vert
        (local.set $cursor (i32.add (local.get $row) (i32.shl (local.get $x) (i32.const 4))))
        (local.set $p (call $addr (local.get $base) (local.get $x)))
        (local.set $tap (i32.const 0))
        (local.set $sum (v128.const i32x4 0 0 0 0))
        (loop $v
          (local.set $entry (call $addr (local.get $vertical) (local.get $tap)))
          (local.set $pixels (if (result v128) (local.get $source)
            (then
              (call $requireSpan (local.get $p) (i32.const 4) (local.get $poolEnd))
              (v128.load32_zero $pool (local.get $p)))
            (else (v128.load32_zero (local.get $p)))))
          (local.set $sum (f32x4.add (local.get $sum) (call $weightedPixel
            (f32x4.convert_i32x4_s (i32x4.extend_low_i16x8_u (i16x8.extend_low_i8x16_u (local.get $pixels))))
            (f32.load (local.get $entry)))))
          (local.set $p (i32.add (local.get $p) (local.get $pitch)))
          (local.set $tap (i32.add (local.get $tap) (i32.const 1)))
          (br_if $v (i32.lt_u (local.get $tap) (local.get $tapsY))))
        (v128.store (local.get $cursor) (local.get $sum))
        (local.set $x (i32.add (local.get $x) (i32.const 1)))
        (br_if $vert (i32.lt_u (local.get $x) (local.get $right))))))
    ;; Walk complete coefficient records up to the exclusive table end.
    (if (i32.gt_u (local.get $coeff) (local.get $cap)) (then unreachable))
    (if (i32.gt_u (local.get $width) (i32.div_u (local.get $cap) (i32.const 52))) (then unreachable))
    (if (i32.eqz (local.get $width)) (then unreachable))
    (local.set $tableEnd (i32.add (local.get $coeff) (i32.mul (local.get $width) (i32.const 52))))
    (if (i32.gt_u (local.get $tableEnd) (local.get $cap)) (then unreachable))
    ;; Decode the destination memory once. The coefficient record and
    ;; its output pixel use the same column index.
    (local.set $band (i32.lt_s (local.get $dst) (i32.const 0)))
    (local.set $dst (i32.and (local.get $dst) (i32.const 0x7fffffff)))
    (local.set $outEnd (call $addr (local.get $dst) (local.get $width)))
    (if (local.get $band)
      (then (if (i32.gt_u (local.get $outEnd) (i32.shl (memory.size $bandMemory) (i32.const 16))) (then unreachable)))
      (else (if (i32.gt_u (local.get $outEnd) (local.get $cap)) (then unreachable))))
    (local.set $x (i32.const 0))
    (block $done (loop $horizontal
      (br_if $done (i32.ge_u (local.get $x) (local.get $width)))
      (local.set $table (i32.add (local.get $coeff) (i32.mul (local.get $x) (i32.const 52))))
      (local.set $entry (local.get $table))
      (local.set $window (i32.load offset=48 (local.get $table)))
      (local.set $sum (v128.const i32x4 0 0 0 0))
      (local.set $p (i32.add (local.get $row) (i32.shl (i32.and (local.get $window) (i32.const 65535)) (i32.const 4))))
      ;; Use inclusive endpoints so a partial final group needs no padding.
      (local.set $until (call $minU (local.get $last)
        (i32.add (local.get $row) (i32.shl (i32.shr_u (local.get $window) (i32.const 16)) (i32.const 4)))))
      (local.set $last4 (i32.sub (local.get $until) (i32.const 48)))
      ;; A record contains at most three groups. Only a partial group
      ;; needs a scalar tail, and a full third group ends the column.
      (block $finished
        (block $tail
          (br_if $tail (i32.gt_u (local.get $p) (local.get $last4)))
          (local.set $sum (call $lanczos4 (local.get $sum) (local.get $p) (local.get $entry)))
          (local.set $p (i32.add (local.get $p) (i32.const 64)))
          (local.set $entry (i32.add (local.get $table) (i32.const 16)))
          (br_if $tail (i32.gt_u (local.get $p) (local.get $last4)))
          (local.set $sum (call $lanczos4 (local.get $sum) (local.get $p) (local.get $entry)))
          (local.set $p (i32.add (local.get $p) (i32.const 64)))
          (local.set $entry (i32.add (local.get $table) (i32.const 32)))
          (br_if $tail (i32.gt_u (local.get $p) (local.get $last4)))
          (local.set $sum (call $lanczos4 (local.get $sum) (local.get $p) (local.get $entry)))
          (br $finished))
        (br_if $finished (i32.gt_u (local.get $p) (local.get $until)))
        (local.set $sum (call $lanczos1 (local.get $sum) (local.get $p) (local.get $entry)))
        (local.set $p (i32.add (local.get $p) (i32.const 16)))
        (br_if $finished (i32.gt_u (local.get $p) (local.get $until)))
        (local.set $sum (call $lanczos1 (local.get $sum) (local.get $p) (i32.add (local.get $entry) (i32.const 4))))
        (local.set $p (i32.add (local.get $p) (i32.const 16)))
        (br_if $finished (i32.gt_u (local.get $p) (local.get $until)))
        (local.set $sum (call $lanczos1 (local.get $sum) (local.get $p) (i32.add (local.get $entry) (i32.const 8)))))
      ;; Negative lobes can push opacity below half a byte.
      (local.set $packedRow (if (result i32)
        (f32.lt (f32x4.extract_lane 3 (local.get $sum)) (f32.const 0.5))
        (then (i32.const 0)) (else (call $packF (call $straight (local.get $sum))))))
      (if (local.get $band)
        (then (i32.store $bandMemory (call $addr (local.get $dst) (local.get $x)) (local.get $packedRow)))
        (else (i32.store (call $addr (local.get $dst) (local.get $x)) (local.get $packedRow))))
      (local.set $x (i32.add (local.get $x) (i32.const 1)))
      (br $horizontal))))
