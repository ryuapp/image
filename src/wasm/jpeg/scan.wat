  ;; Reset Huffman scan state at SOS.
  (global $jpegPrecision (mut i32) (i32.const 8))
  (global $jp (mut i32) (i32.const 0))
  (global $jEnd (mut i32) (i32.const 0))
  (global $jLeft (mut i32) (i32.const 0))
  (global $jWord (mut i64) (i64.const 0))
  (global $jEob (mut i32) (i32.const 0))

  (func $jByte (result i32)
    (local $p i32)
    (local.set $p (global.get $jp))
    (if (i32.ge_u (local.get $p) (global.get $jEnd)) (then unreachable))
    (global.set $jp (i32.add (local.get $p) (i32.const 1)))
    (i32.load8_u (local.get $p)))

  ;; Fill a right-aligned reservoir without consuming a marker. The next
  ;; Huffman code fits in 16 bits; use the rest for coefficient data.
  (func $jFill
    (local $p i32) (local $b i32) (local $word i64) (local $left i32)
    (local $bytes v128)
    (local.set $p (global.get $jp))
    (local.set $word (global.get $jWord))
    (local.set $left (global.get $jLeft))
    ;; Refill four contiguous entropy bytes at once. Leave any group
    ;; containing 0xff to the stuffing and marker logic below.
    (if (i32.and (i32.le_u (local.get $left) (i32.const 32))
          (i32.le_u (i32.add (local.get $p) (i32.const 4)) (global.get $jEnd))) (then
      (local.set $bytes (v128.load32_zero (local.get $p)))
      (if (i32.eqz (v128.any_true (i8x16.eq (local.get $bytes) (i8x16.splat (i32.const -1))))) (then
        (global.set $jWord (i64.or (i64.shl (local.get $word) (i64.const 32))
          (i64x2.extract_lane 0 (i8x16.shuffle 3 2 1 0 4 5 6 7 8 9 10 11 12 13 14 15
            (local.get $bytes) (local.get $bytes)))))
        (global.set $jp (i32.add (local.get $p) (i32.const 4)))
        (global.set $jLeft (i32.add (local.get $left) (i32.const 32)))
        (return)))))
    (block $done (loop $byte
      (br_if $done (i32.ge_u (local.get $p) (global.get $jEnd)))
      (local.set $b (i32.load8_u (local.get $p)))
      (if (i32.eq (local.get $b) (i32.const 255)) (then
        (br_if $done (i32.ge_u (i32.add (local.get $p) (i32.const 1)) (global.get $jEnd)))
        (br_if $done (i32.load8_u offset=1 (local.get $p)))
        (local.set $p (i32.add (local.get $p) (i32.const 1)))))
      (local.set $p (i32.add (local.get $p) (i32.const 1)))
      (local.set $word (i64.or (i64.shl (local.get $word) (i64.const 8)) (i64.extend_i32_u (local.get $b))))
      (br_if $byte (i32.le_u (local.tee $left (i32.add (local.get $left) (i32.const 8))) (i32.const 56)))))
    (global.set $jp (local.get $p))
    (global.set $jWord (local.get $word))
    (global.set $jLeft (local.get $left)))

  (func $jBits (param $n i32) (result i32)
    (if (i32.lt_u (global.get $jLeft) (local.get $n)) (then
      (call $jFill)
      (if (i32.lt_u (global.get $jLeft) (local.get $n)) (then unreachable))))
    (global.set $jLeft (i32.sub (global.get $jLeft) (local.get $n)))
    (i32.and (i32.wrap_i64 (i64.shr_u (global.get $jWord) (i64.extend_i32_u (global.get $jLeft))))
      (i32.sub (i32.shl (i32.const 1) (local.get $n)) (i32.const 1))))

  (func $jSymbol (param $index i32) (result i32)
    (local $table i32)
    (local $code i32) (local $p i32) (local $word i32) (local $entry i32) (local $n i32) (local $bits i32) (local $v i32) (local $range i32)
    ;; The descriptor selects one of the eight Huffman tables in the
    ;; decoder workspace. Bound the lookup and the long-code fallback.
    (if (i32.gt_u (local.get $index) (i32.const 7)) (then unreachable))
    (local.set $table (i32.mul (local.get $index) (i32.const 2560)))
    (if (i32.lt_u (global.get $jLeft) (i32.const 31)) (then (call $jFill)))
    (local.set $word (i32.wrap_i64 (i64.shr_u (i64.shl (global.get $jWord)
      (i64.extend_i32_u (i32.sub (i32.const 64) (global.get $jLeft)))) (i64.const 32))))
    (local.set $entry (call $jpeg.jpegDecoders.i32.load16_u.400 (i32.add (local.get $table)
      (i32.shl (i32.shr_u (local.get $word) (i32.const 22)) (i32.const 1)))))
    (local.set $n (i32.and (local.get $entry) (i32.const 255)))
    (if (i32.eqz (local.get $entry)) (then
      (local.set $n (i32.const 11))
      (block $found (loop $length
        (local.set $p (i32.add (local.get $table) (i32.shl (local.get $n) (i32.const 2))))
        (local.set $code (i32.shr_u (local.get $word) (i32.sub (i32.const 32) (local.get $n))))
        (br_if $found (i32.lt_u (local.get $code) (call $jpeg.jpegDecoders.i32.load (local.get $p))))
        (br_if $length (i32.le_u (local.tee $n (i32.add (local.get $n) (i32.const 1))) (i32.const 16)))
        unreachable))
      (local.set $code (i32.add (local.get $code) (call $jpeg.jpegDecoders.i32.load.68 (local.get $p))))
      (if (i32.ge_u (local.get $code) (i32.const 256)) (then unreachable))
      (local.set $entry (i32.shl (call $jpeg.jpegDecoders.i32.load8_u.136 (i32.add (local.get $table) (local.get $code))) (i32.const 8)))
      (local.set $n (i32.add (local.get $n) (i32.and (i32.shr_u (local.get $entry) (i32.const 8)) (i32.const 15))))))
    ;; A symbol and its magnitude occupy at most 16 + 15 bits.
    ;; At a marker the lookahead is padded, so check the actual length.
    (local.set $bits (i32.and (i32.shr_u (local.get $entry) (i32.const 8)) (i32.const 15)))
    (if (i32.lt_u (global.get $jLeft) (local.get $n)) (then unreachable))
    (global.set $jLeft (i32.sub (global.get $jLeft) (local.get $n)))
    (local.set $range (i32.shl (i32.const 1) (local.get $bits)))
    (local.set $v (i32.and (i32.shr_u (local.get $word) (i32.sub (i32.const 32) (local.get $n)))
      (i32.sub (local.get $range) (i32.const 1))))
    (i32.or (i32.shl (i32.and (local.get $entry) (i32.const 65280)) (i32.const 8))
      (i32.and (i32.const 65535)
        (select (i32.sub (i32.add (local.get $v) (i32.const 1)) (local.get $range)) (local.get $v)
          (i32.lt_u (i32.shl (local.get $v) (i32.const 1)) (local.get $range))))))

  (func $jSpan (param $p i32) (param $bytes i32)
    (call $requireSpan (local.get $p) (local.get $bytes) (i32.shl (memory.size) (i32.const 16))))

  (func $jCoeff (param $base i32) (param $k i32) (result i32)
    (local $index i32)
    (local.set $index (call $jpeg.dctOrder.i32.load8_u (local.get $k)))
    (if (i32.ge_u (local.get $index) (i32.const 64)) (then unreachable))
    (i32.add (local.get $base) (i32.shl (local.get $index) (i32.const 1))))

  (func $jBlock (param $c i32) (param $base i32) (param $start i32) (param $end i32)
    (param $high i32) (param $low i32)
    (local $k i32) (local $p i32) (local $v i32) (local $step i32)
    (local $symbol i32) (local $run i32) (local $bits i32) (local $fresh i32)
    (call $jSpan (local.get $base) (i32.const 128))
    (local.set $step (i32.shl (i32.const 1) (local.get $low)))
    (local.set $k (local.get $start))
    (if (i32.eqz (local.get $start)) (then
      (if (local.get $high)
        (then (i32.store16 (local.get $base) (i32.or (i32.load16_u (local.get $base))
          (i32.shl (call $jBits (i32.const 1)) (local.get $low)))))
        (else
          (local.set $symbol (call $jSymbol (i32.load offset=16 (local.get $c))))
          (local.set $bits (i32.shr_u (local.get $symbol) (i32.const 16)))
          (if (i32.gt_u (local.get $bits) (i32.add (global.get $jpegPrecision) (i32.const 3))) (then unreachable))
          (local.set $v (i32.add (i32.load offset=24 (local.get $c)) (i32.extend16_s (local.get $symbol))))
          (i32.store offset=24 (local.get $c) (local.get $v))
          (i32.store16 (local.get $base) (i32.shl (local.get $v) (local.get $low)))))
      (if (i32.eqz (local.get $end)) (then return))
      (local.set $k (i32.const 1))))
    ;; Initial scans count every coefficient in a run. Refinement
    ;; scans below must instead consume correction bits for occupied slots.
    (if (i32.eqz (local.get $high)) (then
      (if (global.get $jEob) (then
        (global.set $jEob (i32.sub (global.get $jEob) (i32.const 1))) (return)))
      (local.set $p (i32.load offset=20 (local.get $c)))
      (loop $initial
        (local.set $symbol (call $jSymbol (local.get $p)))
        (local.set $run (i32.shr_u (local.get $symbol) (i32.const 20)))
        (local.set $bits (i32.and (i32.shr_u (local.get $symbol) (i32.const 16)) (i32.const 15)))
        (if (local.get $bits)
          (then
            (local.set $k (i32.add (local.get $k) (local.get $run)))
            (if (i32.or (i32.gt_u (local.get $k) (local.get $end))
              (i32.gt_u (local.get $bits) (i32.add (global.get $jpegPrecision) (i32.const 2)))) (then unreachable))
            (i32.store16 (call $jCoeff (local.get $base) (local.get $k)) (i32.shl (local.get $symbol) (local.get $low)))
            (local.set $k (i32.add (local.get $k) (i32.const 1))))
          (else
            (if (i32.ne (local.get $run) (i32.const 15)) (then
              (if (local.get $run) (then
                (if (i32.eqz (local.get $start)) (then unreachable))
                (global.set $jEob (i32.add (i32.sub (i32.shl (i32.const 1) (local.get $run)) (i32.const 1))
                  (call $jBits (local.get $run))))))
              (return)))
            (local.set $k (i32.add (local.get $k) (i32.const 16)))
            (if (i32.gt_u (local.get $k) (i32.add (local.get $end) (i32.const 1))) (then unreachable))))
        (br_if $initial (i32.le_u (local.get $k) (local.get $end))))
      (return)))
    (loop $ac
      (if (i32.eqz (global.get $jEob)) (then
        (local.set $symbol (call $jSymbol (i32.load offset=20 (local.get $c))))
        (local.set $run (i32.shr_u (local.get $symbol) (i32.const 20)))
        (local.set $bits (i32.and (i32.shr_u (local.get $symbol) (i32.const 16)) (i32.const 15)))
        (if (i32.gt_u (local.get $bits) (i32.const 1)) (then unreachable))
        (if (local.get $bits)
          (then (local.set $fresh (i32.shl (i32.extend16_s (local.get $symbol)) (local.get $low))))
          (else (if (i32.eq (local.get $run) (i32.const 15))
            (then (local.set $run (i32.const 16)))
            (else
              (if (i32.and (i32.eqz (local.get $start)) (i32.ne (local.get $run) (i32.const 0))) (then unreachable))
              (global.set $jEob (i32.add (i32.shl (i32.const 1) (local.get $run)) (call $jBits (local.get $run))))))))))
      ;; Refinement runs count only zeroes. Existing terms also take
      ;; correction bits during every block covered by an EOB run.
      (block $stop (loop $skip
        (br_if $stop (i32.gt_u (local.get $k) (local.get $end)))
        (local.set $p (call $jCoeff (local.get $base) (local.get $k)))
        (local.set $v (i32.load16_s (local.get $p)))
        (if (local.get $v)
          (then (if (call $jBits (i32.const 1)) (then
            (i32.store16 (local.get $p) (i32.add (local.get $v) (select (local.get $step)
              (i32.sub (i32.const 0) (local.get $step)) (i32.gt_s (local.get $v) (i32.const 0))))))))
          (else (if (i32.eqz (global.get $jEob)) (then
            (br_if $stop (i32.eqz (local.get $run)))
            (local.set $run (i32.sub (local.get $run) (i32.const 1)))))))
        (local.set $k (i32.add (local.get $k) (i32.const 1)))
        (br_if $skip (i32.or (global.get $jEob) (i32.or (local.get $run) (local.get $bits))))))
      (if (i32.eqz (global.get $jEob)) (then (if (local.get $run) (then unreachable))))
      (if (global.get $jEob) (then
        (global.set $jEob (i32.sub (global.get $jEob) (i32.const 1))) (return)))
      (if (local.get $bits) (then
        (if (i32.gt_u (local.get $k) (local.get $end)) (then unreachable))
        (i32.store16 (call $jCoeff (local.get $base) (local.get $k)) (local.get $fresh))
        (local.set $k (i32.add (local.get $k) (i32.const 1)))))
      (br_if $ac (i32.le_u (local.get $k) (local.get $end))))
    (if (i32.gt_u (local.get $k) (i32.add (local.get $end) (i32.const 1))) (then unreachable)))

  ;; Each scan component at 4096 + 32*i contains coefficients, stride
  ;; in blocks, sampling factors, DC/AC table pointers and DC predictor.
  ;; Checkpoint only between MCUs. DC predictors live in the descriptors,
  ;; the entropy reservoir and progressive EOB run remain in globals.
  (global $jMcu (mut i32) (i32.const 0))
  (global $jRestart (mut i32) (i32.const 0))
  (func $jpegScan (export "jpegScan") (param $pos i32) (param $size i32) (param $cols i32) (param $rows i32)
    (param $count i32) (param $interval i32) (param $start i32) (param $end i32) (param $high i32) (param $low i32) (param $precision i32)
    (param $resume i32) (param $more i32) (result i32)
    (local $m i32) (local $rst i32) (local $marker i32) (local $reset i32) (local $c i32)
    (local $nx i32) (local $ny i32) (local $i i32) (local $j i32) (local $block i32)
    (if (i32.gt_u (i32.sub (local.get $count) (i32.const 1)) (i32.const 3)) (then unreachable))
    (if (i32.gt_u (local.get $end) (i32.const 63)) (then unreachable))
    (if (i32.gt_u (local.get $start) (local.get $end)) (then unreachable))
    (global.set $jpegPrecision (local.get $precision))
    (if (i32.gt_u (local.get $pos) (local.get $size)) (then unreachable))
    (call $jSpan (global.get $input) (local.get $size))
    (global.set $jp (i32.add (global.get $input) (local.get $pos)))
    (global.set $jEnd (i32.add (global.get $input) (local.get $size)))
    (if (local.get $resume)
      (then (local.set $m (global.get $jMcu)) (local.set $rst (global.get $jRestart)))
      (else (global.set $jLeft (i32.const 0)) (global.set $jEob (i32.const 0))))
    (loop $mcu
      ;; Ten blocks of 64 symbols, including byte stuffing and lookahead.
      (if (i32.and (local.get $more)
          (i32.lt_u (i32.sub (global.get $jEnd) (global.get $jp)) (i32.const 8192))) (then
        (global.set $jMcu (local.get $m)) (global.set $jRestart (local.get $rst))
        (return (i32.xor (i32.sub (global.get $jp) (global.get $input)) (i32.const -1)))))
      (local.set $reset (i32.eqz (local.get $m)))
      (if (local.get $interval) (then
        (if (i32.and (i32.ne (local.get $m) (i32.const 0))
          (i32.eqz (i32.rem_u (local.get $m) (local.get $interval)))) (then
          (if (global.get $jEob) (then unreachable))
          (if (i32.ge_u (global.get $jLeft) (i32.const 8)) (then unreachable))
          (global.set $jLeft (i32.const 0))
          (if (i32.ne (call $jByte) (i32.const 255)) (then unreachable))
          (loop $padding (br_if $padding (i32.eq (local.tee $marker (call $jByte)) (i32.const 255))))
          (if (i32.ne (local.get $marker) (i32.add (i32.const 208) (i32.and (local.get $rst) (i32.const 7)))) (then unreachable))
          (local.set $rst (i32.add (local.get $rst) (i32.const 1)))
          (local.set $reset (i32.const 1))))))
      (local.set $c (global.get $jpegScanPlanes))
      (loop $component
        (if (local.get $reset) (then (i32.store offset=24 (local.get $c) (i32.const 0))))
        (local.set $nx (i32.load offset=8 (local.get $c)))
        (local.set $ny (i32.load offset=12 (local.get $c)))
        (local.set $j (i32.const 0))
        (loop $row
          (local.set $block (i32.add
            (i32.mul (i32.add (i32.mul (i32.sub (i32.div_u (local.get $m) (local.get $cols)) (global.get $jOrigin)) (local.get $ny)) (local.get $j))
              (i32.load offset=4 (local.get $c)))
            (i32.mul (i32.rem_u (local.get $m) (local.get $cols)) (local.get $nx))))
          (local.set $i (i32.const 0))
          (loop $column
            (call $jBlock (local.get $c) (i32.add (i32.load (local.get $c))
              (i32.shl (i32.add (local.get $block) (local.get $i)) (i32.const 7)))
              (local.get $start) (local.get $end) (local.get $high) (local.get $low))
            (br_if $column (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (local.get $nx))))
          (br_if $row (i32.lt_u (local.tee $j (i32.add (local.get $j) (i32.const 1))) (local.get $ny))))
        (local.set $c (i32.add (local.get $c) (i32.const 32)))
        (br_if $component (i32.lt_u (local.get $c) (i32.add (global.get $jpegScanPlanes) (i32.shl (local.get $count) (i32.const 5))))))
      (br_if $mcu (i32.lt_u (local.tee $m (i32.add (local.get $m) (i32.const 1))) (i32.mul (local.get $cols) (local.get $rows)))))
    (if (global.get $jPartial) (then
      (global.set $jMcu (local.get $m))
      (global.set $jRestart (local.get $rst))
      (return (i32.sub (global.get $jp) (global.get $input)))))
    (if (global.get $jEob) (then unreachable))
    (if (i32.ge_u (global.get $jLeft) (i32.const 8)) (then unreachable))
    (i32.sub (global.get $jp) (global.get $input)))
