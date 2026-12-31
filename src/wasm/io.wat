  ;; IO survives codec replanning and memory.grow. The input window
  ;; starts at inputWindow. Grow the second page only when needed.
  (memory $io (export "ioMemory") 0 2)
  (global $inHead (mut i32) (i32.const 0))
  (global $inUsed (mut i32) (i32.const 0))
  (global $inReserved (mut i32) (i32.const 0))
  (func $ioEnsure (param $pages i32)
    (if (i32.lt_u (memory.size $io) (local.get $pages))
      (then (if (i32.eq (memory.grow $io (i32.sub (local.get $pages) (memory.size $io))) (i32.const -1))
        (then unreachable)))))

  (func $inEnsure (param $end i32)
    (call $ioEnsure (i32.add (i32.const 1) (i32.gt_u (local.get $end) (i32.const 65408)))))

  ;; Transport handles can migrate between instances. Keep limits immutable
  ;; and pass the quota token back with the next record, including APNG replay.
  (global (export "inputLimit") i32 (i32.const 33554432))
  (global (export "inputPrefix") i32 (i32.const 8))
  (func $inputCharge (export "inputCharge") (param $remaining i32) (param $cost i32) (result i32)
    ;; Zero is the unopened token. Positive tokens include a sentinel.
    (if (i32.eqz (local.get $remaining)) (then (local.set $remaining (i32.const 262145))))
    (local.set $remaining (i32.sub (local.get $remaining)
      (select (local.get $cost) (i32.const 4) (local.get $cost))))
    (select (local.get $remaining) (i32.const -1) (i32.gt_s (local.get $remaining) (i32.const 0))))

  (func (export "inputOpen") (param $n i32)
    (if (i32.gt_u (local.get $n) (i32.const 65536)) (then unreachable))
    (call $inEnsure (local.get $n))
    (global.set $inReserved (i32.const 0))
    (global.set $inHead (i32.const 0))
    (global.set $inUsed (local.get $n)))

  (func (export "inputReady") (result i32) (global.get $inUsed))
  (func $inputHead (export "inputHead") (result i32)
    (i32.add (global.get $inHead) (global.get $inputWindow)))

  ;; A parser borrows a single contiguous span. Wrap on demand, moving
  ;; only an unread suffix when a record straddles the end of the ring.
  (func (export "inputReserve") (param $n i32) (result i32)
    (if (i32.gt_u (local.get $n) (i32.const 65536)) (then unreachable))
    (if (i32.or (global.get $inReserved) (i32.lt_u (local.get $n) (global.get $inUsed))) (then unreachable))
    (if (i32.gt_u (i32.add (global.get $inHead) (local.get $n)) (i32.const 65536))
      (then
        (if (global.get $inUsed) (then
          (memory.copy $io $io (global.get $inputWindow) (call $inputHead) (global.get $inUsed))))
        (global.set $inHead (i32.const 0))))
    (call $inEnsure (i32.add (global.get $inHead) (local.get $n)))
    (global.set $inReserved (i32.sub (local.get $n) (global.get $inUsed)))
    (i32.add (call $inputHead) (global.get $inUsed)))

  (func (export "inputCommit") (param $n i32)
    (if (i32.gt_u (local.get $n) (global.get $inReserved)) (then unreachable))
    (global.set $inReserved (i32.const 0))
    (global.set $inUsed (i32.add (global.get $inUsed) (local.get $n))))

  (func $inputDrop (export "inputDrop") (param $n i32)
    (if (i32.or (global.get $inReserved) (i32.gt_u (local.get $n) (global.get $inUsed))) (then unreachable))
    (global.set $inHead (i32.and (i32.add (global.get $inHead) (local.get $n)) (i32.const 65535)))
    (global.set $inUsed (i32.sub (global.get $inUsed) (local.get $n))))

  ;; Only one contiguous output can be pending. Keep its unconsumed
  ;; suffix in private state instead of serializing chunk descriptors.
  (global $outCursor (mut i32) (i32.const 0))
  (global $outLeft (mut i32) (i32.const 0))

  (func $outReset
    (global.set $outLeft (i32.const 0)))

  (func $outNext (export "outNext") (result i32) (local $n i32)
    (if (i32.eqz (global.get $outLeft)) (then (return (i32.const 0))))
    ;; The APNG muxer needs complete IDAT records, including their CRC.
    (local.set $n (select (global.get $outLeft) (call $minU (global.get $outLeft) (i32.const 65536))
      (i32.eq (global.get $outKind) (i32.const 2))))
    (global.set $writePtr (global.get $outCursor))
    (global.set $outCursor (i32.add (global.get $outCursor) (local.get $n)))
    (global.set $outLeft (i32.sub (global.get $outLeft) (local.get $n)))
    (local.get $n))

  (func $outPublish (param $n i32) (result i32)
    (if (global.get $outLeft) (then unreachable))
    (if (i32.le_s (local.get $n) (i32.const 0)) (then (return (local.get $n))))
    (if (i64.gt_u (i64.add (i64.extend_i32_u (global.get $writePtr)) (i64.extend_i32_u (local.get $n)))
        (i64.shl (i64.extend_i32_u (memory.size)) (i64.const 16)))
      (then unreachable))
    (call $outQueue (global.get $writePtr) (local.get $n)))

  ;; Retained grid cells and RIFF partitions use offsets into a host array.
  (func (export "outHost") (param $n i32) (result i32)
    (if (global.get $outLeft) (then unreachable))
    (if (i32.lt_s (local.get $n) (i32.const 0)) (then unreachable))
    (call $outQueue (i32.const 0) (local.get $n)))

  (func $outQueue (param $base i32) (param $n i32) (result i32)
    (global.set $outCursor (local.get $base))
    (global.set $outLeft (local.get $n))
    (call $outNext))
