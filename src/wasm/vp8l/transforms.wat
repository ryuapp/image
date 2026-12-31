  ;; Pixels are packed as 0xAARRGGBB until all inverse transforms finish.
  (func $addARGB (param $a i32) (param $b i32) (result i32)
    (i32x4.extract_lane 0 (i8x16.add (i32x4.splat (local.get $a)) (i32x4.splat (local.get $b)))))

  (func $avgARGB (param $a i32) (param $b i32) (result i32)
    (i32.add (i32.and (local.get $a) (local.get $b))
      (i32.shr_u (i32.and (i32.xor (local.get $a) (local.get $b)) (i32.const 0xfefefefe)) (i32.const 1))))

  (func $sadARGB (param $a i32) (param $b i32) (result i32)
    (local $x v128) (local $y v128)
    (local.set $x (i32x4.splat (local.get $a)))
    (local.set $y (i32x4.splat (local.get $b)))
    (i32x4.extract_lane 0 (i32x4.extadd_pairwise_i16x8_u (i16x8.extadd_pairwise_i8x16_u
      (i8x16.sub (i8x16.max_u (local.get $x) (local.get $y)) (i8x16.min_u (local.get $x) (local.get $y)))))))

  (func $predictARGB (param $mode i32) (param $l i32) (param $t i32) (param $c i32) (param $r i32) (result i32)
    (local $mid v128) (local $diff v128)
    (if (i32.eqz (local.get $mode)) (then (return (i32.const 0xff000000))))
    (if (i32.eq (local.get $mode) (i32.const 1)) (then (return (local.get $l))))
    (if (i32.eq (local.get $mode) (i32.const 2)) (then (return (local.get $t))))
    (if (i32.eq (local.get $mode) (i32.const 3)) (then (return (local.get $r))))
    (if (i32.eq (local.get $mode) (i32.const 4)) (then (return (local.get $c))))
    (if (i32.eq (local.get $mode) (i32.const 5))
      (then (return (call $avgARGB (call $avgARGB (local.get $l) (local.get $r)) (local.get $t)))))
    (if (i32.eq (local.get $mode) (i32.const 6)) (then (return (call $avgARGB (local.get $l) (local.get $c)))))
    (if (i32.eq (local.get $mode) (i32.const 7)) (then (return (call $avgARGB (local.get $l) (local.get $t)))))
    (if (i32.eq (local.get $mode) (i32.const 8)) (then (return (call $avgARGB (local.get $c) (local.get $t)))))
    (if (i32.eq (local.get $mode) (i32.const 9)) (then (return (call $avgARGB (local.get $t) (local.get $r)))))
    (if (i32.eq (local.get $mode) (i32.const 10)) (then (return (call $avgARGB
      (call $avgARGB (local.get $l) (local.get $c)) (call $avgARGB (local.get $t) (local.get $r))))))
    (if (i32.eq (local.get $mode) (i32.const 11)) (then
      (return (select (local.get $l) (local.get $t)
        (i32.lt_u (call $sadARGB (local.get $t) (local.get $c)) (call $sadARGB (local.get $l) (local.get $c)))))))
    (if (i32.eq (local.get $mode) (i32.const 12)) (then
      (return (i32x4.extract_lane 0 (call $gradient
        (i32x4.splat (local.get $l)) (i32x4.splat (local.get $t)) (i32x4.splat (local.get $c)))))))
    (if (i32.ne (local.get $mode) (i32.const 13)) (then unreachable))
    (local.set $mid (i16x8.extend_low_i8x16_u (i32x4.splat (call $avgARGB (local.get $l) (local.get $t)))))
    (local.set $diff (i16x8.sub (local.get $mid) (i16x8.extend_low_i8x16_u (i32x4.splat (local.get $c)))))
    ;; Signed division by two rounds toward zero.
    (local.set $diff (i16x8.add (local.get $diff) (i16x8.shr_u (local.get $diff) (i32.const 15))))
    (local.set $mid (i16x8.add (local.get $mid) (i16x8.shr_s (local.get $diff) (i32.const 1))))
    (i32x4.extract_lane 0 (i8x16.narrow_i16x8_u (local.get $mid) (local.get $mid))))

  (func $colorDelta (param $coefficient i32) (param $channel i32) (result i32)
    (i32.shr_s (i32.mul (i32.extend8_s (local.get $coefficient)) (i32.extend8_s (local.get $channel))) (i32.const 5)))

  ;; Keep the left neighbour in a register. On the first row the left
  ;; edge starts at opaque black. Other rows start with the pixel above.
  (func $inverseChannels (param $pixels i32) (param $w i32) (param $type i32) (param $map i32) (param $y i32)
    (local $x i32) (local $top i32) (local $base i32) (local $tile i32)
    (local $g i32) (local $r i32) (local $b i32) (local $p i32) (local $bytes i32)
    (local $prev i32) (local $u i32) (local $corner i32)
    (local.set $bytes (call $lzRowBytes (local.get $w)))
    (call $webpSpan (local.get $pixels) (local.get $bytes))
    (if (i32.eqz (local.get $type)) (then
      (local.set $prev (i32.sub (local.get $pixels) (local.get $bytes)))
      ;; The rightmost upper-right neighbour wraps to the first pixel
      ;; in the current row, one word beyond the predictor row.
      (call $webpSpan (local.get $prev) (i32.add (local.get $bytes) (i32.const 4)))
      (local.set $base (i32.const 0xff000000))
      (loop $predict
        (if (i32.ge_u (local.get $x) (local.get $w)) (then
          (memory.copy (local.get $prev) (local.get $pixels) (local.get $bytes))
          (return)))
        (local.set $p (call $addr (local.get $pixels) (local.get $x)))
        (if (local.get $y) (then
          (local.set $top (call $addr (local.get $prev) (local.get $x)))
          (local.set $u (i32.load (local.get $top)))
          (local.set $base (if (result i32) (local.get $x)
            (then (call $predictARGB
              (i32.and (i32.shr_u (call $tile (local.get $map) (local.get $x) (local.get $y)) (i32.const 8)) (i32.const 255))
              (local.get $base) (local.get $u) (local.get $corner) (i32.load offset=4 (local.get $top))))
            (else (local.get $u))))
          (local.set $corner (local.get $u))))
        (local.set $base (call $addARGB (i32.load (local.get $p)) (local.get $base)))
        (i32.store (local.get $p) (local.get $base))
        (local.set $x (i32.add (local.get $x) (i32.const 1)))
        (br $predict))))
    (loop $color
      (if (i32.ge_u (local.get $x) (local.get $w)) (then return))
      (local.set $p (call $addr (local.get $pixels) (local.get $x)))
      (local.set $g (i32.load8_u offset=1 (local.get $p)))
      (local.set $r (i32.load8_u offset=2 (local.get $p)))
      (local.set $b (i32.load8_u (local.get $p)))
      (if (i32.eq (local.get $type) (i32.const 2))
        (then
          (local.set $r (i32.add (local.get $r) (local.get $g)))
          (local.set $b (i32.add (local.get $b) (local.get $g))))
        (else
          (local.set $tile (call $tile (local.get $map) (local.get $x) (local.get $y)))
          (local.set $r (i32.add (local.get $r) (call $colorDelta (local.get $tile) (local.get $g))))
          (local.set $b (i32.add (local.get $b) (i32.add
            (call $colorDelta (i32.shr_u (local.get $tile) (i32.const 8)) (local.get $g))
            (call $colorDelta (i32.shr_u (local.get $tile) (i32.const 16)) (local.get $r)))))))
      (i32.store8 offset=2 (local.get $p) (local.get $r))
      (i32.store8 (local.get $p) (local.get $b))
      (local.set $x (i32.add (local.get $x) (i32.const 1)))
      (br $color)))
