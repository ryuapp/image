  ;; One transform workspace for forward and inverse passes per memory.

  (data $jpegOrder "\00\01\08\10\09\02\03\0a\11\18\20\19\12\0b\04\05\0c\13\1a\21\28\30\29\22\1b\14\0d\06\07\0e\15\1c\23\2a\31\38\39\32\2b\24\1d\16\0f\17\1e\25\2c\33\3a\3b\34\2d\26\1f\27\2e\35\3c\3d\36\2f\37\3e\3f")
  ;; Orthonormal 8x8 DCT basis in frequency-major order.
  (data $jpegBasis
    "\cd\3b\7f\66\9e\a0\d6\3f\cd\3b\7f\66\9e\a0\d6\3f\cd\3b\7f\66\9e\a0\d6\3f\cd\3b\7f\66\9e\a0\d6\3f\cd\3b\7f\66\9e\a0\d6\3f\cd\3b\7f\66\9e\a0\d6\3f\cd\3b\7f\66\9e\a0\d6\3f\cd\3b\7f\66\9e\a0\d6\3f"
    "\b0\5c\f7\cf\97\62\df\3f\a3\a1\0e\29\66\9b\da\3f\c9\68\ae\39\3b\c7\d1\3f\0d\a6\69\3c\b8\f8\b8\3f\08\a6\69\3c\b8\f8\b8\bf\c6\68\ae\39\3b\c7\d1\bf\a4\a1\0e\29\66\9b\da\bf\b0\5c\f7\cf\97\62\df\bf"
    "\46\8d\32\cf\6b\90\dd\3f\64\a9\ae\a6\e2\7d\c8\3f\62\a9\ae\a6\e2\7d\c8\bf\46\8d\32\cf\6b\90\dd\bf\47\8d\32\cf\6b\90\dd\bf\6d\a9\ae\a6\e2\7d\c8\bf\67\a9\ae\a6\e2\7d\c8\3f\44\8d\32\cf\6b\90\dd\3f"
    "\a3\a1\0e\29\66\9b\da\3f\08\a6\69\3c\b8\f8\b8\bf\b0\5c\f7\cf\97\62\df\bf\c8\68\ae\39\3b\c7\d1\bf\c5\68\ae\39\3b\c7\d1\3f\b0\5c\f7\cf\97\62\df\3f\1d\a6\69\3c\b8\f8\b8\3f\a2\a1\0e\29\66\9b\da\bf"
    "\cd\3b\7f\66\9e\a0\d6\3f\cc\3b\7f\66\9e\a0\d6\bf\ce\3b\7f\66\9e\a0\d6\bf\cb\3b\7f\66\9e\a0\d6\3f\ce\3b\7f\66\9e\a0\d6\3f\c5\3b\7f\66\9e\a0\d6\bf\c9\3b\7f\66\9e\a0\d6\bf\c4\3b\7f\66\9e\a0\d6\3f"
    "\c9\68\ae\39\3b\c7\d1\3f\b0\5c\f7\cf\97\62\df\bf\0c\a6\69\3c\b8\f8\b8\3f\a5\a1\0e\29\66\9b\da\3f\a2\a1\0e\29\66\9b\da\bf\02\a6\69\3c\b8\f8\b8\bf\b2\5c\f7\cf\97\62\df\3f\c2\68\ae\39\3b\c7\d1\bf"
    "\64\a9\ae\a6\e2\7d\c8\3f\47\8d\32\cf\6b\90\dd\bf\44\8d\32\cf\6b\90\dd\3f\65\a9\ae\a6\e2\7d\c8\bf\71\a9\ae\a6\e2\7d\c8\bf\46\8d\32\cf\6b\90\dd\3f\43\8d\32\cf\6b\90\dd\bf\5f\a9\ae\a6\e2\7d\c8\3f"
    "\0d\a6\69\3c\b8\f8\b8\3f\c8\68\ae\39\3b\c7\d1\bf\a5\a1\0e\29\66\9b\da\3f\b2\5c\f7\cf\97\62\df\bf\b0\5c\f7\cf\97\62\df\3f\a1\a1\0e\29\66\9b\da\bf\c2\68\ae\39\3b\c7\d1\3f\16\a6\69\3c\b8\f8\b8\bf")

  (func $jpegInit
    (memory.init $jpegOrder (global.get $dctOrder) (i32.const 0) (i32.const 64))
    (memory.init $jpegBasis (global.get $dctBasis) (i32.const 0) (i32.const 512)))

  ;; DHT body = 16 counts followed by up to 256 values. Build the canonical
  ;; upper bounds, symbol offsets and ten-bit lookup used by jpegScan.
  (func $jpegTable (param $dst i32) (param $counts i32) (param $size i32) (result i32)
    (local $n i32) (local $code i32) (local $used i32) (local $count i32) (local $total i32) (local $next i32)
    (local $p i32) (local $v i32) (local $repeat i32) (local $stop i32)
    (local $src i32)
    (if (i32.lt_u (local.get $size) (i32.const 16)) (then unreachable))
    (call $jSpan (local.get $counts) (i32.const 16))
    (local.set $src (i32.add (local.get $counts) (i32.const 16)))
    (local.set $size (i32.sub (local.get $size) (i32.const 16)))
    (call $jSpan (local.get $src) (local.get $size))
    (memory.fill (i32.add (local.get $dst) (i32.const 400)) (i32.const 0) (i32.const 2048))
    (loop $bits
      (local.set $count (i32.load8_u (i32.add (local.get $counts) (local.get $n))))
      (local.set $n (i32.add (local.get $n) (i32.const 1)))
      (local.set $code (i32.shl (local.get $code) (i32.const 1)))
      ;; Both the fast lookup and the symbol list end at these checked
      ;; boundaries. The next code length always starts at the same pair.
      (local.set $stop (i32.add (local.get $code) (local.get $count)))
      (local.set $total (i32.add (local.get $used) (local.get $count)))
      (if (i32.or (i32.ge_u (local.get $stop) (i32.shl (i32.const 1) (local.get $n)))
          (i32.or (i32.gt_u (local.get $total) (i32.const 256))
                  (i32.gt_u (local.get $total) (local.get $size))))
        (then unreachable))
      (local.set $p (call $addr (local.get $dst) (local.get $n)))
      (i32.store offset=68 (local.get $p) (i32.sub (local.get $used) (local.get $code)))
      (i32.store (local.get $p) (local.get $stop))
      (if (i32.and (i32.lt_u (local.get $n) (i32.const 11)) (i32.ne (local.get $count) (i32.const 0))) (then
        (local.set $repeat (i32.shl (i32.const 2) (i32.sub (i32.const 10) (local.get $n))))
        (local.set $p (i32.mul (local.get $code) (local.get $repeat)))
        (block $done (loop $symbols
          (br_if $done (i32.ge_u (local.get $used) (local.get $total)))
          (if (i32.ge_u (local.get $used) (local.get $size)) (then unreachable))
          (local.set $v (i32.or (local.get $n)
            (i32.shl (i32.load8_u (i32.add (local.get $src) (local.get $used))) (i32.const 8))))
          ;; Store the total number of bits, including the magnitude.
          (local.set $v (i32.add (local.get $v)
            (i32.and (i32.shr_u (local.get $v) (i32.const 8)) (i32.const 15))))
          (local.set $next (i32.add (local.get $p) (local.get $repeat)))
          (if (i32.gt_u (local.get $next) (i32.const 2048)) (then unreachable))
          (block $filled (loop $prefix
            (br_if $filled (i32.ge_u (local.get $p) (local.get $next)))
            (i32.store16 offset=400 (i32.add (local.get $dst) (local.get $p)) (local.get $v))
            (local.set $p (i32.add (local.get $p) (i32.const 2)))
            (br $prefix)))
          (local.set $used (i32.add (local.get $used) (i32.const 1)))
          (br $symbols)))))
      (local.set $code (local.get $stop))
      (local.set $used (local.get $total))
      (br_if $bits (i32.lt_u (local.get $n) (i32.const 16))))
    (if (i32.eqz (local.get $used)) (then unreachable))
    (memory.copy (i32.add (local.get $dst) (i32.const 136))
      (local.get $src) (local.get $used))
    (i32.add (local.get $used) (i32.const 16)))
