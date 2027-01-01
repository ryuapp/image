  ;; A decoder pushes rows. A retained surface lends windows from the same
  ;; plane until the writer has consumed them. Only the sink chooses storage.
  ;; Kind 0 retains a surface, 1 writes strips, 2 assembles JXL groups,
  ;; 3 replays an RGBA GIF frame, 4 replays compact GIF palette references.
  (global $outputKind (mut i32) (i32.const 0))
  (global $outputResident (mut i32) (i32.const 0))
  (global $flowPredictOffset (mut i32) (i32.const 0))

  (func $outputOpen (param $w i32) (param $h i32) (param $alpha i32) (param $color i32) (param $resident i32)
    (local $cap i32)
    (global.set $outputResident (local.get $resident))
    (global.set $flowPredictOffset (i32.const 0))
    (global.set $flowBand (i32.const 0))
    (global.set $flowColorBand (i32.const 0))
    (global.set $flowWidth (local.get $w))
    (global.set $flowHeight (local.get $h))
    (global.set $flowCursor (i32.const 0))
    (global.set $flowLength (call $rxBytes (local.get $w) (local.get $h)))
    (if (i32.and (i32.eq (global.get $flowFormat) (i32.const 5)) (i32.eqz (local.get $resident))) (then
      (drop (call $flowCheck (local.get $w) (local.get $h) (i32.const 2)))
      (global.set $flowGrid (i32.const 1))
      (global.set $outputKind (i32.const 4))
      (global.set $flowData (call $poolAlloc (i32.shr_u (global.get $flowLength) (i32.const 1))))
      (global.set $flowBand (call $poolAlloc (call $rgbaRowBytes (local.get $w))))
      (call $gifPackOpen (call $poolZero (i32.const 524288))
        (call $poolZero (i32.const 1024)) (call $poolZero (i32.const 1028)))
      (return)))
    (if (i32.or (i32.eqz (global.get $flowFormat)) (i32.eq (global.get $flowFormat) (i32.const 5))) (then
      ;; Overlays need a reusable plane. GIF needs palette and mapping passes.
      (if (i32.eqz (local.get $resident)) (then
        (global.set $outputKind (i32.const 0))
        (global.set $flowData (call $poolAlloc (global.get $flowLength)))
        (return)))
      (global.set $outputKind (i32.const 3))
      (call $gifOutputOpen)
      (return)))
    (if (i32.eqz (local.get $resident)) (then (global.set $flowGrid (i32.const 1))))
    (if (i32.eq (global.get $flowFormat) (i32.const 6)) (then
      (drop (call $flowCheck (local.get $w) (local.get $h) (i32.const 2)))
      (global.set $outputKind (i32.const 2))
      (global.set $xlUnknown (local.get $alpha))
      (global.set $xlChannels (i32.const 0))
      (global.set $xlPending (i32.const 0))
      (global.set $xlFree (i32.const 0))
      (global.set $xlLimit (i32.const 0))
      (global.set $xlCount (i32.const 0))
      (call $api_band.reset)
      (global.set $xlSpan (call $rxBytes (local.get $w) (call $minU (local.get $h) (i32.const 256))))
      (if (local.get $resident)
        (then (if (global.get $flowPtr) (then
          (global.set $flowBand (call $poolAlloc (global.get $xlSpan))))))
        (else (global.set $flowData (call $poolAlloc (global.get $xlSpan)))))
      (return)))
    (global.set $outputKind (i32.const 1))
    (local.set $cap (call $bandsOpen (local.get $w) (local.get $h) (local.get $alpha) (local.get $color)))
    (if (local.get $resident)
      (then (if (i32.eqz (global.get $flowPtr)) (then (return))))
      (else
        (global.set $flowColorBand (call $api_band.sinkProfile (global.get $flowMapped) (global.get $flowFieldCount)
          (global.get $flowCmyk) (i32.load $pool offset=8 (global.get $flowParts)) (global.get $flowIcc)))
        (if (global.get $flowColorBand) (then
          (local.set $cap (call $maxU (local.get $cap)
            (i32.mul (global.get $flowStride) (call $minU (local.get $h) (i32.const 64)))))))))
    ;; A single AVIF column owns its input through encoding. Multiple
    ;; columns need a stable strip while each cell reuses band memory.
    (if (i32.and (i32.eq (global.get $band_sinkMode) (i32.const 2))
          (i32.ge_u (global.get $band_gridWidth) (local.get $w))) (then
      (if (i32.eqz (i32.or (local.get $resident) (global.get $flowColorBand))) (then (return)))))
    ;; Stream PNG rows directly to VP8L. Leave a line for the previous
    ;; strip and two lines for the predictor to run behind the source.
    (if (i32.and (i32.eq (global.get $flowKind) (i32.const 2))
          (i32.and (i32.eq (global.get $flowFormat) (i32.const 3))
            (i32.eqz (i32.or (global.get $band_stripLossy)
              (i32.or (global.get $flowMulti) (i32.or (local.get $resident) (global.get $flowColorBand)))))))
      (then
        (global.set $flowPredictOffset (i32.mul (global.get $flowStride) (i32.const 3)))
        (call $band_prepare (i32.add (local.get $cap) (global.get $flowPredictOffset)))
        (return)))
    ;; Opaque JPEG and PNG strips can fill the VP8 input directly, including
    ;; the RGBA fallback. No profile or mask needs a second pool copy.
    (if (i32.and (i32.le_u (global.get $flowKind) (i32.const 2)) (global.get $flowVp8)) (then
      (if (i32.and (global.get $band_stripLossy)
            (i32.eqz (i32.or (local.get $resident) (i32.or (local.get $alpha) (global.get $flowColorBand)))))
        (then (return)))))
    (if (local.get $cap) (then (global.set $flowBand (call $poolAlloc (local.get $cap))))))

  (func $outputRow (param $src i32) (param $n i32) (param $region i32)
    (if (i32.eq (global.get $outputKind) (i32.const 4)) (then
      (if (i32.or (i32.ne (local.get $n) (call $rgbaRowBytes (global.get $flowWidth)))
            (i32.ge_u (global.get $flowCursor) (global.get $flowLength))) (then unreachable))
      (call $rowToPool (global.get $flowBand) (local.get $src) (local.get $n) (local.get $region))
      (call $gifPackRow (global.get $flowBand)
        (i32.add (global.get $flowData) (i32.shr_u (global.get $flowCursor) (i32.const 1))) (local.get $n))
      (global.set $flowCursor (i32.add (global.get $flowCursor) (local.get $n)))
      (return)))
    (if (i32.eq (global.get $outputKind) (i32.const 1)) (then
      (call $bandsSink (local.get $src) (local.get $n) (local.get $region)) (return)))
    (if (i32.eq (global.get $outputKind) (i32.const 2)) (then
      (call $xlRow (local.get $src) (local.get $n) (local.get $region)) (return)))
    (call $surfaceAppend (local.get $src) (local.get $n) (local.get $region)))

  (func $outputSurface
    ;; Packed JPEG and writers sharing decoder scratch require a stable plane.
    (if (i32.or (global.get $flowPacked) (i32.eq (global.get $flowFormat) (i32.const 5)))
      (then (call $flowMaterialize)))
    (call $outputOpen (global.get $flowW) (global.get $flowH) (i32.const 1) (i32.const 0) (i32.const 1))
    (global.set $flowState (i32.const 16)))

  (func $outputStep
    (local $n i32) (local $src i32)
    (if (i32.ge_u (global.get $outputKind) (i32.const 3)) (then
      (if (call $gifOutputStep) (then (return)))
      (call $outputFinish) (return)))
    (if (i32.eq (global.get $outputKind) (i32.const 2)) (then
      (local.set $n (call $minU (global.get $xlSpan) (i32.sub (global.get $flowLength) (global.get $flowCursor))))
      (local.set $src (i32.add (select (global.get $flowPtr) (global.get $flowData) (global.get $flowBand)) (global.get $flowCursor)))
      (global.set $flowCursor (i32.add (global.get $flowCursor) (local.get $n)))
      (call $xlConsume (local.get $src) (local.get $n))
      (if (i32.eq (global.get $flowCursor) (global.get $flowLength)) (then (call $outputFinish)))
      (return)))
    ;; A frame's chunks stay private until its container can publish them.
    (loop $strip
      (if (call $api_band.stripDone) (then (call $outputFinish) (return)))
      (call $surfaceNextBand)
      (br_if $strip (global.get $flowMulti))))

  (func $outputFinish
    (if (i32.and (i32.eq (global.get $outputKind) (i32.const 4)) (global.get $flowGrid)) (then
      (if (i32.ne (global.get $flowCursor) (global.get $flowLength)) (then unreachable))
      (global.set $flowGrid (i32.const 0))
      (global.set $flowW (global.get $flowWidth))
      (global.set $flowH (global.get $flowHeight))
      (call $gifOutputOpen)
      (global.set $flowRewind (global.get $flowTop))
      (call $flowBorrow (call $outPublish (call $gifPackHeader)))
      (global.set $flowState (i32.const 16))
      (return)))
    (if (i32.eq (global.get $outputKind) (i32.const 2)) (then (call $xlFinish) (return)))
    (if (i32.eq (global.get $outputKind) (i32.const 1)) (then (call $bandsEnd (global.get $flowMulti))))
    (if (i32.eq (global.get $losslessPass) (i32.const 1)) (then
      (global.set $losslessPass (i32.const 2))
      (global.set $routeIndex (i32.const 0))
      (call $flowResetImage)
      (call $metaReset)
      (call $jpegReplayInput)
      (return)))
    (if (global.get $flowMulti)
      (then (call $frameComplete))
      (else (global.set $flowState (i32.const 18)))))
