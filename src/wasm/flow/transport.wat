  ;; One active decoder at a time. Its fixed records never move when a
  ;; child image is retained or an output queue is compacted.
  ;; 0 .. 80      first transform through zoom, or neutral options
  ;; 80 .. 144    metadata spans
  ;; 144 .. 256   profile, animation, scan and encoder list heads
  ;; 256 .. 272   GIF palette slots
  ;; Commands and checkpoints start at flowCommandBase, followed by the
  ;; aligned completed surface table. Only the suffix above poolFloor
  ;; can be rewound. All pointers exposed to the host are absolute.

  (global $flowCommandBase i32 (i32.const 272))
  ;; Live input stays in the channel. Pool offsets survive codec growth.
  (global $flowTop (mut i32) (i32.const 0))
  (global $poolFloor (mut i32) (i32.const 0))
  (global $poolScope (mut i32) (i32.const -1))
  (global $flowState (mut i32) (i32.const 0))
  (global $flowError (mut i32) (i32.const 0))
  (global $flowStream (mut i32) (i32.const 0))
  (global $flowTable (mut i32) (i32.const 0))
  (global $flowTableBytes (mut i32) (i32.const 0))
  (global $flowJob (mut i32) (i32.const 0))
  (global $flowJobsBytes (mut i32) (i32.const 0))
  (global $flowPlan (mut i32) (i32.const 0))
  (global $flowSteps (mut i32) (i32.const 0))
  (global $flowFormat (mut i32) (i32.const 0))
  (global $flowQuality (mut f64) (f64.const 0))
  (global $flowAnimated (mut i32) (i32.const 0))
  (global $flowKind (mut i32) (i32.const 0))
  (global $flowToken (mut i32) (i32.const 0))
  (global $flowEOF (mut i32) (i32.const 0))
  ;; Positions are offsets within the current input. Only frame reads
  ;; combine the offset with a pool pointer. Replays keep their own cursor.
  (global $flowRemaining (mut i32) (i32.const 0))
  (global $flowEnd (mut i32) (i32.const 0))
  (global $flowNeed (mut i32) (i32.const 0))
  (global $flowNeedMem (mut i32) (i32.const 0))
  (global $flowNeedPtr (mut i32) (i32.const 0))
  (global $flowPartial (mut i32) (i32.const 0))
  (global $flowSent (mut i32) (i32.const 0))
  (global $flowResult (mut i32) (i32.const 0))
  (global $flowHead (mut i32) (i32.const 0))
  (global $flowTail (mut i32) (i32.const 0))
  (global $flowDrain (mut i32) (i32.const 0))
  (global $flowDone (mut i32) (i32.const 0))
  (global $flowCheckpoint (mut i32) (i32.const 0))
  (global $flowSaved (mut i32) (i32.const 0))
  ;; A pending output node is stable from poll until acknowledgement.
  (global $flowPending (mut v128) (v128.const i32x4 0 0 0 0))
  (global $flowInputPtr (mut i32) (i32.const 0))
  (func $flowFail (param $code i32)
    (global.set $flowError (local.get $code))
    unreachable)

  (func $streamError (export "streamError") (result i32)
    (global.get $flowError))

  ;; streamOpen resets the cursor. Output marks are reclaimed only after streamAccept.
  (func $poolAlloc (param $n i32) (result i32)
    (local $p i32) (local $end i32) (local $pages i32) (local $have i32)
    (local.set $p (global.get $flowTop))
    (if (i32.eqz (call $mmFits (local.get $p) (local.get $n) (i32.const 536870912)))
      (then
        (call $flowFail (i32.const 2)) unreachable))
    (local.set $end (i32.and (i32.add (i32.add (local.get $p) (local.get $n)) (i32.const 15)) (i32.const -16)))
    (local.set $pages (call $mmPages (local.get $end)))
    (local.set $have (memory.size $pool))
    (if (i32.gt_u (local.get $pages) (local.get $have))
      (then
        (if (i32.eqz (i32.ne (memory.grow $pool (i32.sub (local.get $pages) (local.get $have))) (i32.const -1)))
          (then
            (call $flowFail (i32.const 2)) unreachable))))
    (global.set $flowTop (local.get $end))
    (local.get $p))

  ;; Publish a restored cursor only after validating it. A compacted
  ;; frame queue may move down while it still owns pending output.
  (func $poolRestore (param $top i32)
    (local.set $top (call $mmRestore (local.get $top) (global.get $poolFloor) (global.get $flowTop)))
    (if (i32.gt_u (local.get $top) (i32.shl (memory.size $pool) (i32.const 16))) (then unreachable))
    (global.set $flowTop (local.get $top)))

  ;; The job table and input checkpoints survive every scope. A borrowed
  ;; output keeps its entire scope live until streamAccept drains the queue.
  (func $poolRewind (param $mark i32)
    (if (i32.or (global.get $flowHead) (i32.and (local.get $mark) (i32.const 15)))
      (then unreachable))
    (call $poolRestore (local.get $mark)))

  (func $poolZero (param $n i32) (result i32)
    (local $p i32)
    (local.set $p (call $poolAlloc (local.get $n)))
    (memory.fill $pool (local.get $p) (i32.const 0) (local.get $n))
    (local.get $p))

  ;; A transfer may resume after the pool has been rewound. Check both
  ;; ends against the current cursor, even if the old pages still exist.
  (func $poolSpan (param $p i32) (param $n i32)
    (local $top i32)
    (local.set $top (global.get $flowTop))
    (if (i32.gt_u (local.get $p) (local.get $top)) (then unreachable))
    (if (i32.gt_u (local.get $n) (i32.sub (local.get $top) (local.get $p))) (then unreachable)))

  ;; Compute limits after evaluating the addresses and length. A codec
  ;; call producing any of those operands can grow its linear memory.
  (func $mainLimit (result i32) (i32.shl (memory.size) (i32.const 16)))
  (func $workLimit (result i32) (i32.shl (memory.size $workMemory) (i32.const 16)))
  (func $bandLimit (result i32) (i32.shl (memory.size $bandMemory) (i32.const 16)))
  (func $ioLimit (result i32) (i32.shl (memory.size $io) (i32.const 16)))

  (func $requireSpan (param $p i32) (param $n i32) (param $limit i32)
    (if (i32.gt_u (local.get $p) (local.get $limit)) (then unreachable))
    (if (i32.gt_u (local.get $n) (i32.sub (local.get $limit) (local.get $p))) (then unreachable)))

  ;; Keep the copy at the call site so each memory binding and the write
  ;; to that memory remain visible to the caller's dataflow analysis.
  (func $fromPool (param $dst i32) (param $src i32) (param $n i32) (param $limit i32) (result i32 i32 i32)
    (call $poolSpan (local.get $src) (local.get $n))
    (call $requireSpan (local.get $dst) (local.get $n) (local.get $limit))
    (local.get $dst) (local.get $src) (local.get $n))

  (func $intoPool (param $dst i32) (param $src i32) (param $n i32) (param $limit i32) (result i32 i32 i32)
    (call $poolSpan (local.get $dst) (local.get $n))
    (call $requireSpan (local.get $src) (local.get $n) (local.get $limit))
    (local.get $dst) (local.get $src) (local.get $n))

  (func $copySpan (param $dst i32) (param $src i32) (param $n i32)
    (param $dstLimit i32) (param $srcLimit i32) (result i32 i32 i32)
    (call $requireSpan (local.get $dst) (local.get $n) (local.get $dstLimit))
    (call $requireSpan (local.get $src) (local.get $n) (local.get $srcLimit))
    (local.get $dst) (local.get $src) (local.get $n))

  (func $withinPool (param $dst i32) (param $src i32) (param $n i32) (result i32 i32 i32)
    (call $poolSpan (local.get $dst) (local.get $n))
    (call $poolSpan (local.get $src) (local.get $n))
    (local.get $dst) (local.get $src) (local.get $n))

  ;; Check the index before scaling. A complete table must still fit in
  ;; the active prefix, including its last entry.
  (func $poolEntry (param $base i32) (param $count i32) (param $i i32) (param $shift i32) (result i32)
    (if (i32.ge_u (local.get $i) (local.get $count)) (then unreachable))
    (if (i32.ge_u (local.get $shift) (i32.const 32)) (then unreachable))
    (if (i32.gt_u (local.get $count) (i32.shr_u (i32.const -1) (local.get $shift)))
      (then unreachable))
    (call $poolSpan (local.get $base) (i32.shl (local.get $count) (local.get $shift)))
    (i32.add (local.get $base) (i32.shl (local.get $i) (local.get $shift))))

  (func $poolCopy (param $p i32) (param $n i32) (result i32)
    (local $out i32)
    (local.set $out (call $poolAlloc (local.get $n)))
    (memory.copy $pool 0 (call $intoPool (local.get $out) (local.get $p) (local.get $n) (call $mainLimit)))
    (local.get $out))

  (func $poolClone (param $p i32) (param $n i32) (result i32)
    (local $out i32)
    ;; Validate the old span before reserving its copy extends the pool.
    (call $poolSpan (local.get $p) (local.get $n))
    (local.set $out (call $poolAlloc (local.get $n)))
    (memory.copy $pool $pool (local.get $out) (local.get $p) (local.get $n))
    (local.get $out))

  (func $flowCharge (param $n i32)
    (global.set $flowToken (call $inputCharge (global.get $flowToken) (local.get $n)))
    (if (i32.eqz (i32.ge_s (global.get $flowToken) (i32.const 0)))
      (then
        (call $flowFail (i32.const 3)) unreachable)))

  (func $flowCheck (param $w i32) (param $h i32) (param $mode i32) (result i32)
    (local $kind i32)
    (local.set $kind (call $rasterClass (local.get $w) (local.get $h)))
    (if (i32.eqz (i32.ne (local.get $kind) (i32.const -2)))
      (then
        (call $flowFail (i32.const 1)) unreachable))
    (if (i32.eqz (i32.ge_s (local.get $kind) (i32.const 0)))
      (then
        (call $flowFail (i32.const 4)) unreachable))
    (if (i32.eqz (local.get $mode))
      (then
        (if (i32.eqz (i32.eqz (local.get $kind)))
          (then
            (call $flowFail (i32.const 4)) unreachable))))
    (if (i32.eq (local.get $mode) (i32.const 2))
      (then
        (if (i32.eqz (i32.ne (local.get $kind) (i32.const 2)))
          (then
            (call $flowFail (i32.const 5)) unreachable))))
    (local.get $kind))

  (func $flowStepAt (param $i i32) (result i32)
    ;; A suspended stage stores a record index. Widen before the
    ;; multiplication so the last byte stays inside the active command span.
    (local $at i64)
    (if (i32.ge_u (local.get $i) (global.get $flowSteps)) (then unreachable))
    (local.set $at (i64.add (i64.extend_i32_u (i32.sub (global.get $flowPlan) (global.get $flowCommandBase)))
      (i64.mul (i64.extend_i32_u (local.get $i)) (i64.const 192))))
    (if (i64.gt_u (i64.add (local.get $at) (i64.const 192))
          (i64.extend_i32_u (global.get $flowJobsBytes))) (then unreachable))
    (i32.add (global.get $flowCommandBase) (i32.wrap_i64 (local.get $at))))

  ;; Lists hold first, last and count. Nodes hold byte offset, length, next and previous.
  ;; Both retained parts and queued outputs are aligned four-word records.
  ;; The forward link always follows allocation order, even after compaction.
  ;; Take one snapshot before a consumer can append or advance the list.
  (func $flowNode (param $node i32) (result v128)
    (local $top i32) (local $part v128) (local $next i32)
    (local.set $top (global.get $flowTop))
    (if (i32.gt_u (local.get $top) (i32.shl (memory.size $pool) (i32.const 16))) (then unreachable))
    (if (i32.or (i32.eqz (local.get $node)) (i32.and (local.get $node) (i32.const 15))) (then unreachable))
    (if (i32.ge_u (local.get $node) (local.get $top)) (then unreachable))
    (if (i32.gt_u (i32.add (local.get $node) (i32.const 16)) (local.get $top)) (then unreachable))
    (local.set $part (v128.load $pool (local.get $node)))
    (local.set $next (i32x4.extract_lane 2 (local.get $part)))
    (if (i32.and (i32.ne (local.get $next) (i32.const 0)) (i32.le_u (local.get $next) (local.get $node)))
      (then unreachable))
    (local.get $part))

  ;; Only byte lists carry a pool span. Output loans use codec memory
  ;; and deferred stripes store a stride instead of a length.
  (func $flowBytesPart (param $node i32) (result i32 i32 i32 i32)
    (local $part v128) (local $p i32) (local $n i32)
    (local.set $part (call $flowNode (local.get $node)))
    (local.set $p (i32x4.extract_lane 0 (local.get $part)))
    (local.set $n (i32x4.extract_lane 1 (local.get $part)))
    (call $poolSpan (local.get $p) (local.get $n))
    (local.get $p) (local.get $n)
    (i32x4.extract_lane 2 (local.get $part)) (i32x4.extract_lane 3 (local.get $part)))

  (func $flowClearRecord (param $record i32)
    (memory.fill $pool (local.get $record) (i32.const 0) (i32.const 16)))

  (func $flowListAdd (param $list i32) (param $p i32) (param $n i32)
    (local $part i32) (local $prev i32)
    (local.set $prev (i32.load $pool offset=4 (local.get $list)))
    (if (local.get $prev) (then (call $poolSpan (local.get $prev) (i32.const 16))))
    (local.set $part (call $poolAlloc (i32.const 16)))
    (i32.store $pool (local.get $part) (local.get $p))
    (i32.store $pool offset=4 (local.get $part) (local.get $n))
    (i32.store $pool offset=8 (local.get $part) (i32.const 0))
    (i32.store $pool offset=12 (local.get $part) (local.get $prev))
    (if (local.get $prev)
      (then
        (i32.store $pool offset=8 (local.get $prev) (local.get $part)))
      (else
        (i32.store $pool (local.get $list) (local.get $part))))
    (i32.store $pool offset=4 (local.get $list) (local.get $part))
    (i32.store $pool offset=8 (local.get $list) (i32.add (i32.load $pool offset=8 (local.get $list)) (i32.const 1))))

  (func $flowEmit (param $p i32) (param $n i32)
    (local $node i32)
    (if (i32.eqz (local.get $n))
      (then
        (return)))
    (local.set $node (call $poolAlloc (i32.const 16)))
    (i32.store $pool (local.get $node) (local.get $p))
    (i32.store $pool offset=4 (local.get $node) (local.get $n))
    (i32.store $pool offset=8 (local.get $node) (i32.const 0))
    (i32.store $pool offset=12 (local.get $node) (i32.const 0))
    (if (global.get $flowTail)
      (then
        (i32.store $pool offset=8 (global.get $flowTail) (local.get $node)))
      (else
        (global.set $flowHead (local.get $node))))
    (global.set $flowTail (local.get $node)))

  ;; A writer that yields immediately keeps writePtr valid through streamAccept.
  ;; Sequences can overwrite scratch while queuing multiple parts and use flowPublish.
  (func $flowBorrow (param $n i32)
    (if (local.get $n) (then
      (call $flowEmit (global.get $writePtr) (local.get $n))
      (i32.store $pool offset=12 (global.get $flowTail) (i32.const 1)))))

  (func $flowPublish (param $n i32)
    (if (local.get $n)
      (then
        (call $flowEmit (call $poolCopy (global.get $writePtr) (local.get $n)) (local.get $n)))))

  ;; Destinations are 0 codec, 1 lookahead, 2 retained bytes, 3 discard.
  ;; A partial read accepts EOF for lookahead (1) or returns one available span (2).
  (func $flowWant (param $mem i32) (param $p i32) (param $n i32)
    (if (i32.eqz (i32.le_u (local.get $n) (i32.const 33554432)))
      (then
        (call $flowFail (i32.const 6)) unreachable))
    (global.set $flowNeedMem (local.get $mem))
    (global.set $flowNeedPtr (local.get $p))
    (global.set $flowNeed (local.get $n))
    (global.set $flowPartial (i32.const 0)))

  (func $flowFill (param $n i32)
    (if (i32.gt_u (local.get $n) (global.get $inUsed))
      (then
        (call $flowWant (i32.const 1) (call $api_inputReserve (local.get $n))
          (i32.sub (local.get $n) (global.get $inUsed))))))

  (func $flowConsume (param $mem i32) (param $p i32) (param $n i32)
    (local $i i32)
    (local.set $i (call $minU (local.get $n) (global.get $inUsed)))
    (if (local.get $i)
      (then
        (if (i32.eq (local.get $mem) (i32.const 2))
          (then
            (memory.copy $pool $io (call $intoPool (local.get $p) (call $inputHead) (local.get $i) (call $ioLimit)))))
        (if (i32.eqz (local.get $mem))
          (then
            (memory.copy 0 $io (call $copySpan (local.get $p) (call $inputHead) (local.get $i) (call $mainLimit) (call $ioLimit)))))
        (call $inputDrop (local.get $i))))
    (call $flowWant (local.get $mem) (i32.add (local.get $p) (local.get $i)) (i32.sub (local.get $n) (local.get $i))))

  (func $channelSpan (param $pos i32) (param $n i32)
    (if (i32.eqz (memory.size $bandIO)) (then unreachable))
    (call $requireSpan (local.get $pos) (local.get $n) (i32.const 57344)))

  ;; Replay retained probe records before consuming the suspended transport chunk.
  (func $flowRead (result i32)
    (local $n i32) (local $pos i32) (local $offset i32) (local $available i32) (local $part v128)
    (local $queued i32) (local $dst i32)
    (if (global.get $flowReplay)
      (then
        (local.set $part (call $flowNode (global.get $flowReplay)))
        (local.set $pos (i32x4.extract_lane 0 (local.get $part)))
        (local.set $available (i32x4.extract_lane 1 (local.get $part))))
      (else
        (local.set $available (global.get $flowRemaining))
        (local.set $offset (i32.sub (global.get $flowEnd) (local.get $available)))
        (local.set $pos (i32.add (global.get $flowInputPtr) (local.get $offset)))))
    (if (i32.eqz (local.get $available))
      (then
        (if (global.get $flowInputPtr)
          (then
            (call $flowFail (i32.const 1)) unreachable))
        (if (global.get $flowEOF)
          (then
            (if (i32.eqz (i32.eq (global.get $flowPartial) (i32.const 1)))
              (then
                (call $flowFail (i32.const 1)) unreachable))
            (global.set $flowNeed (i32.const 0))
            (if (i32.eq (global.get $flowNeedMem) (i32.const 1))
              (then
                (call $api_inputCommit (i32.const 0))))
            (global.set $flowSent (i32.const 0))
            (return (i32.const 0))))
        (return (i32.const 1))))
    ;; A replay or a nested frame borrows pool bytes. Live input is
    ;; written by the host into the disjoint prefix of the channel.
    (local.set $queued (i32.or (global.get $flowReplay) (global.get $flowInputPtr)))
    (if (i32.eq (global.get $flowNeedMem) (i32.const 1))
      (then
        ;; Append inside the outstanding ring reservation. Transfer the
        ;; consumed bytes to the readable span before yielding to the host.
        (local.set $n (call $minU (global.get $inReserved) (local.get $available)))
        (local.set $dst (i32.add (call $inputHead) (global.get $inUsed)))
        (if (local.get $queued)
          (then
            (memory.copy $io $pool (call $fromPool (local.get $dst) (local.get $pos) (local.get $n) (call $ioLimit))))
          (else
            (call $channelSpan (local.get $offset) (local.get $n))
            (call $requireSpan (local.get $dst) (local.get $n) (call $ioLimit))
            (memory.copy $io $bandIO (local.get $dst) (i32.add (global.get $channelInput) (local.get $offset)) (local.get $n))))
        (global.set $inReserved (i32.sub (global.get $inReserved) (local.get $n)))
        (global.set $inUsed (i32.add (global.get $inUsed) (local.get $n))))
      (else
        (local.set $n (call $minU (global.get $flowNeed) (local.get $available)))
        (local.set $dst (global.get $flowNeedPtr))
        (if (local.get $queued)
          (then
            (if (i32.eqz (global.get $flowNeedMem))
              (then
                (memory.copy 0 $pool (call $fromPool (local.get $dst) (local.get $pos) (local.get $n) (call $mainLimit)))))
            (if (i32.eq (global.get $flowNeedMem) (i32.const 2))
              (then
                (memory.copy $pool $pool (call $withinPool (local.get $dst) (local.get $pos) (local.get $n))))))
          (else
            (call $channelSpan (local.get $offset) (local.get $n))
            (if (i32.eqz (global.get $flowNeedMem))
              (then
                (call $requireSpan (local.get $dst) (local.get $n) (call $mainLimit))
                (memory.copy 0 $bandIO (local.get $dst) (i32.add (global.get $channelInput) (local.get $offset)) (local.get $n))))
            (if (i32.eq (global.get $flowNeedMem) (i32.const 2))
              (then
                (call $poolSpan (local.get $dst) (local.get $n))
                (memory.copy $pool $bandIO (local.get $dst) (i32.add (global.get $channelInput) (local.get $offset)) (local.get $n))))))
        (global.set $flowNeedPtr (i32.add (local.get $dst) (local.get $n)))))
    (if (global.get $flowReplay)
      (then
        (if (i32.eq (local.get $n) (local.get $available))
          (then
            (global.set $flowReplay (i32x4.extract_lane 2 (local.get $part))))
          (else
            (i32.store $pool (global.get $flowReplay) (i32.add (local.get $pos) (local.get $n)))
            (i32.store $pool offset=4 (global.get $flowReplay) (i32.sub (local.get $available) (local.get $n))))))
      (else (global.set $flowRemaining (i32.sub (local.get $available) (local.get $n)))))
    (global.set $flowSent (i32.add (global.get $flowSent) (local.get $n)))
    (global.set $flowNeed (i32.sub (global.get $flowNeed) (local.get $n)))
    (if (i32.or (i32.eqz (global.get $flowNeed)) (i32.eq (global.get $flowPartial) (i32.const 2)))
      (then
        (global.set $flowNeed (i32.const 0))
        (global.set $flowResult (global.get $flowSent))
        (global.set $flowSent (i32.const 0))))
    (i32.const 0))

  (func $streamOpen (export "streamOpen") (param $jobs i32) (param $bytes i32) (result i32)
    (local $p i32)
    (call $engineExpect (i32.const 5))
    (global.set $flowError (i32.const 0))
    (if (i32.eqz (i32.and (i32.gt_u (local.get $jobs) (i32.const 0)) (i32.le_u (local.get $jobs) (i32.const 65536))))
      (then
        (call $flowFail (i32.const 2)) unreachable))
    (global.set $flowStream (i32.const 0))
    (global.set $flowHead (i32.const 0))
    (global.set $flowTail (i32.const 0))
    (global.set $flowDrain (i32.const 0))
    (global.set $flowDone (i32.const 0))
    (global.set $flowNeed (i32.const 0))
    (global.set $flowSent (i32.const 0))
    (global.set $flowInputPtr (i32.const 0))
    (global.set $flowRewind (i32.const 0))
    (global.set $flowState (i32.const 5))
    (global.set $engine (i32.const 7))
    (global.set $reader (i32.const 0))
    (call $writerReset)
    (call $channelReserve (i32.const 65536))
    ;; Commands occupy a pinned prefix. Publish its exact length only
    ;; after the pool floor also covers the table of completed surfaces.
    (global.set $flowJobsBytes (i32.const 0))
    (global.set $flowTableBytes (i32.const 0))
    ;; Back the fixed records before publishing a nonzero cursor.
    (global.set $flowTop (i32.const 0))
    (drop (call $poolAlloc (global.get $flowCommandBase)))
    (local.set $p (call $poolAlloc (local.get $bytes)))
    (global.set $flowJob (local.get $p))
    (local.set $jobs (i32.shl (local.get $jobs) (i32.const 4)))
    (global.set $flowTable (call $poolAlloc (local.get $jobs)))
    (memory.fill $pool (global.get $flowTable) (i32.const 0) (local.get $jobs))
    (global.set $poolFloor (global.get $flowTop))
    (global.set $flowTableBytes (local.get $jobs))
    (global.set $flowJobsBytes (local.get $bytes))
    (local.get $p))

  (func $streamClose (export "streamClose")
    (global.set $flowRecover (i32.const 0))
    (global.set $engine (i32.const 0))
    (global.set $reader (i32.const 0))
    (call $writerReset))

  (func $streamSpan (export "streamSpan") (result i32 i32 i32)
    (call $engineExpect (i32.const 13))
    (i32x4.extract_lane 0 (global.get $flowPending))
    (i32x4.extract_lane 1 (global.get $flowPending))
    (i32x4.extract_lane 3 (global.get $flowPending)))

  (func $streamIndex (export "streamIndex") (result i32)
    (global.get $flowStream))

  (func $streamSupply (export "streamSupply") (param $n i32) (param $eof i32)
    (if (i32.eqz (i32.or (i32.eq (global.get $engine) (i32.const 1)) (i32.eq (global.get $engine) (i32.const 4))))
      (then
        (call $flowFail (i32.const 1)) unreachable))
    (if (i32.eq (global.get $engine) (i32.const 4))
      (then
        (if (i32.eqz (local.get $eof))
          (then
            (call $flowFail (i32.const 1)) unreachable))))
    ;; A refill must deliver bytes or signal EOF. Empty stream chunks
    ;; are handled by the async reader before it resumes the engine.
    (if (i32.or (i32.eqz (i32.or (local.get $n) (local.get $eof)))
                (i32.gt_u (local.get $n) (i32.const 57344)))
      (then
        (call $flowFail (i32.const 1)) unreachable))
    (global.set $engine (i32.const 7))
    (global.set $flowRemaining (local.get $n))
    (global.set $flowEnd (local.get $n))
    (global.set $flowEOF (local.get $eof)))

  (func $streamAccept (export "streamAccept")
    (call $engineExpect (i32.const 13))
    (global.set $flowHead (i32x4.extract_lane 2 (global.get $flowPending)))
    (if (i32.eqz (global.get $flowHead))
      (then
        (global.set $flowTail (i32.const 0))))
    (global.set $engine (i32.const 12)))

  ;; Return 1 for input, 2 for output, 3 for completion and 4 to drain the source.
  ;; Other states are internal to the streamStep dispatch loop. Never advance with pending output.
  (func $flowPoll (result i32)
    (local $need i32)
    (if (i32.eqz (i32.or (i32.eq (global.get $engine) (i32.const 7)) (i32.eq (global.get $engine) (i32.const 12))))
      (then
        (call $flowFail (i32.const 1)) unreachable))
    (if (global.get $flowHead)
      (then
        (global.set $flowPending (call $flowNode (global.get $flowHead)))
        (global.set $engine (i32.const 13))
        (return (i32.const 2))))
    (if (global.get $flowRewind)
      (then
        (call $poolRewind (global.get $flowRewind))
        (global.set $flowRewind (i32.const 0))))
    (if (global.get $flowDone)
      (then
        (global.set $engine (i32.const 16))
        (return (i32.const 3))))
    (if (global.get $flowDrain)
      (then
        (if (i32.eqz (global.get $flowEOF))
          (then
            (global.set $engine (i32.const 4))
            (return (i32.const 4))))
        (global.set $flowDrain (i32.const 0))))
    (if (local.tee $need (global.get $flowNeed))
      (then
        (if (call $flowRead)
          (then
            (global.set $engine (i32.const 1))
            (return (i32.const 1))))
        ;; Synchronous retries must consume input or finish the request
        ;; (including a partial window at EOF). Waiting returns above.
        (if (i32.ge_u (global.get $flowNeed) (local.get $need))
          (then (call $flowFail (i32.const 1)) unreachable))
        (return (i32.const 0))))
    (global.get $flowState))
