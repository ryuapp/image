  ;; Fixed fields and IDAT are written directly into bounded windows.
  ;; Positive = input request at pngInput, zero = IEND drained.
  ;; Events: -1 header, -2 charge a record, -3..-12 ancillary, -13 rows.
  (global $piPtr (export "pngInput") (mut i32) (i32.const 0))
  (global $piBytes (export "pngBytes") (mut i32) (i32.const 0))
  (global $piPhase (mut i32) (i32.const 0))
  (global $piNeed (mut i32) (i32.const 0))
  (global $piLeft (mut i32) (i32.const 0))
  (global $piKind (mut i32) (i32.const 0))
  (global $piCrc (mut i32) (i32.const 0))
  (global $piBase (mut i32) (i32.const 0))

  (func $piRequest (param $state i32) (param $ptr i32) (param $n i32) (result i32)
    ;; Zero means completion to pngDrive, never a refill.
    (if (i32.eqz (local.get $n)) (then unreachable))
    (global.set $piPhase (local.get $state))
    (global.set $piPtr (local.get $ptr))
    (global.set $piBase (local.get $ptr))
    (global.set $piNeed (local.get $n))
    (local.get $n))

  (func $pngOpen (export "pngOpen") (result i32)
    (call $inflateStart)
    (call $piRequest (i32.const 1) (global.get $input) (i32.const 33)))

  (func $piPayload (result i32) (local $n i32) (local $p i32)
    (local.set $n (global.get $piLeft))
    (if (i32.ge_u (global.get $piKind) (i32.const 3)) (then
      ;; Large ancillary data must not overlap a partially decoded row.
      (local.set $p (select (global.get $pngChunkScratch) (global.get $pngLargePayload) (i32.le_u (local.get $n) (i32.const 2016))))
      (call $mmReserve (local.get $p) (local.get $n))
      (if (i32.eqz (local.get $n)) (then
        (global.set $piPhase (i32.const 6)) (global.set $piBytes (i32.const 0))
        (return (i32.sub (i32.const 0) (global.get $piKind)))))
      (return (call $piRequest (i32.const 5) (local.get $p) (local.get $n)))))
    (if (i32.eqz (local.get $n)) (then
      (return (call $piRequest (i32.const 7) (global.get $pngChunkScratch) (i32.const 4)))))
    (if (i32.eqz (global.get $piKind)) (then
      (return (call $piRequest (i32.const 5) (global.get $zOut) (call $minU (local.get $n) (i32.const 131072))))))
    (local.set $n (call $minU (local.get $n) (i32.sub (i32.const 131072) (global.get $zKeep))))
    (if (i32.eqz (local.get $n)) (then unreachable))
    (call $piRequest (i32.const 5) (i32.add (global.get $zInput) (global.get $zKeep))
      (call $minU (local.get $n) (i32.const 32768))))

  (func $piInflate (param $n i32) (param $final i32) (result i32)
    (local.set $n (call $inflateStep (i32.add (global.get $zKeep) (local.get $n)) (local.get $final)))
    (global.set $piPhase (select
      (select (i32.const 9) (i32.const 8) (local.get $final))
      (select (i32.const 10) (i32.const 4) (local.get $final))
      (i32.ge_u (local.get $n) (i32.const 65536))))
    (if (local.get $n) (then
      (global.set $piBytes (local.get $n))
      (return (i32.const -13))))
    (if (local.get $final) (then (return (i32.const 0))))
    (call $piPayload))

  (func $pngPush (export "pngPush") (param $n i32) (result i32)
    (local $phase i32) (local $p i32)
    (if (i32.gt_u (local.get $n) (global.get $piNeed)) (then unreachable))
    (global.set $piNeed (i32.sub (global.get $piNeed) (local.get $n)))
    (global.set $piPtr (i32.add (global.get $piPtr) (local.get $n)))
    (if (global.get $piNeed) (then (return (global.get $piNeed))))
    (local.set $phase (global.get $piPhase))
    (local.set $p (global.get $piBase))
    (if (i32.eq (local.get $phase) (i32.const 1)) (then
      (if (call $pngHeader (local.get $p)) (then unreachable))
      (global.set $piPhase (i32.const 2)) (return (i32.const -1))))
    (if (i32.eq (local.get $phase) (i32.const 2)) (then
      (drop (call $piRequest (i32.const 3) (global.get $pngChunkScratch) (i32.const 8)))
      (return (i32.const -2))))
    (if (i32.eq (local.get $phase) (i32.const 3)) (then
      (global.set $piKind (call $pngRecord (local.get $p)))
      (global.set $piLeft (global.get $pngLength))
      (global.set $piCrc (call $crcUpdate (i32.const -1) (global.get $pngChunkTag) (i32.const 4)))
      (return (call $piPayload))))
    (if (i32.eq (local.get $phase) (i32.const 4)) (then (return (call $piPayload))))
    (if (i32.eq (local.get $phase) (i32.const 5)) (then
      (local.set $n (i32.sub (global.get $piPtr) (local.get $p)))
      (global.set $piLeft (i32.sub (global.get $piLeft) (local.get $n)))
      (global.set $piCrc (call $crcUpdate (global.get $piCrc) (local.get $p) (local.get $n)))
      (if (i32.eq (global.get $piKind) (i32.const 1)) (then
        (return (call $piInflate (local.get $n) (i32.const 0)))))
      (if (i32.eqz (global.get $piKind)) (then (return (call $piPayload))))
      (global.set $piPtr (local.get $p)) (global.set $piBytes (local.get $n))
      (global.set $piPhase (i32.const 6))
      (return (i32.sub (i32.const 0) (global.get $piKind)))))
    (if (i32.eq (local.get $phase) (i32.const 6)) (then
      (return (call $piRequest (i32.const 7) (global.get $pngChunkScratch) (i32.const 4)))))
    (if (i32.eq (local.get $phase) (i32.const 7)) (then
      (if (i32.ne (i32.xor (global.get $piCrc) (i32.const -1)) (call $read32be (local.get $p))) (then unreachable))
      (if (i32.eq (global.get $piKind) (i32.const 2)) (then
        (return (call $piInflate (i32.const 0) (i32.const 1)))))
      (drop (call $piRequest (i32.const 3) (global.get $pngChunkScratch) (i32.const 8)))
      (return (i32.const -2))))
    (if (i32.eq (local.get $phase) (i32.const 8)) (then (return (call $piInflate (i32.const 0) (i32.const 0)))))
    (if (i32.eq (local.get $phase) (i32.const 9)) (then (return (call $piInflate (i32.const 0) (i32.const 1)))))
    (i32.const 0))
