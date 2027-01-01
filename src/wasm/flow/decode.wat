  (global $flowChunk (mut i32) (i32.const 0))
  (global $flowOffset (mut i32) (i32.const 0))
  (global $flowPreview (mut i32) (i32.const 0))
  (global $flowPitch (mut i32) (i32.const 0))
  (global $flowAlpha (mut i32) (i32.const 0))
  (global $flowMask (mut i32) (i32.const 0))
  (global $flowMaskSize (mut i32) (i32.const 0))
  (global $flowRiffOpen (mut i32) (i32.const 0))
  (global $flowInner (mut i32) (i32.const 0))
  (global $flowFirst (mut i32) (i32.const 0))
  (global $flowReadPlane (mut i32) (i32.const 0))
  (global $flowExifPtr (mut i32) (i32.const 0))
  (global $flowExifN (mut i32) (i32.const 0))
  (global $flowSkip (mut i32) (i32.const 0))
  (global $flowExifSize (mut i32) (i32.const 0))

  ;; Pass 1 retains compressed input and samples the detector grid. A face
  ;; zoom replays just the intersecting pixels in pass 2. Large smart crops
  ;; and face misses can instead resample the selected window in pass 3.
  (global $zoomPass (mut i32) (i32.const 0))
  (global $zoomPreview (mut i32) (i32.const 0))
  (global $jpegUnread (mut i32) (i32.const 0))
  (global $jpegReplayToken (mut i32) (i32.const 0))
  (global $cropReplay (mut i32) (i32.const 0))
  ;; Large VP8L output needs its byte count before the RIFF header.
  ;; Pass 1 measures it, pass 2 streams the partitions from the saved JPEG.
  (global $losslessPass (mut i32) (i32.const 0))

  (func $zoomWindowed (result i32)
    (i32.or (i32.eq (global.get $zoomPass) (i32.const 1)) (i32.eq (global.get $zoomPass) (i32.const 2))))

  (func $zoomAutoRows (result i32)
    (i32.and (i32.eq (global.get $zoomPass) (i32.const 3)) (i32.eq (global.get $flowRows) (i32.const 2))))

  (func $zoomOpen (param $p i32)
    (local $gravity i32)
    (local.set $gravity (i32.load8_u $pool offset=11 (local.get $p)))
    (if (i32.eqz (local.get $gravity)) (then (return)))
    ;; Trim, rotation and flip precede face detection on the ordinary path.
    (if (i32.or (i32.load16_u $pool offset=8 (local.get $p))
        (i32.load8_u $pool offset=13 (local.get $p))) (then (return)))
    (global.set $cropReplay (i32.const 0))
    (if (f64.eq (f64.load $pool offset=72 (local.get $p)) (f64.const 0))
      (then
        (if (i32.eqz (global.get $flowReduce)) (then (return)))
        (if (i32.or (i32.eqz (i32.load16_u $pool offset=4 (local.get $p)))
              (i32.eqz (i32.load16_u $pool offset=6 (local.get $p)))) (then (return)))
        (if (i32.gt_u (i32.sub (i32.load8_u $pool offset=10 (local.get $p)) (i32.const 3)) (i32.const 1))
          (then (return)))
        (global.set $cropReplay (local.get $gravity)))
      (else (if (i32.ne (local.get $gravity) (i32.const 2)) (then (return)))))
    (global.set $zoomPreview (i32.const 0))
    (global.set $zoomPass (i32.const 1)))

  ;; The ring may compact between calls. Only append the new suffix.
  (func $jpegKeepInput (param $used i32)
    (local $p i32) (local $n i32)
    (local.set $n (i32.sub (local.get $used) (global.get $jpegUnread)))
    (if (i32.eqz (local.get $n)) (then (return)))
    (local.set $p (call $poolAlloc (local.get $n)))
    (memory.copy $pool $io (call $intoPool (local.get $p)
      (i32.add (call $inputHead) (global.get $jpegUnread)) (local.get $n) (call $ioLimit)))
    (call $flowListAdd (global.get $flowPrefix) (local.get $p) (local.get $n)))

  (func $zoomStrip (param $src i32) (param $offset i32) (param $bytes i32)
    (local $pitch i32) (local $y i32) (local $rows i32) (local $stride i32)
    (local.set $pitch (call $rgbaRowBytes (global.get $flowW)))
    (local.set $y (i32.div_u (local.get $offset) (local.get $pitch)))
    (local.set $rows (i32.div_u (local.get $bytes) (local.get $pitch)))
    (if (i32.eq (global.get $zoomPass) (i32.const 1)) (then
      (loop $rows
        (call $guideRow (local.get $y) (local.get $src) (local.get $pitch) (i32.const 1))
        (local.set $src (i32.add (local.get $src) (local.get $pitch)))
        (local.set $y (i32.add (local.get $y) (i32.const 1)))
        (br_if $rows (local.tee $rows (i32.sub (local.get $rows) (i32.const 1)))))
      (return)))
    (local.set $stride (call $rgbaRowBytes (global.get $boxW)))
    (call $planeCopy (call $addr (local.get $src) (global.get $boxX))
      (local.get $pitch) (local.get $stride) (local.get $rows)
      (i32.add (global.get $flowData) (i32.mul (i32.sub (local.get $y) (global.get $boxY)) (local.get $stride)))
      (local.get $stride) (i32.const 1) (i32.const 0)))

  (func $zoomPlan (param $p i32) (result i32 i32 i32 i32 i32 i32)
    (local $fit i32) (local $sw i32) (local $sh i32) (local $ow i32) (local $oh i32)
    (local $ox i32) (local $oy i32)
    (block $skip
      (local.set $fit (i32.load8_u $pool offset=10 (local.get $p)))
      (br_if $skip (i32.gt_u (i32.sub (local.get $fit) (i32.const 3)) (i32.const 1)))
      (call $pipeFit (global.get $flowW) (global.get $flowH)
        (i32.load16_u $pool offset=4 (local.get $p)) (i32.load16_u $pool offset=6 (local.get $p))
        (local.get $fit) (f64.load $pool offset=48 (local.get $p)) (f64.load $pool offset=56 (local.get $p)))
      (local.set $oy) (local.set $ox) (local.set $oh) (local.set $ow) (local.set $sh) (local.set $sw)
      (br_if $skip (i32.or (i32.gt_u (local.get $sw) (global.get $flowW)) (i32.gt_u (local.get $sh) (global.get $flowH))))
      (if (global.get $cropReplay)
        (then
          ;; Without a crop there is no window to choose in a first pass.
          (br_if $skip (i32.and (i32.eq (local.get $sw) (local.get $ow))
            (i32.eq (local.get $sh) (local.get $oh)))))
        (else (br_if $skip (call $largeRaster (local.get $ow) (local.get $oh)))))
      (br_if $skip (i32.eqz (call $stripHeight (global.get $flowW) (global.get $flowH) (local.get $sh))))
      (return (local.get $sw) (local.get $sh) (local.get $ow) (local.get $oh) (local.get $ox) (local.get $oy)))
    (i32.const 0) (i32.const 0) (i32.const 0) (i32.const 0) (i32.const 0) (i32.const 0))

  ;; The resident large-raster path samples a 48x48 grid before area
  ;; filtering. Reduced IDCT and smaller canvases use different filters.
  (func $cropReplayFits (param $shift i32) (result i32)
    (if (local.get $shift) (then (return (i32.const 0))))
    (if (i32.ne (call $rasterClass (global.get $flowW) (global.get $flowH)) (i32.const 1))
      (then (return (i32.const 0))))
    (call $zoomPlan (global.get $flowTarget)) drop drop drop drop drop)

  ;; Both plans use the full-resolution area filter. The first pass can
  ;; resize before the 48x48 guide chooses an integer window. A replay
  ;; knows that window and only needs to produce the requested pixels.
  (func $zoomAutoOpen (param $p i32) (param $guide i32) (param $capacity i32)
    (local $sw i32) (local $sh i32) (local $ow i32) (local $oh i32)
    (local $ox i32) (local $oy i32)
    (call $zoomPlan (local.get $p))
    (local.set $oy) (local.set $ox) (local.set $oh) (local.set $ow) (local.set $sh) (local.set $sw)
    (if (i32.eqz (local.get $sw)) (then (return)))
    (if (i32.eq (global.get $zoomPass) (i32.const 1)) (then
      ;; Limit speculative storage to the space saved by the detector.
      ;; A profile must be applied to the source before any filtering.
      (if (i32.or (global.get $flowCmyk) (i32.load $pool offset=8 (global.get $flowParts))) (then (return)))
      (if (i32.gt_u (call $rxBytes (local.get $sw) (local.get $sh))
            (i32.shl (call $faceGuideBytes) (i32.const 1))) (then (return)))
      (call $api_work.reset)
      (call $api_work.stageBegin (global.get $flowW) (global.get $flowH) (i32.const 0)
        (local.get $sw) (local.get $sh) (i32.const 1))
      (call $bandsStages (i32.const 0) (i32.const 0))
      (global.set $guideStage (global.get $flowStage))
      (call $openPreview (local.get $sw) (local.get $sh))
      (global.set $zoomPreview (global.get $flowData))
      (return)))
    ;; The large raster's sampleOpen path runs both models on the same
    ;; 48x48 grid. Keep that input for face detection as well as fallback.
    (global.set $scFace (i32.eq (global.get $cropReplay) (i32.const 2)))
    (if (global.get $scFace) (then
      (call $prepare (i32.const 9216))
      (memory.copy 0 $pool (call $fromPool (global.get $input) (global.get $cropGuide) (i32.const 9216) (call $mainLimit)))))
    (call $cropOffsets (i32.const 48) (i32.const 48) (local.get $sw) (local.get $sh)
      (local.get $ow) (local.get $oh) (local.get $ox) (local.get $oy) (i32.const 1) (i32.const 0))
    (local.set $oy) (local.set $ox)
    (call $api_work.reset)
    (call $api_work.stageBegin (global.get $flowW) (global.get $flowH) (i32.const 0)
      (i32.const 0) (i32.const 0) (i32.const 0))
    (call $work_stPush (i32.const -1) (i32.const 0) (i32.const 3)
      (global.get $flowW) (global.get $flowH) (local.get $ow) (local.get $oh)
      (local.get $sw) (local.get $sh) (local.get $ox) (local.get $oy) (i32.const 0) (i32.const 0) (i32.const 0))
    (call $bandsStages (i32.const 1) (i32.const 0))
    (if (i32.le_u (call $rxBytes (local.get $ow) (local.get $oh)) (local.get $capacity))
      (then (call $previewAt (local.get $ow) (local.get $oh) (local.get $guide)))
      (else (call $openPreview (local.get $ow) (local.get $oh)))))

  (func $zoomResolve
    (local $p i32) (local $guide i32) (local $auto i32) (local $capacity i32)
    (local.set $p (global.get $flowTarget))
    (local.set $auto (global.get $cropGuide))
    (local.set $guide (global.get $flowData))
    (global.set $zoomPass (i32.const 0))
    ;; A late orientation tag requires the ordinary orientation step first.
    (if (i32.eqz (call $needsOrientation (global.get $flowOrientation))) (then
      (global.set $flowW (global.get $flowSW))
      (global.set $flowH (global.get $flowSH))
      (global.set $zoomPass (i32.const 3))
      (if (global.get $cropReplay)
        (then (local.set $auto (local.get $guide)))
        (else
          (global.set $faceGuide (local.get $guide))
          (if (call $flowFaceBounds (local.get $p) (f64.load $pool offset=72 (local.get $p))
                (global.get $faceGuideW) (global.get $faceGuideH))
            (then (global.set $zoomPass (i32.const 2))))))))
    (if (i32.eq (global.get $zoomPass) (i32.const 3)) (then
      ;; Keep the original dimensions for fitting. A late profile makes
      ;; the uncorrected preview ineligible even if all rows are present.
      (if (i32.and (i32.ne (global.get $zoomPreview) (i32.const 0))
            (i32.eqz (i32.load $pool offset=8 (global.get $flowParts)))) (then
        (global.set $flowData (global.get $zoomPreview))
        (global.set $flowW (global.get $flowWidth))
        (global.set $flowH (global.get $flowHeight))
        (global.set $faceGuide (i32.const 0))
        (return)))))
    ;; Reuse the larger of the two temporary planes for the face window.
    (local.set $capacity (select (i32.const 9216) (call $faceGuideBytes) (global.get $cropReplay)))
    (if (i32.and (i32.ne (global.get $zoomPreview) (i32.const 0))
          (i32.gt_u (global.get $flowLength) (local.get $capacity))) (then
      (local.set $guide (global.get $zoomPreview))
      (local.set $capacity (global.get $flowLength))))
    (call $flowResetImage)
    (if (i32.eq (global.get $zoomPass) (i32.const 2)) (then
      (if (i32.le_u (call $rxBytes (global.get $boxW) (global.get $boxH)) (local.get $capacity))
        (then (global.set $flowData (local.get $guide))))))
    (if (i32.eq (global.get $zoomPass) (i32.const 3))
      (then
        (global.set $cropGuide (local.get $auto))
        (call $zoomAutoOpen (local.get $p) (local.get $guide) (local.get $capacity))
        (global.set $cropGuide (i32.const 0))))
    ;; The row sampler uses the complete profile assembled in pass one.
    (if (i32.eqz (call $zoomAutoRows)) (then (call $metaReset)))
    (call $jpegReplayInput))

  (func $jpegReplayInput
    (call $api_inputOpen (i32.const 0))
    (global.set $flowReplay (i32.load $pool (global.get $flowPrefix)))
    (global.set $flowToken (global.get $jpegReplayToken))
    (global.set $flowRemaining (i32.const 0))
    (global.set $flowState (i32.const 6)))

  ;; A saved inspection checkpoint may start here after the first scan header.
  (func $flowJpeg
    (local $scan v128)
    (local $op i32) (local $n i32) (local $m i32) (local $len i32) (local $p i32)
    (local $w i32) (local $h i32) (local $fit i32) (local $rotate i32) (local $ok i32)
    (local $shift i32)
    (local $used i32) (local $step i32) (local $row i32) (local $band i32)
    (local.set $used (global.get $inUsed))
    (local.set $step (global.get $jrStep))
    (local.set $row (global.get $jbRow))
    (local.set $band (global.get $jbState))
    (if (i32.or (i32.eq (global.get $zoomPass) (i32.const 1)) (i32.eq (global.get $losslessPass) (i32.const 1)))
      (then (call $jpegKeepInput (local.get $used))))
    (call $jpegStep (global.get $flowRemaining)) (local.set $len) (local.set $m) (local.set $n) (local.set $op)
    (global.set $jpegUnread (global.get $inUsed))
    (if (i32.eq (local.get $op) (i32.const 8))
      (then
        (call $flowCharge (local.get $n))
        (return)))
    (if (i32.or (i32.eq (local.get $op) (i32.const 9)) (i32.eq (local.get $op) (i32.const 10)))
      (then
        ;; A new band may reuse buffered entropy even at EOF. Reject a
        ;; retry only when no refill is possible and the decoder did
        ;; not consume input, change phase or advance the band.
        (if (i32.or (i32.le_u (local.get $n) (global.get $inUsed))
              (i32.and (global.get $flowEOF) (i32.eqz (i32.or (global.get $flowRemaining) (global.get $flowReplay)))))
          (then
            (if (i32.and
                  (i32.and (i32.eq (local.get $used) (global.get $inUsed)) (i32.eq (local.get $step) (global.get $jrStep)))
                  (i32.and (i32.eq (local.get $row) (global.get $jbRow)) (i32.eq (local.get $band) (global.get $jbState))))
              (then (call $flowFail (i32.const 1)) unreachable))))
        (call $flowFill (local.get $n))
        (global.set $flowPartial (i32.eq (local.get $op) (i32.const 10)))
        (return)))
    (if (i32.eq (local.get $op) (i32.const 11))
      (then
        (call $flowListAdd (global.get $flowScans) (call $poolCopy (local.get $n) (i32.sub (local.get $m) (local.get $n)))
          (i32.sub (local.get $m) (local.get $n)))
        (return)))
    (if (i32.eq (local.get $op) (i32.const 12))
      (then
        (if (i32.eq (global.get $zoomPass) (i32.const 1)) (then
          (if (global.get $cropReplay) (then (return)))
          (call $cropGuideOpen (global.get $flowW) (global.get $flowH)
            (i32.const 0) (i32.const 0) (i32.const 0) (i32.const 2))
          (call $zoomAutoOpen (global.get $flowTarget) (i32.const 0) (i32.const 0))
          (return)))
        (if (i32.eq (global.get $zoomPass) (i32.const 2)) (then
          (call $jpegCropRows (global.get $boxY) (global.get $boxH))
          (if (i32.eqz (global.get $flowData)) (then
            (call $surfaceReserve (call $rxBytes (global.get $boxW) (global.get $boxH)))))
          (return)))
        (if (i32.eqz (global.get $flowRows))
          (then
            (call $surfaceReserve (local.get $n))))
        (return)))
    (if (i32.eq (local.get $op) (i32.const 13))
      (then
        (if (i32.and (call $zoomWindowed) (i32.eqz (global.get $flowStage)))
          (then (call $zoomStrip (local.get $n) (local.get $m) (local.get $len)) (return)))
        (if (global.get $jbTiles) (then (call $bandsJpegTiles (local.get $n) (local.get $len)) (return)))
        (if (global.get $flowRows)
          (then
            (call $flowStrip (local.get $n) (local.get $len)))
          (else
            (memory.copy $pool 0 (call $intoPool (i32.add (global.get $flowData) (local.get $m)) (local.get $n) (local.get $len) (call $mainLimit)))))
        (return)))
    (if (i32.eq (local.get $op) (i32.const 14))
      (then
        (local.set $p (i32.load $pool (global.get $flowScans)))
        (loop $seek
          (if (i32.eqz (local.get $p)) (then (call $flowFail (i32.const 1)) unreachable))
          (local.set $scan (call $flowNode (local.get $p)))
          (if (local.get $m) (then
            (local.set $p (i32x4.extract_lane 2 (local.get $scan)))
            (local.set $m (i32.sub (local.get $m) (i32.const 1)))
            (br $seek))))
        (if (i32.gt_u (local.get $len) (i32x4.extract_lane 1 (local.get $scan)))
          (then (call $flowFail (i32.const 1)) unreachable))
        (memory.copy 0 $pool (call $fromPool (local.get $n) (i32x4.extract_lane 0 (local.get $scan)) (local.get $len) (call $mainLimit)))
        (return)))
    (if (i32.eq (local.get $op) (i32.const 5))
      (then
        (global.set $jbTiles (i32.const 0))
        (if (i32.eqz (global.get $flowOrientation))
          (then
            (global.set $flowOrientation (local.get $n))))
        (return)))
    (if (i32.eq (local.get $op) (i32.const 6))
      (then
        (global.set $jbTiles (i32.const 0))
        (if (call $zoomAutoRows) (then (return)))
        (call $metaPart (local.get $n) (local.get $m) (local.get $len))
        (return)))
    (if (i32.eq (local.get $op) (i32.const 15))
      (then
        (global.set $flowPacked (call $jpegSurface))
        (if (i32.eqz (global.get $flowPacked)) (then
          ;; Profile assembly reuses the input window.
          (call $flowJpegRaster (i32.load $pool offset=8 (global.get $flowParts)))))))
    (if (i32.or (i32.eq (local.get $op) (i32.const 7)) (i32.eq (local.get $op) (i32.const 15)))
      (then
        (if (i32.eq (global.get $zoomPass) (i32.const 1)) (then
          (if (global.get $zoomPreview) (then
            (call $finishPreview)
            (global.set $flowRows (i32.const 1))))
          ;; Apply the source color profile to the sampled pixels before detection.
          (if (global.get $cropReplay)
            (then
              (global.set $flowData (global.get $cropGuide))
              (global.set $flowW (i32.const 48)) (global.set $flowH (i32.const 48))
              (global.set $cropGuide (i32.const 0)))
            (else
              (global.set $flowData (global.get $faceGuide))
              (global.set $flowW (global.get $faceGuideW))
              (global.set $flowH (global.get $faceGuideH))
              (global.set $faceGuide (i32.const 0))))))
        (if (i32.eq (global.get $zoomPass) (i32.const 2)) (then
          (global.set $flowW (global.get $boxW)) (global.set $flowH (global.get $boxH))
          (global.set $flowSW (i32.const 0)) (global.set $flowSH (i32.const 0))))
        (call $flowDecoded)
        (if (call $zoomAutoRows)
          (then
            (global.set $flowSW (i32.const 0)) (global.set $flowSH (i32.const 0))
            (global.set $flowMeta (i32.const 0))))
        (return)))
    (if (i32.eq (local.get $op) (i32.const 1))
      (then
        (call $flowCheck (local.get $m) (local.get $len) (i32.const 1)) drop
        (global.set $flowCmyk (i32.ne (local.get $n) (i32.const 0)))
        (global.set $flowW (local.get $m))
        (global.set $flowH (local.get $len))
        (local.set $fit (i32.const -1))
        (if (global.get $flowReduce)
          (then
            (local.set $p (global.get $flowTarget))
            (local.set $w (i32.load16_u $pool offset=4 (local.get $p)))
            (local.set $h (i32.load16_u $pool offset=6 (local.get $p)))
            (local.set $fit (i32.load8_u $pool offset=10 (local.get $p)))
            (local.set $rotate (i32.mul (i32.load8_u $pool offset=8 (local.get $p)) (i32.const 90)))))
        ;; Aspect crop uses the requested ratio without resizing the source.
        (if (i32.eq (local.get $fit) (i32.const 5)) (then
          (local.set $w (i32.const 0)) (local.set $h (i32.const 0))))
        ;; A buffered transform needs the full field of view, not full resolution.
        ;; Both axes must cover the target and the crop model's sampling grid.
        (if (i32.and (global.get $routeBuffered)
              (i32.ne (i32.or (local.get $w) (local.get $h)) (i32.const 0))) (then
          (local.set $shift (call $jpegScale (local.get $m) (local.get $len)
            (call $targetAxes (call $maxU (local.get $w) (i32.const 48))
              (call $maxU (local.get $h) (i32.const 48)) (local.get $rotate) (global.get $flowOrientation))
            (i32.const 1)))
          (global.set $flowW (call $ceilShift (local.get $m) (local.get $shift)))
          (global.set $flowH (call $ceilShift (local.get $len) (local.get $shift)))
          (global.set $samplePadX (call $samplePadding (local.get $m) (local.get $shift)))
          (global.set $samplePadY (call $samplePadding (local.get $len) (local.get $shift)))
          (if (i32.and (i32.ne (local.get $shift) (i32.const 0))
              (i32.ne (i32.load8_u $pool offset=11 (local.get $p)) (i32.const 0)))
            (then (call $cropGuideOpen (local.get $m) (local.get $len) (i32.div_u (local.get $rotate) (i32.const 90))
              (i32.load8_u $pool offset=9 (local.get $p)) (global.get $flowOrientation)
              (i32.load8_u $pool offset=11 (local.get $p)))))
          ;; The row plan already owns the scale, including a zero shift.
          (local.set $w (i32.const 0)) (local.set $h (i32.const 0))))
        (if (call $needsOrientation (global.get $flowOrientation)) (then (global.set $zoomPass (i32.const 0))))
        (if (i32.and (i32.eq (global.get $zoomPass) (i32.const 1)) (i32.ne (global.get $cropReplay) (i32.const 0)))
          (then
            (if (call $cropReplayFits (local.get $shift))
              (then
                ;; Open before jpegBind so the coefficient window includes the guide halo.
                (call $cropGuideOpen (global.get $flowW) (global.get $flowH)
                  (i32.const 0) (i32.const 0) (i32.const 0) (i32.const 1)))
              (else (global.set $zoomPass (i32.const 0))))))
        (if (i32.eqz (call $zoomAutoRows)) (then
          (call $flowGridOpen (i32.const 0) (local.get $shift))
          (if (i32.ne (global.get $flowRows) (i32.const 1)) (then (global.set $zoomPass (i32.const 0))))))
        (if (i32.eq (global.get $losslessPass) (i32.const 1)) (then
          ;; Replaying a much larger source can cost more than the partitions.
          ;; Keep the single pass for small outputs and reductions below 1/4 area.
          (if (i32.or (i32.or (i32.eqz (global.get $flowGrid))
                (i32.lt_u (global.get $flowLength) (i32.mul (local.get $m) (local.get $len))))
                (i32.eqz (call $largeRaster (global.get $flowWidth) (global.get $flowHeight))))
            (then (global.set $losslessPass (i32.const 0))))))
        ;; Group encoders retain their own rows independently of the decoder.
        (if (global.get $flowGrid) (then
          (if (i32.or (i32.eq (global.get $outputKind) (i32.const 2))
                (i32.and (i32.eq (global.get $outputKind) (i32.const 1))
                  (i32.eq (global.get $band_sinkMode) (i32.const 2))))
            (then (global.set $jbWindowRows (i32.const 128))))))
        (if (global.get $flowOutputRows) (then (local.set $shift (global.get $flowRowShift))))
        ;; A direct opaque VP8 sink may consume JPEG tiles only when no
        ;; metadata, transform or composition still needs the RGB rows.
        (global.set $jbTiles (i32.const 0))
        (block $rgba
          (br_if $rgba (i32.eqz (i32.and (global.get $flowVp8) (global.get $flowGrid))))
          (br_if $rgba (i32.ne (global.get $flowRows) (i32.const 2)))
          ;; A reduced IDCT can leave only an identity window. Verify the
          ;; resolved stage and geometry, independent of requested dimensions.
          (if (global.get $flowSteps) (then
            (br_if $rgba (i32.ne (global.get $flowSteps) (i32.const 1)))
            (br_if $rgba (i32.eqz (global.get $flowOutputRows)))
            (br_if $rgba (i32.ne (global.get $flowWidth) (call $ceilShift (global.get $flowW) (local.get $shift))))
            (br_if $rgba (i32.ne (global.get $flowHeight) (call $ceilShift (global.get $flowH) (local.get $shift))))))
          (if (global.get $flowStage) (then
            (br_if $rgba (call $pipeline.stageRows.i32.load.56 (call $bandsRecord (global.get $flowStage))))
            (br_if $rgba (i32.ne (call $pipeline.stageRows.i32.load.8 (call $bandsRecord (global.get $flowStage))) (i32.const 1)))
            (br_if $rgba (i64.ne (call $pipeline.stageRows.i64.load.36 (call $bandsRecord (global.get $flowStage))) (i64.const 0)))
            (br_if $rgba (i64.ne (call $pipeline.stageRows.i64.load.12 (call $bandsRecord (global.get $flowStage)))
              (call $pipeline.stageRows.i64.load.20 (call $bandsRecord (global.get $flowStage)))))))
          (br_if $rgba (i32.or (global.get $flowHasExif) (global.get $flowOrientation)))
          (br_if $rgba (i32.or (global.get $flowColorBand) (global.get $flowCmyk)))
          (br_if $rgba (i32.or (global.get $flowFieldCount) (i32.load $pool offset=8 (global.get $flowParts))))
          (global.set $jbTiles (global.get $band_stripLossy)))
        (call $api_jpegBind (global.get $flowRows) (local.get $w) (local.get $h) (local.get $fit) (local.get $rotate)
            (global.get $flowOrientation) (global.get $flowVp8) (local.get $shift)) (global.set $flowSH) (global.set $flowSW) (global.set $flowH) (global.set $flowW) (local.set $ok)
        (if (i32.eqz (i32.ge_s (local.get $ok) (i32.const 0)))
          (then
            (call $flowFail (i32.const 9)) unreachable))
        (return)))
    (if (i32.eq (local.get $op) (i32.const -4))
      (then
        (call $flowFail (i32.const 9)) unreachable))
    (if (i32.eq (local.get $op) (i32.const -2))
      (then
        (call $flowFail (i32.const 10)) unreachable))
    (call $flowFail (select (i32.const 20) (i32.sub (i32.const 19) (local.get $m)) (i32.eq (local.get $op) (i32.const -1)))) unreachable)

  (func $flowPngStart (param $chunk i32)
    (global.set $flowChunk (local.get $chunk))
    (global.set $flowOffset (i32.const 0))
    (global.set $flowResult (i32.const 0))
    (global.set $flowState (i32.const 8))
    (call $api_pngBegin))

  (func $flowPngRead (param $p i32) (param $n i32)
    (local $i i32) (local $src i32) (local $size i32) (local $next i32)
    (if (global.get $flowChunk)
      (then
        (call $flowBytesPart (global.get $flowChunk)) drop (local.set $next) (local.set $size) (local.set $src)
        (if (i32.gt_u (global.get $flowOffset) (local.get $size)) (then unreachable))
        (local.set $i (call $minU (local.get $n) (i32.sub (local.get $size) (global.get $flowOffset))))
        (memory.copy 0 $pool (call $fromPool (local.get $p) (i32.add (local.get $src) (global.get $flowOffset)) (local.get $i) (call $mainLimit)))
        (global.set $flowOffset (i32.add (global.get $flowOffset) (local.get $i)))
        (if (i32.eq (global.get $flowOffset) (local.get $size))
          (then
            (global.set $flowChunk (local.get $next))
            (global.set $flowOffset (i32.const 0))))
        (global.set $flowResult (local.get $i))
        (return)))
    (if (i32.eqz (i32.eqz (global.get $flowNested)))
      (then
        (call $flowFail (i32.const 1)) unreachable))
    (if (global.get $inUsed)
      (then
        (global.set $flowResult (call $minU (local.get $n) (global.get $inUsed)))
        (call $decStage (local.get $p) (global.get $flowResult))
        (call $inputDrop (global.get $flowResult))
        (return)))
    (call $flowWant (i32.const 0) (local.get $p) (local.get $n))
    (global.set $flowPartial (i32.const 2)))

  (func $previewStart
    (local $w i32) (local $h i32) (local $n i32)
    (call $api_previewOpen (global.get $flowW) (global.get $flowH) (i32.const 0)) (global.set $flowPitch) (local.set $n) (global.set $flowPreview) (local.set $h) (local.set $w)
    (if (local.get $n)
      (then
        (global.set $flowRows (i32.const 3))
        (global.set $flowSW (global.get $flowW))
        (global.set $flowSH (global.get $flowH))
        (global.set $flowW (local.get $w))
        (global.set $flowH (local.get $h))
        (global.set $flowLength (local.get $n))
        (if (i32.eqz (global.get $flowOutputRows))
          (then (global.set $flowData (call $poolAlloc (local.get $n))))))))

  (func $flowPng
    (local $op i32) (local $ptr i32) (local $offset i32) (local $n i32) (local $dest i32)
    (local $scratch i32) (local $hdr f64)
    (call $api_pngDrive (global.get $flowResult) (global.get $flowLength)) drop (local.set $n) (local.set $offset) (local.set $ptr) (local.set $op)
    (global.set $flowResult (i32.const 0))
    (if (i32.eqz (local.get $op))
      (then
        (if (global.get $flowPtr)
          (then
            (if (global.get $flowFieldCount)
              (then
                (call $flowMaterialize))
              (else
                (call $canvasInput (global.get $flowPtr) (global.get $flowLength))
                (global.set $flowPtr (global.get $input))))))
        (call $flowDecoded)
        (return)))
    (if (i32.eq (local.get $op) (i32.const 4))
      (then
        ;; A late ancillary record can reuse the space above the row decoder.
        (if (global.get $flowPtr)
          (then
            (if (i32.gt_u (i32.add (local.get $ptr) (local.get $n)) (global.get $flowPtr))
              (then
                (call $flowMaterialize)))))
        (call $flowPngRead (local.get $ptr) (local.get $n))
        (return)))
    (if (i32.eq (local.get $op) (i32.const 5))
      (then
        (if (i32.eqz (global.get $flowNested))
          (then
            (call $flowCharge (i32.const 0))))
        (return)))
    (if (i32.eq (local.get $op) (i32.const 6))
      (then
        (global.set $flowW (local.get $ptr))
        (global.set $flowH (local.get $offset))
        (call $flowCheck (local.get $ptr) (local.get $offset) (i32.const 1)) drop
        (return)))
    (if (i32.eq (local.get $op) (i32.const 9))
      (then
        (if (i32.eqz (global.get $flowNested))
          (then
            (global.set $flowOrientation (local.get $ptr))))
        (return)))
    (if (i32.eq (local.get $op) (i32.const 7))
      (then
        (if (i32.eqz (global.get $flowNested))
          (then
            (call $metaField (local.get $ptr) (local.get $offset) (local.get $n))))
        (return)))
    (if (i32.eq (local.get $op) (i32.const 8))
      (then
        (if (local.get $offset)
          (then
            (local.set $hdr (call $metaPlan (i32.const 0) (i32.const 0)))))
        (call $flowGridOpen (local.get $ptr) (i32.const 0))
        (call $api_pngBind (i32.lt_u (i32.sub (global.get $flowRows) (i32.const 1)) (i32.const 2)) (i32.const 0) (global.get $flowLength)
            (f32.demote_f64 (local.get $hdr))) (global.set $flowMapped) (local.set $scratch) (local.set $n) drop (local.set $dest)
        (if (i32.eqz (i32.ge_s (local.get $dest) (i32.const 0)))
          (then
            (call $flowFail (i32.const 11)) unreachable))
        (if (i32.eq (local.get $dest) (i32.const 3))
          (then
            (if (i32.eqz (global.get $flowOutputRows)) (then (call $previewStart)))
            (global.set $flowPreview (local.get $scratch))))
        (if (i32.eqz (local.get $dest))
          (then
            (global.set $flowLength (local.get $n))
            ;; Keep sequential rows above decoder scratch for the next canvas operation.
            ;; Interlaced rows and animation frames require persistent random access.
            (if (i32.or (global.get $flowNested) (global.get $pngInterlace))
              (then
                (global.set $flowData (call $poolZero (local.get $n))))
              (else
                (global.set $flowPtr (i32.and (i32.add (global.get $prScratch) (i32.const 79)) (i32.const -16)))
                (call $mmReserve (global.get $flowPtr) (local.get $n))))))
        (return)))
    (if (i32.eq (local.get $op) (i32.const 3))
      (then
        (memory.copy 0 $pool (call $fromPool (local.get $ptr) (i32.add (global.get $flowData) (local.get $offset)) (local.get $n) (call $mainLimit)))
        (return)))
    (if (i32.eq (local.get $op) (i32.const 2))
      (then
        (call $flowLine (local.get $ptr) (local.get $n) (local.get $offset))
        (return)))
    (if (global.get $flowPtr)
      (then
        (memory.copy 0 0 (call $copySpan (i32.add (global.get $flowPtr) (local.get $offset)) (local.get $ptr) (local.get $n) (call $mainLimit) (call $mainLimit))))
      (else
        (memory.copy $pool 0 (call $intoPool (i32.add (global.get $flowData) (local.get $offset)) (local.get $ptr) (local.get $n) (call $mainLimit))))))

  (func $flowRiff
    (local $id i32) (local $n i32) (local $w i32) (local $h i32) (local $x i32)
    (local $y i32) (local $ms i32) (local $dispose i32) (local $action i32) (local $cost i32)
    (local $p i32) (local $bytes i32) (local $alloc i32) (local $before i32) (local $after i32)
    (if (i32.eqz (global.get $flowRiffOpen))
      (then
        (local.set $n (call $api_riffBegin))
        (if (i32.eqz (i32.ne (local.get $n) (i32.const -1)))
          (then
            (call $flowFail (i32.const 6)) unreachable))
        (if (i32.lt_s (local.get $n) (i32.const 0))
          (then
            (call $flowFill (i32.sub (i32.const 0) (local.get $n)))
            (return)))
        (call $api_riffOpen (local.get $n) (i32.const 0))
        (global.set $flowRiffOpen (i32.const 1))
        (global.set $flowW (i32.const 0))
        (global.set $flowH (i32.const 0))))
    (call $api_riffStep (global.get $flowInner) (global.get $flowReadPlane)
        (i32.ne (global.get $flowOrientation) (i32.const 0)) (i32.ne (global.get $flowIcc) (i32.const 0))
        ;; ALPH may have already opened the reduced row consumer. The RIFF
        ;; frame header must still agree with the original VP8X dimensions.
        (select (global.get $flowSW) (global.get $flowW) (i32.eq (global.get $flowRows) (i32.const 3)))
        (select (global.get $flowSH) (global.get $flowH) (i32.eq (global.get $flowRows) (i32.const 3)))
        (global.get $flowMulti) (i32.eqz (global.get $flowAnimated))) (local.set $cost) (local.set $action) drop (local.set $dispose) (local.set $ms) (local.set $y) (local.set $x) (local.set $h) (local.set $w) (local.set $n) (local.set $id)
    (if (i32.lt_s (local.get $id) (i32.const 0))
      (then
        (call $flowFill (local.get $n))
        (return)))
    (if (local.get $cost)
      (then
        (call $flowCharge (local.get $cost))))
    (if (i32.eqz (local.get $id))
      (then
        (if (global.get $flowNested)
          (then
            (call $flowDecoded)
            (return)))
        (if (global.get $flowInner)
          (then
            (if (i32.eqz (global.get $flowFirst))
              (then
                (global.set $flowFirst (global.get $flowData))))
            (call $flowResetImage)
            (global.set $flowW (global.get $flowCW))
            (global.set $flowH (global.get $flowCH))
            (global.set $flowReadPlane (i32.const 1))
            (global.set $flowInner (i32.const 0))
            (global.set $flowMaskSize (i32.const 0))
            (return)))
        (if (global.get $flowMulti)
          (then
            (call $framesBegin)
            (return)))
        (if (i32.eqz (i32.ge_s (local.get $action) (i32.const 0)))
          (then
            (call $flowFail (i32.const 12)) unreachable))
        (if (local.get $action)
          (then
            (call $riffFirst (global.get $flowW) (global.get $flowH) (global.get $flowColor)) (local.set $after) (local.set $before) (local.set $alloc) (local.set $bytes)
            (global.set $flowData (global.get $flowFirst))
            (if (local.get $bytes)
              (then
                (call $frameCopy (local.get $bytes) (local.get $alloc) (local.get $before) (local.get $after)
                  (i32.const 0))))))
        (call $flowDecoded)
        (return)))
    (if (i32.eq (local.get $id) (i32.const 1))
      (then
        (global.set $flowW (local.get $w))
        (global.set $flowH (local.get $h))
        (global.set $flowHasExif (i32.ne (local.get $action) (i32.const 0)))
        (call $flowCheck (local.get $w) (local.get $h) (i32.const 1)) drop))
    (if (i32.eq (local.get $id) (i32.const 2))
      (then
        (global.set $flowLoop (local.get $action))
        (global.set $flowColor (local.get $x))
        (return)))
    (if (i32.eq (local.get $id) (i32.const 3))
      (then
        (call $flowCheck (global.get $flowW) (global.get $flowH) (i32.const 2)) drop
        (if (i32.eqz (i32.ge_s (local.get $action) (i32.const 0)))
          (then
            (call $flowFail (i32.const 13)) unreachable))
        (global.set $flowCW (global.get $flowW))
        (global.set $flowCH (global.get $flowH))
        (if (global.get $flowMulti)
          (then
            (local.set $p (call $poolAlloc (local.get $n)))
            (call $frameAdd (local.get $p) (local.get $n) (local.get $w) (local.get $h))
            (call $flowConsume (i32.const 2) (local.get $p) (local.get $n))
            (return)))
        (global.set $flowInner (i32.const 1))
        (global.set $flowReadPlane (local.get $action))
        (global.set $flowW (local.get $w))
        (global.set $flowH (local.get $h))
        (call $api_riffOpen (local.get $n) (i32.const 1))
        (return)))
    (if (i32.or (i32.eq (local.get $id) (i32.const 4))
        (i32.and (i32.eq (local.get $id) (i32.const 5)) (i32.ne (local.get $action) (i32.const 0))))
      (then
        (global.set $flowAlpha (i32.eq (local.get $id) (i32.const 4)))
        (if (i32.eqz (global.get $flowAlpha))
          (then
            (global.set $flowW (local.get $w))
            (global.set $flowH (local.get $h))
            (call $flowCheck (local.get $w) (local.get $h) (i32.const 1)) drop))
        (if (i32.eqz (global.get $flowRows))
          (then
            ;; A separate ALPH chunk opens the sink before VP8. A bare VP8
            ;; plane is opaque. VP8L can carry alpha inside its payload.
            (call $flowGridOpen (i32.ne (local.get $action) (i32.const 6)) (i32.const 0))))
        (if (i32.eqz (i32.or (global.get $flowAlpha) (global.get $flowRows)))
          (then
            (call $previewStart)))
        (call $api_planeOpen (select (i32.const 4) (local.get $action) (global.get $flowAlpha)) (local.get $n)
          (select (global.get $flowSW) (global.get $flowW) (i32.eq (global.get $flowRows) (i32.const 3)))
          (select (global.get $flowSH) (global.get $flowH) (i32.eq (global.get $flowRows) (i32.const 3)))
          (i32.and (i32.ne (global.get $flowRows) (i32.const 0))
            (i32.eqz (i32.and (global.get $flowAlpha) (i32.eq (global.get $flowRows) (i32.const 3)))))
          (i32.and (i32.ne (global.get $flowRows) (i32.const 0)) (i32.ne (global.get $flowRows) (i32.const 3)))
          (select (i32.const 0) (global.get $flowMaskSize)
            (i32.and (global.get $flowOutputRows) (i32.eq (global.get $flowRows) (i32.const 3)))))
        (global.set $flowState (i32.const 10))
        (return)))
    (if (i32.eq (local.get $id) (i32.const 7))
      (then
        (global.set $flowState (i32.const 19))
        (global.set $flowExifPtr (local.get $x))
        (global.set $flowExifN (local.get $ms))
        (global.set $flowSkip (local.get $dispose))
        (global.set $flowExifSize (local.get $n))
        (call $flowConsume (i32.const 3) (i32.const 0) (local.get $y))
        (return)))
    (if (i32.eq (local.get $id) (i32.const 8))
      (then
        (global.set $flowIcc (call $poolAlloc (local.get $n)))
        (global.set $flowIccSize (local.get $n))
        (call $flowConsume (i32.const 2) (global.get $flowIcc) (local.get $n))
        (return)))
    (call $flowConsume (i32.const 3) (i32.const 0) (local.get $n)))

  (func $flowExif
    (if (global.get $flowExifN)
      (then
        (call $flowConsume (i32.const 0) (global.get $flowExifPtr) (global.get $flowExifN))
        (global.set $flowExifN (i32.const 0))
        (return)))
    (global.set $flowOrientation (call $exifOrientation (global.get $input) (global.get $flowExifSize)))
    (call $flowConsume (i32.const 3) (i32.const 0) (global.get $flowSkip))
    (global.set $flowState (i32.const 9)))

  ;; Only a short transform table is recoverable. Clear the retry flag before consuming bytes.
  (func $flowPlane
    (local $op i32) (local $p i32) (local $offset i32) (local $n i32)
    (global.set $flowRecover (i32.const 1))
    (call $api_planeNext) (local.set $n) (local.set $offset) (local.set $p) (local.set $op)
    (global.set $flowRecover (i32.const 0))
    (if (i32.eqz (local.get $op))
      (then
        (global.set $flowState (i32.const 9))
        (return)))
    (if (i32.eqz (i32.ne (local.get $op) (i32.const -3)))
      (then
        (call $flowFail (i32.const 14)) unreachable))
    (if (i32.lt_s (local.get $op) (i32.const 0))
      (then
        (call $flowConsume (select (i32.const 0) (i32.const 3) (i32.eq (local.get $op) (i32.const -1))) (local.get $p)
          (local.get $n))
        (return)))
    (if (i32.eq (local.get $op) (i32.const 2))
      (then
        (call $flowLine (local.get $p) (local.get $n) (local.get $offset))
        (return)))
    (if (i32.or (i32.eq (local.get $op) (i32.const 3)) (i32.eq (local.get $op) (i32.const 4)))
      (then
        (memory.copy 0 $pool (call $fromPool (local.get $p) (i32.add (select (global.get $flowMask) (global.get $flowData) (i32.eq (local.get $op) (i32.const 4)))
            (local.get $offset)) (local.get $n) (call $mainLimit)))
        (return)))
    (if (i32.eq (local.get $op) (i32.const 5))
      (then
        (if (global.get $flowAlpha)
          (then
            (global.set $flowMask (call $poolCopy (local.get $p) (local.get $n)))
            (global.set $flowMaskSize (local.get $n)))
          (else
            (global.set $flowData (call $poolCopy (local.get $p) (local.get $n)))))
        (global.set $flowState (i32.const 9))
        (return)))
    (if (i32.eq (local.get $op) (i32.const 6))
      (then
        (if (global.get $flowAlpha)
          (then
            (global.set $flowMask (call $poolAlloc (local.get $n)))
            (global.set $flowMaskSize (local.get $n)))
          (else
            (global.set $flowData (call $poolAlloc (local.get $n)))))
        (return)))
    (if (i32.eq (local.get $op) (i32.const 7))
      (then
        (global.set $flowPreview (local.get $p))
        (return)))
    (memory.copy $pool 0 (call $intoPool (i32.add (select (global.get $flowMask) (global.get $flowData) (global.get $flowAlpha)) (local.get $offset)) (local.get $p) (local.get $n) (call $mainLimit))))

  (func $streamRecover (export "streamRecover") (result i32)
    (local $n i32) (local $p i32)
    (if (i32.eq (global.get $flowRecover) (i32.const 2))
      (then
        (global.set $flowRecover (i32.const 0))
        (global.set $flowIcc (i32.const 0))
        (global.set $flowIccSize (i32.const 0))
        (global.set $flowIgnore (i32.const 1))
        (return (i32.const 1))))
    (if (i32.eq (global.get $flowRecover) (i32.const 1))
      (then
        (global.set $flowRecover (i32.const 0))
        (call $api_planeRetry) (local.set $p) (local.set $n)
        (if (local.get $n)
          (then
            (call $flowConsume (i32.const 0) (local.get $p) (local.get $n))
            (return (i32.const 1))))))
    (i32.const 0))
