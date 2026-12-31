  ;; The stream arena owns retained frames. Count = 0 for GIF until its trailer.
  ;; These registers survive calls to the still codecs between frames.
  (global $tlCount (mut i32) (i32.const 0))
  (global $tlIndex (export "timelineIndex") (mut i32) (i32.const 0))
  (global $tlW (mut i32) (i32.const 0))
  (global $tlH (mut i32) (i32.const 0))
  (global $tlPack (mut i32) (i32.const 0))
  (global $tlSeq (mut i32) (i32.const 0))
  (global $tlBytes (mut i32) (i32.const 0))
  (global $tlPng (mut i32) (i32.const 0))
  (global $tlLoop (mut i32) (i32.const 0))
  (global $tlTime (mut f64) (f64.const 0))

  (func $tlOpen (export "timelineOpen") (param $count i32) (param $pack i32)
    (global.set $tlCount (local.get $count))
    (global.set $tlIndex (i32.const 0))
    (global.set $tlPack (local.get $pack)))

  ;; Source descriptors outlive decoder scratch and transforms. Each
  ;; 32-byte slot holds the rectangle, compositing flags and exact duration.
  ;; The input ring and synthetic APNG payload end below this table.

  (func $tlSlot (param $index i32) (result i32)
    (if (i32.ge_u (local.get $index) (i32.const 256)) (then unreachable))
    (call $ioEnsure (i32.const 2))
    (i32.add (global.get $timelineRecords) (i32.shl (local.get $index) (i32.const 5))))

  (func $tlRecord (param $index i32) (param $ms f64) (param $w i32) (param $h i32)
    (param $x i32) (param $y i32) (param $dispose i32) (param $blend i32)
    (local $p i32)
    (local.set $p (call $tlSlot (local.get $index)))
    (i32.store $io (local.get $p) (local.get $w))
    (i32.store $io offset=4 (local.get $p) (local.get $h))
    (i32.store $io offset=8 (local.get $p) (local.get $x))
    (i32.store $io offset=12 (local.get $p) (local.get $y))
    (i32.store $io offset=16 (local.get $p) (local.get $dispose))
    (i32.store $io offset=20 (local.get $p) (local.get $blend))
    (f64.store $io offset=24 (local.get $p) (local.get $ms)))

  ;; Only advance after timelineAccept. Read the following descriptor to
  ;; decide if the current canvas can be handed off without a snapshot.
  (func $tlCursor (export "timelineCursor") (param $w i32) (param $h i32) (param $bg i32)
    (result i32 f64 i32 i32 i32 i32 i32)
    (local $p i32) (local $q i32) (local $fw i32) (local $fh i32)
    (local $blend i32) (local $dispose i32) (local $mode i32) (local $next i32)
    (if (i32.ge_u (global.get $tlIndex) (global.get $tlCount))
      (then (return (i32.const -1) (f64.const 0) (i32.const 0) (i32.const 0)
        (i32.const 0) (i32.const 0) (i32.const 0))))
    (local.set $p (call $tlSlot (global.get $tlIndex)))
    (local.set $next (i32.add (global.get $tlIndex) (i32.const 1)))
    (local.set $q (if (result i32) (i32.lt_u (local.get $next) (global.get $tlCount))
      (then (call $tlSlot (local.get $next))) (else (local.get $p))))
    (local.set $fw (i32.load $io (local.get $p)))
    (local.set $fh (i32.load $io offset=4 (local.get $p)))
    (local.set $dispose (i32.load $io offset=16 (local.get $p)))
    (local.set $blend (i32.load $io offset=20 (local.get $p)))
    (local.set $mode (call $framePlan (local.get $w) (local.get $h) (local.get $fw) (local.get $fh)
      (local.get $blend) (local.get $dispose)
      (select (i32.load $io (local.get $q)) (i32.const 0) (i32.ne (local.get $p) (local.get $q)))
      (i32.load $io offset=4 (local.get $q)) (i32.load $io offset=20 (local.get $q))
      (i32.load $io offset=16 (local.get $q))))
    (global.get $tlIndex) (f64.load $io offset=24 (local.get $p)) (local.get $mode)
    (call $rxBytes (local.get $w) (local.get $h))
    (if (result i32 i32 i32) (local.get $mode)
      (then (i32.const 0) (i32.const 0) (i32.const 0))
      (else (call $frameOpen (local.get $w) (local.get $h)
        (i32.load $io offset=8 (local.get $p)) (i32.load $io offset=12 (local.get $p))
        (local.get $fw) (local.get $fh) (local.get $blend) (local.get $dispose)
        (local.get $bg) (i32.eqz (global.get $tlIndex))))))

  (func $timelineFormat (param $kind i32) (param $loop f64) (result i32)
    (local $mode i32)
    (local.set $mode (call $animationMode (local.get $kind)))
    (if (i32.eqz (local.get $mode)) (then (return (i32.const 0))))
    (if (i32.or (f64.ne (local.get $loop) (f64.trunc (local.get $loop)))
      (i32.or (f64.lt (local.get $loop) (f64.const 0))
        (f64.gt (local.get $loop) (select (f64.const 4294967295) (f64.const 65535)
          (i32.eq (local.get $mode) (i32.const 1)))))) (then (return (i32.const -1))))
    (local.get $mode))

  (func (export "timelineAccept") (param $w i32) (param $h i32) (result i32)
    (if (global.get $tlIndex)
      (then
        (if (i32.or (i32.ne (local.get $w) (global.get $tlW)) (i32.ne (local.get $h) (global.get $tlH)))
          (then (return (i32.const -1)))))
      (else
        (global.set $tlW (local.get $w))
        (global.set $tlH (local.get $h))))
    (global.set $tlIndex (i32.add (global.get $tlIndex) (i32.const 1)))
    (if (i32.eqz (call $frameBudget (local.get $w) (local.get $h)
      (call $maxU (global.get $tlIndex) (global.get $tlCount)))) (then (return (i32.const -2))))
    (global.get $tlPack))

  (global $tlPhase (mut i32) (i32.const 0))
  (global $tlBackground (mut i32) (i32.const 0))
  (func $timelineWrite (param $w i32) (param $h i32) (param $count i32)
    (param $png i32) (param $loop i32)
    (call $tlOpen (local.get $count) (i32.const 0))
    (global.set $tlW (local.get $w))
    (global.set $tlH (local.get $h))
    (global.set $tlPng (local.get $png))
    (global.set $tlBackground (i32.load (global.get $packetPrefix)))
    (global.set $tlPhase (select (i32.const 2) (i32.const 0) (local.get $png)))
    (global.set $tlLoop (local.get $loop))
    (global.set $tlTime (f64.const 0))
    (global.set $tlSeq (i32.const 0))
    (global.set $tlBytes (i32.const 0)))

  ;; -1 measure a frame, -2 encode one, positive values publish a
  ;; control span. No scratch pointer survives a host suspension.
  (func $timelineNext (param $size i32) (result i32)
    (if (i32.eqz (global.get $tlPhase)) (then
      (global.set $tlPhase (i32.const 1))
      (return (i32.const -1))))
    (if (i32.eq (global.get $tlPhase) (i32.const 1)) (then
      (global.set $tlBytes (i32.add (global.get $tlBytes) (local.get $size)))
      (global.set $tlIndex (i32.add (global.get $tlIndex) (i32.const 1)))
      (if (i32.lt_u (global.get $tlIndex) (global.get $tlCount)) (then (return (i32.const -1))))
      (global.set $tlIndex (i32.const 0))
      (i32.store (global.get $packetPrefix) (global.get $tlBackground))
      (global.set $tlPhase (i32.const 2))))
    (if (i32.eq (global.get $tlPhase) (i32.const 2)) (then
      (global.set $tlPhase (select (i32.const 3) (i32.const 4) (global.get $tlPng)))
      (global.set $writePtr (global.get $packetPrefix))
      (return (call $tlPrefix))))
    (if (i32.eq (global.get $tlPhase) (i32.const 3)) (then
      (global.set $tlPhase (i32.const 4))
      (return (call $tlHeader))))
    (if (i32.eq (global.get $tlPhase) (i32.const 4)) (then
      (if (i32.lt_u (global.get $tlIndex) (global.get $tlCount)) (then (return (i32.const -2))))
      (global.set $tlPhase (i32.const 5))
      (if (global.get $tlPng) (then
        (return (call $writeSmallChunk (i32.const 0x444e4549) (global.get $packetPrefix) (i32.const 0)))))))
    (i32.const 0))

  (func $tlPrefix (result i32)
    (if (global.get $tlPng) (then
      (call $crcInit)
      (call $pngPrefix (global.get $packetPrefix) (global.get $tlW) (global.get $tlH) (i32.const 8) (i32.const 6) (i32.const 0))
      (return (i32.const 33))))
    (call $webAnimPrefix (global.get $packetPrefix) (global.get $tlW) (global.get $tlH)
      (global.get $tlLoop) (global.get $tlCount) (global.get $tlBytes))
    (i32.const 44))

  (func $tlHeader (result i32)
    (call $pairBE (global.get $packetPrefix) (global.get $tlCount) (global.get $tlLoop))
    (call $writeSmallChunk (i32.const 0x4c546361) (global.get $packetPrefix) (i32.const 8)))

  (func $tlSequence (result i32)
    (global.get $tlSeq)
    (global.set $tlSeq (i32.add (global.get $tlSeq) (i32.const 1))))

  (func (export "timelineControl") (param $ms f64) (param $size i32) (result i32)
    (if (i32.eqz (i32.and (f64.ge (local.get $ms) (f64.const 0))
        (f64.le (local.get $ms) (select (f64.const 65535000) (f64.const 16777215) (global.get $tlPng)))))
      (then (return (i32.const 0))))
    (global.set $tlIndex (i32.add (global.get $tlIndex) (i32.const 1)))
    (if (global.get $tlPng) (then
      (call $crcInit)
      (call $pngControl (global.get $packetPrefix) (call $tlSequence) (global.get $tlW) (global.get $tlH) (local.get $ms))
      (return (call $writeSmallChunk (i32.const 0x4c546366) (global.get $packetPrefix) (i32.const 26)))))
    (global.set $writePtr (global.get $packetPrefix))
    (call $webControl (global.get $packetPrefix) (global.get $tlW) (global.get $tlH)
      (global.get $tlTime) (local.get $ms) (local.get $size))
    (global.set $tlTime (f64.add (global.get $tlTime) (local.get $ms)))
    (i32.const 24))

  ;; The extra sequence field fits before the payload, so deflate writes
  ;; exactly once and the CRC covers the final tag, sequence and data.
  (func $tlFdat (param $n i32) (result i32)
    ;; A sequence number precedes the compressed payload and a CRC follows.
    (if (i32.gt_u (local.get $n) (call $mainLimit)) (then unreachable))
    (call $requireSpan (i32.const 32756) (i32.add (local.get $n) (i32.const 16)) (call $mainLimit))
    (global.set $writePtr (i32.const 32756))
    (i32.store (global.get $framePrefix) (call $network32 (i32.add (local.get $n) (i32.const 4))))
    (i32.store (global.get $frameTag) (i32.const 0x54416466))
    (i32.store (global.get $frameSequence) (call $network32 (call $tlSequence)))
    (i32.store offset=32768 (local.get $n) (call $network32
      (call $fileCrc (i32.const 32760) (i32.add (local.get $n) (i32.const 8)))))
    (i32.add (local.get $n) (i32.const 16)))

  ;; Large frames arrive precompressed from an independent band writer.
  (func (export "sequenceBuffer") (param $n i32) (result i32)
    (if (i32.ne (global.get $seqMode) (i32.const 1)) (then (return (i32.const 0))))
    (call $prepare (local.get $n))
    (i32.const 32760))

  (func (export "timelinePart") (param $length i32) (result i32)
    (if (i32.lt_u (local.get $length) (i32.const 12)) (then unreachable))
    (if (i32.eqz (call $isIdat (i32.const 32760))) (then (return (i32.const 0))))
    (if (i32.eq (global.get $tlIndex) (i32.const 1)) (then (return (i32.const -1))))
    (call $tlFdat (i32.sub (local.get $length) (i32.const 12))))

  ;; A frame fits inline or is composed against the affected canvas rows.
  ;; The host snapshots visible pixels before disposal updates the canvas.
  (global $fcWidth (mut i32) (i32.const 0))
  (global $fcHeight (mut i32) (i32.const 0))
  (global $fcX (mut i32) (i32.const 0))
  (global $fcY (mut i32) (i32.const 0))
  (global $fcW (mut i32) (i32.const 0))
  (global $fcH (mut i32) (i32.const 0))
  (global $fcBlend (mut i32) (i32.const 0))
  (global $fcDispose (mut i32) (i32.const 0))
  (global $fcColor (mut i32) (i32.const 0))
  (global $fcFirst (mut i32) (i32.const 0))
  (global $fcLarge (mut i32) (i32.const 0))
  (global $fcRow (mut i32) (i32.const 0))
  (global $fcRows (mut i32) (i32.const 0))
  (global $fcSrc (mut i32) (i32.const 0))
  (func $frameOpen (export "frameOpen") (param $width i32) (param $height i32) (param $x i32) (param $y i32)
    (param $w i32) (param $h i32) (param $blend i32) (param $dispose i32) (param $color i32)
    (param $first i32) (result i32 i32 i32)
    (global.set $fcWidth (local.get $width))
    (global.set $fcHeight (local.get $height))
    (global.set $fcX (local.get $x))
    (global.set $fcY (local.get $y))
    (global.set $fcW (local.get $w))
    (global.set $fcH (local.get $h))
    (global.set $fcBlend (local.get $blend))
    (global.set $fcDispose (local.get $dispose))
    (global.set $fcColor (local.get $color))
    (global.set $fcFirst (local.get $first))
    (global.set $fcState (i32.const 0))
    (global.set $fcRow (i32.const 0))
    (global.set $fcLarge (call $largeRaster (local.get $width) (local.get $height)))
    (select (select (i32.const 1) (i32.const 2) (local.get $first)) (i32.const 0) (global.get $fcLarge))
    (if (result i32 i32) (i32.and (local.get $first) (i32.ne (local.get $dispose) (i32.const 2)))
      (then (call $rxBytes (local.get $width) (local.get $y))
        (call $rxBytes (local.get $width) (i32.add (local.get $y) (local.get $h))))
      (else (i32.const 0) (call $rxBytes (local.get $width) (local.get $height)))))

  (func $frameNext (result i32 i32 i32 i32)
    (local $offset i32) (local $len i32) (local $from i32) (local $n i32)
    (if (i32.ge_u (global.get $fcRow) (global.get $fcH)) (then
      (return (i32.const 0) (i32.const 0) (i32.const 0) (i32.const 0))))
    (if (global.get $fcLarge)
      (then
        (call $frameWindow (global.get $fcWidth) (global.get $fcW) (global.get $fcH)
          (global.get $fcY) (global.get $fcRow))
        (local.set $n) (local.set $from) (local.set $len) (local.set $offset) (global.set $fcRows))
      (else
        (global.set $fcRows (global.get $fcH))
        (local.set $len (i32.shl (i32.mul (global.get $fcWidth) (global.get $fcHeight)) (i32.const 2)))
        (local.set $n (i32.shl (i32.mul (global.get $fcW) (global.get $fcH)) (i32.const 2)))))
    (global.set $fcRow (i32.add (global.get $fcRow) (global.get $fcRows)))
    (global.set $fcSrc (i32.add (global.get $input) (local.get $len)))
    (call $mmReserve (global.get $fcSrc) (i32.add (local.get $n) (i32.const 64)))
    (local.get $offset) (local.get $len) (local.get $from) (local.get $n))

  (func $fcTop (result i32)
    (select (i32.const 0) (global.get $fcY) (global.get $fcLarge)))

  (func $framePlace
    (call $place (global.get $input) (global.get $fcSrc) (global.get $fcWidth)
      (select (global.get $fcRows) (global.get $fcHeight) (global.get $fcLarge))
      (global.get $fcX) (call $fcTop) (global.get $fcW) (global.get $fcRows)
      (global.get $fcBlend) (global.get $fcFirst) (global.get $fcColor)))

  (func $frameDispose (result i32)
    (if (i32.eq (global.get $fcDispose) (i32.const 1))
      (then (call $disposeRect (global.get $fcWidth) (global.get $fcX) (call $fcTop)
        (global.get $fcW) (global.get $fcRows) (global.get $fcColor))))
    (i32.ne (global.get $fcDispose) (i32.const 2)))

  ;; The host copies a repeated pattern from an idle input or GIF LZW
  ;; window. A zero pointer requests a fresh scratch reservation.
  (func (export "solidSpan") (param $ptr i32) (param $bytes i32) (param $color i32) (result i32 i32)
    (local.set $bytes (call $minU (local.get $bytes) (i32.const 65536)))
    (if (i32.eqz (local.get $ptr)) (then
      (call $prepare (local.get $bytes))
      (local.set $ptr (global.get $input))))
    (if (i32.or (i32.eqz (local.get $bytes)) (i32.and (local.get $bytes) (i32.const 3))) (then unreachable))
    (call $clearRect (local.get $ptr) (i32.shr_u (local.get $bytes) (i32.const 2))
      (i32.const 1) (local.get $bytes) (local.get $color))
    (local.get $ptr) (local.get $bytes))

  ;; Frame transfers share the GIF buffer protocol. A read/write pair can
  ;; target separate host arrays even when disposal restores the original.
  (global $fcState (mut i32) (i32.const 0))
  (global $fcOffset (mut i32) (i32.const 0))
  (global $fcBytes (mut i32) (i32.const 0))
  (global $fcFrom (mut i32) (i32.const 0))
  (global $fcSize (mut i32) (i32.const 0))
  (func (export "frameTransfer") (result i32 i32 i32 i32)
    (if (i32.eq (global.get $fcState) (i32.const 3)) (then
      (global.set $fcState (i32.const 0))
      (if (call $frameDispose) (then
        (return (i32.const 3) (global.get $input) (global.get $fcOffset) (global.get $fcBytes))))))
    (if (i32.eqz (global.get $fcState)) (then
      (call $frameNext)
      (global.set $fcSize) (global.set $fcFrom) (global.set $fcBytes) (global.set $fcOffset)
      (if (i32.eqz (global.get $fcBytes)) (then
        (return (i32.const 0) (i32.const 0) (i32.const 0) (i32.const 0))))
      (global.set $fcState (i32.const 1))
      (if (i32.eqz (global.get $fcFirst)) (then
        (return (i32.const 1) (global.get $input) (global.get $fcOffset) (global.get $fcBytes))))))
    (if (i32.eq (global.get $fcState) (i32.const 1)) (then
      (global.set $fcState (i32.const 2))
      (return (i32.const 4) (global.get $fcSrc) (global.get $fcFrom) (global.get $fcSize))))
    (call $framePlace)
    (global.set $fcState (i32.const 3))
    (select (i32.const 2) (i32.const 5) (global.get $fcLarge))
    (global.get $input) (global.get $fcOffset) (global.get $fcBytes))

  ;; GIF, APNG and animated WebP share one output iterator. All control
  ;; spans are borrowed until the next request, including GIF sub-blocks.
  (global $seqMode (mut i32) (i32.const 0))
  (func $seqChannel (param $v f64) (result i32)
    (if (i32.or (f64.ne (local.get $v) (f64.trunc (local.get $v)))
        (i32.or (f64.lt (local.get $v) (f64.const 0)) (f64.gt (local.get $v) (f64.const 255))))
      (then (return (i32.const -1))))
    (i32.trunc_f64_u (local.get $v)))

  (func (export "sequenceDuration") (param $provided i32) (param $v f64) (result f64)
    (select (local.get $v) (f64.const 100) (local.get $provided)))

  (func (export "sequenceOpen") (param $kind i32) (param $w i32) (param $h i32)
    (param $count i32) (param $loop f64) (param $animated i32) (param $r f64) (param $g f64) (param $b f64) (param $a f64)
    (result i32)
    (local $red i32) (local $green i32) (local $blue i32) (local $alpha i32)
    (global.set $seqMode (call $timelineFormat (local.get $kind) (local.get $loop)))
    (if (i32.lt_s (global.get $seqMode) (i32.const 0)) (then (return (i32.const -1))))
    (if (i32.eqz (global.get $seqMode)) (then
      (if (f64.gt (local.get $loop) (f64.const 65536)) (then (return (i32.const -2))))
      (call $gifOpen (local.get $w) (local.get $h) (i32.trunc_sat_f64_u (local.get $loop))
        (local.get $animated) (local.get $count))
      (return (i32.const 0))))
    (if (i32.ne (global.get $seqMode) (i32.const 1)) (then
      (local.set $red (call $seqChannel (local.get $r)))
      (local.set $green (call $seqChannel (local.get $g)))
      (local.set $blue (call $seqChannel (local.get $b)))
      (local.set $alpha (call $seqChannel (local.get $a)))
      (if (i32.lt_s (i32.or (i32.or (local.get $red) (local.get $green))
          (i32.or (local.get $blue) (local.get $alpha))) (i32.const 0))
        (then (return (i32.const -1))))
      (i32.store (global.get $packetPrefix) (call $rgbaPixel (local.get $red) (local.get $green)
        (local.get $blue) (local.get $alpha)))))
    (call $timelineWrite (local.get $w) (local.get $h) (local.get $count)
      (i32.eq (global.get $seqMode) (i32.const 1)) (i32.trunc_f64_u (local.get $loop)))
    (i32.const 0))

  ;; Positive byte count, -1 measure, -2 encode, -3 duration error, -4 upload, -5 read duration.
  (func (export "sequenceNext") (param $size i32) (param $ms f64) (result i32 i32 i32 i32)
    (local $n i32)
    (if (global.get $seqMode) (then
      (return (call $timelineNext (local.get $size)) (i32.const 0) (i32.const 0) (i32.const 0))))
    (local.set $n (call $gifNext (select (local.get $ms) (f64.const 0) (global.get $gwAnimated))))
    (if (i32.eq (local.get $n) (i32.const -1)) (then
      (return (i32.const -5) (i32.const 0) (i32.const 0) (i32.const 0))))
    (if (i32.lt_s (local.get $n) (i32.const -3)) (then
      (return (i32.const -4) (global.get $gifFramedBytes) (global.get $gwPos)
        (i32.sub (global.get $gwPos) (i32.add (local.get $n) (i32.const 4))))))
    (local.get $n) (i32.const 0) (i32.const 0) (i32.const 0))
