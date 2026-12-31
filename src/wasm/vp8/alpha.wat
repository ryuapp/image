  ;; One reconstructed alpha row followed by half-width 16-bit sums
  ;; and a half-width output row for the optional 2x reduction.
  (func $alphaInit (param $w i32) (result i32)
    (local $p i32)
    (local.set $p (call $alloc (i32.mul (local.get $w) (i32.const 4))))
    (memory.fill (local.get $p) (i32.const 0) (i32.mul (local.get $w) (i32.const 4)))
    (local.get $p))

  (func $alphaRow (param $src i32) (param $prev i32)
    (param $w i32) (param $y i32) (param $flags i32) (param $reduce i32) (result i32)
    (local $filter i32) (local $shift i32) (local $channel i32) (local $x i32) (local $left i32)
    (local $top i32) (local $corner i32) (local $pred i32) (local $p i32)
    (local $sum i32) (local $out i32) (local $n i32)
    (if (i32.gt_u (i32.sub (local.get $w) (i32.const 1)) (i32.const 16383)) (then unreachable))
    ;; The same scratch row holds prediction bytes, pair sums and the
    ;; downsampled row. The source is either raw alpha or VP8L green.
    (call $webpSpan (local.get $prev) (i32.shl (local.get $w) (i32.const 2)))
    (local.set $filter (i32.and (i32.shr_u (local.get $flags) (i32.const 2)) (i32.const 3)))
    (local.set $channel (i32.and (local.get $flags) (i32.const 1)))
    (local.set $shift (i32.shl (local.get $channel) (i32.const 1)))
    (call $webpSpan (local.get $src) (i32.shl (local.get $w) (local.get $shift)))
    (local.set $sum (i32.add (local.get $prev) (local.get $w)))
    (loop $pixel
      (local.set $p (i32.add (local.get $prev) (local.get $x)))
      (local.set $top (i32.load8_u (local.get $p)))
      (if (local.get $filter) (then
        (local.set $pred (local.get $left))
        (if (local.get $y) (then
          (if (i32.or (i32.eqz (local.get $x)) (i32.eq (local.get $filter) (i32.const 2)))
            (then (local.set $pred (local.get $top)))
            (else (if (i32.eq (local.get $filter) (i32.const 3))
              (then (local.set $pred (call $vpClip (i32.sub
                (i32.add (local.get $left) (local.get $top)) (local.get $corner))))))))))))
      (local.set $corner (local.get $top))
      (local.set $left (i32.and (i32.add (local.get $pred)
        (i32.load8_u (i32.add (local.get $src)
          (i32.add (i32.shl (local.get $x) (local.get $shift)) (local.get $channel))))) (i32.const 255)))
      (i32.store8 (local.get $p) (local.get $left))
      (if (local.get $reduce) (then
        (local.set $p (i32.add (local.get $sum) (i32.and (local.get $x) (i32.const -2))))
        (i32.store16 (local.get $p) (i32.add (i32.load16_u (local.get $p)) (local.get $left)))))
      (br_if $pixel (i32.lt_u (local.tee $x (i32.add (local.get $x) (i32.const 1))) (local.get $w))))
    (if (i32.ne (local.get $reduce) (i32.const 2)) (then (return (local.get $prev))))
    (local.set $out (i32.add (i32.add (local.get $sum) (local.get $w)) (i32.const 1)))
    (local.set $x (i32.const 0))
    (loop $pair
      (local.set $p (i32.add (local.get $sum) (local.get $x)))
      (local.set $n (i32.shl (i32.add (i32.const 1) (i32.and (local.get $y) (i32.const 1)))
        (i32.lt_u (i32.add (local.get $x) (i32.const 1)) (local.get $w))))
      (i32.store8 (i32.add (local.get $out) (i32.shr_u (local.get $x) (i32.const 1)))
        (i32.div_u (i32.add (i32.load16_u (local.get $p)) (i32.shr_u (local.get $n) (i32.const 1))) (local.get $n)))
      (i32.store16 (local.get $p) (i32.const 0))
      (br_if $pair (i32.lt_u (local.tee $x (i32.add (local.get $x) (i32.const 2))) (local.get $w))))
    (local.get $out))

  (func $applyAlpha (param $rgba i32) (param $a i32) (param $n i32)
    (local $x i32)
    ;; The streaming decoder may apply a whole strip in one call.
    (if (i32.gt_u (local.get $n) (i32.const 0x3fffffff)) (then unreachable))
    (call $webpSpan (local.get $rgba) (i32.shl (local.get $n) (i32.const 2)))
    (call $webpSpan (local.get $a) (local.get $n))
    (block $done (loop $pixel
      (br_if $done (i32.ge_u (local.get $x) (local.get $n)))
      (i32.store8 offset=3 (call $addr (local.get $rgba) (local.get $x))
        (i32.load8_u (i32.add (local.get $a) (local.get $x))))
      (local.set $x (i32.add (local.get $x) (i32.const 1)))
      (br $pixel))))

  (func $alphaFlags (export "alphaFlags") (param $p i32) (param $n i32) (param $pixels i32) (result i32)
    (local $f i32)
    (local.set $f (i32.load8_u (local.get $p)))
    (if (i32.and (local.get $f) (i32.const 0xe2)) (then unreachable))
    (if (i32.and (i32.eqz (i32.and (local.get $f) (i32.const 1)))
      (i32.ne (local.get $n) (i32.add (local.get $pixels) (i32.const 1)))) (then unreachable))
    (local.get $f))

  ;; Each level owns four bytes per source column for prediction and sums.
  (func $alphaPlan (param $w i32) (param $h i32) (param $full i32)
    (result i32 i32 i32 i32) (local $scratch i32) (local $levels i32)
    (block $done (loop $level
      (local.set $scratch (i32.add (local.get $scratch) (i32.shl (local.get $w) (i32.const 2))))
      (br_if $done (i32.or (local.get $full) (i32.eqz (call $largeRaster (local.get $w) (local.get $h)))))
      (local.set $levels (i32.add (local.get $levels) (i32.const 1)))
      (local.set $w (call $ceilShift (local.get $w) (i32.const 1)))
      (local.set $h (call $ceilShift (local.get $h) (i32.const 1)))
      (br_if $level (call $largeRaster (local.get $w) (local.get $h)))))
    (local.get $w) (local.get $h) (local.get $scratch) (local.get $levels))

  (func $alphaCascade (param $ptr i32) (param $prev i32) (param $w i32)
    (param $h i32) (param $y i32) (param $flags i32) (param $levels i32) (result i32)
    (local $wait i32)
    (if (i32.eqz (local.get $levels)) (then
      (return (call $alphaRow (local.get $ptr) (local.get $prev) (local.get $w) (local.get $y) (local.get $flags) (i32.const 0)))))
    (loop $level
      (local.set $wait (i32.and (i32.eqz (i32.and (local.get $y) (i32.const 1)))
        (i32.lt_u (i32.add (local.get $y) (i32.const 1)) (local.get $h))))
      (local.set $ptr (call $alphaRow (local.get $ptr) (local.get $prev) (local.get $w) (local.get $y)
        (local.get $flags) (select (i32.const 1) (i32.const 2) (local.get $wait))))
      (if (local.get $wait) (then (return (i32.const 0))))
      (local.set $flags (i32.const 0))
      (local.set $prev (i32.add (local.get $prev) (i32.shl (local.get $w) (i32.const 2))))
      (local.set $w (call $ceilShift (local.get $w) (i32.const 1)))
      (local.set $h (call $ceilShift (local.get $h) (i32.const 1)))
      (local.set $y (i32.shr_u (local.get $y) (i32.const 1)))
      (br_if $level (local.tee $levels (i32.sub (local.get $levels) (i32.const 1)))))
    (local.get $ptr))

  ;; Raw and VP8L masks share the prediction and reduction cursor.
  (global $waFlags (mut i32) (i32.const 0))
  (global $waLevels (mut i32) (i32.const 0))
  (global $waScratch (mut i32) (i32.const 0))
  (global $waStride (mut i32) (i32.const 0))
  (global $waPrev (mut i32) (i32.const 0))
  (global $waW (mut i32) (i32.const 0))
  (global $waH (mut i32) (i32.const 0))
  (func $alphaOpen (param $p i32) (param $n i32) (param $w i32)
    (param $h i32) (param $full i32) (result i32 i32 i32)
    (local $rows i32)
    (if (i32.le_u (local.get $n) (i32.const 1)) (then unreachable))
    (global.set $waW (local.get $w)) (global.set $waH (local.get $h))
    (global.set $waFlags (call $alphaFlags (local.get $p) (local.get $n) (i32.mul (local.get $w) (local.get $h))))
    (call $alphaPlan (local.get $w) (local.get $h) (local.get $full))
    (global.set $waLevels) (global.set $waScratch) (local.set $rows) (global.set $waStride)
    (if (i32.gt_u (i32.mul (global.get $waStride) (local.get $rows)) (i32.const 100000000))
      (then (return (i32.const 0) (i32.const 0) (i32.const 0))))
    (if (i32.eqz (i32.and (global.get $waFlags) (i32.const 1))) (then
      ;; Validate both lengths before forming their sum. The frame
      ;; reserves the input row followed by all prediction levels.
      (if (i32.gt_u (local.get $w) (global.get $memoryLimit)) (then unreachable))
      (if (i32.gt_u (global.get $waScratch) (i32.sub (global.get $memoryLimit) (local.get $w))) (then unreachable))
      (call $prepare (i32.add (local.get $w) (global.get $waScratch)))
      (global.set $waPrev (i32.add (global.get $input) (local.get $w)))
      (memory.fill (global.get $waPrev) (i32.const 0) (global.get $waScratch))))
    (global.get $waStride) (i32.mul (global.get $waStride) (local.get $rows))
    (i32.and (global.get $waFlags) (i32.const 1)))

  (func $alphaBind
    (global.set $waPrev (call $alphaInit (i32.shr_u (global.get $waScratch) (i32.const 2)))))
  (func $alphaRead (param $ptr i32) (param $y i32) (result i32 i32)
    (call $alphaCascade (local.get $ptr) (global.get $waPrev) (global.get $waW)
      (global.get $waH) (local.get $y) (global.get $waFlags) (global.get $waLevels))
    (i32.mul (i32.shr_u (local.get $y) (global.get $waLevels)) (global.get $waStride)))
