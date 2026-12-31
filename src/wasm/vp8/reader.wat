  ;; One transfer protocol for ALPH, VP8L and VP8 payloads. Keep the
  ;; container cursor independent while a plane waits on stream backpressure.
  (global $wpPhase (mut i32) (i32.const 0))
  (global $wpSize (mut i32) (i32.const 0))
  (global $wpW (mut i32) (i32.const 0))
  (global $wpH (mut i32) (i32.const 0))
  (global $wpSink (mut i32) (i32.const 0))
  (global $wpGrid (mut i32) (i32.const 0))
  (global $wpMask (mut i32) (i32.const 0))
  (global $wpAlpha (mut i32) (i32.const 0))
  (global $wpRow (mut i32) (i32.const 0))
  (global $wpY (mut i32) (i32.const 0))
  (global $wpPrefix (mut i32) (i32.const 0))

  (func (export "planeOpen") (param $id i32) (param $size i32) (param $w i32) (param $h i32)
    (param $sink i32) (param $grid i32) (param $mask i32)
    (global.set $wpPhase (local.get $id))
    (global.set $wpSize (local.get $size))
    (global.set $wpW (local.get $w)) (global.set $wpH (local.get $h))
    (global.set $wpSink (local.get $sink)) (global.set $wpGrid (local.get $grid))
    (global.set $wpMask (local.get $mask))
    (global.set $wpAlpha (i32.eq (local.get $id) (i32.const 4)))
    (global.set $wpY (i32.const 0)))

  ;; A short transform table is the sole recoverable decoder trap. Never
  ;; retry a failed pixel read, source failure or scratch allocation.
  (func (export "planeRetry") (result i32 i32)
    (if (i32.ne (global.get $wpPhase) (i32.const 11)) (then (return (i32.const 0) (i32.const 0))))
    (global.set $wpPhase (i32.const 10))
    (call $lzRetry) (global.get $lzInput))

  ;; -1 read, -2 drain, -3 limit, 0 end, 1..5 vpTransfer,
  ;; 6 allocate host storage, 7 bind a row sink.
  (func (export "planeNext") (result i32 i32 i32 i32)
    (local $phase i32) (local $n i32) (local $p i32) (local $dest i32)
    (local $off i32) (local $y i32) (local $w i32) (local $h i32)
    (local.set $w (global.get $wpW)) (local.set $h (global.get $wpH))
    (loop $next
      (local.set $phase (global.get $wpPhase))
      (if (i32.eqz (local.get $phase)) (then (return (call $vpTransfer))))
      (if (i32.eq (local.get $phase) (i32.const 6)) (then
        (global.set $wpPrefix (call $webPrefixLength (global.get $input) (global.get $wpSize)))
        (call $prepare (global.get $wpPrefix))
        (global.set $wpPhase (i32.const 7))
        (return (i32.const -1) (i32.add (global.get $input) (i32.const 10)) (i32.const 0)
          (i32.sub (global.get $wpPrefix) (i32.const 10)))))
      (if (i32.eq (local.get $phase) (i32.const 7)) (then
        (call $vpOpen (global.get $wpSize) (local.get $w) (local.get $h)
          (global.get $wpSink) (global.get $wpGrid) (global.get $wpMask))
        (local.set $dest) (local.set $p) (local.set $n)
        (global.set $wpSize (i32.sub (local.get $n) (global.get $wpPrefix)))
        (global.set $wpPhase (i32.const 8))
        (if (global.get $wpSink) (then (return (i32.const 7) (local.get $p) (i32.const 0) (i32.const 0))))
        (if (local.get $dest) (then (return (i32.const 6) (i32.const 0) (i32.const 0) (local.get $dest))))
        (br $next)))
      (if (i32.eq (local.get $phase) (i32.const 8)) (then
        (global.set $wpPhase (i32.const 0))
        (return (i32.const -1) (i32.add (global.get $input) (global.get $wpPrefix))
          (i32.const 0) (global.get $wpSize))))
      (if (i32.eq (local.get $phase) (i32.const 4)) (then
        (global.set $wpPhase (i32.const 9))
        (return (i32.const -1) (global.get $input) (i32.const 0) (i32.const 1))))
      (if (i32.eq (local.get $phase) (i32.const 9)) (then
        (call $alphaOpen (global.get $input) (global.get $wpSize) (local.get $w) (local.get $h) (global.get $wpSink))
        (local.set $p) (local.set $n) drop
        (if (i32.eqz (local.get $n)) (then (return (i32.const -3) (i32.const 0) (i32.const 0) (i32.const 0))))
        (global.set $wpSize (i32.sub (global.get $wpSize) (i32.const 1)))
        (global.set $wpPhase (select (i32.const 5) (i32.const 13) (local.get $p)))
        (return (i32.const 6) (i32.const 0) (i32.const 0) (local.get $n))))
      (if (i32.eq (local.get $phase) (i32.const 5)) (then
        (global.set $wpPhase (i32.const 10))
        (local.set $n (call $lzOpen (global.get $wpSize) (local.get $w)))
        (return (i32.const -1) (global.get $lzInput) (i32.const 0) (local.get $n))))
      (if (i32.eq (local.get $phase) (i32.const 10)) (then
        (global.set $wpPhase (i32.const 11))
        (global.set $wpRow (call $lzBegin (local.get $w) (local.get $h)))
        (global.set $wpPhase (i32.const 12))
        (if (global.get $wpAlpha) (then (call $alphaBind) (br $next)))
        (if (global.get $wpSink) (then
          (return (i32.const 7) (call $halfScratch (local.get $w)) (i32.const 0) (i32.const 0))))
        (return (i32.const 6) (i32.const 0) (i32.const 0) (call $rxBytes (local.get $w) (local.get $h)))))
      (local.set $y (global.get $wpY))
      (if (i32.ge_u (local.get $y) (local.get $h)) (then
        (if (i32.and (i32.eq (local.get $phase) (i32.const 12)) (i32.ne (global.get $lzRemaining) (i32.const 0))) (then
          (global.set $wpPhase (i32.const 15))
          (return (i32.const -2) (i32.const 0) (i32.const 0) (global.get $lzRemaining))))
        (return (i32.const 0) (i32.const 0) (i32.const 0) (i32.const 0))))
      (if (i32.eq (local.get $phase) (i32.const 13)) (then
        (global.set $wpPhase (i32.const 14))
        (return (i32.const -1) (global.get $input) (i32.const 0) (local.get $w))))
      (if (i32.eq (local.get $phase) (i32.const 14))
        (then (global.set $wpPhase (i32.const 13)) (local.set $p (global.get $input)))
        (else
          (local.set $n (call $lzPull))
          (if (local.get $n) (then (return (i32.const -1) (global.get $lzInput) (i32.const 0) (local.get $n))))
          (local.set $p (global.get $wpRow))))
      (global.set $wpY (i32.add (local.get $y) (i32.const 1)))
      (if (global.get $wpAlpha) (then
        (call $alphaRead (local.get $p) (local.get $y)) (local.set $off) (local.set $p)
        (br_if $next (i32.eqz (local.get $p)))
        (return (i32.const 1) (local.get $p) (local.get $off) (global.get $waStride))))
      (local.set $n (i32.shl (local.get $w) (i32.const 2)))
      (return (select (i32.const 2) (i32.const 1) (global.get $wpSink)) (local.get $p)
        (select (local.get $y) (i32.mul (local.get $y) (local.get $n)) (global.get $wpSink)) (local.get $n)))
    unreachable)
