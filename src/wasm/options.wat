  ;; Scan UTF-16 code units without borrowing memory from a live decoder.
  ;; 0 expects a value, 1 integer, 2 decimal point, 3 fraction,
  ;; 4 percent suffix, 5 whitespace following a complete component.
  (func $optionStep (param $s i32) (param $c i32) (param $rgb i32) (result i32)
    (local $start i32)
    (local.set $start (i32.or (i32.eqz (local.get $s)) (i32.eq (local.get $s) (i32.const 5))))
    (if (i32.le_u (i32.sub (local.get $c) (i32.const 48)) (i32.const 9))
      (then
        (if (i32.eq (local.get $s) (i32.const 4)) (then (return (i32.const -1))))
        (return (select (i32.const 3) (i32.const 1)
          (i32.and (i32.ge_u (local.get $s) (i32.const 2)) (i32.eqz (local.get $start)))))))
    (if (i32.eq (local.get $c) (i32.const 46))
      (then (return (select (i32.const 2) (i32.const -1)
        (i32.or (i32.eq (local.get $s) (i32.const 1)) (i32.and (local.get $rgb) (local.get $start)))))))
    (if (i32.or (i32.eqz (local.get $rgb)) (i32.eq (local.get $s) (i32.const 2)))
      (then (return (i32.const -1))))
    (if (i32.eq (local.get $c) (i32.const 32))
      (then (return (select (i32.const 5) (i32.const 0) (local.get $s)))))
    (if (i32.eqz (local.get $s)) (then (return (i32.const -1))))
    (if (i32.or (i32.eq (local.get $c) (i32.const 44)) (i32.eq (local.get $c) (i32.const 47)))
      (then (return (i32.const 0))))
    (select (i32.const 4) (i32.const -1)
      (i32.and (i32.eq (local.get $c) (i32.const 37)) (i32.lt_u (local.get $s) (i32.const 4)))))

  (func $colorPart (param $v f64) (param $percent i32) (param $index i32) (result i32)
    (local $max f64) (local $base f64)
    (local.set $max (select (f64.const 100)
      (select (f64.const 1) (f64.const 255) (i32.eq (local.get $index) (i32.const 3))) (local.get $percent)))
    (if (i32.eqz (i32.and (f64.ge (local.get $v) (f64.const 0)) (f64.le (local.get $v) (local.get $max))))
      (then (return (i32.const -1))))
    (local.set $v (f64.div (f64.mul (local.get $v) (f64.const 255)) (local.get $max)))
    (local.set $base (f64.floor (local.get $v)))
    (i32.add (i32.trunc_f64_u (local.get $base))
      (f64.ge (f64.sub (local.get $v) (local.get $base)) (f64.const 0.5))))

  ;; Expand CSS shorthand and reverse channel order for little-endian RGBA.
  (func $hexPixel (param $hex i32) (param $n i32) (result i32)
    (local $bits i32) (local $mask i32) (local $scale i32) (local $rgba i32)
    (local.set $bits (select (i32.const 4) (i32.const 8) (i32.lt_u (local.get $n) (i32.const 5))))
    (local.set $mask (i32.sub (i32.shl (i32.const 1) (local.get $bits)) (i32.const 1)))
    (local.set $scale (i32.div_u (i32.const 255) (local.get $mask)))
    (local.set $n (select (i32.const 3) (i32.const 4)
      (i32.or (i32.eq (local.get $n) (i32.const 3)) (i32.eq (local.get $n) (i32.const 6)))))
    (if (i32.eq (local.get $n) (i32.const 3)) (then (local.set $rgba (i32.const 255))))
    (loop $channels
      (local.set $rgba (i32.or (i32.shl (local.get $rgba) (i32.const 8))
        (i32.mul (i32.and (local.get $hex) (local.get $mask)) (local.get $scale))))
      (local.set $hex (i32.shr_u (local.get $hex) (local.get $bits)))
      (br_if $channels (local.tee $n (i32.sub (local.get $n) (i32.const 1)))))
    (local.get $rgba))

  ;; Round nonnegative CSS distances, including values immediately below
  ;; a half pixel where adding 0.5 first would lose the distinction.
  (func $edgeRound (param $v f64) (result i32) (local $floor f64)
    (local.set $floor (f64.floor (local.get $v)))
    (i32.add (i32.trunc_f64_u (local.get $floor))
      (f64.ge (f64.sub (local.get $v) (local.get $floor)) (f64.const 0.5))))

  (func $edgePixels (param $v f64) (param $extent i32)
    (param $dpr f64) (param $fraction i32) (param $percent i32) (result i32)
    (if (local.get $percent) (then
      (return (call $edgeRound (f64.div (f64.mul (local.get $v) (f64.convert_i32_u (local.get $extent))) (f64.const 100))))))
    (if (i32.and (local.get $fraction) (f64.lt (local.get $v) (f64.const 1)))
      (then (return (call $edgeRound (f64.mul (local.get $v) (f64.convert_i32_u (local.get $extent)))))))
    (if (f64.ne (local.get $v) (f64.trunc (local.get $v))) (then (return (i32.const -1))))
    (call $edgeRound (f64.mul (local.get $v) (local.get $dpr))))

  (func $trimAxis (param $n i32) (param $start i32)
    (param $edge i32) (param $explicit i32) (result i32)
    (if (i32.ge_u (local.get $start) (local.get $n)) (then (return (i32.const 0))))
    (local.set $n (i32.sub (local.get $n) (local.get $start)))
    (if (i32.gt_u (local.get $edge) (local.get $n)) (then (return (i32.const 0))))
    (select (local.get $edge) (i32.sub (local.get $n) (local.get $edge)) (local.get $explicit)))

  (func $trimPad (export "trimPad") (param $w i32) (param $h i32) (param $x i32) (param $y i32)
    (param $r i32) (param $b i32) (param $pad i32) (result i32 i32 i32 i32)
    (local.set $x (i32.sub (call $maxU (local.get $x) (local.get $pad)) (local.get $pad)))
    (local.set $y (i32.sub (call $maxU (local.get $y) (local.get $pad)) (local.get $pad)))
    (local.get $x) (local.get $y)
    (i32.sub (call $minU (local.get $w) (i32.add (local.get $r) (local.get $pad))) (local.get $x))
    (i32.sub (call $minU (local.get $h) (i32.add (local.get $b) (local.get $pad))) (local.get $y)))

  ;; Offsets are JS safe integers, including those outside the i32 range.
  (func $drawOrigin (param $size i32) (param $tile i32) (param $start f64)
    (param $end f64) (param $repeat i32) (result f64) (local $space f64) (local $phase i64)
    (local.set $space (f64.convert_i32_s (i32.sub (local.get $size) (local.get $tile))))
    (if (f64.ne (local.get $start) (local.get $start)) (then
      (local.set $start (select (f64.sub (local.get $space) (local.get $end))
        (f64.floor (f64.mul (local.get $space) (f64.const 0.5))) (f64.eq (local.get $end) (local.get $end))))))
    (if (i32.eqz (local.get $repeat)) (then (return (local.get $start))))
    (local.set $phase (i64.rem_s (i64.trunc_f64_s (local.get $start)) (i64.extend_i32_u (local.get $tile))))
    (f64.convert_i64_s (select (i64.sub (local.get $phase) (i64.extend_i32_u (local.get $tile)))
      (local.get $phase) (i64.gt_s (local.get $phase) (i64.const 0)))))

  (func $rgbaPixel (export "rgbaPixel") (param $r i32) (param $g i32) (param $b i32) (param $a i32) (result i32)
    (i32.or (i32.or (local.get $r) (i32.shl (local.get $g) (i32.const 8)))
      (i32.or (i32.shl (local.get $b) (i32.const 16)) (i32.shl (local.get $a) (i32.const 24)))))

  (func $padPixel (export "padPixel") (param $p i32) (result i32 i32)
    (local $a i32)
    (local.set $a (i32.shr_u (local.get $p) (i32.const 24)))
    (select (local.get $p) (i32.const 0) (local.get $a)) (local.get $a))

  (func $trimUnion (param $x i32) (param $y i32) (param $r i32) (param $b i32)
    (param $row i32) (param $l0 i32) (param $t0 i32) (param $r0 i32) (param $b0 i32)
    (result i32 i32 i32 i32)
    (if (i32.eqz (local.get $r0)) (then (return (local.get $x) (local.get $y) (local.get $r) (local.get $b))))
    (call $minU (local.get $x) (local.get $l0))
    (call $minU (local.get $y) (i32.add (local.get $row) (local.get $t0)))
    (call $maxU (local.get $r) (local.get $r0))
    (call $maxU (local.get $b) (i32.add (local.get $row) (local.get $b0))))

  ;; The longest keyword fits in 55 bits with five bits per letter. No
  ;; scratch allocation while a decoder or an inline surface is live.
  (global $cssWord (mut i64) (i64.const 0))
  (global $cssDigits (mut i32) (i32.const 0))
  (global $cssHex (mut i32) (i32.const 0))
  (global $cssRgb (mut i32) (i32.const 0))
  (global $cssState (mut i32) (i32.const 0))
  (global $cssStart (mut i32) (i32.const 0))
  (global $cssPercent (mut i32) (i32.const 0))
  (func (export "colorStart")
    (global.set $cssWord (i64.const 0)) (global.set $cssDigits (i32.const 0))
    (global.set $cssHex (i32.const 0))
    (global.set $cssRgb (i32.const 0)) (global.set $cssState (i32.const 0)))

  ;; Return a decimal slice only when a channel closes. The host's Number
  ;; conversion preserves exact rounding for arbitrarily long decimals.
  (func (export "colorChar") (param $c i32) (param $i i32) (param $last i32) (result i32 i32)
    (local $v i32) (local $state i32) (local $next i32)
    (if (global.get $cssRgb) (then
      (if (local.get $last) (then
        (if (i32.ne (local.get $c) (i32.const 41)) (then (return (i32.const -1) (i32.const 0))))
        (local.set $c (i32.const 32))))
      (local.set $state (global.get $cssState))
      (local.set $next (call $optionStep (local.get $state) (local.get $c) (i32.const 1)))
      (if (i32.lt_s (local.get $next) (i32.const 0)) (then (return (i32.const -1) (i32.const 0))))
      (global.set $cssState (local.get $next))
      (if (i32.or (i32.eqz (local.get $state)) (i32.eq (local.get $state) (i32.const 5)))
        (then (global.set $cssStart (local.get $i)))
        (else
          (if (i32.or (i32.eqz (local.get $next)) (i32.eq (local.get $next) (i32.const 5))) (then
            (global.set $cssPercent (i32.eq (local.get $state) (i32.const 4)))
            (return (global.get $cssStart) (i32.sub (local.get $i) (global.get $cssPercent)))))))
      (return (i32.const 0) (i32.const 0))))
    (if (i32.and (i32.eqz (local.get $i)) (i32.eq (local.get $c) (i32.const 35)))
      (then (global.set $cssWord (i64.const -1)) (return (i32.const 0) (i32.const 0))))
    (if (i32.eq (local.get $c) (i32.const 40)) (then
      (if (i32.or (i64.eq (global.get $cssWord) (i64.const 18658))
          (i64.eq (global.get $cssWord) (i64.const 597057))) (then
        (global.set $cssRgb (i32.const 1)) (global.set $cssDigits (i32.const 0))
        (global.set $cssHex (i32.const 0))
        (return (i32.const 0) (i32.const 0))))))
    (if (i32.ge_u (local.get $i) (i32.const 11)) (then (return (i32.const -1) (i32.const 0))))
    (local.set $v (i32.sub (local.get $c) (i32.const 96)))
    (global.set $cssWord (select
      (i64.or (i64.shl (global.get $cssWord) (i64.const 5)) (i64.extend_i32_u (local.get $v)))
      (i64.const -1) (i32.lt_u (i32.sub (local.get $v) (i32.const 1)) (i32.const 26))))
    (local.set $v (select (i32.add (local.get $v) (i32.const 9))
      (select (i32.sub (local.get $c) (i32.const 48)) (i32.const -1) (i32.lt_u (i32.sub (local.get $c) (i32.const 48)) (i32.const 10))) (i32.lt_u (i32.sub (local.get $v) (i32.const 1)) (i32.const 6))))
    (if (i32.gt_u (local.get $v) (i32.const 15)) (then (global.set $cssDigits (i32.const -16))))
    (global.set $cssHex (i32.or (i32.shl (global.get $cssHex) (i32.const 4)) (local.get $v)))
    (global.set $cssDigits (i32.add (global.get $cssDigits) (i32.const 1)))
    (i32.const 0) (i32.const 0))

  (func (export "colorNumber") (param $value f64) (result i32) (local $v i32)
    (local.set $v (call $colorPart (local.get $value) (global.get $cssPercent) (global.get $cssDigits)))
    (if (i32.or (i32.ge_u (global.get $cssDigits) (i32.const 4)) (i32.lt_s (local.get $v) (i32.const 0)))
      (then (return (i32.const 0))))
    (global.set $cssHex (i32.or (global.get $cssHex)
      (i32.shl (local.get $v) (i32.shl (global.get $cssDigits) (i32.const 3)))))
    (global.set $cssDigits (i32.add (global.get $cssDigits) (i32.const 1)))
    (i32.const 1))

  (func (export "colorEnd") (result i32 i32) (local $word i64) (local $n i32)
    (local.set $n (global.get $cssDigits))
    (if (global.get $cssRgb) (then
      (return (i32.and (i32.eq (global.get $cssState) (i32.const 5)) (i32.ge_u (local.get $n) (i32.const 3)))
        (i32.or (global.get $cssHex) (select (i32.const 0xff000000) (i32.const 0) (i32.eq (local.get $n) (i32.const 3)))))))
    (local.set $word (global.get $cssWord))
    ;; transparent
    (if (i64.eq (local.get $word) (i64.const 0x524174e01915d4))
      (then (return (i32.const 1) (i32.const 0x00000000))))
    ;; white
    (if (i64.eq (local.get $word) (i64.const 0x1742685))
      (then (return (i32.const 1) (i32.const 0xffffffff))))
    ;; black
    (if (i64.eq (local.get $word) (i64.const 0x26046b))
      (then (return (i32.const 1) (i32.const 0xff000000))))
    ;; red
    (if (i64.eq (local.get $word) (i64.const 0x48a4))
      (then (return (i32.const 1) (i32.const 0xff0000ff))))
    ;; green
    (if (i64.eq (local.get $word) (i64.const 0x7914ae))
      (then (return (i32.const 1) (i32.const 0xff008000))))
    ;; blue
    (if (i64.eq (local.get $word) (i64.const 0x132a5))
      (then (return (i32.const 1) (i32.const 0xffff0000))))
    ;; yellow
    (if (i64.eq (local.get $word) (i64.const 0x325631f7))
      (then (return (i32.const 1) (i32.const 0xff00ffff))))
    ;; gray
    (if (i64.eq (local.get $word) (i64.const 0x3c839))
      (then (return (i32.const 1) (i32.const 0xff808080))))
    ;; grey
    (if (i64.eq (local.get $word) (i64.const 0x3c8b9))
      (then (return (i32.const 1) (i32.const 0xff808080))))
    ;; cyan
    (if (i64.eq (local.get $word) (i64.const 0x1e42e))
      (then (return (i32.const 1) (i32.const 0xffffff00))))
    ;; magenta
    (if (i64.eq (local.get $word) (i64.const 0x34272ba81))
      (then (return (i32.const 1) (i32.const 0xffff00ff))))
    ;; orange
    (if (i64.eq (local.get $word) (i64.const 0x1f20b8e5))
      (then (return (i32.const 1) (i32.const 0xff00a5ff))))
    ;; purple
    (if (i64.eq (local.get $word) (i64.const 0x21594185))
      (then (return (i32.const 1) (i32.const 0xff800080))))
    (if (i32.or (i32.le_u (i32.sub (local.get $n) (i32.const 3)) (i32.const 1))
        (i32.or (i32.eq (local.get $n) (i32.const 6)) (i32.eq (local.get $n) (i32.const 8))))
      (then (return (i32.const 1) (call $hexPixel (global.get $cssHex) (local.get $n)))))
    (i32.const 0) (i32.const 0))

  ;; Distance syntax and units are shared by resident canvases and row
  ;; pipelines. The host converts just the numeric substring to f64.
  (global $edgeLength (export "edgeLength") (mut i32) (i32.const 0))
  (global $edgeFraction (mut i32) (i32.const 0))
  (func (export "edgeChar") (param $s i32) (param $c i32) (param $i i32) (param $n i32) (result i32)
    (local $last i32)
    (local.set $last (i32.eq (i32.add (local.get $i) (i32.const 1)) (local.get $n)))
    (if (i32.eqz (local.get $i)) (then
      (global.set $edgeLength (local.get $n))
      (global.set $edgeFraction (i32.eq (local.get $c) (i32.const 48)))))
    (if (i32.eq (local.get $i) (i32.const 1)) (then
      (global.set $edgeFraction (i32.and (global.get $edgeFraction) (i32.eq (local.get $c) (i32.const 46))))))
    (if (i32.and (local.get $last) (i32.eq (local.get $c) (i32.const 112))) (then
      (global.set $edgeLength (local.get $i))
      (return (select (i32.const 4) (i32.const -1)
        (i32.or (i32.eq (local.get $s) (i32.const 1)) (i32.eq (local.get $s) (i32.const 3)))))))
    (call $optionStep (local.get $s) (local.get $c) (i32.const 0)))

  (func (export "edgeValue") (param $v f64) (param $extent i32) (param $dpr f64)
    (param $fraction i32) (param $state i32) (result i32)
    (local $percent i32)
    (local.set $percent (i32.eq (local.get $state) (i32.const 4)))
    (if (i32.eqz (i32.or (local.get $percent) (i32.or (i32.eqz (local.get $state))
        (i32.and (i32.and (local.get $fraction) (global.get $edgeFraction)) (i32.eq (local.get $state) (i32.const 3))))))
      (then (return (i32.const -1))))
    (if (i32.eqz (i32.and (f64.ge (local.get $v) (f64.const 0))
        (f64.le (local.get $v) (select (f64.const 100) (f64.const 16384) (local.get $percent)))))
      (then (return (select (i32.const -2) (i32.const -1) (local.get $percent)))))
    (call $edgePixels (local.get $v) (local.get $extent) (local.get $dpr) (local.get $fraction) (local.get $percent)))

  (func (export "edgeBox") (param $w i32) (param $h i32) (param $x i32) (param $y i32)
    (param $right i32) (param $bottom i32) (param $width i32) (param $height i32)
    (param $border i32) (result i32 i32 i32 i32)
    (local.get $x) (local.get $y)
    (if (result i32 i32) (local.get $border)
      (then (i32.add (i32.add (local.get $w) (local.get $x)) (local.get $right))
        (i32.add (i32.add (local.get $h) (local.get $y)) (local.get $bottom)))
      (else (call $trimAxis (local.get $w) (local.get $x) (local.get $right) (local.get $width))
        (call $trimAxis (local.get $h) (local.get $y) (local.get $bottom) (local.get $height)))))

  (func (export "edgeDimension") (param $n f64) (param $dpr f64) (result i32)
    (call $maxU (i32.const 1) (call $edgeRound (f64.mul (local.get $n) (local.get $dpr)))))

  (func (export "anchor") (param $index i32) (result f64 f64)
    (select (f64.const 0) (select (f64.const 1) (f64.const 0.5) (i32.eq (local.get $index) (i32.const 2)))
      (i32.eq (local.get $index) (i32.const 1)))
    (select (f64.const 0) (select (f64.const 1) (f64.const 0.5) (i32.eq (local.get $index) (i32.const 4)))
      (i32.eq (local.get $index) (i32.const 3))))
