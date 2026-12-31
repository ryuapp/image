  ;; The canvas and band engines share one operation mask. Band planning
  ;; never borrows scratch memory from the active decoder.
  ;; Order: trim, orient, resize, paint, background, border, overlay.
  (global $pipeTodo (mut i32) (i32.const 0))
  (global $pipeLarge (mut i32) (i32.const 0))
  (global $pipeAlpha (mut i32) (i32.const 0))
  (global $pipeColor (mut i32) (i32.const 0))

  (global $pipeW (mut i32) (i32.const 0))
  (global $pipeH (mut i32) (i32.const 0))
  (func $pipeOpen (param $w i32) (param $h i32) (param $alpha i32)
    (global.set $pipeW (local.get $w))
    (global.set $pipeH (local.get $h))
    (global.set $pipeLarge (i32.const 0))
    (global.set $pipeAlpha (local.get $alpha))
    (global.set $pipeColor (i32.const 0)))

  (func (export "pipeOverlay")
    (global.set $pipeAlpha (i32.const 1))
    (global.set $pipeColor (i32.const 1))
    (global.set $pipeTodo (i32.const 64)))

  (func $pipeStep (param $trim i32) (param $turn i32) (param $flip i32)
    (param $tw i32) (param $th i32) (param $paint i32) (param $pad i32) (param $bg i32)
    (param $border i32) (param $bands i32)
    (local $ops i32)
    (local.set $ops (local.get $trim))
    (if (i32.or (local.get $turn) (local.get $flip)) (then
      (local.set $ops (i32.or (local.get $ops) (i32.const 2)))))
    (if (i32.or (local.get $tw) (local.get $th)) (then
      (local.set $ops (i32.or (local.get $ops) (i32.const 4)))))
    (if (local.get $paint) (then (local.set $ops (i32.or (local.get $ops) (i32.const 8)))))
    ;; Streaming paint already composites an explicitly supplied background.
    (if (i32.or (local.get $pad) (i32.and (local.get $bg) (i32.eqz (local.get $bands))))
      (then (local.set $ops (i32.or (local.get $ops) (i32.const 16)))))
    (if (local.get $border) (then (local.set $ops (i32.or (local.get $ops) (i32.const 32)))))
    (if (i32.and (local.get $ops) (i32.const 56)) (then (global.set $pipeColor (i32.const 1))))
    (global.set $pipeTodo (local.get $ops)))

  (func $pipeNext (param $w i32) (param $h i32) (result i32)
    (local $op i32)
    (if (i32.eqz (global.get $pipeTodo)) (then (return (i32.const 0))))
    (local.set $op (i32.add (i32.ctz (global.get $pipeTodo)) (i32.const 1)))
    (global.set $pipeTodo (i32.and (global.get $pipeTodo) (i32.sub (global.get $pipeTodo) (i32.const 1))))
    (if (i32.eq (local.get $op) (i32.const 1)) (then
      (global.set $pipeLarge (i32.or (global.get $pipeLarge) (call $largeRaster (local.get $w) (local.get $h))))))
    (local.get $op))

  ;; Shared fit identifiers: scale-down, scale-up, contain, cover, crop,
  ;; aspect-crop, squeeze, pad.
  (func $pipeFit (param $w i32) (param $h i32) (param $tw i32) (param $th i32)
    (param $fit i32) (param $gx f64) (param $gy f64) (result i32 i32 i32 i32 i32 i32)
    (local $mode i32)
    (local.set $mode (i32.and (i32.const 15)
      (i32.shr_u (i32.const 0x04310021) (i32.shl (local.get $fit) (i32.const 2)))))
    (call $fitPlan (local.get $w) (local.get $h) (local.get $tw) (local.get $th)
      (i32.lt_u (i32.sub (local.get $fit) (i32.const 3)) (i32.const 3))
      (local.get $mode) (local.get $gx) (local.get $gy)))

  (func $pipeResize (param $w i32) (param $h i32)
    (param $tw i32) (param $th i32) (param $fit i32) (param $gx f64) (param $gy f64)
    (result i32 i32 i32 i32 i32 i32 i32)
    (local $sw i32) (local $sh i32) (local $ow i32) (local $oh i32)
    (local $x i32) (local $y i32) (local $same i32)
    (call $pipeFit (local.get $w) (local.get $h) (local.get $tw) (local.get $th)
      (local.get $fit) (local.get $gx) (local.get $gy))
    (local.set $y) (local.set $x) (local.set $oh) (local.set $ow) (local.set $sh) (local.set $sw)
    (local.set $same (i32.and (i32.eq (local.get $sw) (local.get $w)) (i32.eq (local.get $sh) (local.get $h))))
    (global.set $pipeLarge (i32.or (global.get $pipeLarge) (call $largeRaster (local.get $ow) (local.get $oh))))
    (local.get $sw) (local.get $sh) (local.get $ow) (local.get $oh)
    (call $cropOffsets (local.get $w) (local.get $h) (local.get $sw) (local.get $sh)
      (local.get $ow) (local.get $oh) (local.get $x) (local.get $y) (i32.const 0)
      (i32.and (local.get $same) (i32.eq (local.get $fit) (i32.const 5))))
    (i32.eqz (i32.and (local.get $same) (i32.and (i32.eq (local.get $ow) (local.get $w))
      (i32.eq (local.get $oh) (local.get $h))))))

  (func $pipeRect (param $w i32) (param $h i32) (param $pixel i32) (param $margin i32)
    (global.set $pipeW (local.get $w))
    (global.set $pipeH (local.get $h))
    (if (i32.eqz (local.get $margin)) (then return))
    (global.set $pipeLarge (i32.or (global.get $pipeLarge) (call $largeRaster (local.get $w) (local.get $h))))
    (if (i32.lt_u (local.get $pixel) (i32.const 0xff000000)) (then (global.set $pipeAlpha (i32.const 1)))))

  ;; 0 resident, 1 JPEG/PNG stream, 2 WebP partitions, 3 AVIF grid.
  (func $pipeEnd (param $kind i32) (result i32 i32 i32 i32 i32)
    (local $writer i32)
    (if (i64.gt_u (i64.mul (i64.extend_i32_u (global.get $pipeW)) (i64.extend_i32_u (global.get $pipeH))) (i64.const 100000000))
      (then (local.set $writer (i32.const -1)))
      (else
        (if (i32.or (global.get $pipeLarge)
          (call $needsBands (global.get $pipeW) (global.get $pipeH) (i32.eq (local.get $kind) (i32.const 4))))
          (then (local.set $writer (i32.add (i32.const 1) (call $stripMode (local.get $kind))))))))
    (local.get $writer) (global.get $pipeW) (global.get $pipeH) (global.get $pipeAlpha) (global.get $pipeColor))

  ;; Output ids: raw canvas, JPEG, PNG, WebP, AVIF, GIF, JPEG XL. Source/overlay
  ;; handles stay in JS, so return the index to resume after async reads.
  (global $routeCount (mut i32) (i32.const 0))
  (global $routeFrame (mut i32) (i32.const 0))
  (global $routeIndex (export "routeIndex") (mut i32) (i32.const 0))
  (global $routeFormat (mut i32) (i32.const 0))
  (global $routeBuffered (mut i32) (i32.const 0))
  (func $routeOpen (export "routeOpen") (param $format i32) (param $count i32) (param $q f64)
    (param $overlay i32) (result i32 i32)
    (global.set $routeFrame (i32.const 0))
    (global.set $routeFormat (local.get $format))
    (global.set $routeCount (local.get $count))
    (global.set $routeIndex (i32.const 0))
    (global.set $routeBuffered (i32.or (i32.eqz (local.get $format)) (i32.eq (local.get $format) (i32.const 5))))
    (global.get $routeBuffered)
    (i32.and (i32.eq (local.get $format) (i32.const 3))
      (i32.and (f64.lt (local.get $q) (f64.const 100)) (i32.eqz (local.get $overlay)))))

  (func $routeReset (export "routeReset")
    (global.set $routeFrame (i32.const 1))
    (global.set $routeIndex (i32.const 0)))

  ;; Only a pending command has a valid record to read. Terminal states
  ;; finish the grid, frame, retained overlay, or final surface.
  (func $routePending (param $grid i32) (result i32)
    (if (local.get $grid) (then (return (i32.const -5))))
    (if (i32.lt_u (global.get $routeIndex) (global.get $routeCount))
      (then (return (i32.const 0))))
    (if (global.get $routeFrame) (then (return (i32.const -6))))
    ;; Retain an overlay or hand the final surface to the shared sink.
    (select (i32.const -3) (i32.const -1) (global.get $routeFormat)))

  (func $routeAdvance (param $overlay i32) (param $loaded i32) (result i32)
    (if (i32.and (local.get $overlay) (i32.eqz (local.get $loaded))) (then unreachable))
    (global.set $routeIndex (i32.add (global.get $routeIndex) (i32.const 1)))
    (select (i32.const 3) (i32.const 1) (local.get $overlay)))

  (func $routeNext (export "routeNext") (param $overlay i32)
    (param $loaded i32) (param $grid i32) (result i32)
    (local $action i32)
    (if (local.tee $action (call $routePending (local.get $grid))) (then (return (local.get $action))))
    (call $routeAdvance (local.get $overlay) (local.get $loaded)))

  ;; Materialized canvases are held outside linear memory. Return the byte
  ;; interval to transfer, plus absolute row coordinates for each kernel.
  (global $scanW (mut i32) (i32.const 0))
  (global $scanH (mut i32) (i32.const 0))
  (global $scanRows (mut i32) (i32.const 0))
  (global $scanY (mut i32) (i32.const 0))
  (global $scanN (mut i32) (i32.const 0))
  (func $scanOpen (export "scanOpen") (param $w i32) (param $h i32) (param $rows i32)
    (global.set $scanW (local.get $w))
    (global.set $scanH (local.get $h))
    (global.set $scanRows (local.get $rows))
    (global.set $scanY (i32.const 0)))

  (func $scanNext (result i32 i32 i32 i32)
    (local $stride i32)
    (local.set $stride (i32.shl (global.get $scanW) (i32.const 2)))
    (global.set $scanN (call $minU (global.get $scanRows) (i32.sub (global.get $scanH) (global.get $scanY))))
    (global.get $scanY) (global.get $scanN)
    (i32.mul (global.get $scanY) (local.get $stride))
    (global.set $scanY (i32.add (global.get $scanY) (global.get $scanN)))
    (i32.mul (global.get $scanY) (local.get $stride)))

  (func $scanResize (param $w i32) (param $h i32) (param $sh i32) (param $oy i32)
    (result i32 i32 i32 i32 i32 i32)
    (local $y i32) (local $n i32) (local $to i32) (local $end i32)
    (local $start i32) (local $last i32) (local $offset i32)
    (call $scanNext)
    (local.set $end) (local.set $to) (local.set $n) (local.set $y)
    (if (i32.eqz (local.get $n)) (then
      (return (i32.const 0) (i32.const 0) (i32.const 0) (i32.const 0) (i32.const 0) (i32.const 0))))
    (local.set $offset (i32.add (local.get $oy) (i32.shl (local.get $y) (i32.const 1))))
    (call $stripWindow (local.get $h) (local.get $sh) (local.get $offset) (local.get $n))
    (local.set $last) (local.set $start)
    (local.get $start) (local.get $offset)
    (i32.shl (i32.mul (local.get $start) (local.get $w)) (i32.const 2))
    (i32.shl (i32.mul (local.get $last) (local.get $w)) (i32.const 2))
    (local.get $to) (i32.sub (local.get $end) (local.get $to)))

  ;; Complete fit planning before the host transfers the source pixels.
  ;; Actions: unchanged, inline, strips, sampled smart crop, two-pass squeeze.
  (func $canvasResize (param $w i32) (param $h i32) (param $sourceW i32) (param $sourceH i32)
    (param $tw i32) (param $th i32) (param $fit i32) (param $gx f64) (param $gy f64)
    (param $auto i32) (result i32 i32 i32 i32 i32 i32 i32 i32 i32 i32 i32 i32)
    (local $sw i32) (local $sh i32) (local $ow i32) (local $oh i32) (local $ox i32) (local $oy i32)
    (local $large i32) (local $useLanczos i32) (local $mw i32) (local $mh i32) (local $same i32)
    (local $smart i32) (local $action i32)
    (call $pipeFit (local.get $sourceW) (local.get $sourceH) (local.get $tw) (local.get $th)
      (local.get $fit) (local.get $gx) (local.get $gy))
    (local.set $oy) (local.set $ox) (local.set $oh) (local.set $ow) (local.set $sh) (local.set $sw)
    (local.set $same (i32.and (i32.eq (local.get $w) (local.get $sw)) (i32.eq (local.get $h) (local.get $sh))))
    (local.set $smart (i32.and (local.get $auto) (i32.lt_u (i32.sub (local.get $fit) (i32.const 3)) (i32.const 3))))
    (if (i32.eqz (i32.and (local.get $same) (i32.and (i32.eq (local.get $ow) (local.get $w))
          (i32.eq (local.get $oh) (local.get $h))))) (then
      (call $resizePlan (local.get $w) (local.get $h) (local.get $sw) (local.get $sh)
        (local.get $ow) (local.get $oh) (i32.eq (local.get $fit) (i32.const 6)))
      (local.set $mh) (local.set $mw) (local.set $useLanczos) (local.set $large)
      (local.set $action (select
        (select (i32.const 4) (i32.add (i32.const 2) (local.get $smart)) (local.get $mw))
        (i32.const 1) (local.get $large)))))
    (local.get $action) (local.get $sw) (local.get $sh) (local.get $ow) (local.get $oh)
    (local.get $ox) (local.get $oy) (local.get $useLanczos) (local.get $mw) (local.get $mh)
    (local.get $smart) (i32.and (local.get $same) (i32.eq (local.get $fit) (i32.const 5))))

  ;; The input stream owns the row number. A negative offset skips the row.
  (func $windowOffset (param $row i32) (param $top i32) (param $height i32) (param $left i32)
    (result i32)
    (select (i32.shl (local.get $left) (i32.const 2)) (i32.const -1)
      (i32.lt_u (i32.sub (local.get $row) (local.get $top)) (local.get $height))))

  (func $marginRows (param $row i32) (param $h i32) (param $top i32) (param $height i32)
    (result i32 i32)
    (select (i32.const 0) (local.get $top) (local.get $row))
    (select (i32.sub (i32.sub (local.get $height) (local.get $top)) (local.get $h)) (i32.const 0)
      (i32.eq (i32.add (local.get $row) (i32.const 1)) (local.get $h))))

  ;; Options arrive as scalars. Keep paint activation, footprint and
  ;; padding semantics identical for resident and streaming transforms.
  (func (export "transformSetup") (param $bands i32) (param $trim i32) (param $turn i32)
    (param $flip i32) (param $tw i32) (param $th i32) (param $fit i32) (param $bg i32)
    (param $pixel i32) (param $border i32) (param $explicit i32)
    (param $gamma f64) (param $b f64) (param $c f64) (param $s f64)
    (param $blur i32) (param $amount f64) (param $sigma f64)
    (result i32 i32)
    (call $pipeStep (local.get $trim) (local.get $turn) (local.get $flip)
      (local.get $tw) (local.get $th)
      (select (local.get $explicit)
        (call $paintActive (local.get $gamma) (local.get $b) (local.get $c)
          (local.get $s) (local.get $blur) (local.get $amount)) (local.get $bands))
      (i32.eq (local.get $fit) (i32.const 7)) (local.get $bg) (local.get $border) (local.get $bands))
    (call $effectRadius (local.get $blur) (local.get $amount) (local.get $sigma))
    (call $padPixel (local.get $pixel)) drop)
