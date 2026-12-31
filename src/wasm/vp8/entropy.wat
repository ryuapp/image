  ;; The probability trainer consumes 1056 pairs of counters. Once it
  ;; finishes, the header writer can reuse their prefix for probabilities.

  ;; VP8 shares VP8L scratch space. Reload passive tables for each frame.
  ;; 0..2553 probabilities, quantizers and scan order. 2600..3499 encoder intra probabilities.
  ;; 3600..3618 reserved for VP8L, 3640..3718 mode paths and stream prefix.
  ;; 4000..4383 YUV, 4400..4783 prediction, 6720..6879 predictors,
  ;; 16000..32767 modes.
  ;; The left edge holds 32 samples, nine coefficient contexts, two
  ;; corners and four predictor modes. Reset them together on each row.

  ;; One 64-byte row per 4x4 transform. Before analysis, the same rows
  ;; stage the padded RGBA tile. Counts at 7000..15447 are live only
  ;; between analysis and training, when neither scratch array is needed.

  (global $range (mut i32) (i32.const 255))
  (global $low (mut i32) (i32.const 0))
  (global $used (mut i32) (i32.const 0))
  (global $ac (mut i32) (i32.const 0))
  (global $dc (mut i32) (i32.const 0))

  (func $beginPartition (param $p i32)
    (global.set $dst (local.get $p))
    (global.set $range (i32.const 255))
    (global.set $low (i32.const 0))
    (global.set $used (i32.const 0)))

  ;; Buffer two bytes at a time. At most 15 pending bits plus 7 normalization
  ;; bits, 8 fractional bits and carry fit in a 32-bit accumulator.
  (func $carryVP8
    (local $p i32)
    (local.set $p (global.get $dst))
    (call $webpSpan (local.get $p) (i32.const 0))
    (loop $carry
      (if (i32.eqz (local.get $p)) (then unreachable))
      (local.set $p (i32.sub (local.get $p) (i32.const 1)))
      (i32.store8 (local.get $p) (i32.add (i32.load8_u (local.get $p)) (i32.const 1)))
      (br_if $carry (i32.eqz (i32.load8_u (local.get $p))))))

  ;; Both writers emit the same big-endian word. Discard the carry bit
  ;; here because it has already been propagated to the previous byte.
  (func $vpWord (param $dst i32) (param $word i32)
    (call $webpSpan (local.get $dst) (i32.const 2))
    (i32.store16 (local.get $dst) (i32.or (i32.shl (local.get $word) (i32.const 8))
      (i32.and (i32.shr_u (local.get $word) (i32.const 8)) (i32.const 255)))))

  (func $bool (param $prob i32) (param $bit i32)
    (local $word i32)
    (call $vpAdvance (local.get $prob) (local.get $bit))
    (if (i32.ge_u (global.get $used) (i32.const 16)) (then
      (global.set $used (i32.sub (global.get $used) (i32.const 16)))
      (local.set $word (i32.shr_u (global.get $low) (i32.add (global.get $used) (i32.const 8))))
      (global.set $low (i32.and (global.get $low)
        (i32.sub (i32.shl (i32.const 256) (global.get $used)) (i32.const 1))))
      (if (i32.gt_u (local.get $word) (i32.const 65535)) (then (call $carryVP8)))
      (call $vpWord (global.get $dst) (local.get $word))
      (global.set $dst (i32.add (global.get $dst) (i32.const 2))))))

  (func $endPartition
    (local $byte i32)
    (call $literal (i32.const 0) (i32.const 32))
    (if (i32.ge_u (global.get $used) (i32.const 8)) (then
      (local.set $byte (i32.shr_u (global.get $low) (global.get $used)))
      (if (i32.gt_u (local.get $byte) (i32.const 255)) (then (call $carryVP8)))
      (call $webpSpan (global.get $dst) (i32.const 1))
      (i32.store8 (global.get $dst) (local.get $byte))
      (global.set $dst (i32.add (global.get $dst) (i32.const 1))))))

  (func $literal (param $v i32) (param $n i32)
    (loop $bit
      (local.set $n (i32.sub (local.get $n) (i32.const 1)))
      (call $bool (i32.const 128) (i32.and (i32.shr_u (local.get $v) (local.get $n)) (i32.const 1)))
      (br_if $bit (local.get $n))))

  ;; Compose all decisions for a coefficient as a single affine update
  ;; low' = (low << used) + delta. No byte stores or carries during sizing.
  (global $vpFinalRange (mut i32) (i32.const 255))
  (func $vpAdvance (param $prob i32) (param $bit i32)
    (local $split i32) (local $r i32) (local $shift i32)
    (local.set $split (i32.add (i32.const 1) (i32.shr_u
      (i32.mul (i32.sub (global.get $range) (i32.const 1)) (local.get $prob)) (i32.const 8))))
    (local.set $r (select (i32.sub (global.get $range) (local.get $split)) (local.get $split) (local.get $bit)))
    (local.set $shift (i32.sub (i32.clz (local.get $r)) (i32.const 24)))
    (global.set $range (i32.shl (local.get $r) (local.get $shift)))
    (global.set $low (i32.shl (i32.add (global.get $low)
      (select (local.get $split) (i32.const 0) (local.get $bit))) (local.get $shift)))
    (global.set $used (i32.add (global.get $used) (local.get $shift))))

  (func $vpDecision (param $measure i32) (param $prob i32) (param $bit i32)
    (if (local.get $measure)
      (then (call $vpAdvance (local.get $prob) (local.get $bit)))
      (else (call $bool (local.get $prob) (local.get $bit)))))

  (func $magnitude (param $p i32) (param $v i32) (param $measure i32)
    (local $n i32) (local $base i32) (local $prob i32)
    (call $vpDecision (local.get $measure) (call $webp.vpDefaultProb.i32.load8_u.2 (local.get $p)) (i32.gt_u (local.get $v) (i32.const 1)))
    (if (i32.eq (local.get $v) (i32.const 1)) (then (return)))
    (call $vpDecision (local.get $measure) (call $webp.vpDefaultProb.i32.load8_u.3 (local.get $p)) (i32.gt_u (local.get $v) (i32.const 4)))
    (if (i32.le_u (local.get $v) (i32.const 4)) (then
      (call $vpDecision (local.get $measure) (call $webp.vpDefaultProb.i32.load8_u.4 (local.get $p)) (i32.gt_u (local.get $v) (i32.const 2)))
      (if (i32.gt_u (local.get $v) (i32.const 2)) (then
        (call $vpDecision (local.get $measure) (call $webp.vpDefaultProb.i32.load8_u.5 (local.get $p)) (i32.eq (local.get $v) (i32.const 4)))))
      (return)))
    ;; Categories begin at 3 + 2^n. The final category uses 11 bits.
    (local.set $n (i32.sub (i32.const 31) (i32.clz (i32.sub (local.get $v) (i32.const 3)))))
    (if (i32.gt_u (local.get $n) (i32.const 6)) (then (local.set $n (i32.const 6))))
    (call $vpDecision (local.get $measure) (call $webp.vpDefaultProb.i32.load8_u.6 (local.get $p)) (i32.gt_u (local.get $n) (i32.const 2)))
    (if (i32.le_u (local.get $n) (i32.const 2))
      (then (call $vpDecision (local.get $measure) (call $webp.vpDefaultProb.i32.load8_u.7 (local.get $p)) (i32.eq (local.get $n) (i32.const 2))))
      (else
        (call $vpDecision (local.get $measure) (call $webp.vpDefaultProb.i32.load8_u.8 (local.get $p)) (i32.gt_u (local.get $n) (i32.const 4)))
        (call $vpDecision (local.get $measure) (call $webp.vpDefaultProb.i32.load8_u.9 (i32.add (local.get $p) (i32.gt_u (local.get $n) (i32.const 4))))
          (i32.eqz (i32.and (local.get $n) (i32.const 1))))))
    (local.set $base (i32.add (i32.const 3) (i32.shl (i32.const 1) (local.get $n))))
    (local.set $v (i32.sub (local.get $v) (local.get $base)))
    (local.set $prob (i32.add (global.get $vpExtraProb) (i32.shr_u
      (i32.mul (local.get $n) (i32.sub (local.get $n) (i32.const 1))) (i32.const 1))))
    (if (i32.eq (local.get $n) (i32.const 6)) (then (local.set $n (i32.const 11))))
    (loop $extra
      (local.set $n (i32.sub (local.get $n) (i32.const 1)))
      (call $vpDecision (local.get $measure) (i32.load8_u (local.get $prob)) (i32.and (i32.shr_u (local.get $v) (local.get $n)) (i32.const 1)))
      (local.set $prob (i32.add (local.get $prob) (i32.const 1)))
      (br_if $extra (local.get $n))))

  ;; Stage one record per coefficient or end-of-block. This lets the
  ;; header adapt probabilities to the image without a second DCT pass.
  (global $records (mut i32) (i32.const 0))
  ;; Count leaves once per token. Expand them into the eleven binary
  ;; decisions only for partitions that actually train probabilities.
  ;; Each 88-byte row starts with the skipped-EOB count, the EOB count,
  ;; then levels 0..4 and categories 1..6. Read all before overwriting.
  (func $vpNode (param $p i32) (param $zero i32) (param $one i32) (result i32)
    (i32.store offset=4 (local.get $p) (local.get $zero))
    (i32.store (local.get $p) (i32.add (local.get $zero) (local.get $one)))
    (i32.add (local.get $zero) (local.get $one)))

  (func $vpCounts (param $ptr i32)
    (local $p i32) (local $v i32) (local $sign i32) (local $slot i32) (local $skip i32)
    (local $eob i32) (local $zero i32) (local $one i32) (local $two i32)
    (local $low i32) (local $high i32) (local $sum i32)
    (memory.fill (global.get $vpHistogram) (i32.const 0) (i32.const 8448))
    (block $done (loop $tokens
      (br_if $done (i32.ge_u (local.get $ptr) (global.get $records)))
      (local.set $p (i32.load16_u (local.get $ptr)))
      (local.set $skip (i32.shr_u (local.get $p) (i32.const 15)))
      (local.set $p (i32.add (global.get $vpHistogram) (i32.mul (call $vpRow (local.get $p)) (i32.const 88))))
      (local.set $v (i32.load16_s offset=2 (local.get $ptr)))
      (local.set $sign (i32.shr_s (local.get $v) (i32.const 31)))
      (local.set $v (i32.sub (i32.xor (local.get $v) (local.get $sign)) (local.get $sign)))
      ;; Category n starts at 3 + 2^n and saturates at category six.
      (local.set $slot (select (i32.add (local.get $v) (i32.const 2))
        (call $minU (i32.const 12) (i32.sub (i32.const 37) (i32.clz (i32.sub (local.get $v) (i32.const 3)))))
        (i32.le_u (local.get $v) (i32.const 4))))
      (local.set $slot (select (i32.const 1) (local.get $slot) (i32.eq (local.get $v) (i32.const 32767))))
      (if (i32.gt_u (local.get $slot) (i32.const 12)) (then unreachable))
      (i32.store (local.get $p) (i32.add (i32.load (local.get $p)) (local.get $skip)))
      (local.set $p (i32.add (local.get $p) (i32.shl (local.get $slot) (i32.const 2))))
      (i32.store (local.get $p) (i32.add (i32.load (local.get $p)) (i32.const 1)))
      (local.set $ptr (i32.add (local.get $ptr) (i32.const 4)))
      (br $tokens)))
    (local.set $p (global.get $vpHistogram))
    (loop $row
      (local.set $skip (i32.load (local.get $p)))
      (local.set $eob (i32.load offset=4 (local.get $p)))
      (local.set $zero (i32.load offset=8 (local.get $p)))
      (local.set $one (i32.load offset=12 (local.get $p)))
      (local.set $two (i32.load offset=16 (local.get $p)))
      (local.set $high (call $vpNode (i32.add (local.get $p) (i32.const 48))
        (call $vpNode (i32.add (local.get $p) (i32.const 56)) (i32.load offset=28 (local.get $p)) (i32.load offset=32 (local.get $p)))
        (call $vpNode (i32.add (local.get $p) (i32.const 64))
          (call $vpNode (i32.add (local.get $p) (i32.const 72)) (i32.load offset=36 (local.get $p)) (i32.load offset=40 (local.get $p)))
          (call $vpNode (i32.add (local.get $p) (i32.const 80)) (i32.load offset=44 (local.get $p)) (i32.load offset=48 (local.get $p))))))
      (local.set $low (call $vpNode (i32.add (local.get $p) (i32.const 32)) (local.get $two)
        (call $vpNode (i32.add (local.get $p) (i32.const 40)) (i32.load offset=20 (local.get $p)) (i32.load offset=24 (local.get $p)))))
      (local.set $sum (call $vpNode (i32.add (local.get $p) (i32.const 8)) (local.get $zero)
        (call $vpNode (i32.add (local.get $p) (i32.const 16)) (local.get $one)
          (call $vpNode (i32.add (local.get $p) (i32.const 24)) (local.get $low) (local.get $high)))))
      (drop (call $vpNode (local.get $p) (local.get $eob) (i32.sub (local.get $sum) (local.get $skip))))
      (br_if $row (i32.lt_u (local.tee $p (i32.add (local.get $p) (i32.const 88))) (i32.const 15448)))))

  ;; Approximate -log2(p/256) in Q10. Normalize to [128,255] and
  ;; use a quadratic correction for the fractional part of the logarithm.
  (func $vpCost (param $p i32) (result i32)
    (local $n i32) (local $x i32)
    (local.set $n (i32.sub (i32.clz (local.get $p)) (i32.const 24)))
    (local.set $x (i32.sub (i32.const 256) (i32.shl (local.get $p) (local.get $n))))
    (i32.add (i32.shl (local.get $n) (i32.const 10))
      (i32.shr_u (i32.mul (local.get $x) (i32.add (i32.const 1408)
        (i32.mul (local.get $x) (i32.const 5)))) (i32.const 8))))
  (func $vpSavings (param $p i32) (param $q i32) (param $n i32) (result i64)
    (i64.mul (i64.extend_i32_u (local.get $n)) (i64.extend_i32_s
      (i32.sub (call $vpCost (local.get $p)) (call $vpCost (local.get $q))))))
  (func $updateProb (param $node i32)
    (local $p i32) (local $n i32) (local $old i32) (local $new i32) (local $zeros i32) (local $flag i32)
    (local.set $p (i32.add (global.get $vpHistogram) (i32.shl (local.get $node) (i32.const 3))))
    (local.set $n (i32.load (local.get $p)))
    (if (i32.gt_u (local.get $n) (i32.const 2)) (then
      (local.set $old (call $webp.vpDefaultProb.i32.load8_u (local.get $node)))
      (local.set $new (i32.div_u (i32.add (i32.shl (i32.load offset=4 (local.get $p)) (i32.const 8))
        (i32.shr_u (local.get $n) (i32.const 1))) (local.get $n)))
      (if (i32.eqz (local.get $new)) (then (local.set $new (i32.const 1))))
      (if (i32.gt_u (local.get $new) (i32.const 255)) (then (local.set $new (i32.const 255))))
      (local.set $zeros (i32.load offset=4 (local.get $p)))
      (local.set $flag (call $webp.vpUpdateProb.i32.load8_u (local.get $node)))
      (if (i64.gt_s (i64.add
          (call $vpSavings (local.get $old) (local.get $new) (local.get $zeros))
          (call $vpSavings (i32.sub (i32.const 256) (local.get $old))
            (i32.sub (i32.const 256) (local.get $new)) (i32.sub (local.get $n) (local.get $zeros))))
        (i64.extend_i32_s (i32.add (i32.const 8192) (i32.sub
          (call $vpCost (i32.sub (i32.const 256) (local.get $flag)))
          (call $vpCost (local.get $flag)))))) (then
        (call $webp.vpDefaultProb.i32.store8 (local.get $node) (local.get $new)))))))

  (func $vpTrain
    (local $i i32)
    (loop $update
      (call $updateProb (local.get $i))
      (br_if $update (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (i32.const 1056)))))

  ;; For equiprobable bits, the lower interval gets ceil(range/2)
  ;; and the upper gets floor(range/2). The sign mask is 0 or -1.
  (func $vpSign (param $mask i32)
    (local $ceil i32) (local $half i32) (local $shift i32)
    (local.set $ceil (i32.add (global.get $range) (i32.const 1)))
    (local.set $half (i32.shr_u (i32.add (local.get $ceil) (local.get $mask)) (i32.const 1)))
    (local.set $shift (i32.lt_u (local.get $half) (i32.const 128)))
    (global.set $range (i32.shl (local.get $half) (local.get $shift)))
    (global.set $low (i32.shl (i32.add (global.get $low)
      (i32.and (local.get $mask) (i32.shr_u (local.get $ceil) (i32.const 1)))) (local.get $shift)))
    (global.set $used (i32.add (global.get $used) (local.get $shift))))

  (func $vpBodySize (result i32)
    (local $rangeBefore i32) (local $total i32) (local $tag i32)
    (local $ptr i32) (local $p i32) (local $v i32) (local $sign i32) (local $skip i32)
    (local.set $ptr (global.get $vpStart))
    (global.set $range (i32.const 255))
    (loop $measure
      (global.set $low (i32.const 0))
      (global.set $used (i32.const 0))
      (local.set $rangeBefore (global.get $range))
      (local.set $p (i32.load16_u (local.get $ptr)))
      (local.set $v (i32.load16_s offset=2 (local.get $ptr)))
      (local.set $skip (i32.and (local.get $p) (i32.const 32768)))
      (local.set $tag (i32.and (local.get $p) (i32.const 127)))
      (local.set $p (i32.mul (call $vpRow (local.get $tag)) (i32.const 11)))
      (if (i32.eqz (local.get $skip)) (then
        (call $vpAdvance (call $webp.vpDefaultProb.i32.load8_u (local.get $p)) (i32.ne (local.get $v) (i32.const 32767)))))
      (if (i32.ne (local.get $v) (i32.const 32767)) (then
        (call $vpAdvance (call $webp.vpDefaultProb.i32.load8_u.1 (local.get $p)) (local.get $v))
        (if (local.get $v) (then
          (local.set $sign (i32.shr_s (local.get $v) (i32.const 31)))
          (local.set $v (i32.sub (i32.xor (local.get $v) (local.get $sign)) (local.get $sign)))
          (call $magnitude (local.get $p) (local.get $v) (i32.const 1))
          (call $vpSign (local.get $sign))))))
      (local.set $total (i32.add (local.get $total) (global.get $used)))
      ;; Reuse the four-byte token in place. Up to 16 shifts guarantee a
      ;; 24-bit delta. Longer paths retain the original token and its range
      ;; (8 bits), skip flag, coefficient tag (7 bits) and signed value.
      (if (i32.le_u (global.get $used) (i32.const 16))
        (then (i32.store (local.get $ptr)
          (i32.or (global.get $low) (i32.shl (global.get $used) (i32.const 24)))))
        (else (i32.store (local.get $ptr)
          (i32.or (i32.shl (local.get $rangeBefore) (i32.const 24))
            (i32.or (i32.shl (local.get $tag) (i32.const 16))
              (i32.or (i32.shl (local.get $skip) (i32.const 8)) (i32.load16_u offset=2 (local.get $ptr))))))))
      (br_if $measure (i32.lt_u (local.tee $ptr (i32.add (local.get $ptr) (i32.const 4))) (global.get $records))))
    (global.set $vpFinalRange (global.get $range))
    (global.set $used (local.get $total))
    ;; Flush 32 zero decisions: the first rounds an odd range up before
    ;; normalization. Subsequent decisions each shift by exactly one bit.
    (call $vpSign (i32.const 0))
    (i32.shr_u (i32.add (global.get $used) (i32.const 31)) (i32.const 3)))

  (func $writeRecord (param $p i32) (param $v i32) (param $skip i32)
    (local $sign i32)
    (if (i32.eqz (local.get $skip)) (then
      (call $bool (call $webp.vpDefaultProb.i32.load8_u (local.get $p)) (i32.ne (local.get $v) (i32.const 32767)))))
    (if (i32.ne (local.get $v) (i32.const 32767)) (then
      (call $bool (call $webp.vpDefaultProb.i32.load8_u.1 (local.get $p)) (local.get $v))
      (if (local.get $v) (then
        (local.set $sign (i32.lt_s (local.get $v) (i32.const 0)))
        (if (local.get $sign) (then (local.set $v (i32.sub (i32.const 0) (local.get $v)))))
        (call $magnitude (local.get $p) (local.get $v) (i32.const 0))
        (call $bool (i32.const 128) (local.get $sign)))))))

  (func $vpApply (param $ptr i32) (param $limit i32) (result i32)
    (local $op i32) (local $n i32) (local $word i32)
    ;; Keep the running accumulator in locals. A long operation temporarily
    ;; hands it to the scalar boolean writer, which uses the shared globals.
    (local $low i64) (local $used i32) (local $dst i32)
    (local.set $low (i64.extend_i32_u (global.get $low)))
    (local.set $used (global.get $used))
    (local.set $dst (global.get $dst))
    (loop $next
      (local.set $op (i32.load (local.get $ptr)))
      (local.set $n (i32.shr_u (local.get $op) (i32.const 24)))
      (if (i32.lt_s (local.get $op) (i32.const 0))
        (then
          (global.set $low (i32.wrap_i64 (local.get $low)))
          (global.set $used (local.get $used))
          (global.set $dst (local.get $dst))
          (global.set $range (local.get $n))
          (call $writeRecord
            (i32.mul (call $vpRow (i32.shr_u (local.get $op) (i32.const 16))) (i32.const 11))
            (i32.extend16_s (local.get $op)) (i32.and (local.get $op) (i32.const 0x800000)))
          (local.set $low (i64.extend_i32_u (global.get $low)))
          (local.set $used (global.get $used))
          (local.set $dst (global.get $dst)))
        (else
          (local.set $low (i64.add
            (i64.shl (local.get $low) (i64.extend_i32_u (local.get $n)))
            (i64.extend_i32_u (i32.and (local.get $op) (i32.const 0xffffff)))))
          (local.set $used (i32.add (local.get $used) (local.get $n)))
          (if (i32.ge_u (local.get $used) (i32.const 16)) (then
            (local.set $used (i32.sub (local.get $used) (i32.const 16)))
            (local.set $word (i32.wrap_i64 (i64.shr_u (local.get $low)
              (i64.extend_i32_u (i32.add (local.get $used) (i32.const 8))))))
            (local.set $low (i64.and (local.get $low)
              (i64.sub (i64.shl (i64.const 256) (i64.extend_i32_u (local.get $used))) (i64.const 1))))
            (if (i32.gt_u (local.get $word) (i32.const 65535)) (then
              (global.set $dst (local.get $dst)) (call $carryVP8)))
            (call $vpWord (local.get $dst) (local.get $word))
            (local.set $dst (i32.add (local.get $dst) (i32.const 2)))))))
      (local.set $ptr (i32.add (local.get $ptr) (i32.const 4)))
      (br_if $next (i32.and (i32.lt_u (local.get $ptr) (global.get $records))
        (i32.lt_u (local.get $dst) (local.get $limit)))))
    (global.set $low (i32.wrap_i64 (local.get $low)))
    (global.set $used (local.get $used))
    (global.set $dst (local.get $dst))
    (local.get $ptr))

  (func $emitRecords (param $ptr i32) (param $end i32)
    (local $p i32) (local $v i32) (local $skip i32)
    (if (i32.eq (local.get $ptr) (local.get $end)) (then return))
    (if (i32.and (i32.sub (local.get $end) (local.get $ptr)) (i32.const 3)) (then unreachable))
    (call $webpSpan (local.get $ptr) (i32.sub (local.get $end) (local.get $ptr)))
    (loop $emit
      ;; At most 19 decisions of up to seven bits per token. Reserve
      ;; 20 bytes per record in batches of 256, including the final flush.
      (if (i32.eqz (i32.and (local.get $ptr) (i32.const 1023))) (then
        (call $mmReserve (global.get $dst) (i32.const 5120))))
      (local.set $p (i32.load16_u (local.get $ptr)))
      (local.set $v (i32.load16_s offset=2 (local.get $ptr)))
      (local.set $skip (i32.and (local.get $p) (i32.const 32768)))
      (local.set $p (i32.mul (call $vpRow (local.get $p)) (i32.const 11)))
      (call $writeRecord (local.get $p) (local.get $v) (local.get $skip))
      (br_if $emit (i32.lt_u (local.tee $ptr (i32.add (local.get $ptr) (i32.const 4))) (local.get $end)))))

  ;; Return one bit per zigzag position above the quantization cutoff.
  (func $acMask (param $lo v128) (param $hi v128) (param $cut i32) (result i32)
    (local $limit v128)
    (local.set $limit (i16x8.splat (i32.shr_u (i32.sub (local.get $cut) (i32.const 1)) (i32.const 4))))
    (i8x16.bitmask (i8x16.narrow_i16x8_s
      (i16x8.gt_s (i16x8.abs (local.get $lo)) (local.get $limit))
      (i16x8.gt_s (i16x8.abs (local.get $hi)) (local.get $limit)))))

  (func $quantSigned (param $v i32) (param $step i32) (param $bias i32) (result i32)
    (local $sign i32)
    (local.set $sign (i32.shr_s (local.get $v) (i32.const 31)))
    (local.set $v (i32.sub (i32.xor (local.get $v) (local.get $sign)) (local.get $sign)))
    (local.set $v (i32.div_u (i32.add (local.get $v) (i32.shr_u (i32.mul (local.get $step) (local.get $bias)) (i32.const 5))) (local.get $step)))
    (i32.sub (i32.xor (local.get $v) (local.get $sign)) (local.get $sign)))

  ;; Quantize in zigzag order, retaining reconstructed coefficients.
  (global $vpChromaCarry (mut i32) (i32.const 0))
  (func $coefficients (param $block i32) (param $type i32) (param $above i32) (param $left i32)
    (local $i i32) (local $start i32) (local $last i32) (local $p i32) (local $v i32)
    (local $step i32) (local $acStep i32) (local $ctx i32) (local $zero i32)
    (local $gap i32) (local $limit i32) (local $amp i32)
    (local $mask i32) (local $interior i32) (local $record i32) (local $dcValue i32)
    (local $a v128) (local $b v128) (local $lo v128) (local $hi v128)
    (local.set $start (i32.eqz (local.get $type)))
    (local.set $acStep (global.get $ac))
    (local.set $step (select (global.get $ac) (global.get $dc) (local.get $start)))
    (if (i32.eq (local.get $type) (i32.const 1)) (then
      (local.set $step (i32.shl (global.get $dc) (i32.const 1)))
      (local.set $acStep (call $maxU (i32.const 8) (i32.div_u (i32.mul (global.get $vpLowBandAC) (i32.const 155)) (i32.const 100))))
      (if (i32.lt_u (local.get $acStep) (i32.const 8)) (then (local.set $acStep (i32.const 8))))))
    (if (i32.eq (local.get $type) (i32.const 2))
      (then (local.set $step (call $minU (global.get $dc) (i32.const 132))) (local.set $acStep (global.get $vpLowBandAC))))
    ;; The 4x4 transform and Y2 coefficients fit in signed 16 bits.
    (local.set $a (i16x8.narrow_i32x4_s (v128.load (local.get $block)) (v128.load offset=16 (local.get $block))))
    (local.set $b (i16x8.narrow_i32x4_s (v128.load offset=32 (local.get $block)) (v128.load offset=48 (local.get $block))))
    (local.set $lo (i8x16.shuffle 0 1 2 3 8 9 16 17 10 11 4 5 6 7 12 13 (local.get $a) (local.get $b)))
    (local.set $hi (i8x16.shuffle 18 19 24 25 26 27 20 21 14 15 22 23 28 29 30 31 (local.get $a) (local.get $b)))
    ;; Charge for the preceding zero run and, at coarse steps, for the
    ;; position of the last nonzero coefficient in zigzag order.
    (local.set $interior (call $acMask (local.get $lo) (local.get $hi)
      (i32.mul (local.get $acStep) (i32.const 9))))
    (local.set $mask (i32.and (i32.const 65534)
      (if (result i32) (i32.eq (local.get $type) (i32.const 1))
        (then (call $acMask (local.get $lo) (local.get $hi) (i32.mul (local.get $acStep) (i32.const 12))))
        (else (local.get $interior)))))
    (if (local.get $mask) (then
      (v128.store (global.get $vpScanValues) (local.get $lo))
      (v128.store offset=16 (global.get $vpScanValues) (local.get $hi))
      (block $stop
        (loop $prune
          (local.set $i (i32.sub (i32.const 31) (i32.clz (local.get $mask))))
          (local.set $p (i32.sub (i32.shl (i32.const 1) (local.get $i)) (i32.const 1)))
          (local.set $gap (i32.sub (i32.add (local.get $i) (i32.clz (i32.and (local.get $p) (i32.or (local.get $interior) (i32.const 1))))) (i32.const 32)))
          (local.set $amp (call $webp.vpScanValues.i32.load16_s (i32.shl (local.get $i) (i32.const 1))))
          (local.set $amp (select (local.get $amp) (i32.sub (i32.const 0) (local.get $amp)) (i32.gt_s (local.get $amp) (i32.const 0))))
          (local.set $limit (i32.add (i32.add (i32.const 36)
            (i32.mul (global.get $vpTailSlope) (local.get $i))) (i32.add
            (i32.shl (local.get $gap) (i32.const 1)) (i32.shr_u (local.get $gap) (i32.const 2)))))
          (br_if $stop (i32.ge_u (i32.shl (local.get $amp) (i32.const 6)) (i32.mul (local.get $limit) (local.get $acStep))))
          (br_if $prune (local.tee $mask (i32.and (local.get $mask) (local.get $p))))))))
    (v128.store (local.get $block) (v128.const i32x4 0 0 0 0))
    (v128.store offset=16 (local.get $block) (v128.const i32x4 0 0 0 0))
    (v128.store offset=32 (local.get $block) (v128.const i32x4 0 0 0 0))
    (v128.store offset=48 (local.get $block) (v128.const i32x4 0 0 0 0))
    (if (local.get $mask) (then
      ;; Apply the lower interior threshold only through the last surviving AC.
      (local.set $last (i32.sub (i32.const 32) (i32.clz (local.get $mask))))
      (local.set $mask (i32.and (i32.sub (i32.shl (i32.const 1) (local.get $last)) (i32.const 2))
        (local.get $interior)))))
    (if (i32.eqz (local.get $start)) (then
      ;; Share rounding error across the four DC terms of a chroma plane.
      (local.set $amp (i16x8.extract_lane_s 0 (local.get $lo)))
      (if (i32.eq (local.get $type) (i32.const 2)) (then
        (local.set $amp (i32.add (local.get $amp) (global.get $vpChromaCarry)))))
      (local.set $v (call $quantSigned (local.get $amp) (local.get $step) (i32.const 16)))
      (if (i32.eq (local.get $type) (i32.const 2)) (then
        (global.set $vpChromaCarry (i32.div_s (i32.mul
          (i32.sub (local.get $amp) (i32.mul (local.get $v) (local.get $step)))
          (global.get $vpChromaWeight)) (i32.const 16)))))
      (local.set $dcValue (local.get $v))
      (i32.store (local.get $block) (i32.mul (local.get $v) (local.get $step)))
      (if (i32.eqz (local.get $last)) (then (local.set $last (i32.ne (local.get $v) (i32.const 0)))))))
    (local.set $ctx (i32.add (i32.load8_u (local.get $above)) (i32.load8_u (local.get $left))))
    (i32.store8 (local.get $above) (i32.ne (local.get $last) (i32.const 0)))
    (i32.store8 (local.get $left) (i32.ne (local.get $last) (i32.const 0)))
    (local.set $i (local.get $start))
    ;; Consume the surviving AC mask while emitting tokens. Only the
    ;; dequantized transform and the final token records need storage.
    (local.set $mask (i32.shr_u (local.get $mask) (local.get $start)))
    (local.set $record (global.get $records))
    (call $webpSpan (local.get $record) (i32.const 64))
    (loop $token
      (local.set $p (i32.add (i32.shl (local.get $type) (i32.const 5))
        (i32.add (call $webp.vpBandOrder.i32.load8_u (local.get $i)) (local.get $ctx))))
      (if (i32.eqz (local.get $zero)) (then
        (if (i32.ge_u (local.get $i) (local.get $last)) (then
          (i32.store (local.get $record) (i32.or (local.get $p) (i32.const 0x7fff0000)))
          (global.set $records (i32.add (local.get $record) (i32.const 4)))
          (return)))))
      (local.set $v (select (i32.const 0) (local.get $dcValue) (local.get $i)))
      (if (i32.and (local.get $mask) (i32.const 1)) (then
        (local.set $v (call $quantSigned (call $webp.vpScanValues.i32.load16_s (i32.shl (local.get $i) (i32.const 1)))
          (local.get $acStep) (i32.const 15)))
        (i32.store (i32.add (local.get $block) (call $webp.vpScanOrder.i32.load8_u (local.get $i)))
          (i32.mul (local.get $v) (local.get $acStep)))))
      (local.set $mask (i32.shr_u (local.get $mask) (i32.const 1)))
      (i32.store (local.get $record) (i32.or (i32.shl (local.get $v) (i32.const 16))
        (i32.or (local.get $p) (i32.shl (local.get $zero) (i32.const 15)))))
      (local.set $record (i32.add (local.get $record) (i32.const 4)))
      (local.set $zero (i32.eqz (local.get $v)))
      ;; Context is 0, 1 or 2 for zero, unit or larger magnitudes.
      (local.set $ctx (i32.add (i32.ne (local.get $v) (i32.const 0))
        (i32.gt_u (i32.add (local.get $v) (i32.const 1)) (i32.const 2))))
      (br_if $token (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (i32.const 16))))
    (global.set $records (local.get $record)))
