  (func $pngSpan (param $p i32) (param $n i32)
    (call $requireSpan (local.get $p) (local.get $n) (i32.shl (memory.size) (i32.const 16))))

  ;; Determine if either chroma or alpha can be omitted without loss.
  (func $pngChannels (export "pngChannels") (param $p i32) (param $bytes i32) (result i32)
    (local $v v128) (local $colors v128) (local $opacity v128)
    (local $i i32) (local $rgba i32) (local $diff i32) (local $alpha i32)
    (if (i32.and (local.get $bytes) (i32.const 3)) (then unreachable))
    (call $requireSpan (local.get $p) (local.get $bytes) (i32.shl (memory.size) (i32.const 16)))
    ;; OR the adjacent channel differences and AND the alpha bytes.
    (local.set $opacity (i32x4.splat (i32.const -1)))
    (block $tail (loop $group
      (br_if $tail (i32.gt_u (i32.add (local.get $i) (i32.const 16)) (local.get $bytes)))
      (local.set $v (v128.load (i32.add (local.get $p) (local.get $i))))
      (local.set $colors (v128.or (local.get $colors)
        (v128.xor (local.get $v) (i32x4.shr_u (local.get $v) (i32.const 8)))))
      (local.set $opacity (v128.and (local.get $opacity) (local.get $v)))
      (local.set $i (i32.add (local.get $i) (i32.const 16)))
      (br $group)))
    (local.set $diff (v128.any_true (v128.and (local.get $colors) (i32x4.splat (i32.const 65535)))))
    (local.set $alpha (i32.eqz (i32x4.all_true (i32x4.eq (i32x4.shr_u (local.get $opacity) (i32.const 24))
      (i32x4.splat (i32.const 255))))))
    (block $done (loop $scan
      (br_if $done (i32.gt_u (i32.add (local.get $i) (i32.const 4)) (local.get $bytes)))
      (local.set $rgba (i32.load (i32.add (local.get $p) (local.get $i))))
      (local.set $diff (i32.or (local.get $diff) (i32.and (i32.const 65535)
        (i32.xor (local.get $rgba) (i32.shr_u (local.get $rgba) (i32.const 8))))))
      (local.set $alpha (i32.or (local.get $alpha) (i32.lt_u (local.get $rgba) (i32.const 0xff000000))))
      (local.set $i (i32.add (local.get $i) (i32.const 4)))
      (br $scan)))
    (i32.add (select (i32.const 3) (i32.const 1) (local.get $diff)) (local.get $alpha)))

  ;; A u16 entry holds an occupied bit and a byte-sized palette index.
  ;; All 256 colors have distinct entries, including index zero. At 24576 keep
  ;; packed colors in first-use order. Replace the red lane with its index
  ;; in our private copy. A negative result tells the caller how many bytes to restore.
  (func $pngPalette (export "pngPalette") (param $base i32) (param $bytes i32) (param $limit i32)
     (result i32)
    (local $p i32) (local $pixel i32) (local $slot i32) (local $i i32)
    (local $count i32)  (local $tries i32)
    (local $at i32)
    (if (i32.or (i32.gt_u (local.get $limit) (i32.const 256)) (i32.and (local.get $bytes) (i32.const 3))) (then unreachable))
    (call $pngSpan (local.get $base) (local.get $bytes))
    (memory.fill (global.get $pngColorSlots) (i32.const 0) (i32.const 8192))
    (loop $scan
      (if (i32.ge_u (local.get $at) (local.get $bytes)) (then (return (local.get $count))))
      (local.set $p (i32.add (local.get $base) (local.get $at)))
      (local.set $pixel (i32.load (local.get $p)))
      (local.set $slot (i32.shr_u (i32.mul (local.get $pixel) (i32.const 0x9e3779b1)) (i32.const 20)))
      (local.set $tries (i32.const 8))
      (block $found
        (loop $probe
          (local.set $i (call $png.pngColorSlots.i32.load16_u (i32.shl (local.get $slot) (i32.const 1))))
          (if (i32.eqz (local.get $i)) (then
            (if (i32.ge_u (local.get $count) (local.get $limit)) (then
              (return (i32.sub (i32.const 0) (local.get $at)))))
            (local.set $i (local.get $count))
            (local.set $count (i32.add (local.get $count) (i32.const 1)))
            (call $png.pngColorSlots.i32.store16 (i32.shl (local.get $slot) (i32.const 1)) (i32.or (local.get $i) (i32.const 256)))
            (call $png.pngPackedColors.i32.store (i32.shl (local.get $i) (i32.const 2)) (local.get $pixel))
            (br $found)))
          (local.set $i (i32.and (local.get $i) (i32.const 255)))
          (br_if $found (i32.eq (local.get $pixel) (call $png.pngPackedColors.i32.load (i32.shl (local.get $i) (i32.const 2)))))
          (local.set $slot (i32.and (i32.add (local.get $slot) (i32.const 1)) (i32.const 4095)))
          (br_if $probe (local.tee $tries (i32.sub (local.get $tries) (i32.const 1))))
          (return (i32.sub (i32.const 0) (local.get $at)))))
      (i32.store8 (local.get $p) (local.get $i))
      (local.set $at (i32.add (local.get $at) (i32.const 4)))
      (br $scan))
    unreachable)

  ;; A gray byte can be represented at depth d if it repeats its top
  ;; d bits. Test all four red lanes and ignore the opaque alpha lanes.
  (func $pngGrayDepth (export "pngGrayDepth") (param $p i32) (param $bytes i32) (result i32)
    (local $v v128) (local $two v128) (local $one v128)
    (local $at i32) (local $size i32)
    (local.set $size (call $mmAlign (local.get $bytes)))
    (call $pngSpan (local.get $p) (local.get $size))
    (block $done (loop $check
      (br_if $done (i32.gt_u (i32.add (local.get $at) (i32.const 16)) (local.get $size)))
      ;; Mask the final partial vector. prepare() reserves padding after RGBA.
      (local.set $v (v128.and (v128.load (i32.add (local.get $p) (local.get $at)))
        (i32x4.lt_u (v128.const i32x4 0 4 8 12) (i32x4.splat (i32.sub (local.get $bytes) (local.get $at))))))
      (if (v128.any_true (v128.and (i32x4.splat (i32.const 15))
        (v128.xor (local.get $v) (i32x4.shr_u (local.get $v) (i32.const 4))))) (then (return (i32.const 8))))
      (local.set $two (v128.or (local.get $two)
        (v128.xor (local.get $v) (i32x4.shr_u (local.get $v) (i32.const 2)))))
      (local.set $one (v128.or (local.get $one)
        (v128.xor (local.get $v) (i32x4.shr_u (local.get $v) (i32.const 1)))))
      (local.set $at (i32.add (local.get $at) (i32.const 16)))
      (br $check)))
    (if (v128.any_true (v128.and (local.get $two) (i32x4.splat (i32.const 3)))) (then (return (i32.const 4))))
    (select (i32.const 2) (i32.const 1) (v128.any_true (v128.and (local.get $one) (i32x4.splat (i32.const 1))))))

  ;; Source and destination share one checked RGBA span. Each store
  ;; fits in the source group just read, even with overlapping cursors.
  (func $pngCompact (param $p i32) (param $bytes i32) (param $n i32)
    (local $dst i32) (local $end i32) (local $next i32) (local $v i32)
    (local $mask v128) (local $step i32)
    (local.set $end (call $mmExtend (local.get $p) (local.get $bytes)))
    (local.set $dst (local.get $p))
    (local.set $mask (select
      (v128.const i8x16 0 3 4 7 8 11 12 15 0 0 0 0 0 0 0 0)
      (v128.const i8x16 0 1 2 4 5 6 8 9 10 12 13 14 0 0 0 0)
      (i32.eq (local.get $n) (i32.const 2))))
    (local.set $step (i32.shl (local.get $n) (i32.const 2)))
    (block $tail (loop $four
      (br_if $tail (i32.gt_u (local.tee $next (i32.add (local.get $p) (i32.const 16))) (local.get $end)))
      (v128.store (local.get $dst) (i8x16.swizzle (v128.load (local.get $p)) (local.get $mask)))
      (local.set $p (local.get $next))
      (local.set $dst (i32.add (local.get $dst) (local.get $step)))
      (br $four)))
    (loop $remaining
      (if (i32.gt_u (local.tee $next (i32.add (local.get $p) (i32.const 4))) (local.get $end)) (then return))
      (local.set $v (i32.load (local.get $p)))
      (i32.store (local.get $dst) (local.get $v))
      (if (i32.eq (local.get $n) (i32.const 2)) (then
        (i32.store8 offset=1 (local.get $dst) (i32.shr_u (local.get $v) (i32.const 24)))))
      (local.set $p (local.get $next))
      (local.set $dst (i32.add (local.get $dst) (local.get $n)))
      (br $remaining)))

  (func $pngPackBits (param $p i32) (param $bytes i32) (param $stride i32) (param $depth i32) (param $gray i32)
    (local $samples v128) (local $shift i32) (local $end i32) (local $rowEnd i32) (local $next i32)
    (local $dst i32) (local $v i32) (local $bits i32) (local $acc i32)
    (local.set $end (call $mmExtend (local.get $p) (local.get $bytes)))
    (local.set $dst (local.get $p))
    ;; In gray pixels the sample occupies the high bits. Palette
    ;; indices are already right aligned. Process eight samples per group.
    (local.set $shift (select (i32.sub (i32.const 8) (local.get $depth)) (i32.const 0) (local.get $gray)))
    (if (i32.gt_u (i32.sub (local.get $depth) (i32.const 1)) (i32.const 7)) (then unreachable))
    ;; A partial byte is flushed at each row boundary.
    (loop $rows
      (local.set $rowEnd (i32.add (local.get $p) (local.get $stride)))
      (if (i32.gt_u (local.get $rowEnd) (local.get $end)) (then unreachable))
      (block $tail (loop $eight
        (br_if $tail (i32.gt_u (local.tee $next (i32.add (local.get $p) (i32.const 32))) (local.get $rowEnd)))
        (local.set $samples (i16x8.shr_u (i8x16.shuffle 0 4 8 12 16 20 24 28 0 0 0 0 0 0 0 0
          (v128.load (local.get $p)) (v128.load offset=16 (local.get $p))) (local.get $shift)))
        (if (i32.eq (local.get $depth) (i32.const 8))
          (then (v128.store64_lane 0 (local.get $dst) (local.get $samples)))
          (else (if (i32.eq (local.get $depth) (i32.const 1))
            (then (i32.store8 (local.get $dst) (i8x16.bitmask (i16x8.shl
              (i8x16.shuffle 7 6 5 4 3 2 1 0 0 0 0 0 0 0 0 0 (local.get $samples) (local.get $samples)) (i32.const 7)))))
            (else
              (local.set $samples (v128.and (local.get $samples) (i8x16.splat
                (i32.sub (i32.shl (i32.const 1) (local.get $depth)) (i32.const 1)))))
              (local.set $samples (v128.or (i16x8.shl (local.get $samples) (local.get $depth))
                (i16x8.shr_u (local.get $samples) (i32.const 8))))
              (if (i32.eq (local.get $depth) (i32.const 4))
                (then (v128.store32_lane 0 (local.get $dst)
                  (i8x16.shuffle 0 2 4 6 0 0 0 0 0 0 0 0 0 0 0 0 (local.get $samples) (local.get $samples))))
                (else
                  (local.set $samples (v128.and (local.get $samples) (i16x8.splat (i32.const 15))))
                  (local.set $samples (v128.or (i32x4.shl (local.get $samples) (i32.const 4))
                    (i32x4.shr_u (local.get $samples) (i32.const 16))))
                  (v128.store16_lane 0 (local.get $dst)
                    (i8x16.shuffle 0 4 0 0 0 0 0 0 0 0 0 0 0 0 0 0 (local.get $samples) (local.get $samples)))))))))
        (local.set $p (local.get $next))
        (local.set $dst (i32.add (local.get $dst) (local.get $depth)))
        (br $eight)))
      (block $done (loop $pixels
        (br_if $done (i32.gt_u (local.tee $next (i32.add (local.get $p) (i32.const 4))) (local.get $rowEnd)))
        (local.set $v (i32.load8_u (local.get $p)))
        (local.set $p (local.get $next))
        (if (local.get $gray) (then (local.set $v (i32.shr_u (local.get $v) (i32.sub (i32.const 8) (local.get $depth))))))
        (local.set $bits (i32.add (local.get $bits) (local.get $depth)))
        (local.set $acc (i32.or (local.get $acc) (i32.shl (local.get $v) (i32.sub (i32.const 8) (local.get $bits)))))
        (if (i32.or (i32.eq (local.get $bits) (i32.const 8)) (i32.eq (local.get $p) (local.get $rowEnd))) (then
          (i32.store8 (local.get $dst) (local.get $acc))
          (local.set $acc (i32.const 0)) (local.set $bits (i32.const 0))
          (local.set $dst (i32.add (local.get $dst) (i32.const 1)))))
        (br_if $pixels (i32.lt_u (local.get $p) (local.get $rowEnd)))))
      (br_if $rows (i32.lt_u (local.get $p) (local.get $end)))))

  ;; Compact a private RGBA canvas in place. Check the whole canvas
  ;; before taking ownership so neither packer can grow a short input.
  (func $pngPack (export "pngPack") (param $w i32) (param $h i32) (param $n i32) (param $depth i32) (param $gray i32)
    (local $p i32) (local $cap i32) (local $count i64) (local $bytes i32)
    (if (i32.or (i32.eqz (local.get $w)) (i32.eqz (local.get $h))) (then return))
    (local.set $p (global.get $input))
    (local.set $cap (i32.shl (memory.size) (i32.const 16)))
    (if (i32.gt_u (local.get $p) (local.get $cap)) (then unreachable))
    (local.set $count (i64.mul (i64.extend_i32_u (local.get $w)) (i64.extend_i32_u (local.get $h))))
    (if (i64.gt_u (local.get $count)
          (i64.extend_i32_u (i32.shr_u (i32.sub (local.get $cap) (local.get $p)) (i32.const 2)))) (then unreachable))
    (local.set $bytes (i32.shl (i32.wrap_i64 (local.get $count)) (i32.const 2)))
    (if (i32.eq (local.get $n) (i32.const 1))
      (then (call $pngPackBits (local.get $p) (local.get $bytes) (i32.shl (local.get $w) (i32.const 2))
        (local.get $depth) (local.get $gray)))
      (else
        (if (i32.gt_u (i32.sub (local.get $n) (i32.const 2)) (i32.const 1)) (then unreachable))
        (call $pngCompact (local.get $p) (local.get $bytes) (local.get $n)))))
