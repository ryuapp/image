  (func $put (param $v i32) (param $n i32)
    (global.set $pending (i64.or (global.get $pending)
      (i64.shl (i64.extend_i32_u (local.get $v)) (i64.extend_i32_u (global.get $bits)))))
    (global.set $bits (i32.add (global.get $bits) (local.get $n)))
    (if (i32.ge_u (global.get $bits) (i32.const 32)) (then
      (call $webpSpan (global.get $dst) (i32.const 4))
      (i64.store32 (global.get $dst) (global.get $pending))
      (global.set $dst (i32.add (global.get $dst) (i32.const 4)))
      (global.set $pending (i64.shr_u (global.get $pending) (i64.const 32)))
      (global.set $bits (i32.sub (global.get $bits) (i32.const 32))))))
  (func $one (param $symbol i32)
    (call $put (i32.const 5) (i32.const 3))
    (call $put (local.get $symbol) (i32.const 8)))
  ;; DEFLATE and VP8L transmit the low n bits in reverse order.
  (func $reverse (param $x i32) (param $n i32) (result i32)
    (local.set $x (i32.or (i32.shl (i32.and (local.get $x) (i32.const 0x5555)) (i32.const 1))
      (i32.and (i32.shr_u (local.get $x) (i32.const 1)) (i32.const 0x5555))))
    (local.set $x (i32.or (i32.shl (i32.and (local.get $x) (i32.const 0x3333)) (i32.const 2))
      (i32.and (i32.shr_u (local.get $x) (i32.const 2)) (i32.const 0x3333))))
    (local.set $x (i32.or (i32.shl (i32.and (local.get $x) (i32.const 0x0f0f)) (i32.const 4))
      (i32.and (i32.shr_u (local.get $x) (i32.const 4)) (i32.const 0x0f0f))))
    (i32.shr_u (i32.or (i32.shl (i32.and (local.get $x) (i32.const 255)) (i32.const 8))
      (i32.shr_u (local.get $x) (i32.const 8))) (i32.sub (i32.const 16) (local.get $n))))

  (func $addr (param $base i32) (param $index i32) (result i32)
    (i32.add (local.get $base) (i32.shl (local.get $index) (i32.const 2))))
  ;; A tree with N leaves has at most 2*N-1 nodes. Even the workspace
  ;; limit of 303 leaves keeps both node numbers and depths below 1024.
  (func $huffParent (param $node i32) (result i32)
    (i32.add (global.get $huffParents) (i32.shl (local.get $node) (i32.const 1))))
  (func $push (param $i i32) (param $key i32)
    (local $parent i32) (local $v i32)
    (block $done (loop $up
      (br_if $done (i32.le_u (local.get $i) (i32.const 1)))
      (local.set $parent (i32.shr_u (local.get $i) (i32.const 1)))
      (local.set $v (i32.load (call $addr (global.get $huffHeap) (local.get $parent))))
      (br_if $done (i32.le_u (local.get $v) (local.get $key)))
      (i32.store (call $addr (global.get $huffHeap) (local.get $i)) (local.get $v))
      (local.set $i (local.get $parent)) (br $up)))
    (i32.store (call $addr (global.get $huffHeap) (local.get $i)) (local.get $key)))
  (func $sift (param $size i32) (param $last i32)
    (local $i i32) (local $child i32) (local $v i32)
    (local $right i32) (local $takeRight i32)
    (local.set $i (i32.const 1))
    (block $done (loop $down
      (local.set $child (i32.shl (local.get $i) (i32.const 1)))
      (br_if $done (i32.gt_u (local.get $child) (local.get $size)))
      (local.set $v (i32.load (call $addr (global.get $huffHeap) (local.get $child))))
      ;; The slot following a lone left child is the vacated last slot.
      ;; Select the smaller child without branching on its frequency.
      (local.set $right (i32.load offset=4 (call $addr (global.get $huffHeap) (local.get $child))))
      (local.set $takeRight (i32.and (i32.lt_u (local.get $child) (local.get $size))
        (i32.lt_u (local.get $right) (local.get $v))))
      (local.set $child (i32.add (local.get $child) (local.get $takeRight)))
      (local.set $v (select (local.get $right) (local.get $v) (local.get $takeRight)))
      (br_if $done (i32.le_u (local.get $last) (local.get $v)))
      (i32.store (call $addr (global.get $huffHeap) (local.get $i)) (local.get $v))
      (local.set $i (local.get $child)) (br $down)))
    (i32.store (call $addr (global.get $huffHeap) (local.get $i)) (local.get $last)))

  ;; Code-length alphabet: 0..13 have four-bit codes, 14,15,16,18 have five.
  (func $lengthCode (param $v i32)
    (if (i32.lt_u (local.get $v) (i32.const 14))
      (then (call $put (call $reverse (local.get $v) (i32.const 4)) (i32.const 4)))
      (else (call $put (call $reverse (i32.add (i32.const 14) (local.get $v)) (i32.const 5)) (i32.const 5)))))
  (func $writeLengths (param $table i32) (param $count i32)
    (local $i i32) (local $v i32)
    (call $put (i32.const 30) (i32.const 5))
    (loop $header
      (local.set $v (call $webp.codeLengthOrder.i32.load8_u (local.get $i)))
      (call $put (select (i32.const 0)
        (select (i32.const 4) (i32.const 5) (i32.lt_u (local.get $v) (i32.const 14)))
        (i32.eq (local.get $v) (i32.const 17))) (i32.const 3))
      (br_if $header (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (i32.const 19))))
    (call $put (i32.const 0) (i32.const 1))
    (call $lengthRuns (local.get $table) (local.get $count)))

  ;; VP8L and Deflate can use the same code-length alphabet and run codes.
  ;; Deflate has already packed the canonical bits above the low five bits.
  (func $lengthRuns (param $table i32) (param $count i32)
    (local $i i32) (local $v i32) (local $n i32) (local $chunk i32)
    (loop $runs
      (local.set $v (i32.and (i32.load (call $addr (local.get $table) (local.get $i))) (i32.const 31)))
      (local.set $n (i32.const 0))
      (block $end (loop $same
        (local.set $n (i32.add (local.get $n) (i32.const 1)))
        (br_if $end (i32.ge_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (local.get $count)))
        (br_if $same (i32.eq (local.get $v) (i32.and (i32.load (call $addr (local.get $table) (local.get $i))) (i32.const 31))))))
      (if (local.get $v) (then
        (call $lengthCode (local.get $v))
        (local.set $n (i32.sub (local.get $n) (i32.const 1)))))
      (block $done (loop $emit
        (br_if $done (i32.eqz (local.get $n)))
        (local.set $chunk (i32.const 1))
        (if (i32.and (i32.eqz (local.get $v)) (i32.ge_u (local.get $n) (i32.const 11))) (then
          (local.set $chunk (select (local.get $n) (i32.const 138) (i32.lt_u (local.get $n) (i32.const 138))))
          (call $put (i32.const 31) (i32.const 5))
          (call $put (i32.sub (local.get $chunk) (i32.const 11)) (i32.const 7)))
        (else (if (i32.and (i32.ne (local.get $v) (i32.const 0)) (i32.ge_u (local.get $n) (i32.const 3))) (then
          (local.set $chunk (select (local.get $n) (i32.const 6) (i32.lt_u (local.get $n) (i32.const 6))))
          (call $put (i32.const 15) (i32.const 5))
          (call $put (i32.sub (local.get $chunk) (i32.const 3)) (i32.const 2)))
        (else (call $lengthCode (local.get $v))))))
        (local.set $n (i32.sub (local.get $n) (local.get $chunk))) (br $emit)))
      (br_if $runs (i32.lt_u (local.get $i) (local.get $count)))))

  (func $tree (param $base i32) (param $count i32)
    (call $buildCodes (local.get $base) (local.get $count) (i32.const 1)))

  (func $buildCodes (param $base i32) (param $count i32) (param $vp8l i32)
    (local $i i32) (local $a i32) (local $b i32) (local $node i32)
    (local $freq i32) (local $shift i32) (local $depth i32) (local $max i32)
    (local $first i32) (local $last i32) (local $p i32) (local $code i32) (local $size i32)
    ;; Heap indices stop before the parent table at byte 1216. The same
    ;; workspace holds the literal and distance alphabets of both formats.
    (if (i32.gt_u (i32.sub (local.get $count) (i32.const 1)) (i32.const 302)) (then unreachable))
    (call $webpSpan (local.get $base) (i32.shl (local.get $count) (i32.const 2)))
    ;; Retry with downscaled frequencies in the rare case depth exceeds 15.
    (loop $build
      (local.set $size (i32.const 0))
      (local.set $i (i32.const 0))
      (loop $leaves
        (if (local.tee $freq (i32.load (call $addr (local.get $base) (local.get $i)))) (then
          (if (i32.eqz (local.get $size)) (then (local.set $first (local.get $i))))
          (local.set $last (local.get $i))
          (local.set $freq (i32.shr_u (local.get $freq) (local.get $shift)))
          (call $push (local.tee $size (i32.add (local.get $size) (i32.const 1)))
            (i32.or (i32.shl (select (local.get $freq) (i32.const 1) (local.get $freq)) (i32.const 10)) (local.get $i)))))
        (br_if $leaves (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (local.get $count))))
      (if (i32.ge_u (local.get $last) (local.get $count)) (then unreachable))
      (if (i32.le_u (local.get $size) (i32.const 1)) (then
        (if (local.get $vp8l) (then (call $one (local.get $last))))
        (i32.store (call $addr (local.get $base) (local.get $last)) (i32.eqz (local.get $vp8l)))
        (return)))
      (if (i32.and (local.get $vp8l) (i32.and (i32.eq (local.get $size) (i32.const 2)) (i32.lt_u (local.get $last) (i32.const 256)))) (then
        (call $put (i32.const 7) (i32.const 3))
        (call $put (local.get $first) (i32.const 8)) (call $put (local.get $last) (i32.const 8))
        ;; The entry guard gives 1 <= count <= 303. The leaves loop starts
        ;; at zero and re-enters only for i < count. Its only assignment to
        ;; first copies i, so both the initial zero and a value retained
        ;; across retries index a full word in the same count-word span.
        (i32.store (call $addr (local.get $base) (local.get $first)) (i32.const 1))
        (i32.store (call $addr (local.get $base) (local.get $last)) (i32.const 33)) (return)))
      (local.set $node (local.get $count))
      (loop $merge
        ;; Pop the minimum, then replace the second minimum with their
        ;; parent in place. The packed key orders ties by node number.
        (local.set $a (i32.load (global.get $huffMinimum)))
        (local.set $b (i32.load (call $addr (global.get $huffHeap) (local.get $size))))
        (local.set $size (i32.sub (local.get $size) (i32.const 1)))
        (call $sift (local.get $size) (local.get $b))
        (local.set $b (i32.load (global.get $huffMinimum)))
        (i32.store16 (call $huffParent (i32.and (local.get $a) (i32.const 1023))) (local.get $node))
        (i32.store16 (call $huffParent (i32.and (local.get $b) (i32.const 1023))) (local.get $node))
        (call $sift (local.get $size) (i32.or (local.get $node) (i32.add (i32.and (local.get $a) (i32.const -1024)) (i32.and (local.get $b) (i32.const -1024)))))
        (local.set $node (i32.add (local.get $node) (i32.const 1)))
        (br_if $merge (i32.gt_u (local.get $size) (i32.const 1))))
      ;; Parents were allocated after both children. Replace links by depths.
      (local.set $i (i32.sub (local.get $node) (i32.const 1)))
      (i32.store16 (call $huffParent (local.get $i)) (i32.const 0))
      (local.set $max (i32.const 0))
      (loop $depths
        (local.set $i (i32.sub (local.get $i) (i32.const 1)))
        ;; Only leaves have frequencies. Internal nodes live exclusively
        ;; in the parent table and must not index the caller's histogram.
        (if (if (result i32) (i32.lt_u (local.get $i) (local.get $count))
              (then (i32.load (call $addr (local.get $base) (local.get $i))))
              (else (i32.const 1))) (then
          (local.set $p (call $huffParent (local.get $i)))
          (local.set $a (i32.load16_u (local.get $p)))
          (if (i32.le_u (local.get $a) (local.get $i)) (then unreachable))
          (if (i32.ge_u (local.get $a) (local.get $node)) (then unreachable))
          (local.set $depth (i32.add (i32.load16_u (call $huffParent (local.get $a))) (i32.const 1)))
          (i32.store16 (local.get $p) (local.get $depth))
          (if (i32.gt_u (local.get $depth) (local.get $max)) (then (local.set $max (local.get $depth))))))
        (br_if $depths (local.get $i)))
      (local.set $shift (i32.add (local.get $shift) (i32.const 2)))
      (br_if $build (i32.gt_u (local.get $max) (i32.const 15))))
    (memory.fill (global.get $huffStarts) (i32.const 0) (i32.const 32))
    (local.set $i (i32.const 0))
    ;; The accepted tree has depths 0..15. Read the length byte
    ;; only after the full-width maximum passed the depth check.
    (loop $lengths
      (local.set $p (call $addr (local.get $base) (local.get $i)))
      (if (i32.load (local.get $p)) (then
        (local.set $depth (i32.and (i32.load8_u (call $huffParent (local.get $i))) (i32.const 15)))
        (i32.store (local.get $p) (local.get $depth))
        (local.set $a (i32.add (global.get $huffStarts) (i32.shl (local.get $depth) (i32.const 1))))
        (i32.store16 (local.get $a) (i32.add (i32.load16_u (local.get $a)) (i32.const 1)))))
      (br_if $lengths (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (local.get $count))))
    (if (local.get $vp8l) (then (call $writeLengths (local.get $base) (local.get $count))))
    (local.set $i (i32.const 0))
    (loop $starts
      (local.set $p (i32.add (global.get $huffStarts) (i32.shl (local.get $i) (i32.const 1))))
      (local.set $a (i32.load16_u (local.get $p))) (i32.store16 (local.get $p) (local.get $code))
      (local.set $code (i32.shl (i32.add (local.get $a) (local.get $code)) (i32.const 1)))
      (br_if $starts (i32.le_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (local.get $max))))
    (local.set $i (i32.const 0))
    (loop $codes
      (local.set $p (call $addr (local.get $base) (local.get $i)))
      (if (local.tee $depth (i32.and (i32.load8_u (local.get $p)) (i32.const 15))) (then
        (local.set $a (i32.add (global.get $huffStarts) (i32.shl (local.get $depth) (i32.const 1))))
        (local.set $code (i32.load16_u (local.get $a)))
        (i32.store16 (local.get $a) (i32.add (local.get $code) (i32.const 1)))
        (i32.store (local.get $p) (i32.or (local.get $depth) (i32.shl (call $reverse (local.get $code) (local.get $depth)) (i32.const 5))))))
      (br_if $codes (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (local.get $count)))))
