  ;; Shared format ids: raw, JPEG, PNG, WebP, AVIF, GIF, JPEG XL.
  ;; The host owns stream handles. All writer decisions, including the
  ;; preflight for length-prefixed frames, are local to this instance.
  (global $outKind (mut i32) (i32.const 0))
  (global $encW (mut i32) (i32.const 0))
  (global $encH (mut i32) (i32.const 0))
  (global $encQ (mut f64) (f64.const 0))
  (global $encState (mut i32) (i32.const 0))

  ;; -1 upload, -2 save before mask, -3 restore, 1 ready, 2 draining.
  ;; Open can replace a measured animation frame without draining it.
  (func $writerReset
    (call $outReset)
    (global.set $encState (i32.const 0)))

  (func (export "writerOpen") (param $kind i32) (param $w i32) (param $h i32)
    (param $q f64) (param $packed i32) (param $ptr i32) (result i32)
    (local $bytes i32)
    (call $writerReset)
    (global.set $outKind (local.get $kind))
    (global.set $encW (local.get $w))
    (global.set $encH (local.get $h))
    (global.set $encQ (local.get $q))
    (if (local.get $packed) (then (return (call $writerReady (local.get $packed)))))
    (local.set $bytes (i32.shl (i32.mul (local.get $w) (local.get $h)) (i32.const 2)))
    (call $prepare (i32.add (local.get $bytes) (select
      (i32.add (global.get $pngGap) (local.get $h)) (i32.const 0) (i32.eq (local.get $kind) (i32.const 2)))))
    (if (i32.eqz (local.get $ptr)) (then
      (global.set $encState (i32.const -1))
      (return (i32.const -1))))
    (call $canvasInput (local.get $ptr) (local.get $bytes))
    (call $writerReady (i32.const 0)))

  (func $writerReady (param $packed i32) (result i32) (local $size i32)
    (global.set $encState (i32.const 1))
    (if (i32.eq (global.get $outKind) (i32.const 3)) (then
      (local.set $size (call $webBegin (global.get $encW) (global.get $encH)
        (local.get $packed) (global.get $encQ)))
      (if (i32.lt_s (local.get $size) (i32.const 0)) (then (global.set $encState (local.get $size))))))
    (local.get $size))

  (func (export "writerResume") (result i32)
    (if (i32.eq (global.get $encState) (i32.const -1)) (then (return (call $writerReady (i32.const 0)))))
    (if (i32.eq (global.get $encState) (i32.const -2)) (then
      (global.set $encState (i32.const -3))
      (return (call $webMeasureMask))))
    (if (i32.ne (global.get $encState) (i32.const -3)) (then unreachable))
    (global.set $encState (i32.const 1))
    (call $webColor))

  (func (export "writerFirst") (param $frame i32) (result i32)
    (if (i32.ne (global.get $encState) (i32.const 1)) (then unreachable))
    (global.set $encState (i32.const 2))
    (call $outPublish (call $writerBegin (global.get $encW) (global.get $encH) (global.get $encQ) (local.get $frame))))

  (func $writerBegin (param $w i32) (param $h i32) (param $q f64) (param $frame i32)
    (result i32) (local $n i32)
    (if (i32.eq (global.get $outKind) (i32.const 1)) (then
      (return (call $jpegBegin (local.get $w) (local.get $h) (local.get $h) (local.get $h)
        (local.get $q) (i32.const 0)))))
    (if (i32.eq (global.get $outKind) (i32.const 2)) (then
      (local.set $n (call $pngBegin (local.get $w) (local.get $h) (local.get $h) (local.get $h)
        (i32.eqz (local.get $frame))))
      (if (local.get $frame) (then
        ;; The timeline owns IHDR and IEND. Deflate flags stay per-frame.
        (global.set $writeLast (i32.const 0))
        (global.set $writeFdat (i32.gt_u (global.get $tlIndex) (i32.const 1)))
        (return (i32.const 0))))
      (return (local.get $n))))
    (if (i32.eq (global.get $outKind) (i32.const 3)) (then (return (call $webFirst (local.get $frame)))))
    (local.set $n (call $avifEncode (local.get $w) (local.get $h) (i32.trunc_sat_f64_s (local.get $q))))
    (if (i32.lt_s (local.get $n) (i32.const 0)) (then (return (local.get $n))))
    (global.set $writePtr (i32.add (global.get $input)
      (i32.shl (i32.mul (local.get $w) (local.get $h)) (i32.const 2))))
    (local.get $n))

  (func (export "writerPull") (result i32) (local $queued i32)
    (if (local.tee $queued (call $outNext)) (then (return (local.get $queued))))
    (if (i32.ne (global.get $encState) (i32.const 2)) (then (return (i32.const 0))))
    (local.set $queued (call $writerProduce))
    (if (i32.eqz (local.get $queued)) (then (global.set $encState (i32.const 0))))
    (call $outPublish (local.get $queued)))

  (func $writerProduce (result i32)
    (if (i32.eq (global.get $outKind) (i32.const 1)) (then (return (call $jpegPull))))
    (if (i32.eq (global.get $outKind) (i32.const 2)) (then (return (call $pngPull))))
    (if (i32.eq (global.get $outKind) (i32.const 3)) (then (return (call $webPull))))
    (i32.const 0))

  ;; Large canvases: 0 drains incrementally, 1 retains RIFF partitions,
  ;; 2 collects grid cells. GIF requires a full canvas.
  (func $stripMode (param $kind i32) (result i32)
    (select (i32.const 2) (i32.eq (local.get $kind) (i32.const 3))
      (i32.eq (local.get $kind) (i32.const 4))))

  ;; Animation writer actions: -1 unsupported, 0 raw frames, 1 chunked,
  ;; 2 length-prefixed. Validate loop bounds before coercing to i32.
  (func $animationMode (param $kind i32) (result i32)
    (if (i32.eq (local.get $kind) (i32.const 5)) (then (return (i32.const 0))))
    (select (i32.sub (local.get $kind) (i32.const 1)) (i32.const -1)
      (i32.lt_u (i32.sub (local.get $kind) (i32.const 2)) (i32.const 2))))

  ;; Normalize signature ids once, before suspending the stream for info().
  (func (export "inputKind") (result i32)
    (local $id i32) (local $n i32)
    (local.set $n (call $minU (global.get $inUsed) (i32.const 8)))
    (call $decStage (global.get $input) (local.get $n))
    (local.set $id (call $identify (local.get $n)))
    (if (i32.eqz (local.get $id)) (then (return (i32.const 0))))
    (if (i32.eq (local.get $id) (i32.const 3)) (then (return (i32.const 1))))
    (i32.add (local.get $id) (i32.const 1)))

  ;; Animation probes: none, APNG records, VP8X flags, GIF descriptors.
  (global $probeSeen (mut i32) (i32.const 0))
  (func (export "probeStart") (param $kind i32) (result i32 i32)
    (if (i32.eq (local.get $kind) (i32.const 2)) (then
      (call $crcInit)
      (call $pngStart)
      (global.set $arPhase (i32.const 0))
      (global.set $probeSeen (i32.const 0))))
    (i32.sub (call $minU (local.get $kind) (i32.const 4)) (i32.const 1))
    (select (i32.const 33) (i32.const 30) (i32.eq (local.get $kind) (i32.const 2))))

  ;; Probe actions: -1 invalid, 0 discard, 1 retain, 2 still, 3 animated.
  (func $probeRecord (export "probeRecord") (param $p i32) (result i32)
    (local $id i32) (local $bit i32) (local $required i32)
    (local.set $id (call $pngKind (local.get $p)))
    (if (i32.eq (local.get $id) (i32.const 1)) (then (return (i32.const 2))))
    (if (i32.eq (local.get $id) (i32.const 13)) (then (return (i32.const 3))))
    (if (i32.eq (local.get $id) (i32.const 2)) (then (return (i32.const -1))))
    (if (i32.ge_u (i32.sub (local.get $id) (i32.const 3)) (i32.const 10))
      (then (return (i32.const 0))))
    (local.set $required (i32.le_u (local.get $id) (i32.const 4)))
    (local.set $bit (i32.shl (i32.const 1) (local.get $id)))
    (if (i32.or (i32.and (global.get $probeSeen) (local.get $bit))
          (i32.gt_u (global.get $pngLength) (call $recordCap (local.get $id))))
      (then (return (i32.sub (i32.const 0) (local.get $required)))))
    (global.set $probeSeen (i32.or (global.get $probeSeen) (local.get $bit)))
    (i32.const 1))

  (func $recordCap (param $id i32) (result i32)
    (select (i32.const 1048576) (i32.const 768)
      (i32.lt_u (i32.sub (local.get $id) (i32.const 11)) (i32.const 2))))

  (func $recordPlan (param $p i32) (result i32 i32)
    (local $id i32)
    (local.set $id (call $pngKind (local.get $p)))
    (local.get $id)
    (if (result i32) (i32.le_u (global.get $pngLength) (call $recordCap (local.get $id)))
      (then (i32.const 1))
      (else (i32.sub (i32.const 0)
        (i32.lt_u (i32.sub (local.get $id) (i32.const 1)) (i32.const 3))))))

  ;; Global crop/trim and EXIF orientation require random access. A bounded
  ;; preview is allowed only if the first step can actually shrink the input.
  (func (export "routeOptions") (param $auto i32) (param $trim i32) (param $object i32)
    (param $color i32) (param $fit i32) (param $unknown i32)
    (if (i32.or (i32.or (local.get $auto) (local.get $unknown))
        (i32.or (i32.gt_u (local.get $fit) (i32.const 7))
          (i32.and (local.get $trim) (i32.or (i32.eqz (local.get $object)) (local.get $color)))))
      (then (global.set $routeBuffered (i32.const 1)))))

  (func $needsOrientation (export "needsOrientation") (param $n i32) (result i32)
    (i32.gt_u (local.get $n) (i32.const 1)))
  (func (export "inputGrid") (param $w i32) (param $h i32)
    (param $exif i32) (param $orientation i32) (param $tw i32) (param $th i32) (param $trim i32) (param $fit i32)
    (result i32 i32 i32)
    (local $large i32) (local $target i32) (local $up i32)
    (local.set $target (i32.ne (i32.or (local.get $tw) (local.get $th)) (i32.const 0)))
    (local.set $up (i32.eq (local.get $fit) (i32.const 1)))
    (local.set $exif (i32.or (local.get $exif) (call $needsOrientation (local.get $orientation))))
    (local.set $large (i32.gt_u (i32.mul (local.get $w) (local.get $h)) (i32.const 16777216)))
    (if (i32.eqz (i32.or (global.get $routeBuffered) (i32.and (local.get $exif)
          (i32.or (i32.eqz (local.get $large)) (local.get $target)))))
      (then (return (i32.const 0) (local.get $w) (local.get $h))))
    (if (i32.and (i32.and (local.get $large) (local.get $target))
        (i32.eqz (i32.or (local.get $trim) (local.get $up))))
      (then (i32.const 2) (call $previewSize (local.get $w) (local.get $h)) return))
    (i32.const 1) (local.get $w) (local.get $h))

  (func $targetAxes (param $tw i32) (param $th i32) (param $rotate i32) (param $exif i32)
    (result i32 i32)
    (local $swap i32)
    (local.set $swap (i32.xor (i32.ge_u (local.get $exif) (i32.const 5))
      (i32.or (i32.eq (local.get $rotate) (i32.const 90)) (i32.eq (local.get $rotate) (i32.const 270)))))
    (select (local.get $th) (local.get $tw) (local.get $swap))
    (select (local.get $tw) (local.get $th) (local.get $swap)))

  (func $jpegTarget (param $w i32) (param $h i32) (param $tw i32) (param $th i32)
    (param $fit i32) (param $rotate i32) (param $exif i32)
    (result i32 i32 i32 i32 i32 i32 i32 i32)
    (call $jpegPlan (local.get $w) (local.get $h)
      (call $targetAxes (local.get $tw) (local.get $th) (local.get $rotate) (local.get $exif))
      (i32.lt_u (i32.sub (local.get $fit) (i32.const 3)) (i32.const 4))
      (i32.eq (local.get $fit) (i32.const 5))
      (i32.and (i32.eq (local.get $fit) (i32.const 6))
        (i32.and (i32.ne (local.get $tw) (i32.const 0)) (i32.ne (local.get $th) (i32.const 0))))))

  ;; Frame actions: skip pixels, decode immediately, defer compressed bytes.
  (func $webFramePlan (param $w i32) (param $h i32) (param $n i32)
    (param $all i32) (param $decode i32) (param $first i32) (result i32)
    (if (local.get $all)
      (then
        (if (i32.eqz (call $frameBudget (local.get $w) (local.get $h) (local.get $n)))
          (then (return (i32.const -1))))
        (return (select (i32.add (i32.const 1) (call $largeRaster (local.get $w) (local.get $h)))
          (i32.const 0) (local.get $decode)))))
    (i32.and (local.get $decode) (i32.and (local.get $first) (i32.eq (local.get $n) (i32.const 1)))))

  (func $drawPlan (param $w i32) (param $h i32) (param $ow i32) (param $oh i32)
    (param $opacity f64) (param $mode i32) (result i32)
    (if (i32.and (f64.eq (local.get $opacity) (f64.const 0))
      (i32.and (i32.ne (local.get $mode) (i32.const 1)) (i32.ne (local.get $mode) (i32.const 3))))
      (then (return (i32.const 0))))
    (i32.add (i32.const 1) (i32.or (call $largeRaster (local.get $w) (local.get $h))
      (call $largeRaster (local.get $ow) (local.get $oh)))))

  (func $paintActive (param $gamma f64) (param $b f64) (param $c f64)
    (param $s f64) (param $blur i32) (param $amount f64) (result i32)
    (i32.or (i32.or (local.get $blur) (f64.ne (local.get $amount) (f64.const 0)))
      (i32.or (i32.or (f64.ne (local.get $gamma) (f64.const 1)) (f64.ne (local.get $b) (f64.const 1)))
        (i32.or (f64.ne (local.get $c) (f64.const 1)) (f64.ne (local.get $s) (f64.const 1))))))

  (func $orientApply (param $dst i32) (param $w i32) (param $h i32) (param $turn i32)
    (param $flip i32) (param $exif i32)
    (if (local.get $exif)
      (then (call $orientExif (local.get $dst) (local.get $w) (local.get $h) (local.get $exif)))
      (else (call $orient (local.get $dst) (local.get $w) (local.get $h) (local.get $turn) (local.get $flip)))))

  ;; A sequential PNG can drain into a sink; Adam7 needs random writes.
  ;; The thumbnail reducer uses the same inline raster threshold.
  (func $pngDestination (param $w i32) (param $h i32)
    (param $interlace i32) (param $sink i32) (param $resizable i32)
    (result i32 i32)
    (local $pixels i32)
    (local.set $pixels (i32.mul (local.get $w) (local.get $h)))
    (if (local.get $sink) (then
      (if (local.get $interlace)
        (then (return (select (i32.const -1) (i32.const 1)
          (i32.gt_u (local.get $pixels) (i32.const 16777216))) (i32.const 0))))
      (return (i32.const 2) (i32.const 0))))
    (if (call $largeRaster (local.get $w) (local.get $h)) (then (return (i32.const 3) (i32.const 0))))
    (i32.const 0)
    (i32.and (local.get $resizable) (i32.and (i32.eqz (local.get $interlace))
      (i32.gt_u (local.get $pixels) (i32.const 65536)))))

  ;; Outer APNG actions: ancillary, poster, trailer, control, frame.
  (func $apNext (param $p i32) (param $count i32) (result i32)
    (local $id i32)
    (local.set $id (call $apRecord (local.get $p) (local.get $count)))
    (if (i32.le_u (local.get $id) (i32.const 2)) (then (return (local.get $id))))
    (select (i32.sub (local.get $id) (i32.const 10)) (i32.const 0)
      (i32.ge_u (local.get $id) (i32.const 13))))

  (func $apBeforeData (param $p i32) (result i32)
    (local $id i32)
    (local.set $id (call $pngKind (local.get $p)))
    (if (i32.or (i32.eq (local.get $id) (i32.const 14)) (i32.eq (local.get $id) (i32.const 2)))
      (then unreachable))
    (i32.or (i32.eq (local.get $id) (i32.const 1)) (i32.eq (local.get $id) (i32.const 15))))

  ;; -1 malformed, 0 drain, 1 share with every frame, 2 metadata, 3 orientation.
  (func $apAncillary (param $id i32) (param $n i32) (param $count i32) (result i32)
    (if (i32.lt_u (i32.sub (local.get $id) (i32.const 3)) (i32.const 2)) (then
      (return (select (i32.const -1) (i32.const 1)
        (i32.or (global.get $apSeen) (i32.or (i32.ge_u (local.get $count) (i32.const 2))
          (i32.gt_u (local.get $n) (i32.const 768))))))))
    (if (i32.or (i32.eq (local.get $id) (i32.const 13))
          (i32.lt_u (i32.sub (local.get $id) (i32.const 1)) (i32.const 2)))
      (then (return (i32.const -1))))
    (if (i32.eq (local.get $id) (i32.const 11)) (then (return (i32.const 3))))
    (if (i32.eq (local.get $id) (i32.const 12)) (then (return (i32.const 2))))
    (select (i32.const 2) (i32.const 0)
      (i32.and (i32.le_u (local.get $n) (i32.const 32))
        (i32.or (i32.eq (local.get $id) (i32.const 10))
          (i32.lt_u (i32.sub (local.get $id) (i32.const 5)) (i32.const 4))))))

  ;; Do not touch a pending JPEG tile getter until a real colour transform
  ;; needs its pixels. Large images are transferred in 1 MiB spans.
  (func (export "colorSpan") (param $w i32) (param $h i32) (param $mapped i32)
    (param $fields i32) (param $cmyk i32) (param $profile i32) (result i32)
    (if (i32.eqz (call $colorNeeded (local.get $mapped) (local.get $fields) (local.get $cmyk) (local.get $profile)))
      (then (return (i32.const 0))))
    ;; Color conversion is pointwise. Bound its staging buffer independently
    ;; of the canvas limit so the JPEG window can be reused for each strip.
    (call $minU (i32.const 1048576) (call $rxBytes (local.get $w) (local.get $h))))

  ;; VP8 output can be drained into a sink, copied in strips or returned
  ;; as one span. Thumbnail alpha is already reduced and must be applied
  ;; after sampling, whereas grid rows carry their own full-resolution mask.
  (func $vpDestination (param $size i32) (param $w i32) (param $h i32)
    (param $sink i32) (param $grid i32) (param $alpha i32)
    (result i32 i32 i32 i32 i32)
    (local $strip i32) (local $loaded i32) (local $mask i32) (local $pixels i32)
    (local.set $strip (call $vpStripRows (local.get $w) (local.get $h) (local.get $sink)))
    (local.set $loaded (call $vpPrepare (local.get $size) (local.get $w) (local.get $h) (local.get $strip)
      (select (i32.const 1) (i32.const 2) (local.get $sink))))
    (local.set $pixels (i32.mul (local.get $w) (local.get $strip)))
    (local.set $mask (i32.add (global.get $vpPartDst) (i32.shl (local.get $pixels) (i32.const 2))))
    (if (i32.or (local.get $sink) (local.get $alpha)) (then
      (call $mmReserve (i32.add (local.get $mask) (i32.const 64))
        (select (i32.shl (local.get $w) (i32.const 2)) (local.get $pixels) (local.get $sink)))))
    (local.get $loaded) (local.get $strip) (local.get $mask)
    (select (i32.const 2) (i32.lt_u (local.get $strip) (local.get $h)) (local.get $sink))
    (select (select (i32.const 2) (i32.const 1)
      (i32.and (local.get $sink) (i32.eqz (local.get $grid)))) (i32.const 0) (local.get $alpha)))

  (func $paintRegion (param $w i32) (param $h i32)
    (param $gamma f64) (param $b f64) (param $c f64) (param $s f64)
    (param $r i32) (param $amount f64) (param $sigma f64) (param $threshold f32)
    (param $background i32) (param $rgba i32) (result i32)
    (local $p i32)
    (local.set $p (call $paintTile (local.get $w) (local.get $h) (local.get $gamma)
      (local.get $b) (local.get $c) (local.get $s) (local.get $r) (local.get $amount)
      (local.get $sigma) (local.get $threshold)))
    (if (result i32) (local.get $background)
      (then (call $tileBackground (local.get $p) (local.get $w) (local.get $h) (local.get $rgba)))
      (else (local.get $p))))
