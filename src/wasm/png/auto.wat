  ;; Choose the narrowest lossless representation. Indexing overwrites
  ;; the red lane, so restore it from the palette on an aborted probe.
  (global $pngPlte (mut i32) (i32.const 0))
  (global $pngTrns (mut i32) (i32.const 0))
  (func $paletteDepth (param $count i32) (result i32)
    (select (i32.const 1) (select (i32.const 2) (select (i32.const 4) (i32.const 8)
      (i32.le_u (local.get $count) (i32.const 16))) (i32.le_u (local.get $count) (i32.const 4)))
      (i32.le_u (local.get $count) (i32.const 2))))

  (func $splitPalette (param $count i32)
    (local $i i32) (local $rgba i32) (local $alpha i32)
    (if (i32.gt_u (local.get $count) (i32.const 256)) (then unreachable))
    (global.set $pngPlte (i32.mul (local.get $count) (i32.const 3)))
    (global.set $pngTrns (i32.const 0))
    (loop $entry
      (if (i32.ge_u (local.get $i) (local.get $count)) (then return))
      (local.set $rgba (i32.load (call $addr (global.get $pngPackedColors) (local.get $i))))
      (call $png.pngTriplets.i32.store (i32.mul (local.get $i) (i32.const 3)) (local.get $rgba))
      (local.set $alpha (i32.shr_u (local.get $rgba) (i32.const 24)))
      (call $png.pngOpacity.i32.store8 (local.get $i) (local.get $alpha))
      (local.set $i (i32.add (local.get $i) (i32.const 1)))
      (if (i32.ne (local.get $alpha) (i32.const 255)) (then (global.set $pngTrns (local.get $i))))
      (br $entry)))

  (func $pngAuto (param $w i32) (param $h i32) (result i32)
    (local $n i32) (local $bytes i32) (local $count i32) (local $p i32)
    (local.set $bytes (i32.shl (i32.mul (local.get $w) (local.get $h)) (i32.const 2)))
    (local.set $n (call $pngChannels (global.get $input) (local.get $bytes)))
    (global.set $pngType (i32.and (i32.const 15) (i32.shr_u (i32.const 0x62400) (i32.shl (local.get $n) (i32.const 2)))))
    (global.set $pngDepth (i32.const 8))
    (global.set $pngPlte (i32.const 0))
    (global.set $pngTrns (i32.const 0))
    (if (i32.eq (local.get $n) (i32.const 1))
      (then (global.set $pngDepth (call $pngGrayDepth (global.get $input) (local.get $bytes)))))
    (if (i32.and (i32.ge_u (local.get $n) (i32.const 3)) (i32.ge_u (local.get $bytes) (i32.const 256))) (then
      (local.set $count (call $pngPalette (global.get $input) (local.get $bytes)
        (select (i32.const 256) (i32.shr_u (local.get $bytes) (i32.const 5)) (i32.ge_u (local.get $bytes) (i32.const 8192)))))
      (if (i32.lt_s (local.get $count) (i32.const 0))
        (then
          (local.set $count (i32.sub (i32.const 0) (local.get $count)))
          (if (i32.gt_u (local.get $count) (local.get $bytes)) (then unreachable))
          (block $done (loop $restore
            (br_if $done (i32.ge_u (local.get $p) (local.get $count)))
            (i32.store8 (i32.add (global.get $input) (local.get $p))
              (i32.load8_u (call $addr (global.get $pngPackedColors) (i32.load8_u (i32.add (global.get $input) (local.get $p))))))
            (local.set $p (i32.add (local.get $p) (i32.const 4)))
            (br $restore))))
        (else
          (call $splitPalette (local.get $count))
          (global.set $pngDepth (call $paletteDepth (local.get $count)))
          (global.set $pngType (i32.const 3))
          (local.set $n (i32.const 1))))))
    (if (i32.ne (local.get $n) (i32.const 4)) (then
      (call $pngPack (local.get $w) (local.get $h) (local.get $n) (global.get $pngDepth) (i32.eqz (global.get $pngType)))))
    (i32.mul (local.get $n) (global.get $pngDepth)))

  (func $pngChunk (param $p i32) (param $tag i32) (param $src i32) (param $n i32) (result i32)
    (if (i32.eqz (local.get $n)) (then (return (local.get $p))))
    (i32.store (local.get $p) (call $network32 (local.get $n)))
    (i32.store offset=4 (local.get $p) (local.get $tag))
    (memory.copy (i32.add (local.get $p) (i32.const 8)) (local.get $src) (local.get $n))
    (i32.store offset=8 (i32.add (local.get $p) (local.get $n)) (call $network32 (call $fileCrc
      (i32.add (local.get $p) (i32.const 4)) (i32.add (local.get $n) (i32.const 4)))))
    (i32.add (i32.add (local.get $p) (local.get $n)) (i32.const 12)))
