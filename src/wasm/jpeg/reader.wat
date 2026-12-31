  ;; One marker at a time. The input ring retains lookahead, so
  ;; inspection may stop at SOF without consuming the following segment.
  (global $jrMarker (mut i32) (i32.const 0))
  (global $jrPhase (mut i32) (i32.const 0))
  (global $jrLength (export "jpegLength") (mut i32) (i32.const 0))
  (global $jrScans (mut i32) (i32.const 0))
  (global $jrValue (mut i32) (i32.const 0))
  (export "jpegAdobe" (global $jfAdobe))
  (export "jpegInterval" (global $jfInterval))

  (func $jpegOpen (export "jpegOpen") (param $mask i32) (param $adobe i32) (param $restart i32)
    (call $jfStart)
    (global.set $jbTiles (i32.const 0))
    (global.set $jbWindowRows (i32.const 0))
    (global.set $jrStep (i32.const 0)) (global.set $jrBands (i32.const 0))
    (global.set $jrLive (i32.const 0)) (global.set $jrProfiles (i32.const 0))
    (global.set $jrPhase (i32.const 0))
    (global.set $jfTables (local.get $mask))
    (global.set $jfAdobe (local.get $adobe))
    (global.set $jfInterval (local.get $restart))
    (global.set $jrScans (i32.const 0))
    (call $mmReserve (global.get $jpegMarkerBytes) (i32.const 65536)))

  ;; A run of FF bytes may span any number of transport windows.
  (func $jpegMark (param $n i32) (param $first i32) (result i32)
    (local $i i32)
    (if (i32.gt_u (i32.sub (local.get $n) (i32.const 1)) (i32.const 4095)) (then unreachable))
    (local.set $i (call $jpegFill (local.get $n)))
    (if (i32.and (local.get $first) (i32.eqz (local.get $i))) (then unreachable))
    (if (i32.eq (local.get $i) (local.get $n)) (then
      (global.set $jrMarker (i32.const 256)) (return (local.get $n))))
    (global.set $jrMarker (call $jpegAction (i32.add (global.get $jpegMarkerBytes) (local.get $i))))
    (i32.add (local.get $i) (i32.const 1)))

  (func $jrTables (param $m i32) (result i32)
    (i32.or (i32.eq (local.get $m) (i32.const 196)) (i32.eq (local.get $m) (i32.const 219))))

  (func $jpegRequest (result i32 i32)
    (local $n i32)
    (local.set $n (call $read16be (global.get $jpegMarkerBytes)))
    (if (i32.lt_u (local.get $n) (i32.const 2)) (then unreachable))
    (local.set $n (i32.sub (local.get $n) (i32.const 2)))
    (local.get $n) (select (local.get $n) (i32.const 0) (call $jrTables (global.get $jrMarker))))

  ;; 0 consumed, 1 frame, 2 Huffman tables changed, 3/4 buffered/direct
  ;; scan, 5/6 EXIF/ICC. Negative actions report unsupported DNL or a limit.
  (func $jpegPush (export "jpegPush") (param $m i32) (param $n i32) (result i32)
    (local $p i32) (local $v i32)
    (if (i32.gt_u (local.get $n) (i32.const 65533)) (then unreachable))
    (local.set $p (global.get $jpegMarkerBytes))
    (if (i32.le_u (i32.sub (local.get $m) (i32.const 192)) (i32.const 2)) (then
      (if (i32.or (global.get $jfCount) (i32.lt_u (local.get $n) (i32.const 3))) (then unreachable))
      (if (i32.eqz (call $jpegSof (global.get $jpegFrameFields) (local.get $m))) (then (return (i32.const -1))))
      (call $jfFrame (global.get $jpegFrameFields) (local.get $n) (local.get $m) (i32.const 0))
      (return (i32.const 1))))
    (if (call $jrTables (local.get $m)) (then
      (call $jpegSegment (local.get $m) (local.get $n))
      (return (select (i32.const 2) (i32.const 0) (i32.eq (local.get $m) (i32.const 196))))))
    (if (i32.eq (local.get $m) (i32.const 221)) (then
      (if (i32.ne (local.get $n) (i32.const 2)) (then unreachable))
      (global.set $jfInterval (call $read16be (local.get $p)))
      (return (i32.const 0))))
    (if (i32.eq (local.get $m) (i32.const 218)) (then
      (if (i32.eqz (global.get $jfCount)) (then unreachable))
      (global.set $jrScans (i32.add (global.get $jrScans) (i32.const 1)))
      (if (i32.gt_u (global.get $jrScans) (i32.const 128)) (then (return (i32.const -2))))
      (return (i32.add (i32.const 3) (call $jfScan (global.get $jpegScanFields) (local.get $n)
        (i32.sub (i32.const 0) (global.get $jfInterval)))))))
    (if (i32.and (i32.ne (local.get $m) (i32.const 238))
      (i32.gt_u (i32.sub (local.get $m) (i32.const 225)) (i32.const 1))) (then unreachable))
    (local.set $v (call $jpegApp (local.get $m) (local.get $n)))
    (if (i32.lt_s (local.get $v) (i32.const 0)) (then (return (i32.const 0))))
    (if (i32.eq (local.get $m) (i32.const 238)) (then
      (global.set $jfAdobe (local.get $v)) (return (i32.const 0))))
    (global.set $jrValue (local.get $v))
    (i32.sub (local.get $m) (i32.const 220)))

  ;; Resume a marker, length, or payload without borrowing a JS memory view.
  ;; 16+n requests n bytes of lookahead. 8 charges the table budget before
  ;; parsing its payload. 7 ends the image. Other actions come from jpegPush.
  (func $jpegRecord (param $pending i32) (result i32)
    (local $n i32) (local $cost i32)
    (if (i32.lt_u (global.get $jrPhase) (i32.const 2)) (then
      (loop $fill
        (local.set $n (select
          (call $minU (i32.const 4096) (i32.add (global.get $inUsed) (local.get $pending)))
          (i32.const 2) (global.get $jrPhase)))
        (if (i32.eqz (local.get $n)) (then (return (i32.const 17))))
        (if (i32.lt_u (global.get $inUsed) (local.get $n))
          (then (return (i32.add (i32.const 16) (local.get $n)))))
        (call $decStage (global.get $jpegMarkerBytes) (local.get $n))
        (local.set $n (call $jpegMark (local.get $n) (i32.eqz (global.get $jrPhase))))
        (if (i32.eqz (local.get $n)) (then unreachable))
        (call $inputDrop (local.get $n))
        (global.set $jrPhase (i32.const 1))
        (br_if $fill (i32.eq (global.get $jrMarker) (i32.const 256))))
      (if (i32.eq (global.get $jrMarker) (i32.const 217)) (then (return (i32.const 7))))
      (if (i32.lt_s (global.get $jrMarker) (i32.const 0)) (then (return (i32.const -3))))
      (global.set $jrPhase (i32.const 2))))
    (if (i32.eq (global.get $jrPhase) (i32.const 2)) (then
      (if (i32.lt_u (global.get $inUsed) (i32.const 2)) (then (return (i32.const 18))))
      (call $decStage (global.get $jpegMarkerBytes) (i32.const 2))
      (call $inputDrop (i32.const 2))
      (call $jpegRequest) (local.set $cost) (global.set $jrLength)
      (global.set $jrPhase (i32.const 3))
      (if (local.get $cost) (then (return (i32.const 8))))))
    (local.set $n (global.get $jrLength))
    (if (i32.lt_u (global.get $inUsed) (local.get $n))
      (then (return (i32.add (i32.const 16) (local.get $n)))))
    (global.set $jrPhase (i32.const 0))
    (if (i32.eqz (global.get $jrMarker)) (then
      (call $inputDrop (local.get $n)) (return (i32.const 0))))
    (call $decStage (global.get $jpegMarkerBytes) (local.get $n))
    (call $inputDrop (local.get $n))
    (local.set $n (call $jpegPush (global.get $jrMarker) (local.get $n)))
    (if (i32.eq (local.get $n) (i32.const 2)) (then
      (global.set $jbDirty (i32.const 1))
      (return (i32.const 0))))
    (local.get $n))

  (func $jpegWindowScan (param $resume i32) (result i32)
    (local $r i32)
    (call $decStage (global.get $input) (global.get $inUsed))
    (local.set $r (call $jpegContinue (global.get $inUsed) (local.get $resume)
      (i32.eq (global.get $inUsed) (i32.const 65536)) (i32.const 0)))
    (if (i32.eq (local.get $r) (i32.const -1)) (then unreachable))
    (call $inputDrop (select (local.get $r) (i32.xor (local.get $r) (i32.const -1))
      (i32.ge_s (local.get $r) (i32.const 0))))
    (i32.ge_s (local.get $r) (i32.const 0)))

  ;; Retain progressive entropy behind the live coefficient workspace.
  ;; Return the new tail, complemented while another window is needed.
  (func $jpegRetain (param $tail i32) (result i32)
    (local $r i32) (local $n i32) (local $end i32)
    (call $decStage (global.get $input) (global.get $inUsed))
    (local.set $r (call $jpegEntropy (global.get $inUsed)))
    (if (i32.eq (local.get $r) (i32.const -1)) (then unreachable))
    (local.set $n (select (local.get $r) (i32.xor (local.get $r) (i32.const -1))
      (i32.ge_s (local.get $r) (i32.const 0))))
    (if (i32.gt_u (local.get $tail) (i32.sub (i32.sub (global.get $memoryLimit)
      (i32.add (global.get $input) (i32.const 64))) (local.get $n))) (then (return (i32.const -1))))
    (local.set $end (i32.add (global.get $input) (i32.add (local.get $tail) (local.get $n))))
    ;; Claim every retained scan, even when it fits in the current page.
    ;; Keep the extra growth allowance only when more pages are needed.
    (call $reserve (select
      (call $minU (global.get $memoryLimit) (i32.add (local.get $end) (i32.const 524352)))
      (local.get $end) (i32.gt_u (local.get $end) (i32.shl (memory.size) (i32.const 16)))))
    (call $decStage (i32.add (global.get $input) (local.get $tail)) (local.get $n))
    (call $inputDrop (local.get $n))
    (local.set $tail (i32.add (local.get $tail) (local.get $n)))
    (select (local.get $tail) (i32.xor (local.get $tail) (i32.const -1)) (i32.ge_s (local.get $r) (i32.const 0))))

  ;; Entropy, table checkpoints and replay share a single continuation.
  ;; 0 charge, 1 marker, 2/3 first/resumed live scan, 4 ask for entropy,
  ;; 5 retain entropy, 6/7 start/drain a band source.
  (global $jrStep (mut i32) (i32.const 0))
  (global $jrBands (mut i32) (i32.const 0))
  (global $jrLive (mut i32) (i32.const 0))
  (global $jrProfiles (mut i32) (i32.const 0))

  (func $jpegStep (export "jpegStep") (param $pending i32) (result i32 i32 i32 i32)
    (local $state i32) (local $op i32) (local $p i32) (local $at i32) (local $n i32)
    (loop $advance
      (local.set $state (global.get $jrStep))
      (if (i32.eq (local.get $state) (i32.const 8)) (then
        (if (i32.lt_u (global.get $inUsed) (i32.const 2))
          (then (return (i32.const 9) (i32.const 2) (i32.const 0) (i32.const 0))))
        (call $decStage (global.get $jpegMarkerBytes) (i32.const 2))
        (if (i32.ne (call $identify (i32.const 2)) (i32.const 3)) (then unreachable))
        (call $inputDrop (i32.const 2))
        (global.set $jrStep (i32.const 0)) (br $advance)))
      (if (i32.eq (local.get $state) (i32.const 9)) (then
        (if (global.get $resumeExif) (then
          (local.set $n (global.get $resumeExif))
          (global.set $resumeExif (i32.const 0))
          (return (i32.const 5) (local.get $n) (i32.const 0) (i32.const 0))))
        (if (i32.lt_u (global.get $resumePart) (global.get $resumeEnd)) (then
          (local.set $p (global.get $resumePart))
          (call $jSpan (local.get $p) (i32.const 8))
          (if (i32.lt_u (i32.sub (global.get $resumeEnd) (local.get $p)) (i32.const 8)) (then unreachable))
          (local.set $n (i32.load offset=4 (local.get $p)))
          (if (i32.gt_u (local.get $n) (i32.sub (global.get $resumeEnd) (i32.add (local.get $p) (i32.const 8)))) (then unreachable))
          (global.set $resumePart (i32.add (i32.add (local.get $p) (i32.const 8)) (local.get $n)))
          (return (i32.const 6) (i32.add (local.get $p) (i32.const 8)) (i32.load (local.get $p)) (local.get $n))))
        (global.set $jrStep (i32.const 0))
        (return (call $jrHeader))))
      (if (i32.eqz (local.get $state)) (then
        (global.set $jrStep (i32.const 1))
        (return (i32.const 8) (i32.const 4) (i32.const 0) (i32.const 0))))
      (if (i32.eq (local.get $state) (i32.const 1)) (then
        (local.set $op (call $jpegRecord (local.get $pending)))
        (local.set $n (global.get $jrLength))
        (if (i32.ge_s (local.get $op) (i32.const 16)) (then
          (return (i32.const 9) (i32.sub (local.get $op) (i32.const 16)) (i32.const 0) (i32.const 0))))
        (if (i32.eq (local.get $op) (i32.const 8)) (then
          (return (i32.const 8) (local.get $n) (i32.const 0) (i32.const 0))))
        (global.set $jrStep (i32.const 0))
        (br_if $advance (i32.eqz (local.get $op)))
        (if (i32.eq (local.get $op) (i32.const 1)) (then (return (call $jrHeader))))
        (if (i32.eq (local.get $op) (i32.const 5)) (then
          (return (i32.const 5) (call $exifOrientation (global.get $input) (local.get $n))
            (i32.const 0) (i32.const 0))))
        (if (i32.eq (local.get $op) (i32.const 6)) (then
          (br_if $advance (i32.ge_u (global.get $jrProfiles) (i32.const 256)))
          (global.set $jrProfiles (i32.add (global.get $jrProfiles) (i32.const 1)))
          (return (i32.const 6) (i32.add (global.get $input) (i32.const 14)) (global.get $jrValue)
            (i32.sub (local.get $n) (i32.const 14)))))
        (if (i32.le_u (i32.sub (local.get $op) (i32.const 3)) (i32.const 1)) (then
          (if (i32.eqz (global.get $jrBands)) (then
            (global.set $jrStep (i32.const 2))
            (return (i32.const 10) (i32.const 65536) (i32.const 0) (i32.const 0))))
          (if (global.get $jrLive) (then unreachable))
          (if (i32.eq (local.get $op) (i32.const 3)) (then
            (global.set $jrStep (i32.const 4))
            (call $jpegSnapshot) (local.set $at) (local.set $p)
            (br_if $advance (i32.eqz (local.get $at)))
            (return (i32.const 11) (local.get $p) (local.get $at) (i32.const 0))))
          (global.set $jrLive (i32.const 1))))
        (if (i32.and (global.get $jrBands) (i32.or (i32.eq (local.get $op) (i32.const 4))
            (i32.and (i32.eq (local.get $op) (i32.const 7)) (i32.eqz (global.get $jrLive))))) (then
          (global.set $jrStep (i32.const 6))
          (return (i32.const 12) (call $rxBytes (global.get $jbOW) (global.get $jbOH)) (i32.const 0) (i32.const 0))))
        (if (i32.and (i32.eq (local.get $op) (i32.const 7)) (i32.eqz (global.get $jrBands)))
          (then (local.set $op (i32.const 15))))
        (return (local.get $op) (local.get $n) (global.get $jrMarker) (i32.const 0))))
      (if (i32.lt_u (local.get $state) (i32.const 4)) (then
        (global.set $jrStep (i32.const 0))
        (br_if $advance (call $jpegWindowScan (i32.eq (local.get $state) (i32.const 3))))
        (global.set $jrStep (i32.const 3))
        (return (i32.const 10) (i32.const 65536) (i32.const 0) (i32.const 0))))
      (if (i32.eq (local.get $state) (i32.const 5)) (then
        (local.set $op (call $jpegKeep))
        (if (i32.lt_s (local.get $op) (i32.const 0)) (then
          (return (i32.const -4) (i32.const 0) (i32.const 0) (i32.const 0))))
        (global.set $jrStep (i32.const 0))
        (br_if $advance (local.get $op))))
      (if (i32.le_u (local.get $state) (i32.const 5)) (then
        (global.set $jrStep (i32.const 5))
        (return (i32.const 10) (i32.const 65536) (i32.const 0) (i32.const 0))))
      (if (i32.eq (local.get $state) (i32.const 6)) (then
        (call $jpegDrainOpen (global.get $jrLive))
        (global.set $jrStep (i32.const 7))))
      (call $jpegDrain)
      (local.set $n) (local.set $at) (local.set $p) (local.set $op)
      (if (i32.eq (local.get $op) (i32.const 3)) (then
        (return (i32.const 10) (local.get $n) (i32.const 0) (i32.const 0))))
      (if (local.get $op) (then
        (return (i32.add (i32.const 12) (local.get $op)) (local.get $p) (local.get $at) (local.get $n))))
      (global.set $jrStep (i32.const 0))
      (br_if $advance (global.get $jrLive)))
    (i32.const 7) (i32.const 0) (i32.const 0) (i32.const 0))

  ;; info() can release its instance. Serialize SOF, the table bank and
  ;; the marker state together so the next instance needs just one upload.
  (func $jrSaveHeader (result i32)
    (local $p i32)
    (local.set $p (i32.add (global.get $jpegSavedHeader) (global.get $jrLength)))
    (call $mmReserve (local.get $p) (i32.const 21524))
    (i32.store (local.get $p) (global.get $jrMarker))
    (i32.store offset=4 (local.get $p) (global.get $jfTables))
    (i32.store offset=8 (local.get $p) (global.get $jfAdobe))
    (i32.store offset=12 (local.get $p) (global.get $jfInterval))
    (i32.store offset=21520 (local.get $p) (global.get $jrProfiles))
    (memory.copy (i32.add (local.get $p) (i32.const 16)) (global.get $jpegTableSnapshot) (i32.const 21504))
    (i32.add (global.get $jrLength) (i32.const 21524)))

  (func $jrBegin (export "jpegBegin") (param $size i32)
    (local $p i32)
    (if (i32.eqz (local.get $size)) (then
      (call $jpegOpen (i32.const 0) (i32.const -1) (i32.const 0))
      (global.set $jrStep (i32.const 8))
      (return)))
    ;; A paused inspection includes its optional ancillary records and an
    ;; eight-byte trailer. Replay the records before handing off the frame.
    (if (i32.lt_u (local.get $size) (i32.const 21532)) (then unreachable))
    (local.set $p (i32.add (global.get $input) (i32.sub (local.get $size) (i32.const 8))))
    (global.set $resumeEnd (local.get $p))
    (global.set $resumeExif (i32.load (local.get $p)))
    (local.set $size (i32.load offset=4 (local.get $p)))
    (global.set $resumePart (i32.add (global.get $input) (local.get $size)))
    (if (i32.gt_u (global.get $resumePart) (global.get $resumeEnd)) (then unreachable))
    (local.set $size (i32.sub (local.get $size) (i32.const 21524)))
    (if (i32.gt_u (local.get $size) (i32.const 65535)) (then unreachable))
    (local.set $p (i32.add (global.get $jpegSavedHeader) (local.get $size)))
    (call $jpegOpen (i32.load offset=4 (local.get $p)) (i32.load offset=8 (local.get $p))
      (i32.load offset=12 (local.get $p)))
    (global.set $jrProfiles (i32.load offset=21520 (local.get $p)))
    (global.set $jrStep (i32.const 9))
    (memory.copy (global.get $jpegTableSnapshot) (i32.add (local.get $p) (i32.const 16)) (i32.const 21504))
    (if (i32.ne (call $jpegPush (i32.load (local.get $p)) (local.get $size)) (i32.const 1))
      (then unreachable)))

  ;; SOF either suspends an inspection or asks the host for a row sink.
  (func $jrHeader (result i32 i32 i32 i32)
    (if (i32.eq (global.get $reader) (i32.const 1)) (then
      (return (i32.const 16) (call $jrSaveHeader) (global.get $fileWidth) (global.get $fileHeight))))
    (i32.const 1) (i32.eq (global.get $jfCount) (i32.const 4))
    (global.get $fileWidth) (global.get $fileHeight))
