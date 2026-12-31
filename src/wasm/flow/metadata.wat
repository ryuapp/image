  (global $flowMeta (mut i32) (i32.const 0))
  (global $flowOrientation (mut i32) (i32.const 0))
  (global $flowHasExif (mut i32) (i32.const 0))
  (global $flowMapped (mut i32) (i32.const 0))
  (global $flowFieldCount (mut i32) (i32.const 0))
  (global $flowCmyk (mut i32) (i32.const 0))
  (global $flowIcc (mut i32) (i32.const 0))
  (global $flowIccSize (mut i32) (i32.const 0))
  (global $flowIgnore (mut i32) (i32.const 0))
  (func $metaReset
    (global.set $flowMeta (i32.const 0))
    (global.set $flowOrientation (i32.const 0))
    (global.set $flowHasExif (i32.const 0))
    (global.set $flowMapped (i32.const 0))
    (global.set $flowCmyk (i32.const 0))
    (memory.fill $pool (global.get $flowFields) (i32.const 0) (i32.const 64))
    (memory.fill $pool (global.get $flowParts) (i32.const 0) (i32.const 16))
    (global.set $flowFieldCount (i32.const 0))
    (global.set $flowIcc (i32.const 0))
    (global.set $flowIccSize (i32.const 0))
    (global.set $flowIgnore (i32.const 0)))

  (func $metaPart (param $p i32) (param $tag i32) (param $n i32)
    (local $q i32)
    (if (i32.gt_u (i32.load $pool offset=8 (global.get $flowParts)) (i32.const 255))
      (then
        (global.set $flowIgnore (i32.const 1))
        (return)))
    (call $flowListAdd (global.get $flowParts) (call $poolCopy (local.get $p) (local.get $n)) (local.get $n))
    (local.set $q (i32.load $pool offset=4 (global.get $flowParts)))
    (i32.store $pool offset=12 (local.get $q) (local.get $tag)))

  (func $metaField (param $p i32) (param $id i32) (param $n i32)
    (local $q i32)
    (if (i32.eqz (i32.lt_u (local.get $id) (i32.const 8)))
      (then
        (call $flowFail (i32.const 1)) unreachable))
    (local.set $q (call $poolEntry (global.get $flowFields) (i32.const 8) (local.get $id) (i32.const 3)))
    (i32.store $pool (local.get $q) (call $poolCopy (local.get $p) (local.get $n)))
    (i32.store $pool offset=4 (local.get $q) (local.get $n))
    (if (i32.ge_u (local.get $id) (global.get $flowFieldCount))
      (then
        (global.set $flowFieldCount (i32.add (local.get $id) (i32.const 1))))))

  ;; Read the offset and length together before the receiving codec
  ;; prepares its destination. A missing entry has a zero offset.
  (func $poolSlice (param $table i32) (param $count i32) (param $id i32) (result i32 i32)
    (local $p i32)
    (local.set $p (call $poolEntry (local.get $table) (local.get $count) (local.get $id) (i32.const 3)))
    (i32.load $pool (local.get $p)) (i32.load $pool offset=4 (local.get $p)))

  (func $metaSlot (param $id i32) (result i32)
    (local $src i32) (local $n i32) (local $p i32)
    (call $poolSlice (global.get $flowFields) (i32.const 8) (local.get $id)) (local.set $n) (local.set $src)
    (if (i32.eqz (local.get $src)) (then (return (i32.const 0))))
    (local.set $p (call $api_colorSlot (local.get $id) (local.get $n)))
    (if (i32.gt_s (local.get $p) (i32.const 0)) (then
      (memory.copy 0 $pool (call $fromPool (local.get $p) (local.get $src) (local.get $n) (call $mainLimit)))))
    (local.get $p))

  (func $metaPlan (param $len i32) (param $size i32) (result f64)
    (call $colorPlan (local.get $len) (local.get $size) (global.get $flowCmyk) (call $metaSlot (i32.const 0))
      (call $metaSlot (i32.const 1)) (call $metaSlot (i32.const 2)) (call $metaSlot (i32.const 3))
      (call $metaSlot (i32.const 4)) (call $metaSlot (i32.const 5))))

  ;; Retain JPEG parts by tag and inflate PNG profiles in codec scratch.
  (func $metaProfile
    (local $req i32) (local $n i32) (local $node i32) (local $i i32) (local $p i32)
    (local $size i32) (local $end i32) (local $src i32) (local $tag i32)
    (if (i32.or (global.get $flowIgnore) (global.get $flowIcc))
      (then
        (return)))
    (call $api_profileRequest (global.get $flowMapped) (i32.load $pool offset=8 (global.get $flowParts))
        (global.get $flowFieldCount) (i32.const 0)) (local.set $n) (local.set $req)
    (if (i32.eqz (local.get $req))
      (then
        (return)))
    (if (i32.eq (local.get $req) (i32.const -1))
      (then
        (local.set $node (i32.load $pool (global.get $flowParts)))
        (loop $parts
          (call $flowBytesPart (local.get $node)) (local.set $tag) (local.set $node) (local.set $n) drop
          (call $api_profilePart (local.get $i) (local.get $tag) (local.get $n))
          (local.set $i (i32.add (local.get $i) (i32.const 1)))
          (br_if $parts (local.get $node)))
        (local.set $size (call $iccOffsets (local.get $i)))
        (if (i32.eqz (local.get $size))
          (then
            (return)))
        (global.set $flowIcc (call $poolAlloc (local.get $size)))
        (global.set $flowIccSize (local.get $size))
        (local.set $node (i32.load $pool (global.get $flowParts)))
        (loop $join
          (call $flowBytesPart (local.get $node)) (local.set $tag) (local.set $node) (local.set $n) (local.set $src)
          (local.set $p (call $api_profileOffset (local.get $tag)))
          (if (i32.eqz (i32.and (i32.le_u (local.get $p) (local.get $size))
                (i32.le_u (local.get $n) (i32.sub (local.get $size) (local.get $p)))))
            (then
              (call $flowFail (i32.const 1)) unreachable))
          (memory.copy $pool $pool (call $withinPool (i32.add (global.get $flowIcc) (local.get $p)) (local.get $src) (local.get $n)))
          (br_if $join (local.get $node)))
        (return)))
    (local.set $p (i32.load $pool offset=56 (global.get $flowFields)))
    (local.set $size (i32.load $pool offset=60 (global.get $flowFields)))
    (memory.copy 0 $pool (call $fromPool (global.get $iccName) (local.get $p) (call $minU (local.get $size) (local.get $n)) (call $mainLimit)))
    (local.set $i (call $profileStart (global.get $iccName) (local.get $size)))
    (if (i32.eqz (local.get $i))
      (then
        (return)))
    (call $api_inflateOpen (i32.const 1))
    (loop $inflate
      (call $api_inflateTransfer (i32.sub (local.get $size) (local.get $i)) (local.get $end)) (local.set $node) (local.set $n)
      (if (i32.lt_s (local.get $n) (i32.const 0))
        (then
          (global.set $flowIccSize (i32.sub (i32.const 0) (local.get $n)))
          (global.set $flowIcc (call $poolAlloc (global.get $flowIccSize)))
          (memory.copy $pool 0 (call $intoPool (global.get $flowIcc) (local.get $node) (global.get $flowIccSize) (call $mainLimit)))
          (return)))
      (if (i32.eqz (local.get $n))
        (then
          (if (local.get $end)
            (then
              (return)))
          (local.set $end (i32.const 1)))
        (else
          (memory.copy 0 $pool (call $fromPool (local.get $node) (i32.add (local.get $p) (local.get $i)) (local.get $n) (call $mainLimit)))
          (local.set $i (i32.add (local.get $i) (local.get $n)))))
      (br $inflate)))

  (func $metaColors (param $p i32) (param $len i32)
    (local $size i32)
    (if (i32.eqz (call $colorNeeded (global.get $flowMapped) (global.get $flowFieldCount) (global.get $flowCmyk)
          (global.get $flowIcc)))
      (then
        (return)))
    (local.set $size (global.get $flowIccSize))
    (loop $apply
      (if (i32.eqz (i32.trunc_sat_f64_s (call $metaPlan (local.get $len) (local.get $size))))
        (then
          (return)))
      (local.set $size (global.get $cmLength))
      (call $prepare (i32.add (local.get $len) (local.get $size)))
      (memory.copy 0 $pool (call $fromPool (global.get $input) (local.get $p) (local.get $len) (call $mainLimit)))
      (if (local.get $size)
        (then
          (memory.copy 0 $pool (call $fromPool (i32.add (global.get $input) (local.get $len)) (global.get $flowIcc) (local.get $size) (call $mainLimit)))))
      (if (call $api_colorRun (local.get $len) (local.get $size))
        (then
          (memory.copy $pool 0 (call $intoPool (local.get $p) (global.get $input) (local.get $len) (call $mainLimit)))
          (return)))
      (if (i32.eqz (local.get $size))
        (then
          (call $flowFail (i32.const 1)) unreachable))
      (local.set $size (i32.const 0))
      (br $apply)))

  ;; The band pipeline needs a separate copy of the profile operations because
  ;; the decoder is still using the main region during row delivery.
  (func $metaSlotWork (param $id i32) (result i32)
    (local $src i32) (local $n i32) (local $p i32)
    (call $poolSlice (global.get $flowFields) (i32.const 8) (local.get $id)) (local.set $n) (local.set $src)
    (if (i32.eqz (local.get $src)) (then (return (i32.const 0))))
    (local.set $p (call $api_work.colorSlot (local.get $id) (local.get $n)))
    (if (i32.gt_s (local.get $p) (i32.const 0)) (then
      (memory.copy $workMemory $pool (call $fromPool (local.get $p) (local.get $src) (local.get $n) (call $workLimit)))))
    (local.get $p))

  (func $metaPlanWork (param $len i32) (param $size i32) (result f64)
    (call $work_colorPlan (local.get $len) (local.get $size) (global.get $flowCmyk)
      (call $metaSlotWork (i32.const 0)) (call $metaSlotWork (i32.const 1)) (call $metaSlotWork (i32.const 2))
      (call $metaSlotWork (i32.const 3)) (call $metaSlotWork (i32.const 4)) (call $metaSlotWork (i32.const 5))))

  (func $metaProfileWork
    (local $req i32) (local $n i32) (local $node i32) (local $i i32) (local $p i32)
    (local $size i32) (local $end i32) (local $src i32) (local $tag i32)
    (if (i32.or (global.get $flowIgnore) (global.get $flowIcc))
      (then
        (return)))
    (call $api_work.profileRequest (global.get $flowMapped) (i32.load $pool offset=8 (global.get $flowParts))
        (global.get $flowFieldCount) (i32.const 0)) (local.set $n) (local.set $req)
    (if (i32.eqz (local.get $req))
      (then
        (return)))
    (if (i32.eq (local.get $req) (i32.const -1))
      (then
        (local.set $node (i32.load $pool (global.get $flowParts)))
        (loop $parts
          (call $flowBytesPart (local.get $node)) (local.set $tag) (local.set $node) (local.set $n) drop
          (call $api_work.profilePart (local.get $i) (local.get $tag) (local.get $n))
          (local.set $i (i32.add (local.get $i) (i32.const 1)))
          (br_if $parts (local.get $node)))
        (local.set $size (call $work_iccOffsets (local.get $i)))
        (if (i32.eqz (local.get $size))
          (then
            (return)))
        (global.set $flowIcc (call $poolAlloc (local.get $size)))
        (global.set $flowIccSize (local.get $size))
        (local.set $node (i32.load $pool (global.get $flowParts)))
        (loop $join
          (call $flowBytesPart (local.get $node)) (local.set $tag) (local.set $node) (local.set $n) (local.set $src)
          (local.set $p (call $api_work.profileOffset (local.get $tag)))
          (if (i32.eqz (i32.and (i32.le_u (local.get $p) (local.get $size))
                (i32.le_u (local.get $n) (i32.sub (local.get $size) (local.get $p)))))
            (then
              (call $flowFail (i32.const 1)) unreachable))
          (memory.copy $pool $pool (call $withinPool (i32.add (global.get $flowIcc) (local.get $p)) (local.get $src) (local.get $n)))
          (br_if $join (local.get $node)))
        (return)))
    (local.set $p (i32.load $pool offset=56 (global.get $flowFields)))
    (local.set $size (i32.load $pool offset=60 (global.get $flowFields)))
    (memory.copy $workMemory $pool (call $fromPool (global.get $work_iccName) (local.get $p) (call $minU (local.get $size) (local.get $n)) (call $workLimit)))
    (local.set $i (call $work_profileStart (global.get $work_iccName) (local.get $size)))
    (if (i32.eqz (local.get $i))
      (then
        (return)))
    (call $api_work.inflateOpen (i32.const 1))
    (loop $inflate
      (call $api_work.inflateTransfer (i32.sub (local.get $size) (local.get $i)) (local.get $end)) (local.set $node) (local.set $n)
      (if (i32.lt_s (local.get $n) (i32.const 0))
        (then
          (global.set $flowIccSize (i32.sub (i32.const 0) (local.get $n)))
          (global.set $flowIcc (call $poolAlloc (global.get $flowIccSize)))
          (memory.copy $pool $workMemory (call $intoPool (global.get $flowIcc) (local.get $node) (global.get $flowIccSize) (call $workLimit)))
          (return)))
      (if (i32.eqz (local.get $n))
        (then
          (if (local.get $end)
            (then
              (return)))
          (local.set $end (i32.const 1)))
        (else
          (memory.copy $workMemory $pool (call $fromPool (local.get $node) (i32.add (local.get $p) (local.get $i)) (local.get $n) (call $workLimit)))
          (local.set $i (i32.add (local.get $i) (local.get $n)))))
      (br $inflate)))

  (func $metaColorsWork (param $p i32) (param $len i32)
    (local $size i32)
    (if (i32.eqz (call $work_colorNeeded (global.get $flowMapped) (global.get $flowFieldCount) (global.get $flowCmyk)
          (global.get $flowIcc)))
      (then
        (return)))
    (local.set $size (global.get $flowIccSize))
    (loop $apply
      (if (i32.eqz (i32.trunc_sat_f64_s (call $metaPlanWork (local.get $len) (local.get $size))))
        (then
          (return)))
      (local.set $size (global.get $work_cmLength))
      (call $work_prepare (i32.add (local.get $len) (local.get $size)))
      (memory.copy $workMemory $pool (call $fromPool (global.get $work_input) (local.get $p) (local.get $len) (call $workLimit)))
      (if (local.get $size)
        (then
          (memory.copy $workMemory $pool (call $fromPool (i32.add (global.get $work_input) (local.get $len)) (global.get $flowIcc) (local.get $size) (call $workLimit)))))
      (if (call $api_work.colorRun (local.get $len) (local.get $size))
        (then
          (memory.copy $pool $workMemory (call $intoPool (local.get $p) (global.get $work_input) (local.get $len) (call $workLimit)))
          (return)))
      (if (i32.eqz (local.get $size))
        (then
          (call $flowFail (i32.const 1)) unreachable))
      (local.set $size (i32.const 0))
      (br $apply)))

  (func $metaApply
    (local $span i32) (local $pos i32) (local $len i32)
    (global.set $flowRecover (i32.const 2))
    (call $metaProfile)
    (global.set $flowRecover (i32.const 0))
    (local.set $span (call $api_colorSpan (global.get $flowW) (global.get $flowH) (global.get $flowMapped) (global.get $flowFieldCount)
        (global.get $flowCmyk) (global.get $flowIcc)))
    (if (local.get $span)
      (then
        (call $flowMaterialize)
        (if (global.get $faceGuide) (then (call $metaColors (global.get $faceGuide) (call $faceGuideBytes))))
        (if (global.get $cropGuide) (then (call $metaColors (global.get $cropGuide) (i32.const 9216))))
        (loop $colors
          (local.set $len (call $minU (local.get $span) (i32.sub (call $flowPixels) (local.get $pos))))
          (if (global.get $flowIcc)
            (then
              (global.set $flowRecover (i32.const 2))))
          (call $metaColors (i32.add (global.get $flowData) (local.get $pos)) (local.get $len))
          (global.set $flowRecover (i32.const 0))
          (local.set $pos (i32.add (local.get $pos) (local.get $len)))
          (br_if $colors (i32.lt_u (local.get $pos) (call $flowPixels))))))
    (call $cropCanvas)
    (if (call $needsOrientation (global.get $flowOrientation))
      (then
        (call $flowOrient))))
