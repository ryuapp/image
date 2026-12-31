  (func $webpSpan (param $p i32) (param $n i32)
    (call $requireSpan (local.get $p) (local.get $n) (i32.shl (memory.size) (i32.const 16))))

  ;; RIFF lengths are required before the first pull. The alpha and colour
  ;; encoders share a workspace. A negative size requests a fresh RGBA upload.
  (global $wwWidth (mut i32) (i32.const 0))
  (global $wwHeight (mut i32) (i32.const 0))
  (global $wwPacked (mut i32) (i32.const 0))
  (global $wwAlpha (mut i32) (i32.const 0))
  (global $wwRaw (mut i32) (i32.const 0))
  (global $wwLoss (mut i32) (i32.const 0))
  (global $wwSize (mut i32) (i32.const 0))
  (global $wwHeader (mut i32) (i32.const 0))
  (global $wwState (mut i32) (i32.const 0))
  (global $wwQuality (mut f64) (f64.const 0))

  (func $wwPixels (result i32) (i32.mul (global.get $wwWidth) (global.get $wwHeight)))
  (func $wwMask (result i32)
    (call $alphaToGreen (call $addr (global.get $input) (call $wwPixels)))
    (call $losslessBegin (global.get $wwWidth) (global.get $wwHeight)))
  (func $wwVP8 (result i32)
    (call $vpBegin (global.get $wwWidth) (global.get $wwHeight)
      (call $vpQuality (global.get $wwQuality)) (global.get $wwPacked)))

  (func $webColor (result i32)
    (if (global.get $wwLoss)
      (then
        (global.set $wwHeader (call $wwVP8))
        (global.set $wwSize (i32.add (i32.const 10) (i32.add (global.get $wwHeader) (global.get $vpSize)))))
      (else
        (global.set $wwHeader (call $losslessBegin (global.get $wwWidth) (global.get $wwHeight)))
        (global.set $wwSize (i32.add (global.get $wwHeader) (call $losslessBodySize)))))
    (call $webLayout (global.get $wwWidth) (global.get $wwHeight) (global.get $wwSize)
      (global.get $wwAlpha) (global.get $wwRaw) (global.get $wwLoss))
    (drop) (drop) (drop))

  (func $webBegin (param $w i32) (param $h i32) (param $packed i32)
    (param $q f64) (result i32)
    (global.set $wwWidth (local.get $w)) (global.set $wwHeight (local.get $h))
    (global.set $wwQuality (local.get $q)) (global.set $wwPacked (local.get $packed))
    (global.set $wwLoss (call $useVP8 (local.get $w) (local.get $h) (local.get $q)))
    (global.set $wwAlpha (i32.const 0)) (global.set $wwRaw (i32.const 0))
    (if (i32.and (global.get $wwLoss) (i32.eqz (local.get $packed))) (then
      (if (call $hasAlpha (call $addr (global.get $input) (call $wwPixels))) (then
        (global.set $wwAlpha (call $wwPixels))
        (global.set $wwRaw (i32.const 1))
        (if (i32.ge_u (call $wwPixels) (i32.const 16)) (then
          (return (i32.const -2))))))))
    (call $webColor))

  ;; Measuring the mask destroys RGBA. Pause before this pass so the host
  ;; only snapshots a resident canvas when it will actually be replayed.
  (func $webMeasureMask (result i32) (local $n i32)
    (local.set $n (i32.add (call $wwMask) (call $losslessBodySize)))
    (if (call $alphaSmaller (local.get $n) (call $wwPixels)) (then
      (global.set $wwAlpha (local.get $n)) (global.set $wwRaw (i32.const 0))))
    (i32.const -3))

  (func $wwSpan (param $p i32) (param $n i32) (result i32)
    (global.set $writePtr (local.get $p)) (local.get $n))

  (func $wwModes (param $riff i32) (result i32) (local $n i32)
    (local.set $n (select (i32.const 30) (i32.const 18) (local.get $riff)))
    (global.set $writePos (i32.add (global.get $vpHeader) (select (i32.const 0) (i32.const 12) (local.get $riff))))
    (global.set $writeCount (i32.add (global.get $wwHeader) (local.get $n)))
    (if (local.get $riff) (then
      (call $webpSpan (global.get $writePos) (i32.const 12))
      (memory.copy (global.get $writePos) (global.get $webHeader) (i32.const 12))))
    (global.set $wwState (i32.const 6))
    (call $wwSpan (global.get $writePos) (global.get $writeCount)))

  (func $webFirst (param $frame i32) (result i32)
    ;; An animation control record may have used the prefix scratch.
    (drop (call $webPrefix (global.get $wwWidth) (global.get $wwHeight)
      (i32.add (global.get $wwSize) (select (i32.const 0) (i32.const 5) (global.get $wwLoss)))
      (global.get $wwAlpha) (global.get $wwRaw) (global.get $wwLoss)))
    (if (global.get $wwAlpha) (then
      (global.set $writePos (i32.const 0))
      (global.set $wwState (select (i32.const 1) (i32.const 2) (global.get $wwRaw)))
      (return (call $wwSpan (select (i32.add (global.get $webHeader) (i32.const 30)) (global.get $webHeader) (local.get $frame))
        (select (i32.const 9) (i32.const 39) (local.get $frame))))))
    (if (global.get $wwLoss) (then (return (call $wwModes (i32.eqz (local.get $frame))))))
    (global.set $wwState (i32.const 3))
    (call $wwSpan (select (i32.add (global.get $webHeader) (i32.const 12)) (global.get $webHeader) (local.get $frame))
      (select (i32.const 13) (i32.const 25) (local.get $frame))))

  ;; 1 raw mask, 2 reload for mask, 3 VP8L header, 4 VP8L tokens,
  ;; 5 mask padding, 6 mode partition, 7 VP8 tokens, 8 reload for VP8.
  (func $webPull (result i32) (local $n i32)
    (if (i32.eq (global.get $wwState) (i32.const 1)) (then
      (if (i32.lt_u (global.get $writePos) (global.get $wwAlpha)) (then
        (local.set $n (call $minU (i32.const 65536) (i32.sub (global.get $wwAlpha) (global.get $writePos))))
        (call $vpAlphaBytes (global.get $writePos) (local.get $n))
        (global.set $writePos (i32.add (global.get $writePos) (local.get $n)))
        (return (call $wwSpan (global.get $vpBuffer) (local.get $n)))))
      (global.set $wwState (i32.const 5))))
    (if (i32.eq (global.get $wwState) (i32.const 2)) (then
      (global.set $wwState (i32.const 3))
      (return (i32.const -1))))
    (if (i32.eq (global.get $wwState) (i32.const 3)) (then
      (local.set $n (if (result i32) (global.get $wwAlpha) (then (call $wwMask)) (else (global.get $wwHeader))))
      (call $losslessRewind)
      (global.set $wwState (i32.const 4))
      (if (local.get $n) (then (return (call $wwSpan (global.get $lBuffer) (local.get $n)))))))
    (if (i32.eq (global.get $wwState) (i32.const 4)) (then
      (loop $lossless
        (local.set $n (call $losslessNext))
        (br_if $lossless (i32.eqz (local.get $n))))
      (if (i32.gt_s (local.get $n) (i32.const 0)) (then (return (call $wwSpan (global.get $lBuffer) (local.get $n)))))
      (global.set $wwState (i32.const 5))))
    (if (i32.eq (global.get $wwState) (i32.const 5)) (then
      (global.set $wwState (select (i32.const 9) (i32.const 0) (global.get $wwAlpha)))
      (if (i32.eqz (i32.and (select (global.get $wwAlpha) (global.get $wwSize) (global.get $wwAlpha)) (i32.const 1)))
        (then (i32.store8 (global.get $webHeader) (i32.const 0)) (return (call $wwSpan (global.get $webHeader) (i32.const 1)))))))
    (if (i32.eq (global.get $wwState) (i32.const 9)) (then
      (if (global.get $wwRaw) (then (return (call $wwModes (i32.const 0)))))
      (global.set $wwState (i32.const 8))
      (return (i32.const -1))))
    (if (i32.eq (global.get $wwState) (i32.const 8)) (then
      (global.set $wwHeader (call $wwVP8))
      (return (call $wwModes (i32.const 0)))))
    (if (i32.eq (global.get $wwState) (i32.const 6)) (then
      (call $vpStreamRewind (i32.and (global.get $wwSize) (i32.const 1)))
      (global.set $wwState (i32.const 7))))
    (if (i32.eq (global.get $wwState) (i32.const 7)) (then
      (loop $tokens
        (local.set $n (call $vpNext))
        (br_if $tokens (i32.eqz (local.get $n))))
      (if (i32.gt_s (local.get $n) (i32.const 0)) (then (return (call $wwSpan (global.get $vpChunk) (local.get $n)))))
      (global.set $wwState (i32.const 0))))
    (i32.const 0))
