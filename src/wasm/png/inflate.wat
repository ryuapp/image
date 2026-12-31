  ;; Leave the first cache line for staged input headers. Both tables
  ;; fit before the code lengths and retain cache-line alignment.

  ;; Count bits relative to the current input. The window can move
  ;; without rebasing the bit cursor or its lookahead thresholds.
  (global $zBit (mut i32) (i32.const 0))
  (global $zLimit (mut i32) (i32.const 0))
  (global $zBytes (mut i32) (i32.const 0))
  (data $zOrder "\10\11\12\00\08\07\09\06\0a\05\0b\04\0c\03\0d\02\0e\01\0f")

  ;; Unaligned reads can peek into the four Adler bytes. Only bits
  ;; before the trailer may be consumed.
  (func $zPeek (param $p i32) (result i32)
    (local $byte i32)
    (local.set $byte (i32.shr_u (local.get $p) (i32.const 3)))
    ;; The complete lookahead word must fit this refill. Its trailer
    ;; is readable even though zLimit excludes it from consumed bits.
    (if (i32.gt_u (i32.add (local.get $byte) (i32.const 4)) (global.get $zBytes)) (then unreachable))
    (i32.shr_u (i32.load (i32.add (global.get $zInput) (local.get $byte))) (i32.and (local.get $p) (i32.const 7))))
  (func $zTake (param $n i32) (result i32)
    (local $v i32)
    (local.set $v (call $zPeek (global.get $zBit)))
    (global.set $zBit (i32.add (global.get $zBit) (local.get $n)))
    (if (i32.gt_u (global.get $zBit) (global.get $zLimit)) (then unreachable))
    (i32.and (local.get $v) (i32.sub (i32.shl (i32.const 1) (local.get $n)) (i32.const 1))))

  ;; Tables store (symbol << 4) | length. A zero primary entry points
  ;; to the corresponding 15-bit lookup, only used for complete trees.
  ;;
  ;; Index bounds in both instances of this routine follow from zTables.
  ;; Fixed lengths are 5..9. The first dynamic tree uses zeroes and
  ;; three-bit values. In the next two trees each run is a value below
  ;; 16, a repeat of the preceding value (never the first run), or zero.
  ;; The runs cover exactly lit + dist bytes. The scratch tables below
  ;; are disjoint from zLengths and no allocation changes during the call.
  ;; Each alphabet has at most 288 symbols. Keep the canonical sum
  ;; full width until validation. Only an accepted tree consumes the
  ;; saved starts, whose exclusive upper bound is at most 2^15.
  (func $zTree (param $base i32) (param $lens i32) (param $count i32)
    (local $i i32) (local $p i32) (local $code i32) (local $n i32) (local $lengthBits i32)
    (local $long i32) (local $step i32) (local $v i32) (local $table i32) (local $packed i32)
    (local.set $long (i32.add (global.get $zLong) (local.get $base)))
    (local.set $table (i32.add (global.get $zPrimary) (i32.shr_u (local.get $base) (i32.const 5))))
    (if (local.get $base) (then (memory.fill (global.get $zDistances) (i32.const 0) (i32.const 4096))))
    (memory.fill (local.get $table) (i32.const 0) (i32.const 2048))
    (memory.fill (global.get $zCounts) (i32.const 0) (i32.const 32))
    (loop $hist
      (local.set $n (i32.and (i32.load8_u (i32.add (local.get $lens) (local.get $i))) (i32.const 15)))
      ;; Any bit above the low bit rules out a singleton alphabet.
      (local.set $lengthBits (i32.or (local.get $lengthBits) (local.get $n)))
      (local.set $p (i32.shl (local.get $n) (i32.const 1)))
      (call $png.zCounts.i32.store16 (local.get $p) (i32.add (call $png.zCounts.i32.load16_u (local.get $p)) (i32.const 1)))
      (br_if $hist (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (local.get $count))))
    (local.set $i (i32.const 2))
    (loop $canonical
      (local.set $code (i32.shl (local.get $code) (i32.const 1)))
      (call $png.zNextCode.i32.store16 (local.get $i) (local.get $code))
      (local.set $code (i32.add (local.get $code) (call $png.zCounts.i32.load16_u (local.get $i))))
      (br_if $canonical (i32.le_u (local.tee $i (i32.add (local.get $i) (i32.const 2))) (i32.const 30))))
    ;; The code-length alphabet must be complete. A literal or distance
    ;; alphabet may have a single one-bit code (or no distance symbols).
    (if (i32.ne (local.get $code) (i32.const 32768)) (then
      (if (i32.and (i32.eqz (local.get $base)) (i32.eq (local.get $count) (i32.const 19))) (then unreachable))
      (if (i32.or (i32.gt_u (local.get $lengthBits) (i32.const 1)) (i32.gt_u (local.get $code) (i32.const 32768))) (then unreachable))
      (memory.fill (local.get $long) (i32.const 0) (i32.const 65536))))
    (local.set $i (i32.const 0))
    (loop $sym
      (local.set $n (i32.and (i32.load8_u (i32.add (local.get $lens) (local.get $i))) (i32.const 15)))
      (if (local.get $n) (then
        (local.set $p (i32.shl (local.get $n) (i32.const 1)))
        (local.set $code (call $png.zNextCode.i32.load16_u (local.get $p)))
        (call $png.zNextCode.i32.store16 (local.get $p) (i32.add (local.get $code) (i32.const 1)))
        (local.set $step (i32.shl (i32.const 2) (local.get $n)))
        (local.set $v (i32.or (i32.shl (local.get $i) (i32.const 4)) (local.get $n)))
        ;; Keep the bit-reversed slot relative to the selected alphabet.
        ;; Long codes index 15 bits. Short codes use the same 10 bits
        ;; for the primary table and its packed distance companion.
        (if (i32.gt_u (local.get $n) (i32.const 10))
          (then
            (local.set $p (i32.shl (call $reverse (local.get $code) (local.get $n)) (i32.const 1)))
            (loop $long
              (i32.store16 (i32.add (local.get $long) (local.get $p)) (local.get $v))
              (br_if $long (i32.lt_u (local.tee $p (i32.add (local.get $p) (local.get $step))) (i32.const 65536)))))
          (else
            (local.set $p (i32.shl (call $reverse (local.get $code) (local.get $n)) (i32.const 1)))
            (if (local.get $base)
              (then
                (local.set $packed (call $zDistance (local.get $i) (local.get $n)))
                (loop $distances
                  (i32.store16 (i32.add (local.get $table) (local.get $p)) (local.get $v))
                  (call $png.zDistances.i32.store (i32.shl (local.get $p) (i32.const 1)) (local.get $packed))
                  (br_if $distances (i32.lt_u (local.tee $p (i32.add (local.get $p) (local.get $step))) (i32.const 2048)))))
              (else
                (loop $literals
                  (i32.store16 (i32.add (local.get $table) (local.get $p)) (local.get $v))
                  (br_if $literals (i32.lt_u (local.tee $p (i32.add (local.get $p) (local.get $step))) (i32.const 2048))))))))))
      (br_if $sym (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (local.get $count)))))

  (func $zLookup (param $base i32) (param $word i32) (result i32)
    (local $v i32)
    (local.set $v (call $png.zPrimary.i32.load16_u (i32.add (i32.shr_u (local.get $base) (i32.const 5))
      (i32.shl (i32.and (local.get $word) (i32.const 1023)) (i32.const 1)))))
    (if (i32.eqz (local.get $v)) (then
      (local.set $v (call $png.zLong.i32.load16_u (i32.add (local.get $base)
        (i32.shl (i32.and (local.get $word) (i32.const 32767)) (i32.const 1)))))
      (if (i32.eqz (local.get $v)) (then unreachable))))
    (local.get $v))

  (func $zSymbol (param $base i32) (result i32)
    (local $v i32)
    (local.set $v (call $zLookup (local.get $base) (call $zPeek (global.get $zBit))))
    (global.set $zBit (i32.add (global.get $zBit) (i32.and (local.get $v) (i32.const 15))))
    (if (i32.gt_u (global.get $zBit) (global.get $zLimit)) (then unreachable))
    (i32.shr_u (local.get $v) (i32.const 4)))

  ;; Packed entries consume 1..15 bits. Bit 31 tags literals, bit 30
  ;; adds a second byte. A nonzero upper half on a match supplies its
  ;; distance base (at most 24577), bits 10..13 the extra distance width
  ;; and bits 4..7 the length minus two. Other entries use zTree format.
  (func $zCombine (param $v i32) (param $bits i32) (param $n i32) (result i32)
    (local $d i32) (local $w i32)
    (local.set $d (call $png.zDistances.i32.load (i32.shl (local.get $bits) (i32.const 2))))
    (local.set $w (i32.and (i32.shr_u (local.get $d) (i32.const 5)) (i32.const 31)))
    (select (i32.or (i32.and (local.get $d) (i32.const 0xfffffc00))
              (i32.add (i32.and (local.get $v) (i32.const 255)) (local.get $w)))
      (local.get $v) (i32.and (i32.ne (local.get $d) (i32.const 0))
        (i32.le_u (i32.add (local.get $n) (local.get $w)) (i32.const 11)))))

  ;; A second code may use only the bits left in the 11-bit window.
  (func $zSecond (param $v i32) (param $bits i32) (param $n i32) (result i32)
    (local $b i32)
    (local.set $b (call $png.zPrimary.i32.load16_u (i32.shl (local.get $bits) (i32.const 1))))
    (i32.add (local.get $v) (select
      (i32.or (i32.const 0xc0000000) (i32.or (i32.shl (i32.and (local.get $b) (i32.const 4080)) (i32.const 8)) (i32.and (local.get $b) (i32.const 15))))
      (i32.const 0x80000000)
      (i32.and (i32.lt_u (i32.sub (local.get $b) (i32.const 1)) (i32.const 4095))
        (i32.le_u (i32.add (local.get $n) (i32.and (local.get $b) (i32.const 15))) (i32.const 11))))))

  (func $zPairs
    (local $i i32) (local $v i32) (local $b i32) (local $n i32) (local $bits i32)
    ;; Both halves share the first symbol and the low ten input bits.
    ;; Classify the symbol once, then add bit 10 for the upper half.
    (loop $pairs
      (local.set $v (call $png.zPrimary.i32.load16_u (i32.shl (local.get $i) (i32.const 1))))
      (local.set $n (i32.and (local.get $v) (i32.const 15)))
      (local.set $bits (i32.shr_u (local.get $i) (local.get $n)))
      (block $ready
        (if (i32.lt_u (i32.sub (local.get $v) (i32.const 1)) (i32.const 4095)) (then
          (local.set $b (call $zSecond (local.get $v)
            (i32.shr_u (i32.or (local.get $i) (i32.const 1024)) (local.get $n)) (local.get $n)))
          (local.set $v (call $zSecond (local.get $v) (local.get $bits) (local.get $n)))
          (br $ready)))
        ;; Only length symbols 257..264 fit without extra bits. A code
        ;; consumes at least one bit, leaving at most nine low bits
        ;; and the one extra bit for the distance table.
        (if (i32.lt_u (i32.sub (local.get $v) (i32.const 4112)) (i32.const 128)) (then
          (local.set $b (call $zCombine (local.get $v)
            (i32.or (local.get $bits) (i32.shr_u (i32.const 512) (i32.sub (local.get $n) (i32.const 1))))
            (local.get $n)))
          (local.set $v (call $zCombine (local.get $v) (local.get $bits) (local.get $n)))
          (br $ready)))
        (local.set $b (local.get $v)))
      (call $png.zPairs.i32.store (i32.shl (local.get $i) (i32.const 2)) (local.get $v))
      (call $png.zPairs.i32.store.4096 (i32.shl (local.get $i) (i32.const 2)) (local.get $b))
      (br_if $pairs (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (i32.const 1024)))))

  ;; Advance the reservoir directly with each entry, independently of
  ;; accounting for the total consumed bits. Long codes are absent from
  ;; the primary table, so consult the 15-bit table directly on a miss.
  (func $zPair (param $word i64) (result i32)
    (local $v i32) (local $bits i32)
    (local.set $bits (i32.wrap_i64 (local.get $word)))
    (local.set $v (call $png.zPairs.i32.load (i32.shl (i32.and (local.get $bits) (i32.const 2047)) (i32.const 2))))
    (if (i32.eqz (local.get $v)) (then
      (local.set $v (call $png.zLong.i32.load16_u (i32.shl (i32.and (local.get $bits) (i32.const 32767)) (i32.const 1))))
      (if (i32.eqz (local.get $v)) (then unreachable))
      (local.set $v (i32.or (local.get $v) (i32.shl (i32.lt_u (local.get $v) (i32.const 4096)) (i32.const 31))))))
    (local.get $v))

  ;; A primary distance and its extra bits fit in a single unaligned
  ;; 32-bit peek (10 + 13 + 7 <= 32). Pack base, extra width, prefix
  ;; width and total consumption. Zero selects a long or invalid code.
  (func $zDistance (param $sym i32) (param $width i32) (result i32)
    (local $n i32) (local $base i32)
    (if (i32.ge_u (local.get $sym) (i32.const 30)) (then (return (i32.const 0))))
    (local.set $n (select (i32.sub (i32.shr_u (local.get $sym) (i32.const 1)) (i32.const 1))
      (i32.const 0) (i32.ge_u (local.get $sym) (i32.const 4))))
    (local.set $base (select
      (i32.shl (i32.or (i32.const 2) (i32.and (local.get $sym) (i32.const 1))) (local.get $n))
      (local.get $sym) (local.get $n)))
    ;; bits 0..4 = width+n, 5..9 = width, 10..13 = n.
    (i32.or (i32.shl (i32.add (local.get $base) (i32.const 1)) (i32.const 16))
      (i32.add (i32.mul (local.get $width) (i32.const 33)) (i32.mul (local.get $n) (i32.const 1025)))))

  (func $zTables (param $type i32)
    (local $lit i32) (local $dist i32) (local $n i32) (local $i i32)
    (local $v i32) (local $len i32) (local $prev i32)
    (if (i32.eq (local.get $type) (i32.const 1))
      (then
        (memory.fill (global.get $zLengths) (i32.const 8) (i32.const 144))
        (memory.fill (i32.add (global.get $zLengths) (i32.const 144)) (i32.const 9) (i32.const 112))
        (memory.fill (i32.add (global.get $zLengths) (i32.const 256)) (i32.const 7) (i32.const 24))
        (memory.fill (i32.add (global.get $zLengths) (i32.const 280)) (i32.const 8) (i32.const 8))
        (memory.fill (i32.add (global.get $zLengths) (i32.const 288)) (i32.const 5) (i32.const 32))
        (local.set $lit (i32.const 288)) (local.set $dist (i32.const 32)))
      (else
        (if (i32.ne (local.get $type) (i32.const 2)) (then unreachable))
        (local.set $lit (i32.add (call $zTake (i32.const 5)) (i32.const 257)))
        (local.set $dist (i32.add (call $zTake (i32.const 5)) (i32.const 1)))
        (if (i32.or (i32.gt_u (local.get $lit) (i32.const 286)) (i32.gt_u (local.get $dist) (i32.const 30))) (then unreachable))
        (local.set $n (i32.add (call $zTake (i32.const 4)) (i32.const 4)))
        (memory.fill (global.get $zLengths) (i32.const 0) (i32.const 19))
        (loop $header
          (call $png.zLengths.i32.store8 (call $png.zPermutation.i32.load8_u (local.get $i)) (call $zTake (i32.const 3)))
          (br_if $header (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (local.get $n))))
        (call $zTree (i32.const 0) (global.get $zLengths) (i32.const 19))
        (local.set $n (i32.add (local.get $lit) (local.get $dist)))
        (local.set $i (i32.const 0))
        (loop $lengths
          (local.set $v (call $zSymbol (i32.const 0)))
          (local.set $len (i32.const 1))
          (if (i32.eq (local.get $v) (i32.const 16)) (then
            (if (i32.eqz (local.get $i)) (then unreachable))
            (local.set $len (i32.add (i32.const 3) (call $zTake (i32.const 2))))
            (local.set $v (local.get $prev))))
          (if (i32.ge_u (local.get $v) (i32.const 17)) (then
            (local.set $len (if (result i32) (i32.eq (local.get $v) (i32.const 17))
              (then (i32.add (i32.const 3) (call $zTake (i32.const 3))))
              (else (i32.add (i32.const 11) (call $zTake (i32.const 7))))))
            (local.set $v (i32.const 0))))
          (if (i32.gt_u (i32.add (local.get $i) (local.get $len)) (local.get $n)) (then unreachable))
          (memory.fill (i32.add (global.get $zLengths) (local.get $i)) (local.get $v) (local.get $len))
          (local.set $prev (local.get $v))
          (br_if $lengths (i32.lt_u (local.tee $i (i32.add (local.get $i) (local.get $len))) (local.get $n))))
        (if (i32.eqz (i32.load8_u (i32.add (global.get $zLengths) (i32.const 256)))) (then unreachable))))
    (call $zTree (i32.const 0) (global.get $zLengths) (local.get $lit))
    (call $zTree (i32.const 65536) (i32.add (global.get $zLengths) (local.get $lit)) (local.get $dist))
    (call $zPairs))

  ;; After the first two groups each successive group adds an extra bit.
  (func $zExtra (param $x i32) (param $shift i32) (result i32)
    (local $n i32) (local $group i32)
    (local.set $group (i32.shl (i32.const 1) (local.get $shift)))
    (local.set $n (i32.shr_u (local.get $x) (local.get $shift)))
    (if (i32.lt_u (local.get $n) (i32.const 2)) (then (return (local.get $x))))
    (local.set $n (i32.sub (local.get $n) (i32.const 1)))
    (i32.add (i32.shl (i32.or (local.get $group) (i32.and (local.get $x)
      (i32.sub (local.get $group) (i32.const 1)))) (local.get $n)) (call $zTake (local.get $n))))

  ;; Both contiguous and streaming callers resume this decoder. Stop at a
  ;; block boundary or a complete token so a refill never replays output.
  (global $zMode (mut i32) (i32.const 0)) ;; header, block, tokens, trailer
  (global $zLast (mut i32) (i32.const 0))
  (func $zRun (param $start i32) (param $p i32) (param $end i32)
    (param $more i32) (param $threshold i32) (param $size i32) (result i32)
    (local $batchEnd i32) (local $tokenEnd i32) (local $batchLimit i32)
    (local $type i32) (local $save i32) (local $bit i32) (local $word i64) (local $batch i32) (local $shift i32) (local $origin i32)
    (local $v i32) (local $len i32) (local $d i32) (local $q i32) (local $stop i32)
    (global.set $zBytes (local.get $size))
    ;; After a length code (15+5 bits) and a long distance code
    ;; (15 bits), 25 remaining bits keep the last four-byte peek
    ;; inside this refill even at a byte boundary. The final chunk uses the
    ;; trailer for lookahead, but still needs a bit before the trailer.
    ;; On final exhaustion zCheck requires a completed end-of-block.
    ;; Make both cutoffs exclusive. Short input leaves no complete
    ;; prefix, so a saturated bit budget has a natural zero cutoff.
    (if (local.get $more)
      (then
        (global.set $zLimit (i32.shl (local.get $size) (i32.const 3)))
        (if (i32.ge_u (global.get $zLimit) (i32.const 60)) (then
          (local.set $tokenEnd (i32.sub (global.get $zLimit) (i32.const 59))))))
      (else
        (if (i32.lt_u (local.get $size) (i32.const 4)) (then unreachable))
        (local.set $tokenEnd (i32.shl (i32.sub (local.get $size) (i32.const 4)) (i32.const 3)))
        (global.set $zLimit (local.get $tokenEnd))))
    (if (i32.ge_u (global.get $zLimit) (i32.const 105)) (then
      (local.set $batchLimit (i32.sub (global.get $zLimit) (i32.const 104)))))
    (local.set $batchEnd (select (local.get $threshold) (local.get $end) (i32.lt_u (local.get $threshold) (local.get $end))))
    (if (i32.eqz (global.get $zMode)) (then
      (if (i32.lt_u (global.get $zLimit) (i32.const 16))
        (then (return (local.get $p))))
      (memory.init $zOrder (global.get $zPermutation) (i32.const 0) (i32.const 19))
      (local.set $v (i32.load8_u (global.get $zSrc)))
      (if (i32.or (i32.ne (i32.and (local.get $v) (i32.const 15)) (i32.const 8)) (i32.gt_u (local.get $v) (i32.const 120))) (then unreachable))
      (local.set $q (i32.load8_u offset=1 (global.get $zSrc)))
      (if (i32.or (i32.and (local.get $q) (i32.const 32))
        (i32.rem_u (i32.add (i32.shl (local.get $v) (i32.const 8)) (local.get $q)) (i32.const 31))) (then unreachable))
      (global.set $zBit (i32.const 16))
      (global.set $zMode (i32.const 1))))
    (loop $block
      (local.set $save (global.get $zBit))
      (if (i32.or (i32.ge_u (local.get $p) (local.get $threshold)) (i32.eq (global.get $zMode) (i32.const 3)))
        (then (return (local.get $p))))
      (if (i32.eq (global.get $zMode) (i32.const 1)) (then
        (if (i32.and (local.get $more) (i32.lt_u (i32.sub (global.get $zLimit) (global.get $zBit)) (i32.const 42)))
          (then (return (local.get $p))))
        (global.set $zLast (call $zTake (i32.const 1)))
        (local.set $type (call $zTake (i32.const 2)))
        (if (i32.eqz (local.get $type))
          (then
            ;; LEN and NLEN are a single aligned little-endian word.
            ;; Peek once so a refill ending at NLEN needs no padding.
            (local.set $bit (i32.and (i32.add (global.get $zBit) (i32.const 7)) (i32.const -8)))
            (local.set $v (call $zPeek (local.get $bit)))
            (local.set $len (i32.and (local.get $v) (i32.const 65535)))
            (if (i32.ne (i32.xor (local.get $len) (i32.shr_u (local.get $v) (i32.const 16))) (i32.const 65535)) (then unreachable))
            (global.set $zBit (i32.add (local.get $bit) (i32.const 32)))
            (if (i32.gt_u (global.get $zBit) (global.get $zLimit)) (then unreachable))
            (if (i32.and (local.get $more) (i32.lt_u (i32.sub (global.get $zLimit) (global.get $zBit))
                (i32.shl (local.get $len) (i32.const 3))))
              (then (global.set $zBit (local.get $save)) (return (local.get $p))))
            (if (i32.gt_u (i32.add (local.get $p) (local.get $len)) (local.get $end)) (then unreachable))
            (local.set $q (i32.add (global.get $zInput) (i32.shr_u (global.get $zBit) (i32.const 3))))
            (global.set $zBit (i32.add (global.get $zBit) (i32.shl (local.get $len) (i32.const 3))))
            (if (i32.gt_u (global.get $zBit) (global.get $zLimit)) (then unreachable))
            (memory.copy (local.get $p) (local.get $q) (local.get $len))
            (local.set $p (i32.add (local.get $p) (local.get $len))))
          (else
            ;; Dynamic code lengths need at most 19*3 + 14 + 318*15 bits.
            (if (i32.and (local.get $more) (i32.eq (local.get $type) (i32.const 2)))
              (then (if (i32.lt_u (i32.sub (global.get $zLimit) (global.get $zBit)) (i32.const 5120))
                (then (global.set $zBit (local.get $save)) (return (local.get $p))))))
            (call $zTables (local.get $type))
            (global.set $zMode (i32.const 2))))))
      (if (i32.eq (global.get $zMode) (i32.const 2)) (then
        (local.set $bit (global.get $zBit))
        (block $done (loop $token
          (if (i32.or (i32.ge_u (local.get $p) (local.get $threshold))
            (i32.ge_u (local.get $bit) (local.get $tokenEnd)))
            (then (global.set $zBit (local.get $bit)) (return (local.get $p))))
          ;; Leave the full 60-bit token allowance after three 15-bit
          ;; literals. Do not read past the trailer or cross a yield point.
          (local.set $origin (i32.and (local.get $bit) (i32.const -8)))
          (local.set $shift (i32.and (local.get $bit) (i32.const 7)))
          (local.set $batch (i32.and
            (i32.lt_u (local.get $bit) (local.get $batchLimit))
            (i32.le_u (i32.add (local.get $p) (i32.const 8)) (local.get $batchEnd))))
          (local.set $word (if (result i64) (local.get $batch)
            (then (i64.load (i32.add (global.get $zInput) (i32.shr_u (local.get $bit) (i32.const 3)))))
            (else (i64.load32_u (i32.add (global.get $zInput) (i32.shr_u (local.get $bit) (i32.const 3)))))))
          (block $length
            (block $refill
              ;; Four lookups write at most eight bytes. A one-literal entry
              ;; advances by one, so the next store replaces its spare byte.
              ;; Keep the ordinary single-code reader at both boundaries.
              (if (local.get $batch) (then
                (local.set $word (i64.shr_u (local.get $word) (i64.extend_i32_u (local.get $shift))))
                (local.set $v (call $zPair (local.get $word)))
                (local.set $shift (i32.add (local.get $shift) (i32.and (local.get $v) (i32.const 15))))
                (br_if $length (i32.ge_s (local.get $v) (i32.const 0)))
                (i32.store16 (local.get $p) (i32.shr_u (local.get $v) (i32.const 4)))
                (local.set $p (i32.add (local.get $p) (i32.sub (i32.shr_u (local.get $v) (i32.const 30)) (i32.const 1))))
                (local.set $word (i64.shr_u (local.get $word) (i64.extend_i32_u (i32.and (local.get $v) (i32.const 15)))))
                (local.set $v (call $zPair (local.get $word)))
                (local.set $shift (i32.add (local.get $shift) (i32.and (local.get $v) (i32.const 15))))
                (br_if $length (i32.ge_s (local.get $v) (i32.const 0)))
                (i32.store16 (local.get $p) (i32.shr_u (local.get $v) (i32.const 4)))
                (local.set $p (i32.add (local.get $p) (i32.sub (i32.shr_u (local.get $v) (i32.const 30)) (i32.const 1))))
                (local.set $word (i64.shr_u (local.get $word) (i64.extend_i32_u (i32.and (local.get $v) (i32.const 15)))))
                (local.set $v (call $zPair (local.get $word)))
                (local.set $shift (i32.add (local.get $shift) (i32.and (local.get $v) (i32.const 15))))
                (br_if $length (i32.ge_s (local.get $v) (i32.const 0)))
                (i32.store16 (local.get $p) (i32.shr_u (local.get $v) (i32.const 4)))
                (local.set $p (i32.add (local.get $p) (i32.sub (i32.shr_u (local.get $v) (i32.const 30)) (i32.const 1))))
                ;; The last combined lookup needs 11 prefix bits and
                ;; up to 13 distance bits still in the reservoir.
                (br_if $refill (i32.gt_u (local.get $shift) (i32.const 40)))
                (local.set $word (i64.shr_u (local.get $word) (i64.extend_i32_u (i32.and (local.get $v) (i32.const 15)))))
                (local.set $v (call $zPair (local.get $word)))
                (local.set $shift (i32.add (local.get $shift) (i32.and (local.get $v) (i32.const 15))))
                (br_if $length (i32.ge_s (local.get $v) (i32.const 0)))
                (i32.store16 (local.get $p) (i32.shr_u (local.get $v) (i32.const 4)))
                (local.set $p (i32.add (local.get $p) (i32.sub (i32.shr_u (local.get $v) (i32.const 30)) (i32.const 1))))
                (br $refill)))
              (local.set $v (call $zLookup (i32.const 0)
                (i32.shr_u (i32.wrap_i64 (local.get $word)) (local.get $shift))))
              (local.set $shift (i32.add (local.get $shift) (i32.and (local.get $v) (i32.const 15))))
              (if (i32.gt_u (i32.add (local.get $origin) (local.get $shift)) (global.get $zLimit)) (then unreachable))
              (br_if $length (i32.ge_u (local.get $v) (i32.const 4096)))
              (if (i32.ge_u (local.get $p) (local.get $end)) (then unreachable))
              (i32.store8 (local.get $p) (i32.shr_u (local.get $v) (i32.const 4)))
              (local.set $p (i32.add (local.get $p) (i32.const 1))))
            (local.set $bit (i32.add (local.get $origin) (local.get $shift)))
            (br $token))
          (local.set $bit (i32.add (local.get $origin) (local.get $shift)))
          (block $copy
            (if (i32.ge_u (local.get $v) (i32.const 65536)) (then
              (local.set $len (i32.add (i32.const 2) (i32.and (i32.shr_u (local.get $v) (i32.const 4)) (i32.const 15))))
              (local.set $shift (i32.and (i32.shr_u (local.get $v) (i32.const 10)) (i32.const 15)))
              (local.set $d (i32.add (i32.shr_u (local.get $v) (i32.const 16))
                (i32.and (i32.shr_u (i32.wrap_i64 (local.get $word)) (i32.and (local.get $v) (i32.const 15)))
                  (i32.sub (i32.shl (i32.const 1) (local.get $shift)) (i32.const 1)))))
              (local.set $bit (i32.add (local.get $bit) (local.get $shift)))
              (if (i32.gt_u (local.get $bit) (global.get $zLimit)) (then unreachable))
              (br $copy)))
            (local.set $v (i32.shr_u (local.get $v) (i32.const 4)))
            (global.set $zBit (local.get $bit))
            (br_if $done (i32.eq (local.get $v) (i32.const 256)))
            (local.set $v (i32.sub (local.get $v) (i32.const 257)))
            (if (i32.gt_u (local.get $v) (i32.const 28)) (then unreachable))
            (local.set $len (if (result i32) (i32.eq (local.get $v) (i32.const 28))
              (then (i32.const 258))
              (else (i32.add (i32.const 3) (call $zExtra (local.get $v) (i32.const 2))))))
            (local.set $bit (global.get $zBit))
            (local.set $v (call $zPeek (local.get $bit)))
            (local.set $d (call $png.zDistances.i32.load (i32.shl (i32.and (local.get $v) (i32.const 1023)) (i32.const 2))))
            (if (local.get $d)
              (then
                (local.set $bit (i32.add (local.get $bit) (i32.and (local.get $d) (i32.const 31))))
                (if (i32.gt_u (local.get $bit) (global.get $zLimit)) (then unreachable))
                (local.set $d (i32.add (i32.shr_u (local.get $d) (i32.const 16))
                  (i32.and (i32.shr_u (local.get $v) (i32.shr_u (local.get $d) (i32.const 5)))
                    (i32.sub (i32.shl (i32.const 1) (i32.shr_u (local.get $d) (i32.const 10))) (i32.const 1))))))
              (else
                (local.set $d (call $zSymbol (i32.const 65536)))
                (if (i32.ge_u (local.get $d) (i32.const 30)) (then unreachable))
                (local.set $d (i32.add (i32.const 1) (call $zExtra (local.get $d) (i32.const 1))))
                (local.set $bit (global.get $zBit)))))
          (local.set $stop (i32.add (local.get $p) (local.get $len)))
          (if (i32.or (i32.gt_u (local.get $d) (i32.sub (local.get $p) (local.get $start))) (i32.gt_u (local.get $stop) (local.get $end))) (then unreachable))
          (local.set $q (i32.sub (local.get $p) (local.get $d)))
          ;; Short matches dominate filtered rows. A full word may be
          ;; copied inside the writable window if its source is already
          ;; decoded. Only len bytes are committed to history or Adler.
          (if (i32.and (i32.ge_u (local.get $d) (i32.const 8))
                (i32.le_u (i32.add (local.get $stop) (i32.const 7)) (local.get $batchEnd))) (then
            (loop $words
              (i64.store (local.get $p) (i64.load (local.get $q)))
              (local.set $q (i32.add (local.get $q) (i32.const 8)))
              (br_if $words (i32.lt_u (local.tee $p (i32.add (local.get $p) (i32.const 8))) (local.get $stop))))
            (local.set $p (local.get $stop))
            (br $token)))
          ;; Every length code represents at least three bytes. Preserve
          ;; forward copy order for distances one and two.
          (i32.store8 (local.get $p) (i32.load8_u (local.get $q)))
          (i32.store8 offset=1 (local.get $p) (i32.load8_u offset=1 (local.get $q)))
          (i32.store8 offset=2 (local.get $p) (i32.load8_u offset=2 (local.get $q)))
          (local.set $p (i32.add (local.get $p) (i32.const 3)))
          (br_if $token (i32.eq (local.get $p) (local.get $stop)))
          (local.set $q (i32.add (local.get $q) (i32.const 3)))
          (loop $match
            (i32.store8 (local.get $p) (i32.load8_u (local.get $q)))
            (local.set $q (i32.add (local.get $q) (i32.const 1)))
            (br_if $match (i32.lt_u (local.tee $p (i32.add (local.get $p) (i32.const 1))) (local.get $stop))))
          (br $token)))))
      ;; Even an empty block consumes bits. Input and output stalls
      ;; return to the caller before this completed-block boundary.
      (if (i32.le_u (global.get $zBit) (local.get $save)) (then unreachable))
      (global.set $zMode (select (i32.const 3) (i32.const 1) (global.get $zLast)))
      (br_if $block (i32.eqz (global.get $zLast))))
    (local.get $p))

  (func $zCheck
    (if (i32.ne (global.get $zMode) (i32.const 3)) (then unreachable))
    (if (i32.ne (i32.and (i32.add (global.get $zBit) (i32.const 7)) (i32.const -8)) (global.get $zLimit)) (then unreachable)))

  (func $inflate (export "inflate") (param $size i32) (param $expected i32) (result i32)
    (local $start i32) (local $end i32)
    (if (i32.or (i32.lt_u (local.get $size) (i32.const 6)) (i32.gt_u (local.get $size) (i32.const 33554432))) (then unreachable))
    (if (i32.gt_u (local.get $expected) (i32.const 50331648)) (then unreachable))
    (local.set $start (i32.add (global.get $zSrc) (local.get $size)))
    (local.set $end (i32.add (local.get $start) (local.get $expected)))
    (call $reserve (local.get $end))
    (global.set $zMode (i32.const 0))
    (if (i32.ne (call $zRun (local.get $start) (local.get $start) (local.get $end) (i32.const 0) (i32.const -1) (local.get $size))
      (local.get $end)) (then unreachable))
    (call $zCheck)
    (call $adler32 (local.get $start) (local.get $end)))

  ;; 128 KiB input window, 32 KiB history and up to 128 KiB output.
  ;; A final stored block can overshoot the 64 KiB yield point by 65534.
  (global $zKeep (export "inflateKeep") (mut i32) (i32.const 0))
  (global $zHistory (mut i32) (i32.const 0))
  (global $zSum (mut i32) (i32.const 1))

  (func $inflateStart (export "inflateStart")
    (call $reserve (global.get $profileBytes))
    (global.set $zMode (i32.const 0))
    (global.set $zBit (i32.const 0))
    (global.set $zSum (i32.const 1))
    (global.set $zKeep (i32.const 0))
    (global.set $zHistory (i32.const 0)))

  (func $inflateStep (export "inflateStep") (param $size i32) (param $final i32) (result i32)
    (local $end i32) (local $p i32) (local $pos i32) (local $n i32)
    (if (i32.or (i32.gt_u (local.get $size) (i32.const 131072))
        (i32.lt_u (local.get $size) (global.get $zKeep))) (then unreachable))
    (local.set $p (call $zRun (i32.sub (global.get $zOut) (global.get $zHistory))
      (global.get $zOut) (global.get $profileBytes) (i32.eqz (local.get $final)) (i32.const 425984) (local.get $size)))
    (local.set $n (i32.sub (local.get $p) (global.get $zOut)))
    (if (local.get $n) (then
      (global.set $zSum (call $adlerUpdate (global.get $zOut) (local.get $p) (global.get $zSum)))
      (global.set $zHistory (call $minU (i32.add (global.get $zHistory) (local.get $n)) (i32.const 32768)))
      (memory.copy (i32.sub (i32.add (global.get $zDictionary) (i32.const 32768)) (global.get $zHistory))
        (i32.sub (local.get $p) (global.get $zHistory)) (global.get $zHistory))))
    (if (i32.and (local.get $final) (i32.lt_u (local.get $n) (i32.const 65536))) (then
      (call $zCheck)
      (local.set $end (i32.sub (i32.add (global.get $zInput) (local.get $size)) (i32.const 4)))
      (if (i32.ne (global.get $zSum) (call $read32be (local.get $end))) (then unreachable))
      (return (local.get $n))))
    ;; Compact only the unread suffix of this refill. The same bound
    ;; covers its destination, which starts at the front of the window.
    (local.set $pos (i32.shr_u (global.get $zBit) (i32.const 3)))
    (if (i32.gt_u (local.get $pos) (local.get $size)) (then unreachable))
    (global.set $zKeep (i32.sub (local.get $size) (local.get $pos)))
    (if (i32.and (i32.eq (global.get $zMode) (i32.const 3)) (i32.gt_u (global.get $zKeep) (i32.const 5))) (then unreachable))
    (call $pngSpan (global.get $zInput) (local.get $size))
    (memory.copy (global.get $zInput) (i32.add (global.get $zInput) (local.get $pos)) (global.get $zKeep))
    (global.set $zBit (i32.and (global.get $zBit) (i32.const 7)))
    (local.get $n))

  ;; The input may be split at any byte, including the checksum. Keep
  ;; lookahead and the output window inside Wasm until the host consumes it.
  (global $zPending (mut i32) (i32.const 0))
  (global $zCollected (mut i32) (i32.const 0))
  (func (export "inflateOpen") (param $collect i32)
    (call $inflateStart)
    (global.set $zPending (i32.const 0))
    (global.set $zCollected (select (i32.const 0) (i32.const -1) (local.get $collect))))

  ;; Positive count requests an upload. Negative counts borrow the output.
  (func (export "inflateTransfer") (param $available i32) (param $final i32) (result i32 i32)
    (local $n i32) (local $size i32)
    (loop $advance
      (if (i32.eq (global.get $zPending) (i32.const -2)) (then (return (i32.const 0) (i32.const 0))))
      (if (i32.and (i32.eqz (global.get $zPending)) (i32.eqz (local.get $final))) (then
        (if (i32.eqz (local.get $available)) (then (return (i32.const 0) (i32.const 0))))
        (local.set $n (call $minU (local.get $available) (i32.sub (i32.const 131072) (global.get $zKeep))))
        (if (i32.eqz (local.get $n)) (then unreachable))
        (global.set $zPending (local.get $n))
        (return (local.get $n) (i32.add (global.get $zInput) (global.get $zKeep)))))
      (local.set $size (i32.add (global.get $zKeep)
        (select (global.get $zPending) (i32.const 0) (i32.gt_s (global.get $zPending) (i32.const 0)))))
      (local.set $n (call $inflateStep (local.get $size) (local.get $final)))
      (global.set $zPending (select (i32.const -1)
        (select (i32.const -2) (i32.const 0) (local.get $final)) (i32.ge_u (local.get $n) (i32.const 65536))))
      (if (i32.lt_s (global.get $zCollected) (i32.const 0)) (then
        (br_if $advance (i32.eqz (local.get $n)))
        (return (i32.sub (i32.const 0) (local.get $n)) (global.get $zOut))))
      (global.set $zCollected (call $profileAppend (global.get $zCollected) (local.get $n)))
      (if (i32.lt_s (global.get $zCollected) (i32.const 0)) (then unreachable))
      (br_if $advance (i32.ne (global.get $zPending) (i32.const -2))))
    (i32.sub (i32.const 0) (global.get $zCollected)) (global.get $profileBytes))
