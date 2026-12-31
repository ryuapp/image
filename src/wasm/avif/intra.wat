  ;; AV1 key-frame modes in above-major order. Both axes run through
  ;; DC, vertical, horizontal, D45 and D135. See NOTICE.md.
  (data $avifDirections
    "\e4\3c\83\42\8a\4b\fa\4e\ca\50\76\52\41\55\cc\5a\7d\5e\05\6e\a5\71\02\77\00\80\00\00"
    "\f0\2e\92\46\3c\4c\4f\4f\ef\50\c4\53\80\55\f8\59\72\5f\f2\6f\dc\75\b1\7a\00\80\00\00"
    "\44\27\13\2a\18\57\04\59\0f\5a\c7\5a\45\5e\14\64\30\66\98\72\e9\74\4f\7b\00\80\00\00"
    "\0b\37\2e\3c\3a\40\78\49\c0\4a\5a\4c\1e\4e\50\56\aa\60\91\73\ee\78\ce\7e\00\80\00\00"
    "\5a\2f\d1\33\f3\3c\75\40\b1\48\41\4e\77\57\ef\63\45\67\35\76\61\79\db\7e\00\80\00\00"
    "\27\27\81\4c\70\51\c0\53\48\55\e8\58\31\5a\d7\5d\25\63\56\71\12\77\cc\7a\00\80\00\00"
    "\5f\17\23\5e\f0\5f\36\61\ea\61\c3\64\39\65\37\67\da\6b\d1\74\2c\7a\32\7c\00\80\00\00"
    "\14\1d\ed\31\d1\4e\f8\50\55\52\67\54\9a\56\6d\5b\95\5f\0b\6d\a2\71\1c\77\00\80\00\00"
    "\59\21\61\39\48\3c\bf\42\00\44\fc\46\e8\47\71\4d\49\60\e1\71\78\79\d2\7d\00\80\00\00"
    "\77\1d\97\37\88\3c\43\3f\f1\45\ed\50\e0\55\c4\5f\91\65\eb\73\05\79\fa\7c\00\80\00\00"
    "\45\31\17\35\87\53\f4\55\28\57\31\58\69\5b\df\61\81\64\62\73\61\76\4d\7d\00\80\00\00"
    "\d7\25\9e\34\4a\48\1e\4b\94\4c\b3\4e\d7\50\2e\56\b3\5a\5f\6c\1b\72\bb\78\00\80\00\00"
    "\27\18\69\19\a8\65\8c\66\fe\66\42\67\ca\69\c2\6e\8b\6f\03\77\4a\78\56\7d\00\80\00\00"
    "\de\29\d6\2d\6a\3a\48\43\9d\44\04\46\81\48\13\54\46\5d\2f\71\4f\76\fc\7d\00\80\00\00"
    "\ea\23\82\26\75\40\6f\43\f8\47\e3\4a\3b\54\69\65\c1\67\78\75\11\78\cf\7e\00\80\00\00"
    "\3a\31\3f\38\80\3c\cd\47\5a\49\73\4b\0c\4d\ab\53\e4\61\00\74\c5\78\99\7e\00\80\00\00"
    "\0b\20\fd\35\bc\38\d1\42\1f\44\d3\46\e4\47\0c\4c\89\62\2d\73\b6\79\56\7e\00\80\00\00"
    "\03\21\03\26\9c\3a\eb\44\5c\46\f9\47\7e\4a\22\54\1d\60\be\71\7e\75\12\7d\00\80\00\00"
    "\22\1e\58\23\2c\25\1b\41\b1\41\62\42\01\43\4f\49\77\68\b5\76\30\7b\10\7f\00\80\00\00"
    "\8b\22\28\28\e8\2c\d5\3b\0c\41\17\46\a4\4a\be\58\a9\64\01\75\07\79\e5\7e\00\80\00\00"
    "\22\31\67\35\6b\3e\c2\41\83\4a\b1\51\cd\59\69\63\6b\66\06\76\ae\79\dd\7e\00\80\00\00"
    "\5b\25\3a\35\e8\3a\14\3e\5c\45\7f\51\bf\56\ac\5e\24\63\d5\73\a7\79\15\7e\00\80\00\00"
    "\a4\20\c5\22\d0\44\50\47\96\4b\8a\4e\46\58\5b\65\62\67\cc\74\3b\77\05\7e\00\80\00\00"
    "\53\2a\27\2e\44\33\aa\3e\7a\42\77\46\03\4a\e1\58\27\60\31\73\a3\78\e2\7e\00\80\00\00"
    "\c2\1d\60\20\83\26\0d\29\1a\3c\e1\48\77\59\68\70\fc\71\7b\7a\3a\7c\51\7f\00\80\00\00")
  ;; One chroma and one 4x4 transform distribution per luma mode.
  (data $avifChromaModes
    "\a7\28\c8\2b\64\32\7d\33\ff\35\5f\37\33\3a\28\3d\72\3e\76\4e\03\52\b7\57\94\5e\00\80\00\00"
    "\b4\11\44\4d\59\4e\f7\4e\cc\4f\4f\52\cf\52\cb\53\53\56\a4\5e\75\60\98\69\20\73\00\80\00\00"
    "\99\14\03\15\d1\4e\2e\4f\a1\4f\d7\4f\d5\51\bf\54\0e\55\62\5a\c0\5e\7f\60\37\68\00\80\00\00"
    "\54\1a\ff\1b\ee\1d\48\37\c8\38\c1\39\ba\3a\65\41\c3\47\10\54\be\56\5d\5b\76\5e\00\80\00\00"
    "\7b\13\f8\14\28\17\b4\17\aa\4a\5b\4f\61\55\ed\56\8b\57\4f\61\24\63\ab\65\08\67\00\80\00\00")
  ;; The final row is the independent DC 8x8 transform distribution.
  (data $avifTransformModes
    "\ff\05\63\1f\f5\24\cf\31\ab\5b\b1\6c\00\80\00\00"
    "\34\02\07\0d\ed\25\76\2a\df\46\be\6d\00\80\00\00"
    "\a0\02\af\0c\5c\0e\ce\2e\d7\4b\57\5a\00\80\00\00"
    "\9f\14\3d\36\7f\3c\7c\46\e7\5b\2c\76\00\80\00\00"
    "\47\11\ba\17\31\1f\b0\28\5d\64\72\72\00\80\00\00"
    "\4e\07\ae\35\c2\38\72\40\da\5c\32\6c\00\80\00\00")

  (func $avifTxTable (result i32)
    (call $avifIndex (global.get $avifTxModes) (i32.const 16) (global.get $avifMode)))

  ;; Encode a mode in a byte with spacing ceil(256/5). The inverse
  ;; selects one of five bins, including after a zero fill.
  (func $avifModeCode (param $mode i32) (result i32)
    (i32.mul (local.get $mode) (i32.const 52)))
  (func $avifModeBin (param $code i32) (result i32)
    (i32.shr_u (i32.mul (local.get $code) (i32.const 5)) (i32.const 8)))
  (func $avifModeTable (param $x i32) (param $y i32) (result i32)
    (call $avifIndex (global.get $avifDirectionCdfs) (i32.const 28)
      (i32.add (i32.mul (i32.const 5) (call $avifModeBin (call $avif.avifAboveContext.i32.load8_u.3 (local.get $x))))
        (call $avifModeBin (call $avif.avifSideContext.i32.load8_u.3 (i32.and (local.get $y) (i32.const 60)))))))

  (func $avifSad (param $a v128) (param $b v128) (result v128)
    (i32x4.abs (i32x4.sub (local.get $a) (local.get $b))))

  ;; On the left half of an 8x8 partition the above-right edge is
  ;; reconstructed before this block. D45 advances one sample per row.
  (global $avifCorner (mut i32) (i32.const 0))
  (func $avifDiagonal (param $x i32) (param $y i32) (param $left v128)
    (param $a v128) (param $b v128) (param $c v128) (param $d v128)
    (local $p i32) (local $e v128) (local $f v128) (local $g v128) (local $h v128)
    (local $cost i32) (local $best i32)
    (local.set $p (i32.add (global.get $avifTopColumns) (i32.shl (local.get $x) (i32.const 1))))
    (if (i32.and (local.get $x) (i32.const 4))
      (then
        ;; D135 uses the left and top samples around the saved corner.
        (if (i32.eqz (i32.and (local.get $y) (i32.const 4))) (then (return)))
        (local.set $h (i8x16.shuffle 8 9 10 11 4 5 6 7 0 1 2 3 12 13 14 15 (local.get $left) (local.get $left)))
        (local.set $h (i32x4.replace_lane 3 (local.get $h) (global.get $avifCorner)))
        (local.set $e (call $avifEdge (local.get $p)))
        (local.set $g (i8x16.shuffle 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 (local.get $h) (local.get $e)))
        (local.set $f (i8x16.shuffle 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 (local.get $h) (local.get $e)))
        (local.set $e (i8x16.shuffle 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 (local.get $h) (local.get $e))))
      (else
        (if (i32.gt_u (i32.add (local.get $x) (i32.const 8)) (global.get $avifW)) (then (return)))
        (local.set $e (call $avifEdge (local.get $p)))
        (local.set $h (call $avifEdge (i32.add (local.get $p) (i32.const 8))))
        (local.set $f (i8x16.shuffle 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 (local.get $e) (local.get $h)))
        (local.set $g (i8x16.shuffle 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 (local.get $e) (local.get $h)))
        (local.set $e (i8x16.shuffle 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 (local.get $e) (local.get $h)))))
    (local.set $cost (call $avifSum4 (i32x4.add
      (i32x4.add (call $avifSad (local.get $a) (local.get $e)) (call $avifSad (local.get $b) (local.get $f)))
      (i32x4.add (call $avifSad (local.get $c) (local.get $g)) (call $avifSad (local.get $d) (local.get $h))))))
    (local.set $best (call $avifSum4 (i32x4.add
      (i32x4.add (call $avifSad (local.get $a) (v128.load (global.get $avifPred4))) (call $avifSad (local.get $b) (v128.load (i32.add (global.get $avifPred4) (i32.const 16)))))
      (i32x4.add (call $avifSad (local.get $c) (v128.load (i32.add (global.get $avifPred4) (i32.const 32)))) (call $avifSad (local.get $d) (v128.load (i32.add (global.get $avifPred4) (i32.const 48))))))))
    (if (i32.lt_u (i32.add (i32.mul (local.get $cost) (i32.const 3)) (global.get $avifQ)) (local.get $best)) (then
      (global.set $avifMode (select (i32.const 4) (i32.const 3) (i32.and (local.get $x) (i32.const 4))))
      (v128.store (global.get $avifPred4) (local.get $e))
      (v128.store (i32.add (global.get $avifPred4) (i32.const 16)) (local.get $f))
      (v128.store (i32.add (global.get $avifPred4) (i32.const 32)) (local.get $g))
      (v128.store (i32.add (global.get $avifPred4) (i32.const 48)) (local.get $h)))))
