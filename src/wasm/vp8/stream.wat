  ;; A carry from the following partition batch can change the last
  ;; non-FF byte and the entire FF suffix. Keep a byte and a count.
  (global $vpHeld (mut i32) (i32.const -1))
  (global $vpTrail (mut i32) (i32.const 0))
  (global $vpRest (mut i32) (i32.const 0))
  (global $vpPad (mut i32) (i32.const 0))
  (global $vpPendingRun (mut i32) (i32.const 0))
  (global $vpFill (mut i32) (i32.const 0))
  (global $vpReady (mut i32) (i32.const 0))
  (global $vpChunk (export "vpChunk") (mut i32) (i32.const 0))

  (func $vpStreamRewind (export "vpRewind") (param $pad i32)
    (global.set $vpHeld (i32.const -1))
    (global.set $vpTrail (i32.const 0))
    (global.set $vpRest (global.get $vpSize))
    (global.set $vpPad (local.get $pad))
    (global.set $vpPendingRun (i32.const 0))
    (global.set $vpReady (i32.const 0))
    (call $vpRewind))

  (func $vpNext (export "vpNext") (result i32)
    (local $n i32) (local $end i32) (local $carry i32) (local $start i32) (local $guard i32)
    ;; One carry byte, a 64 KiB batch with space for its flush, and
    ;; an independent 8 KiB run buffer while the batch is pending.
    (local.set $guard (i32.sub (global.get $vpBuffer) (i32.const 1)))
    (call $webpSpan (local.get $guard) (i32.const 81937))
    (if (global.get $vpPendingRun) (then
      (local.set $n (global.get $vpPendingRun))
      (if (i32.gt_u (local.get $n) (i32.const 8192)) (then (local.set $n (i32.const 8192))))
      (global.set $vpPendingRun (i32.sub (global.get $vpPendingRun) (local.get $n)))
      (local.set $start (i32.add (local.get $guard) (i32.const 73745)))
      (global.set $vpChunk (local.get $start))
      (memory.fill (local.get $start) (global.get $vpFill) (local.get $n))
      (return (local.get $n))))
    (if (global.get $vpReady) (then
      (local.set $n (global.get $vpReady))
      (global.set $vpReady (i32.const 0))
      (global.set $vpChunk (global.get $vpBuffer))
      (return (local.get $n))))
    (local.set $n (call $vpBatch (local.get $guard)))
    (if (i32.lt_s (local.get $n) (i32.const 0)) (then (return (local.get $n))))
    (if (i32.ge_u (local.get $n) (i32.const 73744)) (then unreachable))
    (global.set $vpRest (i32.sub (global.get $vpRest) (local.get $n)))
    (local.set $carry (i32.load8_u (local.get $guard)))
    (local.set $end (local.get $n))
    (if (global.get $vpRest) (then
      (loop $trim
        (if (i32.and (i32.ne (local.get $end) (i32.const 0))
          (i32.eq (i32.load8_u (i32.add (local.get $guard) (local.get $end))) (i32.const 255)))
          (then (local.set $end (i32.sub (local.get $end) (i32.const 1))) (br $trim))))))
    (if (i32.eqz (i32.or (local.get $end) (local.get $carry))) (then
      (global.set $vpTrail (i32.add (global.get $vpTrail) (local.get $n)))
      (return (i32.const 0))))
    (local.set $start (i32.const 1))
    (if (i32.ge_s (global.get $vpHeld) (i32.const 0)) (then
      (i32.store8 (local.get $guard) (i32.add (global.get $vpHeld) (local.get $carry)))
      (global.set $vpPendingRun (global.get $vpTrail))
      (global.set $vpFill (select (i32.const 0) (i32.const 255) (local.get $carry)))
      (local.set $start (i32.ne (global.get $vpPendingRun) (i32.const 0)))))
    (global.set $vpChunk (i32.add (local.get $guard) (local.get $start)))
    (if (global.get $vpRest)
      (then
        (global.set $vpHeld (select (i32.load8_u (i32.add (local.get $guard) (local.get $end))) (i32.const -1) (local.get $end)))
        (global.set $vpTrail (i32.sub (local.get $n) (local.get $end)))
        (local.set $n (select (i32.sub (local.get $end) (local.get $start)) (i32.const 0)
          (i32.gt_u (local.get $end) (local.get $start)))))
      (else
        (i32.store8 offset=1 (i32.add (local.get $guard) (local.get $n)) (i32.const 0))
        (local.set $n (i32.add (i32.add (local.get $n) (global.get $vpPad)) (i32.eqz (local.get $start))))))
    (if (global.get $vpPendingRun) (then
      (global.set $vpReady (local.get $n))
      (global.set $vpChunk (local.get $guard))
      (return (i32.const 1))))
    (local.get $n))

  ;; The longest prefix includes VP8X, the ALPH header and its control byte.

  (func $webPrefix (param $w i32) (param $h i32) (param $body i32)
    (param $alpha i32) (param $raw i32) (param $loss i32) (result i32)
    (local $length i32)
    (local.set $length (i32.and (i32.add (local.get $body) (i32.const 21)) (i32.const -2)))
    (i32.store (global.get $webHeader) (i32.const 0x46464952))
    (i32.store (i32.add (global.get $webHeader) (i32.const 8)) (i32.const 0x50424557))
    (if (local.get $alpha) (then
      (local.set $length (i32.add (local.get $length) (i32.and (i32.add (local.get $alpha) (i32.const 28)) (i32.const -2))))
      (i32.store (i32.add (global.get $webHeader) (i32.const 12)) (i32.const 0x58385056))
      (i32.store (i32.add (global.get $webHeader) (i32.const 16)) (i32.const 10))
      (i32.store (i32.add (global.get $webHeader) (i32.const 20)) (i32.const 16))
      (i32.store (i32.add (global.get $webHeader) (i32.const 24)) (i32.sub (local.get $w) (i32.const 1)))
      (i32.store (i32.add (global.get $webHeader) (i32.const 27)) (i32.sub (local.get $h) (i32.const 1)))
      (i32.store (i32.add (global.get $webHeader) (i32.const 30)) (i32.const 0x48504c41))
      (i32.store (i32.add (global.get $webHeader) (i32.const 34)) (i32.add (local.get $alpha) (i32.const 1)))
      (i32.store8 (i32.add (global.get $webHeader) (i32.const 38)) (i32.eqz (local.get $raw)))))
    (i32.store (i32.add (global.get $webHeader) (i32.const 4)) (i32.sub (local.get $length) (i32.const 8)))
    (if (i32.eqz (local.get $loss)) (then
      (i32.store (i32.add (global.get $webHeader) (i32.const 12)) (i32.const 0x4c385056))
      (i32.store (i32.add (global.get $webHeader) (i32.const 16)) (local.get $body))
      (i32.store8 (i32.add (global.get $webHeader) (i32.const 20)) (i32.const 47))
      (i32.store (i32.add (global.get $webHeader) (i32.const 21)) (i32.or (i32.const 0x10000000)
        (i32.or (i32.shl (i32.sub (local.get $h) (i32.const 1)) (i32.const 14)) (i32.sub (local.get $w) (i32.const 1)))))))
    (local.get $length))

  (func $vpAlphaBytes (param $offset i32) (param $n i32)
    (local $p i32) (local $dst i32) (local $i i32)
    (if (i32.gt_u (local.get $n) (i32.const 65536)) (then unreachable))
    (local.set $p (call $addr (global.get $input) (local.get $offset)))
    (local.set $dst (global.get $vpBuffer))
    (call $webpSpan (local.get $p) (i32.shl (local.get $n) (i32.const 2)))
    (call $webpSpan (local.get $dst) (local.get $n))
    (block $done (loop $pixels
      (br_if $done (i32.ge_u (local.get $i) (local.get $n)))
      (i32.store8 (i32.add (local.get $dst) (local.get $i))
        (i32.load8_u offset=3 (call $addr (local.get $p) (local.get $i))))
      (local.set $i (i32.add (local.get $i) (i32.const 1)))
      (br $pixels))))

  ;; Carry into previously emitted bands in bounded pieces. At this point
  ;; the container header has not been written, so its scratch is free.
  (func $vpCarry (export "vpCarry") (param $n i32) (result i32) (local $v i32)
    (loop $carry
      (local.set $n (i32.sub (local.get $n) (i32.const 1)))
      (local.set $v (i32.add (call $webp.webHeader.i32.load8_u (local.get $n)) (i32.const 1)))
      (call $webp.webHeader.i32.store8 (local.get $n) (local.get $v))
      (if (i32.lt_u (local.get $v) (i32.const 256)) (then (return (i32.const 0))))
      (br_if $carry (local.get $n)))
    (i32.const 1))

  ;; Both streamed and in-memory encoders use identical RIFF padding.
  (func $webLayout (param $w i32) (param $h i32) (param $size i32)
    (param $alpha i32) (param $raw i32) (param $loss i32)
    (result i32 i32 i32 i32)
    (local $length i32)
    (if (i32.eqz (local.get $loss)) (then (local.set $size (i32.add (local.get $size) (i32.const 5)))))
    (local.set $length (call $webPrefix (local.get $w) (local.get $h) (local.get $size)
      (local.get $alpha) (local.get $raw) (local.get $loss)))
    (i32.sub (local.get $length) (select (i32.const 30) (i32.const 12) (local.get $alpha)))
    (select (i32.const 39) (select (i32.const 12) (i32.const 25) (local.get $loss)) (local.get $alpha))
    (i32.and (local.get $size) (i32.const 1)) (i32.eqz (i32.and (local.get $alpha) (i32.const 1))))

  (func $webBands (param $w i32) (param $h i32) (param $q f64)
    (param $size i32) (param $alpha i32) (param $loss i32)
    (result i32 i32 i32 i32 i32) (local $first i32)
    (if (local.get $loss) (then
      (local.set $first (call $vpBandHeader (local.get $w) (local.get $h) (call $vpQuality (local.get $q)) (local.get $size)))
      (if (i32.lt_s (local.get $first) (i32.const 0))
        (then (return (i32.const -1) (i32.const 0) (i32.const 0) (i32.const 0) (i32.const 0))))
      (local.set $size (i32.add (local.get $size) (i32.add (local.get $first) (i32.const 10))))))
    (local.get $first)
    (call $webLayout (local.get $w) (local.get $h) (local.get $size) (local.get $alpha) (i32.const 0) (local.get $loss)))

  ;; Propagate overflow backwards through immutable-length host partitions.
  (global $carryIndex (export "carryIndex") (mut i32) (i32.const -1))
  (global $carryEnd (mut i32) (i32.const 0))
  (global $carryN (mut i32) (i32.const 0))
  (func (export "carryOpen") (param $count i32)
    (global.set $carryIndex (i32.sub (local.get $count) (i32.const 1)))
    (global.set $carryEnd (i32.const 0)))
  (func (export "carrySpan") (param $size i32) (result i32 i32 i32)
    (if (i32.eqz (global.get $carryEnd)) (then (global.set $carryEnd (local.get $size))))
    (global.set $carryN (call $minU (i32.const 32) (global.get $carryEnd)))
    (global.set $carryEnd (i32.sub (global.get $carryEnd) (global.get $carryN)))
    (if (i32.eqz (global.get $carryEnd)) (then
      (global.set $carryIndex (i32.sub (global.get $carryIndex) (i32.const 1)))))
    ;; Return the exact window used by carryApply as buffer, offset, count.
    (global.get $webHeader) (global.get $carryEnd) (global.get $carryN))
  (func (export "carryApply") (result i32)
    (if (i32.eqz (global.get $carryN)) (then unreachable))
    (call $vpCarry (global.get $carryN)))
