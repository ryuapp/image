  ;; TIFF IFD0 only. Never chase thumbnail, GPS or other directory links.
  (func $tiff16 (param $p i32) (param $le i32) (result i32)
    (if (result i32) (local.get $le)
      (then
        (call $requireSpan (local.get $p) (i32.const 2) (i32.shl (memory.size) (i32.const 16)))
        (i32.load16_u (local.get $p)))
      (else (call $read16be (local.get $p)))))
  (func $tiff32 (param $p i32) (param $le i32) (result i32)
    (if (result i32) (local.get $le)
      (then
        (call $requireSpan (local.get $p) (i32.const 4) (i32.shl (memory.size) (i32.const 16)))
        (i32.load (local.get $p)))
      (else (call $read32be (local.get $p)))))

  (func $exifOrientation (export "exifOrientation") (param $p i32) (param $n i32) (result i32)
    (local $end i32) (local $le i32) (local $offset i32) (local $count i32) (local $v i32)
    (if (i32.lt_u (local.get $n) (i32.const 10)) (then (return (i32.const 1))))
    (call $requireSpan (local.get $p) (local.get $n) (i32.shl (memory.size) (i32.const 16)))
    (if (i32.eq (i32.load (local.get $p)) (i32.const 0x66697845)) (then
      (if (i32.lt_u (local.get $n) (i32.const 16)) (then (return (i32.const 1))))
      (local.set $p (i32.add (local.get $p) (i32.const 6)))
      (local.set $n (i32.sub (local.get $n) (i32.const 6)))))
    (local.set $le (i32.eq (i32.load (local.get $p)) (i32.const 0x002a4949)))
    (if (i32.eqz (i32.or (local.get $le) (i32.eq (i32.load (local.get $p)) (i32.const 0x2a004d4d))))
      (then (return (i32.const 1))))
    (local.set $offset (call $tiff32 (i32.add (local.get $p) (i32.const 4)) (local.get $le)))
    (if (i32.or (i32.lt_u (local.get $offset) (i32.const 8))
      (i32.gt_u (local.get $offset) (i32.sub (local.get $n) (i32.const 2)))) (then (return (i32.const 1))))
    (local.set $end (i32.add (local.get $p) (local.get $n)))
    (local.set $p (i32.add (local.get $p) (local.get $offset)))
    (local.set $count (call $tiff16 (local.get $p) (local.get $le)))
    (local.set $p (i32.add (local.get $p) (i32.const 2)))
    (loop $entries
      (if (i32.or (i32.eqz (local.get $count)) (i32.gt_u (i32.add (local.get $p) (i32.const 12)) (local.get $end)))
        (then (return (i32.const 1))))
      (if (i32.and (i32.eq (call $tiff16 (local.get $p) (local.get $le)) (i32.const 274))
        (i32.and (i32.eq (call $tiff16 (i32.add (local.get $p) (i32.const 2)) (local.get $le)) (i32.const 3))
          (i32.eq (call $tiff32 (i32.add (local.get $p) (i32.const 4)) (local.get $le)) (i32.const 1)))) (then
        (local.set $v (call $tiff16 (i32.add (local.get $p) (i32.const 8)) (local.get $le)))
        (if (i32.lt_u (i32.sub (local.get $v) (i32.const 1)) (i32.const 8)) (then (return (local.get $v))))))
      (local.set $count (i32.sub (local.get $count) (i32.const 1)))
      (local.set $p (i32.add (local.get $p) (i32.const 12)))
      (br $entries))
    unreachable)

  (global $fileExif (mut i32) (i32.const 0))
  (func $fileOrient
    (local $dst i32) (local $bytes i32) (local $w i32)
    (if (i32.lt_u (global.get $fileExif) (i32.const 2)) (then return))
    (local.set $w (global.get $fileWidth))
    (local.set $bytes (i32.shl (i32.mul (local.get $w) (global.get $fileHeight)) (i32.const 2)))
    (local.set $dst (i32.add (global.get $input) (local.get $bytes)))
    (call $mmReserve (local.get $dst) (local.get $bytes))
    (call $orientExif (local.get $dst) (local.get $w) (global.get $fileHeight) (global.get $fileExif))
    (memory.copy (global.get $input) (local.get $dst) (local.get $bytes))
    (if (i32.ge_u (global.get $fileExif) (i32.const 5)) (then
      (global.set $fileWidth (global.get $fileHeight))
      (global.set $fileHeight (local.get $w)))))

  (func $exifAxes (param $orientation i32) (result i32 i32)
    (local $shift i32)
    ;; Two bits per orientation, least significant entry first.
    (local.set $shift (i32.shl (i32.sub (local.get $orientation) (i32.const 1)) (i32.const 1)))
    (i32.and (i32.shr_u (i32.const 0xd520) (local.get $shift)) (i32.const 3))
    (i32.and (i32.shr_u (i32.const 0x1284) (local.get $shift)) (i32.const 3)))

  (func $orientExif (param $dst i32) (param $w i32) (param $h i32) (param $orientation i32)
    (call $orient (local.get $dst) (local.get $w) (local.get $h) (call $exifAxes (local.get $orientation))))
