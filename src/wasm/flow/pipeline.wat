  ;; Jobs are in postorder. Each header is eight doubles followed by 192 bytes per step and an optional inspection checkpoint.
  (global $flowSW (mut i32) (i32.const 0))
  (global $flowSH (mut i32) (i32.const 0))
  (global $flowVp8 (mut i32) (i32.const 0))
  (global $flowReduce (mut i32) (i32.const 0))
  (global $flowPacked (mut i32) (i32.const 0))
  (global $flowGrid (mut i32) (i32.const 0))
  (global $flowRows (mut i32) (i32.const 0))
  (global $flowStage (mut i32) (i32.const 0))
  (global $flowRecover (mut i32) (i32.const 0))
  (func $flowResetImage
    (global.set $outputKind (i32.const 0))
    (call $surfaceReset)
    (global.set $guideStage (i32.const 0))
    (global.set $cropGuide (i32.const 0)) (global.set $faceGuide (i32.const 0)) (global.set $jCache (i32.const 0))
    (global.set $samplePadX (f64.const 0)) (global.set $samplePadY (f64.const 0))
    (global.set $flowSW (i32.const 0))
    (global.set $flowSH (i32.const 0))
    (global.set $flowGrid (i32.const 0))
    (global.set $flowRowShift (i32.const 0))
    (global.set $flowOutputRows (i32.const 0))
    (global.set $flowRows (i32.const 0))
    (global.set $flowStage (i32.const 0))
    (global.set $flowPacked (i32.const 0)))

  ;; Check the complete header before narrowing the command cursor.
  (func $flowJobHeader (result i32)
    (local $at i64)
    (local.set $at (i64.extend_i32_u (i32.sub (global.get $flowJob) (global.get $flowCommandBase))))
    (if (i64.gt_u (i64.add (local.get $at) (i64.const 64))
          (i64.extend_i32_u (global.get $flowJobsBytes)))
      (then (call $flowFail (i32.const 2)) unreachable))
    (i32.add (global.get $flowCommandBase) (i32.wrap_i64 (local.get $at))))

  ;; Header slots hold output format, quality, animation flag, step count, inspected
  ;; format, parsing token, checkpoint size and one reserved slot.
  ;; Consume each record once. Only the checked step and checkpoint lengths
  ;; advance the cursor, even when a child job suspends for stream I/O.
  (func $flowStart
    (local $p i32) (local $i i32) (local $overlay i32) (local $id i32)
    (local $at i32) (local $end i32) (local $steps i32) (local $saved i32) (local $hasTarget i32)
    (local $scope i32)
    (local.set $scope (global.get $flowTop))
    (local.set $at (call $flowJobHeader))
    (local.set $end (i32.add (global.get $flowCommandBase) (global.get $flowJobsBytes)))
    (global.set $flowFormat (i32.trunc_sat_f64_s (f64.load $pool (local.get $at))))
    (global.set $flowQuality (f64.load $pool offset=8 (local.get $at)))
    (global.set $flowAnimated (i32.trunc_sat_f64_s (f64.load $pool offset=16 (local.get $at))))
    (local.set $steps (i32.trunc_sat_f64_s (f64.load $pool offset=24 (local.get $at))))
    (global.set $flowKind (i32.trunc_sat_f64_s (f64.load $pool offset=32 (local.get $at))))
    (global.set $flowToken (i32.trunc_sat_f64_s (f64.load $pool offset=40 (local.get $at))))
    (local.set $saved (i32.trunc_sat_f64_s (f64.load $pool offset=48 (local.get $at))))
    (local.set $at (i32.add (local.get $at) (i32.const 64)))
    (if (i32.gt_u (local.get $steps) (i32.div_u (i32.sub (local.get $end) (local.get $at)) (i32.const 192)))
      (then (call $flowFail (i32.const 2)) unreachable))
    (global.set $flowPlan (local.get $at))
    (global.set $flowSteps (local.get $steps))
    (local.set $at (i32.add (local.get $at) (i32.mul (local.get $steps) (i32.const 192))))
    (if (i32.gt_u (local.get $saved) (i32.and (i32.sub (local.get $end) (local.get $at)) (i32.const -8)))
      (then (call $flowFail (i32.const 2)) unreachable))
    (global.set $flowCheckpoint (local.get $at))
    (global.set $flowSaved (local.get $saved))
    (global.set $flowJob (i32.add (local.get $at) (i32.and (i32.add (local.get $saved) (i32.const 7)) (i32.const -8))))
    (if (global.get $flowSteps)
      (then
        (loop $find
          (local.set $p (call $flowStepAt (local.get $i)))
          (if (local.tee $id (i32.load $pool (local.get $p)))
            (then
              ;; Children are emitted once in postorder. Their completed
              ;; planes belong to this job, never to a later sibling.
              (if (i32.gt_u (local.get $id) (global.get $flowStream)) (then unreachable))
              (local.set $scope (call $minU (local.get $scope)
                (i32.load $pool (call $flowSlot (i32.sub (local.get $id) (i32.const 1))))))
              (local.set $overlay (i32.const 1)))
            (else
              (if (i32.eqz (local.get $i)) (then
                ;; Keep only the decoder options through zoom across suspension.
                (memory.copy $pool $pool (global.get $flowTarget) (local.get $p) (i32.const 80))
                (local.set $hasTarget (i32.const 1))))))
          (local.set $i (i32.add (local.get $i) (i32.const 1)))
          (br_if $find (i32.lt_u (local.get $i) (global.get $flowSteps))))))
    ;; Publish only the completed scope, never a partial reduction.
    (global.set $poolScope (local.get $scope))
    (if (i32.eqz (local.get $hasTarget))
      (then (memory.fill $pool (global.get $flowTarget) (i32.const 0) (i32.const 80))))
    (call $routeOpen (global.get $flowFormat) (global.get $flowSteps) (global.get $flowQuality) (local.get $overlay)) (global.set $flowVp8) drop
    (local.set $i (i32.const 0))
    (if (global.get $flowSteps)
      (then
        (loop $steps
          (local.set $p (call $flowStepAt (local.get $i)))
          (if (i32.eqz (i32.load $pool (local.get $p)))
            (then
              (call $api_routeOptions (i32.load8_u $pool offset=11 (local.get $p))
                (i32.ne (i32.load8_u $pool offset=13 (local.get $p)) (i32.const 0))
                (i32.const 1)
                (i32.eq (i32.load8_u $pool offset=13 (local.get $p)) (i32.const 2))
                (i32.load8_u $pool offset=10 (local.get $p)) (i32.const 0))))
          (local.set $i (i32.add (local.get $i) (i32.const 1)))
          (br_if $steps (i32.lt_u (local.get $i) (global.get $flowSteps))))))
    (call $flowResetImage)
    (call $metaReset)
    (call $framesReset)
    (global.set $zoomPass (i32.const 0))
    (global.set $losslessPass (i32.const 0))
    (global.set $flowEOF (i32.const 0))
    (global.set $flowRemaining (i32.const 0))
    (global.set $flowEnd (i32.const 0))
    (global.set $flowResult (i32.const 0))
    (global.set $flowRecover (i32.const 0))
    (call $api_inputOpen (i32.const 0))
    (global.set $flowState (i32.const 6))
    (if (i32.eqz (global.get $flowKind))
      (then
        (call $flowFill (i32.const 8))
        (global.set $flowPartial (i32.const 1)))))

  ;; Format conversion with at most one ordinary scale-down. The first word
  ;; identifies an overlay, bytes 8..15 hold geometry and paint flags.
  (func $simpleScale (result i32)
    (local $p i32)
    (if (i32.or (global.get $flowInner) (global.get $flowNested)) (then (return (i32.const 0))))
    (if (i32.eqz (global.get $flowSteps)) (then (return (i32.const 1))))
    (if (i32.ne (global.get $flowSteps) (i32.const 1)) (then (return (i32.const 0))))
    (local.set $p (call $flowStepAt (i32.const 0)))
    (i32.and (i32.eqz (i32.load $pool (local.get $p))) (i64.eqz (i64.load $pool offset=8 (local.get $p)))))

  (func $flowHeader
    (local $p i32) (local $mode i32) (local $need i32) (local $saved i32)
    (if (i32.eqz (global.get $flowKind))
      (then
        (global.set $flowKind (call $api_inputKind))))
    (if (i32.eq (global.get $flowFormat) (i32.const -1))
      (then
        (if (i32.eqz (global.get $flowKind))
          (then
            (call $flowFail (i32.const 8)) unreachable))
        (call $flowInspect)
        (return)))
    (if (i32.eqz (global.get $flowKind))
      (then
        (global.set $flowDrain (i32.const 1))
        (global.set $flowState (i32.const 18))
        (return)))
    (local.set $p (global.get $flowTarget))
    (global.set $reader (i32.const -1))
    (call $readerHost (global.get $flowKind) (i32.const 0)
        (i32.ne (i32.load8_u $pool offset=13 (local.get $p)) (i32.const 0))
        (i32.load8_u $pool offset=10 (local.get $p))
        (i32.load16_u $pool offset=4 (local.get $p))
        (i32.load16_u $pool offset=6 (local.get $p)) (i32.const 1)) drop (global.set $flowReduce) drop drop drop
    ;; A face window can be much smaller than the frame. Keep the source
    ;; resolution until the detector has established the crop.
    (if (f64.gt (f64.load $pool offset=72 (local.get $p)) (f64.const 0))
      (then (global.set $flowReduce (i32.const 0))))
    (if (i32.eq (global.get $flowKind) (i32.const 1))
      (then
        (if (i32.eqz (global.get $flowReplay)) (then
          (global.set $jpegReplayToken (global.get $flowToken))
          (global.set $jpegUnread (i32.const 0))
          (call $zoomOpen (local.get $p))
          (if (i32.and (i32.and (i32.eq (global.get $flowFormat) (i32.const 3))
                  (f64.eq (global.get $flowQuality) (f64.const 100)))
                (call $simpleScale))
            (then (global.set $losslessPass (i32.const 1))))))
        ;; Keep the checkpoint length bound to this reservation through
        ;; the upload and the reader's first access to the saved header.
        (if (local.tee $saved (global.get $flowSaved))
          (then
            (call $prepare (local.get $saved))
            (memory.copy 0 $pool (call $fromPool (global.get $input) (global.get $flowCheckpoint) (local.get $saved) (call $mainLimit)))
            (call $jrBegin (local.get $saved)))
          (else (call $jrBegin (i32.const 0))))
        (call $flowClearRecord (global.get $flowScans))
        (global.set $flowState (i32.const 7))
        (return)))
    (if (i32.eq (global.get $flowKind) (i32.const 5))
      (then
        (call $gifStart)
        (return)))
    (if (global.get $flowAnimated)
      (then
        (call $api_probeStart (global.get $flowKind)) (local.set $need) (local.set $mode)
        (global.set $flowState (i32.const 12))
        (if (i32.eq (local.get $mode) (i32.const 1))
          (then
            (local.set $p (call $poolAlloc (local.get $need)))
            (call $flowConsume (i32.const 2) (local.get $p) (local.get $need))
            (call $flowListAdd (global.get $flowPrefix) (local.get $p) (local.get $need)))
          (else
            (call $flowFill (local.get $need))
            (global.set $flowPartial (i32.const 1))))
        (return)))
    (call $flowStill))

  (func $flowStill
    (if (i32.eq (global.get $flowKind) (i32.const 2))
      (then
        (call $flowPngStart (i32.load $pool (global.get $flowPrefix))))
      (else
        (global.set $flowState (i32.const 9)))))

  (func $flowDecoded
    (if (global.get $flowNested)
      (then
        (global.set $flowState (i32.const 20))
        (return)))
    (if (global.get $flowOutputRows) (then
      (global.set $routeIndex (global.get $flowSteps))
      (global.set $flowRows (i32.const 2))))
    (if (i32.and (i32.eq (global.get $flowRows) (i32.const 2)) (i32.eqz (global.get $flowGrid)))
      (then
        (call $finishPreview)))
    (global.set $flowDrain (i32.const 1))
    (global.set $flowState (i32.const 14))
    (global.set $flowMeta (i32.eqz (i32.or (global.get $flowGrid) (global.get $flowOutputRows)))))

  ;; Render all surfaces through the same strip loop. The input window can
  ;; own the result only when no later strip or metadata will overwrite it.
  (func $flowJpegRaster (param $persist i32)
    (local $y i32) (local $end i32) (local $dst i32)
    (if (i32.or (local.get $persist) (i32.lt_u (global.get $jrStrip) (global.get $jrH)))
      (then
        (local.set $dst (call $poolAlloc (call $rxBytes (global.get $jrW) (global.get $jrH))))
        (global.set $flowData (local.get $dst)))
      (else (global.set $flowPtr (global.get $input))))
    (loop $pixels
      (local.set $end (call $minU (global.get $jrH) (i32.add (local.get $y) (global.get $jrStrip))))
      (call $jpegRender (global.get $input) (global.get $jrW) (local.get $end)
        (global.get $jfCount) (global.get $jrTransform) (global.get $jfAdobe)
        (global.get $jrLayout) (local.get $y))
      (if (local.get $dst) (then
        (memory.copy $pool 0 (call $intoPool (i32.add (local.get $dst) (call $rxBytes (global.get $jrW) (local.get $y)))
          (global.get $input) (call $rxBytes (global.get $jrW) (i32.sub (local.get $end) (local.get $y))) (call $mainLimit)))))
      (br_if $pixels (i32.lt_u (local.tee $y (local.get $end)) (global.get $jrH)))))

  (func $flowMaterialize
    (local $n i32)
    (if (global.get $flowPacked) (then
      (global.set $flowPacked (i32.const 0))
      (call $flowJpegRaster (i32.const 1))))
    (if (global.get $flowPtr)
      (then
        (local.set $n (call $flowPixels))
        (call $surfaceCommit (global.get $flowPtr) (local.get $n)))))

  (func $flowRender
    (local $p i32) (local $id i32) (local $action i32)
    (if (global.get $flowMeta)
      (then
        (call $metaApply)
        (global.set $flowMeta (i32.const 0)))
      (else (call $cropCanvas)))
    (if (i32.eq (global.get $zoomPass) (i32.const 1)) (then
      (call $zoomResolve)
      (return)))
    (local.set $action (call $routePending (global.get $flowGrid)))
    (if (i32.eqz (local.get $action)) (then
      (local.set $p (call $flowStepAt (global.get $routeIndex)))
      (local.set $id (i32.load $pool (local.get $p)))
      (if (i32.eq (call $routeAdvance (local.get $id) (i32.const 1)) (i32.const 1))
        (then
          (call $orientPadding (i32.load8_u $pool offset=8 (local.get $p))
            (i32.load8_u $pool offset=9 (local.get $p)))
          (call $flowSurface (local.get $p))
          (global.set $cropGuide (i32.const 0)) (global.set $faceGuide (i32.const 0))
          (global.set $samplePadX (f64.const 0)) (global.set $samplePadY (f64.const 0)))
        (else
          (call $flowMaterialize)
          (call $flowDraw (local.get $p) (global.get $flowData) (global.get $flowW) (global.get $flowH)
            (i32.const 0) (global.get $flowH))))
      (return)))
    (if (i32.eq (local.get $action) (i32.const -6)) (then (call $frameKeep) (return)))
    (if (i32.eq (local.get $action) (i32.const -5)) (then (call $outputFinish) (return)))
    (if (i32.ne (local.get $action) (i32.const -1)) (then
      (call $surfaceFinish (i32.const 0))
      (call $outputSurface)
      (return)))
    (call $surfaceFinish (i32.const 1))
    (call $flowMaterialize)
    (local.set $p (call $flowSlot (global.get $flowStream)))
    (call $surfaceSave (local.get $p))
    (global.set $flowStream (i32.add (global.get $flowStream) (i32.const 1)))
    (if (i32.ge_u (global.get $flowStream) (i32.shr_u (global.get $flowTableBytes) (i32.const 4)))
      (then
        (call $flowFail (i32.const 1)) unreachable))
    (global.set $flowState (i32.const 5)))

  (func $flowUpload
    (if (i32.eqz (global.get $flowData))
      (then
        (call $flowFail (i32.const 1)) unreachable))
    (memory.copy 0 $pool (call $fromPool (global.get $input) (global.get $flowData) (call $flowPixels) (call $mainLimit))))

  (func $flowFinish
    (if (i32.eqz (global.get $flowKind))
      (then
        (call $flowFail (i32.const 8)) unreachable))
    (global.set $flowDone (i32.const 1)))

  ;; An inspection uses the same stream window and may resume on another instance.
  (func $flowInspect
    (local $need i32)
    (if (i32.eqz (global.get $reader))
      (then
        (call $api_inspectOpen (global.get $flowKind))))
    (local.set $need (call $inspectStep (global.get $flowRemaining)))
    (if (i32.gt_s (local.get $need) (i32.const 0))
      (then
        (call $flowFill (local.get $need))
        (return)))
    (if (i32.eqz (local.get $need))
      (then
        (global.set $flowDone (i32.const 1))
        (return)))
    (if (i32.eq (local.get $need) (i32.const -1))
      (then
        (call $flowFail (i32.const 8)) unreachable))
    (if (i32.eq (local.get $need) (i32.const -2))
      (then
        (call $flowFail (i32.const 6)) unreachable))
    (if (i32.eq (local.get $need) (i32.const -3))
      (then
        (call $flowFail (i32.const 3)) unreachable))
    (if (i32.eq (local.get $need) (i32.const -4))
      (then
        (call $flowFail (i32.const 4)) unreachable))
    (if (i32.eq (local.get $need) (i32.const -9))
      (then
        (call $flowFail (i32.const 1)) unreachable))
    (call $flowFail (i32.sub (i32.const 15) (local.get $need))) unreachable)

  (func $streamInfo (export "streamInfo") (result i32 i32 i32 i32 i32 i32 i32 i32)
    (local $w i32) (local $h i32) (local $token i32) (local $n i32) (local $p i32)
    (local $q i32) (local $tail i32) (local $offset i32) (local $dst i32)
    (call $engineExpect (i32.const 16))
    (if (i32.eqz (i32.eq (global.get $flowFormat) (i32.const -1)))
      (then
        (call $flowFail (i32.const 1)) unreachable))
    (call $api_inspectResult) (local.set $n) (local.set $token) (local.set $h) (local.set $w)
    (local.set $p (call $poolCopy (global.get $input) (local.get $n)))
    ;; Validate the retained suffix before including it in the allocation.
    (local.set $tail (global.get $flowRemaining))
    (local.set $offset (i32.sub (global.get $flowEnd) (local.get $tail)))
    (call $channelSpan (local.get $offset) (local.get $tail))
    (local.set $q (call $poolAlloc (i32.add (global.get $inUsed) (local.get $tail))))
    (memory.copy $pool $io (call $intoPool (local.get $q) (call $inputHead) (global.get $inUsed) (call $ioLimit)))
    (local.set $dst (i32.add (local.get $q) (global.get $inUsed)))
    (call $poolSpan (local.get $dst) (local.get $tail))
    (memory.copy $pool $bandIO (local.get $dst) (i32.add (global.get $channelInput) (local.get $offset)) (local.get $tail))
    (global.get $flowKind)
    (local.get $w)
    (local.get $h)
    (local.get $token)
    (local.get $p)
    (local.get $n)
    (local.get $q)
    (i32.add (global.get $inUsed) (local.get $tail)))

  (func $streamClaim (export "streamClaim")
    (call $engineExpect (i32.const 0))
    (global.set $engine (i32.const 5)))
