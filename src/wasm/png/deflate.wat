  ;; RFC 1950 / 1951. Reuse the VP8L heap, canonical codes and LSB-first writer.
  ;; Each block has at most 65535 input bytes, so even incompressible
  ;; blocks fit one stored block without splitting the history window.
  ;; Same slot numbering as the codes: 256..287, then distances 0..31.
  ;; End-of-block and reserved slots have no extra bits.
  (data $deflateExtras
    "\00\00\00\00\00\00\00\00\00\01\01\01\01\02\02\02\02\03\03\03\03\04\04\04\04\05\05\05\05\00\00\00"
    "\00\00\00\00\01\01\02\02\03\03\04\04\05\05\06\06\07\07\08\08\09\09\0a\0a\0b\0b\0c\0c\0d\0d\00\00")

  (func $sum32 (param $v v128) (result i32)
    (i32.add (i32.add (i32x4.extract_lane 0 (local.get $v)) (i32x4.extract_lane 1 (local.get $v)))
      (i32.add (i32x4.extract_lane 2 (local.get $v)) (i32x4.extract_lane 3 (local.get $v)))))

  (func $adler32 (param $p i32) (param $end i32) (result i32)
    (call $adlerUpdate (local.get $p) (local.get $end) (i32.const 1)))

  (func $adlerUpdate (param $p i32) (param $end i32) (param $checksum i32) (result i32)
    (local $a i32) (local $b i32) (local $stop i32)
    (local $s v128) (local $t v128) (local $v v128)
    (local $lo v128) (local $hi v128) (local $carry v128)
    (local.set $a (i32.and (local.get $checksum) (i32.const 65535)))
    (local.set $b (i32.shr_u (local.get $checksum) (i32.const 16)))
    (loop $chunk
      ;; At most 5552 bytes before reducing both unsigned accumulators.
      (local.set $stop (i32.add (local.get $p) (i32.const 5552)))
      (if (i32.gt_u (local.get $stop) (local.get $end)) (then (local.set $stop (local.get $end))))
      ;; Each group adds 16 times the preceding A to B, plus its
      ;; bytes weighted from 16 down to 1. Reduce lanes only once per chunk.
      (local.set $s (i32x4.replace_lane 0 (v128.const i32x4 0 0 0 0) (local.get $a)))
      (local.set $t (i32x4.replace_lane 0 (v128.const i32x4 0 0 0 0) (local.get $b)))
      (local.set $carry (v128.const i32x4 0 0 0 0))
      (block $tail (loop $words
        (br_if $tail (i32.gt_u (i32.add (local.get $p) (i32.const 16)) (local.get $stop)))
        (local.set $v (v128.load (local.get $p)))
        (local.set $lo (i16x8.extend_low_i8x16_u (local.get $v)))
        (local.set $hi (i16x8.extend_high_i8x16_u (local.get $v)))
        (local.set $carry (i32x4.add (local.get $carry) (local.get $s)))
        (local.set $t (i32x4.add (local.get $t) (i32x4.add
          (i32x4.dot_i16x8_s (local.get $lo) (v128.const i16x8 16 15 14 13 12 11 10 9))
          (i32x4.dot_i16x8_s (local.get $hi) (v128.const i16x8 8 7 6 5 4 3 2 1)))))
        (local.set $s (i32x4.add (local.get $s) (i32x4.extadd_pairwise_i16x8_u (i16x8.add (local.get $lo) (local.get $hi)))))
        (local.set $p (i32.add (local.get $p) (i32.const 16))) (br $words)))
      (local.set $t (i32x4.add (local.get $t) (i32x4.shl (local.get $carry) (i32.const 4))))
      (local.set $a (call $sum32 (local.get $s))) (local.set $b (call $sum32 (local.get $t)))
      (block $done (loop $bytes
        (br_if $done (i32.ge_u (local.get $p) (local.get $stop)))
        (local.set $a (i32.add (local.get $a) (i32.load8_u (local.get $p)))) (local.set $b (i32.add (local.get $b) (local.get $a)))
        (local.set $p (i32.add (local.get $p) (i32.const 1))) (br $bytes)))
      (local.set $a (i32.rem_u (local.get $a) (i32.const 65521))) (local.set $b (i32.rem_u (local.get $b) (i32.const 65521)))
      (br_if $chunk (i32.lt_u (local.get $p) (local.get $end))))
    (i32.or (i32.shl (local.get $b) (i32.const 16)) (local.get $a)))

  ;; A single candidate per four-byte hash bounds search time. The first
  ;; four bytes already match. Only count bytes inside this block.
  (func $deflateMatch (param $p i32) (param $q i32) (param $remaining i32) (result i32)
    (local $n i32) (local $mask i32)
    (if (i32.gt_u (local.get $remaining) (i32.const 258)) (then (local.set $remaining (i32.const 258))))
    (call $pngSpan (local.get $p) (local.get $remaining))
    (if (i32.ge_u (local.get $q) (local.get $p)) (then unreachable))
    (local.set $n (i32.const 4))
    (block $tail (loop $wide
      (br_if $tail (i32.gt_u (i32.add (local.get $n) (i32.const 16)) (local.get $remaining)))
      (local.set $mask (i8x16.bitmask (i8x16.ne (v128.load (i32.add (local.get $p) (local.get $n))) (v128.load (i32.add (local.get $q) (local.get $n))))))
      (if (local.get $mask) (then (return (i32.add (local.get $n) (i32.ctz (local.get $mask))))))
      (local.set $n (i32.add (local.get $n) (i32.const 16))) (br $wide)))
    (block $done (loop $bytes
      (br_if $done (i32.ge_u (local.get $n) (local.get $remaining)))
      (br_if $done (i32.ne (i32.load8_u (i32.add (local.get $p) (local.get $n))) (i32.load8_u (i32.add (local.get $q) (local.get $n)))))
      (local.set $n (i32.add (local.get $n) (i32.const 1))) (br $bytes)))
    (local.get $n))

  ;; Match token: high bit, length slot, distance slot, then 5 and 13
  ;; extra bits. The first eight lengths and first four distances are direct.
  (func $deflateToken (param $len i32) (param $distance i32) (result i32)
    (local $l i32) (local $d i32) (local $le i32) (local $de i32)
    (local.set $len (i32.sub (local.get $len) (i32.const 3)))
    (local.set $distance (i32.sub (local.get $distance) (i32.const 1)))
    (local.set $l (local.get $len))
    (if (i32.ge_u (local.get $len) (i32.const 8)) (then
      (local.set $le (i32.sub (i32.const 29) (i32.clz (local.get $len))))
      (local.set $l (select (i32.const 28) (i32.add (i32.mul (local.get $le) (i32.const 4)) (i32.shr_u (local.get $len) (local.get $le))) (i32.eq (local.get $len) (i32.const 255))))
      (if (i32.eq (local.get $l) (i32.const 28)) (then (local.set $le (i32.const 0))))))
    (local.set $d (local.get $distance))
    (if (i32.ge_u (local.get $distance) (i32.const 4)) (then
      (local.set $de (i32.sub (i32.const 30) (i32.clz (local.get $distance))))
      (local.set $d (i32.add (i32.mul (local.get $de) (i32.const 2)) (i32.shr_u (local.get $distance) (local.get $de))))))
    (call $count (global.get $deflateLengths) (local.get $l))
    (call $count (global.get $deflateDistances) (local.get $d))
    ;; Bit 31 marks a match. Bias the length by one in the same addition
    ;; so that its low five symbol bits address the bank starting at EOB.
    (i32.or (i32.add (i32.const 0x80800000) (i32.or (i32.shl (local.get $l) (i32.const 23)) (i32.shl (local.get $d) (i32.const 18))))
      (i32.or (i32.shl (i32.and (local.get $len) (i32.sub (i32.shl (i32.const 1) (local.get $le)) (i32.const 1))) (i32.const 13)) (i32.and (local.get $distance) (i32.sub (i32.shl (i32.const 1) (local.get $de)) (i32.const 1))))))

  ;; Probe every two bytes on misses. Store two adjacent literals
  ;; together so one bit-buffer write handles the common case.
  (func $literalPair (param $p i32) (result i32)
    (call $count (global.get $deflateSymbols) (i32.load8_u (local.get $p)))
    (call $count (global.get $deflateSymbols) (i32.load8_u offset=1 (local.get $p)))
    (i32.or (i32.const 65536) (i32.load16_u (local.get $p))))

  (func $deflateParse (param $p i32) (param $end i32) (param $hash i32) (param $tokens i32) (result i32)
    (local $h i32) (local $q i32) (local $n i32) (local $value i32)
    (local $key i32) (local $prior i32)
    (local $i i32)
    ;; A full block consumes at least two bytes per token until its last
    ;; three literals. It fits in 32766 paired tokens and three singles.
    (call $pngSpan (local.get $p) (i32.sub (local.get $end) (local.get $p)))
    (call $pngSpan (local.get $hash) (global.get $deflateTokens))
    (call $pngSpan (local.get $tokens) (i32.const 131076))
    (memory.fill (global.get $deflateCodes) (i32.const 0) (i32.const 1280))
    (i32.store (global.get $deflateEob) (i32.const 1)) ;; end-of-block
    (block $tail (loop $next
      (br_if $tail (i32.gt_u (i32.add (local.get $p) (i32.const 4)) (local.get $end)))
      (if (i32.ge_u (local.get $i) (i32.const 32766)) (then unreachable))
      (local.set $key (i32.load (local.get $p)))
      (local.set $h (i32.add (local.get $hash) (i32.shl (i32.shr_u (i32.mul (local.get $key) (i32.const 0x7f4a7c15)) (i32.const 18)) (i32.const 3))))
      (local.set $q (i32.load (local.get $h)))
      (local.set $prior (i32.load offset=4 (local.get $h)))
      (i32.store (local.get $h) (local.get $p))
      (i32.store offset=4 (local.get $h) (local.get $key))
      ;; A cached key avoids a dependent load from the history window.
      (if (i32.and (i32.le_u (i32.sub (local.get $p) (local.get $q)) (i32.const 32768))
            (i32.and (i32.ne (local.get $q) (i32.const 0)) (i32.eq (local.get $prior) (local.get $key)))) (then
        (local.set $n (call $deflateMatch (local.get $p) (local.get $q) (i32.sub (local.get $end) (local.get $p))))
        (local.set $value (call $deflateToken (local.get $n) (i32.sub (local.get $p) (local.get $q)))))
      (else
        (local.set $n (i32.const 2))
        (local.set $value (call $literalPair (local.get $p)))))
      (i32.store (call $addr (local.get $tokens) (local.get $i)) (local.get $value))
      (local.set $p (i32.add (local.get $p) (local.get $n)))
      (local.set $i (i32.add (local.get $i) (i32.const 1)))
      (br $next)))
    (block $done (loop $rest
      (br_if $done (i32.ge_u (local.get $p) (local.get $end)))
      (local.set $value (i32.load8_u (local.get $p)))
      (call $count (global.get $deflateSymbols) (local.get $value))
      (if (i32.ge_u (local.get $i) (i32.const 32769)) (then unreachable))
      (i32.store (call $addr (local.get $tokens) (local.get $i)) (local.get $value))
      (local.set $p (i32.add (local.get $p) (i32.const 1)))
      (local.set $i (i32.add (local.get $i) (i32.const 1)))
      (br $rest)))
    (call $addr (local.get $tokens) (local.get $i)))

  (func $deflateDynamic (param $last i32)
    (local $nl i32) (local $nd i32)
    ;; Symbols 0 through 256 are mandatory, including end-of-block.
    ;; Only the optional length codes can be trimmed from the alphabet.
    (local.set $nl (i32.const 286))
    (block $lengths (loop $trim
      (br_if $lengths (i32.load (call $addr (i32.sub (global.get $deflateSymbols) (i32.const 4)) (local.get $nl))))
      (br_if $trim (i32.gt_u (local.tee $nl (i32.sub (local.get $nl) (i32.const 1))) (i32.const 257)))))
    (local.set $nd (i32.const 30))
    (block $distances (loop $trim
      (br_if $distances (i32.load (call $addr (i32.sub (global.get $deflateDistances) (i32.const 4)) (local.get $nd))))
      (br_if $trim (local.tee $nd (i32.sub (local.get $nd) (i32.const 1))))
      ;; A literal-only stream still declares a single one-bit distance code.
      (i32.store (global.get $deflateDistances) (i32.const 1)) (local.set $nd (i32.const 1))))
    (call $buildCodes (global.get $deflateSymbols) (local.get $nl) (i32.const 0))
    (call $buildCodes (global.get $deflateDistances) (local.get $nd) (i32.const 0))
    (call $put (i32.or (i32.const 4) (local.get $last)) (i32.const 3))
    (call $put (i32.sub (local.get $nl) (i32.const 257)) (i32.const 5))
    (call $put (i32.sub (local.get $nd) (i32.const 1)) (i32.const 5))
    (call $put (i32.const 15) (i32.const 4))
    ;; Code-length order 16,17,18,0,8,7,9,6,10,5,11,4,12,3,13,2,14,1,15.
    ;; Same complete alphabet as VP8L: 0..13 use 4 bits, 14..16 and 18 use 5.
    (call $put (i32.const 9587013) (i32.const 24))
    (call $put (i32.const 9586980) (i32.const 24))
    (call $put (i32.const 357) (i32.const 9))
    (call $lengthRuns (global.get $deflateSymbols) (local.get $nl))
    (call $lengthRuns (global.get $deflateDistances) (local.get $nd)))

  (func $deflateFixed (param $last i32)
    (local $i i32) (local $code i32) (local $n i32)
    (call $put (i32.or (i32.const 2) (local.get $last)) (i32.const 3))
    (loop $symbols
      (if (i32.lt_u (local.get $i) (i32.const 144))
        (then (local.set $code (i32.add (i32.const 48) (local.get $i))) (local.set $n (i32.const 8)))
        (else (if (i32.lt_u (local.get $i) (i32.const 256))
          (then (local.set $code (i32.add (i32.const 256) (local.get $i))) (local.set $n (i32.const 9)))
          (else (if (i32.lt_u (local.get $i) (i32.const 280))
            (then (local.set $code (i32.sub (local.get $i) (i32.const 256))) (local.set $n (i32.const 7)))
            (else (local.set $code (i32.sub (local.get $i) (i32.const 88))) (local.set $n (i32.const 8))))))))
      (i32.store (call $addr (global.get $deflateSymbols) (local.get $i)) (i32.or (local.get $n) (i32.shl (call $reverse (local.get $code) (local.get $n)) (i32.const 5))))
      (br_if $symbols (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (i32.const 286))))
    (local.set $i (i32.const 0))
    (loop $distance
      (i32.store (call $addr (global.get $deflateDistances) (local.get $i)) (i32.or (i32.const 5) (i32.shl (call $reverse (local.get $i) (i32.const 5)) (i32.const 5))))
      (br_if $distance (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (i32.const 30)))))

  ;; A token has two (code, extra bits) groups, at most 48 bits total.
  ;; Flush whole bytes and retain at most seven bits between tokens.
  (func $deflateWrite (param $p i32) (param $end i32)
    (local $token i32) (local $l i32) (local $d i32)
    (local $a i32) (local $b i32) (local $na i32) (local $nb i32)
    (local $out i32) (local $n i32) (local $word i64) (local $bytes i32) (local $i i32)
    (local $last i32)
    (local.set $out (global.get $dst))
    (local.set $n (global.get $bits))
    (local.set $word (global.get $pending))
    (local.set $bytes (i32.sub (local.get $end) (local.get $p)))
    (if (i32.and (local.get $bytes) (i32.const 3)) (then unreachable))
    (call $pngSpan (local.get $p) (local.get $bytes))
    ;; The hash table follows the trial output. Validate the whole
    ;; window once and keep the last legal wide store address in a local.
    (local.set $last (global.get $deflateHash))
    (call $pngSpan (local.get $last) (i32.const 0))
    (if (i32.lt_u (local.get $last) (i32.const 8)) (then unreachable))
    (local.set $last (i32.sub (local.get $last) (i32.const 8)))
    (if (i32.gt_u (local.get $out) (local.get $last)) (then unreachable))
    (i64.store32 (local.get $out) (local.get $word))
    (local.set $out (i32.add (local.get $out) (i32.shr_u (local.get $n) (i32.const 3))))
    (local.set $word (i64.shr_u (local.get $word) (i64.extend_i32_u (i32.and (local.get $n) (i32.const -8)))))
    (local.set $n (i32.and (local.get $n) (i32.const 7)))
    (block $done (loop $next
      (br_if $done (i32.gt_u (i32.add (local.get $i) (i32.const 4)) (local.get $bytes)))
      (local.set $token (i32.load (i32.add (local.get $p) (local.get $i))))
      (local.set $i (i32.add (local.get $i) (i32.const 4)))
      (if (i32.lt_s (local.get $token) (i32.const 0))
        (then
          (local.set $l (i32.and (i32.shr_u (local.get $token) (i32.const 23)) (i32.const 31)))
          (local.set $d (i32.and (i32.shr_u (local.get $token) (i32.const 18)) (i32.const 31)))
          (local.set $a (i32.load (call $addr (global.get $deflateLengthBank) (local.get $l))))
          (local.set $b (i32.load (call $addr (global.get $deflateDistanceBank) (local.get $d))))
          (local.set $na (i32.and (local.get $a) (i32.const 31)))
          (local.set $nb (i32.and (local.get $b) (i32.const 31)))
          (local.set $a (i32.or (i32.shr_u (local.get $a) (i32.const 5))
            (i32.shl (i32.and (i32.shr_u (local.get $token) (i32.const 13)) (i32.const 31)) (local.get $na))))
          (local.set $b (i32.or (i32.shr_u (local.get $b) (i32.const 5))
            (i32.shl (i32.and (local.get $token) (i32.const 8191)) (local.get $nb))))
          (local.set $na (i32.add (local.get $na) (call $png.deflateExtraBits.i32.load8_u (local.get $l))))
          (local.set $nb (i32.add (local.get $nb) (call $png.deflateExtraBits.i32.load8_u.32 (local.get $d)))))
        (else
          (local.set $a (i32.load (call $addr (global.get $deflateSymbols) (i32.and (local.get $token) (i32.const 255)))))
          (local.set $b (select (i32.load (call $addr (global.get $deflateSymbols)
            (i32.and (i32.shr_u (local.get $token) (i32.const 8)) (i32.const 255))))
            (i32.const 0) (i32.and (local.get $token) (i32.const 65536))))
          (local.set $na (i32.and (local.get $a) (i32.const 31)))
          (local.set $nb (i32.and (local.get $b) (i32.const 31)))
          (local.set $a (i32.shr_u (local.get $a) (i32.const 5)))
          (local.set $b (i32.shr_u (local.get $b) (i32.const 5)))))
      (local.set $word (i64.or (local.get $word) (i64.shl (i64.extend_i32_u (local.get $a)) (i64.extend_i32_u (local.get $n)))))
      (local.set $n (i32.add (local.get $n) (local.get $na)))
      (local.set $word (i64.or (local.get $word) (i64.shl (i64.extend_i32_u (local.get $b)) (i64.extend_i32_u (local.get $n)))))
      (local.set $n (i32.add (local.get $n) (local.get $nb)))
      (if (i32.gt_u (local.get $out) (local.get $last)) (then unreachable))
      (i64.store (local.get $out) (local.get $word))
      (local.set $out (i32.add (local.get $out) (i32.shr_u (local.get $n) (i32.const 3))))
      (local.set $word (i64.shr_u (local.get $word) (i64.extend_i32_u (i32.and (local.get $n) (i32.const -8)))))
      (local.set $n (i32.and (local.get $n) (i32.const 7)))
      (br $next)))
    (global.set $pending (local.get $word))
    (global.set $bits (local.get $n))
    (global.set $dst (local.get $out))
    (call $emit (global.get $deflateSymbols) (i32.const 256)))

  (func $deflateAlign
    (call $pngSpan (global.get $dst) (i32.const 4))
    (i64.store32 (global.get $dst) (global.get $pending))
    (global.set $dst (i32.add (global.get $dst) (i32.shr_u (i32.add (global.get $bits) (i32.const 7)) (i32.const 3))))
    (global.set $bits (i32.const 0))
    (global.set $pending (i64.const 0)))

  (func $deflateBlock (param $p i32) (param $n i32) (param $last i32) (param $hash i32) (param $tokens i32)
    (local $end i32) (local $dst i32) (local $bits i32) (local $written i32)
    (local $pending i64)
    (local.set $dst (global.get $dst))
    (if (i32.gt_u (local.get $n) (i32.const 65535)) (then unreachable))
    (call $pngSpan (local.get $p) (local.get $n))
    (local.set $bits (global.get $bits))
    (local.set $pending (global.get $pending))
    (local.set $end (call $deflateParse (local.get $p) (i32.add (local.get $p) (local.get $n)) (local.get $hash) (local.get $tokens)))
    (if (i32.lt_u (local.get $n) (i32.const 1024)) (then (call $deflateFixed (local.get $last))) (else (call $deflateDynamic (local.get $last))))
    (call $deflateWrite (local.get $tokens) (local.get $end))
    ;; Roll back only this block if raw bytes plus LEN/NLEN would be smaller.
    (local.set $written (i32.add (i32.shl (i32.sub (global.get $dst) (local.get $dst)) (i32.const 3)) (global.get $bits)))
    (if (i32.gt_u (local.get $written) (i32.add (i32.and (i32.add (local.get $bits) (i32.const 10)) (i32.const -8)) (i32.shl (i32.add (local.get $n) (i32.const 4)) (i32.const 3)))) (then
      (global.set $dst (local.get $dst)) (global.set $pending (local.get $pending)) (global.set $bits (local.get $bits))
      (call $put (local.get $last) (i32.const 3))
      (call $deflateAlign)
      (local.set $dst (global.get $dst))
      (call $pngSpan (local.get $dst) (i32.add (local.get $n) (i32.const 4)))
      (i32.store (local.get $dst) (i32.or (local.get $n)
        (i32.shl (i32.xor (local.get $n) (i32.const 65535)) (i32.const 16))))
      (memory.copy (i32.add (local.get $dst) (i32.const 4)) (local.get $p) (local.get $n))
      (global.set $dst (i32.add (local.get $dst) (i32.add (local.get $n) (i32.const 4)))))))

  (func (export "deflate") (param $src i32) (param $size i32) (result i32)
    (call $compress (local.get $src) (local.get $size) (i32.add (local.get $src) (local.get $size))))

  ;; Each committed 65535-byte block expands by at most 6 bytes. The gap
  ;; covers that cumulative growth, a 15-bit/byte trial block and 32 KiB
  ;; of match history. Compute Adler before overwriting consumed input.
  (func $pngDeflate (export "pngDeflate") (param $size i32) (result i32)
    (call $compress (i32.add (global.get $input) (global.get $pngGap)) (local.get $size) (global.get $input)))

  (func $compress (param $src i32) (param $size i32) (param $out i32) (result i32)
    (local $end i32) (local $hash i32) (local $tokens i32) (local $p i32) (local $n i32)
    (local.set $end (i32.add (local.get $src) (local.get $size)))
    (call $deflateInit (local.get $src) (local.get $size) (local.get $out))
    (local.set $hash (global.get $deflateHash))
    (local.set $tokens (i32.add (local.get $hash) (global.get $deflateTokens)))
    (local.set $p (local.get $src))
    (if (local.get $size)
      (then
        (loop $block
          (local.set $n (i32.sub (local.get $end) (local.get $p)))
          (if (i32.gt_u (local.get $n) (i32.const 65535)) (then (local.set $n (i32.const 65535))))
          (call $deflateBlock (local.get $p) (local.get $n) (i32.eq (i32.add (local.get $p) (local.get $n)) (local.get $end)) (local.get $hash) (local.get $tokens))
          (br_if $block (i32.lt_u (local.tee $p (i32.add (local.get $p) (local.get $n))) (local.get $end)))))
      (else (call $put (i32.const 3) (i32.const 10))))
    (call $deflateFinish (local.get $out)))

  ;; Reuse the pre-filter gap for a single block. The LZ dictionary and
  ;; pending bits survive pulls, including non-byte-aligned boundaries.
  (global $deflateHash (mut i32) (i32.const 0))
  (global $deflateChecksum (mut i32) (i32.const 0))
  (func $pngBlock (param $size i32) (param $offset i32) (param $written i32) (param $flags i32) (result i32)
    (local $src i32) (local $n i32) (local $last i32)
    (local $saved i64) (local $bitsHeld i32) (local $a i32) (local $b i32) (local $sum i32)
    (local.set $src (i32.add (global.get $input) (global.get $pngGap)))
    ;; A partial IDAT (<64 KiB) plus one 15-bit/byte trial fits pngGap.
    (global.set $dst (i32.add (global.get $input) (local.get $written)))
    (if (i32.eqz (local.get $offset)) (then
      (local.set $saved (global.get $pending))
      (local.set $bitsHeld (global.get $bits))
      (local.set $sum (global.get $deflateChecksum))
      (call $deflateInit (local.get $src) (local.get $size) (global.get $input))
      ;; Each strip resets the match dictionary but continues the same
      ;; bitstream. Combine Adler-32 modulo 65521 before the final trailer.
      (if (i32.and (local.get $flags) (i32.const 1)) (then
        (global.set $dst (global.get $input))
        (global.set $pending (local.get $saved))
        (global.set $bits (local.get $bitsHeld))
        (local.set $a (i32.rem_u (i32.add (i32.and (local.get $sum) (i32.const 65535)) (i32.const 65520)) (i32.const 65521)))
        (local.set $b (i32.add (i32.shr_u (local.get $sum) (i32.const 16)) (i32.shr_u (global.get $deflateChecksum) (i32.const 16))))
        (local.set $b (i32.add (local.get $b) (i32.mul (local.get $a) (i32.rem_u (local.get $size) (i32.const 65521)))))
        (local.set $a (i32.add (local.get $a) (i32.and (global.get $deflateChecksum) (i32.const 65535))))
        (global.set $deflateChecksum (i32.or (i32.rem_u (local.get $a) (i32.const 65521))
          (i32.shl (i32.rem_u (local.get $b) (i32.const 65521)) (i32.const 16))))))))
    (local.set $n (i32.sub (local.get $size) (local.get $offset)))
    (local.set $last (i32.le_u (local.get $n) (i32.const 65535)))
    (call $deflateBlock (i32.add (local.get $src) (local.get $offset))
      (select (local.get $n) (i32.const 65535) (local.get $last))
      (local.tee $last (i32.and (local.get $last) (i32.lt_u (local.get $flags) (i32.const 2)))) (global.get $deflateHash) (i32.add (global.get $deflateHash) (global.get $deflateTokens)))
    (if (result i32) (local.get $last)
      (then (call $deflateFinish (global.get $input)))
      (else (i32.sub (global.get $dst) (global.get $input)))))

  (func $deflateInit (param $src i32) (param $size i32) (param $out i32)
    (local $end i32) (local $hash i32) (local $tokens i32) (local $checksum i32)
    (if (i32.or (i32.lt_u (local.get $src) (global.get $input)) (i32.gt_u (local.get $src) (i32.const 16777216))) (then unreachable))
    (if (i32.gt_u (local.get $size) (i32.const 33619968)) (then unreachable))
    (local.set $end (i32.add (local.get $src) (local.get $size)))
    (local.set $hash (i32.and (i32.add (i32.add (local.get $out) (local.get $size)) (i32.const 133120)) (i32.const -4)))
    (if (i32.lt_u (local.get $hash) (local.get $end)) (then (local.set $hash (local.get $end))))
    (local.set $tokens (i32.add (local.get $hash) (global.get $deflateTokens)))
    ;; Literal-only blocks read the source directly. For the other modes
    ;; reserve the hash and at most one token per byte (best), or one per
    ;; pair plus the final three single literals.
    (call $mmReserve (local.get $tokens) (i32.const 131076))
    (memory.fill (local.get $hash) (i32.const 0) (global.get $deflateTokens))
    (memory.init $deflateExtras (global.get $deflateExtraBits) (i32.const 0) (i32.const 64))
    (local.set $checksum (call $adler32 (local.get $src) (local.get $end)))
    (i32.store16 (local.get $out) (i32.const 0x0178))
    (global.set $dst (i32.add (local.get $out) (i32.const 2)))
    (global.set $bits (i32.const 0))
    (global.set $pending (i64.const 0))
    (global.set $deflateHash (local.get $hash))
    (global.set $deflateChecksum (local.get $checksum)))

  (func $deflateFinish (param $out i32) (result i32)
    (local $trailer i32) (local $checksum i32)
    (local.set $checksum (global.get $deflateChecksum))
    (call $deflateAlign)
    (local.set $trailer (global.get $dst))
    (call $pngSpan (local.get $trailer) (i32.const 4))
    (i32.store (local.get $trailer) (call $network32 (local.get $checksum)))
    (i32.add (i32.sub (local.get $trailer) (local.get $out)) (i32.const 4)))
