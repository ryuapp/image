  ;; A reader can be used by the pipeline, an overlay or a standalone decode.
  ;; Claim before the first await. Keep the lease through metadata processing.
  (global $reader (mut i32) (i32.const 0))
  (func $readerClaim (export "readerClaim") (result i32)
    (if (global.get $reader) (then (return (i32.const 0))))
    (global.set $reader (i32.const -1))
    (i32.const 1))

  (func $readerRelease (export "readerRelease")
    (if (i32.eqz (global.get $reader)) (then unreachable))
    (global.set $reader (i32.const 0)))

  ;; 1..4 inspect, 5..8 decode, in JPEG, PNG, WebP, GIF order.
  (func $readerPlan (export "readerPlan") (param $kind i32) (param $inspect i32)
    (param $trim i32) (param $up i32) (param $target i32) (param $grid i32)
    (result i32 i32 i32)
    (local $reduce i32)
    (if (i32.ne (global.get $reader) (i32.const -1)) (then unreachable))
    (if (i32.or (i32.gt_u (i32.sub (local.get $kind) (i32.const 1)) (i32.const 4))
      (i32.eq (local.get $kind) (i32.const 4))) (then unreachable))
    (global.set $reader (i32.add (call $minU (local.get $kind) (i32.const 4))
      (select (i32.const 0) (i32.const 4) (local.get $inspect))))
    (local.set $reduce (i32.eqz (i32.or (local.get $trim) (local.get $up))))
    (global.get $reader) (local.get $reduce)
    (i32.or (local.get $inspect) (i32.or (local.get $grid) (i32.and (local.get $reduce) (local.get $target)))))

  ;; 0 already rendered, 1 apply metadata, 2 materialized canvas, 3 oriented info.
  (func $readerFinish (export "readerFinish") (param $action i32) (param $grid i32) (param $orientation i32)
    (param $w i32) (param $h i32) (result i32 i32 i32)
    (if (i32.or (i32.ne (global.get $reader) (local.get $action))
      (i32.gt_u (i32.sub (local.get $action) (i32.const 1)) (i32.const 7))) (then unreachable))
    (global.set $reader (i32.const -2))
    (if (i32.le_u (local.get $action) (i32.const 4))
      (then
        (if (i32.ge_u (local.get $orientation) (i32.const 5))
          (then (return (i32.const 3) (local.get $h) (local.get $w))))
        (return (i32.const 3) (local.get $w) (local.get $h))))
    (if (i32.or (i32.eq (local.get $action) (i32.const 8)) (i32.eq (local.get $grid) (i32.const 2)))
      (then (return (i32.const 0) (local.get $w) (local.get $h))))
    (i32.add (i32.const 1) (local.get $grid)) (local.get $w) (local.get $h))

  ;; All codec reads from the stream window share this bounds check.
  (func $decStage (param $dst i32) (param $n i32)
    (if (i32.or (global.get $inReserved) (i32.gt_u (local.get $n) (global.get $inUsed)))
      (then unreachable))
    (memory.copy 0 $io (call $copySpan (local.get $dst) (call $inputHead) (local.get $n) (call $mainLimit) (call $ioLimit))))

  ;; Fixed-size records use the codec input scratch directly. No JS slice
  ;; survives this call, and a truncated record cannot advance the ring.
  (func (export "decoderTake") (param $n i32) (param $offset i32) (result i32)
    (local $p i32)
    (if (i32.or (i32.gt_u (local.get $offset) (i32.const 1))
      (i32.gt_u (local.get $n) (i32.const 768))) (then unreachable))
    (local.set $p (i32.add (global.get $input) (local.get $offset)))
    (call $decStage (local.get $p) (local.get $n))
    (call $inputDrop (local.get $n))
    (local.get $p))

  (func (export "decoderAnimated") (result i32)
    (call $decStage (global.get $inputPrefix) (i32.const 30))
    (call $webAnimated (global.get $inputPrefix)))

  ;; Non-consuming inspection. Return the exact lookahead still needed, or
  ;; zero with fileWidth/fileHeight set. Never read past a short VP8L header.
  (func $readerHeader (export "readerHeader") (result i32)
    (local $p i32) (local $n i32) (local $id i32) (local $size i32) (local $need i32)
    (local.set $p (global.get $inputPrefix))
    (local.set $n (global.get $inUsed))
    (if (i32.eq (global.get $reader) (i32.const 2)) (then
      (if (i32.lt_u (local.get $n) (i32.const 33)) (then (return (i32.const 33))))
      (call $decStage (local.get $p) (i32.const 33))
      (if (call $pngHeader (local.get $p)) (then unreachable))
      (return (i32.const 0))))
    (if (i32.eq (global.get $reader) (i32.const 4)) (then
      (if (i32.lt_u (local.get $n) (i32.const 13)) (then (return (i32.const 13))))
      (call $decStage (local.get $p) (i32.const 13))
      (call $gifScreen) drop drop (global.set $fileHeight) (global.set $fileWidth)
      (if (i32.lt_s (global.get $fileWidth) (i32.const 0)) (then unreachable))
      (return (i32.const 0))))
    (if (i32.ne (global.get $reader) (i32.const 3)) (then unreachable))
    (if (i32.lt_u (local.get $n) (i32.const 12)) (then (return (i32.const 12))))
    (call $decStage (local.get $p) (call $minU (local.get $n) (i32.const 30)))
    (local.set $size (call $riffSize (local.get $p)))
    (if (i32.eqz (local.get $size)) (then (return (i32.const -1))))
    (if (i32.gt_u (local.get $size) (i32.const 33554424)) (then (return (i32.const -2))))
    (if (i32.lt_u (local.get $size) (i32.const 12)) (then unreachable))
    (if (i32.lt_u (local.get $n) (i32.const 20)) (then (return (i32.const 20))))
    (call $webOpen (i32.sub (local.get $size) (i32.const 4)) (i32.const 0) (i32.const 1))
    (call $webPush (i32.add (local.get $p) (i32.const 12)) (i32.const 0) (i32.const 0))
    drop drop (local.set $size) (local.set $id)
    (local.set $need (select (i32.const 25) (i32.const 30) (i32.eq (local.get $id) (i32.const 5))))
    (if (i32.lt_u (local.get $n) (local.get $need)) (then (return (local.get $need))))
    ;; webPush uses offset 8 of the record as scratch. Restore the prefix.
    (call $decStage (local.get $p) (local.get $need))
    (local.set $p (i32.add (local.get $p) (i32.const 20)))
    (if (i32.eq (local.get $id) (i32.const 1))
      (then (call $webCanvas (local.get $p)) drop drop)
      (else
        (if (i32.gt_u (i32.sub (local.get $id) (i32.const 5)) (i32.const 1)) (then unreachable))
        (call $webFrame (local.get $p) (local.get $size) (i32.eq (local.get $id) (i32.const 5)))))
    (global.set $fileWidth (global.get $webW))
    (global.set $fileHeight (global.get $webH))
    (i32.const 0))

  (func $decoderGifBlocks (param $limit i32) (param $n i32) (result i32 i32)
    (local $consumed i32) (local $cost i32) (local $done i32)
    (if (i32.gt_u (local.get $n) (select (i32.const 65536) (i32.const 32768) (local.get $limit)))
      (then unreachable))
    (call $decStage (global.get $gifSubblocks) (local.get $n))
    (call $gifBlocksPush (local.get $limit) (local.get $n))
    (local.set $done) (local.set $cost) (local.set $consumed)
    (call $inputDrop (local.get $consumed))
    (local.get $cost) (local.get $done))

  ;; Collapse all non-consuming inspections onto one host stream adapter.
  ;; The reader lease still records the exact operation for readerFinish.
  (func $readerHost (export "readerHost") (param $kind i32) (param $inspect i32)
    (param $trim i32) (param $fit i32) (param $tw i32) (param $th i32) (param $grid i32)
    (result i32 i32 i32 i32 i32)
    (local $action i32) (local $reduce i32) (local $limit i32) (local $host i32)
    (call $readerPlan (local.get $kind) (local.get $inspect) (local.get $trim) (i32.eq (local.get $fit) (i32.const 1))
      (i32.ne (i32.or (local.get $tw) (local.get $th)) (i32.const 0)) (local.get $grid))
    (local.set $limit) (local.set $reduce) (local.set $action)
    (local.set $host (select (i32.sub (local.get $action) (i32.const 5))
      (i32.eq (local.get $action) (i32.const 1)) (i32.gt_u (local.get $action) (i32.const 4))))
    (if (i32.eq (local.get $action) (i32.const 4)) (then (local.set $limit (i32.const 2))))
    (local.get $action) (local.get $host) (local.get $limit) (local.get $reduce)
    (select (i32.const 4) (i32.const 0) (i32.eq (local.get $action) (i32.const 3))))
