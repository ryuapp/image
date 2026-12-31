  ;; Plane codes represent (y << 4) | (8 - x). Other distances are linear.
  (data $distances
    "\18\07\17\19\28\06\27\29\16\1a\26\2a\38\05\37\39\15\1b\36\3a\25\2b\48\04\47\49\14\1c\35\3b"
    "\46\4a\24\2c\58\45\4b\34\3c\03\57\59\13\1d\56\5a\23\2d\44\4c\55\5b\33\3d\68\02\67\69\12\1e"
    "\66\6a\22\2e\54\5c\43\4d\65\6b\32\3e\78\01\77\79\53\5d\11\1f\64\6c\42\4e\76\7a\21\2f\75\7b"
    "\31\3f\63\6d\52\5e\00\74\7c\41\4f\10\20\62\6e\30\73\7d\51\5f\40\72\7e\61\6f\50\71\7f\60\70")

  ;; The prefix represents a zero-based index. Only the final match
  ;; length and linear distance need conversion back to a pixel count.
  (func $readPrefix (param $code i32) (result i32)
    (local $n i32)
    (if (i32.lt_u (local.get $code) (i32.const 4)) (then (return (local.get $code))))
    (local.set $n (i32.sub (i32.shr_u (local.get $code) (i32.const 1)) (i32.const 1)))
    (i32.add (i32.shl (i32.or (i32.const 2) (i32.and (local.get $code) (i32.const 1))) (local.get $n))
      (call $read (local.get $n))))

  (func $readDistance (param $tree i32) (param $width i32) (result i32)
    (local $code i32) (local $offset i32) (local $distance i32)
    (local.set $code (call $readPrefix (call $symbol (local.get $tree))))
    (if (i32.ge_u (local.get $code) (i32.const 120))
      (then (return (i32.sub (local.get $code) (i32.const 119)))))
    (local.set $offset (call $webp.lzDistanceMap.i32.load8_u (local.get $code)))
    (local.set $distance (i32.sub
      (i32.add (i32.mul (i32.shr_u (local.get $offset) (i32.const 4)) (local.get $width)) (i32.const 8))
      (i32.and (local.get $offset) (i32.const 15))))
    (select (local.get $distance) (i32.const 1) (i32.gt_s (local.get $distance) (i32.const 0))))

  (func $ceilShift (param $n i32) (param $bits i32) (result i32)
    (i32.add (i32.const 1) (i32.shr_u (i32.sub (local.get $n) (i32.const 1)) (local.get $bits))))

  ;; A map descriptor holds tile shift, tiles per row and a pixel pointer.
  ;; Subimages never contain another entropy map or their own transforms.
  (func $readMap (param $map i32) (param $w i32) (param $h i32)
    (local $shift i32) (local $stride i32)
    (local.set $shift (i32.add (call $read (i32.const 3)) (i32.const 2)))
    (local.set $stride (call $ceilShift (local.get $w) (local.get $shift)))
    (i32.store (local.get $map) (local.get $shift))
    (i32.store offset=4 (local.get $map) (local.get $stride))
    (i32.store offset=8 (local.get $map)
      (call $readImage (local.get $stride) (call $ceilShift (local.get $h) (local.get $shift)) (i32.const 0))))

  (func $tile (param $map i32) (param $x i32) (param $y i32) (result i32)
    (local $shift i32) (local $p i32)
    (local.set $shift (i32.load (local.get $map)))
    (local.set $p (call $addr (i32.load offset=8 (local.get $map))
      (i32.add (i32.shr_u (local.get $x) (local.get $shift))
        (i32.mul (i32.shr_u (local.get $y) (local.get $shift)) (i32.load offset=4 (local.get $map))))))
    (call $webpSpan (local.get $p) (i32.const 4))
    (i32.load (local.get $p)))

  (func $readGroups (param $p i32) (param $count i32) (param $cacheSize i32)
    (loop $trees
      (i32.store (local.get $p) (call $readTree (i32.add (i32.const 280) (local.get $cacheSize))))
      (i32.store offset=4 (local.get $p) (call $readTree (i32.const 256)))
      (i32.store offset=8 (local.get $p) (call $readTree (i32.const 256)))
      (i32.store offset=12 (local.get $p) (call $readTree (i32.const 256)))
      (i32.store offset=16 (local.get $p) (call $readTree (i32.const 40)))
      (local.set $p (i32.add (local.get $p) (i32.const 20)))
      (br_if $trees (local.tee $count (i32.sub (local.get $count) (i32.const 1))))))

  (func $readImage (param $w i32) (param $h i32) (param $fullWidth i32) (result i32)
    (local $pixels i32) (local $mark i32) (local $p i32) (local $rows i32)
    (local $cache i32) (local $cacheSize i32) (local $shift i32)
    (local $groups i32) (local $groupEnd i32) (local $count i32) (local $index i32)
    ;; Large main images retain 4 MiB of LZ history, 1 MiB of new symbols,
    ;; one maximum-width row and a match crossing its end (4096 pixels).
    (local.set $rows (i32.ne (local.get $fullWidth) (i32.const 0)))
    ;; A smaller streamed image needs no sliding, only its packed symbols.
    (local.set $p (i32.shl (i32.mul (local.get $w) (local.get $h)) (i32.const 2)))
    (local.set $pixels (call $alloc (select (i32.const 5324800) (local.get $p)
      (i32.and (local.get $rows) (i32.gt_u (local.get $p) (i32.const 5242880))))))
    (local.set $mark (global.get $arena))
    (if (call $read (i32.const 1)) (then
      (local.set $shift (call $read (i32.const 4)))
      (if (i32.gt_u (i32.sub (local.get $shift) (i32.const 1)) (i32.const 10)) (then unreachable))
      (local.set $cacheSize (i32.shl (i32.const 1) (local.get $shift)))
      (local.set $shift (i32.sub (i32.const 32) (local.get $shift)))
      (local.set $cache (call $alloc (i32.shl (local.get $cacheSize) (i32.const 2))))
      (memory.fill (local.get $cache) (i32.const 0) (i32.shl (local.get $cacheSize) (i32.const 2)))))
    (local.set $count (i32.const 1))
    (if (local.get $fullWidth) (then
      (if (call $read (i32.const 1)) (then
        (call $readMap (global.get $lzEntropyMap) (local.get $w) (local.get $h))
        (local.set $p (i32.load (global.get $lzEntropyPixels)))
        (call $webpSpan (local.get $p) (i32.sub (global.get $arena) (local.get $p)))
        (loop $maxGroup
          (if (i32.gt_u (i32.add (local.get $p) (i32.const 4)) (global.get $arena)) (then unreachable))
          (local.set $index (i32.load16_u offset=1 (local.get $p)))
          (if (i32.ge_u (local.get $index) (local.get $count))
            (then (local.set $count (i32.add (local.get $index) (i32.const 1)))))
          (br_if $maxGroup (i32.lt_u (local.tee $p (i32.add (local.get $p) (i32.const 4))) (global.get $arena))))))))
    ;; Keep the table boundary separate from the trees allocated after it.
    (local.set $groups (call $alloc (i32.mul (local.get $count) (i32.const 20))))
    (local.set $groupEnd (global.get $arena))
    (call $readGroups (local.get $groups) (local.get $count) (local.get $cacheSize))
    (if (local.get $rows) (then
      (global.set $lzWindow (local.get $pixels))
      (global.set $lzPos (local.get $pixels))
      (global.set $lzLimit (local.get $mark))
      (global.set $lzNext (global.get $lzPos))
      (global.set $lzWidth (local.get $w))
      (global.set $lzHeight (local.get $h))
      (global.set $lzY (i32.const 0))
      (global.set $lzCache (local.get $cache))
      (global.set $lzSize (local.get $cacheSize))
      (global.set $lzShift (local.get $shift))
      (global.set $lzGroups (local.get $groups))
      (global.set $lzGroupEnd (local.get $groupEnd))
      ;; One predictor row followed by the mutable output row and SIMD padding.
      (global.set $lzRow (call $addr
        (call $alloc (i32.add (i32.shl (local.get $fullWidth) (i32.const 3)) (i32.const 16)))
        (local.get $fullWidth)))
      (return (global.get $lzRow))))
    (drop (call $readPixels (local.get $pixels) (local.get $pixels) (local.get $mark) (local.get $mark)
      (local.get $w) (local.get $cache) (local.get $cacheSize) (local.get $shift)
      (local.get $groups) (local.get $groupEnd)))
    ;; Release this image's cache, entropy map and Huffman tables together.
    (call $arenaRewind (local.get $mark))
    (local.get $pixels))


  ;; A match may extend beyond stop, but never beyond the entire image.
  (func $readPixels (param $pixels i32) (param $p i32) (param $end i32) (param $stop i32)
    (param $w i32) (param $cache i32) (param $cacheSize i32) (param $shift i32)
    (param $groups i32) (param $groupEnd i32) (result i32)
    (local $until i32) (local $mask i32) (local $last i32) (local $rowLast i32)
    (local $offset i32) (local $hash i32) (local $group i32) (local $index i32)
    (local $green i32) (local $pixel i32) (local $length i32) (local $distance i32) (local $from i32)
    (if (i32.or (i32.gt_u (local.get $stop) (local.get $end))
                (i32.lt_u (local.get $stop) (i32.const 4))) (then unreachable))
    (if (i32.gt_u (local.get $cacheSize) (i32.const 2048)) (then unreachable))
    (call $webpSpan (local.get $cache) (i32.shl (local.get $cacheSize) (i32.const 2)))
    (if (i32.lt_u (local.get $groupEnd) (i32.const 20)) (then unreachable))
    (local.set $last (i32.sub (local.get $groupEnd) (i32.const 20)))
    (local.set $rowLast (i32.sub (local.get $stop) (i32.const 4)))
    (block $done (loop $tiles
      (br_if $done (i32.gt_u (local.get $p) (local.get $rowLast)))
      (local.set $group (local.get $groups))
      ;; Inclusive bound for the last complete pixel of the current tile.
      (local.set $until (local.get $rowLast))
      (if (i32.ne (local.get $groups) (local.get $last)) (then
        ;; Select the entropy tree once for this run. Matches can skip
        ;; entire tiles or rows, so recover x from the actual cursor.
        (local.set $index (i32.sub (local.get $w)
          (i32.shr_u (i32.sub (local.get $stop) (local.get $p)) (i32.const 2))))
        (local.set $mask (i32.sub (i32.shl (i32.const 1) (i32.load (global.get $lzEntropyMap))) (i32.const 1)))
        (local.set $until (call $addr (local.get $p)
          (i32.sub (local.get $mask) (i32.and (local.get $index) (local.get $mask)))))
        (local.set $index (i32.and (i32.shr_u (call $tile (global.get $lzEntropyMap)
          (local.get $index) (global.get $lzY)) (i32.const 8)) (i32.const 65535)))
        (local.set $group (i32.add (local.get $groups) (i32.mul (local.get $index) (i32.const 20))))))
      (local.set $until (call $minU (local.get $until) (local.get $rowLast)))
      (if (i32.gt_u (local.get $group) (local.get $last)) (then unreachable))
      (block $nextTile (loop $pixelsLoop
        (br_if $nextTile (i32.gt_u (local.get $p) (local.get $until)))
        (local.set $length (i32.const 4))
        (local.set $green (call $symbol (i32.load (local.get $group))))
        (block $written
          (if (i32.lt_u (local.get $green) (i32.const 256)) (then
            (local.set $pixel (i32.or (i32.shl (local.get $green) (i32.const 8))
              (i32.shl (call $symbol (i32.load offset=4 (local.get $group))) (i32.const 16))))
            (local.set $pixel (i32.or (local.get $pixel) (call $symbol (i32.load offset=8 (local.get $group)))))
            (i32.store (local.get $p) (i32.or (local.get $pixel)
              (i32.shl (call $symbol (i32.load offset=12 (local.get $group))) (i32.const 24))))
            (br $written)))
          (if (i32.ge_u (local.get $green) (i32.const 280)) (then
            (local.set $index (i32.sub (local.get $green) (i32.const 280)))
            (if (i32.ge_u (local.get $index) (local.get $cacheSize)) (then unreachable))
            (i32.store (local.get $p) (i32.load (call $addr (local.get $cache) (local.get $index))))
            (br $written)))
          (local.set $length (i32.shl
            (i32.add (call $readPrefix (i32.sub (local.get $green) (i32.const 256))) (i32.const 1)) (i32.const 2)))
          (local.set $distance (i32.shl (call $readDistance (i32.load offset=16 (local.get $group)) (local.get $w)) (i32.const 2)))
          (if (i32.or (i32.gt_u (local.get $distance) (local.get $p))
                      (i32.gt_u (local.get $length) (i32.sub (local.get $end) (local.get $p)))) (then unreachable))
          (local.set $from (i32.sub (local.get $p) (local.get $distance)))
          (if (i32.lt_u (local.get $from) (local.get $pixels)) (then unreachable))
          ;; Keep the start of the run fixed through the copy and cache
          ;; update. Overlapping matches must consume newly written words.
          (if (i32.le_u (local.get $length) (local.get $distance))
            (then (memory.copy (local.get $p) (local.get $from) (local.get $length)))
            (else
              (local.set $offset (i32.const 0))
              (loop $repeat
                (i32.store (i32.add (local.get $p) (local.get $offset))
                  (i32.load (i32.add (local.get $from) (local.get $offset))))
                (br_if $repeat (i32.lt_u
                  (local.tee $offset (i32.add (local.get $offset) (i32.const 4))) (local.get $length)))))))
        (if (local.get $cache) (then
          (local.set $offset (i32.const 0))
          (call $webpSpan (local.get $p) (local.get $length))
          (loop $remember
            (local.set $pixel (i32.load (i32.add (local.get $p) (local.get $offset))))
            (local.set $hash (i32.shr_u (i32.mul (local.get $pixel) (i32.const 0x1e35a7bd)) (local.get $shift)))
            (if (i32.ge_u (local.get $hash) (local.get $cacheSize)) (then unreachable))
            (i32.store (call $addr (local.get $cache) (local.get $hash)) (local.get $pixel))
            (br_if $remember (i32.lt_u
              (local.tee $offset (i32.add (local.get $offset) (i32.const 4))) (local.get $length))))))
        (local.set $p (i32.add (local.get $p) (local.get $length)))
        (br $pixelsLoop)))
      (br $tiles)))
    (local.get $p))
