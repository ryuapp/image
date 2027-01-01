  ;; A zero pointer means the pixels are outside codec memory. Delay the first
  ;; transfer until a kernel actually needs RGBA (JPEG may still be tiled).
  (func $canvasInput (param $p i32) (param $bytes i32)
    (if (i32.ne (local.get $p) (global.get $input)) (then
      (memory.copy (call $copySpan (global.get $input) (local.get $p) (local.get $bytes) (call $mainLimit) (call $mainLimit))))))

  (func $padBox (param $w i32) (param $h i32) (param $ow i32) (param $oh i32)
    (param $gx f64) (param $gy f64) (param $color i32) (result i32 i32 i32 i32)
    (call $alignPoint (i32.sub (local.get $ow) (local.get $w)) (local.get $gx))
    (call $alignPoint (i32.sub (local.get $oh) (local.get $h)) (local.get $gy))
    (call $padPixel (local.get $color)))

  ;; A reduced canvas already has the final scale. The CNN chooses an
  ;; integer window, so no interpolation remains after its decision.
  (func $canvasWindow (param $source i32) (param $w i32) (param $ow i32) (param $oh i32) (param $ox i32) (param $oy i32)
    (local $offset i32)
    ;; cropOffsets measures the origin in half-pixel units.
    (local.set $offset (i32.shl (i32.add (i32.mul (local.get $oy) (local.get $w)) (local.get $ox)) (i32.const 1)))
    (if (local.get $source) (then
      (call $prepare (call $rxBytes (local.get $ow) (local.get $oh)))
      (call $planeCopy (i32.add (local.get $source) (local.get $offset)) (call $rgbaRowBytes (local.get $w))
        (call $rgbaRowBytes (local.get $ow)) (local.get $oh) (global.get $input) (call $rgbaRowBytes (local.get $ow))
        (i32.const 0) (i32.const 1))
      (return)))
    (call $blit (global.get $input) (i32.add (global.get $input) (local.get $offset))
      (local.get $ow) (local.get $oh) (call $rgbaRowBytes (local.get $ow)) (call $rgbaRowBytes (local.get $w))))

  ;; Padding and borders can consume a noncanonical source directly. Use
  ;; the front slot when it fits, otherwise pack the source before the result.
  (func $canvasPlace (param $p i32) (param $w i32) (param $h i32)
    (param $ow i32) (param $oh i32) (param $x i32) (param $y i32)
    (param $pixel i32) (param $blend i32) (result i32)
    (local $dst i32) (local $size i32) (local $bytes i32)
    (if (i32.eqz (call $fileSizeOk (local.get $ow) (local.get $oh))) (then unreachable))
    (local.set $size (i32.shl (i32.mul (local.get $ow) (local.get $oh)) (i32.const 2)))
    (local.set $dst (global.get $input))
    (if (i32.lt_u (local.get $p) (i32.add (local.get $dst) (local.get $size))) (then
      (local.set $bytes (i32.shl (i32.mul (local.get $w) (local.get $h)) (i32.const 2)))
      (call $canvasInput (local.get $p) (local.get $bytes))
      (local.set $p (global.get $input))
      (local.set $dst (i32.add (local.get $p) (local.get $bytes)))))
    (call $mmReserve (local.get $dst) (local.get $size))
    (call $place (local.get $dst) (local.get $p) (local.get $ow) (local.get $oh)
      (local.get $x) (local.get $y) (local.get $w) (local.get $h) (local.get $blend) (i32.const 1) (local.get $pixel))
    (local.get $dst))

  ;; Consume the same operation mask as the row pipeline. Suspend only for
  ;; host options (trim/border), strip processing, or an upload (-1).
  ;; A lone paint operation (-2) can reuse the original host array.
  ;; Return dimensions and placement for external canvas buffers.
  (func $canvasRun (param $w i32) (param $h i32) (param $sourceW i32) (param $sourceH i32)
    (param $p i32) (param $turn i32) (param $flip i32) (param $tw i32) (param $th i32)
    (param $fit i32) (param $gx f64) (param $gy f64) (param $auto i32) (param $color i32)
    (param $gamma f64) (param $b f64) (param $c f64) (param $s f64) (param $blur i32)
    (param $amount f64) (param $sigma f64) (param $threshold f32)
    (result i32 i32 i32 i32 i32 i32 i32 i32 i32 i32 i32 i32)
    (local $op i32) (local $bytes i32) (local $dst i32) (local $tmp i32)
    (local $action i32) (local $sw i32) (local $sh i32) (local $ow i32) (local $oh i32)
    (local $ox i32) (local $oy i32) (local $useLanczos i32) (local $mw i32) (local $mh i32)
    (local $smart i32) (local $align i32) (local $pixel i32) (local $blend i32)
    (local $source i32)
    (block $host (loop $next
      (local.set $op (call $pipeNext (local.get $w) (local.get $h)))
      (br_if $host (i32.lt_u (local.get $op) (i32.const 2)))
      (br_if $host (i32.ge_u (local.get $op) (i32.const 6)))
      (if (i32.eq (local.get $op) (i32.const 3)) (then
        (call $canvasResize (local.get $w) (local.get $h)
          (select (local.get $sourceW) (local.get $w) (local.get $sourceW))
          (select (local.get $sourceH) (local.get $h) (local.get $sourceH))
          (local.get $tw) (local.get $th) (local.get $fit) (local.get $gx) (local.get $gy) (local.get $auto))
        (local.set $align) (local.set $smart) (local.set $mh) (local.set $mw) (local.set $useLanczos)
        (local.set $oy) (local.set $ox) (local.set $oh) (local.set $ow) (local.set $sh) (local.set $sw)
        (local.set $action)
        (br_if $next (i32.eqz (local.get $action)))
        (br_if $host (i32.ne (local.get $action) (i32.const 1)))
        (br_if $host (i32.eqz (call $fileSizeOk (local.get $ow) (local.get $oh))))))
      (if (i32.eq (local.get $op) (i32.const 5)) (then
        (local.set $ow (select (local.get $tw) (local.get $w) (i32.eq (local.get $fit) (i32.const 7))))
        (local.set $oh (select (local.get $th) (local.get $h) (i32.eq (local.get $fit) (i32.const 7))))
        (br_if $host (call $largeRaster (local.get $ow) (local.get $oh)))))
      (br_if $host (call $largeRaster (local.get $w) (local.get $h)))
      ;; When the models have their own guides, Lanczos and integer crops
      ;; can read the pool directly without uploading a second canvas.
      (local.set $source (i32.const 0))
      (if (i32.and (i32.eqz (local.get $p)) (i32.eq (local.get $op) (i32.const 3)))
        (then
          (block $upload
            (if (local.get $smart) (then
              (br_if $upload (i32.eqz (global.get $cropGuide)))
              (br_if $upload (i32.and (global.get $scFace) (i32.eqz (global.get $faceGuide))))))
            (if (i32.or (local.get $useLanczos) (i32.and (local.get $smart)
                (i32.and (i32.eq (local.get $w) (local.get $sw)) (i32.eq (local.get $h) (local.get $sh)))))
              (then (local.set $source (global.get $flowData)))))))
      (if (i32.eqz (i32.or (local.get $p) (local.get $source))) (then
        (global.set $pipeTodo (i32.or (global.get $pipeTodo)
          (i32.shl (i32.const 1) (i32.sub (local.get $op) (i32.const 1)))))
        (local.set $op (select (i32.const -2) (i32.const -1)
          (i32.eq (global.get $pipeTodo) (i32.const 8))))
        (br $host)))
      (local.set $bytes (i32.shl (i32.mul (local.get $w) (local.get $h)) (i32.const 2)))
      (if (local.get $source) (then (local.set $bytes (i32.const 0))))
      (if (i32.and (i32.ne (local.get $op) (i32.const 5)) (i32.eqz (local.get $source)))
        (then (call $canvasInput (local.get $p) (local.get $bytes))))
      (if (i32.eq (local.get $op) (i32.const 2)) (then
        (local.set $p (i32.add (global.get $input) (local.get $bytes)))
        (call $mmReserve (local.get $p) (local.get $bytes))
        (call $orient (local.get $p) (local.get $w) (local.get $h) (local.get $turn) (local.get $flip))
        (if (i32.and (local.get $turn) (i32.const 1)) (then
          (local.set $tmp (local.get $w)) (local.set $w (local.get $h)) (local.set $h (local.get $tmp))
          (local.set $tmp (local.get $sourceW)) (local.set $sourceW (local.get $sourceH)) (local.set $sourceH (local.get $tmp))))
        (br $next)))
      (if (i32.eq (local.get $op) (i32.const 4)) (then
        (local.set $p (call $paintTile (local.get $w) (local.get $h) (local.get $gamma)
          (local.get $b) (local.get $c) (local.get $s) (local.get $blur)
          (local.get $amount) (local.get $sigma) (local.get $threshold)))
        (br $next)))
      (if (i32.eq (local.get $op) (i32.const 3))
        (then
          ;; The model's scratch follows the resident pixels, if any.
          (call $cropOffsets (select (i32.const 48) (local.get $w) (local.get $source))
            (select (i32.const 48) (local.get $h) (local.get $source)) (local.get $sw) (local.get $sh)
            (local.get $ow) (local.get $oh) (local.get $ox) (local.get $oy) (local.get $smart) (local.get $align))
          (local.set $oy) (local.set $ox)
          (if (i32.and (local.get $smart) (i32.and (i32.eq (local.get $w) (local.get $sw))
                (i32.eq (local.get $h) (local.get $sh))))
            (then
              (call $canvasWindow (local.get $source) (local.get $w) (local.get $ow) (local.get $oh) (local.get $ox) (local.get $oy))
              (local.set $p (global.get $input)))
            (else
              (call $resizeStorage (local.get $bytes)
                (i32.shl (i32.mul (local.get $ow) (local.get $oh)) (i32.const 2))
                (local.get $mw) (local.get $mh))
              (local.set $dst)
              (local.set $p (call $sampleCanvas (local.get $source) (local.get $dst) (local.get $w) (local.get $h)
                (local.get $sw) (local.get $sh) (local.get $ow) (local.get $oh) (local.get $ox) (local.get $oy)
                (local.get $useLanczos) (local.get $mw) (local.get $mh))))))
        (else
          (call $padBox (local.get $w) (local.get $h) (local.get $ow) (local.get $oh)
            (local.get $gx) (local.get $gy) (local.get $color))
          (local.set $blend) (local.set $pixel) (local.set $oy) (local.set $ox)
          (local.set $p (call $canvasPlace (local.get $p) (local.get $w) (local.get $h)
            (local.get $ow) (local.get $oh) (local.get $ox) (local.get $oy) (local.get $pixel) (local.get $blend)))))
      (local.set $w (local.get $ow)) (local.set $h (local.get $oh))
      (local.set $sourceW (i32.const 0)) (local.set $sourceH (i32.const 0))
      (br $next)))
    (if (i32.eq (local.get $op) (i32.const 3)) (then
      (call $rsPlan (local.get $sw) (local.get $sh) (local.get $ow) (local.get $oh)
        (local.get $ox) (local.get $oy) (local.get $mw) (local.get $mh) (local.get $smart) (local.get $align))))
    (if (i32.eq (local.get $op) (i32.const 5)) (then
      (call $padBox (local.get $w) (local.get $h) (local.get $ow) (local.get $oh)
        (local.get $gx) (local.get $gy) (local.get $color))
      (local.set $blend) (local.set $pixel) (local.set $oy) (local.set $ox)))
    (local.get $op) (local.get $p) (local.get $w) (local.get $h) (local.get $sourceW) (local.get $sourceH)
    (local.get $ow) (local.get $oh) (local.get $ox) (local.get $oy) (local.get $pixel) (local.get $blend))

  ;; Row consumers need a stage description rather than a resident raster.
  ;; Resolve rotation, scaling and pad placement before binding the sink.
  (func $bandNext (param $turn i32)
    (param $tw i32) (param $th i32) (param $fit i32) (param $gx f64) (param $gy f64)
    (result i32 i32 i32 i32 i32 i32 i32 i32 i32)
    (local $w i32) (local $h i32)
    (local $op i32) (local $ow i32) (local $oh i32) (local $sw i32) (local $sh i32)
    (local $ox i32) (local $oy i32) (local $changed i32)
    (local.set $w (global.get $pipeW)) (local.set $h (global.get $pipeH))
    (local.set $ow (local.get $w)) (local.set $oh (local.get $h))
    (loop $next
      (local.set $op (call $pipeNext (local.get $w) (local.get $h)))
      (if (i32.and (i32.eq (local.get $op) (i32.const 2)) (i32.and (local.get $turn) (i32.const 1)))
        (then (local.set $ow (local.get $h)) (local.set $oh (local.get $w))))
      (if (i32.eq (local.get $op) (i32.const 3)) (then
        (call $pipeResize (local.get $w) (local.get $h) (local.get $tw) (local.get $th)
          (local.get $fit) (local.get $gx) (local.get $gy))
        (local.set $changed) (local.set $oy) (local.set $ox) (local.set $oh)
        (local.set $ow) (local.set $sh) (local.set $sw)
        (if (i32.or (i32.gt_u (call $maxU (local.get $ow) (local.get $oh)) (i32.const 16384))
            (i32.gt_u (i32.mul (local.get $ow) (local.get $oh)) (i32.const 100000000)))
          (then (local.set $op (i32.const -1))))
        (br_if $next (i32.eqz (local.get $changed)))))
      (if (i32.eq (local.get $op) (i32.const 5)) (then
        (local.set $ow (local.get $tw)) (local.set $oh (local.get $th))
        (call $padBox (local.get $w) (local.get $h) (local.get $tw) (local.get $th)
          (local.get $gx) (local.get $gy) (i32.const 0))
        (drop) (drop) (local.set $oy) (local.set $ox))))
    (global.set $pipeW (local.get $ow)) (global.set $pipeH (local.get $oh))
    (local.get $op) (local.get $w) (local.get $h) (local.get $ow) (local.get $oh) (local.get $sw)
    (local.get $sh) (local.get $ox) (local.get $oy))

  ;; A canvas job borrows the host's source until its last transfer. Only the
  ;; span cursor (not the host) knows which kernel is running.
  (global $surfaceKernel (mut i32) (i32.const 0))
  (global $surfaceResume (mut i32) (i32.const 0))
  (global $surfaceGamma (mut f64) (f64.const 1))
  (global $surfaceB (mut f64) (f64.const 1))
  (global $surfaceC (mut f64) (f64.const 1))
  (global $surfaceS (mut f64) (f64.const 1))
  (global $surfaceBlur (mut i32) (i32.const 0))
  (global $surfaceAmount (mut f64) (f64.const 0))
  (global $surfaceSigma (mut f64) (f64.const 0))
  (global $surfaceThreshold (mut f32) (f32.const 0))

  (func $halfSpan (result i32 i32 i32 i32 i32 i32)
    (local $top i32) (local $index i32) (local $n i32)
    (local.set $n (i32.shl (global.get $scanW) (i32.const 2)))
    (local.set $top (i32.add (global.get $input) (local.get $n)))
    (if (global.get $rxPhase) (then
      (global.set $rxPhase (i32.const 0))
      (local.set $index (call $halfPush (local.get $top) (global.get $input)
        (global.get $scanW) (global.get $scanH) (global.get $scanY)))
      (global.set $scanY (i32.add (global.get $scanY) (i32.const 1)))
      (if (i32.ge_s (local.get $index) (i32.const 0)) (then
        (return (call $rxSpan (i32.const -1) (local.get $top)
          (call $rxBytes (global.get $rxOW) (local.get $index))
          (i32.shl (global.get $rxOW) (i32.const 2))))))))
    (if (i32.eq (global.get $scanY) (global.get $scanH)) (then (return (call $rxDone))))
    (global.set $rxPhase (i32.const 1))
    (call $rxSpan (i32.const 1) (global.get $input)
      (i32.mul (global.get $scanY) (local.get $n)) (local.get $n)))

  (func (export "surfaceSpan") (result i32 i32 i32 i32 i32 i32 i32)
    (local $k i32) (local $from i32) (local $stride i32) (local $pitch i32) (local $lines i32)
    (local.set $k (global.get $surfaceKernel))
    (if (i32.eq (local.get $k) (i32.const 1)) (then (return (call $trimSpan) (i32.const 0))))
    (if (i32.eq (local.get $k) (i32.const 2)) (then (return (call $rotateSpan) (i32.const 0))))
    (if (i32.eq (local.get $k) (i32.const 3)) (then (return (call $resizeSpan) (i32.const 0))))
    (if (i32.eq (local.get $k) (i32.const 5)) (then (return (call $padSpan) (i32.const 0))))
    (if (i32.eq (local.get $k) (i32.const 7)) (then (return (call $sampleSpan) (i32.const 0))))
    (if (i32.eq (local.get $k) (i32.const 8)) (then (return (call $halfSpan) (i32.const 0))))
    (if (global.get $rxPhase) (then
      (global.set $rxPhase (i32.const 0))
      (call $paintStore (global.get $surfaceGamma) (global.get $surfaceB) (global.get $surfaceC)
        (global.get $surfaceS) (global.get $surfaceBlur) (global.get $surfaceAmount)
        (global.get $surfaceSigma) (global.get $surfaceThreshold) (i32.const 0) (i32.const 0))
      (local.set $lines) (local.set $pitch) (local.set $stride) (local.set $from)
      (return (i32.const -1) (local.get $stride) (local.get $from) (local.get $pitch)
        (i32.shl (global.get $scanW) (i32.const 2)) (local.get $lines)
        (i32.shl (global.get $rxOW) (i32.const 2)))))
    (call $paintLoad)
    (local.set $lines) (local.set $pitch) (local.set $stride) (local.set $from)
    (if (i32.eqz (local.get $lines)) (then (return (call $rxDone) (i32.const 0))))
    (global.set $rxPhase (i32.const 1))
    (i32.const 1) (global.get $input) (local.get $from) (local.get $pitch)
    (local.get $stride) (local.get $lines) (local.get $pitch))

  ;; Host requests: -2/-1 upload, 0 done, 1 read-only, 2 write, 3 reusable
  ;; write, 4 strided copy, 5/6 marshal trim/border options, 7 check bounds.
  ;; Resume codes are private. No record resides in codec scratch across calls.
  (func (export "surfaceStart") (global.set $surfaceResume (i32.const 0)))
  (func (export "surfaceStep") (param $w i32) (param $h i32) (param $sourceW i32) (param $sourceH i32)
    (param $p i32) (param $turn i32) (param $flip i32) (param $tw i32) (param $th i32)
    (param $fit i32) (param $gx f64) (param $gy f64) (param $auto i32) (param $color i32)
    (param $gamma f64) (param $b f64) (param $c f64) (param $s f64) (param $blur i32)
    (param $amount f64) (param $sigma f64) (param $threshold f32)
    (param $left i32) (param $top i32) (param $width i32) (param $height i32) (param $rgba i32)
    (result i32 i32 i32 i32 i32 i32 i32 i32 i32 i32 i32)
    (local $op i32) (local $action i32) (local $resume i32)
    (local $ow i32) (local $oh i32) (local $x i32) (local $y i32)
    (local $pixel i32) (local $blend i32) (local $n i32) (local $bytes i32) (local $stride i32)
    (local.set $resume (global.get $surfaceResume))
    (global.set $surfaceResume (i32.const 0))
    (block $yield (loop $run
      (if (i32.eqz (local.get $resume)) (then
        (call $canvasRun (local.get $w) (local.get $h) (local.get $sourceW) (local.get $sourceH)
          (local.get $p) (local.get $turn) (local.get $flip) (local.get $tw) (local.get $th)
          (local.get $fit) (local.get $gx) (local.get $gy) (local.get $auto) (local.get $color)
          (local.get $gamma) (local.get $b) (local.get $c) (local.get $s) (local.get $blur)
          (local.get $amount) (local.get $sigma) (local.get $threshold))
        (local.set $blend) (local.set $pixel) (local.set $y) (local.set $x) (local.set $oh)
        (local.set $ow) (local.set $sourceH) (local.set $sourceW) (local.set $h) (local.set $w)
        (local.set $p) (local.set $op)
        (local.set $action (local.get $op))
        (br_if $yield (i32.le_s (local.get $op) (i32.const 0)))
        (if (i32.or (i32.eq (local.get $op) (i32.const 1)) (i32.eq (local.get $op) (i32.const 6))) (then
          (global.set $surfaceResume (local.get $op))
          (local.set $action (select (i32.const 5) (i32.const 6) (i32.eq (local.get $op) (i32.const 1))))
          (br $yield)))
        (local.set $resume (local.get $op))))
      (local.set $action (i32.const 2))
      (global.set $surfaceKernel (local.get $resume))
      (if (i32.eq (local.get $resume) (i32.const 6)) (then
        (local.set $ow (local.get $width)) (local.set $oh (local.get $height))
        (local.set $x (local.get $left)) (local.set $y (local.get $top))
        (local.set $pixel (local.get $rgba))
        (local.set $resume (i32.const 0))
        (br_if $run (i32.and (i32.eq (local.get $ow) (local.get $w)) (i32.eq (local.get $oh) (local.get $h))))
        (if (call $fileSizeOk (local.get $ow) (local.get $oh)) (then
          (if (i32.eqz (local.get $p)) (then
            (global.set $surfaceResume (i32.const 6)) (local.set $action (i32.const -1)) (br $yield)))
          (local.set $p (call $canvasPlace (local.get $p) (local.get $w) (local.get $h)
            (local.get $ow) (local.get $oh) (local.get $x) (local.get $y) (local.get $pixel) (i32.const 0)))
          (local.set $w (local.get $ow)) (local.set $h (local.get $oh))
          (local.set $sourceW (i32.const 0)) (local.set $sourceH (i32.const 0))
          (br $run)))
        (local.set $resume (i32.const 5)) (global.set $surfaceKernel (i32.const 5))))
      (if (i32.or (i32.eq (local.get $resume) (i32.const 1)) (i32.eq (local.get $resume) (i32.const 7))) (then
        ;; A zero requested width denotes a color trim. The remaining fields
        ;; are auto, tolerance, padding and the explicit color.
        (if (i32.eq (local.get $resume) (i32.const 7)) (then
          (call $trimClose (local.get $height))
          (local.set $height) (local.set $width) (local.set $top) (local.set $left)))
        (if (call $largeRaster (local.get $w) (local.get $h)) (then
          (if (i32.eqz (local.get $width)) (then
            (call $trimOpen (local.get $w) (local.get $h) (local.get $left) (local.get $rgba) (local.get $top))
            (global.set $surfaceResume (i32.const 7)) (local.set $action (i32.const 1)) (br $yield)))
          (local.set $resume (i32.const 0))
          (br_if $run (i32.and (i32.eq (local.get $w) (local.get $width)) (i32.eq (local.get $h) (local.get $height))))
          (call $cropSpan (local.get $w) (local.get $left) (local.get $top) (local.get $width))
          (local.set $bytes) (local.set $stride) (local.set $x)
          (local.set $ow (local.get $width)) (local.set $oh (local.get $height))
          (local.set $action (i32.const 4)) (br $yield)))
        (if (i32.eqz (local.get $p)) (then
          (global.set $surfaceResume (i32.const 1)) (local.set $action (i32.const -1)) (br $yield)))
        (if (i32.eqz (local.get $width)) (then
          (call $canvasInput (local.get $p) (call $rxBytes (local.get $w) (local.get $h)))
          (local.set $p (global.get $input))
          (local.get $w) (local.get $h)
          (call $trimBounds (local.get $w) (local.get $h) (local.get $left) (local.get $rgba) (local.get $top))
          (local.get $height) (call $trimPad)
          (local.set $height) (local.set $width) (local.set $top) (local.set $left)))
        (local.set $resume (i32.const 0))
        (local.set $p (call $cropInline (local.get $p) (local.get $w) (local.get $left) (local.get $top)
          (local.get $width) (local.get $height)))
        (local.set $w (local.get $width)) (local.set $h (local.get $height))
        (local.set $sourceW (i32.const 0)) (local.set $sourceH (i32.const 0))
        (br $run)))
      (if (i32.eq (local.get $resume) (i32.const 2)) (then
        (call $rotateOpen (local.get $w) (local.get $h) (local.get $turn) (local.get $flip)
          (i32.const 0) (local.get $sourceW) (local.get $sourceH))
        (local.set $sourceH) (local.set $sourceW) (local.set $oh) (local.set $ow)
        (br $yield)))
      (local.set $sourceW (i32.const 0)) (local.set $sourceH (i32.const 0))
      (if (i32.eq (local.get $resume) (i32.const 4)) (then
        (global.set $surfaceGamma (local.get $gamma)) (global.set $surfaceB (local.get $b))
        (global.set $surfaceC (local.get $c)) (global.set $surfaceS (local.get $s))
        (global.set $surfaceBlur (local.get $blur)) (global.set $surfaceAmount (local.get $amount))
        (global.set $surfaceSigma (local.get $sigma)) (global.set $surfaceThreshold (local.get $threshold))
        (local.set $ow (local.get $w)) (local.set $oh (local.get $h))
        (call $paintOpen (local.get $w) (local.get $h) (i32.const 0) (local.get $h) (i32.const 0)
          (i32.const 1024) (call $effectRadius (local.get $blur) (local.get $amount) (local.get $sigma)))
        (br $yield)))
      (if (i32.gt_u (call $rasterClass (local.get $ow) (local.get $oh)) (i32.const 1))
        (then (if (local.get $op) (then (local.set $action (i32.const 7)) (br $yield)))))
      (if (i32.eq (local.get $resume) (i32.const 5)) (then
        (call $padOpen (local.get $w) (local.get $h) (local.get $ow) (local.get $oh)
          (local.get $x) (local.get $y) (local.get $pixel) (local.get $blend))
        (br $yield)))
      (call $resizeNext (local.get $w) (local.get $h))
      (local.set $oh) (local.set $ow) (local.set $n)
      (if (i32.eq (local.get $n) (i32.const 3)) (then
        (if (call $largeRaster (local.get $ow) (local.get $oh)) (then (local.set $action (i32.const 3))))
        (br $yield)))
      (global.set $surfaceResume (i32.const 3))
      (if (i32.eq (local.get $n) (i32.const 1)) (then
        (global.set $surfaceKernel (i32.const 7)) (local.set $action (i32.const 1))))
      (if (i32.lt_s (local.get $n) (i32.const 0)) (then
        (global.set $surfaceKernel (i32.const 8))
        (call $rxOpen (local.get $w) (local.get $h) (i32.const 1))
        (call $prepare (i32.shl (local.get $w) (i32.const 3)))
        (call $halfPlan (local.get $w) (local.get $h))
        (local.set $oh) (local.set $ow)
        (global.set $rxOW (local.get $ow))))))
    (local.get $action) (local.get $p) (local.get $w) (local.get $h) (local.get $sourceW) (local.get $sourceH)
    (local.get $ow) (local.get $oh) (local.get $x) (local.get $stride) (local.get $bytes))
