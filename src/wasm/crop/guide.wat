  (global $cropGuide (mut i32) (i32.const 0))
  (global $faceGuide (mut i32) (i32.const 0))
  (global $faceGuideW (mut i32) (i32.const 0))
  (global $faceGuideH (mut i32) (i32.const 0))
  (global $faceGuideY (mut i32) (i32.const 0))
  (global $cropGuideW (mut i32) (i32.const 0))
  (global $cropGuideH (mut i32) (i32.const 0))
  (global $cropGuideReverse (mut i32) (i32.const 0))
  (global $cropGuideY (mut i32) (i32.const 0))

  ;; Map output reversals back to the input axes. When a sample falls
  ;; exactly on a pixel edge, a mirrored axis must pick the other neighbour.
  (func $guideReverse (param $turn i32) (param $flip i32) (param $mask i32) (result i32)
    (if (i32.and (local.get $turn) (i32.const 1)) (then
      (local.set $mask (i32.or (i32.shr_u (local.get $mask) (i32.const 1))
        (i32.and (i32.shl (local.get $mask) (i32.const 1)) (i32.const 2))))))
    (i32.xor (i32.xor (local.get $mask) (local.get $flip))
      (i32.and (i32.shr_u (i32.const 0x78) (i32.shl (local.get $turn) (i32.const 1))) (i32.const 3))))

  (func $cropGuideOpen (param $w i32) (param $h i32) (param $turn i32) (param $flip i32) (param $exif i32) (param $options i32)
    (local $rev i32)
    (local.set $rev (call $guideReverse (local.get $turn) (local.get $flip) (i32.const 0)))
    (if (local.get $exif) (then
      (local.set $rev (call $guideReverse (call $exifAxes (local.get $exif)) (local.get $rev)))))
    (global.set $cropGuideReverse (local.get $rev))
    (global.set $cropGuide (call $poolAlloc (i32.const 9216)))
    (global.set $cropGuideY (i32.const 0))
    ;; Retain the exact auto samples for fallback. The two grids have
    ;; different pixel centers, even on images divisible by 96.
    (global.set $faceGuide (i32.const 0))
    (if (i32.eq (i32.load8_u $pool offset=11 (local.get $options)) (i32.const 2)) (then
      (call $faceFit (local.get $w) (local.get $h) (i32.const 1024))
      (global.set $faceGuideH) (global.set $faceGuideW)
      (global.set $faceGuide (call $poolAlloc (call $faceGuideBytes)))
      (global.set $faceGuideY (i32.const 0))))
    (global.set $cropGuideW (local.get $w))
    (global.set $cropGuideH (local.get $h))
    (if (i32.gt_u (i32.mul (global.get $cropGuideW) (global.get $cropGuideH)) (i32.const 16777216))
      (then
        (call $previewSize (global.get $cropGuideW) (global.get $cropGuideH))
        (global.set $cropGuideH) (global.set $cropGuideW))))

  (func $faceGuideBytes (result i32)
    (i32.shl (i32.mul (global.get $faceGuideW) (global.get $faceGuideH)) (i32.const 2)))

  (func $guideIndex (param $i i32) (param $preview i32) (param $axis i32) (param $side i32) (result i32)
    (i32.div_u (i32.sub
      (i32.mul (i32.add (i32.shl (local.get $i) (i32.const 1)) (i32.const 1)) (local.get $preview))
      (i32.ne (i32.and (global.get $cropGuideReverse) (local.get $axis)) (i32.const 0)))
      (i32.shl (local.get $side) (i32.const 1))))

  ;; Tap the last resize input, including repeated samples on narrow images.
  (global $guideStage (mut i32) (i32.const 0))
  (func $guideRow (param $y i32) (param $src i32) (param $n i32) (param $region i32)
    (global.set $cropGuideY (call $sampleGuideRow (local.get $y) (local.get $src) (local.get $n) (local.get $region)
      (global.get $cropGuide) (global.get $cropGuideY) (i32.const 48) (i32.const 48)))
    (if (global.get $faceGuide) (then
      (global.set $faceGuideY (call $sampleGuideRow (local.get $y) (local.get $src) (local.get $n) (local.get $region)
        (global.get $faceGuide) (global.get $faceGuideY) (global.get $faceGuideW) (global.get $faceGuideH))))))

  (func $sampleGuideRow (param $y i32) (param $src i32) (param $n i32) (param $region i32)
    (param $base i32) (param $cursor i32) (param $cols i32) (param $rows i32) (result i32)
    (local $x i32) (local $dst i32)
    (if (i32.ne (local.get $n) (i32.shl (global.get $cropGuideW) (i32.const 2))) (then unreachable))
    (loop $rows
      (if (i32.ge_u (local.get $cursor) (local.get $rows)) (then (return (local.get $cursor))))
      (if (i32.ne (local.get $y) (call $guideIndex (local.get $cursor)
            (global.get $cropGuideH) (i32.const 2) (local.get $rows))) (then (return (local.get $cursor))))
      (local.set $dst (i32.add (local.get $base) (i32.mul (local.get $cursor) (i32.shl (local.get $cols) (i32.const 2)))))
      (local.set $x (i32.const 0))
      (loop $cols
        (call $rowToPool (local.get $dst)
          (i32.add (local.get $src) (i32.shl (call $guideIndex (local.get $x)
            (global.get $cropGuideW) (i32.const 1) (local.get $cols)) (i32.const 2))) (i32.const 4) (local.get $region))
        (local.set $dst (i32.add (local.get $dst) (i32.const 4)))
        (br_if $cols (i32.lt_u (local.tee $x (i32.add (local.get $x) (i32.const 1))) (local.get $cols))))
      (local.set $cursor (i32.add (local.get $cursor) (i32.const 1)))
      (br $rows)) unreachable)

  ;; Reduce incoming rows before staging a resident canvas. Preserve the
  ;; original geometry for the surface transform and optional crop guide.
  (func $reduceRowsOpen (param $buffered i32) (result i32)
    (local $guide i32)
    (local $p i32) (local $turn i32) (local $fit i32) (local $tw i32) (local $th i32)
    (local $sw i32) (local $sh i32) (local $ow i32) (local $oh i32)
    (local $pw i32) (local $ph i32) (local $preview i32) (local $useLanczos i32)
    (block $skip
      (br_if $skip (i32.or (global.get $flowSW) (global.get $cropGuide)))
      (br_if $skip (i32.or (global.get $flowGrid) (global.get $routeIndex)))
      (br_if $skip (i32.or (i32.eqz (global.get $flowReduce)) (i32.eq (global.get $flowKind) (i32.const 1))))
      (local.set $p (global.get $flowTarget))
      (local.set $guide (i32.load8_u $pool offset=11 (local.get $p)))
      (local.set $fit (i32.load8_u $pool offset=10 (local.get $p)))
      (local.set $tw (i32.load16_u $pool offset=4 (local.get $p)))
      (local.set $th (i32.load16_u $pool offset=6 (local.get $p)))
      (local.set $turn (i32.load8_u $pool offset=8 (local.get $p)))
      (if (local.get $guide) (then
        (br_if $skip (i32.gt_u (i32.sub (local.get $fit) (i32.const 3)) (i32.const 1)))
        (br_if $skip (i32.or (i32.eqz (local.get $tw)) (i32.eqz (local.get $th)))))
        (else
          (br_if $skip (i32.eqz (local.get $buffered)))
          (br_if $skip (i32.eqz (i32.or (local.get $tw) (local.get $th))))
          (br_if $skip (i32.or (local.get $turn) (i32.load8_u $pool offset=9 (local.get $p))))
          (br_if $skip (call $needsOrientation (global.get $flowOrientation)))))
      (call $pipeFit (global.get $flowW) (global.get $flowH)
        (call $targetAxes (local.get $tw) (local.get $th) (i32.mul (local.get $turn) (i32.const 90))
          (global.get $flowOrientation)) (local.get $fit) (f64.const 0.5) (f64.const 0.5))
      drop drop (local.set $oh) (local.set $ow) (local.set $sh) (local.set $sw)
      ;; A fractional crop offset must be applied by the area sampler itself.
      (br_if $skip (i32.and (i32.eqz (local.get $guide))
        (i32.or (i32.ne (local.get $ow) (local.get $sw)) (i32.ne (local.get $oh) (local.get $sh)))))
      (local.set $pw (global.get $flowW)) (local.set $ph (global.get $flowH))
      (local.set $preview (i32.gt_u (i32.mul (local.get $pw) (local.get $ph)) (i32.const 16777216)))
      (if (local.get $preview) (then
        (call $previewSize (local.get $pw) (local.get $ph)) (local.set $ph) (local.set $pw)))
      (br_if $skip (i32.or (i32.gt_u (local.get $sw) (local.get $pw)) (i32.gt_u (local.get $sh) (local.get $ph))))
      (br_if $skip (i32.and (i32.eq (local.get $sw) (local.get $pw)) (i32.eq (local.get $sh) (local.get $ph))))
      ;; Leave radius-three filtering to the resident sampler.
      (call $resizePlan (local.get $pw) (local.get $ph) (local.get $sw) (local.get $sh)
        (local.get $ow) (local.get $oh) (i32.const 0)) drop drop (local.set $useLanczos) drop
      (br_if $skip (local.get $useLanczos))
      (if (local.get $guide) (then
        (call $cropGuideOpen (global.get $flowW) (global.get $flowH) (local.get $turn)
          (i32.load8_u $pool offset=9 (local.get $p)) (global.get $flowOrientation) (local.get $p))))
      (call $api_work.reset)
      (call $api_work.stageBegin (global.get $flowW) (global.get $flowH) (i32.const 1)
        (select (local.get $pw) (local.get $sw) (local.get $preview))
        (select (local.get $ph) (local.get $sh) (local.get $preview)) (i32.const 1))
      (if (local.get $preview) (then
        (call $work_stPush (i32.const -1) (i32.const 0) (i32.const 3)
          (local.get $pw) (local.get $ph) (local.get $sw) (local.get $sh) (local.get $sw) (local.get $sh)
          (i32.const 0) (i32.const 0) (i32.const 0) (i32.const 0) (i32.const 0))))
      (global.set $flowStage (i32.const 0))
      (global.set $flowCursor (i32.const 0))
      (call $bandsStages (i32.const 0) (i32.const 1))
      (if (local.get $guide) (then
        (global.set $guideStage (select (call $stageNext (global.get $flowStage))
          (global.get $flowStage) (local.get $preview)))))
      (call $openPreview (local.get $sw) (local.get $sh))
      (return (i32.const 1)))
    (i32.const 0))

  ;; Interlaced images and animation frames become rows after composition.
  (func $cropCanvas
    (local $src i32) (local $stride i32) (local $rows i32) (local $region i32)
    (local.set $region (i32.ne (global.get $flowPtr) (i32.const 0)))
    (local.set $src (select (global.get $flowPtr) (global.get $flowData) (local.get $region)))
    (if (i32.eqz (local.get $src)) (then (return)))
    (if (call $reduceRowsOpen (i32.const 0)) (then
      (local.set $stride (i32.shl (global.get $flowW) (i32.const 2)))
      (local.set $rows (global.get $flowH))
      (loop $rows
        (call $bandsRow (global.get $flowStage) (local.get $src) (local.get $stride) (local.get $region))
        (local.set $src (i32.add (local.get $src) (local.get $stride)))
        (br_if $rows (local.tee $rows (i32.sub (local.get $rows) (i32.const 1)))))
      (global.set $flowPtr (i32.const 0))
      (call $finishPreview))))
