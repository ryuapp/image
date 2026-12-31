  ;; Range decoder state per partition: cursor, end, range, value and bit count.
  (func $vpBit (param $s i32) (param $probability i32) (result i32)
    (local $pos i32) (local $range i32) (local $value i32) (local $bits i32) (local $split i32) (local $boundary i32) (local $bit i32) (local $shift i32)
    (local.set $range (i32.load offset=8 (local.get $s)))
    (local.set $value (i32.load offset=12 (local.get $s)))
    (local.set $bits (i32.load offset=16 (local.get $s)))
    (if (i32.lt_u (local.get $bits) (i32.const 8)) (then
      (local.set $pos (i32.load (local.get $s)))
      ;; Check the partition end on refill, including the sliding tail.
      (if (i32.ge_u (local.get $pos) (i32.load offset=4 (local.get $s))) (then unreachable))
      (if (i32.ge_u (local.get $pos) (i32.shl (memory.size) (i32.const 16))) (then unreachable))
      (local.set $value (i32.or (i32.shl (local.get $value) (i32.const 8)) (i32.load8_u (local.get $pos))))
      (i32.store (local.get $s) (i32.add (local.get $pos) (i32.const 1)))
      (local.set $bits (i32.add (local.get $bits) (i32.const 8)))))
    (local.set $split (i32.add (i32.const 1) (i32.shr_u (i32.mul (i32.sub (local.get $range) (i32.const 1)) (local.get $probability)) (i32.const 8))))
    (local.set $boundary (i32.shl (local.get $split) (i32.sub (local.get $bits) (i32.const 8))))
    (local.set $bit (i32.ge_u (local.get $value) (local.get $boundary)))
    (local.set $range (select (i32.sub (local.get $range) (local.get $split)) (local.get $split) (local.get $bit)))
    (local.set $value (i32.sub (local.get $value) (select (local.get $boundary) (i32.const 0) (local.get $bit))))
    (local.set $shift (i32.sub (i32.clz (local.get $range)) (i32.const 24)))
    (i32.store offset=8 (local.get $s) (i32.shl (local.get $range) (local.get $shift)))
    (i32.store offset=12 (local.get $s) (local.get $value))
    (i32.store offset=16 (local.get $s) (i32.sub (local.get $bits) (local.get $shift)))
    (local.get $bit))

  (func $vpMagnitude (param $s i32) (param $p i32) (result i32)
    (local $cat i32) (local $high i32) (local $extra i32) (local $base i32) (local $n i32)
    (if (i32.eqz (call $vpBit (local.get $s) (call $webp.vpDefaultProb.i32.load8_u.2 (local.get $p)))) (then (return (i32.const 1))))
    (if (i32.eqz (call $vpBit (local.get $s) (call $webp.vpDefaultProb.i32.load8_u.3 (local.get $p)))) (then
      (if (i32.eqz (call $vpBit (local.get $s) (call $webp.vpDefaultProb.i32.load8_u.4 (local.get $p)))) (then (return (i32.const 2))))
      (return (i32.add (i32.const 3) (call $vpBit (local.get $s) (call $webp.vpDefaultProb.i32.load8_u.5 (local.get $p)))))))
    (if (call $vpBit (local.get $s) (call $webp.vpDefaultProb.i32.load8_u.6 (local.get $p)))
      (then
        (local.set $high (call $vpBit (local.get $s) (call $webp.vpDefaultProb.i32.load8_u.8 (local.get $p))))
        (local.set $cat (i32.add (i32.add (i32.const 3) (i32.mul (i32.const 2) (local.get $high))) (call $vpBit (local.get $s) (call $webp.vpDefaultProb.i32.load8_u.9 (i32.add (local.get $p) (local.get $high)))))))
      (else (local.set $cat (i32.add (i32.const 1) (call $vpBit (local.get $s) (call $webp.vpDefaultProb.i32.load8_u.7 (local.get $p)))))))
    ;; Categories 1..5 use consecutive runs of 1..5 bytes. Category 6
    ;; starts at 6 * 5 / 2 = 15 and consumes the remaining 11 of 26.
    (local.set $base (i32.add (global.get $vpExtraProb) (i32.shr_u (i32.mul (local.get $cat) (i32.sub (local.get $cat) (i32.const 1))) (i32.const 1))))
    (local.set $n (select (i32.const 11) (local.get $cat) (i32.eq (local.get $cat) (i32.const 6))))
    (loop $bits
      (local.set $extra (i32.add (i32.mul (i32.const 2) (local.get $extra)) (call $vpBit (local.get $s) (i32.load8_u (local.get $base)))))
      (local.set $base (i32.add (local.get $base) (i32.const 1)))
      (br_if $bits (local.tee $n (i32.sub (local.get $n) (i32.const 1)))))
    (i32.add (i32.add (i32.const 3) (i32.shl (i32.const 1) (local.get $cat))) (local.get $extra)))

  ;; The decoder uses the same seven-bit coefficient tags as the encoder.
  ;; Top and left hold nz in 0..1. Their sum selects one of three contexts.
  (func $vpTokens (param $s i32) (param $type i32) (param $steps i32) (param $above i32) (param $left i32) (param $dc i32) (result i32)
    (local $ctx i32) (local $zero i32) (local $nz i32) (local $i i32) (local $p i32) (local $v i32)
    (memory.fill (global.get $vpCoeffs4) (i32.const 0) (i32.const 64))
    (i32.store (global.get $vpCoeffs4) (local.get $dc))
    (local.set $ctx (i32.add (i32.load8_u (local.get $above)) (i32.load8_u (local.get $left))))
    (local.set $i (i32.eqz (local.get $type)))
    (block $done (loop $coefficient
      (local.set $p (i32.mul (call $vpRow (i32.add (i32.shl (local.get $type) (i32.const 5))
        (i32.add (call $webp.vpBandOrder.i32.load8_u (local.get $i)) (local.get $ctx)))) (i32.const 11)))
      (if (i32.eqz (local.get $zero)) (then (br_if $done (i32.eqz (call $vpBit (local.get $s) (call $webp.vpDefaultProb.i32.load8_u (local.get $p)))))))
      (local.set $zero (i32.eqz (call $vpBit (local.get $s) (call $webp.vpDefaultProb.i32.load8_u.1 (local.get $p)))))
      (if (local.get $zero) (then (local.set $ctx (i32.const 0)))
        (else
          (local.set $v (call $vpMagnitude (local.get $s) (local.get $p)))
          (local.set $ctx (select (i32.const 1) (i32.const 2) (i32.eq (local.get $v) (i32.const 1))))
          (call $webp.vpCoeffs4.i32.store (call $webp.vpScanOrder.i32.load8_u (local.get $i))
            (i32.mul (select (i32.sub (i32.const 0) (local.get $v)) (local.get $v) (call $vpBit (local.get $s) (i32.const 128)))
              (i32.load (i32.add (local.get $steps) (select (i32.const 4) (i32.const 0) (local.get $i))))))
          (local.set $nz (i32.const 1))))
      (br_if $coefficient (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (i32.const 16)))))
    (i32.store8 (local.get $above) (local.get $nz)) (i32.store8 (local.get $left) (local.get $nz))
    (local.get $nz))

  ;; Each pair of saved context bytes selects one nine-byte probability row.
  (func $vpMode (param $p i32) (result i32)
    (if (i32.eqz (call $vpBit (global.get $vpPartitions) (i32.load8_u (local.get $p)))) (then (return (i32.const 0))))
    (if (i32.eqz (call $vpBit (global.get $vpPartitions) (i32.load8_u offset=1 (local.get $p)))) (then (return (i32.const 1))))
    (if (i32.eqz (call $vpBit (global.get $vpPartitions) (i32.load8_u offset=2 (local.get $p)))) (then (return (i32.const 2))))
    (if (i32.eqz (call $vpBit (global.get $vpPartitions) (i32.load8_u offset=3 (local.get $p)))) (then
      (if (i32.eqz (call $vpBit (global.get $vpPartitions) (i32.load8_u offset=4 (local.get $p)))) (then (return (i32.const 3))))
      (return (i32.add (i32.const 5) (call $vpBit (global.get $vpPartitions) (i32.load8_u offset=5 (local.get $p)))))))
    (if (i32.eqz (call $vpBit (global.get $vpPartitions) (i32.load8_u offset=6 (local.get $p)))) (then (return (i32.const 4))))
    (if (i32.eqz (call $vpBit (global.get $vpPartitions) (i32.load8_u offset=7 (local.get $p)))) (then (return (i32.const 7))))
    (i32.add (i32.const 8) (call $vpBit (global.get $vpPartitions) (i32.load8_u offset=8 (local.get $p)))))
