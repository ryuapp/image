  ;; A surface owns its dimensions. A plane view is borrowed: base, byte
  ;; stride, valid bytes per row, rows. Keep transient views in locals so a
  ;; band or tile never allocates a descriptor per row. The region selects
  ;; the Wasm memory (pool=0, codec=1, work=2, writer=3).
  ;; The current canvas has one interleaved RGBA8 plane. Packed decoder
  ;; storage is resolved by flowMaterialize before exposing a pool view.
  (global $flowW (mut i32) (i32.const 0))
  (global $flowH (mut i32) (i32.const 0))
  (global $flowPtr (mut i32) (i32.const 0))
  (global $flowData (mut i32) (i32.const 0))
  (global $flowLength (mut i32) (i32.const 0))
  (global $flowCursor (mut i32) (i32.const 0))
  (global $flowRaster (mut i32) (i32.const 0))
  (global $flowCapacity (mut i32) (i32.const 0))

  (func $surfaceReset
    (global.set $flowCapacity (i32.const 0))
    (global.set $flowPtr (i32.const 0))
    (global.set $flowData (i32.const 0))
    (global.set $flowLength (i32.const 0))
    (global.set $flowCursor (i32.const 0)))

  (func $flowPixels (result i32)
    (call $rxBytes (global.get $flowW) (global.get $flowH)))

  ;; The only live value at the end of a still job is the result. Codec
  ;; pixels can be committed directly into the old scratch space. A child
  ;; already in the pool moves down once, leaving its siblings untouched.
  (func $surfaceFinish (param $child i32)
    (local $n i32) (local $base i32) (local $data i32)
    (global.set $flowCapacity (i32.const 0))
    ;; A completed scope is outside the pool. Both the rewind and the
    ;; retained plane bounds reject reuse, including after suspension.
    (if (i32.or (global.get $flowPtr) (global.get $flowPacked)) (then
      (call $poolRewind (global.get $poolScope))
      (global.set $poolScope (i32.const -1))
      (global.set $flowData (i32.const 0))
      (return)))
    (if (i32.or (i32.lt_u (local.tee $data (global.get $flowData)) (local.tee $base (global.get $poolScope)))
        (i32.eqz (call $mmFits (local.get $data) (local.tee $n (call $flowPixels)) (global.get $flowTop))))
      (then unreachable))
    (global.set $poolScope (i32.const -1))
    (if (local.get $child) (then
      (if (i32.ne (local.get $base) (local.get $data)) (then
        (memory.copy $pool $pool (call $withinPool (local.get $base) (local.get $data) (local.get $n)))
        (global.set $flowData (local.tee $data (local.get $base)))))))
    (call $poolRewind (i32.and (i32.add (i32.add (local.get $data) (local.get $n)) (i32.const 15))
      (i32.const -16))))

  ;; Only private assembly buffers can be reused. Borrowed frame/overlay
  ;; views never grant ownership, and each new job resets the capacity.
  (func $surfaceReserve (param $n i32)
    (global.set $flowRaster (call $poolAlloc (local.get $n)))
    (global.set $flowCapacity (local.get $n))
    (global.set $flowData (global.get $flowRaster)))

  (func $surfaceCommit (param $src i32) (param $n i32)
    (if (i32.le_u (local.get $n) (global.get $flowCapacity))
      (then
        (global.set $flowData (global.get $flowRaster))
        (memory.copy $pool 0 (call $intoPool (global.get $flowData) (local.get $src) (local.get $n) (call $mainLimit))))
      (else (global.set $flowData (call $poolCopy (local.get $src) (local.get $n)))))
    (global.set $flowPtr (i32.const 0)))

  (func $flowSlot (param $i i32) (result i32)
    ;; An overlay may be consumed after the transfer arena has been
    ;; reused. Resolve its saved index against the persistent table.
    (if (i32.ge_u (local.get $i) (i32.shr_u (global.get $flowTableBytes) (i32.const 4)))
      (then unreachable))
    (i32.add (global.get $flowTable) (i32.shl (local.get $i) (i32.const 4))))

  (func $surfacePlane (result i32 i32 i32 i32)
    (local $pitch i32)
    (if (i32.eqz (global.get $flowData)) (then unreachable))
    (local.set $pitch (i32.shl (global.get $flowW) (i32.const 2)))
    (global.get $flowData) (local.get $pitch) (local.get $pitch) (global.get $flowH))

  ;; Persistent pool views use the same four words as transient ones.
  (func $surfaceSave (param $slot i32)
    (local $p i32) (local $pitch i32) (local $n i32) (local $h i32)
    (call $surfacePlane) (local.set $h) (local.set $n) (local.set $pitch) (local.set $p)
    (i32.store $pool (local.get $slot) (local.get $p))
    (i32.store $pool offset=4 (local.get $slot) (local.get $pitch))
    (i32.store $pool offset=8 (local.get $slot) (local.get $n))
    (i32.store $pool offset=12 (local.get $slot) (local.get $h)))

  (func $surfaceOverlay (param $step i32) (result i32 i32 i32)
    (local $slot i32)
    (local.set $slot (call $flowSlot (i32.sub (i32.load $pool (local.get $step)) (i32.const 1))))
    ;; drawOpen computes offsets in tightly packed RGBA.
    (if (i32.ne (i32.load $pool offset=4 (local.get $slot)) (i32.load $pool offset=8 (local.get $slot)))
      (then unreachable))
    (i32.load $pool (local.get $slot))
    (i32.shr_u (i32.load $pool offset=8 (local.get $slot)) (i32.const 2))
    (i32.load $pool offset=12 (local.get $slot)))

  ;; Clip a rectangular window to the right and bottom of its parent.
  ;; x and width are bytes; y and height are rows.
  (func $planeWindow (param $base i32) (param $stride i32) (param $width i32) (param $height i32)
      (param $x i32) (param $y i32) (param $bytes i32) (param $rows i32) (result i32 i32 i32 i32)
    (if (i32.or (i32.gt_u (local.get $width) (local.get $stride))
      (i32.or (i32.ge_u (local.get $x) (local.get $width)) (i32.ge_u (local.get $y) (local.get $height))))
      (then unreachable))
    (i32.add (local.get $base) (i32.add (local.get $x) (i32.mul (local.get $y) (local.get $stride))))
    (local.get $stride)
    (call $minU (local.get $bytes) (i32.sub (local.get $width) (local.get $x)))
    (call $minU (local.get $rows) (i32.sub (local.get $height) (local.get $y))))

  (func $rowToPool (param $dst i32) (param $src i32) (param $n i32) (param $region i32)
    (if (i32.eqz (local.get $region)) (then
      (memory.copy $pool $pool (call $withinPool (local.get $dst) (local.get $src) (local.get $n))) (return)))
    (if (i32.eq (local.get $region) (i32.const 1))
      (then (memory.copy $pool 0 (call $intoPool (local.get $dst) (local.get $src) (local.get $n) (call $mainLimit))))
      (else (memory.copy $pool $workMemory (call $intoPool (local.get $dst) (local.get $src) (local.get $n) (call $workLimit))))))

  (func $rowToBand (param $dst i32) (param $src i32) (param $n i32) (param $region i32)
    (if (i32.eqz (local.get $region)) (then
      (memory.copy $bandMemory $pool (call $fromPool (local.get $dst) (local.get $src) (local.get $n) (call $bandLimit))) (return)))
    (if (i32.eq (local.get $region) (i32.const 1))
      (then (memory.copy $bandMemory 0 (call $copySpan (local.get $dst) (local.get $src) (local.get $n) (call $bandLimit) (call $mainLimit))))
      (else (memory.copy $bandMemory $workMemory (call $copySpan (local.get $dst) (local.get $src) (local.get $n) (call $bandLimit) (call $workLimit))))))

  (func $rowToWork (param $dst i32) (param $src i32) (param $n i32) (param $region i32)
    (if (i32.eqz (local.get $region)) (then
      (memory.copy $workMemory $pool (call $fromPool (local.get $dst) (local.get $src) (local.get $n) (call $workLimit))) (return)))
    (if (i32.eq (local.get $region) (i32.const 1))
      (then (memory.copy $workMemory 0 (call $copySpan (local.get $dst) (local.get $src) (local.get $n) (call $workLimit) (call $mainLimit))))
      (else (memory.copy $workMemory $workMemory (call $copySpan (local.get $dst) (local.get $src) (local.get $n) (call $workLimit) (call $workLimit))))))

  ;; Transfer a plane view. Padded edges always retain their parent pitch.
  (func $planeCopy (param $src i32) (param $pitch i32) (param $n i32) (param $rows i32)
      (param $dst i32) (param $stride i32) (param $from i32) (param $to i32)
    (if (i32.or (i32.eqz (local.get $rows)) (i32.eqz (local.get $n))) (then (return)))
    ;; The writer is sink-only. Codec uploads always originate in the pool.
    (if (i32.or (i32.or (i32.gt_u (local.get $from) (i32.const 2)) (i32.gt_u (local.get $to) (i32.const 3)))
      (i32.and (i32.eq (local.get $to) (i32.const 1)) (i32.ne (local.get $from) (i32.const 0))))
      (then unreachable))
    (if (i32.and (i32.eq (local.get $pitch) (local.get $n)) (i32.eq (local.get $stride) (local.get $n)))
      (then
        (local.set $n (i32.mul (local.get $n) (local.get $rows)))
        (local.set $rows (i32.const 1))))
    (loop $line
      (block $done
        (if (i32.eqz (local.get $to)) (then
          (call $rowToPool (local.get $dst) (local.get $src) (local.get $n) (local.get $from)) (br $done)))
        (if (i32.eq (local.get $to) (i32.const 1)) (then
          (memory.copy 0 $pool (call $fromPool (local.get $dst) (local.get $src) (local.get $n) (call $mainLimit))) (br $done)))
        (if (i32.eq (local.get $to) (i32.const 2)) (then
          (call $rowToWork (local.get $dst) (local.get $src) (local.get $n) (local.get $from)) (br $done)))
        (call $rowToBand (local.get $dst) (local.get $src) (local.get $n) (local.get $from)))
      (local.set $src (i32.add (local.get $src) (local.get $pitch)))
      (local.set $dst (i32.add (local.get $dst) (local.get $stride)))
      (br_if $line (local.tee $rows (i32.sub (local.get $rows) (i32.const 1))))))

  (func $surfaceAppend (param $src i32) (param $n i32) (param $region i32)
    (if (i32.gt_u (local.get $n) (i32.sub (global.get $flowLength) (global.get $flowCursor))) (then unreachable))
    (call $rowToPool (i32.add (global.get $flowData) (global.get $flowCursor))
      (local.get $src) (local.get $n) (local.get $region))
    (global.set $flowCursor (i32.add (global.get $flowCursor) (local.get $n))))
