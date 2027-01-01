  (global $flowMulti (mut i32) (i32.const 0))
  (global $flowNested (mut i32) (i32.const 0))
  (global $flowCW (mut i32) (i32.const 0))
  (global $flowCH (mut i32) (i32.const 0))
  (global $flowCanvas (mut i32) (i32.const 0))
  (global $flowColor (mut i32) (i32.const 0))
  (global $flowLoop (mut i32) (i32.const 0))
  (global $flowReplay (mut i32) (i32.const 0))
  (global $retainFrames (mut i32) (i32.const 0))
  (global $flowTotal (mut i32) (i32.const 0))
  (global $frameSeq (mut i32) (i32.const 0))
  (global $flowKept (mut i32) (i32.const 0))
  (global $flowTime (mut f64) (f64.const 0))
  (global $flowSize (mut i32) (i32.const 0))
  (global $frameEncoded (mut i32) (i32.const 0))
  (global $flowMore (mut i32) (i32.const 0))
  (global $flowRecord (mut i32) (i32.const 0))
  (global $flowAt (mut i32) (i32.const 0))
  (global $flowWait (mut i32) (i32.const 0))
  (global $flowApMode (mut i32) (i32.const 0))
  (global $flowPoster (mut i32) (i32.const 0))
  (global $flowCompose (mut i32) (i32.const 0))
  (global $flowBytes (mut i32) (i32.const 0))
  (global $flowAllocation (mut i32) (i32.const 0))
  (global $flowBefore (mut i32) (i32.const 0))
  (global $flowAfter (mut i32) (i32.const 0))
  (global $frameBase (mut i32) (i32.const 0))
  (func $framesReset
    (global.set $flowMulti (i32.const 0))
    (global.set $flowNested (i32.const 0))
    (global.set $flowCanvas (i32.const 0))
    (global.set $flowColor (i32.const 0))
    (global.set $flowLoop (i32.const 0))
    (memory.fill $pool (global.get $flowPrefix) (i32.const 0) (i32.const 16))
    (global.set $flowReplay (i32.const 0))
    (global.set $retainFrames (i32.const 0))
    (global.set $flowTotal (i32.const 0))
    (global.set $flowKept (i32.const 0))
    (global.set $frameSeq (i32.const 0))
    (global.set $flowSize (i32.const 0))
    (global.set $flowMore (i32.const 0))
    (global.set $flowRiffOpen (i32.const 0))
    (global.set $flowInner (i32.const 0))
    (global.set $flowFirst (i32.const 0))
    (global.set $flowMaskSize (i32.const 0))
    (global.set $flowReadPlane (i32.const 1))
    (global.set $flowRecord (i32.const 0))
    (global.set $flowWait (i32.const 0))
    (global.set $flowApMode (i32.const 1))
    (global.set $flowColorBand (i32.const 0)))

  (func $framesEnable
    (if (i32.eqz (i32.ge_s (call $animationMode (global.get $flowFormat)) (i32.const 0)))
      (then
        (call $flowFail (i32.const 12)) unreachable))
    (global.set $flowMulti (i32.const 1)))

  (func $frameAdd (param $data i32) (param $n i32) (param $w i32) (param $h i32)
    (local $p i32)
    (if (i32.eqz (i32.lt_u (global.get $flowTotal) (i32.const 256)))
      (then
        (call $flowFail (i32.const 13)) unreachable))
    (local.set $p (i32.add (global.get $flowFrames) (i32.mul (global.get $flowTotal) (i32.const 16))))
    (i32.store $bandIO (local.get $p) (local.get $data))
    (i32.store $bandIO offset=4 (local.get $p) (local.get $n))
    (i32.store $bandIO offset=8 (local.get $p) (local.get $w))
    (i32.store $bandIO offset=12 (local.get $p) (local.get $h))
    (global.set $flowTotal (i32.add (global.get $flowTotal) (i32.const 1))))

  (func $frameBlit (param $gif i32) (param $out i32) (result i32)
    (local $op i32) (local $p i32) (local $off i32) (local $n i32)
    (loop $blit
      (if (local.get $gif)
        (then
          (call $api_frameBlit) (local.set $n) (local.set $off) (local.set $p) (local.set $op))
        (else
          (call $api_frameTransfer) (local.set $n) (local.set $off) (local.set $p) (local.set $op)))
      (if (i32.eqz (local.get $op))
        (then
          (return (local.get $out))))
      (if (i32.eqz (i32.gt_s (local.get $op) (i32.const 0)))
        (then
          (call $flowFail (i32.const 1)) unreachable))
      (if (i32.or (i32.eq (local.get $op) (i32.const 1)) (i32.eq (local.get $op) (i32.const 4)))
        (then
          (memory.copy 0 $pool (call $fromPool (local.get $p) (i32.add (select (global.get $flowCanvas) (global.get $flowData) (i32.eq (local.get $op) (i32.const 1)))
              (local.get $off)) (local.get $n) (call $mainLimit))))
        (else
          (if (i32.eq (local.get $op) (i32.const 5))
            (then
              (local.set $out (call $poolCopy (local.get $p) (local.get $n))))
            (else
              (memory.copy $pool 0 (call $intoPool (i32.add (select (local.get $out) (global.get $flowCanvas) (i32.eq (local.get $op) (i32.const 2)))
                  (local.get $off)) (local.get $p) (local.get $n) (call $mainLimit)))))))
      (br $blit))
    unreachable)

  (func $frameCopy (param $bytes i32) (param $allocation i32) (param $before i32) (param $after i32)
    (param $canvas i32)
    (local $out i32)
    (if (i32.eq (local.get $allocation) (i32.const 1))
      (then
        ;; frameOpen selects this mode only for a large first frame.
        ;; Both canvases are fresh and the active rows span [before, after).
        (local.set $canvas (call $poolZero (local.get $bytes)))
        (local.set $out (call $flowSolid (local.get $bytes) (global.get $flowColor)))
        (if (global.get $flowColor) (then
          (if (i32.gt_u (local.get $before) (local.get $after)) (then unreachable))
          (if (i32.gt_u (local.get $after) (local.get $bytes)) (then unreachable))
          (memory.copy $pool $pool (local.get $canvas) (local.get $out) (local.get $before))
          (memory.copy $pool $pool
            (i32.add (local.get $canvas) (local.get $after))
            (i32.add (local.get $out) (local.get $after))
            (i32.sub (local.get $bytes) (local.get $after))))))
      (else
        (if (i32.eqz (local.get $canvas)) (then
          (local.set $canvas (call $poolZero (local.get $bytes)))))
        (if (local.get $allocation) (then
          (local.set $out (call $poolClone (local.get $canvas) (local.get $bytes)))))))
    (global.set $flowCanvas (local.get $canvas))
    (global.set $flowData (call $frameBlit (i32.const 0) (local.get $out))))

  (func $gifStart
    (call $flowClearRecord (global.get $flowGifSlots))
    (call $api_frameResume (i32.const 0) (i32.const 0) (i32.const 0) (i32.const 0) (i32.const 0) (i32.const 0)
      (i32.const 0) (i32.const 0) (i32.const 0))
    (global.set $flowState (i32.const 11)))

  ;; Small canvases may use Lanczos. Keep the full area grid for large stills.
  (func $gifSimpleRows (param $w i32) (param $h i32) (result i32)
    (i32.and (i32.eq (call $rasterClass (local.get $w) (local.get $h)) (i32.const 1))
      (call $simpleScale)))

  (func $gifRowsOpen (result i32)
    (if (i32.eqz (global.get $flowFormat)) (then (return (i32.const 0))))
    (if (i32.eqz (call $gifSingleScreen)) (then (return (i32.const 0))))
    (if (i32.eqz (call $gifSimpleRows (global.get $grW) (global.get $grH))) (then (return (i32.const 0))))
    (global.set $flowW (global.get $grW))
    (global.set $flowH (global.get $grH))
    (global.set $flowReduce (i32.const 0))
    (call $flowGridOpen (i32.const 1) (i32.const 0))
    (global.get $flowGrid))

  (func $flowGif
    (local $n i32) (local $op i32) (local $a i32) (local $b i32) (local $c i32)
    (local $p i32)
    ;; Yield after each painted span so a streaming encoder can drain it.
    (if (global.get $flowGrid) (then
      (call $api_frameBlit) (local.set $n) drop (local.set $p) (local.set $op)
      (if (i32.eqz (local.get $op)) (then (call $flowDecoded) (return)))
      (if (i32.eq (local.get $op) (i32.const 1)) (then
        ;; Transparent pixels in the only frame have no previous contents.
        (memory.fill (local.get $p) (i32.const 0) (local.get $n)) (return)))
      (if (i32.ne (local.get $op) (i32.const 2)) (then (call $flowFail (i32.const 1)) unreachable))
      (call $flowStrip (local.get $p) (local.get $n))
      (return)))
    (if (global.get $flowRecord)
      (then
        (call $api_decoderTake (global.get $flowRecord) (global.get $flowAt)) drop
        (global.set $flowRecord (i32.const 0))))
    (if (global.get $flowWait)
      (then
        (local.set $n (call $minU (global.get $flowWait)
            (i32.add (global.get $inUsed) (global.get $flowRemaining))))
        (if (i32.gt_u (local.get $n) (global.get $inUsed))
          (then
            (call $flowFill (local.get $n))
            (return)))
        (global.set $flowWait (i32.const 0))))
    (call $api_frameRead (local.get $n)) (local.set $c) (local.set $b) (local.set $a) (local.set $op)
    (if (i32.eqz (i32.ne (local.get $op) (i32.const -2)))
      (then
        (call $flowFail (i32.const 13)) unreachable))
    (if (i32.eqz (i32.ge_s (local.get $op) (i32.const 0)))
      (then
        (call $flowFail (i32.const 1)) unreachable))
    (if (i32.eq (local.get $op) (i32.const 1))
      (then
        (global.set $flowRecord (local.get $a))
        (global.set $flowAt (local.get $b))
        (call $flowFill (local.get $a))
        (return)))
    (if (i32.eq (local.get $op) (i32.const 2))
      (then
        (call $flowCharge (local.get $b))
        (global.set $flowWait (local.get $a))
        (call $flowFill (i32.const 1))
        (return)))
    (if (i32.eq (local.get $op) (i32.const 3))
      (then
        (local.set $p (call $poolEntry (global.get $flowGifSlots) (i32.const 2) (local.get $c) (i32.const 3)))
        (i32.store $pool (local.get $p) (call $poolCopy (local.get $a) (local.get $b)))
        (i32.store $pool offset=4 (local.get $p) (local.get $b))
        (return)))
    (if (i32.eq (local.get $op) (i32.const 4))
      (then
        (call $flowCharge (local.get $a))
        (return)))
    (if (i32.eq (local.get $op) (i32.const 5))
      (then
        (call $poolSlice (global.get $flowGifSlots) (i32.const 2) (local.get $b)) (local.set $n) (local.set $p)
        (memory.copy 0 $pool (call $fromPool (local.get $a) (local.get $p) (local.get $n) (call $mainLimit)))
        (return)))
    (if (i32.eq (local.get $op) (i32.const 6))
      (then
        (if (call $gifRowsOpen) (then (return)))
        (global.set $flowCanvas (call $flowSolid (local.get $a) (local.get $b)))
        (global.set $flowBytes (local.get $a))
        (return)))
    (if (i32.eq (local.get $op) (i32.const 7))
      (then
        (global.set $frameBase (global.get $flowTop))
        (local.set $p (global.get $flowCanvas))
        (if (local.get $a)
          (then
            (local.set $p (call $poolClone (local.get $p) (global.get $flowBytes)))))
        (global.set $flowData (call $frameBlit (i32.const 1) (local.get $p)))
        (if (local.get $b)
          (then
            (global.set $flowData (call $poolClone (global.get $flowData) (global.get $flowBytes)))))
        (return)))
    (global.set $flowW (local.get $a))
    (global.set $flowH (local.get $b))
    (global.set $flowTime (f64.convert_i32_u (local.get $c)))
    (call $api_frameStatus) (global.set $flowLoop) (global.set $flowMore)
    (if (i32.eqz (global.get $flowMulti))
      (then
        (if (i32.or (i32.eqz (global.get $flowMore)) (i32.eqz (global.get $flowAnimated)))
          (then
            (global.set $flowDrain (i32.const 1))
            (global.set $flowLoop (i32.const 0))
            (global.set $flowState (i32.const 14))
            (return)))
        (call $framesEnable)
        (call $tlOpen (i32.const 0) (i32.ne (global.get $flowFormat) (i32.const 5)))))
    (call $routeReset)
    (global.set $flowState (i32.const 14)))

  ;; Static PNG reuses the probe prefix. APNG replays it through the frame parser.
  (func $flowProbe
    (local $op i32) (local $p i32) (local $n i32) (local $slot i32)
    (if (i32.eq (global.get $flowKind) (i32.const 3))
      (then
        (if (i32.ge_u (global.get $inUsed) (i32.const 30))
          (then
            (if (call $api_decoderAnimated)
              (then
                (call $framesEnable)))))
        (call $flowStill)
        (return)))
    (call $api_apScan (i32.const 0) (i32.const 0) (i32.load $pool offset=8 (global.get $flowPrefix))) (local.set $slot) (local.set $n) (local.set $p) (local.set $op)
    (if (i32.gt_s (local.get $op) (i32.const 0))
      (then
        (call $flowFill (local.get $op))
        (return)))
    (if (i32.eq (local.get $op) (i32.const -1))
      (then
        (call $flowCharge (i32.const 0))
        (return)))
    (if (i32.eq (local.get $op) (i32.const -2))
      (then
        (call $flowListAdd (global.get $flowPrefix) (call $poolCopy (local.get $p) (local.get $n)) (local.get $n))
        (return)))
    (if (i32.eqz (local.get $op))
      (then
        (return)))
    (if (i32.eqz (local.get $p))
      (then
        (call $flowStill)
        (return)))
    (call $framesEnable)
    (global.set $flowReplay (i32.load $pool (global.get $flowPrefix)))
    (if (global.get $inUsed)
      (then
        (local.set $p (call $poolAlloc (global.get $inUsed)))
        (memory.copy $pool $io (call $intoPool (local.get $p) (call $inputHead) (global.get $inUsed) (call $ioLimit)))
        (call $flowListAdd (global.get $flowPrefix) (local.get $p) (global.get $inUsed))))
    (call $api_inputOpen (i32.const 0))
    (memory.fill $pool (global.get $flowPrefix) (i32.const 0) (i32.const 16))
    (call $flowFill (i32.const 33))
    (global.set $flowState (i32.const 13))
    (global.set $flowApMode (i32.const 0)))

  (func $flowApng
    (local $op i32) (local $p i32) (local $n i32) (local $slot i32) (local $q i32)
    (if (i32.eqz (global.get $flowApMode))
      (then
        (call $api_apCanvas) (global.set $flowCH) (global.set $flowCW)
        (call $flowCheck (global.get $flowCW) (global.get $flowCH) (i32.const 2)) drop
        (global.set $flowApMode (i32.const 1))))
    (if (i32.eq (global.get $flowApMode) (i32.const 3))
      (then
        (call $api_apStream) (local.set $n) (local.set $p) (local.set $op)
        (if (i32.eqz (local.get $op))
          (then
            (if (i32.eqz (global.get $flowPoster))
              (then
                (call $frameAdd (i32.load $pool (global.get $flowPartsList)) (i32.const 0) (i32.const 0) (i32.const 0))))
            (global.set $flowApMode (i32.const 1))
            (return)))
        (if (i32.gt_s (local.get $op) (i32.const 0))
          (then
            (call $flowFill (local.get $op))
            (return)))
        (if (i32.eq (local.get $op) (i32.const -1))
          (then
            (global.set $flowApMode (i32.const 2))
            (return)))
        (if (i32.eq (local.get $op) (i32.const -3))
          (then
            (call $flowCharge (i32.const 0))
            (return)))
        (if (global.get $flowPoster)
          (then
            (return)))
        (if (i32.eq (local.get $op) (i32.const -4))
          (then
            (local.set $q (call $poolAlloc (local.get $n)))
            (memory.copy $pool $io (call $intoPool (local.get $q) (local.get $p) (local.get $n) (call $ioLimit))))
          (else
            (local.set $q (call $poolCopy (local.get $p) (local.get $n)))))
        (call $flowListAdd (global.get $flowPartsList) (local.get $q) (local.get $n))
        (if (i32.eq (local.get $op) (i32.const -2))
          (then
            (local.set $q (i32.load $pool (global.get $flowPrefix)))
            (loop $share
              (if (local.get $q)
                (then
                  (call $flowBytesPart (local.get $q)) drop (local.set $q) (local.set $n) (local.set $p)
                  (call $flowListAdd (global.get $flowPartsList) (local.get $p) (local.get $n))
                  (br $share))))))
        (return)))
    (call $api_apScan (global.get $flowApMode) (global.get $flowTotal)
        (i32.load $pool offset=8 (global.get $flowPrefix))) (local.set $slot) (local.set $n) (local.set $p) (local.set $op)
    (if (i32.gt_s (local.get $op) (i32.const 0))
      (then
        (call $flowFill (local.get $op))
        (return)))
    (if (i32.eq (local.get $op) (i32.const -1))
      (then
        (call $flowCharge (i32.const 0))
        (return)))
    (if (i32.eqz (i32.ne (local.get $op) (i32.const -12)))
      (then
        (call $flowFail (i32.const 13)) unreachable))
    (if (i32.eq (global.get $flowApMode) (i32.const 2))
      (then
        (global.set $flowApMode (i32.const 3))))
    (if (i32.eqz (local.get $op))
      (then
        (return)))
    (if (i32.eq (local.get $op) (i32.const -2))
      (then
        (call $flowListAdd (global.get $flowPrefix) (call $poolCopy (local.get $p) (local.get $n)) (local.get $n))
        (return)))
    (if (i32.eq (local.get $op) (i32.const -5))
      (then
        (call $metaField (local.get $p) (local.get $slot) (local.get $n))
        (return)))
    (if (i32.eq (local.get $op) (i32.const -6))
      (then
        (global.set $flowOrientation (local.get $p))
        (return)))
    (if (i32.eq (local.get $op) (i32.const -9))
      (then
        (global.set $flowLoop (local.get $p))
        (return)))
    (if (i32.eq (local.get $op) (i32.const -8))
      (then
        (call $framesBegin)
        (return)))
    (global.set $flowPoster (i32.eq (local.get $op) (i32.const -7)))
    (call $api_apStreamOpen (global.get $flowPoster))
    (call $flowClearRecord (global.get $flowPartsList))
    (global.set $flowApMode (i32.const 3)))

  (func $framesBegin
    (if (i32.eqz (global.get $flowTotal))
      (then
        (call $flowFail (i32.const 1)) unreachable))
    (if (i32.eqz (call $frameBudget (global.get $flowCW) (global.get $flowCH) (global.get $flowTotal)))
      (then
        (call $flowFail (i32.const 13)) unreachable))
    (call $tlOpen (global.get $flowTotal) (i32.ne (global.get $flowFormat) (i32.const 5)))
    (global.set $flowDrain (i32.const 1))
    (global.set $flowState (i32.const 20)))

  ;; Decode one retained payload, composite with disposal, then render the frame.
  ;; The previous canvas must survive transforms of the displayed snapshot.
  (func $flowFrame
    (local $index i32) (local $p i32)
    (if (global.get $flowNested)
      (then
        (global.set $flowNested (i32.const 0))
        (global.set $flowInputPtr (i32.const 0))
        (global.set $flowW (global.get $flowCW))
        (global.set $flowH (global.get $flowCH))
        (if (global.get $flowCompose)
          (then
            (if (i32.eq (global.get $flowCompose) (i32.const 2))
              (then
                (if (i32.eqz (global.get $flowCanvas)) (then
                  (global.set $flowCanvas (call $poolAlloc (global.get $flowBytes)))))
                (memory.copy $pool $pool (call $withinPool (global.get $flowCanvas) (global.get $flowData) (global.get $flowBytes))))
              (else (global.set $flowCanvas (i32.const 0)))))
          (else
            (call $frameCopy (global.get $flowBytes) (global.get $flowAllocation) (global.get $flowBefore)
              (global.get $flowAfter) (global.get $flowCanvas))))
        (global.set $flowMeta (i32.const 1))
        (call $routeReset)
        (global.set $flowState (i32.const 14))
        (return)))
    (call $tlCursor (global.get $flowCW) (global.get $flowCH) (global.get $flowColor)) (global.set $flowAfter) (global.set $flowBefore) (global.set $flowAllocation) (global.set $flowBytes) (global.set $flowCompose) (global.set $flowTime) (local.set $index)
    ;; tlCursor returns a slot checked by tlSlot or the end sentinel -1.
    (if (i32.ge_u (local.get $index) (i32.const 256))
      (then
        (call $sequenceStart)
        (return)))
    (local.set $p (i32.add (global.get $flowFrames) (i32.mul (local.get $index) (i32.const 16))))
    (call $flowResetImage)
    (global.set $frameBase (global.get $flowTop))
    (global.set $flowNested (i32.const 1))
    (if (i32.eq (global.get $flowKind) (i32.const 2))
      (then
        (call $flowPngStart (i32.load $bandIO (local.get $p)))
        (return)))
    (global.set $flowW (i32.load $bandIO offset=8 (local.get $p)))
    (global.set $flowH (i32.load $bandIO offset=12 (local.get $p)))
    (call $api_inputOpen (i32.const 0))
    (global.set $flowInputPtr (i32.load $bandIO (local.get $p)))
    (global.set $flowEnd (i32.load $bandIO offset=4 (local.get $p)))
    (global.set $flowRemaining (global.get $flowEnd))
    (global.set $flowInner (i32.const 1))
    (global.set $flowMaskSize (i32.const 0))
    (call $api_riffOpen (i32.load $bandIO offset=4 (local.get $p)) (i32.const 1))
    (global.set $flowState (i32.const 9)))

  ;; Palette selection needs replay, but only the displayed frame is live.
  (func $gifOutputOpen
    (local $first i32)
    (drop (call $flowCheck (global.get $flowW) (global.get $flowH) (i32.const 2)))
    (local.set $first (i32.le_u (global.get $flowKept) (i32.const 1)))
    (call $writerReset)
    (if (local.get $first) (then
      (if (i32.gt_u (global.get $flowLoop) (i32.const 65536)) (then (call $flowFail (i32.const 24)) unreachable))
      (call $gifBegin (global.get $flowW) (global.get $flowH) (global.get $flowLoop)
        (i32.shl (global.get $flowMulti) (i32.const 1)))))
    (global.set $writePos (i32.eqz (local.get $first)))
    (if (i32.eqz (call $gifFrameStart (i32.const 0)
        (select (global.get $flowTime) (f64.const 0) (global.get $flowMulti)) (i32.eqz (global.get $flowMulti))))
      (then (call $flowFail (i32.const 25)) unreachable)))

  ;; Keep codec scratch borrowed until the consumer accepts this window.
  (func $gifOutputStep (result i32)
    (local $n i32)
    (local.set $n (call $outNext))
    (block $ready
      (br_if $ready (local.get $n))
      (loop $pass
        (if (i32.ge_u (global.get $gwPos) (global.get $gwLength)) (then (return (i32.const 0))))
        (local.set $n (call $minU (i32.const 131072) (i32.sub (global.get $gwLength) (global.get $gwPos))))
        (if (i32.eq (global.get $outputKind) (i32.const 4))
          (then
            (local.set $n (call $gifPackWrite (i32.add (global.get $flowData)
              (i32.shr_u (global.get $gwPos) (i32.const 1))) (local.get $n))))
          (else
            (memory.copy 0 $pool (call $fromPool (global.get $gifPixels) (i32.add (global.get $flowData) (global.get $gwPos)) (local.get $n) (call $mainLimit)))
            (local.set $n (call $gifPush (local.get $n)))))
        (local.set $n (call $outPublish (local.get $n)))
        (br_if $pass (i32.eqz (local.get $n)))))
    (global.set $flowRewind (global.get $flowTop))
    (call $flowBorrow (local.get $n))
    (i32.const 1))

  ;; Move the encoded suffix over decoder and transform scratch. Queue nodes
  ;; and payloads may be interleaved in a different order from emission.
  (func $frameCompact (param $base i32)
    (local $dst i32) (local $delta i32) (local $node i32) (local $next i32) (local $part v128) (local $p i32)
    (local.set $dst (global.get $frameBase))
    (if (i32.ge_u (global.get $flowCanvas) (local.get $dst)) (then
      (memory.copy $pool $pool (call $withinPool (local.get $dst) (global.get $flowCanvas) (global.get $flowBytes)))
      (global.set $flowCanvas (local.get $dst))
      (local.set $dst (call $mmAlign (i32.add (local.get $dst) (global.get $flowBytes))))))
    (global.set $flowCapacity (i32.const 0))
    (if (i32.eqz (global.get $retainFrames)) (then
      (global.set $flowRewind (local.get $dst))
      (return)))
    (local.set $delta (i32.sub (local.get $base) (local.get $dst)))
    (local.set $node (global.get $flowHead))
    (loop $link
      (local.set $part (call $flowNode (local.get $node)))
      (local.set $p (i32x4.extract_lane 0 (local.get $part)))
      (if (i32.or (i32.lt_u (local.get $node) (local.get $base))
            (i32.lt_u (local.get $p) (local.get $base))) (then unreachable))
      (i32.store $pool (local.get $node) (i32.sub (local.get $p) (local.get $delta)))
      (if (local.tee $next (i32x4.extract_lane 2 (local.get $part))) (then
        (i32.store $pool offset=8 (local.get $node) (i32.sub (local.get $next) (local.get $delta)))
        (local.set $node (local.get $next)) (br $link))))
    (memory.copy $pool $pool (call $withinPool (local.get $dst) (local.get $base) (i32.sub (global.get $flowTop) (local.get $base))))
    (global.set $flowHead (i32.sub (global.get $flowHead) (local.get $delta)))
    (call $poolRestore (i32.sub (global.get $flowTop) (local.get $delta))))

  ;; Retain encoded chunks only for containers requiring a final count or size.
  (func $frameKeep
    (local $action i32)
    (call $flowCheck (global.get $flowW) (global.get $flowH) (i32.const 2)) drop
    (local.set $action (call $api_timelineAccept (global.get $flowW) (global.get $flowH)))
    (if (i32.eqz (i32.ne (local.get $action) (i32.const -2)))
      (then
        (call $flowFail (i32.const 13)) unreachable))
    (if (i32.eqz (i32.ge_s (local.get $action) (i32.const 0)))
      (then
        (call $flowFail (i32.const 1)) unreachable))
    (if (i32.eqz (i32.lt_u (global.get $flowKept) (i32.const 256)))
      (then
        (call $flowFail (i32.const 13)) unreachable))
    ;; Only RIFF needs the final payload size. APNG can stream whenever
    ;; the parser already knows the count. GIF input learns it at EOF.
    (global.set $retainFrames (i32.and (local.get $action)
      (i32.or (i32.eqz (global.get $flowTotal)) (i32.ne (global.get $flowFormat) (i32.const 2)))))
    (global.set $flowKept (i32.add (global.get $flowKept) (i32.const 1)))
    (global.set $frameEncoded (global.get $flowTop))
    (call $outputSurface)
    ;; The strip writer resets its region on open. Reserve fcTL after reset.
    (if (i32.eq (global.get $flowFormat) (i32.const 2)) (then
      (global.set $band_tlSeq (i32.add (global.get $frameSeq) (i32.const 1))))))

  ;; timelineAccept advances the cursor before we replace a consumed
  ;; descriptor. GIF streams have no input descriptors in this directory.
  (func $retainedSlot (param $index i32) (param $count i32) (result i32)
    (if (i32.or (i32.ge_u (local.get $index) (local.get $count))
                (i32.ge_u (local.get $index) (i32.const 256))) (then unreachable))
    (i32.add (global.get $flowFrames) (i32.shl (local.get $index) (i32.const 4))))

  (func $frameComplete
    (local $p i32)
    (call $frameCompact (global.get $frameEncoded))
    ;; WebP records a payload size. APNG records the next control number.
    (if (i32.eq (global.get $flowFormat) (i32.const 2)) (then
      (global.set $frameSeq (global.get $band_tlSeq))
      (global.set $flowBandSize (global.get $frameSeq))))
    (if (i32.and (global.get $tlPack) (i32.eqz (global.get $retainFrames))) (then
      (local.set $p (global.get $flowHead))
      (global.set $flowHead (i32.const 0))
      (global.set $flowTail (i32.const 0))
      (if (i32.eq (global.get $flowKept) (i32.const 1)) (then
        (global.set $seqMode (i32.const 1))
        (global.set $tlPng (i32.const 1))
        (global.set $tlSeq (i32.const 0))
        (global.set $tlLoop (global.get $flowLoop))
        (global.set $writePtr (global.get $packetPrefix))
        (call $flowPublish (call $tlPrefix))
        (call $flowPublish (call $tlHeader))))
      ;; timelineAccept already advanced this frame; control advances it again.
      (global.set $tlIndex (i32.sub (global.get $flowKept) (i32.const 1)))
      (call $framePublish (local.get $p) (global.get $flowTime) (global.get $band_tlSeq))))
    (if (global.get $retainFrames) (then
      (local.set $p (call $retainedSlot
        (i32.sub (global.get $flowKept) (i32.const 1)) (global.get $tlIndex)))
      (f64.store $bandIO offset=8 (local.get $p) (global.get $flowTime))
      (i32.store $bandIO (local.get $p) (global.get $flowHead))
      (i32.store $bandIO offset=4 (local.get $p) (global.get $flowBandSize))
      (global.set $flowRewind (i32.const 0))
      (global.set $flowHead (i32.const 0))
      (global.set $flowTail (i32.const 0))))
    (if (i32.eq (global.get $flowKind) (i32.const 5))
      (then
        (if (global.get $flowMore)
          (then
            (call $flowResetImage)
            (call $api_frameResume (global.get $grIndex) (global.get $grW) (global.get $grH) (global.get $grColors)
              (global.get $grBg) (global.get $gdDelay) (global.get $gdKey) (global.get $gdDispose)
              (global.get $gdLoop))
            (global.set $flowState (i32.const 11)))
          (else
            (global.set $flowDrain (i32.const 1))
            (call $sequenceStart))))
      (else
        (global.set $flowState (i32.const 20)))))

  (func $sequenceStart
    (local $status i32)
    (call $flowCheck (global.get $flowW) (global.get $flowH) (i32.const 2)) drop
    (if (i32.eqz (call $frameBudget (global.get $flowW) (global.get $flowH) (global.get $flowKept)))
      (then
        (call $flowFail (i32.const 13)) unreachable))
    (if (i32.and (global.get $flowMulti) (i32.eq (global.get $flowFormat) (i32.const 5))) (then
      (local.set $status (call $poolAlloc (i32.const 1)))
      (i32.store8 $pool (local.get $status) (i32.const 59))
      (call $flowEmit (local.get $status) (i32.const 1))
      (global.set $flowState (i32.const 18)) (return)))
    (if (i32.eqz (global.get $retainFrames)) (then
      (call $crcInit)
      (call $flowPublish (call $writeSmallChunk (i32.const 0x444e4549) (global.get $packetPrefix) (i32.const 0)))
      (global.set $flowState (i32.const 18)) (return)))
    (global.set $seqMode (call $timelineFormat (global.get $flowFormat) (f64.convert_i32_u (global.get $flowLoop))))
    (if (i32.le_s (global.get $seqMode) (i32.const 0)) (then (call $flowFail (i32.const 1)) unreachable))
    (i32.store (global.get $packetPrefix) (global.get $flowColor))
    (call $timelineWrite (global.get $flowW) (global.get $flowH) (global.get $flowKept)
      (i32.eq (global.get $seqMode) (i32.const 1)) (global.get $flowLoop))
    (global.set $flowState (i32.const 17)))

  (func $flowSequence
    (local $event i32) (local $slot i32)
    (local $ms f64) (local $part i32)
    (local.set $event (call $timelineNext (global.get $flowSize)))
    (if (i32.eqz (local.get $event))
      (then
        (global.set $flowState (i32.const 18))
        (return)))
    (if (i32.gt_s (local.get $event) (i32.const 0))
      (then
        (call $flowPublish (local.get $event))
        (return)))
    (local.set $slot (call $retainedSlot (global.get $tlIndex) (global.get $flowKept)))
    (global.set $flowSize (i32.load $bandIO offset=4 (local.get $slot)))
    (if (i32.eq (local.get $event) (i32.const -1)) (then (return)))
    (local.set $ms (f64.load $bandIO offset=8 (local.get $slot)))
    (local.set $part (i32.load $bandIO (local.get $slot)))
    (global.set $flowRewind (global.get $flowTop))
    (call $framePublish (local.get $part) (local.get $ms) (i32.load $bandIO offset=4 (local.get $slot))))

  (func $framePublish (param $part i32) (param $ms f64) (param $next i32)
    (local $n i32)
    (local.set $n (call $api_timelineControl (local.get $ms) (global.get $flowSize)))
    (if (i32.eqz (local.get $n))
      (then
        (call $flowFail (i32.const 1)) unreachable))
    (call $flowPublish (local.get $n))
    (if (global.get $tlPng) (then (global.set $tlSeq (local.get $next))))
    (loop $send
      (call $flowBytesPart (local.get $part)) drop (local.set $part)
      call $flowEmit
      (br_if $send (local.get $part))))
