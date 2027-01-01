  (global $flowStride (mut i32) (i32.const 0))
  (global $flowBand (mut i32) (i32.const 0))
  (global $flowColorBand (mut i32) (i32.const 0))
  (global $flowBandSize (mut i32) (i32.const 0))
  (global $flowWidth (mut i32) (i32.const 0))
  (global $flowHeight (mut i32) (i32.const 0))
  (global $flowRewind (mut i32) (i32.const 0))
  (global $flowRowShift (mut i32) (i32.const 0))
  (global $flowOutputRows (mut i32) (i32.const 0))
  (global $flowFinalBand (mut i32) (i32.const 0))
  (func $openPreview (param $w i32) (param $h i32)
    (call $previewAt (local.get $w) (local.get $h) (call $poolAlloc (call $rxBytes (local.get $w) (local.get $h)))))

  (func $previewAt (param $w i32) (param $h i32) (param $data i32)
    (global.set $flowSW (global.get $flowW))
    (global.set $flowSH (global.get $flowH))
    (global.set $flowWidth (local.get $w))
    (global.set $flowHeight (local.get $h))
    (global.set $flowLength (call $rxBytes (local.get $w) (local.get $h)))
    (global.set $flowData (local.get $data))
    (global.set $flowRows (i32.const 2)))

  (func $finishPreview
    (if (i32.ne (global.get $flowCursor) (global.get $flowLength)) (then unreachable))
    (global.set $flowW (global.get $flowWidth))
    (global.set $flowH (global.get $flowHeight))
    (global.set $flowStage (i32.const 0))
    (global.set $guideStage (i32.const 0))
    (global.set $flowCursor (i32.const 0)))

  ;; A row consumer may be a canvas, a chain of transforms or a thumbnail.
  ;; The strip encoder and decoder have independent memories and live concurrently.
  (func $flowGridOpen (param $alpha i32) (param $reduced i32)
    (local $mode i32) (local $w i32) (local $h i32) (local $p i32) (local $i i32)
    (local $color i32) (local $stream i32) (local $mark i32)
    (local.set $p (global.get $flowTarget))
    (block $plan
      (if (i32.or (global.get $flowInner) (global.get $flowNested))
        (then (local.set $mode (i32.const 1)) (br $plan)))
      (if (i32.eq (global.get $flowFormat) (i32.const 5)) (then
        ;; Keep the existing sampler for reduced IDCT and interlaced input.
        (block $canvas
          (br_if $canvas (i32.or (local.get $reduced) (global.get $flowMulti)))
          (br_if $canvas (i32.or (global.get $flowHasExif) (global.get $flowOrientation)))
          (br_if $canvas (i32.and (i32.eq (global.get $flowKind) (i32.const 2)) (global.get $pngInterlace)))
          (br_if $canvas (i32.eqz (call $gifSimpleRows (global.get $flowW) (global.get $flowH))))
          (global.set $flowReduce (i32.const 0))
          (br $plan))))
      ;; A pending profile must be applied before filtering the pixels.
      (if (i32.eqz (i32.or (i32.or (global.get $flowFieldCount) (i32.load $pool offset=8 (global.get $flowParts)))
          (i32.or (global.get $flowHasExif)
            (i32.and (i32.eq (global.get $flowKind) (i32.const 2)) (global.get $pngInterlace)))))
        (then (if (call $reduceRowsOpen (global.get $routeBuffered)) (then (return)))))
      (call $api_inputGrid (global.get $flowW) (global.get $flowH) (global.get $flowHasExif)
          (global.get $flowOrientation) (i32.load16_u $pool offset=4 (local.get $p))
          (i32.load16_u $pool offset=6 (local.get $p))
          (i32.ne (i32.load8_u $pool offset=13 (local.get $p)) (i32.const 0))
          (i32.load8_u $pool offset=10 (local.get $p))) (local.set $h) (local.set $w) (local.set $mode))
    (if (i32.eq (local.get $mode) (i32.const 1))
      (then
        (if (call $flowCheck (global.get $flowW) (global.get $flowH) (i32.const 2))
          (then
            (global.set $flowRows (i32.const 1))
            ;; A face zoom supplies its own guide or cropped canvas.
            (if (call $zoomWindowed) (then (return)))
            (global.set $flowLength (call $flowPixels))
            (global.set $flowData (call $poolZero (global.get $flowLength)))))
        (return)))
    (local.set $mark (global.get $flowTop))
    (call $api_work.reset)
    (call $api_work.stageBegin (global.get $flowW) (global.get $flowH) (local.get $alpha) (local.get $w)
      (local.get $h) (i32.eq (local.get $mode) (i32.const 2)))
    (if (i32.eq (local.get $mode) (i32.const 2))
      (then
        (call $openPreview (local.get $w) (local.get $h)))
      (else
        (if (global.get $flowSteps)
          (then
            (loop $steps
              (call $bandsPlan (local.get $i))
              (local.set $i (i32.add (local.get $i) (i32.const 1)))
              (br_if $steps (i32.lt_u (local.get $i) (global.get $flowSteps))))))
        (call $api_work.stageFinish (global.get $flowFormat)) (local.set $color) (local.set $alpha) (local.set $h) (local.set $w) (local.set $stream)
        (if (i32.eqz (i32.ge_s (local.get $stream) (i32.const 0)))
          (then
            (call $flowFail (i32.const 14)) unreachable))
        ;; Adam7 needs a canvas. Keep the geometry checks above, then
        ;; discard the tentative row records before decoding the passes.
        (if (i32.and (i32.eq (global.get $flowKind) (i32.const 2)) (global.get $pngInterlace))
          (then
            (global.set $work_stTop (i32.const 0))
            (call $poolRewind (local.get $mark))
            (return)))
        ;; A row plan owns the color stage unless the final strip writer
        ;; must apply the source profile itself.
        (if (i32.or (i32.eqz (local.get $stream)) (i32.ge_u (global.get $flowFormat) (i32.const 5))) (then
          (local.set $color (i32.const 1))
          (global.set $flowOutputRows (i32.const 1))))
        (global.set $flowRows (i32.const 2))
        (if (i32.and (global.get $flowOutputRows) (global.get $flowReduce))
          (then (call $planSourceRows (local.get $p))))
        (if (call $needsOrientation (global.get $flowOrientation))
          (then (call $flowFail (i32.const 17)) unreachable))
        (call $outputOpen (local.get $w) (local.get $h) (local.get $alpha) (local.get $color) (i32.const 0))))
    ;; ICC staging and row storage share the start of the workspace.
    ;; Finish joining the profile before opening any persistent rows.
    (if (global.get $flowColorBand) (then (call $metaProfileWork)))
    (call $bandsStages (local.get $color) (local.get $alpha)))

  (func $planSourceRows (param $p i32)
    (local $w i32) (local $h i32) (local $fit i32)
    (local.set $fit (i32.load8_u $pool offset=10 (local.get $p)))
    (if (i32.or (i32.load16_u $pool offset=8 (local.get $p))
          (i32.or (i32.load8_u $pool offset=13 (local.get $p)) (i32.eq (local.get $fit) (i32.const 5))))
      (then (return)))
    (local.set $w (i32.load16_u $pool offset=4 (local.get $p)))
    (local.set $h (i32.load16_u $pool offset=6 (local.get $p)))
    (if (i32.eqz (i32.or (local.get $w) (local.get $h))) (then (return)))
    (if (i32.eq (global.get $flowKind) (i32.const 1))
      (then
        (global.set $flowRowShift (call $jpegScale (global.get $flowW) (global.get $flowH)
          (local.get $w) (local.get $h) (i32.lt_u (i32.sub (local.get $fit) (i32.const 3)) (i32.const 4)))))
      (else
        (if (call $largeRaster (global.get $flowW) (global.get $flowH))
          (then (call $previewStart))))))

  (func $bandsPlan (param $i i32)
    (local $p i32) (local $turn i32) (local $axes i32) (local $w i32) (local $h i32)
    (local $fit i32) (local $gx f64) (local $gy f64) (local $radius i32) (local $pixel i32)
    (local $action i32)
    (local.set $p (call $flowStepAt (local.get $i)))
    (if (i32.load $pool (local.get $p))
      (then
        (call $api_work.pipeOverlay))
      (else
        (local.set $turn (i32.load8_u $pool offset=8 (local.get $p)))
        (local.set $axes (i32.load8_u $pool offset=9 (local.get $p)))
        (local.set $w (i32.load16_u $pool offset=4 (local.get $p)))
        (local.set $h (i32.load16_u $pool offset=6 (local.get $p)))
        (local.set $fit (i32.load8_u $pool offset=10 (local.get $p)))
        (local.set $gx (f64.load $pool offset=48 (local.get $p)))
        (local.set $gy (f64.load $pool offset=56 (local.get $p)))
        (call $flowSetup1 (local.get $p)) (local.set $pixel) (local.set $radius)
        (if (i32.eqz (i32.load8_u $pool offset=12 (local.get $p)))
          (then
            (local.set $pixel (i32.const 0))))
        (i32.store $pool offset=40 (local.get $p) (local.get $radius))
        (i32.store $pool offset=44 (local.get $p) (local.get $pixel))))
    (global.set $boxX (i32.const 0))
    (global.set $boxY (i32.const 0))
    (global.set $boxW (i32.const 0))
    (global.set $boxH (i32.const 0))
    (global.set $boxPixel (i32.const 0))
    (loop $plan
      (call $api_work.stagePlan (local.get $i) (local.get $turn) (local.get $axes) (local.get $w) (local.get $h)
          (local.get $fit) (local.get $gx) (local.get $gy) (local.get $radius) (local.get $pixel)
          (global.get $boxX) (global.get $boxY) (global.get $boxW) (global.get $boxH) (global.get $boxPixel)) (global.set $flowHeight) (global.set $flowWidth) (local.set $action)
      (if (i32.eqz (i32.ge_s (local.get $action) (i32.const 0)))
        (then
          (call $flowFail (i32.const 14)) unreachable))
      (if (local.get $action)
        (then
          (call $flowBox (local.get $p) (global.get $flowWidth) (global.get $flowHeight)
            (i32.eq (local.get $action) (i32.const 6)))
          (br $plan)))))

  ;; The input lease, two AVIF length arrays and the first 15 live row
  ;; slots share one page. Only the row bank extends into later pages.
  ;; Slot zero terminates the chain and is never dereferenced.

  (func $channelReserve (param $end i32)
    (local $need i32)
    (if (i32.gt_u (local.get $end) (i32.const 536870912))
      (then (call $flowFail (i32.const 2)) unreachable))
    (local.set $need (call $mmPages (local.get $end)))
    (if (i32.gt_u (local.get $need) (memory.size $bandIO)) (then
      (if (i32.eq (memory.grow $bandIO (i32.sub (local.get $need) (memory.size $bandIO))) (i32.const -1))
        (then (call $flowFail (i32.const 2)) unreachable)))))

  (func $stageReserve (param $index i32) (result i32)
    (local $p i32)
    (if (i32.ge_u (local.get $index) (i32.const 2096912))
      (then (call $flowFail (i32.const 2)) unreachable))
    (local.set $p (i32.shl (local.get $index) (i32.const 8)))
    (call $channelReserve (i32.add (local.get $p) (i32.const 61696)))
    (local.get $p))

  (func $bandsRecord (param $index i32) (result i32)
    (local $slots i32)
    (local.set $slots (i32.shl (memory.size $bandIO) (i32.const 8)))
    (if (i32.ge_u (i32.sub (local.get $index) (i32.const 1)) (global.get $work_stCount)) (then unreachable))
    (if (i32.le_u (local.get $slots) (i32.const 240)) (then unreachable))
    (if (i32.ge_u (local.get $index) (i32.sub (local.get $slots) (i32.const 240))) (then unreachable))
    (i32.shl (local.get $index) (i32.const 8)))

  (func $stageNext (param $index i32) (result i32)
    (call $pipeline.stageRows.i32.load.56 (call $bandsRecord (local.get $index))))

  ;; Open the downstream sink first. Reversing each link in place leaves
  ;; a forward chain for the row reader without a second descriptor table.
  (func $bandsStages (param $color i32) (param $alpha i32)
    (local $id i32) (local $p i32) (local $slot i32) (local $op i32) (local $w i32) (local $h i32)
    (local $sw i32) (local $sh i32) (local $x i32) (local $y i32)
    (local $ctx i32) (local $cap i32) (local $out i32) (local $blank i32) (local $tmp i32)
    (if (local.get $color) (then
      (call $metaProfileWork)
      (local.set $color (call $work_colorNeeded (global.get $flowMapped) (global.get $flowFieldCount)
        (global.get $flowCmyk) (global.get $flowIcc)))))
    (loop $open
      (if (i32.eqz (global.get $work_stTop)) (then
        (if (i32.eqz (local.get $color)) (then (return)))
        (local.set $color (i32.const 0))
        (call $work_stPush (i32.const -1) (i32.const 0) (i32.const 8)
          (global.get $flowW) (global.get $flowH) (global.get $flowW) (global.get $flowH)
          (global.get $flowW) (global.get $flowH) (i32.const 0) (i32.const 0)
          (i32.const 0) (i32.const 0) (i32.const 0))))
      (local.set $id (global.get $work_stTop))
      (local.set $p (call $bandsRecord (local.get $id)))
      (global.set $work_stTop (call $pipeline.stageRows.i32.load.56 (local.get $p)))
      (if (i32.ge_u (global.get $work_stTop) (local.get $id)) (then unreachable))
      (local.set $slot (call $pipeline.stageRows.i32.load (local.get $p)))
      (local.set $op (call $pipeline.stageRows.i32.load.8 (local.get $p)))
      (local.set $w (call $pipeline.stageRows.i32.load.12 (local.get $p)))
      (local.set $h (call $pipeline.stageRows.i32.load.16 (local.get $p)))
      (local.set $sw (call $pipeline.stageRows.i32.load.28 (local.get $p)))
      (local.set $sh (call $pipeline.stageRows.i32.load.32 (local.get $p)))
      (local.set $x (call $pipeline.stageRows.i32.load.36 (local.get $p)))
      (local.set $y (call $pipeline.stageRows.i32.load.40 (local.get $p)))
      (if (i32.and (global.get $flowOutputRows)
          (i32.or (i32.lt_s (local.get $slot) (i32.const 0))
            (i32.and (i32.eqz (local.get $slot)) (i32.eq (local.get $op) (i32.const 3)))))
        (then
          (if (i32.or (global.get $flowRowShift) (i32.eq (global.get $flowRows) (i32.const 3))) (then
            (local.set $w (call $ceilShift (global.get $flowW) (global.get $flowRowShift)))
            (local.set $h (call $ceilShift (global.get $flowH) (global.get $flowRowShift)))))))
      ;; Plan against the actual decoded grid. An opaque, pixel-aligned
      ;; window needs no interpolation or sampling ring. Resize offsets
      ;; are in half pixels, while the window stage uses whole pixels.
      (if (i32.and (i32.eq (local.get $op) (i32.const 3))
            (i32.eqz (i32.or (local.get $alpha)
              (i32.or (i32.and (i32.or (local.get $x) (local.get $y)) (i32.const 1))
                (i32.or (i32.xor (local.get $w) (local.get $sw)) (i32.xor (local.get $h) (local.get $sh)))))))
        (then
          (local.set $op (i32.const 1))
          (local.set $x (i32.shr_u (local.get $x) (i32.const 1)))
          (local.set $y (i32.shr_u (local.get $y) (i32.const 1)))))
      (call $pipeline.stageRows.i32.store.8 (local.get $p) (local.get $op))
      (call $pipeline.stageRows.i32.store.12 (local.get $p) (local.get $w))
      (call $pipeline.stageRows.i32.store.16 (local.get $p) (local.get $h))
      (call $pipeline.stageRows.i32.store.36 (local.get $p) (local.get $x))
      (call $pipeline.stageRows.i32.store.40 (local.get $p) (local.get $y))
      (call $api_work.rowOpen (local.get $p) (local.get $op) (local.get $w) (local.get $h)
        (call $pipeline.stageRows.i32.load.20 (local.get $p)) (call $pipeline.stageRows.i32.load.24 (local.get $p))
        (local.get $sw) (local.get $sh) (local.get $x) (local.get $y)
        (call $pipeline.stageRows.i32.load.44 (local.get $p)) (call $pipeline.stageRows.i32.load.48 (local.get $p))
        (call $pipeline.stageRows.i32.load.52 (local.get $p))) (local.set $blank) (local.set $out) (local.set $cap) (local.set $ctx)
      (if (i32.eqz (local.get $ctx))
        (then
          (call $flowFail (i32.const 18)) unreachable))
      (call $pipeline.stageRows.i32.store.56 (local.get $p) (global.get $flowStage))
      (global.set $flowStage (local.get $id))
      (call $pipeline.stageRows.i32.store.60 (local.get $p) (local.get $ctx))
      ;; The flip field becomes the optional packed row pointer.
      (call $pipeline.stageRows.i32.store.48 (local.get $p) (i32.const 0))
      (if (local.get $cap)
        (then
          ;; A turn retains the whole surface. Opaque inputs need only RGB
          ;; plus a guard word for the last packed vector and one staging row.
          (if (i32.and (i32.eqz (local.get $alpha)) (i32.eq (call $pipeline.stageRows.i32.load.8 (local.get $p)) (i32.const 2))) (then
            (local.set $cap (i32.add (call $rgbOffset (local.get $cap)) (i32.const 4)))
            (call $pipeline.stageRows.i32.store.48 (local.get $p)
              (call $poolAlloc (i32.shl (call $pipeline.stageRows.i32.load.12 (local.get $p)) (i32.const 2))))))
          (call $pipeline.stageRows.i32.store.28 (local.get $p) (call $poolZero (local.get $cap)))))
      (if (local.get $out)
        (then
          (call $pipeline.stageRows.i32.store.32 (local.get $p) (call $poolAlloc (local.get $out)))))
      (if (local.get $blank)
        (then
          (local.set $tmp (call $flowSolid (local.get $blank) (call $pipeline.stageRows.i32.load.4 (local.get $p))))
          (call $pipeline.stageRows.i32.store.44 (local.get $p) (local.get $tmp))
          (call $pipeline.stageRows.i32.store.48 (local.get $p) (call $poolClone (local.get $tmp) (local.get $blank)))))
      (br $open)))

  (func $flowSolid (param $n i32) (param $pixel i32) (result i32)
    (local $p i32) (local $i i32)
    (if (i32.eqz (local.get $pixel))
      (then
        (return (call $poolZero (local.get $n)))))
    (local.set $p (call $poolAlloc (local.get $n)))
    (if (i32.ge_u (local.get $n) (i32.const 16))
      (then
        (loop $paint
          (v128.store $pool (i32.add (local.get $p) (local.get $i)) (i32x4.splat (local.get $pixel)))
          (local.set $i (i32.add (local.get $i) (i32.const 16)))
          (br_if $paint (i32.le_u (i32.add (local.get $i) (i32.const 16)) (local.get $n))))))
    (loop $tail
      (if (i32.lt_u (local.get $i) (local.get $n))
        (then
          (i32.store $pool (i32.add (local.get $p) (local.get $i)) (local.get $pixel))
          (local.set $i (i32.add (local.get $i) (i32.const 4)))
          (br $tail))))
    (local.get $p))

  ;; VP8X places ALPH before the color payload. Join each reduced coverage
  ;; row here, before filtering, instead of rereading a full color canvas.
  (func $joinCoverage (param $offset i32)
    (local $p i32) (local $i i32) (local $n i32)
    (local.set $n (i32.shr_u (global.get $flowPitch) (i32.const 2)))
    (local.set $offset (i32.shr_u (local.get $offset) (i32.const 2)))
    (if (i32.eqz (call $mmFits (local.get $offset) (local.get $n) (global.get $flowMaskSize))) (then unreachable))
    (if (i32.eqz (local.get $n)) (then return))
    (local.set $p (i32.add (global.get $flowMask) (local.get $offset)))
    (call $poolSpan (local.get $p) (local.get $n))
    (call $requireSpan (global.get $flowPreview) (global.get $flowPitch) (call $mainLimit))
    (loop $pixel
      (i32.store8 offset=3 (call $addr (global.get $flowPreview) (local.get $i))
        (i32.load8_u $pool (i32.add (local.get $p) (local.get $i))))
      (br_if $pixel (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (local.get $n)))))

  (func $flowLine (param $ptr i32) (param $n i32) (param $y i32)
    (local $i i32)
    (if (i32.eq (global.get $flowRows) (i32.const 3))
      (then
        (local.set $i (call $api_previewRow (global.get $flowPreview) (local.get $ptr) (global.get $flowSW) (global.get $flowSH)
            (local.get $y) (global.get $flowPitch)))
        (if (i32.ge_s (local.get $i) (i32.const 0))
          (then
            (if (global.get $flowOutputRows)
              (then
                (if (global.get $flowMaskSize) (then (call $joinCoverage (local.get $i))))
                (call $bandsRow (global.get $flowStage) (global.get $flowPreview) (global.get $flowPitch) (i32.const 1)))
              (else (memory.copy $pool 0 (call $intoPool (i32.add (global.get $flowData) (local.get $i)) (global.get $flowPreview) (global.get $flowPitch) (call $mainLimit)))))))
        (return)))
    (if (i32.eq (global.get $flowRows) (i32.const 1))
      (then
        (call $surfaceAppend (local.get $ptr) (local.get $n) (i32.const 1))
        (return)))
    (if (i32.eqz (i32.le_u (local.get $n) (i32.mul (global.get $flowW) (i32.const 4))))
      (then
        (call $flowFail (i32.const 1)) unreachable))
    (call $bandsRow (global.get $flowStage) (local.get $ptr) (local.get $n) (i32.const 1)))

  (func $flowStrip (param $p i32) (param $n i32)
    (local $stride i32)
    (local.set $stride (i32.mul (global.get $flowW) (i32.const 4)))
    (loop $strip
      (if (i32.eqz (i32.ge_u (local.get $n) (local.get $stride)))
        (then
          (call $flowFail (i32.const 1)) unreachable))
      (call $flowLine (local.get $p) (local.get $stride) (i32.const 0))
      (local.set $n (i32.sub (local.get $n) (local.get $stride)))
      (local.set $p (i32.add (local.get $p) (local.get $stride)))
      (br_if $strip (local.get $n))))

  (func $bandsWrite (param $s i32) (param $p i32) (param $n i32) (param $stride i32)
    (if (i32.eqz (local.get $stride))
      (then
        (call $flowFail (i32.const 1)) unreachable))
    (loop $lines
      (if (i32.eqz (i32.ge_u (local.get $n) (local.get $stride)))
        (then
          (call $flowFail (i32.const 1)) unreachable))
      (call $bandsRow (local.get $s) (local.get $p) (local.get $stride) (i32.const 0))
      (local.set $p (i32.add (local.get $p) (local.get $stride)))
      (local.set $n (i32.sub (local.get $n) (local.get $stride)))
      (br_if $lines (local.get $n))))

  ;; A row is borrowed until this synchronous call returns. Region 0 is
  ;; persistent pool storage, 1 is decoder memory and 2 is work memory.
  ;; Once opened, offsets 28, 32, 44 and 48 no longer hold the resize
  ;; and orientation parameters. They carry the four buffer pointers.
  (func $bandsRow (param $s i32) (param $src i32) (param $n i32) (param $region i32)
    (local $op i32) (local $off i32) (local $a i32) (local $b i32) (local $next i32)
    (local $tmp i32) (local $buf i32) (local $stride i32)
    (if (i32.eqz (local.get $s))
      (then
        (call $outputRow (local.get $src) (local.get $n) (local.get $region))
        (return)))
    (local.set $s (call $bandsRecord (local.get $s)))
    (local.set $next (call $pipeline.stageRows.i32.load.56 (local.get $s)))
    ;; Only a successfully opened stage publishes its own handle.
    (if (i32.ne (call $pipeline.stageRows.i32.load.60 (local.get $s)) (local.get $s)) (then unreachable))
    (local.set $stride (i32.mul (call $pipeline.stageRows.i32.load.20 (local.get $s)) (i32.const 4)))
    (if (i32.eq (local.get $s) (i32.shl (global.get $guideStage) (i32.const 8))) (then
      (call $guideRow (call $pipeline.stageRows.i32.load.72 (local.get $s)) (local.get $src) (local.get $n) (local.get $region))))
    (call $api_work.rowPush (local.get $s)) (local.set $b) (local.set $a) (local.set $off) (local.set $op)
    (if (i32.eqz (local.get $op))
      (then
        (return)))
    (if (i32.eq (local.get $op) (i32.const 1))
      (then
        (call $bandsRow (local.get $next) (i32.add (local.get $src) (local.get $off))
          (i32.sub (local.get $a) (local.get $off)) (local.get $region))
        (return)))
    (if (i32.eq (local.get $op) (i32.const 5))
      (then
        (local.set $tmp (call $pipeline.stageRows.i32.load.48 (local.get $s)))
        (call $rowToPool (i32.add (local.get $tmp) (local.get $off)) (local.get $src) (local.get $n) (local.get $region))
        (if (local.get $a)
          (then
            (loop $before
              (call $bandsRow (local.get $next) (call $pipeline.stageRows.i32.load.44 (local.get $s)) (local.get $stride) (i32.const 0))
              (local.set $a (i32.sub (local.get $a) (i32.const 1)))
              (br_if $before (local.get $a)))))
        (call $bandsRow (local.get $next) (local.get $tmp) (local.get $stride) (i32.const 0))
        (if (local.get $b)
          (then
            (loop $after
              (call $bandsRow (local.get $next) (call $pipeline.stageRows.i32.load.44 (local.get $s)) (local.get $stride) (i32.const 0))
              (local.set $b (i32.sub (local.get $b) (i32.const 1)))
              (br_if $after (local.get $b)))))
        (return)))
    (if (i32.or (i32.eq (local.get $op) (i32.const 4)) (i32.eq (local.get $op) (i32.const 7)))
      (then
        (call $rowToWork (local.get $off) (local.get $src) (local.get $n) (local.get $region))
        (if (i32.eq (local.get $op) (i32.const 7))
          (then
            (call $bandsRow (local.get $next) (call $api_work.rowTurn (local.get $s) (local.get $b)) (local.get $b) (i32.const 2))
            (return)))
        ;; Only the last opaque Lanczos stage may borrow the sink's row.
        (local.set $tmp (i32.and
          (i32.and (i32.eq (global.get $outputKind) (i32.const 1))
            (i32.eqz (i32.or (local.get $next) (global.get $flowBand))))
          (i32.and (i32.and (global.get $flowVp8) (global.get $band_stripLossy))
            (i32.and (i32.eq (global.get $band_stripRows) (i32.const 64))
              (i32.and (i32.eq (global.get $flowStride) (local.get $stride)) (local.get $b))))))
        (loop $sample
          (call $api_work.rowSample (local.get $s) (select
            (i32.add (global.get $band_input) (i32.mul (i32.and (global.get $band_stripY) (i32.const 63)) (global.get $flowStride)))
            (i32.const 0) (local.get $tmp))) (local.set $b) (local.set $a)
          (if (local.get $b)
            (then
              (if (local.get $tmp)
                (then
                  (if (i32.lt_s (call $api_band.stripPush (i32.sub (local.get $b) (local.get $a))) (i32.const 0)) (then unreachable))
                  (if (global.get $band_stripN) (then (call $bandsWebp (i32.const 0) (i32.const 0) (i32.const 0)))))
                (else (call $bandsRow (local.get $next) (local.get $a) (i32.sub (local.get $b) (local.get $a)) (i32.const 2))))
              (br $sample))))
        (return)))
    (local.set $buf (call $pipeline.stageRows.i32.load.28 (local.get $s)))
    (if (i32.and (i32.le_u (local.get $op) (i32.const 3))
          (i32.ne (call $pipeline.stageRows.i32.load.48 (local.get $s)) (i32.const 0)))
      (then
        (local.set $tmp (call $pipeline.stageRows.i32.load.48 (local.get $s)))
        (call $rowToPool (local.get $tmp) (local.get $src) (local.get $n) (local.get $region))
        (call $rgbPackRow (i32.add (local.get $buf) (call $rgbOffset (local.get $off))) (local.get $tmp) (local.get $n)))
      (else (call $rowToPool (i32.add (local.get $buf) (local.get $off)) (local.get $src) (local.get $n) (local.get $region))))
    (if (i32.eq (local.get $op) (i32.const 3))
      (then
        (call $bandsTurn (local.get $s) (local.get $buf) (local.get $next) (local.get $stride))))
    (if (i32.eq (local.get $op) (i32.const 6))
      (then
        (call $bandsFlush (local.get $s) (local.get $b) (local.get $buf) (local.get $next)))))

  (func $rgbOffset (param $n i32) (result i32)
    (i32.sub (local.get $n) (i32.shr_u (local.get $n) (i32.const 2))))

  ;; The SIMD operation touches 16 bytes for four 3-byte pixels. A
  ;; packed surface reserves an extra word at its trailing edge.
  (func $rgbBytes (param $n i32) (result i32)
    (if (i32.and (local.get $n) (i32.const 3)) (then unreachable))
    (i32.add (i32.mul (i32.shr_u (local.get $n) (i32.const 2)) (i32.const 3)) (i32.const 4)))

  (func $rgbPackRow (param $dst i32) (param $src i32) (param $n i32)
    (local $i i32)
    (call $poolSpan (local.get $src) (local.get $n))
    (call $poolSpan (local.get $dst) (call $rgbBytes (local.get $n)))
    (local.set $n (i32.shr_u (local.get $n) (i32.const 2)))
    (block $tail (loop $vec
      (br_if $tail (i32.gt_u (i32.add (local.get $i) (i32.const 4)) (local.get $n)))
      (v128.store $pool (i32.add (local.get $dst) (i32.mul (local.get $i) (i32.const 3)))
        (i8x16.shuffle 0 1 2 4 5 6 8 9 10 12 13 14 16 16 16 16
          (v128.load $pool (call $addr (local.get $src) (local.get $i))) (v128.const i32x4 0 0 0 0)))
      (local.set $i (i32.add (local.get $i) (i32.const 4)))
      (br $vec)))
    (loop $pixel
      (if (i32.lt_u (local.get $i) (local.get $n)) (then
        (i32.store $pool (i32.add (local.get $dst) (i32.mul (local.get $i) (i32.const 3)))
          (i32.load $pool (call $addr (local.get $src) (local.get $i))))
        (local.set $i (i32.add (local.get $i) (i32.const 1))) (br $pixel)))))

  (func $rgbExpandRow (param $dst i32) (param $src i32) (param $n i32)
    (local $i i32)
    (call $requireSpan (local.get $dst) (local.get $n) (call $workLimit))
    (call $poolSpan (local.get $src) (call $rgbBytes (local.get $n)))
    (local.set $n (i32.shr_u (local.get $n) (i32.const 2)))
    (block $tail (loop $vec
      (br_if $tail (i32.gt_u (i32.add (local.get $i) (i32.const 4)) (local.get $n)))
      (v128.store $workMemory (call $addr (local.get $dst) (local.get $i))
        (i8x16.shuffle 0 1 2 16 3 4 5 16 6 7 8 16 9 10 11 16
          (v128.load $pool (i32.add (local.get $src) (i32.mul (local.get $i) (i32.const 3)))) (v128.const i32x4 -1 -1 -1 -1)))
      (local.set $i (i32.add (local.get $i) (i32.const 4)))
      (br $vec)))
    (loop $pixel
      (if (i32.lt_u (local.get $i) (local.get $n)) (then
        (i32.store $workMemory (call $addr (local.get $dst) (local.get $i))
          (i32.or (i32.load $pool (i32.add (local.get $src) (i32.mul (local.get $i) (i32.const 3)))) (i32.const 0xff000000)))
        (local.set $i (i32.add (local.get $i) (i32.const 1))) (br $pixel)))))

  (func $bandsTurn (param $s i32) (param $buf i32) (param $next i32) (param $stride i32)
    (local $from i32) (local $pitch i32) (local $lines i32) (local $len i32) (local $dst i32)
    (local $tmp i32)
    (loop $turn
      (call $api_work.turnNext (local.get $s)) (local.set $len) (local.set $lines) (local.set $pitch) (local.set $from)
      (if (i32.eqz (local.get $len))
        (then
          (return)))
      (local.set $dst (global.get $work_input))
      (loop $copyRow
        (if (call $pipeline.stageRows.i32.load.48 (local.get $s))
          (then (call $rgbExpandRow (local.get $dst) (i32.add (local.get $buf) (call $rgbOffset (local.get $from))) (local.get $pitch)))
          (else (memory.copy $workMemory $pool (call $fromPool (local.get $dst) (i32.add (local.get $buf) (local.get $from)) (local.get $pitch) (call $workLimit)))))
        (local.set $dst (i32.add (local.get $dst) (local.get $pitch)))
        (local.set $from (i32.add (local.get $from) (i32.mul (i32.const 4) (call $pipeline.stageRows.i32.load.12 (local.get $s)))))
        (local.set $lines (i32.sub (local.get $lines) (i32.const 1)))
        (br_if $copyRow (local.get $lines)))
      (if (i32.eqz (local.get $tmp))
        (then
          (local.set $tmp (call $poolAlloc (local.get $len)))))
      (memory.copy $pool $workMemory (call $intoPool (local.get $tmp) (call $api_work.turnApply (local.get $s)) (local.get $len) (call $workLimit)))
      (call $bandsWrite (local.get $next) (local.get $tmp) (local.get $len) (local.get $stride))
      (br $turn)))

  (func $bandsFlush (param $s i32) (param $op i32) (param $buf i32) (param $next i32)
    (local $y i32) (local $h i32) (local $first i32) (local $count i32) (local $retain i32)
    (local $w i32) (local $p i32) (local $stride i32) (local $len i32) (local $out i32)
    (local $from i32) (local $pitch i32) (local $lines i32) (local $to i32) (local $ptr i32)
    (local $bytes i32)
    (call $api_work.haloPull (local.get $s)) (local.set $retain) (local.set $count) (local.set $first) (local.set $h) (local.set $y)
    (local.set $w (call $pipeline.stageRows.i32.load.12 (local.get $s)))
    (local.set $stride (i32.mul (local.get $w) (i32.const 4)))
    (local.set $len (i32.mul (local.get $stride) (local.get $h)))
    (if (i32.eq (local.get $op) (i32.const 8))
      (then
        (call $metaColorsWork (local.get $buf) (local.get $len))
        (call $bandsWrite (local.get $next) (local.get $buf) (local.get $len) (local.get $stride)))
      (else
        (local.set $p (call $flowStepAt (call $pipeline.stageRows.i32.load (local.get $s))))
        (if (i32.eq (local.get $op) (i32.const 7))
          (then
            (call $flowDraw1 (local.get $p) (local.get $buf) (local.get $w) (local.get $h) (local.get $y)
              (call $pipeline.stageRows.i32.load.16 (local.get $s)))
            (call $bandsWrite (local.get $next) (local.get $buf) (local.get $len) (local.get $stride)))
          (else
            (local.set $out (call $pipeline.stageRows.i32.load.32 (local.get $s)))
            (call $api_work.paintOpen (local.get $w) (local.get $h) (local.get $first) (local.get $count)
              (i32.load $pool offset=40 (local.get $p)))
            (block $done
              (loop $paint
                (call $work_paintLoad) (local.set $lines) (local.set $pitch) (local.set $stride) (local.set $from)
                (br_if $done (i32.eqz (local.get $lines)))
                (local.set $ptr (global.get $work_input))
                (loop $upload
                  (memory.copy $workMemory $pool (call $fromPool (local.get $ptr) (i32.add (local.get $buf) (local.get $from)) (local.get $pitch) (call $workLimit)))
                  (local.set $ptr (i32.add (local.get $ptr) (local.get $pitch)))
                  (local.set $from (i32.add (local.get $from) (local.get $stride)))
                  (local.set $lines (i32.sub (local.get $lines) (i32.const 1)))
                  (br_if $upload (local.get $lines)))
                (call $work_paintStore (f64.load $pool offset=80 (local.get $p)) (f64.load $pool offset=88 (local.get $p))
                    (f64.load $pool offset=96 (local.get $p)) (f64.load $pool offset=104 (local.get $p))
                    (i32.load8_u $pool offset=16 (local.get $p))
                    (f64.load $pool offset=112 (local.get $p)) (f64.load $pool offset=120 (local.get $p))
                    (f32.convert_i32_u (i32.load8_u $pool offset=17 (local.get $p)))
                    (i32.load8_u $pool offset=12 (local.get $p))
                    (i32.load $pool offset=44 (local.get $p))) (local.set $lines) (local.set $bytes) (local.set $ptr) (local.set $to)
                (loop $save
                  (memory.copy $pool $workMemory (call $intoPool (i32.add (local.get $out) (local.get $to)) (local.get $ptr) (local.get $bytes) (call $workLimit)))
                  (local.set $ptr (i32.add (local.get $ptr) (local.get $pitch)))
                  (local.set $to (i32.add (local.get $to) (local.get $stride)))
                  (local.set $lines (i32.sub (local.get $lines) (i32.const 1)))
                  (br_if $save (local.get $lines)))
                (br $paint)))
            (call $bandsWrite (local.get $next) (local.get $out)
              (i32.mul (i32.mul (local.get $w) (i32.const 4)) (local.get $count))
              (i32.mul (local.get $w) (i32.const 4)))))))
    (if (local.get $retain)
      (then
        (memory.copy $pool $pool (call $withinPool (local.get $buf) (i32.add (local.get $buf) (local.get $retain)) (i32.sub (local.get $len) (local.get $retain)))))))

  (func $bandsOpen (param $w i32) (param $h i32) (param $alpha i32) (param $color i32) (result i32)
    (local $cap i32)
    (call $api_band.reset)
    (global.set $flowFinalBand (i32.const 0))
    (global.set $flowColorBand (i32.const 0))
    (call $api_band.sinkOpen (local.get $w) (local.get $h) (global.get $flowFormat) (global.get $flowQuality)
        (local.get $alpha) (local.get $color) (global.get $flowMulti)) (local.set $cap) (global.set $flowStride)
    (if (i32.eqz (global.get $flowStride))
      (then
        (call $flowFail (i32.const 7)) unreachable))
    (if (global.get $band_sinkMode) (then
      (call $flowClearRecord (global.get $flowColors))
      (call $flowClearRecord (global.get $flowMasks))))
    (local.get $cap))

  (func $bandsSink (param $src i32) (param $n i32) (param $region i32)
    (local $p i32) (local $len i32)
    (local.set $p (call $api_band.stripPush (local.get $n)))
    (if (i32.lt_s (local.get $p) (i32.const 0)) (then
      (call $flowFail (i32.const 1)) unreachable))
    (if (global.get $flowBand)
      (then (call $rowToPool (i32.add (global.get $flowBand) (local.get $p))
        (local.get $src) (local.get $n) (local.get $region)))
      (else
        ;; stripPush counts visible bytes. Leave space at the right edge
        ;; for the AVIF cell's replicated columns.
        (local.set $len (i32.add (local.get $p) (global.get $flowPredictOffset)))
        (if (i32.eq (global.get $band_sinkMode) (i32.const 2)) (then
          (local.set $len (i32.mul (i32.div_u (local.get $p) (local.get $n))
            (i32.shl (global.get $band_gridWidth) (i32.const 2))))))
        (call $rowToBand (i32.add (global.get $band_input) (local.get $len))
          (local.get $src) (local.get $n) (local.get $region))))
    (if (global.get $band_stripN) (then
      (local.set $len (i32.add (local.get $p) (local.get $n)))
      (if (global.get $flowColorBand) (then
        (call $metaColorsWork (global.get $flowBand) (local.get $len))))
      ;; Emit the end marker only after the container and trailing input
      ;; have been validated. The sink still owns the last strip until then.
      (if (i32.and (i32.eqz (global.get $band_sinkMode)) (call $api_band.stripDone))
        (then (global.set $flowFinalBand (local.get $len)))
        (else (call $bandsBegin (global.get $flowBand) (local.get $len)))))))

  (func $bandsSave (param $list i32) (param $p i32) (param $n i32)
    (local $out i32)
    (local.set $out (call $poolAlloc (local.get $n)))
    (memory.copy $pool $bandMemory (call $intoPool (local.get $out) (local.get $p) (local.get $n) (call $bandLimit)))
    (call $flowListAdd (local.get $list) (local.get $out) (local.get $n)))

  ;; A carry can cross a retained RIFF partition. Walk backwards through the parts.
  (func $bandsCarry
    (local $part i32) (local $p i32) (local $start i32) (local $more i32)
    (local $n i32) (local $src i32) (local $prev i32) (local $len i32)
    (call $api_band.carryOpen (i32.load $pool offset=8 (global.get $flowColors)))
    (local.set $part (i32.load $pool offset=4 (global.get $flowColors)))
    (loop $carry
      (if (i32.eqz (local.get $part))
        (then
          (return)))
      (call $flowBytesPart (local.get $part)) (local.set $prev) drop (local.set $len) (local.set $src)
      (call $api_band.carrySpan (local.get $len)) (local.set $n) (local.set $start) (local.set $p)
      (if (local.get $n)
        (then
          (local.set $src (i32.add (local.get $src) (local.get $start)))
          (memory.copy $bandMemory $pool (call $fromPool (local.get $p) (local.get $src) (local.get $n) (call $bandLimit)))
          (local.set $more (call $api_band.carryApply))
          (memory.copy $pool $bandMemory (call $intoPool (local.get $src) (local.get $p) (local.get $n) (call $bandLimit)))
          (if (i32.eqz (local.get $more))
            (then
              (return)))))
      (if (i32.ge_u (local.get $prev) (local.get $part)) (then unreachable))
      (local.set $part (local.get $prev))
      (br $carry)))

  ;; AVIF encodes rectangular cells from a full-width strip.
  (func $bandsGrid (param $data i32)
    (local $src i32) (local $pitch i32) (local $width i32) (local $rows i32)
    (local $start i32) (local $split i32) (local $end i32)
    (loop $cell
      (call $band_stripCell) (local.set $rows) (local.set $width) (local.set $pitch) (local.set $src)
      (if (local.get $data) (then
        (call $planeWindow (local.get $data) (global.get $flowStride) (global.get $flowStride) (local.get $rows)
          (local.get $src) (i32.const 0) (local.get $width) (local.get $rows))
        (global.get $band_input) (local.get $pitch) (i32.const 0) (i32.const 3) call $planeCopy))
      (call $band_stripAvif) (local.set $end) (local.set $split) (local.set $start)
      (if (i32.eq (local.get $start) (local.get $split)) (then
        (call $flowFail (i32.const 1)) unreachable))
      (call $bandsSave (global.get $flowColors) (local.get $start) (i32.sub (local.get $split) (local.get $start)))
      (if (i32.gt_u (local.get $end) (local.get $split)) (then
        (call $bandsSave (global.get $flowMasks) (local.get $split) (i32.sub (local.get $end) (local.get $split)))))
      (br_if $cell (i32.lt_u (global.get $band_stripX) (global.get $band_stripW)))))

  ;; The current JPEG window owns every block until its last strip is consumed.
  (func $bandsJpegTiles (param $src i32) (param $bytes i32)
    (local $pitch i32) (local $off i32)
    (local.set $pitch (i32.mul (call $ceilShift (global.get $flowW) (i32.const 4)) (i32.const 384)))
    (loop $rows
      (local.set $off (call $api_band.stripPush (global.get $flowStride)))
      (if (i32.or (i32.lt_s (local.get $off) (i32.const 0)) (i32.lt_u (local.get $bytes) (global.get $flowStride))) (then unreachable))
      (if (global.get $band_stripN) (then
        (call $bandsWebp (i32.const 0) (i32.const 0) (i32.sub (i32.const 0) (local.get $src)))
        (local.set $src (i32.add (local.get $src) (i32.shl (local.get $pitch) (i32.const 2))))))
      (br_if $rows (local.tee $bytes (i32.sub (local.get $bytes) (global.get $flowStride)))))
    (if (i32.eqz (global.get $band_stripN)) (then unreachable)))

  (func $bandsWebp (param $data i32) (param $bytes i32) (param $packed i32)
    (local $start i32) (local $size i32) (local $mask i32) (local $carry i32)
    (local $p i32) (local $n i32) (local $dst i32)
    (call $band_stripWebp (global.get $band_sinkAlpha) (local.get $packed)
      (select (i32.const 2) (i32.eq (global.get $losslessPass) (i32.const 1)) (global.get $flowPredictOffset)))
    (local.set $carry) (local.set $mask) (local.set $size) (local.set $start)
    (if (global.get $losslessPass) (then
      (if (i32.eq (global.get $losslessPass) (i32.const 2)) (then
        (if (i32.eqz (global.get $flowRewind)) (then (global.set $flowRewind (global.get $flowTop))))
        (local.set $dst (call $poolAlloc (local.get $size)))
        (memory.copy $pool $bandMemory (call $intoPool (local.get $dst) (local.get $start) (local.get $size) (call $bandLimit)))
        (call $bandsPieces (local.get $dst) (local.get $size))))
      (return)))
    (if (local.get $mask) (then
      (local.set $p (call $api_work.maskOpen (local.get $bytes) (local.get $mask)))
      (memory.copy $workMemory $pool (call $fromPool (local.get $p) (local.get $data) (local.get $bytes) (call $workLimit)))
      (local.set $n (call $api_work.stripMask (global.get $flowStride) (local.get $bytes) (local.get $mask)))
      (call $api_band.stripMaskSize (local.get $n))
      (local.set $dst (call $poolAlloc (local.get $n)))
      (memory.copy $pool $workMemory (call $intoPool (local.get $dst) (i32.add (local.get $p) (local.get $bytes)) (local.get $n) (call $workLimit)))
      (call $flowListAdd (global.get $flowMasks) (local.get $dst) (local.get $n))))
    (if (local.get $carry) (then (call $bandsCarry)))
    (call $bandsSave (global.get $flowColors) (local.get $start) (local.get $size)))

  ;; A zero data pointer means the rows already occupy the writer's input.
  (func $bandsBegin (param $data i32) (param $bytes i32)
    (local $n i32) (local $p i32)
    (if (i32.eq (global.get $band_sinkMode) (i32.const 2)) (then
      (call $bandsGrid (local.get $data)) (return)))
    (if (local.get $data) (then
      (memory.copy $bandMemory $pool (call $fromPool (global.get $band_input) (local.get $data) (local.get $bytes) (call $bandLimit)))))
    (if (global.get $band_sinkMode) (then
      (call $bandsWebp (local.get $data) (local.get $bytes) (i32.const 0)) (return)))
    (local.set $n (call $band_stripBegin))
    ;; The animation owns IHDR and IEND. Write IDAT/fdAT directly into
    ;; the final chunk layout so its checksum is computed only once.
    (if (i32.and (global.get $flowMulti) (i32.eq (global.get $flowFormat) (i32.const 2))) (then
      (global.set $band_writeLast (i32.const 0))
      (global.set $band_writeFdat (i32.gt_u (global.get $flowKept) (i32.const 1)))
      (local.set $n (i32.const 0))))
    (if (i32.eqz (global.get $flowRewind)) (then
      (global.set $flowRewind (global.get $flowTop))))
    (loop $publish
      (if (local.get $n) (then
        (if (i32.lt_s (local.get $n) (i32.const 0)) (then
          (call $flowFail (i32.const 1)) unreachable))
        (local.set $p (call $poolAlloc (local.get $n)))
        (memory.copy $pool $bandMemory (call $intoPool (local.get $p) (global.get $band_writePtr) (local.get $n) (call $bandLimit)))
        (call $flowEmit (local.get $p) (local.get $n))))
      (br_if $publish (local.tee $n (call $api_band.writerPull)))))

  (func $bandsPieces (param $p i32) (param $bytes i32)
    (local $n i32)
    (local.set $n (call $api_band.outHost (local.get $bytes)))
    (loop $parts
      (if (local.get $n)
        (then
          (call $flowEmit (i32.add (local.get $p) (global.get $band_writePtr)) (local.get $n))
          (local.set $n (call $band_outNext))
          (br $parts)))))

  (func $bandsEnd (param $frame i32)
    (local $n i32) (local $p i32) (local $q i32)
    (if (i32.eqz (call $api_band.stripDone))
      (then
        (call $flowFail (i32.const 1)) unreachable))
    (if (global.get $flowGrid)
      (then
        (if (i32.eqz (i32.eqz (call $needsOrientation (global.get $flowOrientation))))
          (then
            (call $flowFail (i32.const 17)) unreachable))))
    (global.set $flowBandSize (i32.const 0))
    (if (i32.eqz (global.get $band_sinkMode))
      (then
        (if (global.get $flowFinalBand) (then
          (call $bandsBegin (global.get $flowBand) (global.get $flowFinalBand))
          (global.set $flowFinalBand (i32.const 0))))
        (return)))
    (global.set $flowBandSize (call $api_band.sinkFinish))
    (if (i32.eqz (i32.ne (global.get $flowBandSize) (i32.const -2)))
      (then
        (call $flowFail (i32.const 7)) unreachable))
    (if (i32.eqz (i32.ge_s (global.get $flowBandSize) (i32.const 0)))
      (then
        (call $flowFail (i32.const 19)) unreachable))
    ;; The size pass publishes the header. Only the replay emits the final pad.
    (if (i32.eq (global.get $losslessPass) (i32.const 2))
      (then (drop (call $api_band.sinkNext (local.get $frame)))))
    (loop $next
      (local.set $n (call $api_band.sinkNext (local.get $frame)))
      (if (i32.eqz (local.get $n))
        (then
          (return)))
      (if (i32.lt_s (local.get $n) (i32.const 0))
        (then
          (if (i32.eq (global.get $losslessPass) (i32.const 1)) (then (return)))
          (local.set $q (i32.load $pool (select (global.get $flowMasks) (global.get $flowColors) (i32.eq (local.get $n) (i32.const -1)))))
          (loop $part
            (if (local.get $q)
              (then
                (call $flowBytesPart (local.get $q)) drop (local.set $q)
                call $bandsPieces
                (br $part)))))
        (else
          (local.set $p (call $poolAlloc (local.get $n)))
          (memory.copy $pool $bandMemory (call $intoPool (local.get $p) (global.get $band_writePtr) (local.get $n) (call $bandLimit)))
          (call $bandsPieces (local.get $p) (local.get $n))))
      (br $next)))

  ;; A resident surface feeds the same band writer for stills and frames.
  (func $surfaceNextBand
    (local $start i32) (local $end i32)
    (call $api_band.stripNext) (local.set $end) (local.set $start)
    (if (i32.or (i32.gt_u (local.get $end) (call $flowPixels)) (i32.gt_u (local.get $start) (local.get $end)))
      (then unreachable))
    (if (global.get $flowPtr) (then
      (local.set $end (i32.sub (local.get $end) (local.get $start)))
      (local.set $start (i32.add (global.get $flowPtr) (local.get $start)))
      (if (global.get $flowBand)
        (then (memory.copy $pool 0 (call $intoPool (global.get $flowBand) (local.get $start) (local.get $end) (call $mainLimit))))
        (else (memory.copy $bandMemory 0 (call $copySpan (global.get $band_input) (local.get $start) (local.get $end) (call $bandLimit) (call $mainLimit)))))
      (call $bandsBegin (global.get $flowBand) (local.get $end))
      (return)))
    (call $bandsBegin (i32.add (global.get $flowData) (local.get $start))
      (i32.sub (local.get $end) (local.get $start))))

  ;; The JPEG XL directory precedes all groups. Retain their encoded bytes,
  ;; one 256-row source window and the LF block records, never replay AC.
  (global $xlPending (mut i32) (i32.const 0))
  (global $xlUnknown (mut i32) (i32.const 0))
  (global $xlChannels (mut i32) (i32.const 0))
  (global $xlPrefix (mut i32) (i32.const 0))
  (global $xlCount (mut i32) (i32.const 0))
  (global $xlIndex (mut i32) (i32.const 0))
  (global $xlSpan (mut i32) (i32.const 0))
  (global $xlFree (mut i32) (i32.const 0))
  (global $xlLimit (mut i32) (i32.const 0))

  (func $xlOpen (param $w i32) (param $h i32) (param $channels i32)
    (local $cache i32)
    (if (i32.gt_u (call $rxBytes (local.get $w) (local.get $h)) (i32.const 67108864))
      (then (call $flowFail (i32.const 5)) unreachable))
    (call $api_band.reset)
    (if (i32.and (i32.eq (local.get $channels) (i32.const 3)) (f64.lt (global.get $flowQuality) (f64.const 100)))
      (then (local.set $cache (call $poolAlloc (i32.shl (i32.mul
        (call $ceilShift (local.get $w) (i32.const 3)) (call $ceilShift (local.get $h) (i32.const 3))) (i32.const 3))))))
    (call $band_jxlOpen (local.get $w) (local.get $h) (global.get $flowQuality) (local.get $channels) (local.get $cache))
    (global.set $xlPrefix) (global.set $xlCount)
    ;; At most 16 Mi pixels and 16384 per side. Rounding both axes up
    ;; adds at most 129 AC groups and 17 LF groups to 256 AC and 4 LF.
    ;; Even with both global sections the directory fits in 512 slots.
    (if (i32.gt_u (i32.sub (global.get $xlCount) (i32.const 1)) (i32.const 511)) (then unreachable))
    (global.set $xlIndex (global.get $xlPrefix)))

  (func $xlSlot (param $i i32) (result i32)
    (if (i32.or (i32.ge_u (local.get $i) (global.get $xlCount))
                (i32.ge_u (local.get $i) (i32.const 512))) (then unreachable))
    (i32.add (global.get $xlSections) (i32.shl (local.get $i) (i32.const 3))))

  (func $xlSave (param $i i32) (param $src i32)
    (local $slot i32) (local $n i32) (local $p i32)
    (local.set $slot (call $xlSlot (local.get $i)))
    (local.set $n (call $band_jxlSection (local.get $i) (local.get $src)))
    ;; After the last group reads its pixels, subsequent LF sections use
    ;; cached coefficients only. The writer can now own the entire stripe.
    (if (i32.and (i32.ne (global.get $xlLimit) (i32.const 0))
          (i32.eq (i32.add (local.get $i) (i32.const 1)) (global.get $xlCount)))
      (then (global.set $xlFree (global.get $flowData))))
    (if (i32.le_u (local.get $n) (i32.sub (global.get $xlLimit) (global.get $xlFree)))
      (then
        (local.set $p (i32.sub (global.get $xlLimit) (local.get $n)))
        (global.set $xlLimit (local.get $p)))
      (else (local.set $p (call $poolAlloc (local.get $n)))))
    (memory.copy $pool $bandMemory (call $intoPool (local.get $p) (global.get $band_writePtr) (local.get $n) (call $bandLimit)))
    (i32.store $bandIO (local.get $slot) (local.get $p))
    (i32.store $bandIO offset=4 (local.get $slot) (local.get $n)))

  (func $xlClassify (param $src i32) (param $bytes i32)
    (local $n i32)
    (loop $scan
      (local.set $n (call $minU (local.get $bytes) (i32.const 262144)))
      (global.set $xlChannels (i32.or (global.get $xlChannels)
        (i32.sub (if (result i32) (global.get $flowBand)
          (then (call $pngChannels (local.get $src) (local.get $n)))
          (else (call $poolChannels (local.get $src) (local.get $n)))) (i32.const 1))))
      (local.set $src (i32.add (local.get $src) (local.get $n)))
      (local.set $bytes (i32.sub (local.get $bytes) (local.get $n)))
      (br_if $scan (i32.and (i32.ne (local.get $bytes) (i32.const 0))
        (i32.lt_u (global.get $xlChannels) (i32.add (i32.const 2) (global.get $xlUnknown)))))))

  (func $xlStripe (param $src i32) (param $start i32)
    (local $cols i32)
    (if (global.get $flowBand) (then
      (memory.copy $pool 0 (call $intoPool (global.get $flowBand) (local.get $src)
        (call $minU (global.get $xlSpan) (i32.sub (global.get $flowLength) (local.get $start))) (call $mainLimit)))
      (local.set $src (global.get $flowBand))))
    ;; Global group coordinates are relative to the virtual plane origin.
    (local.set $src (i32.sub (local.get $src) (local.get $start)))
    (local.set $cols (call $ceilShift (global.get $flowWidth) (i32.const 8)))
    (loop $col
      (call $xlSave (global.get $xlIndex) (local.get $src))
      (global.set $xlIndex (i32.add (global.get $xlIndex) (i32.const 1)))
      (br_if $col (local.tee $cols (i32.sub (local.get $cols) (i32.const 1))))))

  (func $xlRow (param $src i32) (param $n i32) (param $region i32)
    (local $offset i32)
    (local.set $offset (i32.rem_u (global.get $flowCursor) (global.get $xlSpan)))
    (if (i32.or (i32.ne (local.get $n) (i32.shl (global.get $flowWidth) (i32.const 2)))
          (i32.ge_u (global.get $flowCursor) (global.get $flowLength))) (then unreachable))
    (call $rowToPool (i32.add (global.get $flowData) (local.get $offset)) (local.get $src) (local.get $n) (local.get $region))
    (global.set $flowCursor (i32.add (global.get $flowCursor) (local.get $n)))
    (if (i32.or (i32.eq (global.get $flowCursor) (global.get $flowLength))
        (i32.eq (i32.add (local.get $offset) (local.get $n)) (global.get $xlSpan))) (then
      (call $xlConsume (global.get $flowData) (i32.add (local.get $offset) (local.get $n))))))

  ;; The first deferred window doubles as the replay workspace. Later
  ;; full windows can discard redundant channels until the layout is known.
  (func $xlDefer (param $p i32) (result i32)
    (local $i i32) (local $groups i32) (local $bytes i32)
    (local.set $bytes (global.get $xlSpan))
    (if (i32.ne (global.get $flowTop) (i32.add (local.get $p) (local.get $bytes))) (then (return (i32.const 0))))
    ;; Only a complete stripe can precede another stripe. Its 256 rows
    ;; form integral groups of four pixels, even for odd image widths.
    (if (i32.and (local.get $bytes) (i32.const 15)) (then unreachable))
    (if (i32.eq (global.get $xlChannels) (i32.const 2)) (then
      (call $rgbPackRow (local.get $p) (local.get $p) (local.get $bytes))
      ;; Keep padding for the final unaligned vector load.
      (call $poolRewind (i32.add (local.get $p) (i32.add (call $rgbOffset (local.get $bytes)) (i32.const 16))))
      (return (i32.const 3))))
    (call $poolSpan (local.get $p) (local.get $bytes))
    (local.set $groups (i32.shr_u (local.get $bytes) (i32.const 4)))
    (block $done (loop $gray
      (br_if $done (i32.ge_u (local.get $i) (local.get $groups)))
      (v128.store64_lane $pool 0 (i32.add (local.get $p) (i32.shl (local.get $i) (i32.const 3)))
        (i8x16.shuffle 0 3 4 7 8 11 12 15 0 0 0 0 0 0 0 0
          (v128.load $pool (i32.add (local.get $p) (i32.shl (local.get $i) (i32.const 4))))
          (v128.const i32x4 0 0 0 0)))
      (local.set $i (i32.add (local.get $i) (i32.const 1)))
      (br $gray)))
    (call $poolRewind (i32.add (local.get $p) (i32.shr_u (local.get $bytes) (i32.const 1))))
    (i32.const 2))

  (func $xlRestore (param $dst i32) (param $src i32) (param $stride i32)
    (local $i i32) (local $groups i32) (local $bytes i32)
    (local.set $bytes (global.get $xlSpan))
    (if (i32.and (local.get $bytes) (i32.const 15)) (then unreachable))
    (call $poolSpan (local.get $dst) (local.get $bytes))
    (local.set $groups (i32.shr_u (local.get $bytes) (i32.const 4)))
    (if (i32.eq (local.get $stride) (i32.const 3)) (then
      (call $poolSpan (local.get $src) (i32.add (i32.mul (local.get $groups) (i32.const 12)) (i32.const 4)))
      (loop $rgb
        (if (i32.ge_u (local.get $i) (local.get $groups)) (then return))
        (v128.store $pool (i32.add (local.get $dst) (i32.shl (local.get $i) (i32.const 4)))
          (i8x16.shuffle 0 1 2 16 3 4 5 16 6 7 8 16 9 10 11 16
            (v128.load $pool (i32.add (local.get $src) (i32.mul (local.get $i) (i32.const 12))))
            (v128.const i32x4 -1 -1 -1 -1)))
        (local.set $i (i32.add (local.get $i) (i32.const 1)))
        (br $rgb))))
    (if (i32.ne (local.get $stride) (i32.const 2)) (then unreachable))
    (call $poolSpan (local.get $src) (i32.shl (local.get $groups) (i32.const 3)))
    (loop $gray
      (if (i32.ge_u (local.get $i) (local.get $groups)) (then return))
      (v128.store $pool (i32.add (local.get $dst) (i32.shl (local.get $i) (i32.const 4)))
        (i8x16.shuffle 0 0 0 1 2 2 2 3 4 4 4 5 6 6 6 7
          (v128.load64_zero $pool (i32.add (local.get $src) (i32.shl (local.get $i) (i32.const 3))))
          (v128.const i32x4 0 0 0 0)))
      (local.set $i (i32.add (local.get $i) (i32.const 1)))
      (br $gray)))

  (func $xlConsume (param $src i32) (param $n i32)
    (local $part i32) (local $start i32) (local $p i32) (local $scratch i32) (local $stride i32) (local $entry v128)
    ;; A VP8L opacity hint cannot rule out transparency in the last row.
    (if (i32.eqz (global.get $xlCount)) (then
      (call $xlClassify (local.get $src) (local.get $n))
      (if (i32.and (i32.ne (global.get $flowCursor) (global.get $flowLength))
            (i32.lt_u (global.get $xlChannels) (i32.add (i32.const 2) (global.get $xlUnknown)))) (then
        (if (global.get $xlPending)
          (then (if (i32.eqz (global.get $outputResident)) (then (local.set $stride (call $xlDefer (local.get $src))))))
          (else (call $flowClearRecord (global.get $xlDeferred)) (global.set $xlPending (i32.const 1))))
        (call $flowListAdd (global.get $xlDeferred) (local.get $src) (local.get $stride))
        (if (i32.eqz (global.get $outputResident)) (then
          (global.set $flowData (call $poolAlloc (call $minU (global.get $xlSpan)
            (i32.sub (global.get $flowLength) (global.get $flowCursor)))))))
        (return)))
      (call $xlOpen (global.get $flowWidth) (global.get $flowHeight) (i32.add (global.get $xlChannels) (i32.const 1)))
      (if (global.get $xlPending) (then
        (local.set $part (i32.load $pool (global.get $xlDeferred)))
        (loop $pending
          (local.set $entry (call $flowNode (local.get $part)))
          (local.set $p (i32x4.extract_lane 0 (local.get $entry)))
          (if (i32.eqz (local.get $start)) (then (local.set $scratch (local.get $p))))
          (if (local.tee $stride (i32x4.extract_lane 1 (local.get $entry))) (then
            (call $xlRestore (local.get $scratch) (local.get $p) (local.get $stride))
            (local.set $p (local.get $scratch))))
          (call $xlStripe (local.get $p) (local.get $start))
          (local.set $start (i32.add (local.get $start) (global.get $xlSpan)))
          (br_if $pending (local.tee $part (i32x4.extract_lane 2 (local.get $entry)))))))))
    ;; A short last stripe leaves its unused tail available immediately.
    ;; Deferred stripes can have smaller allocations. Resident planes stay
    ;; live for their owner, so neither may lend storage here.
    (if (i32.and (i32.eq (global.get $flowCursor) (global.get $flowLength))
          (i32.eqz (i32.or (global.get $outputResident) (global.get $xlPending)))) (then
      (global.set $xlFree (i32.add (local.get $src) (local.get $n)))
      (global.set $xlLimit (i32.add (local.get $src) (global.get $xlSpan)))))
    (call $xlStripe (local.get $src) (i32.sub (global.get $flowCursor) (local.get $n))))

  (func $xlFinish
    (local $i i32) (local $n i32) (local $p i32)
    (if (i32.or (i32.eqz (global.get $xlCount)) (i32.ne (global.get $flowCursor) (global.get $flowLength))) (then unreachable))
    (if (i32.ne (global.get $xlIndex) (global.get $xlCount)) (then unreachable))
    (local.set $i (i32.const 0))
    (block $done (loop $lf
      (br_if $done (i32.ge_u (local.get $i) (global.get $xlPrefix)))
      (call $xlSave (local.get $i) (i32.const 0))
      (local.set $i (i32.add (local.get $i) (i32.const 1))) (br $lf)))
    (local.set $n (call $band_jxlDirectory (global.get $xlCount)))
    (local.set $p (call $poolAlloc (local.get $n)))
    (memory.copy $pool $bandMemory (call $intoPool (local.get $p) (global.get $band_writePtr) (local.get $n) (call $bandLimit)))
    (call $flowEmit (local.get $p) (local.get $n))
    (global.set $xlIndex (i32.const 0))
    (global.set $flowState (i32.const 15)))

  ;; Publish only the next requested group.
  (func $xlPull
    (local $p i32)
    (if (i32.eq (global.get $xlIndex) (global.get $xlCount))
      (then (global.set $flowState (i32.const 18)) (return)))
    (local.set $p (call $xlSlot (global.get $xlIndex)))
    (global.set $flowRewind (global.get $flowTop))
    (call $flowEmit (i32.load $bandIO (local.get $p)) (i32.load $bandIO offset=4 (local.get $p)))
    (global.set $xlIndex (i32.add (global.get $xlIndex) (i32.const 1))))
