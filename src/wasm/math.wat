  ;; Positive transfer functions use log via the atanh series after
  ;; exponent extraction. Range reduction keeps |z| below 0.172.
  (func $logPositive (param $x f64) (result f64)
    (local $n i32) (local $z f64) (local $square f64)
    (local.set $n (i32.sub (i32.wrap_i64 (i64.shr_u (i64.reinterpret_f64 (local.get $x)) (i64.const 52))) (i32.const 1023)))
    (local.set $x (f64.reinterpret_i64 (i64.or (i64.const 0x3ff0000000000000)
      (i64.and (i64.reinterpret_f64 (local.get $x)) (i64.const 0xfffffffffffff)))))
    (if (f64.gt (local.get $x) (f64.const 1.4142135623730951)) (then
      (local.set $x (f64.mul (local.get $x) (f64.const 0.5)))
      (local.set $n (i32.add (local.get $n) (i32.const 1)))))
    (local.set $z (f64.div (f64.sub (local.get $x) (f64.const 1)) (f64.add (local.get $x) (f64.const 1))))
    (local.set $square (f64.mul (local.get $z) (local.get $z)))
    (f64.add (f64.mul (f64.convert_i32_s (local.get $n)) (f64.const 0.6931471805599453))
      (f64.mul (local.get $z) (f64.add (f64.const 2)
      (f64.mul (local.get $square) (f64.add (f64.const 0.6666666666666666)
      (f64.mul (local.get $square) (f64.add (f64.const 0.4)
      (f64.mul (local.get $square) (f64.add (f64.const 0.2857142857142857)
      (f64.mul (local.get $square) (f64.add (f64.const 0.2222222222222222)
      (f64.mul (local.get $square) (f64.add (f64.const 0.18181818181818182)
      (f64.mul (local.get $square) (f64.add (f64.const 0.15384615384615385)
      (f64.mul (local.get $square) (f64.add (f64.const 0.13333333333333333)
      (f64.mul (local.get $square) (f64.add (f64.const 0.11764705882352941)
      (f64.mul (local.get $square) (f64.add (f64.const 0.10526315789473684)
      (f64.mul (local.get $square) (f64.add (f64.const 0.09523809523809523)
      (f64.mul (local.get $square) (f64.const 0.08695652173913043))))))))))))))))))))))))))

  (func $exp64 (param $x f64) (result f64)
    (local $n f64)
    (if (f64.lt (local.get $x) (f64.const -708)) (then (return (f64.const 0))))
    (if (f64.gt (local.get $x) (f64.const 709)) (then (return (f64.const inf))))
    (local.set $n (f64.nearest (f64.mul (local.get $x) (f64.const 1.4426950408889634))))
    (local.set $x (f64.sub (local.get $x) (f64.mul (local.get $n) (f64.const 0.6931471805599453))))
    (f64.mul (f64.reinterpret_i64 (i64.shl (i64.add (i64.trunc_sat_f64_s (local.get $n)) (i64.const 1023)) (i64.const 52)))
      (f64.add (f64.const 1)
      (f64.mul (local.get $x) (f64.add (f64.const 1)
      (f64.mul (local.get $x) (f64.add (f64.const 0.5)
      (f64.mul (local.get $x) (f64.add (f64.const 0.16666666666666666)
      (f64.mul (local.get $x) (f64.add (f64.const 0.041666666666666664)
      (f64.mul (local.get $x) (f64.add (f64.const 0.008333333333333333)
      (f64.mul (local.get $x) (f64.add (f64.const 0.001388888888888889)
      (f64.mul (local.get $x) (f64.add (f64.const 0.0001984126984126984)
      (f64.mul (local.get $x) (f64.add (f64.const 0.0000248015873015873)
      (f64.mul (local.get $x) (f64.add (f64.const 0.0000027557319223985893)
      (f64.mul (local.get $x) (f64.add (f64.const 2.755731922398589e-7)
      (f64.mul (local.get $x) (f64.add (f64.const 2.505210838544172e-8)
      (f64.mul (local.get $x) (f64.add (f64.const 2.08767569878681e-9)
      (f64.mul (local.get $x) (f64.add (f64.const 1.6059043836821613e-10)
      (f64.mul (local.get $x) (f64.const 1.1470745597729725e-11)))))))))))))))))))))))))))))))

  (func $power (param $x f64) (param $g f64) (result f64)
    (if (f64.eq (local.get $g) (f64.const 0)) (then (return (f64.const 1))))
    (if (f64.eq (local.get $x) (f64.const 0)) (then
      (return (select (f64.const 0) (f64.const inf) (f64.gt (local.get $g) (f64.const 0))))))
    (call $exp64 (f64.mul (local.get $g) (call $logPositive (local.get $x)))))

  (func $unit (param $x f64) (result f64)
    (f64.min (f64.const 1) (f64.max (f64.const 0) (local.get $x))))

  ;; First linear sample for each successive sRGB code, out of 8193.
  (data $gammaRuns
    "\02\00\04\00\07\00\09\00\0c\00\0e\00\11\00\13\00\16\00\18\00\1b\00\1d\00\20\00\23\00\26\00\29\00\2d\00\30\00\34\00\38\00\3c\00\40\00\44\00\49\00\4e\00\53\00\58\00\5d\00\62\00\68\00\6e\00\74\00"
    "\7a\00\80\00\87\00\8e\00\95\00\9c\00\a3\00\aa\00\b2\00\ba\00\c2\00\cb\00\d3\00\dc\00\e5\00\ee\00\f7\00\01\01\0b\01\15\01\1f\01\29\01\34\01\3f\01\4a\01\55\01\61\01\6d\01\79\01\85\01\91\01\9e\01"
    "\ab\01\b8\01\c6\01\d3\01\e1\01\ef\01\fd\01\0c\02\1b\02\2a\02\39\02\49\02\58\02\69\02\79\02\89\02\9a\02\ab\02\bc\02\ce\02\e0\02\f2\02\04\03\17\03\29\03\3c\03\50\03\63\03\77\03\8b\03\a0\03\b4\03"
    "\c9\03\de\03\f4\03\0a\04\1f\04\36\04\4c\04\63\04\7a\04\91\04\a9\04\c1\04\d9\04\f2\04\0a\05\23\05\3d\05\56\05\70\05\8a\05\a4\05\bf\05\da\05\f5\05\11\06\2d\06\49\06\65\06\82\06\9f\06\bc\06\da\06"
    "\f8\06\16\07\34\07\53\07\72\07\92\07\b1\07\d1\07\f2\07\12\08\33\08\54\08\76\08\97\08\b9\08\dc\08\ff\08\22\09\45\09\69\09\8c\09\b1\09\d5\09\fa\09\1f\0a\45\0a\6b\0a\91\0a\b7\0a\de\0a\05\0b\2c\0b"
    "\54\0b\7c\0b\a5\0b\cd\0b\f6\0b\20\0c\49\0c\73\0c\9d\0c\c8\0c\f3\0c\1e\0d\4a\0d\76\0d\a2\0d\cf\0d\fc\0d\29\0e\56\0e\84\0e\b3\0e\e1\0e\10\0f\3f\0f\6f\0f\9f\0f\cf\0f\00\10\31\10\62\10\94\10\c6\10"
    "\f8\10\2a\11\5d\11\91\11\c4\11\f8\11\2d\12\62\12\97\12\cc\12\02\13\38\13\6e\13\a5\13\dc\13\14\14\4c\14\84\14\bc\14\f5\14\2f\15\68\15\a2\15\dd\15\17\16\52\16\8e\16\c9\16\06\17\42\17\7f\17\bc\17"
    "\fa\17\38\18\76\18\b5\18\f4\18\33\19\73\19\b3\19\f3\19\34\1a\75\1a\b7\1a\f9\1a\3b\1b\7e\1b\c1\1b\05\1c\48\1c\8d\1c\d1\1c\16\1d\5b\1d\a1\1d\e7\1d\2d\1e\74\1e\bb\1e\03\1f\4b\1f\93\1f\dc\1f\01\20")
  (func $gammaInit
    (local $p i32) (local $v i32) (local $end i32)
    (memory.init $gammaRuns (global.get $gammaStops) (i32.const 0) (i32.const 512))
    (loop $runs
      (local.set $end (call $core.gammaStops.i32.load16_u (i32.shl (local.get $v) (i32.const 1))))
      (if (i32.lt_u (local.get $end) (local.get $p)) (then unreachable))
      (if (i32.gt_u (local.get $end) (i32.const 8193)) (then unreachable))
      (memory.fill (i32.add (global.get $gammaMap) (local.get $p)) (local.get $v) (i32.sub (local.get $end) (local.get $p)))
      (local.set $p (local.get $end))
      (br_if $runs (i32.lt_u (local.tee $v (i32.add (local.get $v) (i32.const 1))) (i32.const 256)))))

  (func $ink (param $channel i32) (param $k i32) (result i32)
    (i32.div_u (i32.add (i32.const 127) (i32.mul (local.get $k)
      (i32.sub (i32.const 255) (i32.and (local.get $channel) (i32.const 255))))) (i32.const 255)))

  (func $cmyk (export "cmyk") (param $bytes i32)
    (local $p i32) (local $k i32) (local $ink i32) (local $i i32)
    (if (i32.and (local.get $bytes) (i32.const 3)) (then unreachable))
    (if (i32.gt_u (global.get $input) (i32.shl (memory.size) (i32.const 16))) (then unreachable))
    (if (i32.gt_u (local.get $bytes) (i32.sub (i32.shl (memory.size) (i32.const 16)) (global.get $input))) (then unreachable))
    (block $done (loop $pixels
      (br_if $done (i32.gt_u (i32.add (local.get $i) (i32.const 4)) (local.get $bytes)))
      (local.set $p (i32.add (global.get $input) (local.get $i)))
      (local.set $ink (i32.load (local.get $p)))
      (local.set $k (i32.sub (i32.const 255) (i32.shr_u (local.get $ink) (i32.const 24))))
      (i32.store (local.get $p) (i32.or (i32.const 0xff000000) (i32.or (call $ink (local.get $ink) (local.get $k))
        (i32.or (i32.shl (call $ink (i32.shr_u (local.get $ink) (i32.const 8)) (local.get $k)) (i32.const 8))
          (i32.shl (call $ink (i32.shr_u (local.get $ink) (i32.const 16)) (local.get $k)) (i32.const 16))))))
      (local.set $i (i32.add (local.get $i) (i32.const 4)))
      (br $pixels))))
