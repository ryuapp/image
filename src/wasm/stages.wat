  ;; A handle is a one-based slot, never a pointer into the pixel pool.
  ;; Keep the count separate from the link while reversing the plan.
  (global $stCount (mut i32) (i32.const 0))
  (global $stTop (mut i32) (i32.const 0))
  (global $stAwait (mut i32) (i32.const 0))
  (func $stPush (param $slot i32) (param $pixel i32) (param $op i32)
    (param $w i32) (param $h i32) (param $ow i32) (param $oh i32)
    (param $sw i32) (param $sh i32) (param $x i32) (param $y i32)
    (param $turn i32) (param $flip i32) (param $radius i32)
    (local $p i32)
    (global.set $stCount (i32.add (global.get $stCount) (i32.const 1)))
    (local.set $p (call $stageReserve (global.get $stCount)))
    ;; Reset the publication word when reusing a slot in a new plan.
    (call $pipeline.stageRows.i64.store.56 (local.get $p) (i64.extend_i32_u (global.get $stTop)))
    (global.set $stTop (global.get $stCount))
    (call $pipeline.stageRows.i32.store (local.get $p) (local.get $slot))
    (call $pipeline.stageRows.i32.store.4 (local.get $p) (local.get $pixel))
    (call $pipeline.stageRows.i32.store.8 (local.get $p) (local.get $op))
    (call $pipeline.stageRows.i32.store.12 (local.get $p) (local.get $w))
    (call $pipeline.stageRows.i32.store.16 (local.get $p) (local.get $h))
    (call $pipeline.stageRows.i32.store.20 (local.get $p) (local.get $ow))
    (call $pipeline.stageRows.i32.store.24 (local.get $p) (local.get $oh))
    (call $pipeline.stageRows.i32.store.28 (local.get $p) (local.get $sw))
    (call $pipeline.stageRows.i32.store.32 (local.get $p) (local.get $sh))
    (call $pipeline.stageRows.i32.store.36 (local.get $p) (local.get $x))
    (call $pipeline.stageRows.i32.store.40 (local.get $p) (local.get $y))
    (call $pipeline.stageRows.i32.store.44 (local.get $p) (local.get $turn))
    (call $pipeline.stageRows.i32.store.48 (local.get $p) (local.get $flip))
    (call $pipeline.stageRows.i32.store.52 (local.get $p) (local.get $radius)))

  (func (export "stageBegin") (param $w i32) (param $h i32) (param $alpha i32)
    (param $pw i32) (param $ph i32) (param $preview i32)
    (global.set $stCount (i32.const 0))
    (global.set $stTop (i32.const 0))
    (global.set $stAwait (i32.const 0))
    (call $pipeOpen (local.get $w) (local.get $h) (local.get $alpha))
    ;; A colour transform is bound later, once the writer and profile
    ;; are known. Previews always require the initial resize.
    (if (local.get $preview) (then
      (call $stPush (i32.const -1) (i32.const 0) (i32.const 3)
        (local.get $w) (local.get $h) (local.get $pw) (local.get $ph)
        (local.get $pw) (local.get $ph) (i32.const 0) (i32.const 0)
        (i32.const 0) (i32.const 0) (i32.const 0)))))

  ;; Run a complete transform, yielding only to marshal a trim or border
  ;; option whose dimensions depend on a preceding stage.
  (func (export "stagePlan") (param $slot i32) (param $turn i32) (param $flip i32)
    (param $tw i32) (param $th i32) (param $fit i32) (param $gx f64) (param $gy f64)
    (param $r i32) (param $pixel i32)
    (param $left i32) (param $top i32) (param $width i32) (param $height i32) (param $rgba i32)
    (result i32 i32 i32)
    (local $op i32) (local $w i32) (local $h i32) (local $ow i32) (local $oh i32)
    (local $sw i32) (local $sh i32) (local $x i32) (local $y i32) (local $color i32)
    (local $mw i32) (local $mh i32)
    (if (global.get $stAwait) (then
      (local.set $op (global.get $stAwait))
      (global.set $stAwait (i32.const 0))
      (call $stPush (local.get $slot) (local.get $rgba) (local.get $op)
        (global.get $pipeW) (global.get $pipeH) (local.get $width) (local.get $height)
        (i32.const 0) (i32.const 0) (local.get $left) (local.get $top)
        (local.get $turn) (local.get $flip) (local.get $r))
      (call $pipeRect (local.get $width) (local.get $height) (local.get $rgba)
        (i32.eq (local.get $op) (i32.const 6)))))
    (loop $next
      (call $bandNext (local.get $turn) (local.get $tw) (local.get $th)
        (local.get $fit) (local.get $gx) (local.get $gy))
      (local.set $y) (local.set $x) (local.set $sh) (local.set $sw)
      (local.set $oh) (local.set $ow) (local.set $h) (local.set $w) (local.set $op)
      (if (i32.le_s (local.get $op) (i32.const 0)) (then
        (return (local.get $op) (i32.const 0) (i32.const 0))))
      (if (i32.or (i32.eq (local.get $op) (i32.const 1)) (i32.eq (local.get $op) (i32.const 6))) (then
        (global.set $stAwait (local.get $op))
        (return (local.get $op) (local.get $w) (local.get $h))))
      (local.set $color (i32.const 0))
      (if (i32.eq (local.get $op) (i32.const 5)) (then
        (local.set $color (local.get $pixel))
        (call $pipeRect (local.get $ow) (local.get $oh) (local.get $color) (i32.const 1))))
      ;; Squeeze with opposite scale directions rounds after area reduction,
      ;; before interpolating the expanding axis. Keep that boundary in rows.
      (if (i32.and (i32.eq (local.get $op) (i32.const 3)) (i32.eq (local.get $fit) (i32.const 6))) (then
        (call $resizePlan (local.get $w) (local.get $h) (local.get $sw) (local.get $sh)
          (local.get $ow) (local.get $oh) (i32.const 1))
        (local.set $mh) (local.set $mw) drop drop
        (if (local.get $mw) (then
          (call $stPush (local.get $slot) (i32.const 0) (i32.const 10)
            (local.get $w) (local.get $h) (local.get $mw) (local.get $mh)
            (local.get $mw) (local.get $mh) (i32.const 0) (i32.const 0)
            (i32.const 0) (i32.const 0) (i32.const 0))
          (local.set $w (local.get $mw)) (local.set $h (local.get $mh))))))
      (call $stPush (local.get $slot) (local.get $color) (local.get $op)
        (local.get $w) (local.get $h) (local.get $ow) (local.get $oh)
        (local.get $sw) (local.get $sh) (local.get $x) (local.get $y)
        (local.get $turn) (local.get $flip) (local.get $r))
      (br $next))
    unreachable)

  (func (export "stageFinish") (param $format i32) (result i32 i32 i32 i32 i32)
    (call $pipeEnd (local.get $format)))
