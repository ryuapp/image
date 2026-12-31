  ;; The superblock scan advances horizontally. At x=0 no left edge is read,
  ;; so only the current 64 rows of reconstructed samples are live.

  ;; See NOTICE.md for the AV1 probability and quantization tables.
  (global $avifPart i32 (i32.const 0))
  (global $avifPart8 i32 (i32.const 0))
  (global $avifTableSize i32 (i32.const 1546))
  (data $avifTables
    "\ed\3c\c1\51\fb\5f\52\68\10\6c\95\70\a1\73\6b\77\9e\7c\00\80\00\00\f5\1e\23\2b\91\41\c6\57\a3\5d"
    "\d3\61\1b\68\1d\70\8a\74\00\80\00\00\26\15\d5\33\07\3b\08\50\58\57\b4\5f\c1\63\e0\66\75\7d\00\80"
    "\00\00\66\0a\da\18\a6\21\7c\51\0d\5a\ca\60\44\67\b5\6c\c3\79\00\80\00\00\1e\48\b8\51\54\5a\ff\6b"
    "\43\6e\79\71\4f\73\e2\75\38\7b\00\80\00\00\09\1e\64\23\18\2f\a0\61\3c\64\46\66\47\69\89\6d\7c\71"
    "\00\80\00\00\7f\17\31\23\4e\27\e0\5f\41\63\b1\67\bf\69\86\6b\2f\7d\00\80\00\00\72\05\a0\08\ec\0a"
    "\c6\6f\85\71\1a\73\90\74\e9\75\9b\7c\00\80\00\00\a9\4e\2b\54\26\5a\7e\73\8d\74\35\76\3c\77\ac\78"
    "\ec\7b\00\80\00\00\4c\1a\42\1d\19\25\28\6d\5a\6e\63\6f\29\71\be\73\98\75\00\80\00\00\39\17\ef\1d"
    "\9c\20\0b\70\bd\71\35\74\70\75\5a\76\ee\7d\00\80\00\00\66\03\bc\04\cf\05\de\79\a2\7a\56\7b\ff\7b"
    "\89\7c\4c\7e\00\80\00\00\bc\4a\a6\63\b8\76\00\80\00\00\68\36\8f\4d\7c\6f\00\80\00\00\ea\30\7f\5c"
    "\d5\6f\00\80\00\00\a8\26\5f\49\fd\64\00\80\00\00\b7\7b\00\80\00\00\e4\3c\83\42\8a\4b\fa\4e\ca\50"
    "\76\52\41\55\cc\5a\7d\5e\05\6e\a5\71\02\77\00\80\00\00\a7\28\c8\2b\64\32\7d\33\ff\35\5f\37\33\3a"
    "\28\3d\72\3e\76\4e\03\52\b7\57\94\5e\00\80\00\00\69\7c\00\80\00\00\04\17\00\80\00\00\50\2f\00\80"
    "\00\00\af\55\00\80\00\00\41\4f\00\80\00\00\51\6b\00\80\00\00\e7\7e\00\80\00\00\e6\1d\00\80\00\00"
    "\11\4c\00\80\00\00\20\75\00\80\00\00\e9\26\00\80\00\00\22\76\00\80\00\00\75\7d\00\80\00\00\48\03"
    "\0f\04\bc\07\1f\13\00\80\00\00\af\0c\56\13\d8\25\e3\38\00\80\00\00\41\42\00\80\00\00\47\43\00\80"
    "\00\00\c5\1d\00\80\00\00\7d\4a\00\80\00\00\fd\57\00\80\00\00\41\34\00\80\00\00\80\3e\00\80\00\00"
    "\00\33\00\80\00\00\80\49\00\80\00\00\80\3b\00\80\00\00\80\32\00\80\00\00\80\43\00\80\00\00\ad\45"
    "\7f\71\00\80\00\00\a0\73\d6\7a\00\80\00\00\7c\78\86\7c\00\80\00\00\5e\61\14\71\00\80\00\00\75\53"
    "\4a\75\00\80\00\00\30\77\a7\7e\00\80\00\00\aa\7b\6d\7f\00\80\00\00\be\73\89\7c\00\80\00\00\c2\0f"
    "\e2\22\b7\31\00\80\00\00\a2\46\2d\74\85\7c\00\80\00\00\34\31\0c\66\1d\77\00\80\00\00\e6\24\7e\52"
    "\7d\69\00\80\00\00\a4\18\25\3b\1f\53\00\80\00\00\9f\09\d5\18\37\26\00\80\00\00\bb\50\52\77\b9\7c"
    "\00\80\00\00\f3\32\0b\66\b6\75\00\80\00\00\d7\1f\45\49\ca\60\00\80\00\00\87\14\27\32\c8\48\00\80"
    "\00\00\04\0b\26\1c\99\2b\00\80\00\00\00\20\00\40\00\60\00\80\00\00\00\20\00\40\00\60\00\80\00\00"
    "\00\20\00\40\00\60\00\80\00\00\00\20\00\40\00\60\00\80\00\00\00\20\00\40\00\60\00\80\00\00\00\20"
    "\00\40\00\60\00\80\00\00\00\20\00\40\00\60\00\80\00\00\00\20\00\40\00\60\00\80\00\00\00\20\00\40"
    "\00\60\00\80\00\00\00\20\00\40\00\60\00\80\00\00\78\3d\a1\6b\8c\77\00\80\00\00\ca\2b\f2\5c\73\70"
    "\00\80\00\00\3b\17\32\36\f5\4c\00\80\00\00\77\10\6b\24\43\36\00\80\00\00\11\0b\3e\19\4b\27\00\80"
    "\00\00\9e\18\3c\40\01\55\00\80\00\00\00\5a\32\7b\db\7e\00\80\00\00\5c\3b\24\6f\08\7b\00\80\00\00"
    "\24\27\a2\59\62\6f\00\80\00\00\85\19\de\41\cd\5b\00\80\00\00\d2\0d\58\26\e4\3a\00\80\00\00\7c\5f"
    "\83\7c\0d\7f\00\80\00\00\09\3e\fc\70\93\7b\00\80\00\00\c2\26\59\59\32\6f\00\80\00\00\7f\19\46\42"
    "\8b\5c\00\80\00\00\12\10\27\2c\44\43\00\80\00\00\00\20\00\40\00\60\00\80\00\00\00\20\00\40\00\60"
    "\00\80\00\00\00\20\00\40\00\60\00\80\00\00\00\20\00\40\00\60\00\80\00\00\00\20\00\40\00\60\00\80"
    "\00\00\00\20\00\40\00\60\00\80\00\00\00\20\00\40\00\60\00\80\00\00\00\20\00\40\00\60\00\80\00\00"
    "\00\20\00\40\00\60\00\80\00\00\00\20\00\40\00\60\00\80\00\00\e9\4e\32\78\d1\7d\00\80\00\00\a2\39"
    "\a7\6d\1a\7a\00\80\00\00\ba\20\da\4e\95\67\00\80\00\00\1c\17\c3\3b\da\55\00\80\00\00\ac\10\3f\2d"
    "\ed\45\00\80\00\00\da\37\ee\50\6e\5e\00\80\00\00\f8\30\91\4c\ed\5c\00\80\00\00\08\22\cb\3a\2f\4c"
    "\00\80\00\00\1a\18\3f\2c\4a\3c\00\80\00\00\86\12\de\22\fa\30\00\80\00\00\db\0e\95\1c\32\29\00\80"
    "\00\00\a0\06\f5\0c\07\13\00\80\00\00\38\38\ef\4d\e4\58\00\80\00\00\6a\3e\b2\5a\c2\68\00\80\00\00"
    "\9b\2f\12\4c\51\5d\00\80\00\00\d8\23\18\3d\23\4f\00\80\00\00\9c\1b\6f\31\84\42\00\80\00\00\18\16"
    "\ca\28\88\38\00\80\00\00\14\0a\80\13\4c\1c\00\80\00\00\68\2f\81\46\b2\53\00\80\00\00\d8\35\f1\50"
    "\a1\5f\00\80\00\00\54\2a\d5\44\8c\55\00\80\00\00\b4\20\6c\38\9f\49\00\80\00\00\7b\19\03\2e\80\3e"
    "\00\80\00\00\d9\14\aa\26\c0\35\00\80\00\00\da\0b\e4\16\0e\21\00\80\00\00\5f\3e\79\59\ae\66\00\80"
    "\00\00\de\34\ae\50\03\60\00\80\00\00\20\25\dc\3e\37\50\00\80\00\00\3f\1b\18\31\07\42\00\80\00\00"
    "\f4\14\6b\27\c4\36\00\80\00\00\05\11\b2\20\51\2e\00\80\00\00\ca\09\46\13\32\1c\00\80\00\00\f8\59"
    "\8f\70\d8\78\00\80\00\00\54\4c\50\68\17\74\00\80\00\00\36\3b\b9\59\d9\69\00\80\00\00\90\2c\b1\49"
    "\62\5c\00\80\00\00\b5\22\58\3c\1a\4f\00\80\00\00\c4\1b\35\32\08\44\00\80\00\00\87\10\69\1f\d8\2c"
    "\00\80\00\00\6f\4d\7a\67\e4\71\00\80\00\00\ca\49\49\65\04\71\00\80\00\00\2c\3d\c3\5b\29\6b\00\80"
    "\00\00\73\2f\40\4d\a8\5f\00\80\00\00\00\26\86\41\91\54\00\80\00\00\ef\1e\c5\37\7a\4a\00\80\00\00"
    "\40\15\ba\27\69\37\00\80\00\00"
  )
  ;; AVIF template. size 266, ispe 180, iloc 109
  (data $avifHeader0
    "\00\00\00\1c\66\74\79\70\61\76\69\66\00\00\00\00\61\76\69\66\6d\69\66\31\6d\69\61\66\00\00\00\e6"
    "\6d\65\74\61\00\00\00\00\00\00\00\21\68\64\6c\72\00\00\00\00\00\00\00\00\70\69\63\74\00\00\00\00"
    "\00\00\00\00\00\00\00\00\00\00\00\00\0e\70\69\74\6d\00\00\00\00\00\01\00\00\00\1e\69\6c\6f\63\00"
    "\00\00\00\44\00\00\01\00\01\00\00\00\01\00\00\00\00\00\00\00\00\00\00\00\23\69\69\6e\66\00\00\00"
    "\00\00\01\00\00\00\15\69\6e\66\65\02\00\00\00\00\01\00\00\61\76\30\31\00\00\00\00\6a\69\70\72\70"
    "\00\00\00\4b\69\70\63\6f\00\00\00\14\69\73\70\65\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\10"
    "\70\69\78\69\00\00\00\00\03\08\08\08\00\00\00\0c\61\76\31\43\81\2c\00\00\00\00\00\13\63\6f\6c\72"
    "\6e\63\6c\78\00\01\00\0d\00\00\80\00\00\00\17\69\70\6d\61\00\00\00\00\00\00\00\01\00\01\04\01\02"
    "\83\04\00\00\00\08\6d\64\61\74"
  )
  ;; AVIF template. size 416, ispe 241, iloc 109
  (data $avifHeader1
    "\00\00\00\1c\66\74\79\70\61\76\69\66\00\00\00\00\61\76\69\66\6d\69\66\31\6d\69\61\66\00\00\01\7c"
    "\6d\65\74\61\00\00\00\00\00\00\00\21\68\64\6c\72\00\00\00\00\00\00\00\00\70\69\63\74\00\00\00\00"
    "\00\00\00\00\00\00\00\00\00\00\00\00\0e\70\69\74\6d\00\00\00\00\00\01\00\00\00\2c\69\6c\6f\63\00"
    "\00\00\00\44\00\00\02\00\01\00\00\00\01\00\00\00\00\00\00\00\00\00\02\00\00\00\01\00\00\00\00\00"
    "\00\00\00\00\00\00\38\69\69\6e\66\00\00\00\00\00\02\00\00\00\15\69\6e\66\65\02\00\00\00\00\01\00"
    "\00\61\76\30\31\00\00\00\00\15\69\6e\66\65\02\00\00\00\00\02\00\00\61\76\30\31\00\00\00\00\1a\69"
    "\72\65\66\00\00\00\00\00\00\00\0e\61\75\78\6c\00\02\00\01\00\01\00\00\00\c3\69\70\72\70\00\00\00"
    "\9d\69\70\63\6f\00\00\00\14\69\73\70\65\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\10\70\69\78"
    "\69\00\00\00\00\03\08\08\08\00\00\00\0c\61\76\31\43\81\2c\00\00\00\00\00\13\63\6f\6c\72\6e\63\6c"
    "\78\00\01\00\0d\00\00\80\00\00\00\0e\70\69\78\69\00\00\00\00\01\08\00\00\00\0c\61\76\31\43\81\0c"
    "\1c\00\00\00\00\38\61\75\78\43\00\00\00\00\75\72\6e\3a\6d\70\65\67\3a\6d\70\65\67\42\3a\63\69\63"
    "\70\3a\73\79\73\74\65\6d\73\3a\61\75\78\69\6c\69\61\72\79\3a\61\6c\70\68\61\00\00\00\00\1e\69\70"
    "\6d\61\00\00\00\00\00\00\00\02\00\01\04\01\02\83\04\00\02\04\01\05\86\87\00\00\00\08\6d\64\61\74"
  )

  ;; AV1 range coder. low tracks the lower endpoint, bits the pending bits
  ;; above the 15-bit fractional part. Carry propagates through 0xff runs.
  (global $avifOut (mut i32) (i32.const 0))
  (global $avifLow (mut i64) (i64.const 0))
  (global $avifRange (mut i32) (i32.const 32768))
  (global $avifBits (mut i32) (i32.const 0))
  (func $avifMin (param $x i32) (param $y i32) (result i32)
    (select (local.get $x) (local.get $y) (i32.lt_u (local.get $x) (local.get $y))))
  (func $avifLog (param $x i32) (result i32)
    (i32.sub (i32.const 31) (i32.clz (local.get $x))))
  (func $avifSpan (param $p i32) (param $n i32)
    (call $requireSpan (local.get $p) (local.get $n) (i32.shl (memory.size) (i32.const 16))))
  (func $avifCarry (param $byte i32) (local $p i32) (local $carryVal i32)
    (local.set $p (global.get $avifOut))
    (if (i32.ge_u (local.get $byte) (i32.const 256))
      (then (local.set $carryVal (i32.shr_u (local.get $byte) (i32.const 8))) (loop $carry
        (local.set $p (i32.sub (local.get $p) (i32.const 1)))
        (if (i32.lt_u (local.get $p) (global.get $avifDest)) (then unreachable))
        (call $avifSpan (local.get $p) (i32.const 1))
        (local.set $carryVal (i32.add (i32.load8_u (local.get $p)) (local.get $carryVal)))
        (i32.store8 (local.get $p) (local.get $carryVal))
        (local.set $carryVal (i32.shr_u (local.get $carryVal) (i32.const 8)))
        (br_if $carry (local.get $carryVal))))))
  ;; Reserve the next write only. The allocator already rounds to 64 KiB pages.
  (func $avifEmit (param $byte i32)
    (call $avifCarry (local.get $byte))
    (if (i32.ge_u (global.get $avifOut) (i32.shl (memory.size) (i32.const 16)))
      (then (call $mmReserve (global.get $avifOut) (i32.const 1))))
    (call $avifSpan (global.get $avifOut) (i32.const 1))
    (i32.store8 (global.get $avifOut) (local.get $byte))
    (global.set $avifOut (i32.add (global.get $avifOut) (i32.const 1))))
  ;; Keep up to 31 pending bits above the 15 range bits. Even a
  ;; 15-bit normalization and a carry fit in the 64-bit accumulator.
  (func $avifWord (local $s i64) (local $word i64) (local $p i32)
    (global.set $avifBits (i32.sub (global.get $avifBits) (i32.const 32)))
    (local.set $s (i64.extend_i32_u (i32.add (global.get $avifBits) (i32.const 15))))
    (local.set $word (i64.shr_u (global.get $avifLow) (local.get $s)))
    (global.set $avifLow (i64.and (global.get $avifLow)
      (i64.sub (i64.shl (i64.const 1) (local.get $s)) (i64.const 1))))
    ;; Only the first byte can carry into the preceding word.
    (call $avifCarry (i32.wrap_i64 (i64.shr_u (local.get $word) (i64.const 24))))
    (local.set $p (global.get $avifOut))
    (if (i32.gt_u (i32.add (local.get $p) (i32.const 4)) (i32.shl (memory.size) (i32.const 16)))
      (then (call $mmReserve (local.get $p) (i32.const 4))))
    (call $avifBe (local.get $p) (i32.wrap_i64 (local.get $word)))
    (global.set $avifOut (i32.add (local.get $p) (i32.const 4))))
  (func $avifFlush (param $n i32) (local $s i64)
    (loop $bytes
      (local.set $s (i64.extend_i32_u (i32.add (global.get $avifBits) (i32.const 7))))
      (call $avifEmit (i32.wrap_i64 (i64.shr_u (global.get $avifLow) (local.get $s))))
      (global.set $avifLow (i64.and (global.get $avifLow)
        (i64.sub (i64.shl (i64.const 1) (local.get $s)) (i64.const 1))))
      (global.set $avifBits (i32.sub (global.get $avifBits) (i32.const 8)))
      (br_if $bytes (local.tee $n (i32.sub (local.get $n) (i32.const 1))))))
  ;; Trial coding uses the same range intervals and adaptive CDF updates
  ;; as the final writer. Only the number of normalization shifts matters
  ;; for the rate, so no trial can emit a byte or carry into the header.
  (global $avifTrial (mut i32) (i32.const 0))
  (global $avifShifts (mut i32) (i32.const 0))
  ;; log2(range / 32768) in Q8. The normalized range is in [32768,65536).
  (func $avifFraction (param $range i32) (result i32)
    (local $x i32)
    (local.set $x (i32.shr_u (i32.sub (local.get $range) (i32.const 32768)) (i32.const 3)))
    (i32.shr_u (i32.mul (local.get $x)
      (i32.sub (i32.const 5512) (i32.shr_u (i32.mul (local.get $x) (i32.const 1416)) (i32.const 12))))
      (i32.const 16)))
  (func $avifRate (param $uv i32) (param $u i32) (param $l i32) (param $second i32) (result i32)
    (local $range i32) (local $rate i32) (local $tx i32) (local $saved v128)
    ;; Only the selected mode's transform CDF can change during a probe.
    (local.set $tx (call $avifTxTable))
    (local.set $saved (v128.load (local.get $tx)))
    ;; Back up coefficient CDFs, including adaptation counters.
    ;; The first probe always restores both tables. The second probe
    ;; starts from the same state and reuses that snapshot.
    (if (i32.eqz (local.get $second)) (then
      (memory.copy (global.get $avifTrialCdfs) (global.get $avifCoeffCdfs) (i32.const 1178))))
    (local.set $range (global.get $avifRange))
    (global.set $avifTrial (i32.const 1))
    (global.set $avifShifts (i32.const 0))
    (drop (call $avifCodeBlock (local.get $uv) (local.get $u) (local.get $l)))
    (global.set $avifTrial (i32.const 0))
    (local.set $rate (i32.add (i32.shl (global.get $avifShifts) (i32.const 8))
      (i32.sub (call $avifFraction (local.get $range)) (call $avifFraction (global.get $avifRange)))))
    (global.set $avifRange (local.get $range))
    (memory.copy (global.get $avifCoeffCdfs) (global.get $avifTrialCdfs) (i32.const 1178))
    (v128.store (local.get $tx) (local.get $saved))
    (local.get $rate))
  (func $avifInterval (param $hi i32) (param $lo i32) (local $d i32)
    (local $prev i32)
    (local.set $prev (global.get $avifRange))
    (global.set $avifRange (i32.sub (local.get $hi) (local.get $lo)))
    (local.set $d (i32.sub (i32.clz (global.get $avifRange)) (i32.const 16)))
    (global.set $avifRange (i32.shl (global.get $avifRange) (local.get $d)))
    (if (global.get $avifTrial)
      (then (global.set $avifShifts (i32.add (global.get $avifShifts) (local.get $d))))
      (else
        (global.set $avifLow (i64.shl (i64.add (global.get $avifLow)
          (i64.extend_i32_u (i32.sub (local.get $prev) (local.get $hi)))) (i64.extend_i32_u (local.get $d))))
        (global.set $avifBits (i32.add (global.get $avifBits) (local.get $d)))
        (if (i32.ge_u (global.get $avifBits) (i32.const 32)) (then (call $avifWord))))))
  (func $avifBound (param $inverse i32) (param $remaining i32) (result i32)
    (i32.add (i32.shl (local.get $remaining) (i32.const 2))
      (i32.shr_u (i32.mul (i32.shr_u (global.get $avifRange) (i32.const 8))
        (i32.shr_u (local.get $inverse) (i32.const 6))) (i32.const 1))))
  (func $avifBit (param $b i32) (local $cut i32)
    (local.set $cut (call $avifBound (i32.const 16384) (i32.const 1)))
    (call $avifInterval (select (local.get $cut) (global.get $avifRange) (local.get $b))
      (select (i32.const 0) (local.get $cut) (local.get $b))))
  (func $avifLiteral (param $x i32) (param $n i32)
    (block $done (loop $more
      (br_if $done (i32.eqz (local.get $n)))
      (local.set $n (i32.sub (local.get $n) (i32.const 1)))
      (call $avifBit (i32.and (i32.shr_u (local.get $x) (local.get $n)) (i32.const 1)))
      (br $more))))
  ;; Fixed AV1 alphabets: use one packed load of the bounds and
  ;; derive both ends of the interval without branching on the symbol.
  (func $avifBinary (param $p i32) (param $v i32)
    (local $x i32) (local $cut i32) (local $cnt i32) (local $r i32)
    (call $avifSpan (local.get $p) (i32.const 6))
    (local.set $x (i32.load16_u (local.get $p)))
    (local.set $cut (call $avifBound (i32.sub (i32.const 32768) (local.get $x)) (i32.const 1)))
    (call $avifInterval (select (local.get $cut) (global.get $avifRange) (local.get $v))
      (select (i32.const 0) (local.get $cut) (local.get $v)))
    (local.set $cnt (i32.load16_u offset=4 (local.get $p)))
    (i32.store16 offset=4 (local.get $p) (call $avifMin (i32.const 32) (i32.add (local.get $cnt) (i32.const 1))))
    (local.set $r (i32.add (i32.const 4) (i32.shr_u (local.get $cnt) (i32.const 4))))
    (i32.store16 (local.get $p)
      (select (i32.sub (local.get $x) (i32.shr_u (local.get $x) (local.get $r)))
        (i32.add (local.get $x) (i32.shr_u (i32.sub (i32.const 32768) (local.get $x)) (local.get $r)))
        (local.get $v))))
  (func $avifFour (param $p i32) (param $v i32)
    (local $packed i64) (local $shift i64) (local $cdf v128)
    (local $cnt i32) (local $r i32) (local $rem i32)
    (call $avifSpan (local.get $p) (i32.const 10))
    (local.set $packed (i64.load (local.get $p)))
    (local.set $shift (i64.extend_i32_u (i32.shl (local.get $v) (i32.const 4))))
    (local.set $rem (i32.sub (i32.const 4) (local.get $v)))
    (call $avifInterval
      (select (call $avifBound (i32.sub (i32.const 32768) (i32.and (i32.const 65535)
        (i32.wrap_i64 (i64.shr_u (i64.shl (local.get $packed) (i64.const 16)) (local.get $shift))))) (local.get $rem))
        (global.get $avifRange) (local.get $v))
      (call $avifBound (i32.sub (i32.const 32768) (i32.and (i32.const 65535)
        (i32.wrap_i64 (i64.shr_u (local.get $packed) (local.get $shift))))) (i32.sub (local.get $rem) (i32.const 1))))
    (local.set $cnt (i32.load16_u offset=8 (local.get $p)))
    (i32.store16 offset=8 (local.get $p) (call $avifMin (i32.const 32) (i32.add (local.get $cnt) (i32.const 1))))
    (local.set $r (i32.add (i32.const 5) (i32.shr_u (local.get $cnt) (i32.const 4))))
    ;; The last lane is always 32768, so its upward adjustment is zero.
    (local.set $cdf (i64x2.splat (local.get $packed)))
    (v128.store64_lane 0 (local.get $p) (call $avifAdapt (local.get $cdf) (local.get $v) (local.get $r))))
  (func $avifAdapt (param $cdf v128) (param $v i32) (param $r i32) (result v128)
    (v128.bitselect
      (i16x8.sub (local.get $cdf) (i16x8.shr_u (local.get $cdf) (local.get $r)))
      (i16x8.add (local.get $cdf) (i16x8.shr_u
        (i16x8.sub (i16x8.splat (i32.const 32768)) (local.get $cdf)) (local.get $r)))
      (i16x8.lt_s (v128.const i16x8 0 1 2 3 4 5 6 7) (i16x8.splat (local.get $v)))))
  (func $avifSym (param $p i32) (param $n i32) (param $v i32)
    (local $point i32) (local $end i32) (local $cnt i32) (local $r i32)
    (local $first v128) (local $rem i32)
    ;; The final cumulative bound is followed by a 16-bit adaptation count.
    (if (i32.or (i32.ge_u (local.get $v) (local.get $n))
      (i32.gt_u (local.get $n) (i32.const 16))) (then unreachable))
    (call $avifSpan (local.get $p) (i32.add (i32.shl (local.get $n) (i32.const 1)) (i32.const 2)))
    (local.set $point (i32.add (local.get $p) (i32.mul (local.get $v) (i32.const 2))))
    (local.set $rem (i32.sub (local.get $n) (local.get $v)))
    (call $avifInterval
      (if (result i32) (local.get $v)
        (then (call $avifBound (i32.sub (i32.const 32768)
          (i32.load16_u (i32.sub (local.get $point) (i32.const 2)))) (local.get $rem)))
        (else (global.get $avifRange)))
      (call $avifBound (i32.sub (i32.const 32768) (i32.load16_u (local.get $point)))
        (i32.sub (local.get $rem) (i32.const 1))))
    ;; Update this distribution in place, with a saturating use counter.
    (local.set $end (i32.add (local.get $p) (i32.mul (local.get $n) (i32.const 2))))
    (local.set $cnt (i32.load16_u (local.get $end)))
    (local.set $r (i32.add (i32.add (i32.const 4) (i32.ge_u (local.get $n) (i32.const 4)))
      (i32.shr_u (local.get $cnt) (i32.const 4))))
    (local.set $cnt (call $avifMin (i32.const 32) (i32.add (local.get $cnt) (i32.const 1))))
    ;; The remaining AV1 alphabets have 3, 5, 7, 10, 13 or 14 symbols.
    ;; Leave the final 32768 bound unchanged and update only this table.
    (if (i32.eq (local.get $n) (i32.const 3)) (then
      (v128.store32_lane 0 (local.get $p)
        (call $avifAdapt (v128.load32_zero (local.get $p)) (local.get $v) (local.get $r)))
      (i32.store16 (local.get $end) (local.get $cnt))
      (return)))
    (if (i32.eq (local.get $n) (i32.const 5)) (then
      (v128.store64_lane 0 (local.get $p)
        (call $avifAdapt (v128.load64_zero (local.get $p)) (local.get $v) (local.get $r)))
      (i32.store16 (local.get $end) (local.get $cnt))
      (return)))
    ;; The seven-symbol alphabet includes its counter in the last lane.
    (if (i32.lt_u (local.get $n) (i32.const 7)) (then unreachable))
    (local.set $first (call $avifAdapt (v128.load (local.get $p)) (local.get $v) (local.get $r)))
    ;; Larger tables fit in two overlapping vectors. Both loads precede
    ;; either store, so a shared lane is always adapted exactly once.
    (if (i32.gt_u (local.get $n) (i32.const 8)) (then
      (local.set $point (i32.sub (local.get $end) (i32.const 16)))
      (v128.store (local.get $point) (call $avifAdapt (v128.load (local.get $point))
        (i32.sub (i32.const 8) (local.get $rem)) (local.get $r)))))
    (v128.store (local.get $p) (local.get $first))
    (i32.store16 (local.get $end) (local.get $cnt)))
  (func $avifFinish
    ;; Choose a point inside the last interval ending in 1 followed by zeros.
    (global.set $avifLow (i64.or (i64.const 16384)
      (i64.and (i64.add (global.get $avifLow) (i64.const 16383)) (i64.const -32768))))
    (call $avifFlush (i32.add (i32.const 1) (i32.shr_u (global.get $avifBits) (i32.const 3)))))

  ;; One scan byte holds the coefficient offset (row << 5 | column << 2)
  ;; and the base-range context group in the two low bits. Group 0 is DC,
  ;; group 1 covers its three neighbours, group 2 covers the rest.
  (data $avifScanOrder "\00\05\21\42\25\0a\0e\2a\46\62\66\4a\2e\4e\6a\6e")
  (func $avifScanEntry (param $i i32) (result i32) (call $avif.avifScan4.i32.load8_u (local.get $i)))
  (func $avifValue (param $entry i32) (result i32)
    (call $avif.avifLevels.i32.load (i32.and (local.get $entry) (i32.const 0x6c))))
  (func $avifAbs (param $x i32) (result i32)
    (select (i32.sub (i32.const 0) (local.get $x)) (local.get $x) (i32.lt_s (local.get $x) (i32.const 0))))
  (func $avifMag (param $p i32) (result i32)
    (i32.add (i32.load8_u offset=1 (local.get $p))
      (i32.add (i32.load8_u offset=8 (local.get $p)) (i32.load8_u offset=9 (local.get $p)))))
  (func $avifIndex (param $base i32) (param $stride i32) (param $i i32) (result i32)
    (i32.add (local.get $base) (i32.mul (local.get $stride) (local.get $i))))

  ;; The pruned 8x8 DCT shares the first three scan positions with 4x4.
  (func $avifCoeff (param $uv i32) (param $mask i32) (param $dc i32)
    (local $end i32)
    (local $i i32) (local $j i32) (local $a i32) (local $ctx i32)
    (local $x i32) (local $v i32) (local $t i32)
    (local.set $end (i32.sub (i32.const 31) (i32.clz (local.get $mask))))
    (local.set $t (if (result i32) (local.get $end)
      (then (i32.add (i32.const 1) (call $avifLog (local.get $end)))) (else (i32.const 0))))
    (call $avifSym (call $avifIndex (global.get $avifEob) (i32.const 12) (local.get $uv))
      (i32.const 5) (local.get $t))
    (if (i32.ge_u (local.get $t) (i32.const 2)) (then
      (local.set $i (i32.sub (local.get $t) (i32.const 2)))
      (call $avifBinary (call $avifIndex (call $avifIndex (global.get $avifExtra) (i32.const 18) (local.get $uv))
        (i32.const 6) (local.get $i))
        (i32.and (i32.shr_u (local.get $end) (local.get $i)) (i32.const 1)))
      (call $avifLiteral (local.get $end) (local.get $i))))
    (local.set $i (local.get $end))
    (loop $back
      (local.set $j (call $avifScanEntry (local.get $i)))
      (local.set $a (call $avifAbs (call $avifValue (local.get $j))))
      (local.set $v (call $avifMin (local.get $a) (i32.const 3)))
      (if (i32.eq (local.get $i) (local.get $end))
        (then
          (local.set $ctx (i32.add (i32.gt_u (local.get $i) (i32.const 0))
            (i32.add (i32.gt_u (local.get $i) (i32.const 2)) (i32.gt_u (local.get $i) (i32.const 4)))))
          (call $avifSym (call $avifIndex (call $avifIndex (global.get $avifLast) (i32.const 32) (local.get $uv))
            (i32.const 8) (local.get $ctx)) (i32.const 3) (i32.sub (local.get $v) (i32.const 1))))
        (else
          (local.set $ctx (call $avif.avifBaseContexts.i32.load8_u (local.get $i)))
          (call $avifFour (call $avifIndex (call $avifIndex (global.get $avifBase) (i32.const 260) (local.get $uv))
            (i32.const 10) (local.get $ctx)) (local.get $v))))
      (if (i32.eq (local.get $v) (i32.const 3)) (then
        (local.set $ctx (call $avifMin (i32.const 6)
          (i32.shr_u (i32.add (i32.const 1) (call $avifMag (i32.add
            (i32.shr_u (local.get $j) (i32.const 2)) (global.get $avifPadding)))) (i32.const 1))))
        (local.set $ctx (i32.add (local.get $ctx)
          (i32.mul (i32.and (local.get $j) (i32.const 3)) (i32.const 7))))
        (local.set $x (call $avifIndex (call $avifIndex (global.get $avifBr) (i32.const 210) (local.get $uv))
          (i32.const 10) (local.get $ctx)))
        (local.set $t (i32.sub (call $avifMin (local.get $a) (i32.const 15)) (i32.const 3)))
        (local.set $ctx (i32.const 4))
        (loop $brLoop
          (call $avifFour (local.get $x) (call $avifMin (local.get $t) (i32.const 3)))
          (local.set $t (i32.sub (local.get $t) (i32.const 3)))
          (local.set $ctx (i32.sub (local.get $ctx) (i32.const 1)))
          (br_if $brLoop (i32.and (i32.ne (local.get $ctx) (i32.const 0)) (i32.ge_s (local.get $t) (i32.const 0)))))))
      (local.set $i (i32.sub (local.get $i) (i32.const 1)))
      (br_if $back (i32.ge_s (local.get $i) (i32.const 0))))
    ;; Sign and escape bits occur only for nonzero coefficients.
    (loop $forward
      (local.set $i (i32.ctz (local.get $mask)))
      (local.set $x (call $avifValue (call $avifScanEntry (local.get $i))))
      (local.set $v (i32.lt_s (local.get $x) (i32.const 0)))
      (if (local.get $i) (then (call $avifBit (local.get $v)))
        (else (call $avifBinary (call $avifIndex (call $avifIndex (global.get $avifSign) (i32.const 18) (local.get $uv))
          (i32.const 6) (local.get $dc)) (local.get $v))))
      (local.set $a (call $avifAbs (local.get $x)))
      (if (i32.gt_u (local.get $a) (i32.const 14)) (then
        (local.set $a (i32.sub (local.get $a) (i32.const 14)))
        (call $avifLiteral (local.get $a) (i32.add (i32.const 1) (i32.mul (i32.const 2) (call $avifLog (local.get $a)))))))
      (local.set $mask (i32.and (local.get $mask) (i32.sub (local.get $mask) (i32.const 1))))
      (br_if $forward (local.get $mask))))

  ;; Reversible Walsh-Hadamard lifting. Each lane is an independent column.
  (func $avifWht (param $a v128) (param $b v128) (param $c v128) (param $d v128)
    (result v128 v128 v128 v128) (local $e v128)
    (local.set $a (i32x4.add (local.get $a) (local.get $b)))
    (local.set $d (i32x4.sub (local.get $d) (local.get $c)))
    (local.set $e (i32x4.shr_s (i32x4.sub (local.get $a) (local.get $d)) (i32.const 1)))
    (local.set $b (i32x4.sub (local.get $e) (local.get $b)))
    (local.set $c (i32x4.sub (local.get $e) (local.get $c)))
    (i32x4.sub (local.get $a) (local.get $c)) (local.get $c)
    (i32x4.add (local.get $d) (local.get $b)) (local.get $b))
  ;; Quantizer-dependent CDF banks for qindex 21..60, 61..120, 121..255.
  (data $avifBanks
    "\a3\76\00\80\00\00\92\1d\00\80\00\00\63\33\00\80\00\00\0f\51\00\80\00\00\e9\51\00\80\00\00\bb\69"
    "\00\80\00\00\0d\7d\00\80\00\00\77\15\00\80\00\00\16\46\00\80\00\00\78\6e\00\80\00\00\00\40\00\80"
    "\00\00\00\40\00\80\00\00\00\40\00\80\00\00\4d\08\f7\09\2d\14\f2\22\00\80\00\00\d5\1d\1a\25\b3\37"
    "\a4\4a\00\80\00\00\3f\44\00\80\00\00\ff\4e\00\80\00\00\5d\2c\00\80\00\00\6f\4f\00\80\00\00\a3\54"
    "\00\80\00\00\e2\39\00\80\00\00\80\3e\00\80\00\00\00\33\00\80\00\00\80\49\00\80\00\00\80\3b\00\80"
    "\00\00\80\32\00\80\00\00\80\43\00\80\00\00\98\44\c0\74\00\80\00\00\e7\73\3d\7b\00\80\00\00\1f\79"
    "\38\7d\00\80\00\00\96\6a\36\75\00\80\00\00\e2\67\ec\79\00\80\00\00\e8\79\46\7f\00\80\00\00\5b\7c"
    "\7d\7f\00\80\00\00\83\77\ce\7d\00\80\00\00\99\17\4e\2e\37\3e\00\80\00\00\66\4f\b9\78\fb\7d\00\80"
    "\00\00\54\37\cf\68\05\78\00\80\00\00\20\26\a7\50\d9\67\00\80\00\00\10\19\69\3a\e3\52\00\80\00\00"
    "\96\0b\ef\1b\8b\2a\00\80\00\00\0f\5c\8e\7a\fe\7d\00\80\00\00\82\3a\18\6b\e2\78\00\80\00\00\da\24"
    "\01\4f\8e\66\00\80\00\00\02\1a\de\38\37\50\00\80\00\00\4c\0f\e5\21\bd\32\00\80\00\00\00\20\00\40"
    "\00\60\00\80\00\00\00\20\00\40\00\60\00\80\00\00\00\20\00\40\00\60\00\80\00\00\00\20\00\40\00\60"
    "\00\80\00\00\00\20\00\40\00\60\00\80\00\00\00\20\00\40\00\60\00\80\00\00\00\20\00\40\00\60\00\80"
    "\00\00\00\20\00\40\00\60\00\80\00\00\00\20\00\40\00\60\00\80\00\00\00\20\00\40\00\60\00\80\00\00"
    "\a8\46\69\73\63\7b\00\80\00\00\06\33\f3\64\79\75\00\80\00\00\ec\22\bb\41\eb\56\00\80\00\00\e6\1d"
    "\a4\33\35\46\00\80\00\00\65\16\4c\28\78\38\00\80\00\00\07\21\3b\4a\30\5f\00\80\00\00\0b\5c\15\7d"
    "\5c\7f\00\80\00\00\6d\3f\06\73\bf\7c\00\80\00\00\e4\29\bf\5d\ae\72\00\80\00\00\45\1a\78\44\60\5f"
    "\00\80\00\00\57\0f\af\2a\b9\41\00\80\00\00\c9\66\20\7e\7a\7f\00\80\00\00\16\44\8f\75\5f\7d\00\80"
    "\00\00\6c\2b\1e\60\ef\73\00\80\00\00\1b\1c\d0\47\b5\62\00\80\00\00\76\12\34\32\73\4b\00\80\00\00"
    "\00\20\00\40\00\60\00\80\00\00\00\20\00\40\00\60\00\80\00\00\00\20\00\40\00\60\00\80\00\00\00\20"
    "\00\40\00\60\00\80\00\00\00\20\00\40\00\60\00\80\00\00\00\20\00\40\00\60\00\80\00\00\00\20\00\40"
    "\00\60\00\80\00\00\00\20\00\40\00\60\00\80\00\00\00\20\00\40\00\60\00\80\00\00\00\20\00\40\00\60"
    "\00\80\00\00\26\59\a0\7b\e3\7e\00\80\00\00\54\41\c1\73\b9\7c\00\80\00\00\15\28\f9\59\35\70\00\80"
    "\00\00\75\1b\b0\45\d0\5f\00\80\00\00\03\13\3e\36\fe\53\00\80\00\00\93\3a\5d\53\ad\60\00\80\00\00"
    "\66\33\41\4f\19\60\00\80\00\00\ed\22\de\3b\a4\4d\00\80\00\00\99\18\15\2d\bf\3d\00\80\00\00\d1\12"
    "\45\23\e8\31\00\80\00\00\93\0e\69\1c\83\29\00\80\00\00\37\07\21\0e\ea\14\00\80\00\00\88\38\cb\4c"
    "\47\57\00\80\00\00\a6\41\62\5e\8d\6b\00\80\00\00\64\32\b4\4f\89\60\00\80\00\00\c3\24\f0\3e\3d\51"
    "\00\80\00\00\90\1b\99\31\fc\42\00\80\00\00\a8\15\63\28\7c\38\00\80\00\00\8a\0b\48\16\7f\20\00\80"
    "\00\00\b0\30\97\46\6a\53\00\80\00\00\7a\3c\00\58\b2\65\00\80\00\00\26\2f\45\4b\48\5c\00\80\00\00"
    "\f9\22\2e\3c\8a\4e\00\80\00\00\73\1b\ba\31\44\43\00\80\00\00\ff\16\a1\2a\24\3b\00\80\00\00\d1\0e"
    "\6e\1c\cf\28\00\80\00\00\d3\3c\d8\56\95\64\00\80\00\00\aa\38\47\54\1e\63\00\80\00\00\cd\27\c1\42"
    "\41\54\00\80\00\00\94\1c\f5\33\fb\45\00\80\00\00\97\16\a0\2a\56\3b\00\80\00\00\98\12\c3\23\20\33"
    "\00\80\00\00\b1\0b\4e\17\46\22\00\80\00\00\80\5b\e7\70\3a\78\00\80\00\00\27\51\12\6c\52\76\00\80"
    "\00\00\5a\40\5a\5f\8b\6e\00\80\00\00\b7\30\d4\4e\9b\61\00\80\00\00\c2\24\67\40\bf\53\00\80\00\00"
    "\70\1d\2e\35\61\48\00\80\00\00\b8\13\72\25\ed\34\00\80\00\00\62\52\9a\6a\3c\74\00\80\00\00\3c\51"
    "\0a\6b\4a\75\00\80\00\00\9b\45\8d\63\29\71\00\80\00\00\24\36\95\55\5e\67\00\80\00\00\fa\2a\3e\48"
    "\e9\5b\00\80\00\00\f9\22\39\3e\a1\51\00\80\00\00\30\19\8e\2e\46\40\00\80\00\00"
    "\ae\73\00\80\00\00\6c\23\00\80\00\00\7c\32\00\80\00\00\52\4c\00\80\00\00\49\45\00\80\00\00\2b\60"
    "\00\80\00\00\b2\77\00\80\00\00\17\10\00\80\00\00\9a\3e\00\80\00\00\39\64\00\80\00\00\00\40\00\80"
    "\00\00\00\40\00\80\00\00\00\40\00\80\00\00\b0\0f\21\13\b1\22\78\3a\00\80\00\00\83\2b\d6\33\41\47"
    "\0e\5c\00\80\00\00\27\4a\00\80\00\00\20\50\00\80\00\00\25\3a\00\80\00\00\7a\4e\00\80\00\00\f4\4b"
    "\00\80\00\00\86\43\00\80\00\00\80\3e\00\80\00\00\00\33\00\80\00\00\80\49\00\80\00\00\80\3b\00\80"
    "\00\00\80\32\00\80\00\00\80\43\00\80\00\00\7c\4e\36\78\00\80\00\00\e7\77\14\7d\00\80\00\00\9b\79"
    "\67\7d\00\80\00\00\fa\6f\96\78\00\80\00\00\7a\6a\77\79\00\80\00\00\3c\7c\6f\7f\00\80\00\00\13\7c"
    "\10\7f\00\80\00\00\ce\7a\fa\7e\00\80\00\00\c0\22\63\3f\96\50\00\80\00\00\4d\5c\26\7c\0f\7f\00\80"
    "\00\00\45\3b\6b\6c\59\7a\00\80\00\00\ae\27\f1\52\f6\6a\00\80\00\00\14\19\09\3a\36\54\00\80\00\00"
    "\c5\0c\db\1f\66\31\00\80\00\00\03\61\09\7d\f0\7e\00\80\00\00\7d\40\05\6f\5b\7b\00\80\00\00\cd\2a"
    "\0a\54\1a\6b\00\80\00\00\c9\1e\3a\3e\50\56\00\80\00\00\0c\15\d0\2a\2e\3e\00\80\00\00\00\20\00\40"
    "\00\60\00\80\00\00\00\20\00\40\00\60\00\80\00\00\00\20\00\40\00\60\00\80\00\00\00\20\00\40\00\60"
    "\00\80\00\00\00\20\00\40\00\60\00\80\00\00\00\20\00\40\00\60\00\80\00\00\00\20\00\40\00\60\00\80"
    "\00\00\00\20\00\40\00\60\00\80\00\00\00\20\00\40\00\60\00\80\00\00\00\20\00\40\00\60\00\80\00\00"
    "\09\51\35\78\5d\7d\00\80\00\00\60\3b\55\6a\8d\78\00\80\00\00\e8\32\89\51\43\64\00\80\00\00\fd\2f"
    "\e7\48\c6\5b\00\80\00\00\2b\2d\49\44\f1\53\00\80\00\00\38\2a\28\56\10\69\00\80\00\00\8b\64\39\7e"
    "\a4\7f\00\80\00\00\88\43\fb\75\dd\7d\00\80\00\00\5f\2c\2e\61\c8\74\00\80\00\00\25\1b\67\45\3d\61"
    "\00\80\00\00\bf\10\14\2e\97\46\00\80\00\00\e8\6c\09\7f\c1\7f\00\80\00\00\5e\4a\1c\79\9e\7e\00\80"
    "\00\00\14\31\e9\66\30\78\00\80\00\00\4d\20\eb\4d\9b\68\00\80\00\00\2a\16\41\39\aa\54\00\80\00\00"
    "\00\20\00\40\00\60\00\80\00\00\00\20\00\40\00\60\00\80\00\00\00\20\00\40\00\60\00\80\00\00\00\20"
    "\00\40\00\60\00\80\00\00\00\20\00\40\00\60\00\80\00\00\00\20\00\40\00\60\00\80\00\00\00\20\00\40"
    "\00\60\00\80\00\00\00\20\00\40\00\60\00\80\00\00\00\20\00\40\00\60\00\80\00\00\00\20\00\40\00\60"
    "\00\80\00\00\8e\64\3f\7e\9f\7f\00\80\00\00\65\4c\bc\79\c6\7e\00\80\00\00\45\34\0d\67\23\78\00\80"
    "\00\00\75\27\da\53\62\68\00\80\00\00\f9\23\c2\4c\c9\68\00\80\00\00\0a\3f\cf\56\a5\63\00\80\00\00"
    "\f3\3b\9e\57\dc\66\00\80\00\00\8e\25\60\41\54\53\00\80\00\00\c8\19\f3\2f\0b\42\00\80\00\00\cb\12"
    "\d0\24\eb\34\00\80\00\00\a4\0e\81\1e\9c\2c\00\80\00\00\ce\08\eb\11\ea\1a\00\80\00\00\5c\3b\3c\4f"
    "\89\5a\00\80\00\00\8d\47\7d\63\23\6f\00\80\00\00\5e\36\93\54\f2\64\00\80\00\00\44\27\fe\42\eb\55"
    "\00\80\00\00\4b\1d\3e\35\9b\48\00\80\00\00\0e\18\99\2c\83\3e\00\80\00\00\ae\0f\69\1e\f4\2b\00\80"
    "\00\00\c8\3a\4b\52\40\5f\00\80\00\00\1a\47\02\63\89\6f\00\80\00\00\de\37\03\56\f4\66\00\80\00\00"
    "\57\2a\db\46\7e\5a\00\80\00\00\0b\22\80\3d\46\51\00\80\00\00\70\1d\08\35\70\48\00\80\00\00\25\15"
    "\5f\28\a2\38\00\80\00\00\f2\43\b5\5f\f7\6c\00\80\00\00\11\3e\7c\5b\31\6a\00\80\00\00\29\2d\bd\4a"
    "\3e\5d\00\80\00\00\5d\20\dc\39\84\4d\00\80\00\00\60\19\0b\2f\a6\40\00\80\00\00\a3\12\66\25\6d\35"
    "\00\80\00\00\13\0e\ae\1a\a0\27\00\80\00\00\98\54\38\6c\f8\75\00\80\00\00\4c\53\0b\6d\2f\77\00\80"
    "\00\00\af\43\f8\62\45\71\00\80\00\00\69\34\85\53\b1\65\00\80\00\00\94\27\11\44\42\57\00\80\00\00"
    "\84\21\a8\3a\b1\4c\00\80\00\00\3e\16\d5\2c\1b\40\00\80\00\00\34\5e\54\74\da\7a\00\80\00\00\2d\5d"
    "\ff\73\67\7b\00\80\00\00\75\4e\de\6b\dc\76\00\80\00\00\de\3b\0f\5f\9f\6f\00\80\00\00\26\2e\10\4c"
    "\ea\60\00\80\00\00\ed\27\b3\48\bf\60\00\80\00\00\09\1e\de\38\61\4f\00\80\00\00"
    "\07\69\00\80\00\00\49\1a\00\80\00\00\79\28\00\80\00\00\22\44\00\80\00\00\c5\3a\00\80\00\00\ce\57"
    "\00\80\00\00\90\71\00\80\00\00\99\0a\00\80\00\00\55\2e\00\80\00\00\25\51\00\80\00\00\00\40\00\80"
    "\00\00\00\40\00\80\00\00\00\40\00\80\00\00\34\1a\fe\22\9a\39\75\56\00\80\00\00\77\4c\06\55\bc\65"
    "\0d\74\00\80\00\00\d1\4e\00\80\00\00\35\51\00\80\00\00\26\4f\00\80\00\00\a8\53\00\80\00\00\77\51"
    "\00\80\00\00\72\5b\00\80\00\00\80\3e\00\80\00\00\00\33\00\80\00\00\80\49\00\80\00\00\80\3b\00\80"
    "\00\00\80\32\00\80\00\00\80\43\00\80\00\00\e1\57\de\79\00\80\00\00\e3\7b\ef\7e\00\80\00\00\76\7b"
    "\51\7e\00\80\00\00\b4\76\f6\7c\00\80\00\00\e5\6c\60\7b\00\80\00\00\aa\7d\d8\7f\00\80\00\00\9b\7d"
    "\b0\7f\00\80\00\00\db\7d\be\7f\00\80\00\00\96\1b\58\40\2f\57\00\80\00\00\da\5f\05\7e\a2\7f\00\80"
    "\00\00\6b\35\89\6d\23\7c\00\80\00\00\8e\21\c2\50\ef\6b\00\80\00\00\35\16\53\39\fd\55\00\80\00\00"
    "\47\0e\aa\26\73\3d\00\80\00\00\7d\67\a2\7e\92\7f\00\80\00\00\f8\3f\9e\72\5a\7d\00\80\00\00\62\29"
    "\79\58\2a\71\00\80\00\00\f0\1f\12\43\ef\5e\00\80\00\00\e5\15\96\31\c3\4a\00\80\00\00\00\20\00\40"
    "\00\60\00\80\00\00\00\20\00\40\00\60\00\80\00\00\00\20\00\40\00\60\00\80\00\00\00\20\00\40\00\60"
    "\00\80\00\00\00\20\00\40\00\60\00\80\00\00\00\20\00\40\00\60\00\80\00\00\00\20\00\40\00\60\00\80"
    "\00\00\00\20\00\40\00\60\00\80\00\00\00\20\00\40\00\60\00\80\00\00\00\20\00\40\00\60\00\80\00\00"
    "\50\5d\9e\7c\1e\7f\00\80\00\00\b4\48\f7\73\f3\7c\00\80\00\00\75\3f\14\61\41\72\00\80\00\00\95\3d"
    "\50\58\a7\6b\00\80\00\00\b7\4d\7b\60\76\6b\00\80\00\00\68\24\56\56\c0\6c\00\80\00\00\b1\69\d0\7e"
    "\d4\7f\00\80\00\00\cb\3f\3c\76\35\7e\00\80\00\00\4f\28\7f\5d\18\74\00\80\00\00\2d\18\40\40\2a\5e"
    "\00\80\00\00\05\0e\84\2a\78\49\00\80\00\00\62\71\70\7f\ec\7f\00\80\00\00\1a\4b\13\7b\4b\7f\00\80"
    "\00\00\94\31\29\69\e3\79\00\80\00\00\89\1b\4c\4c\f3\6b\00\80\00\00\2f\1e\35\3d\d4\5a\00\80\00\00"
    "\00\20\00\40\00\60\00\80\00\00\00\20\00\40\00\60\00\80\00\00\00\20\00\40\00\60\00\80\00\00\00\20"
    "\00\40\00\60\00\80\00\00\00\20\00\40\00\60\00\80\00\00\00\20\00\40\00\60\00\80\00\00\00\20\00\40"
    "\00\60\00\80\00\00\00\20\00\40\00\60\00\80\00\00\00\20\00\40\00\60\00\80\00\00\00\20\00\40\00\60"
    "\00\80\00\00\98\6d\71\7f\ec\7f\00\80\00\00\6f\57\4b\7d\9d\7f\00\80\00\00\39\3c\da\69\05\7c\00\80"
    "\00\00\cf\46\7d\67\36\6a\00\80\00\00\55\15\00\40\55\55\00\80\00\00\8b\47\e1\5e\9f\6b\00\80\00\00"
    "\d6\41\04\5e\bb\6c\00\80\00\00\9c\27\07\46\85\5a\00\80\00\00\42\1a\b6\32\5b\47\00\80\00\00\35\12"
    "\62\26\72\39\00\80\00\00\f8\0e\e5\1f\06\30\00\80\00\00\eb\0a\d2\17\1d\24\00\80\00\00\f9\42\1e\5b"
    "\30\68\00\80\00\00\fd\50\20\6c\64\76\00\80\00\00\a0\3e\8d\5f\82\6f\00\80\00\00\85\2d\7d\4e\f9\61"
    "\00\80\00\00\4a\24\2d\40\46\56\00\80\00\00\74\1e\06\39\0e\4e\00\80\00\00\66\19\5a\30\21\44\00\80"
    "\00\00\b1\54\54\6c\70\76\00\80\00\00\75\57\74\71\1d\7a\00\80\00\00\53\4a\6b\68\87\75\00\80\00\00"
    "\93\39\cb\5c\d0\6f\00\80\00\00\5e\2c\2a\51\a7\63\00\80\00\00\f3\2a\99\46\7e\5e\00\80\00\00\ca\23"
    "\8e\3a\89\50\00\80\00\00\b1\53\30\6d\b4\76\00\80\00\00\8e\46\ee\64\6a\71\00\80\00\00\b4\2e\a9\4d"
    "\e8\60\00\80\00\00\26\1e\98\3a\f4\51\00\80\00\00\46\16\f6\2b\0f\3f\00\80\00\00\22\13\80\23\e0\41"
    "\00\80\00\00\5f\0e\78\1a\83\2e\00\80\00\00\fe\5a\d0\75\af\7b\00\80\00\00\4d\5f\c8\74\5c\7c\00\80"
    "\00\00\2d\4b\f8\69\81\77\00\80\00\00\92\33\71\4d\24\67\00\80\00\00\3a\2d\61\4b\95\5d\00\80\00\00"
    "\89\1f\f1\33\7a\53\00\80\00\00\55\15\ab\2a\21\4d\00\80\00\00\e7\6a\39\77\be\7c\00\80\00\00\48\61"
    "\cf\77\c4\7c\00\80\00\00\23\5a\2c\6f\43\7a\00\80\00\00\40\38\6a\5c\d1\76\00\80\00\00\3d\36\4a\5d"
    "\a5\6e\00\80\00\00\9a\39\9a\59\cd\6c\00\80\00\00\55\15\00\40\ab\6a\00\80\00\00"
  )
  ;; 8-bit DC and AC step sizes, in order of AV1 base_q_idx.
  (data $avifSteps
    "\04\00\08\00\08\00\09\00\0a\00\0b\00\0c\00\0c\00\0d\00\0e\00\0f\00\10\00\11\00\12\00\13\00\13\00"
    "\14\00\15\00\16\00\17\00\18\00\19\00\1a\00\1a\00\1b\00\1c\00\1d\00\1e\00\1f\00\20\00\20\00\21\00"
    "\22\00\23\00\24\00\25\00\26\00\26\00\27\00\28\00\29\00\2a\00\2b\00\2b\00\2c\00\2d\00\2e\00\2f\00"
    "\30\00\30\00\31\00\32\00\33\00\34\00\35\00\35\00\36\00\37\00\38\00\39\00\39\00\3a\00\3b\00\3c\00"
    "\3d\00\3e\00\3e\00\3f\00\40\00\41\00\42\00\42\00\43\00\44\00\45\00\46\00\46\00\47\00\48\00\49\00"
    "\4a\00\4a\00\4b\00\4c\00\4d\00\4e\00\4e\00\4f\00\50\00\51\00\51\00\52\00\53\00\54\00\55\00\55\00"
    "\57\00\58\00\5a\00\5c\00\5d\00\5f\00\60\00\62\00\63\00\65\00\66\00\68\00\69\00\6b\00\6c\00\6e\00"
    "\6f\00\71\00\72\00\74\00\75\00\76\00\78\00\79\00\7b\00\7d\00\7f\00\81\00\83\00\86\00\88\00\8a\00"
    "\8c\00\8e\00\90\00\92\00\94\00\96\00\98\00\9a\00\9c\00\9e\00\a1\00\a4\00\a6\00\a9\00\ac\00\ae\00"
    "\b1\00\b4\00\b6\00\b9\00\bb\00\be\00\c0\00\c3\00\c7\00\ca\00\cd\00\d0\00\d3\00\d6\00\d9\00\dc\00"
    "\df\00\e2\00\e6\00\e9\00\ed\00\f0\00\f3\00\f7\00\fa\00\fd\00\01\01\05\01\09\01\0d\01\10\01\14\01"
    "\18\01\1c\01\20\01\24\01\28\01\2c\01\30\01\35\01\39\01\3d\01\42\01\46\01\4a\01\4f\01\54\01\58\01"
    "\5d\01\62\01\67\01\6c\01\71\01\76\01\7b\01\80\01\85\01\8b\01\90\01\96\01\9b\01\a1\01\a7\01\ad\01"
    "\b3\01\b9\01\bf\01\c6\01\cd\01\d3\01\db\01\e2\01\e9\01\f1\01\f9\01\01\02\0a\02\12\02\1b\02\25\02"
    "\2f\02\39\02\43\02\4e\02\5a\02\66\02\72\02\80\02\8e\02\9c\02\ac\02\bc\02\cd\02\e0\02\f3\02\07\03"
    "\1c\03\33\03\4b\03\65\03\80\03\9d\03\bb\03\dc\03\fe\03\22\04\4a\04\73\04\a0\04\d0\04\02\05\38\05"
    "\04\00\08\00\09\00\0a\00\0b\00\0c\00\0d\00\0e\00\0f\00\10\00\11\00\12\00\13\00\14\00\15\00\16\00"
    "\17\00\18\00\19\00\1a\00\1b\00\1c\00\1d\00\1e\00\1f\00\20\00\21\00\22\00\23\00\24\00\25\00\26\00"
    "\27\00\28\00\29\00\2a\00\2b\00\2c\00\2d\00\2e\00\2f\00\30\00\31\00\32\00\33\00\34\00\35\00\36\00"
    "\37\00\38\00\39\00\3a\00\3b\00\3c\00\3d\00\3e\00\3f\00\40\00\41\00\42\00\43\00\44\00\45\00\46\00"
    "\47\00\48\00\49\00\4a\00\4b\00\4c\00\4d\00\4e\00\4f\00\50\00\51\00\52\00\53\00\54\00\55\00\56\00"
    "\57\00\58\00\59\00\5a\00\5b\00\5c\00\5d\00\5e\00\5f\00\60\00\61\00\62\00\63\00\64\00\65\00\66\00"
    "\68\00\6a\00\6c\00\6e\00\70\00\72\00\74\00\76\00\78\00\7a\00\7c\00\7e\00\80\00\82\00\84\00\86\00"
    "\88\00\8a\00\8c\00\8e\00\90\00\92\00\94\00\96\00\98\00\9b\00\9e\00\a1\00\a4\00\a7\00\aa\00\ad\00"
    "\b0\00\b3\00\b6\00\b9\00\bc\00\bf\00\c2\00\c5\00\c8\00\cb\00\cf\00\d3\00\d7\00\db\00\df\00\e3\00"
    "\e7\00\eb\00\ef\00\f3\00\f7\00\fb\00\ff\00\04\01\09\01\0e\01\13\01\18\01\1d\01\22\01\27\01\2c\01"
    "\31\01\37\01\3d\01\43\01\49\01\4f\01\55\01\5b\01\61\01\67\01\6e\01\75\01\7c\01\83\01\8a\01\91\01"
    "\98\01\a0\01\a8\01\b0\01\b8\01\c0\01\c8\01\d1\01\da\01\e3\01\ec\01\f5\01\fe\01\08\02\12\02\1c\02"
    "\26\02\30\02\3b\02\46\02\51\02\5c\02\67\02\73\02\7f\02\8b\02\97\02\a4\02\b1\02\be\02\cb\02\d9\02"
    "\e7\02\f5\02\03\03\12\03\21\03\30\03\40\03\50\03\60\03\71\03\82\03\93\03\a5\03\b7\03\c9\03\dc\03"
    "\ef\03\02\04\16\04\2a\04\3f\04\54\04\69\04\7f\04\95\04\ac\04\c3\04\db\04\f3\04\0c\05\25\05\3f\05"
    "\59\05\74\05\8f\05\ab\05\c7\05\e4\05\01\06\1f\06\3d\06\5c\06\7c\06\9c\06\bd\06\df\06\01\07\24\07"
  )

  ;; Lossy path: profile 1, full-range 4:4:4, BT.601 matrix, 4x4 DCT.
  ;; This never applies to the auxiliary alpha image.
  (global $avifQ (mut i32) (i32.const 0))
  (global $avifLossy (mut i32) (i32.const 0))
  (global $avifQ0 (mut v128) (v128.const i32x4 0 0 0 0))
  (global $avifUV1 (mut v128) (v128.const i32x4 0 0 0 0))
  (global $avifUV0 (mut v128) (v128.const i32x4 0 0 0 0))
  (global $avifLowBandLift (mut i32) (i32.const 0))
  (global $avifQ1 (mut v128) (v128.const i32x4 0 0 0 0))
  (global $avifLambdaUV (mut i32) (i32.const 0))
  (global $avifLambdaY (mut i32) (i32.const 0))
  (func $avifSetup (local $bank i32)
    (local.set $bank (i32.add (i32.gt_u (global.get $avifQ) (i32.const 20))
      (i32.add (i32.gt_u (global.get $avifQ) (i32.const 60)) (i32.gt_u (global.get $avifQ) (i32.const 120)))))
    (memory.init $avifSquareCDF (global.get $avifSquareModels) (i32.mul (local.get $bank) (i32.const 1824)) (i32.const 1824))
    (memory.init $avifTx16 (global.get $avifTx16Mode) (i32.const 0) (i32.const 12))
    (memory.init $avifSquareScan (global.get $avifScanOrderSquare) (i32.const 0) (i32.const 2688))
    (memory.init $avifTransformModes (global.get $avifTxModes) (i32.const 0) (i32.const 80))
    (memory.init $avifTransformModes (global.get $avifTx8Mode) (i32.const 80) (i32.const 16))
    (if (local.get $bank) (then
      (memory.init $avifBanks (global.get $avifCoeffCdfs)
        (i32.mul (i32.sub (local.get $bank) (i32.const 1)) (i32.const 1178)) (i32.const 1178))))
    ;; Default_Delta_Q_Cdf, separate from the coefficient trial snapshot.
    (i64.store (global.get $avifDeltaQ) (i64.const 0x80007fa57d786e00))
    (i32.store16 offset=8 (global.get $avifDeltaQ) (i32.const 0))
    ;; Default_Delta_Lf_Cdf has the same initial values, independent adaptation.
    (i64.store (global.get $avifDeltaLf) (i64.load (global.get $avifDeltaQ)))
    (i32.store16 offset=8 (global.get $avifDeltaLf) (i32.const 0))
    (global.set $avifPrevLF (i32.const 0))
    (global.set $avifFeedback (call $avifMin (global.get $avifLowBandLift) (i32.const 24))))
  (func $avifSetQuant (param $q i32) (local $step2 i32) (local $slope v128) (local $i i32)
    (global.set $avifQ (local.get $q))
    (local.set $i (i32.shl (local.get $q) (i32.const 1)))
    ;; Stage the active steps only. The VP8L code-length order lives at 3600.
    (memory.init $avifSteps (i32.add (global.get $avifQuantSteps) (i32.const 2)) (i32.add (local.get $i) (i32.const 512)) (i32.const 2))
    (global.set $avifQ1 (i32x4.splat (i32.load16_u offset=2 (global.get $avifQuantSteps))))
    ;; Keep the first two luma diagonals. At coarser AC steps, a
    ;; weak isolated coefficient near the end of the scan costs more
    ;; than a similar coefficient near DC. Increase both zero thresholds
    ;; by the scan diagonal beyond that point, in 1/32 step units.
    (local.set $slope (i32x4.splat (call $avifMin (i32.const 16)
      (i32.div_u (i32.sub (local.get $q) (call $avifMin (local.get $q) (i32.const 76))) (i32.const 3)))))
    (v128.store (global.get $avifThresholds) (i32x4.shr_u (i32x4.mul (global.get $avifQ1)
      (i32x4.add (v128.const i32x4 0 19 19 17) (i32x4.mul (local.get $slope) (v128.const i32x4 0 0 0 1)))) (i32.const 5)))
    (v128.store (i32.add (global.get $avifThresholds) (i32.const 16)) (i32x4.shr_u (i32x4.mul (global.get $avifQ1)
      (i32x4.add (v128.const i32x4 19 19 17 21) (i32x4.mul (local.get $slope) (v128.const i32x4 0 0 1 2)))) (i32.const 5)))
    (v128.store (i32.add (global.get $avifThresholds) (i32.const 32)) (i32x4.shr_u (i32x4.mul (global.get $avifQ1)
      (i32x4.add (v128.const i32x4 19 17 21 22) (i32x4.mul (local.get $slope) (v128.const i32x4 0 1 2 3)))) (i32.const 5)))
    (v128.store (i32.add (global.get $avifThresholds) (i32.const 48)) (i32x4.shr_u (i32x4.mul (global.get $avifQ1)
      (i32x4.add (v128.const i32x4 17 21 22 23) (i32x4.mul (local.get $slope) (v128.const i32x4 1 2 3 4)))) (i32.const 5)))
    (v128.store (i32.add (global.get $avifThresholds) (i32.const 64)) (i32x4.shr_u (i32x4.mul (global.get $avifQ1)
      (i32x4.add (v128.const i32x4 0 17 17 17) (i32x4.mul (local.get $slope) (v128.const i32x4 0 0 0 1)))) (i32.const 5)))
    (v128.store (i32.add (global.get $avifThresholds) (i32.const 80)) (i32x4.shr_u (i32x4.mul (global.get $avifQ1)
      (i32x4.add (v128.const i32x4 17 17 17 19) (i32x4.mul (local.get $slope) (v128.const i32x4 0 0 1 2)))) (i32.const 5)))
    (v128.store (i32.add (global.get $avifThresholds) (i32.const 96)) (i32x4.shr_u (i32x4.mul (global.get $avifQ1)
      (i32x4.add (v128.const i32x4 17 17 19 20) (i32x4.mul (local.get $slope) (v128.const i32x4 0 1 2 3)))) (i32.const 5)))
    (v128.store (i32.add (global.get $avifThresholds) (i32.const 112)) (i32x4.shr_u (i32x4.mul (global.get $avifQ1)
      (i32x4.add (v128.const i32x4 17 19 20 21) (i32x4.mul (local.get $slope) (v128.const i32x4 1 2 3 4)))) (i32.const 5)))
    ;; Protect the block mean on every plane and the chroma detail. Keep its step,
    ;; candidate thresholds and rate weight in the same scale.
    (local.set $i (i32.sub (local.get $q) (global.get $avifLowBandLift)))
    (local.set $i (i32.shl (select (local.get $i) (i32.const 0)
      (i32.gt_s (local.get $i) (i32.const 0))) (i32.const 1)))
    (memory.init $avifSteps (global.get $avifQuantSteps) (local.get $i) (i32.const 2))
    (memory.init $avifSteps (i32.add (global.get $avifQuantSteps) (i32.const 4)) (i32.add (local.get $i) (i32.const 512)) (i32.const 2))
    (global.set $avifUV1 (i32x4.splat (i32.load16_u offset=4 (global.get $avifQuantSteps))))
    (global.set $avifUV0 (i32x4.replace_lane 0 (global.get $avifUV1) (i32.load16_u (global.get $avifQuantSteps))))
    (v128.store (i32.add (global.get $avifThresholds) (i32.const 128)) (i32x4.shr_u (i32x4.mul (global.get $avifUV1) (v128.const i32x4 0 20 22 24)) (i32.const 5)))
    (v128.store (i32.add (global.get $avifThresholds) (i32.const 144)) (i32x4.shr_u (i32x4.mul (global.get $avifUV1) (v128.const i32x4 20 23 24 24)) (i32.const 5)))
    (v128.store (i32.add (global.get $avifThresholds) (i32.const 160)) (i32x4.shr_u (i32x4.mul (global.get $avifUV1) (v128.const i32x4 23 24 24 24)) (i32.const 5)))
    (v128.store (i32.add (global.get $avifThresholds) (i32.const 176)) (i32x4.shr_u (i32x4.mul (global.get $avifUV1) (v128.const i32x4 24 24 24 24)) (i32.const 5)))
    (v128.store (i32.add (global.get $avifThresholds) (i32.const 192)) (i32x4.shr_u (i32x4.mul (global.get $avifUV1) (v128.const i32x4 0 0 16 18)) (i32.const 5)))
    (v128.store (i32.add (global.get $avifThresholds) (i32.const 208)) (i32x4.shr_u (i32x4.mul (global.get $avifUV1) (v128.const i32x4 0 16 18 18)) (i32.const 5)))
    (v128.store (i32.add (global.get $avifThresholds) (i32.const 224)) (i32x4.shr_u (i32x4.mul (global.get $avifUV1) (v128.const i32x4 16 18 18 18)) (i32.const 5)))
    (v128.store (i32.add (global.get $avifThresholds) (i32.const 240)) (i32x4.shr_u (i32x4.mul (global.get $avifUV1) (v128.const i32x4 18 18 18 18)) (i32.const 5)))
    ;; Charge full-resolution chroma for its extra AC bits while keeping
    ;; the first directional terms available in the finer candidate.
    ;; Q8 rate weights scale with the AC step squared. Subsampled chroma
    ;; contributes to several RGB pixels, so charge it less per bit.
    (local.set $step2 (i32x4.extract_lane 0 (global.get $avifQ1)))
    (local.set $step2 (i32.mul (local.get $step2) (local.get $step2)))
    (global.set $avifLambdaUV (i32.shr_u (i32.mul
      (i32.mul (i32.load16_u offset=4 (global.get $avifQuantSteps)) (i32.load16_u offset=4 (global.get $avifQuantSteps)))
      (select (i32.const 8) (i32.const 16) (global.get $avifSampling))) (i32.const 6)))
    (global.set $avifLambdaY (i32.shr_u (local.get $step2) (i32.const 1)))
    (global.set $avifQ0 (i32x4.replace_lane 0 (global.get $avifQ1) (i32.load16_u (global.get $avifQuantSteps)))))

  (func $avifScale (param $v v128) (param $k i32) (result v128)
    (i32x4.mul (local.get $v) (i32x4.splat (local.get $k))))
  (func $avifClip (param $v v128) (result v128)
    (i32x4.max_s (i32x4.splat (i32.const 0)) (i32x4.min_s (i32x4.splat (i32.const 255)) (local.get $v))))
  ;; Full-range BT.601 in Q16. Keep four fractional bits through chroma
  ;; pooling and the forward transform. The center includes rounding to Q4.
  (func $avifRgba (param $x i32) (param $y i32) (result v128)
    (local $p i32) (local $last i32) (local $row v128)
    (local.set $p (i32.shl (i32.mul (global.get $avifW)
      (call $avifMin (local.get $y) (i32.sub (global.get $avifH) (i32.const 1)))) (i32.const 2)))
    (local.set $p (i32.add (local.get $p) (i32.const 32768)))
    (call $avifSpan (local.get $p) (i32.shl (global.get $avifW) (i32.const 2)))
    (local.set $last (i32.sub (global.get $avifW) (i32.const 1)))
    (if (i32.le_u (i32.add (local.get $x) (i32.const 3)) (local.get $last))
      (then (return (v128.load (call $addr (local.get $p) (local.get $x))))))
    ;; Replicate the final pixel of a partial row without reading past it.
    (local.set $row (v128.load32_splat (call $addr (local.get $p) (local.get $last))))
    (local.set $row (v128.load32_lane 0 (call $addr (local.get $p)
      (call $avifMin (local.get $x) (local.get $last))) (local.get $row)))
    (local.set $row (v128.load32_lane 1 (call $addr (local.get $p)
      (call $avifMin (i32.add (local.get $x) (i32.const 1)) (local.get $last))) (local.get $row)))
    (v128.load32_lane 2 (call $addr (local.get $p)
      (call $avifMin (i32.add (local.get $x) (i32.const 2)) (local.get $last))) (local.get $row)))
  (func $avifConvert (param $x i32) (param $y i32)
    (local $p i32) (local $rgba v128) (local $delta v128) (local $green v128) (local $lum v128)
    (loop $rows
      ;; BT.601 row sums are 65536, 0, 0. Factor out G and use one
      ;; signed dot product per channel on pairs (R-G, B-G).
      (local.set $rgba (call $avifRgba (local.get $x) (local.get $y)))
      (local.set $green (v128.and (i32x4.shr_u (local.get $rgba) (i32.const 8)) (i32x4.splat (i32.const 255))))
      (local.set $delta (i16x8.sub (v128.and (local.get $rgba) (i16x8.splat (i32.const 255)))
        (v128.or (local.get $green) (i32x4.shl (local.get $green) (i32.const 16)))))
      (local.set $lum (i32x4.add (i32x4.shl (local.get $green) (i32.const 16))
        (i32x4.dot_i16x8_s (local.get $delta) (v128.const i16x8 19595 7471 19595 7471 19595 7471 19595 7471))))
      (call $avif.avifSource4.v128.store (local.get $p)
        (i32x4.shr_u (i32x4.add (local.get $lum) (i32x4.splat (i32.const 2048))) (i32.const 12)))
      ;; Subtract the chroma dot products so that -32768 fits in i16.
      (call $avif.avifCb4.v128.store (local.get $p) (i32x4.min_s (i32x4.splat (i32.const 4080)) (i32x4.shr_s
        (i32x4.sub (i32x4.splat (i32.const 8390656)) (i32x4.dot_i16x8_s (local.get $delta)
          (v128.const i16x8 11059 -32768 11059 -32768 11059 -32768 11059 -32768))) (i32.const 12))))
      (call $avif.avifCr4.v128.store (local.get $p) (i32x4.min_s (i32x4.splat (i32.const 4080)) (i32x4.shr_s
        (i32x4.sub (i32x4.splat (i32.const 8390656)) (i32x4.dot_i16x8_s (local.get $delta)
          (v128.const i16x8 -32768 5329 -32768 5329 -32768 5329 -32768 5329))) (i32.const 12))))
      (local.set $y (i32.add (local.get $y) (i32.const 1)))
      (local.set $p (i32.add (local.get $p) (i32.const 16)))
      (br_if $rows (i32.lt_u (local.get $p) (i32.const 64)))))

  ;; Four independent transforms per vector. The forward scale is 2 per
  ;; dimension. Reconstruction uses the normative 12-bit integer rotations.
  (func $avifRound (param $v v128) (param $bits i32) (result v128)
    (i32x4.shr_s (i32x4.add (local.get $v) (i32x4.splat
      (i32.shl (i32.const 1) (i32.sub (local.get $bits) (i32.const 1))))) (local.get $bits)))
  (func $avifRot (param $a v128) (param $ka i32) (param $b v128) (param $kb i32) (param $shift i32) (result v128)
    (call $avifRound (i32x4.add (call $avifScale (local.get $a) (local.get $ka))
      (call $avifScale (local.get $b) (local.get $kb))) (local.get $shift)))
  (func $avifDct (param $a v128) (param $b v128) (param $c v128) (param $d v128) (param $shift i32)
    (result v128 v128 v128 v128) (local $p v128) (local $r v128)
    (local.set $p (i32x4.add (local.get $a) (local.get $d)))
    (local.set $r (i32x4.add (local.get $b) (local.get $c)))
    (local.set $a (i32x4.sub (local.get $a) (local.get $d)))
    (local.set $b (i32x4.sub (local.get $b) (local.get $c)))
    (call $avifRot (local.get $p) (i32.const 2896) (local.get $r) (i32.const 2896) (local.get $shift))
    (call $avifRot (local.get $a) (i32.const 3784) (local.get $b) (i32.const 1567) (local.get $shift))
    (call $avifRot (local.get $p) (i32.const 2896) (local.get $r) (i32.const -2896) (local.get $shift))
    (call $avifRot (local.get $a) (i32.const 1567) (local.get $b) (i32.const -3784) (local.get $shift)))
  (func $avifIdct (param $a v128) (param $b v128) (param $c v128) (param $d v128)
    (result v128 v128 v128 v128) (local $p v128) (local $r v128) (local $s v128) (local $t v128)
    ;; Quantized 4x4 coefficients and first-pass residuals fit in signed
    ;; words. Interleave pairs once for both rotations per butterfly.
    (local.set $a (i8x16.shuffle 0 1 16 17 4 5 20 21 8 9 24 25 12 13 28 29 (local.get $a) (local.get $c)))
    (local.set $b (i8x16.shuffle 0 1 16 17 4 5 20 21 8 9 24 25 12 13 28 29 (local.get $b) (local.get $d)))
    (local.set $p (call $avifRound (i32x4.dot_i16x8_s (local.get $a)
      (v128.const i16x8 2896 2896 2896 2896 2896 2896 2896 2896)) (i32.const 12)))
    (local.set $r (call $avifRound (i32x4.dot_i16x8_s (local.get $a)
      (v128.const i16x8 2896 -2896 2896 -2896 2896 -2896 2896 -2896)) (i32.const 12)))
    (local.set $s (call $avifRound (i32x4.dot_i16x8_s (local.get $b)
      (v128.const i16x8 1567 -3784 1567 -3784 1567 -3784 1567 -3784)) (i32.const 12)))
    (local.set $t (call $avifRound (i32x4.dot_i16x8_s (local.get $b)
      (v128.const i16x8 3784 1567 3784 1567 3784 1567 3784 1567)) (i32.const 12)))
    (i32x4.add (local.get $p) (local.get $t)) (i32x4.add (local.get $r) (local.get $s))
    (i32x4.sub (local.get $r) (local.get $s)) (i32x4.sub (local.get $p) (local.get $t)))
  ;; Compare signed changes in brightness. Ignore shifts within half the
  ;; original contrast plus half a level, then cap the penalty at eight levels
  ;; so a single large error cannot dominate the whole block. Inputs are Q4.
  (func $avifGap (param $s v128) (param $e v128) (result v128)
    (local $loss v128)
    (local.set $loss (i16x8.min_u (i16x8.splat (i32.const 128))
      (i16x8.sub_sat_u (i16x8.abs (local.get $e))
        (i16x8.add (i16x8.splat (i32.const 8)) (i16x8.shr_u (i16x8.abs (local.get $s)) (i32.const 1))))))
    (i32x4.dot_i16x8_s (local.get $loss) (local.get $loss)))

  ;; Two rows per register. The three groups below cover the 24 edges of
  ;; the 4x4 block exactly once: 8 horizontal, 4 horizontal + 4 vertical,
  ;; then the other 8 vertical. u and v hold signed reconstruction errors.
  (func $avifContrast (param $a v128) (param $b v128) (param $u v128) (param $v v128) (result i32)
    (local $cost v128)
    (local.set $cost (call $avifGap
      (i16x8.sub (i8x16.shuffle 0 1 2 3 4 5 8 9 10 11 12 13 16 17 18 19 (local.get $a) (local.get $b))
                 (i8x16.shuffle 2 3 4 5 6 7 10 11 12 13 14 15 18 19 20 21 (local.get $a) (local.get $b)))
      (i16x8.sub (i8x16.shuffle 0 1 2 3 4 5 8 9 10 11 12 13 16 17 18 19 (local.get $u) (local.get $v))
                 (i8x16.shuffle 2 3 4 5 6 7 10 11 12 13 14 15 18 19 20 21 (local.get $u) (local.get $v)))))
    (local.set $cost (i32x4.add (local.get $cost) (call $avifGap
      (i16x8.sub (i8x16.shuffle 20 21 24 25 26 27 28 29 8 9 10 11 12 13 14 15 (local.get $a) (local.get $b))
                 (i8x16.shuffle 22 23 26 27 28 29 30 31 16 17 18 19 20 21 22 23 (local.get $a) (local.get $b)))
      (i16x8.sub (i8x16.shuffle 20 21 24 25 26 27 28 29 8 9 10 11 12 13 14 15 (local.get $u) (local.get $v))
                 (i8x16.shuffle 22 23 26 27 28 29 30 31 16 17 18 19 20 21 22 23 (local.get $u) (local.get $v))))))
    (call $avifSum4 (i32x4.add (local.get $cost) (call $avifGap
      (i16x8.sub (i8x16.shuffle 0 1 2 3 4 5 6 7 16 17 18 19 20 21 22 23 (local.get $a) (local.get $b))
                 (i8x16.shuffle 8 9 10 11 12 13 14 15 24 25 26 27 28 29 30 31 (local.get $a) (local.get $b)))
      (i16x8.sub (i8x16.shuffle 0 1 2 3 4 5 6 7 16 17 18 19 20 21 22 23 (local.get $u) (local.get $v))
                 (i8x16.shuffle 8 9 10 11 12 13 14 15 24 25 26 27 28 29 30 31 (local.get $u) (local.get $v)))))))

  (func $avifDistortion (param $off i32) (param $a v128) (param $b v128) (param $c v128) (param $d v128) (result i32)
    (local $s v128) (local $t v128) (local $u v128) (local $v v128) (local $cost i32)
    (local.set $s (i16x8.narrow_i32x4_s (call $avif.avifChannels4.v128.load.0 (local.get $off)) (call $avif.avifChannels4.v128.load.16 (local.get $off))))
    (local.set $t (i16x8.narrow_i32x4_s (call $avif.avifChannels4.v128.load.32 (local.get $off)) (call $avif.avifChannels4.v128.load.48 (local.get $off))))
    (local.set $u (i16x8.sub (local.get $s) (i16x8.shl (i16x8.narrow_i32x4_s (local.get $a) (local.get $b)) (i32.const 4))))
    (local.set $v (i16x8.sub (local.get $t) (i16x8.shl (i16x8.narrow_i32x4_s (local.get $c) (local.get $d)) (i32.const 4))))
    (local.set $cost (call $avifSum4 (i32x4.add (i32x4.dot_i16x8_s (local.get $u) (local.get $u))
      (i32x4.dot_i16x8_s (local.get $v) (local.get $v)))))
    (if (i32.eq (local.get $off) (i32.const 64)) (then
      (local.set $cost (i32.add (local.get $cost)
        (call $avifContrast (local.get $s) (local.get $t) (local.get $u) (local.get $v))))))
    (local.get $cost))
  (func $avifNearest (param $v v128) (param $step v128) (result v128)
    ;; At 1.5 * 2^23 the f32 spacing is one. Adding the quotient
    ;; rounds ties to even, then removing the bias bits yields signed
    ;; integers. Even the largest 4x4 level is well inside +/-2^22.
    (i32x4.sub (f32x4.add (f32x4.splat (f32.const 12582912))
      (f32x4.div (f32x4.convert_i32x4_s (local.get $v)) (f32x4.convert_i32x4_s (local.get $step))))
      (i32x4.splat (i32.const 0x4b400000))))
  (func $avifTrim (param $coeff v128) (param $levels v128) (param $threshold v128) (result v128)
    (v128.and (local.get $levels) (i32x4.gt_s
      (i32x4.abs (local.get $coeff))
      (local.get $threshold))))
  (func $avifRecon (param $p v128) (param $r v128) (result v128)
    (call $avifClip (i32x4.add (local.get $p) (call $avifRound (local.get $r) (i32.const 4)))))
  (global $avifMode (mut i32) (i32.const 0))
  (func $avifSum4 (param $v v128) (result i32)
    (i32.add (i32.add (i32x4.extract_lane 0 (local.get $v)) (i32x4.extract_lane 1 (local.get $v)))
      (i32.add (i32x4.extract_lane 2 (local.get $v)) (i32x4.extract_lane 3 (local.get $v)))))
  (func $avifEdge (param $p i32) (result v128)
    (i32x4.extend_low_i16x8_u (i16x8.extend_low_i8x16_u (v128.load32_zero offset=2 (local.get $p)))))
  (func $avifPack (param $v v128) (result i32)
    (local.set $v (i16x8.narrow_i32x4_u (local.get $v) (local.get $v)))
    (i32x4.extract_lane 0 (i8x16.narrow_i16x8_u (local.get $v) (local.get $v))))
  ;; Squared quantization error plus a rate estimate in DCT units.
  ;; The exponent and top mantissa bit approximate twice log2(level).
  (func $avifAxisRD (param $v v128) (param $step v128) (result v128)
    (local $q v128) (local $err v128) (local $bits v128)
    (local.set $q (call $avifNearest (local.get $v) (local.get $step)))
    (local.set $err (i32x4.sub (local.get $v) (i32x4.mul (local.get $q) (local.get $step))))
    (local.set $bits (i32x4.max_s (v128.const i32x4 0 0 0 0)
      (i32x4.sub (i32x4.shr_u (f32x4.convert_i32x4_s (i32x4.abs (local.get $q))) (i32.const 22))
        (i32x4.splat (i32.const 252)))))
    (i32x4.min_u (i32x4.mul (local.get $v) (local.get $v))
      (i32x4.add (i32x4.mul (local.get $err) (local.get $err))
        (i32x4.mul (local.get $bits) (i32x4.splat (i32.shr_u (global.get $avifLambdaY) (i32.const 2)))))))

  ;; A row predictor only changes the column of transform coefficients
  ;; at horizontal frequency zero. Score those axes separately, using
  ;; sums instead of doing a full transform for each candidate.
  ;; Lanes compare column sums, vertical residuals, row sums and
  ;; horizontal residuals. Each sum of four 8-bit samples fits i16,
  ;; including the paired sums and differences used by both transforms.
  (func $avifGains (param $cols v128) (param $rows v128) (param $top v128) (param $left v128)
    (param $dc v128) (result v128)
    (local $axis v128) (local $diff v128) (local $a v128) (local $b v128)
    (local $s v128) (local $d v128) (local $cost v128) (local $sum v128)
    (local.set $axis (i16x8.narrow_i32x4_s (local.get $cols) (local.get $rows)))
    (local.set $diff (i16x8.sub (local.get $axis)
      (i16x8.shl (i16x8.narrow_i32x4_s (local.get $top) (local.get $left)) (i32.const 2))))
    (local.set $a (i8x16.shuffle 0 1 2 3 16 17 18 19 8 9 10 11 24 25 26 27 (local.get $axis) (local.get $diff)))
    (local.set $b (i8x16.shuffle 6 7 4 5 22 23 20 21 14 15 12 13 30 31 28 29 (local.get $axis) (local.get $diff)))
    (local.set $s (i16x8.add (local.get $a) (local.get $b)))
    (local.set $d (i16x8.sub (local.get $a) (local.get $b)))
    (local.set $sum (i32x4.dot_i16x8_s (local.get $s) (i16x8.splat (i32.const 1))))
    (local.set $cost (i32x4.abs (i32x4.dot_i16x8_s (local.get $s) (v128.const i16x8 1 -1 1 -1 1 -1 1 -1))))
    (if (global.get $avifLossy) (then
      (local.set $sum (i32x4.sub (local.get $sum)
        (v128.and (i32x4.shl (local.get $dc) (i32.const 4)) (v128.const i32x4 -1 0 -1 0))))
      (local.set $cost (i32x4.add
        (call $avifAxisRD (i32x4.shl (local.get $sum) (i32.const 1))
          (i32x4.splat (i32.load16_u (global.get $avifQuantSteps))))
        (call $avifAxisRD (i32x4.shl (local.get $cost) (i32.const 1)) (global.get $avifQ1))))
      ;; Q8 approximations to 2*sqrt(2)*cos(pi/8) and 2*sqrt(2)*sin(pi/8).
      (local.set $cost (i32x4.add (local.get $cost) (i32x4.add
        (call $avifAxisRD (call $avifRound (i32x4.dot_i16x8_s (local.get $d)
          (v128.const i16x8 669 277 669 277 669 277 669 277)) (i32.const 8)) (global.get $avifQ1))
        (call $avifAxisRD (call $avifRound (i32x4.dot_i16x8_s (local.get $d)
          (v128.const i16x8 277 -669 277 -669 277 -669 277 -669)) (i32.const 8)) (global.get $avifQ1)))))
      (return (i32x4.sub (local.get $cost)
        (i8x16.shuffle 4 5 6 7 0 1 2 3 12 13 14 15 8 9 10 11 (local.get $cost) (local.get $cost))))))
    (local.set $cost (i32x4.add (local.get $cost)
      (i32x4.dot_i16x8_s (i16x8.abs (local.get $d)) (i16x8.splat (i32.const 1)))))
    ;; Subtract the residual cost from its unpredicted counterpart. The
    ;; DC difference is halved after subtraction, including negative odd values.
    (local.set $sum (i32x4.abs (i32x4.sub (local.get $sum)
      (v128.and (i32x4.shl (local.get $dc) (i32.const 4)) (v128.const i32x4 -1 0 -1 0)))))
    (i32x4.add
      (i32x4.sub (local.get $cost) (i8x16.shuffle 4 5 6 7 0 1 2 3 12 13 14 15 8 9 10 11 (local.get $cost) (local.get $cost)))
      (i32x4.shr_s (i32x4.sub (local.get $sum)
        (i8x16.shuffle 4 5 6 7 0 1 2 3 12 13 14 15 8 9 10 11 (local.get $sum) (local.get $sum))) (i32.const 1))))
  ;; clz(freq) - clz(dcFreq) approximates log2(dcFreq / freq).
  ;; Charge for the mode using the same price per bit as avifAxisRD.
  (func $avifModeCost (param $dcBits i32) (param $freq i32) (result i32)
    (local $bits i32)
    (local.set $bits (i32.sub (i32.clz (local.get $freq)) (local.get $dcBits)))
    (i32.shr_s (i32.mul (global.get $avifLambdaY) (i32.add (i32.const 2) (local.get $bits))) (i32.const 2)))
  ;; Mode selection compares source samples to reconstructed 8-bit edges.
  ;; The lossless plane already holds integer samples.
  (func $avifSourceRow (param $addr i32) (result v128)
    (local $row v128)
    (local.set $row (v128.load (local.get $addr)))
    (if (result v128) (global.get $avifLossy)
      (then (call $avifRound (local.get $row) (i32.const 4))) (else (local.get $row))))
  (func $avifPredict (param $x i32) (param $y i32)
    (local $top v128) (local $left v128) (local $dc v128) (local $cols v128) (local $rows v128)
    (local $r0 v128) (local $r1 v128) (local $r2 v128) (local $r3 v128)
    (local $a i32) (local $b i32) (local $vCost i32) (local $hCost i32) (local $cost i32) (local $gains v128) (local $p i32)
    (if (local.get $y) (then
      (local.set $top (call $avifEdge (i32.add (global.get $avifTopColumns) (i32.shl (local.get $x) (i32.const 1)))))))
    (if (local.get $x) (then
      (local.set $left (call $avifEdge (i32.add (global.get $avifLeftRows) (i32.shl (i32.and (local.get $y) (i32.const 63)) (i32.const 1)))))))
    (local.set $a (call $avifSum4 (i32x4.add (local.get $top) (local.get $left))))
    (local.set $b (select (i32.const 3) (i32.const 2) (i32.and
      (i32.ne (local.get $x) (i32.const 0)) (i32.ne (local.get $y) (i32.const 0)))))
    (local.set $dc (i32x4.splat (select
      (i32.shr_u (i32.add (local.get $a) (i32.shl (i32.const 1) (i32.sub (local.get $b) (i32.const 1)))) (local.get $b))
      (i32.const 128) (i32.or (local.get $x) (local.get $y)))))
    (global.set $avifMode (i32.const 0))
    (local.set $r0 (call $avifSourceRow (global.get $avifSource4)))
    (local.set $r1 (call $avifSourceRow (i32.add (global.get $avifSource4) (i32.const 16))))
    (local.set $r2 (call $avifSourceRow (i32.add (global.get $avifSource4) (i32.const 32))))
    (local.set $r3 (call $avifSourceRow (i32.add (global.get $avifSource4) (i32.const 48))))
    (local.set $cols (i32x4.add (i32x4.add (local.get $r0) (local.get $r1))
      (i32x4.add (local.get $r2) (local.get $r3))))
    (local.set $rows (i16x8.narrow_i32x4_s (local.get $r0) (local.get $r1)))
    (local.set $gains (i16x8.narrow_i32x4_s (local.get $r2) (local.get $r3)))
    (local.set $rows (i32x4.dot_i16x8_s
      (i16x8.add
        (i8x16.shuffle 0 1 2 3 8 9 10 11 16 17 18 19 24 25 26 27 (local.get $rows) (local.get $gains))
        (i8x16.shuffle 4 5 6 7 12 13 14 15 20 21 22 23 28 29 30 31 (local.get $rows) (local.get $gains)))
      (i16x8.splat (i32.const 1))))
    (local.set $gains (call $avifGains (local.get $cols) (local.get $rows)
      (local.get $top) (local.get $left) (local.get $dc)))
    ;; The same adaptive AV1 mode CDF used below estimates the cost of
    ;; switching away from DC. Its context comes from the top and left modes.
    (local.set $p (call $avifModeTable (local.get $x) (local.get $y)))
    (local.set $vCost (i32.const 4))
    (local.set $hCost (i32.const 4))
    (if (global.get $avifLossy) (then
      (local.set $a (i32.load16_u (local.get $p)))
      (local.set $b (i32.load16_u offset=2 (local.get $p)))
      (local.set $cost (i32.clz (local.get $a)))
      (local.set $vCost (call $avifModeCost (local.get $cost) (i32.sub (local.get $b) (local.get $a))))
      (local.set $hCost (call $avifModeCost (local.get $cost)
        (i32.sub (i32.load16_u offset=4 (local.get $p)) (local.get $b))))))
    (local.set $cost (i32.const 0))
    (if (local.get $y) (then
      (local.set $a (i32.sub (i32x4.extract_lane 0 (local.get $gains)) (local.get $vCost)))
      (if (i32.gt_s (local.get $a) (local.get $cost)) (then
        (global.set $avifMode (i32.const 1))
        (local.set $cost (local.get $a))
        (local.set $dc (local.get $top))))))
    (if (i32.and (i32.ne (local.get $x) (i32.const 0))
      (i32.gt_s (i32x4.extract_lane 2 (local.get $gains)) (i32.add (local.get $cost) (local.get $hCost)))) (then
      (global.set $avifMode (i32.const 2))
      (v128.store (global.get $avifPred4) (i32x4.splat (i32x4.extract_lane 0 (local.get $left))))
      (v128.store (i32.add (global.get $avifPred4) (i32.const 16)) (i32x4.splat (i32x4.extract_lane 1 (local.get $left))))
      (v128.store (i32.add (global.get $avifPred4) (i32.const 32)) (i32x4.splat (i32x4.extract_lane 2 (local.get $left))))
      (v128.store (i32.add (global.get $avifPred4) (i32.const 48)) (i32x4.splat (i32x4.extract_lane 3 (local.get $left)))))
      (else
        (v128.store (global.get $avifPred4) (local.get $dc))
        (v128.store (i32.add (global.get $avifPred4) (i32.const 16)) (local.get $dc))
        (v128.store (i32.add (global.get $avifPred4) (i32.const 32)) (local.get $dc))
        (v128.store (i32.add (global.get $avifPred4) (i32.const 48)) (local.get $dc))))
    (if (i32.and (global.get $avifLossy) (i32.ne (local.get $y) (i32.const 0))) (then
      (call $avifDiagonal (local.get $x) (local.get $y) (local.get $left)
        (local.get $r0) (local.get $r1) (local.get $r2) (local.get $r3))))
    (call $avifSym (local.get $p)
      (i32.const 13) (global.get $avifMode))
    (call $avif.avifAboveContext.i32.store8.3 (local.get $x) (call $avifModeCode (global.get $avifMode)))
    (call $avif.avifSideContext.i32.store8.3 (i32.and (local.get $y) (i32.const 60)) (call $avifModeCode (global.get $avifMode))))
  (func $avifEdges (param $x i32) (param $y i32)
    (param $a v128) (param $b v128) (param $c v128) (param $d v128)
      ;; The bottom-right child needs the opposite child's last pixel.
      (if (i32.eqz (i32.and (i32.or (local.get $x) (local.get $y)) (i32.const 4)))
        (then (global.set $avifCorner (i32x4.extract_lane 3 (local.get $d)))))
      (call $avif.avifTopColumns.i32.store.2 (i32.shl (local.get $x) (i32.const 1)) (call $avifPack (local.get $d)))
      (call $avif.avifLeftRows.i32.store.2 (i32.shl (i32.and (local.get $y) (i32.const 63)) (i32.const 1)) (call $avifPack
        (i32x4.replace_lane 2 (i32x4.replace_lane 1
          (i32x4.replace_lane 0 (local.get $d) (i32x4.extract_lane 3 (local.get $a)))
          (i32x4.extract_lane 3 (local.get $b))) (i32x4.extract_lane 3 (local.get $c))))))
  (global $avifFeedback (mut i32) (i32.const 0))
  (global $avifCarryU (mut i32) (i32.const 0))
  (global $avifCarryV (mut i32) (i32.const 0))
  (func $avifLossyBlock (param $x i32) (param $y i32) (param $ch i32)
    (param $uv i32) (param $u i32) (param $l i32)
    (local $candidate i32) (local $best i32) (local $cost i32) (local $rate i32) (local $lambda i32)
    (local $thresholds i32) (local $step0 v128) (local $step1 v128) (local $carry i32)
    (local $nearA v128) (local $trimA v128) (local $recA v128)
    (local $nearB v128) (local $trimB v128) (local $recB v128)
    (local $nearC v128) (local $trimC v128) (local $recC v128)
    (local $nearD v128) (local $trimD v128) (local $recD v128)
    (local $top i32) (local $left i32) (local $n i32) (local $sum i32) (local $off i32)
    (local $pred v128) (local $a v128) (local $b v128) (local $c v128) (local $d v128)
    (local $p0 v128) (local $p1 v128) (local $p2 v128) (local $p3 v128)
    ;; Each four-pixel edge stores two chroma sums and four luma samples.
    (local.set $top (i32.add (i32.shl (local.get $x) (i32.const 1)) (i32.mul (local.get $ch) (i32.const 3))))
    (local.set $left (i32.add (i32.shl (i32.and (local.get $y) (i32.const 63)) (i32.const 1)) (i32.mul (local.get $ch) (i32.const 3))))
    (if (i32.eq (local.get $ch) (i32.const 1))
      (then
        (local.set $p0 (v128.load (global.get $avifPred4)))
        (local.set $p1 (v128.load (i32.add (global.get $avifPred4) (i32.const 16))))
        (local.set $p2 (v128.load (i32.add (global.get $avifPred4) (i32.const 32))))
        (local.set $p3 (v128.load (i32.add (global.get $avifPred4) (i32.const 48)))))
      (else
        (if (local.get $x) (then
          (local.set $sum (call $avif.avifLeftRows.i32.load16_u (local.get $left)))
          (local.set $n (i32.const 4))))
        (if (i32.ne (local.get $y) (global.get $avifTileStart)) (then
          (local.set $sum (i32.add (local.get $sum) (call $avif.avifTopColumns.i32.load16_u (local.get $top))))
          (local.set $n (i32.add (local.get $n) (i32.const 4)))))
        (local.set $pred (i32x4.splat (if (result i32) (local.get $n)
          (then (i32.div_u (i32.add (local.get $sum) (i32.shr_u (local.get $n) (i32.const 1))) (local.get $n)))
          (else (i32.const 128)))))
        (local.set $p0 (local.get $pred)) (local.set $p1 (local.get $pred))
        (local.set $p2 (local.get $pred)) (local.set $p3 (local.get $pred))))
    (local.set $off (i32.shl (local.get $ch) (i32.const 6)))
    (i32x4.sub (call $avif.avifChannels4.v128.load.0 (local.get $off)) (i32x4.shl (local.get $p0) (i32.const 4)))
    (i32x4.sub (call $avif.avifChannels4.v128.load.16 (local.get $off)) (i32x4.shl (local.get $p1) (i32.const 4)))
    (i32x4.sub (call $avif.avifChannels4.v128.load.32 (local.get $off)) (i32x4.shl (local.get $p2) (i32.const 4)))
    (i32x4.sub (call $avif.avifChannels4.v128.load.48 (local.get $off)) (i32x4.shl (local.get $p3) (i32.const 4)))
    ;; Remove the four fractional bits only after both axes.
    i32.const 11 call $avifDct call $transpose4x4
    i32.const 15 call $avifDct call $transpose4x4
    local.set $d local.set $c local.set $b local.set $a
    (local.set $thresholds (i32.add (global.get $avifThresholds) (i32.shl (local.get $uv) (i32.const 7))))
    (local.set $step1 (select (global.get $avifUV1) (global.get $avifQ1) (local.get $uv)))
    (local.set $step0 (select (global.get $avifUV0) (global.get $avifQ0) (local.get $uv)))
    ;; Diffuse the DC rounding residual in coding order, independently
    ;; for Cb and Cr. The decoder still sees the standard quantizer.
    (if (local.get $uv) (then
      (local.set $a (i32x4.replace_lane 0 (local.get $a) (i32.add (i32x4.extract_lane 0 (local.get $a))
        (select (global.get $avifCarryU) (global.get $avifCarryV) (local.get $ch)))))))
    (local.set $nearA (call $avifNearest (local.get $a) (local.get $step0)))
    (if (local.get $uv) (then
      (local.set $carry (i32.sub (i32x4.extract_lane 0 (local.get $a))
        (i32.mul (i32x4.extract_lane 0 (local.get $nearA)) (i32x4.extract_lane 0 (local.get $step0)))))
      (local.set $carry (i32.div_s (i32.mul (local.get $carry)
        (global.get $avifFeedback)) (i32.const 32)))
      (if (local.get $ch) (then (global.set $avifCarryU (local.get $carry)))
        (else (global.set $avifCarryV (local.get $carry))))))
    (local.set $trimA (call $avifTrim (local.get $a) (local.get $nearA) (v128.load offset=0 (local.get $thresholds))))
    (local.set $nearB (call $avifNearest (local.get $b) (local.get $step1)))
    (local.set $trimB (call $avifTrim (local.get $b) (local.get $nearB) (v128.load offset=16 (local.get $thresholds))))
    (local.set $nearC (call $avifNearest (local.get $c) (local.get $step1)))
    (local.set $trimC (call $avifTrim (local.get $c) (local.get $nearC) (v128.load offset=32 (local.get $thresholds))))
    (local.set $nearD (call $avifNearest (local.get $d) (local.get $step1)))
    (local.set $trimD (call $avifTrim (local.get $d) (local.get $nearD) (v128.load offset=48 (local.get $thresholds))))
    (local.set $nearA (call $avifTrim (local.get $a) (local.get $nearA) (v128.load offset=64 (local.get $thresholds))))
    (local.set $nearB (call $avifTrim (local.get $b) (local.get $nearB) (v128.load offset=80 (local.get $thresholds))))
    (local.set $nearC (call $avifTrim (local.get $c) (local.get $nearC) (v128.load offset=96 (local.get $thresholds))))
    (local.set $nearD (call $avifTrim (local.get $d) (local.get $nearD) (v128.load offset=112 (local.get $thresholds))))
    ;; Candidate 0 is finer, 1 is coarser. If they coincide,
    ;; reconstruct once without probing the arithmetic coder.
    (local.set $candidate (i32.eqz (v128.any_true (v128.or
      (v128.or (v128.xor (local.get $nearA) (local.get $trimA)) (v128.xor (local.get $nearB) (local.get $trimB)))
      (v128.or (v128.xor (local.get $nearC) (local.get $trimC)) (v128.xor (local.get $nearD) (local.get $trimD)))))))
    (local.set $best (i32.const -1))
    (local.set $lambda (select (global.get $avifLambdaUV) (global.get $avifLambdaY) (local.get $uv)))
    ;; In a smooth block, the only AC term may describe a visible gradient.
    ;; Prefer preserving it over reducing the residual to DC alone.
    (if (i32.eqz (v128.any_true (v128.or
      (v128.or (i32x4.replace_lane 0 (local.get $trimA) (i32.const 0)) (local.get $trimB))
      (v128.or (local.get $trimC) (local.get $trimD))))) (then
      (local.set $lambda (i32.shr_u (i32.mul (local.get $lambda) (i32.const 5)) (i32.const 3)))))
    (loop $trials
      (v128.store (global.get $avifLevels) (select (local.get $trimA) (local.get $nearA) (local.get $candidate)))
      (v128.store (i32.add (global.get $avifLevels) (i32.const 32)) (select (local.get $trimB) (local.get $nearB) (local.get $candidate)))
      (v128.store (i32.add (global.get $avifLevels) (i32.const 64)) (select (local.get $trimC) (local.get $nearC) (local.get $candidate)))
      (v128.store (i32.add (global.get $avifLevels) (i32.const 96)) (select (local.get $trimD) (local.get $nearD) (local.get $candidate)))
      (i32x4.mul (v128.load (global.get $avifLevels)) (local.get $step0))
      (i32x4.mul (v128.load (i32.add (global.get $avifLevels) (i32.const 32))) (local.get $step1))
      (i32x4.mul (v128.load (i32.add (global.get $avifLevels) (i32.const 64))) (local.get $step1))
      (i32x4.mul (v128.load (i32.add (global.get $avifLevels) (i32.const 96))) (local.get $step1))
      call $transpose4x4 call $avifIdct call $transpose4x4 call $avifIdct
      local.set $d local.set $c local.set $b local.set $a
      (local.set $a (call $avifRecon (local.get $p0) (local.get $a)))
      (local.set $b (call $avifRecon (local.get $p1) (local.get $b)))
      (local.set $c (call $avifRecon (local.get $p2) (local.get $c)))
      (local.set $d (call $avifRecon (local.get $p3) (local.get $d)))
      (if (i32.or (i32.eqz (local.get $candidate)) (i32.ne (local.get $best) (i32.const -1))) (then
        ;; Both distortion and rate cost use eight fractional bits.
        (local.set $cost (call $avifDistortion (local.get $off) (local.get $a) (local.get $b) (local.get $c) (local.get $d)))
        (if (i32.eqz (local.get $uv)) (then
          (local.set $cost (i32.add (local.get $cost) (call $avifSeam (local.get $x) (local.get $y)
            (local.get $a) (local.get $b) (local.get $c) (local.get $d))))))
        ;; Rate cannot be negative. Stop when distortion alone loses.
        (if (i32.lt_u (local.get $cost) (local.get $best)) (then
          (local.set $rate (call $avifRate (local.get $uv) (local.get $u) (local.get $l) (local.get $candidate)))
          (local.set $cost (i32.add (local.get $cost)
            (i32.wrap_i64 (i64.shr_u (i64.mul (i64.extend_i32_u (local.get $lambda))
              (i64.extend_i32_u (local.get $rate))) (i64.const 8)))))))
        (if (i32.eqz (local.get $candidate))
          (then
            (local.set $best (local.get $cost))
            (local.set $recA (local.get $a))
            (local.set $recB (local.get $b))
            (local.set $recC (local.get $c))
            (local.set $recD (local.get $d))
            (local.set $candidate (i32.const 1))
            (br $trials))
          (else
            (if (i32.le_u (local.get $best) (local.get $cost)) (then
              (v128.store (global.get $avifLevels) (local.get $nearA))
              (local.set $a (local.get $recA))
              (v128.store (i32.add (global.get $avifLevels) (i32.const 32)) (local.get $nearB))
              (local.set $b (local.get $recB))
              (v128.store (i32.add (global.get $avifLevels) (i32.const 64)) (local.get $nearC))
              (local.set $c (local.get $recC))
              (v128.store (i32.add (global.get $avifLevels) (i32.const 96)) (local.get $nearD))
              (local.set $d (local.get $recD))
            )))))))
    (if (i32.eq (local.get $ch) (i32.const 1)) (then
      (if (local.get $y) (then
        (call $avifFilterTrial (i32.sub (i32x4.extract_lane 0 (local.get $a))
          (call $avif.avifTopColumns.i32.load8_u.2 (i32.shl (local.get $x) (i32.const 1))))
          (i32.shr_s (i32.sub (i32.sub (i32.shl (i32x4.extract_lane 0 (local.get $a)) (i32.const 4))
            (i32.load (global.get $avifSource4))) (i32x4.extract_lane 0 (call $avifTopError (local.get $x) (local.get $y)))) (i32.const 4)))))
      (call $avifEdges (local.get $x) (local.get $y) (local.get $a) (local.get $b) (local.get $c) (local.get $d))
      (return)))
    (call $avif.avifTopColumns.i32.store16 (local.get $top)
      (i32.add (i32.add (i32x4.extract_lane 0 (local.get $d)) (i32x4.extract_lane 1 (local.get $d)))
        (i32.add (i32x4.extract_lane 2 (local.get $d)) (i32x4.extract_lane 3 (local.get $d)))))
    (call $avif.avifLeftRows.i32.store16 (local.get $left)
      (i32x4.extract_lane 3 (i32x4.add (i32x4.add (local.get $a) (local.get $b))
        (i32x4.add (local.get $c) (local.get $d))))))

  ;; Input starts at 32768. Clamp coordinates for padded edge blocks.
  (global $avifW (mut i32) (i32.const 0))
  (global $avifH (mut i32) (i32.const 0))
  (global $avifMono (mut i32) (i32.const 0))
  (func $avifPixel (param $x i32) (param $y i32) (param $ch i32) (result i32)
    (local $p i32)
    (local.set $p (i32.add (local.get $ch)
      (i32.shl (i32.add (call $avifMin (local.get $x) (i32.sub (global.get $avifW) (i32.const 1)))
        (i32.mul (global.get $avifW) (call $avifMin (local.get $y) (i32.sub (global.get $avifH) (i32.const 1))))) (i32.const 2))))
    (call $avifSpan (i32.add (i32.const 32768) (local.get $p)) (i32.const 1))
    (i32.load8_u offset=32768 (local.get $p)))
  (func $avifRow (param $x i32) (param $y i32) (param $ch i32) (param $pred v128) (result v128)
    (i32x4.sub (v128.and (i32x4.splat (i32.const 255))
      (i32x4.shr_u (call $avifRgba (local.get $x) (local.get $y))
        (i32.shl (local.get $ch) (i32.const 3)))) (local.get $pred)))
  (func $avifRgbRow (param $x i32) (param $y i32) (param $ch i32) (param $pred v128) (result v128)
    (if (i32.eq (global.get $avifMode) (i32.const 2)) (then
      (local.set $pred (i32x4.splat (call $avifPixel (i32.sub (local.get $x) (i32.const 1))
        (local.get $y) (local.get $ch))))))
    (call $avifRow (local.get $x) (local.get $y) (local.get $ch) (local.get $pred)))
  (func $avifPlane (param $x i32) (param $y i32) (param $ch i32) (param $uv i32)
    (local $i i32) (local $sum i32) (local $n i32)
    (local $pred v128) (local $a v128) (local $b v128) (local $c v128) (local $d v128)
    (local $top i32) (local $left i32) (local $u i32) (local $l i32)
    (local $dc i32)
    ;; Each block owns four consecutive context bytes. Its origin must
    ;; be a multiple of four in the 12-bit plane coordinate space.
    (if (i32.or (i32.and (local.get $x) (i32.const 0xfffff003))
      (i32.or (i32.and (local.get $y) (i32.const 0xfffff003)) (i32.ge_u (local.get $ch) (i32.const 4)))) (then unreachable))
    ;; Neighbor codes 0=empty, 1=AC only, 2=negative DC, 3=positive DC.
    (local.set $top (i32.add (i32.add (global.get $avifAboveContext) (local.get $x)) (local.get $ch)))
    (local.set $left (i32.add (i32.add (global.get $avifSideContext) (i32.and (local.get $y) (i32.const 60))) (local.get $ch)))
    (local.set $u (i32.load8_u (local.get $top)))
    (local.set $l (i32.load8_u (local.get $left)))
    (if (global.get $avifLossy)
      (then (call $avifLossyBlock (local.get $x) (local.get $y) (local.get $ch) (local.get $uv) (local.get $u) (local.get $l)))
      (else
        (if (result v128 v128 v128 v128) (local.get $uv)
          (then
            ;; In RGB identity mode, project the green prediction direction
            ;; onto the other two channels. Neighbor samples are exact.
            (if (i32.eq (global.get $avifMode) (i32.const 1))
              (then (local.set $pred (call $avifRow (local.get $x)
                (i32.sub (local.get $y) (i32.const 1)) (local.get $ch) (local.get $pred))))
              (else
                (if (i32.eqz (global.get $avifMode)) (then
                  (loop $edges
                    (if (local.get $x) (then
                      (local.set $sum (i32.add (local.get $sum) (call $avifPixel (i32.sub (local.get $x) (i32.const 1))
                        (i32.add (local.get $y) (local.get $i)) (local.get $ch))))
                      (local.set $n (i32.add (local.get $n) (i32.const 1)))))
                    (if (i32.ne (local.get $y) (global.get $avifTileStart)) (then
                      (local.set $sum (i32.add (local.get $sum) (call $avifPixel (i32.add (local.get $x) (local.get $i))
                        (i32.sub (local.get $y) (i32.const 1)) (local.get $ch))))
                      (local.set $n (i32.add (local.get $n) (i32.const 1)))))
                    (local.set $i (i32.add (local.get $i) (i32.const 1)))
                    (br_if $edges (i32.lt_u (local.get $i) (i32.const 4))))
                  (local.set $pred (i32x4.splat (if (result i32) (local.get $n)
                    (then (i32.div_u (i32.add (local.get $sum) (i32.shr_u (local.get $n) (i32.const 1))) (local.get $n)))
                    (else (i32.const 128)))))))))
            (call $avifRgbRow (local.get $x) (local.get $y) (local.get $ch) (local.get $pred))
            (call $avifRgbRow (local.get $x) (i32.add (local.get $y) (i32.const 1)) (local.get $ch) (local.get $pred))
            (call $avifRgbRow (local.get $x) (i32.add (local.get $y) (i32.const 2)) (local.get $ch) (local.get $pred))
            (call $avifRgbRow (local.get $x) (i32.add (local.get $y) (i32.const 3)) (local.get $ch) (local.get $pred)))
          (else
            ;; The lossless primary plane and the auxiliary alpha item share
            ;; the directional predictor. Their reconstructed edges are exact.
            (local.set $a (v128.load (global.get $avifSource4)))
            (local.set $b (v128.load (i32.add (global.get $avifSource4) (i32.const 16))))
            (local.set $c (v128.load (i32.add (global.get $avifSource4) (i32.const 32))))
            (local.set $d (v128.load (i32.add (global.get $avifSource4) (i32.const 48))))
            (call $avifEdges (local.get $x) (local.get $y)
              (local.get $a) (local.get $b) (local.get $c) (local.get $d))
            (i32x4.sub (local.get $a) (v128.load (global.get $avifPred4)))
            (i32x4.sub (local.get $b) (v128.load (i32.add (global.get $avifPred4) (i32.const 16))))
            (i32x4.sub (local.get $c) (v128.load (i32.add (global.get $avifPred4) (i32.const 32))))
            (i32x4.sub (local.get $d) (v128.load (i32.add (global.get $avifPred4) (i32.const 48))))))
        call $avifWht call $transpose4x4 call $avifWht call $transpose4x4
        local.set $d local.set $c local.set $b local.set $a
        (v128.store (global.get $avifLevels) (local.get $a))
        (v128.store (i32.add (global.get $avifLevels) (i32.const 32)) (local.get $b))
        (v128.store (i32.add (global.get $avifLevels) (i32.const 64)) (local.get $c))
        (v128.store (i32.add (global.get $avifLevels) (i32.const 96)) (local.get $d))
      ))
    (local.set $dc (call $avifCodeBlock (local.get $uv) (local.get $u) (local.get $l)))
    (i32.store8 (local.get $top) (local.get $dc))
    (i32.store8 (local.get $left) (local.get $dc)))
  (func $avifCodeBlock (param $uv i32) (param $u i32) (param $l i32) (result i32)
    (local $n i32) (local $sum i32) (local $dc i32) (local $ctx i32)
    (local $levels v128) (local $clipped v128) (local $mask i32)
    ;; Pack four stride-8 rows. Signed saturation before abs preserves
    ;; nonzero positions and both clipped context magnitudes.
    (local.set $levels (i8x16.abs (i8x16.narrow_i16x8_s
      (i16x8.narrow_i32x4_s (v128.load (global.get $avifLevels)) (v128.load (i32.add (global.get $avifLevels) (i32.const 32))))
      (i16x8.narrow_i32x4_s (v128.load (i32.add (global.get $avifLevels) (i32.const 64))) (v128.load (i32.add (global.get $avifLevels) (i32.const 96)))))))
    ;; Map the packed rows to $avifScanOrder.
    (local.set $mask (i8x16.bitmask (i8x16.ne
      (i8x16.shuffle 0 1 4 8 5 2 3 6 9 12 13 10 7 11 14 15 (local.get $levels) (local.get $levels))
      (v128.const i32x4 0 0 0 0))))
    (local.set $clipped (i8x16.min_u (local.get $levels) (i8x16.splat (i32.const 15))))
    (v128.store (global.get $avifPadding) (i64x2.extend_low_i32x4_u (local.get $clipped)))
    (v128.store (i32.add (global.get $avifPadding) (i32.const 16)) (i64x2.extend_high_i32x4_u (local.get $clipped)))
    (local.set $clipped (i8x16.min_u (local.get $levels) (i8x16.splat (i32.const 3))))
    ;; Sum right, below, diagonal and two-away neighbours directly in
    ;; scan order. Lane zero has context zero regardless of neighbours.
    (v128.store (i32.add (global.get $avifPadding) (i32.const 64))
      (i8x16.add (v128.const i8x16 0 1 1 6 6 6 6 6 6 6 21 21 21 21 21 21)
        (i8x16.min_u (i8x16.splat (i32.const 4))
          (i8x16.avgr_u (v128.const i32x4 0 0 0 0)
            (i8x16.add
              (i8x16.add
                (i8x16.shuffle 16 2 5 9 6 3 16 7 10 13 14 11 16 16 15 16 (local.get $clipped) (v128.const i32x4 0 0 0 0))
                (i8x16.shuffle 16 5 8 12 9 6 7 10 13 16 16 14 11 15 16 16 (local.get $clipped) (v128.const i32x4 0 0 0 0)))
              (i8x16.add
                (i8x16.shuffle 16 6 9 13 10 7 16 11 14 16 16 15 16 16 16 16 (local.get $clipped) (v128.const i32x4 0 0 0 0))
                (i8x16.add
                  (i8x16.shuffle 16 3 6 10 7 16 16 16 11 14 15 16 16 16 16 16 (local.get $clipped) (v128.const i32x4 0 0 0 0))
                  (i8x16.shuffle 16 9 12 16 13 10 11 14 16 16 16 16 15 16 16 16 (local.get $clipped) (v128.const i32x4 0 0 0 0)))))))))
    (if (local.get $uv) (then (local.set $ctx (i32.add (i32.const 7)
      (i32.add (i32.gt_u (local.get $u) (i32.const 0)) (i32.gt_u (local.get $l) (i32.const 0)))))))
    (call $avifBinary (call $avifIndex (global.get $avifCoeffCdfs) (i32.const 6) (local.get $ctx))
      (i32.eqz (local.get $mask)))
    (if (local.get $mask) (then
      (local.set $sum (i32.add (call $avifNeighbor (local.get $u)) (call $avifNeighbor (local.get $l))))
      (if (i32.and (global.get $avifLossy) (i32.eqz (local.get $uv))) (then
        (call $avifSym (call $avifTxTable) (i32.const 7) (i32.const 1))))
      (call $avifCoeff (local.get $uv) (local.get $mask)
        (select (i32.const 1) (i32.mul (i32.const 2) (i32.gt_s (local.get $sum) (i32.const 0)))
          (i32.lt_s (local.get $sum) (i32.const 0))))
      (local.set $n (call $avifValue (i32.const 0)))
      (local.set $dc (select (i32.const 1)
        (select (i32.const 2) (i32.const 3) (i32.lt_s (local.get $n) (i32.const 0)))
        (i32.eqz (local.get $n))))))
    (local.get $dc))
  (func $avifNeighbor (param $v i32) (result i32)
    (i32.sub (i32.eq (local.get $v) (i32.const 3)) (i32.eq (local.get $v) (i32.const 2))))

  ;; At the right/bottom boundary the
  ;; decoder collapses the split alternatives into a temporary binary CDF.
  (func $avifProb (param $p i32) (param $k i32) (result i32)
    (local $bounds i32)
    (local.set $p (i32.sub (call $avifIndex (local.get $p) (i32.const 2) (local.get $k)) (i32.const 2)))
    (call $avifSpan (local.get $p) (i32.const 4))
    (local.set $bounds (i32.load align=2 (local.get $p)))
    (i32.sub (i32.shr_u (local.get $bounds) (i32.const 16)) (i32.and (local.get $bounds) (i32.const 65535))))
  (global $avifSampling (mut i32) (i32.const 0))
  (global $avifGray (mut i32) (i32.const 0))

  ;; Pool 4x4 into 2x2 for 420 or 2x4 for 422. The last luma block
  ;; in the group emits the assembled 4x4 chroma block.
  (func $avifPool (param $src i32) (param $dst i32)
    (local $v v128) (local $step i32) (local $i i32) (local $j i32)
    ;; Pool a complete, aligned 4x4 block in the fixed transform scratch.
    (if (i32.or (i32.and (local.get $src) (i32.const 63))
      (i32.or (i32.gt_u (local.get $src) (i32.const 4032)) (i32.gt_u (local.get $dst) (i32.const 104)))) (then unreachable))
    (local.set $step (select (i32.const 16) (i32.const 32) (i32.eq (global.get $avifSampling) (i32.const 2))))
    (loop $rows
      (local.set $v (i32x4.add (v128.load (i32.add (local.get $src) (local.get $i)))
        (v128.load (i32.add (local.get $src) (i32.sub (i32.add (local.get $i) (local.get $step)) (i32.const 16))))))
      (local.set $v (i32x4.add (local.get $v)
        (i8x16.shuffle 4 5 6 7 0 1 2 3 12 13 14 15 8 9 10 11 (local.get $v) (local.get $v))))
      (local.set $v (i32x4.shr_u (i32x4.add (local.get $v) (i32x4.splat (i32.const 2))) (i32.const 2)))
      ;; dst selects the plane, column pair and (in 4:2:0) the pair of rows.
      ;; j addresses a row within that group, so these bits never overlap.
      (call $avif.avifPools.v128.store64_lane.lane0 (i32.or (local.get $dst) (local.get $j))
        (i8x16.shuffle 0 1 2 3 8 9 10 11 0 1 2 3 8 9 10 11 (local.get $v) (local.get $v)))
      (local.set $j (i32.add (local.get $j) (i32.const 16)))
      (br_if $rows (i32.lt_u (local.tee $i (i32.add (local.get $i) (local.get $step))) (i32.const 64)))))

  ;; Neighbor widths in pixels, one entry per 4x4. Bit 7 marks a coded
  ;; 8x8 so it contributes to partition contexts but not skip contexts.
  (data $avifSkipCdfs "\83\40\00\80\00\00\e0\11\00\80\00\00")
  ;; AV1 reads one signed change after the first skip flag in a
  ;; superblock. A skipped whole superblock carries no delta.
  (global $avifDelta (mut i32) (i32.const 0))
  (global $avifSignal (mut i32) (i32.const 0))
  (global $avifLocalLF (mut i32) (i32.const 0))
  (global $avifPrevLF (mut i32) (i32.const 0))
  (global $avifNextLF (mut i32) (i32.const 0))
  ;; Insert delta_lf_res=3, delta_lf_multi=0 before the loop filter.
  ;; The preceding bit is delta_lf_present. Keep the suffix byte-aligned
  ;; for the existing header writer until all optional fields are known.
  (func $avifInsertLF (param $p i32) (param $bit i32) (param $end i32)
    (local $a i32) (local $b i32) (local $v i32) (local $mask i32)
    (local.set $a (i32.add (local.get $p) (i32.shr_u (i32.sub (local.get $bit) (i32.const 1)) (i32.const 3))))
    (local.set $b (i32.add (local.get $p) (i32.shr_u (i32.add (local.get $end) (i32.const 7)) (i32.const 3))))
    (call $avifHeader.i32.store8.0 (local.get $b) (i32.const 0))
    (loop $shift
      (call $avifHeader.i32.store8.0 (local.get $b) (i32.or (i32.shr_u (call $avifHeader.i32.load8_u.0 (local.get $b)) (i32.const 3))
        (i32.shl (call $avifHeader.i32.load8_u.0 (i32.sub (local.get $b) (i32.const 1))) (i32.const 5))))
      (br_if $shift (i32.gt_u (local.tee $b (i32.sub (local.get $b) (i32.const 1))) (local.get $a))))
    ;; Shift the first byte too, then restore the unchanged prefix and
    ;; replace delta_lf_present with 1110 (it may cross a byte boundary).
    (local.set $v (call $read32be (local.get $a)))
    (local.set $bit (i32.and (i32.sub (local.get $bit) (i32.const 1)) (i32.const 7)))
    (local.set $mask (i32.shr_u (i32.const -1) (local.get $bit)))
    (call $avifHeader.i32.store8.0 (local.get $a) (i32.shr_u (local.get $v) (i32.const 27)))
    (call $avifBe (local.get $a) (i32.or
      (i32.and (local.get $v) (i32.xor (local.get $mask) (i32.const -1)))
      (i32.or (i32.shr_u (i32.const 0xe0000000) (local.get $bit))
        (i32.and (call $read32be (local.get $a)) (i32.shr_u (local.get $mask) (i32.const 4)))))))
  (global $avifPrevQ (mut i32) (i32.const 0))
  (func $avifWriteDelta (local $delta i32) (local $d i32) (local $bits i32)
    (local.set $delta (i32.sub (global.get $avifQ) (global.get $avifPrevQ)))
    (local.set $d (call $avifAbs (local.get $delta)))
    (call $avifFour (global.get $avifDeltaQ) (call $avifMin (local.get $d) (i32.const 3)))
    (if (i32.ge_u (local.get $d) (i32.const 3)) (then
      (local.set $d (i32.sub (local.get $d) (i32.const 1)))
      (local.set $bits (i32.sub (i32.const 31) (i32.clz (local.get $d))))
      (call $avifLiteral (i32.sub (local.get $bits) (i32.const 1)) (i32.const 3))
      (call $avifLiteral (local.get $d) (local.get $bits))))
    (if (local.get $d) (then
      (call $avifBit (i32.lt_s (local.get $delta) (i32.const 0))))))
  (func $avifSkipFlag (param $x i32) (param $y i32) (param $size i32) (param $skip i32)
    (local $a i32) (local $b i32) (local $ctx i32)
    (local.set $a (i32.add (global.get $avifColumnSizes) (i32.shr_u (local.get $x) (i32.const 2))))
    (local.set $b (i32.add (global.get $avifRowSizes) (i32.shr_u (local.get $y) (i32.const 2))))
    (local.set $ctx (i32.add (i32.lt_u (i32.sub (i32.load8_u (local.get $a)) (i32.const 8)) (i32.const 32))
      (i32.lt_u (i32.sub (i32.load8_u (local.get $b)) (i32.const 8)) (i32.const 32))))
    (call $avifBinary (select (i32.sub (i32.add (global.get $avifSkipModeCdfs) (i32.mul (local.get $ctx) (i32.const 6))) (i32.const 6))
      (global.get $avifSkip) (local.get $ctx)) (local.get $skip))
    (if (global.get $avifSignal) (then
      (global.set $avifSignal (i32.const 0))
      ;; A skipped superblock leaves the decoder's quantizer unchanged.
      ;; The next superblock sets up its own steps before partitioning.
      (if (i32.eqz (i32.and (local.get $skip) (i32.eq (local.get $size) (i32.const 64))))
        (then
          (call $avifWriteDelta)
          (global.set $avifPrevQ (global.get $avifQ))
          (if (global.get $avifLocalLF) (then
            (local.set $ctx (i32.sub (global.get $avifNextLF) (global.get $avifPrevLF)))
            (call $avifFour (global.get $avifDeltaLf) (call $avifAbs (local.get $ctx)))
            (if (local.get $ctx) (then (call $avifBit (i32.lt_s (local.get $ctx) (i32.const 0)))))
            (global.set $avifPrevLF (global.get $avifNextLF))))))))
    (if (i32.and (i32.ge_u (local.get $size) (i32.const 8)) (i32.eqz (local.get $skip))) (then
      (memory.fill (local.get $a) (i32.or (local.get $size) (i32.const 128)) (i32.shr_u (local.get $size) (i32.const 2)))
      (memory.fill (local.get $b) (i32.or (local.get $size) (i32.const 128)) (i32.shr_u (local.get $size) (i32.const 2)))
      (return)))
    (memory.fill (local.get $a) (local.get $size) (i32.shr_u (local.get $size) (i32.const 2)))
    (memory.fill (local.get $b) (local.get $size) (i32.shr_u (local.get $size) (i32.const 2))))

  ;; Compare against the decoded boundary, not the original pixels.
  (func $avifDC (param $x i32) (param $y i32) (param $size i32) (param $ch i32) (result i32)
    (local $n i32) (local $sum i32) (local $i i32) (local $p i32)
    ;; Each four-sample edge is an eight-byte record. Walk in bytes;
    ;; the top ring spans a tile and the left ring one superblock.
    (local.set $x (i32.shl (local.get $x) (i32.const 1)))
    (local.set $y (i32.shl (local.get $y) (i32.const 1)))
    (local.set $size (i32.shl (local.get $size) (i32.const 1)))
    (loop $edges
      (if (local.get $y) (then
        (local.set $p (i32.add (global.get $avifTopColumns) (i32.and (i32.add (local.get $x) (local.get $i)) (i32.const 8184))))
        (local.set $sum (i32.add (local.get $sum) (call $avifEdgeSum (local.get $p) (local.get $ch))))
        (local.set $n (i32.add (local.get $n) (i32.const 4)))))
      (if (local.get $x) (then
        (local.set $p (i32.add (global.get $avifLeftRows) (i32.and (i32.add (local.get $y) (local.get $i)) (i32.const 120))))
        (local.set $sum (i32.add (local.get $sum) (call $avifEdgeSum (local.get $p) (local.get $ch))))
        (local.set $n (i32.add (local.get $n) (i32.const 4)))))
      (br_if $edges (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 8))) (local.get $size))))
    (if (result i32) (local.get $n)
      (then (i32.div_u (i32.add (local.get $sum) (i32.shr_u (local.get $n) (i32.const 1))) (local.get $n)))
      (else (i32.const 128))))
  (func $avifEdgeSum (param $p i32) (param $ch i32) (result i32)
    (if (result i32) (i32.eq (local.get $ch) (i32.const 1))
      (then (call $avifSum4 (call $avifEdge (local.get $p))))
      (else (i32.load16_u (i32.add (local.get $p) (i32.mul (local.get $ch) (i32.const 3)))))))

  (func $avifFlat (param $x i32) (param $y i32) (param $size i32) (result i32)
    (local $dx i32) (local $dy i32) (local $p i32) (local $limit i32)
    (local $luma i32) (local $cb i32) (local $cr i32) (local $sub i32)
    (local $color v128) (local $diff v128) (local $tolerance v128)
    (local.set $p (call $addr (global.get $input) (i32.add (local.get $x) (i32.mul (local.get $y) (global.get $avifW)))))
    (call $avifSpan (local.get $p) (i32.const 4))
    ;; Alpha has its own lossless plane and must not split a flat RGB block.
    (local.set $tolerance (v128.or (i32x4.splat (i32.const 0xff000000))
      (i8x16.splat (i32.shr_u (global.get $avifQ) (i32.const 7)))))
    (local.set $color (v128.load32_splat (local.get $p)))
    (loop $rows
      (call $avifSpan (local.get $p) (i32.shl (local.get $size) (i32.const 2)))
      (local.set $dx (i32.const 0))
      (loop $cols
        (if (i32.gt_u (i32.add (local.get $dx) (i32.const 4)) (local.get $size)) (then unreachable))
        (local.set $diff (v128.load (call $addr (local.get $p) (local.get $dx))))
        (local.set $diff (v128.or (i8x16.sub_sat_u (local.get $diff) (local.get $color))
                                  (i8x16.sub_sat_u (local.get $color) (local.get $diff))))
        (if (v128.any_true (i8x16.gt_u (local.get $diff) (local.get $tolerance)))
          (then (return (i32.const 0))))
        (br_if $cols (i32.lt_u (local.tee $dx (i32.add (local.get $dx) (i32.const 4))) (local.get $size))))
      (local.set $p (call $addr (local.get $p) (global.get $avifW)))
      (br_if $rows (i32.lt_u (local.tee $dy (i32.add (local.get $dy) (i32.const 1))) (local.get $size))))
    (local.set $luma (call $avifDC (local.get $x) (local.get $y) (local.get $size) (i32.const 1)))
    (call $avifConvert (local.get $x) (local.get $y))
    ;; Allow less DC drift in smooth areas at ordinary web qualities.
    (local.set $limit (i32.shr_u (global.get $avifQ)
      (select (i32.const 5) (i32.const 6) (i32.gt_u (global.get $avifQ) (i32.const 144)))))
    (if (i32.gt_u (call $avifAbs (i32.sub (i32x4.extract_lane 0 (call $avifSourceRow (global.get $avifSource4))) (local.get $luma))) (local.get $limit))
      (then (return (i32.const 0))))
    (i32.store (global.get $avifFlatValues) (i32.mul (local.get $luma) (i32.const 0x01010101)))
    (if (global.get $avifGray) (then (return (i32.const 1))))
    (local.set $sub (i32.eq (global.get $avifSampling) (i32.const 1)))
    (local.set $x (i32.shr_u (local.get $x) (local.get $sub)))
    (local.set $y (i32.shr_u (local.get $y) (local.get $sub)))
    (local.set $size (i32.shr_u (local.get $size) (local.get $sub)))
    (local.set $cb (call $avifDC (local.get $x) (local.get $y) (local.get $size) (i32.const 2)))
    (local.set $cr (call $avifDC (local.get $x) (local.get $y) (local.get $size) (i32.const 0)))
    (i32.store offset=4 (global.get $avifFlatValues) (i32.mul (local.get $cb) (i32.const 4)))
    (i32.store offset=8 (global.get $avifFlatValues) (i32.mul (local.get $cr) (i32.const 4)))
    (i32.and (i32.le_u (call $avifAbs (i32.sub (i32x4.extract_lane 0 (call $avifSourceRow (global.get $avifCb4))) (local.get $cb))) (local.get $limit))
      (i32.le_u (call $avifAbs (i32.sub (i32x4.extract_lane 0 (call $avifSourceRow (global.get $avifCr4))) (local.get $cr))) (local.get $limit))))
  (func $avifSkipBlock (param $x i32) (param $y i32) (param $size i32)
    (local $i i32) (local $a i32) (local $b i32)
    (call $avifSkipFlag (local.get $x) (local.get $y) (local.get $size) (i32.const 1))
    (call $avifSym (call $avifModeTable (local.get $x) (local.get $y))
      (i32.const 13) (i32.const 0))
    (if (i32.eqz (global.get $avifGray)) (then
      (call $avifSym (global.get $avifUvModes) (i32.const 14) (i32.const 0))))
    (loop $luma
      (local.set $a (i32.add (local.get $x) (local.get $i)))
      (local.set $b (i32.and (i32.add (local.get $y) (local.get $i)) (i32.const 60)))
      (call $avif.avifAboveContext.i32.store8.1 (local.get $a) (i32.const 0))
      (call $avif.avifAboveContext.i32.store8.3 (local.get $a) (i32.const 0))
      (call $avif.avifSideContext.i32.store8.1 (local.get $b) (i32.const 0))
      (call $avif.avifSideContext.i32.store8.3 (local.get $b) (i32.const 0))
      (call $avif.avifTopColumns.i32.store.2 (i32.shl (local.get $a) (i32.const 1)) (i32.load (global.get $avifFlatValues)))
      (call $avif.avifLeftRows.i32.store.2 (i32.shl (local.get $b) (i32.const 1)) (i32.load (global.get $avifFlatValues)))
      (br_if $luma (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 4))) (local.get $size))))
    (call $avifFlatChroma (local.get $x) (local.get $y) (local.get $size) (i32.const 0)))
  (func $avifFlatChroma (param $x i32) (param $y i32) (param $size i32) (param $coded i32)
    (local $i i32) (local $a i32) (local $b i32)
    (if (global.get $avifGray) (then (return)))
    (if (global.get $avifSampling) (then
      (local.set $x (i32.shr_u (local.get $x) (i32.const 1)))
      (local.set $y (i32.shr_u (local.get $y) (i32.const 1)))
      (local.set $size (i32.shr_u (local.get $size) (i32.const 1)))))
    (if (local.get $coded) (then
      (call $avifEmptyUV (i32.add (local.get $x) (i32.const 2)) (i32.add (local.get $y) (i32.const 2)) (local.get $size))
      (call $avifEmptyUV (local.get $x) (local.get $y) (local.get $size))))
    (local.set $i (i32.const 0))
    (loop $uv
      (local.set $a (i32.add (local.get $x) (local.get $i)))
      (local.set $b (i32.and (i32.add (local.get $y) (local.get $i)) (i32.const 60)))
      (call $avif.avifAboveContext.i32.store8 (local.get $a) (i32.const 0))
      (call $avif.avifAboveContext.i32.store8.2 (local.get $a) (i32.const 0))
      (call $avif.avifSideContext.i32.store8 (local.get $b) (i32.const 0))
      (call $avif.avifSideContext.i32.store8.2 (local.get $b) (i32.const 0))
      (call $avif.avifTopColumns.i32.store16 (i32.shl (local.get $a) (i32.const 1)) (i32.load offset=8 (global.get $avifFlatValues)))
      (call $avif.avifTopColumns.i32.store16.6 (i32.shl (local.get $a) (i32.const 1)) (i32.load offset=4 (global.get $avifFlatValues)))
      (call $avif.avifLeftRows.i32.store16 (i32.shl (local.get $b) (i32.const 1)) (i32.load offset=8 (global.get $avifFlatValues)))
      (call $avif.avifLeftRows.i32.store16.6 (i32.shl (local.get $b) (i32.const 1)) (i32.load offset=4 (global.get $avifFlatValues)))
      (br_if $uv (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 4))) (local.get $size)))))
  (func $avifPartitionToken (param $x i32) (param $y i32) (param $size i32) (param $half i32) (param $ctx i32) (param $split i32)
    (local $p i32) (local $cols i32) (local $rows i32) (local $k i32) (local $sum i32)
    (if (i32.eq (local.get $size) (i32.const 8))
      (then (call $avifFour (call $avifIndex (global.get $avifPart8) (i32.const 10) (local.get $ctx)) (local.get $split)))
      (else
        (local.set $p (call $avifIndex (call $avifIndex (global.get $avifPart) (i32.const 88)
          (i32.sub (call $avifLog (local.get $size)) (i32.const 4))) (i32.const 22) (local.get $ctx)))
        (local.set $cols (i32.lt_u (i32.add (local.get $x) (local.get $half)) (global.get $avifW)))
        (local.set $rows (i32.lt_u (i32.add (local.get $y) (local.get $half)) (global.get $avifH)))
        (if (i32.and (local.get $cols) (local.get $rows))
          (then (call $avifSym (local.get $p) (i32.const 10) (local.get $split)))
          (else (if (i32.or (local.get $cols) (local.get $rows)) (then
            (local.set $sum (i32.const 0))
            (local.set $k (i32.const 1))
            (loop $gather
              ;; codes 2,3,4,6,7,9 for bottom; 1,3,4,5,6,8 for right.
              (if (i32.and (i32.shl (i32.const 1) (local.get $k))
                (select (i32.const 0x2dc) (i32.const 0x17a) (local.get $cols)))
                (then (local.set $sum (i32.add (local.get $sum) (call $avifProb (local.get $p) (local.get $k))))))
              (local.set $k (i32.add (local.get $k) (i32.const 1)))
              (br_if $gather (i32.lt_u (local.get $k) (i32.const 10))))
            (call $avifInterval (call $avifBound (local.get $sum) (i32.const 1)) (i32.const 0)))))))))
  (func $avifPartition (param $x i32) (param $y i32) (param $size i32)
    (local $half i32) (local $ctx i32) (local $p i32) (local $k i32) (local $zero v128)
    (local $flat i32)
    (if (i32.or (i32.ge_u (local.get $x) (global.get $avifW)) (i32.ge_u (local.get $y) (global.get $avifH)))
      (then (if (i32.ne (local.get $size) (i32.const 4)) (then (return)))))
    (if (i32.eq (local.get $size) (i32.const 4)) (then
      (call $avifSkipFlag (local.get $x) (local.get $y) (local.get $size) (i32.const 0))
      (if (global.get $avifLossy)
        (then (call $avifConvert (local.get $x) (local.get $y)))
        (else
          (local.set $k (select (i32.const 3) (i32.const 1) (global.get $avifMono)))
          (loop $load
            (call $avif.avifSource4.v128.store (local.get $p)
              (call $avifRow (local.get $x) (i32.add (local.get $y) (i32.shr_u (local.get $p) (i32.const 4)))
                (local.get $k) (local.get $zero)))
            (br_if $load (i32.lt_u (local.tee $p (i32.add (local.get $p) (i32.const 16))) (i32.const 64))))))
      (call $avifPredict (local.get $x) (local.get $y))
      (if (global.get $avifMono)
        (then (call $avifPlane (local.get $x) (local.get $y) (i32.const 1) (i32.const 0)))
        (else
          (if (global.get $avifGray) (then
            (call $avifPlane (local.get $x) (local.get $y) (i32.const 1) (i32.const 0))
            (return)))
          (if (global.get $avifSampling) (then
            (local.set $p (i32.add (i32.shl (i32.and (local.get $x) (i32.const 4)) (i32.const 1))
              (i32.shl (i32.and (local.get $y) (i32.const 4)) (i32.const 3))))
            (if (i32.eq (global.get $avifSampling) (i32.const 2)) (then
              (local.set $p (i32.and (local.get $p) (i32.const 8)))))
            (call $avifPool (global.get $avifCr4) (local.get $p))
            (call $avifPool (global.get $avifCb4) (i32.or (local.get $p) (i32.const 64)))
            (if (i32.ne (local.get $p) (select (i32.const 40) (i32.const 8) (i32.eq (global.get $avifSampling) (i32.const 1)))) (then
              (call $avifPlane (local.get $x) (local.get $y) (i32.const 1) (i32.const 0))
              (return)))
            (memory.copy (global.get $avifCr4) (global.get $avifPoolCr) (i32.const 64))
            (memory.copy (global.get $avifCb4) (global.get $avifPoolCb) (i32.const 64))))
          (call $avifSym (call $avifIndex (global.get $avifUvModes) (i32.const 30) (global.get $avifMode))
            (i32.const 14) (select (i32.const 0) (global.get $avifMode) (global.get $avifLossy)))
          (call $avifPlane (local.get $x) (local.get $y) (i32.const 1) (i32.const 0))
          (if (global.get $avifSampling) (then
            (local.set $x (i32.shr_u (i32.sub (local.get $x) (i32.const 4)) (i32.const 1)))
            (if (i32.eq (global.get $avifSampling) (i32.const 1)) (then
              (local.set $y (i32.shr_u (i32.sub (local.get $y) (i32.const 4)) (i32.const 1)))))))
          (call $avifPlane (local.get $x) (local.get $y) (i32.const 2) (i32.const 1))
          (call $avifPlane (local.get $x) (local.get $y) (i32.const 0) (i32.const 1))))
      (return)))
    (local.set $half (i32.shr_u (local.get $size) (i32.const 1)))
    (local.set $ctx (i32.add (i32.lt_u (i32.and (i32.const 127) (call $avif.avifColumnSizes.i32.load8_u (i32.shr_u (local.get $x) (i32.const 2)))) (local.get $size))
      (i32.shl (i32.lt_u (i32.and (i32.const 127) (call $avif.avifRowSizes.i32.load8_u (i32.shr_u (local.get $y) (i32.const 2)))) (local.get $size)) (i32.const 1))))
    ;; Only complete blocks up to 32x32 have a flat or square representation.
    (block $subdivide
      (br_if $subdivide (i32.eqz (global.get $avifLossy)))
      (br_if $subdivide (i32.eq (global.get $avifSampling) (i32.const 2)))
      (br_if $subdivide (i32.gt_u (local.get $size) (i32.const 32)))
      (br_if $subdivide (i32.gt_u (i32.add (local.get $x) (local.get $size)) (global.get $avifW)))
      (br_if $subdivide (i32.gt_u (i32.add (local.get $y) (local.get $size)) (global.get $avifH)))
      (local.set $flat (call $avifFlat (local.get $x) (local.get $y) (local.get $size)))
      (if (i32.eqz (local.get $flat)) (then
        (br_if $subdivide (i32.eqz (call $avifTrySquare (local.get $x) (local.get $y) (local.get $size))))))
      (call $avifPartitionToken (local.get $x) (local.get $y) (local.get $size) (local.get $half) (local.get $ctx) (i32.const 0))
      (if (local.get $flat)
        (then (call $avifSkipBlock (local.get $x) (local.get $y) (local.get $size)))
        (else (call $avifWriteSquare (local.get $x) (local.get $y) (local.get $size))))
      (return))
    (call $avifPartitionToken (local.get $x) (local.get $y) (local.get $size) (local.get $half) (local.get $ctx) (i32.const 3))
    (call $avifPartition (local.get $x) (local.get $y) (local.get $half))
    (call $avifPartition (i32.add (local.get $x) (local.get $half)) (local.get $y) (local.get $half))
    (call $avifPartition (local.get $x) (i32.add (local.get $y) (local.get $half)) (local.get $half))
    (call $avifPartition (i32.add (local.get $x) (local.get $half)) (i32.add (local.get $y) (local.get $half)) (local.get $half)))

  (func $avifSwap32 (param $x i32) (result i32)
    (i32.or
      (i32.and (i32.rotl (local.get $x) (i32.const 8)) (i32.const 0x00ff00ff))
      (i32.and (i32.rotr (local.get $x) (i32.const 8)) (i32.const 0xff00ff00))))
  (func $avifBe (param $p i32) (param $x i32)
    (call $avifSpan (local.get $p) (i32.const 4))
    (i32.store align=1 (local.get $p) (call $avifSwap32 (local.get $x))))
  (global $avifTileStart (mut i32) (i32.const 0))
  (func $avifTile (param $y i32) (param $stop i32) (param $base i32) (local $x i32)
    (global.set $avifTileStart (local.get $y))
    (global.set $avifCarryU (i32.const 0))
    (global.set $avifCarryV (i32.const 0))
    (global.set $avifMode (i32.const 0))
    (memory.fill (global.get $avifColumnSizes) (i32.const 64) (i32.const 1024))
    (memory.fill (global.get $avifRowSizes) (i32.const 64) (i32.const 1024))
    (memory.init $avifSkipCdfs (global.get $avifSkipModeCdfs) (i32.const 0) (i32.const 12))
    (memory.init $avifDirections (global.get $avifDirectionCdfs) (i32.const 0) (i32.const 700))
    (memory.init $avifChromaModes (global.get $avifUvModes) (i32.const 0) (i32.const 150))
    (memory.init $avifTables (global.get $avifAllCdfs) (i32.const 0) (global.get $avifTableSize))
    (global.set $avifLossy (i32.and (i32.eqz (global.get $avifMono)) (i32.ne (global.get $avifQ) (i32.const 0))))
    (if (global.get $avifLossy) (then
      (call $avifSetup)
      (if (global.get $avifDelta)
        (then (global.set $avifPrevQ (local.get $base)))
        (else (call $avifSetQuant (local.get $base))))))
    (memory.fill (global.get $avifAboveContext) (i32.const 0) (i32.const 4096))
    (global.set $avifLow (i64.const 0))
    (global.set $avifBits (i32.const 0))
    (global.set $avifRange (i32.const 32768))
    (loop $rows
      (memory.fill (global.get $avifSideContext) (i32.const 0) (i32.const 64))
      (local.set $x (i32.const 0))
      (loop $cols
        (global.set $avifSignal (global.get $avifDelta))
        (if (global.get $avifSignal) (then
          (call $avifSetQuant (call $avifLocalQuant (local.get $x) (local.get $y) (local.get $base)))))
        (call $avifPartition (local.get $x) (local.get $y) (i32.const 64))
        (local.set $x (i32.add (local.get $x) (i32.const 64)))
        (br_if $cols (i32.lt_u (local.get $x) (global.get $avifW))))
      (local.set $y (i32.add (local.get $y) (i32.const 64)))
      (br_if $rows (i32.lt_u (local.get $y) (local.get $stop))))
    (call $avifFinish)
    (global.set $avifQ (local.get $base)))
  (func $avifItem (param $iloc i32) (param $monoFlag i32) (param $base i32)
    (local $start i32) (local $p i32) (local $n i32)
    (local $strength i32) (local $level i32) (local $extra i32) (local $shift i32)
    (local $target i32) (local $sequenceBytes i32) (local $item i32) (local $frame i32)
    (global.set $avifDelta (i32.const 0))
    (global.set $avifLocalLF (i32.const 0))
    (global.set $avifMono (local.get $monoFlag))
    (global.set $avifLossy (i32.and (i32.eqz (local.get $monoFlag)) (i32.ne (local.get $base) (i32.const 0))))
    ;; Reduced still header, level 5.0, 12-bit dimensions, full range.
    ;; Keep the container position independent of the temporary header view.
    (local.set $item (global.get $avifOut))
    (local.set $start (global.get $avifOut))
    (if (i32.gt_u (i32.add (local.get $start) (i32.const 32)) (i32.shl (memory.size) (i32.const 16)))
      (then (call $mmReserve (local.get $start) (i32.const 32))))
    (call $avifBe (local.get $start) (select (i32.const 0x0a071b2e) (i32.const 0x0a0a3b2e) (global.get $avifMono)))
    (call $avifBe (i32.add (local.get $start) (i32.const 4))
      (i32.or (i32.const 0xc0000000)
        (i32.or (i32.shl (i32.sub (global.get $avifW) (i32.const 1)) (i32.const 18))
          (i32.shl (i32.sub (global.get $avifH) (i32.const 1)) (i32.const 6)))))
    (call $avifBe (i32.add (local.get $start) (i32.const 8)) (select (i32.const 0x54000000) (i32.const 0x40434008) (global.get $avifMono)))
    (local.set $sequenceBytes (select (i32.const 9) (i32.const 12) (global.get $avifMono)))
    (if (i32.eqz (local.get $monoFlag)) (then
      (if (i32.eq (global.get $avifSampling) (i32.const 2)) (then
        (call $avifHeader.i32.store8.2 (local.get $start) (i32.const 0x5b))))
      (if (i32.eq (global.get $avifSampling) (i32.const 1)) (then
        (call $avifBe (local.get $start) (i32.const 0x0a0b1b2e))
        (call $avifHeader.i32.store8.12 (local.get $start) (i32.const 128))
        (local.set $sequenceBytes (i32.const 13))))
      (if (global.get $avifGray) (then
        (call $avifHeader.i32.store8.2 (local.get $start) (i32.const 27))
        (call $avifBe (i32.add (local.get $start) (i32.const 8)) (i32.const 0x6021a0d4))))))
    ;; The frame position survives tile coding for the length backpatch.
    (local.set $frame (i32.add (local.get $item) (local.get $sequenceBytes)))
    (local.set $p (i32.add (local.get $start) (local.get $sequenceBytes)))
    ;; Frame OBU, reserve four LEB128 bytes for its payload length.
    (call $avifHeader.i32.store8.0 (local.get $p) (i32.const 0x32))
    (call $avifHeader.i32.store.5 (local.get $p) (i32.const 0x10))
    ;; Publish the payload cursor once the header is complete.
    (if (global.get $avifLossy) (then
      ;; Primaries 1, sRGB transfer 13, matrix 6, full range.
      (call $avifBe (i32.add (local.get $start) (i32.const 8)) (select (select (i32.const 0x2021a0d2) (i32.const 0x2021a0d0) (i32.eq (global.get $avifSampling) (i32.const 2)))
        (select (i32.const 0x6021a0d4) (i32.const 0x404341a4) (global.get $avifGray)) (global.get $avifSampling)))
      ;; uniform_tile_spacing_flag, zero tile increments, then 8-bit qindex.
      (local.set $extra (i32.add (i32.gt_u (global.get $avifW) (i32.const 64))
        (i32.gt_u (global.get $avifH) (i32.const 64))))
      (call $avifBe (i32.add (local.get $p) (i32.const 5))
        (i32.or (i32.const 0x10000000) (i32.shl (local.get $base)
          (i32.sub (i32.const 20) (local.get $extra)))))
      ;; Set filter strengths on all coded planes. Sharpness, deltas,
      ;; transform selection and the reduced transform set remain zero.
      (call $avifHeader.i32.store.9 (local.get $p) (i32.const 0))
      ;; Keep CDEF tied to the frame index, independently of deblocking.
      (local.set $level (i32.shr_u (local.get $base) (i32.const 3)))
      (local.set $strength (i32.shr_u (i32.add (i32.const 1) (local.get $level)) (i32.const 3)))
      ;; Deblock in proportion to the actual AC step. The index alone
      ;; over-smooths texture at fine steps. Cap the coarse end at Q/8.
      ;; Reuse the AC slot that avifSetQuant fills before coding the tile.
      (memory.init $avifSteps (i32.add (global.get $avifQuantSteps) (i32.const 2))
        (i32.add (i32.const 512) (i32.shl (local.get $base) (i32.const 1))) (i32.const 2))
      (local.set $target (call $avifMin (local.get $level)
        (i32.div_u (i32.add (i32.load16_u offset=2 (global.get $avifQuantSteps)) (i32.const 14)) (i32.const 28))))
      ;; Relax by at most one level per 1/32 of samples with weak contrast.
      ;; Keep stronger seam filtering on flat fills and hard edges.
      (local.set $level (i32.sub (local.get $level) (call $avifMin
        (i32.sub (local.get $level) (local.get $target))
        (i32.shr_u (global.get $avifMeanActivity) (i32.const 1)))))
      ;; Preserve local contrast by sharing the work
      ;; between the deblock and directional stages.
      (if (i32.gt_u (local.get $level) (i32.const 6)) (then
        (local.set $level (i32.shr_u (i32.mul (local.get $level) (i32.const 3)) (i32.const 2)))
        (if (i32.lt_u (local.get $level) (i32.const 6)) (then (local.set $level (i32.const 6))))))
      ;; Signal delta_q_present for multi-superblock lossy images.
      ;; Reserve three bits for delta_q_res and delta_lf_present.
      (global.set $avifDelta (i32.ne (local.get $extra) (i32.const 0)))
      (local.set $extra (i32.add (local.get $extra)
        (i32.mul (global.get $avifDelta) (i32.const 3))))
      (if (local.get $level) (then
        (local.set $shift (i32.sub (select (i32.const 20) (i32.const 18) (global.get $avifGray)) (local.get $extra)))
        (call $avifBe (i32.add (local.get $p) (i32.const 7))
          (i32.or (i32.shl (i32.mul (local.get $level) (i32.const 65)) (local.get $shift))
            (select (i32.const 0)
              (i32.shl (i32.mul (local.get $level) (i32.const 65)) (i32.sub (local.get $shift) (i32.const 12)))
              (global.get $avifGray))))))
      ;; Count bits through reduced_tx_set before byte alignment.
      (local.set $n (i32.add (local.get $extra) (select (i32.const 34) (i32.const 36) (global.get $avifGray))))
      (if (i32.and (i32.ne (local.get $level) (i32.const 0)) (i32.eqz (global.get $avifGray))) (then
        (local.set $n (i32.add (local.get $n) (i32.const 12)))))
      (if (global.get $avifDelta) (then
        (call $avifHeader.i32.store8.7 (local.get $p) (i32.or (call $avifHeader.i32.load8_u.7 (local.get $p))
          (i32.shl (i32.const 1) (i32.sub (select (i32.const 11) (i32.const 9) (global.get $avifGray)) (local.get $extra)))))))
      ;; One CDEF strength for the frame, no per-superblock index bits.
      (if (local.get $strength) (then
        (call $avifHeader.i32.store8.7 (local.get $start) (i32.or (call $avifHeader.i32.load8_u.7 (local.get $start)) (i32.const 2)))
        (local.set $strength (i32.or (i32.shl (local.get $strength) (i32.const 2)) (i32.const 1)))
        (if (global.get $avifGray)
          (then
            (call $avifBe (i32.add (local.get $p) (i32.const 9))
              (i32.shl (local.get $strength) (i32.sub (i32.const 22) (local.get $extra))))
            (local.set $n (i32.add (local.get $n) (i32.const 10))))
          (else
            (call $avifBe (i32.add (local.get $p) (i32.const 10))
              (i32.or (i32.shl (call $avifHeader.i32.load8_u.10 (local.get $p)) (i32.const 24))
                (i32.shl (i32.mul (local.get $strength) (i32.const 65))
                  (i32.sub (i32.const 10) (local.get $extra)))))
            (local.set $n (i32.add (local.get $n) (i32.const 16)))))))
      ;; Preserve block means and color at coarse steps.
      ;; Color frames share one finer index for Y DC and both UV steps.
      (global.set $avifLowBandLift (select (i32.const 0)
        (call $avifMin (call $avifMin (i32.const 63) (i32.add (i32.const 10) (global.get $avifTintLift))) (i32.shr_u
          (i32.sub (local.get $base) (call $avifMin (local.get $base) (i32.const 66))) (i32.const 1)))
        (global.get $avifGray)))
      (if (global.get $avifLowBandLift) (then
        ;; Expand the three zero flags for Y DC, UV DC and UV AC into
        ;; signed literals. Move the suffix in reverse order by 21 bits.
        (local.set $shift (i32.shr_u (i32.sub (local.get $n) (i32.const 1)) (i32.const 3)))
        (call $avifHeader.i32.store8.6 (i32.add (local.get $p) (local.get $shift)) (i32.const 0))
        (loop $move
          (local.set $target (i32.add (local.get $p) (local.get $shift)))
          (call $avifHeader.i32.store8.8 (local.get $target) (i32.or
            (i32.shl (call $avifHeader.i32.load8_u.5 (local.get $target)) (i32.const 3))
            (i32.shr_u (call $avifHeader.i32.load8_u.6 (local.get $target)) (i32.const 5))))
          (br_if $move (i32.gt_u (local.tee $shift (i32.sub (local.get $shift) (i32.const 1))) (i32.const 1))))
        (local.set $extra (i32.sub (local.get $extra) (i32.mul (global.get $avifDelta) (i32.const 3))))
        (local.set $target (i32.shl (i32.mul (i32.const 0x010101)
          (i32.sub (i32.const 256) (global.get $avifLowBandLift))) (i32.sub (i32.const 4) (local.get $extra))))
        (call $avifBe (i32.add (local.get $p) (i32.const 6))
          (i32.or (local.get $target) (i32.or
            (i32.shl (call $avifHeader.i32.load8_u.6 (local.get $p)) (i32.const 24))
            (i32.shr_u (call $avifHeader.i32.load8_u.7 (local.get $p)) (i32.const 5)))))
        (local.set $n (i32.add (local.get $n) (i32.const 21)))))
      ;; Enable local deblocking at coarse quantization. At finer steps
      ;; the minimum local correction would erase low-contrast detail.
      (global.set $avifLocalLF (i32.and (global.get $avifDelta) (i32.gt_u (local.get $base) (i32.const 96))))
      (if (global.get $avifLocalLF) (then
        (call $avifInsertLF (i32.add (local.get $p) (i32.const 5))
          (i32.add (select (i32.const 16) (i32.const 18) (global.get $avifGray))
            (i32.add (local.get $extra) (select (i32.const 24) (i32.const 0) (global.get $avifLowBandLift))))
          (local.get $n))
        (local.set $extra (i32.add (local.get $extra) (i32.const 3)))
        (local.set $n (i32.add (local.get $n) (i32.const 3)))))
      (local.set $n (i32.add (i32.const 5) (i32.shr_u (i32.add (local.get $n) (i32.const 7)) (i32.const 3))))
      (global.set $avifOut (i32.add (local.get $frame) (local.get $n))))
      (else
        (global.set $avifOut (i32.add (local.get $frame) (select (i32.const 7) (i32.const 8)
          (i32.and (i32.or (global.get $avifMono) (global.get $avifGray)) (i32.and (i32.le_u (global.get $avifW) (i32.const 64))
            (i32.le_u (global.get $avifH) (i32.const 64)))))))))
    (global.set $avifLoss (v128.const i32x4 0 0 0 0))
    (local.set $level (i32.sub (local.get $level) (i32.shr_u (local.get $level) (i32.const 2))))
    (global.set $avifStrengths (i32x4.min_u (i32x4.splat (i32.const 63))
      (i32x4.add (i32x4.splat (local.get $level))
        (i32x4.shr_u (i32x4.mul (v128.const i32x4 0 1 2 3) (i32x4.splat (local.get $level))) (i32.const 3)))))
    (call $avifTile (i32.const 0) (global.get $avifH) (local.get $base))
    (if (local.get $level) (then
      (call $avifBestFilter (i32.add (local.get $p) (i32.const 7))
        (i32.add (select (i32.const 0) (i32.const 2) (global.get $avifGray))
          (i32.add (local.get $extra) (select (i32.add (i32.const 21) (i32.mul (global.get $avifDelta) (i32.const 3)))
            (i32.const 0) (global.get $avifLowBandLift)))))))
    (local.set $n (i32.sub (global.get $avifOut) (i32.add (local.get $frame) (i32.const 5))))
    (i32.store8 offset=1 (local.get $p) (i32.or (local.get $n) (i32.const 128)))
    (i32.store8 offset=2 (local.get $p) (i32.or (i32.shr_u (local.get $n) (i32.const 7)) (i32.const 128)))
    (i32.store8 offset=3 (local.get $p) (i32.or (i32.shr_u (local.get $n) (i32.const 14)) (i32.const 128)))
    (i32.store8 offset=4 (local.get $p) (i32.shr_u (local.get $n) (i32.const 21)))
    (call $avifBe (local.get $iloc) (i32.sub (local.get $item) (global.get $avifDest)))
    (call $avifBe (i32.add (local.get $iloc) (i32.const 4)) (i32.sub (global.get $avifOut) (local.get $item))))

  ;; Estimate how often small local contrasts risk disappearing under
  ;; quantization. Sample up to 64x64 neighborhoods using green as a luma
  ;; proxy. Flat fills and strong edges need no extra precision.
  ;; On a nearly uniform tint the same rounding error repeats across
  ;; many blocks. Use a finer low band there, tapering it as color varies.
  (global $avifTintLift (mut i32) (i32.const 0))
  (global $avifMeanActivity (mut i32) (i32.const 0))
  (func $avifTexture (param $w i32) (param $h i32) (result i32)
    (call $avifActivity (global.get $input) (local.get $w) (local.get $h)
      (call $jfDiv (local.get $w) (i32.const 64)) (call $jfDiv (local.get $h) (i32.const 64)))
    (global.set $avifTintLift)
    (global.set $avifMeanActivity)
    (call $avifMin (i32.const 7) (i32.shr_u (global.get $avifMeanActivity) (i32.const 1))))
  (func $avifActivity (param $src i32) (param $w i32) (param $h i32) (param $dx i32) (param $dy i32) (result i32 i32)
    (local $x i32) (local $y i32) (local $row i32) (local $next i32) (local $bytes i32)
    (local $colors i32) (local $delta i32) (local $hard i32)
    (local $p i32) (local $a i32) (local $contrast i32) (local $hits i32) (local $count i32)
    (global.set $avifNextLF (i32.const 0))
    (if (i32.lt_u (call $avifMin (local.get $w) (local.get $h)) (i32.const 2))
      (then (return (i32.const 0) (i32.const 63))))
    (local.set $bytes (i32.shl (local.get $w) (i32.const 2)))
    (loop $rows
      (local.set $row (call $addr (local.get $src) (i32.mul (local.get $y) (global.get $avifW))))
      (local.set $next (call $addr (local.get $row) (global.get $avifW)))
      (call $avifSpan (local.get $row) (local.get $bytes))
      (call $avifSpan (local.get $next) (local.get $bytes))
      (local.set $x (i32.const 0))
      (loop $cols
        (if (i32.gt_u (i32.add (local.get $x) (i32.const 8)) (local.get $bytes)) (then unreachable))
        (local.set $p (i32.add (local.get $row) (local.get $x)))
        (local.set $a (i32.load8_u offset=1 (local.get $p)))
        (local.set $delta (i32.sub (local.get $a) (i32.load8_u offset=5 (local.get $p))))
        (local.set $colors (i32.add (local.get $colors) (call $avifMin (i32.const 12) (i32.add
          (call $avifAbs (i32.sub (i32.sub (i32.load8_u (local.get $p)) (i32.load8_u offset=4 (local.get $p))) (local.get $delta)))
          (call $avifAbs (i32.sub (i32.sub (i32.load8_u offset=2 (local.get $p)) (i32.load8_u offset=6 (local.get $p))) (local.get $delta)))))))
        (local.set $contrast (i32.add
          (call $avifAbs (local.get $delta))
          (call $avifAbs (i32.sub (local.get $a)
            (i32.load8_u offset=1 (i32.add (local.get $next) (local.get $x)))))))
        (local.set $hard (i32.add (local.get $hard) (i32.gt_u (local.get $contrast) (i32.const 10))))
        (local.set $hits (i32.add (local.get $hits)
          (i32.le_u (i32.sub (local.get $contrast) (i32.const 3)) (i32.const 9))))
        (local.set $count (i32.add (local.get $count) (i32.const 1)))
        (br_if $cols (i32.lt_u (local.tee $x (i32.add (local.get $x) (i32.shl (local.get $dx) (i32.const 2))))
          (i32.sub (local.get $bytes) (i32.const 4)))))
      (br_if $rows (i32.lt_u (local.tee $y (i32.add (local.get $y) (local.get $dy)))
        (i32.sub (local.get $h) (i32.const 1)))))
    ;; Strong edges mask quantization seams. Increase deblocking by 8 or
    ;; 16 only where fewer than 1/8 or 1/24 of gradients are strong.
    (global.set $avifNextLF (i32.add (i32.lt_u (i32.mul (local.get $hard) (i32.const 8)) (local.get $count))
      (i32.lt_u (i32.mul (local.get $hard) (i32.const 24)) (local.get $count))))
    (i32.div_u (i32.shl (local.get $hits) (i32.const 6)) (local.get $count))
    (i32.sub (i32.const 63)
      (call $avifMin (i32.const 51) (i32.div_u (i32.mul (local.get $colors) (i32.const 40)) (local.get $count)))))
  (func $avifLocalQuant (param $x i32) (param $y i32) (param $base i32) (result i32)
    (local $score i32) (local $change i32) (local $limit i32)
    (call $avifActivity
      (call $addr (global.get $input) (i32.add (local.get $x) (i32.mul (local.get $y) (global.get $avifW))))
      (call $avifMin (i32.const 64) (i32.sub (global.get $avifW) (local.get $x)))
      (call $avifMin (i32.const 64) (i32.sub (global.get $avifH) (local.get $y))) (i32.const 8) (i32.const 8))
    (local.set $change) (local.set $score)
    ;; Compare the local density of weak contrasts against the frame.
    ;; In masked regions coarse steps are less visible than on gradual
    ;; transitions. Taper toward lossless and bound the signed AV1 delta.
    ;; Reserve two indices for the delta syntax and finer local steps.
    ;; Refine chromatic regions relative to the frame, without moving
    ;; the overall quantizer for a uniformly colored photograph.
    (local.set $change (i32.add (i32.shr_s (i32.sub (local.get $change) (global.get $avifTintLift)) (i32.const 3))
      (i32.add (i32.const 2) (i32.shr_s (i32.sub (global.get $avifMeanActivity) (local.get $score)) (i32.const 1)))))
    ;; The symmetric allowance is min(12, base/9, (240-base)/4).
    ;; Round the lower endpoint up and the upper endpoint down.
    (if (result i32) (i32.lt_s (local.get $change) (i32.const 0))
      (then
        (local.set $limit (i32.div_u (i32.add (i32.mul (local.get $base) (i32.const 8))
          (i32.const 8)) (i32.const 9)))
        (local.set $change (i32.sub (local.get $base) (call $avifMin
          (i32.sub (i32.const 0) (local.get $change)) (call $avifMin (i32.const 12)
            (i32.shr_u (i32.sub (i32.const 240) (local.get $base)) (i32.const 2))))))
        (select (local.get $change) (local.get $limit) (i32.gt_s (local.get $change) (local.get $limit))))
      (else
        (local.set $limit (i32.shr_u (i32.add (i32.mul (local.get $base) (i32.const 3))
          (i32.const 240)) (i32.const 2)))
        (call $avifMin (local.get $limit) (i32.add (local.get $base)
          (call $avifMin (local.get $change) (call $avifMin (i32.const 12)
            (i32.div_u (local.get $base) (i32.const 9)))))))))

  ;; The quality curve is 8*p*(250-p)/500. At the fine end the
  ;; subsampling discount uses its own rounding. Split off p so
  ;; the retained part of that discount rounds up exactly.
  (func $avifFrameQuant (param $quality i32) (param $sampling i32) (result i32)
    (local $p i32) (local $x i32) (local $q i32)
    (local.set $p (i32.sub (i32.const 100) (local.get $quality)))
    (if (i32.le_u (local.get $p) (i32.const 25)) (then
      (local.set $q (i32.div_u (i32.mul (local.get $p)
        (i32.sub (i32.const 1500) (i32.mul (local.get $p) (i32.const 8)))) (i32.const 500)))
      (if (local.get $sampling) (then
        (local.set $x (call $avifMin (local.get $p)
          (i32.mul (i32.const 2) (i32.sub (i32.const 90) (local.get $quality)))))
        (local.set $p (i32.add (i32.sub (local.get $p) (local.get $x))
          (i32.div_u (i32.add (i32.mul (i32.sub (i32.const 225) (local.get $quality))
            (local.get $x)) (i32.const 224)) (i32.const 225))))))
      (return (i32.add (local.get $q) (local.get $p)))))
    ;; Complete the square at the coarse end. The adjusted distance
    ;; from the peak stays between 25 and 109.
    (local.set $x (i32.add (i32.sub (i32.const 125) (local.get $p))
      (call $avifMin (i32.const 10) (call $avifMin
        (i32.div_u (i32.add (local.get $quality) (i32.const 25)) (i32.const 6))
        (i32.shr_u (i32.sub (local.get $p) (i32.const 25)) (i32.const 1))))))
    (local.set $q (i32.div_u (i32.sub (i32.const 125000)
      (i32.mul (i32.mul (local.get $x) (local.get $x)) (i32.const 8))) (i32.const 500)))
    (if (local.get $sampling) (then
      (local.set $q (i32.sub (local.get $q)
        (i32.div_u (i32.mul (local.get $quality) (local.get $p)) (i32.const 225))))))
    (local.get $q))

  ;; Keep the texture allowance within one eighth of the distance to
  ;; either endpoint. Round the lower endpoint up in quantizer units.
  (func $avifTextureQuant (param $q i32) (param $texture i32) (result i32)
    (local $p i32) (local $floor i32)
    (local.set $p (call $avifMin (local.get $q) (i32.sub (i32.const 240) (local.get $q))))
    (local.set $floor (i32.shr_u (i32.add (i32.add
      (i32.mul (i32.const 7) (local.get $q)) (i32.sub (local.get $q) (local.get $p)))
      (i32.add (i32.const 7) (call $avifMin (i32.const 2)
        (i32.shr_u (i32.add (local.get $p) (i32.const 16)) (i32.const 5))))) (i32.const 3)))
    (local.set $q (i32.sub (local.get $q) (local.get $texture)))
    (select (local.get $q) (local.get $floor) (i32.gt_s (local.get $q) (local.get $floor))))

  (global $avifDest (mut i32) (i32.const 0))
  (func $avifEncode (export "encodeAvif") (param $width i32) (param $height i32) (param $quality i32) (result i32)
    (call $avifWrite (local.get $width) (local.get $height) (local.get $quality) (i32.const 0)))
  (func (export "avifCell") (param $w i32) (param $h i32) (param $q i32) (param $alpha i32) (result i32)
    (call $avifWrite (local.get $w) (local.get $h) (local.get $q)
      (select (i32.const 4) (i32.const 3) (local.get $alpha))))
  (func $avifWrite (param $width i32) (param $height i32) (param $quality i32) (param $channels i32) (result i32)
    (local $alpha i32) (local $p i32) (local $ispe i32) (local $data i32) (local $base i32)
    (if (i32.or (i32.ge_u (i32.sub (local.get $width) (i32.const 1)) (i32.const 4096))
                (i32.ge_u (i32.sub (local.get $height) (i32.const 1)) (i32.const 4096)))
      (then (return (i32.const -413))))
    (if (i32.eqz (call $fileSizeOk (local.get $width) (local.get $height))) (then (return (i32.const -413))))
    (if (i32.gt_u (local.get $quality) (i32.const 100)) (then (return (i32.const -400))))
    (global.set $avifW (local.get $width))
    (global.set $avifH (local.get $height))
    (global.set $avifDest (i32.add (i32.const 32768) (i32.mul (i32.mul (global.get $avifW) (global.get $avifH)) (i32.const 4))))
    (global.set $avifWork (global.get $avifDest))
    (if (i32.lt_u (local.get $quality) (i32.const 100)) (then
      (global.set $avifDest (i32.add (global.get $avifDest) (i32.const 8192)))))
    (call $mmReserve (global.get $avifDest) (global.get $avifAlphaPayload))
    ;; Restore scan order and clear coefficient padding left by other codecs.
    (memory.fill (global.get $avifPadding) (i32.const 0) (i32.const 128))
    (memory.init $avifScanOrder (global.get $avifScan4) (i32.const 0) (i32.const 16))
    ;; Grid cells must agree on channel count and chroma sampling.
    (local.set $p (if (result i32) (local.get $channels) (then (local.get $channels))
      (else (call $pngChannels (global.get $input)
        (i32.sub (global.get $avifWork) (global.get $input))))))
    (global.set $avifGray (i32.le_u (local.get $p) (i32.const 2)))
    (local.set $alpha (i32.eqz (i32.and (local.get $p) (i32.const 1))))
    (global.set $avifSampling (if (result i32) (i32.and (i32.eqz (local.get $channels)) (i32.eq (local.get $p) (i32.const 3)))
      (then (call $colorSampling (local.get $width) (local.get $height) (local.get $quality) (i32.const 5100) (i32.const 250)))
      (else (i32.and (i32.eq (local.get $channels) (i32.const 3)) (i32.le_u (local.get $quality) (i32.const 75))))))
    (local.set $base (call $avifTextureQuant
      (call $avifFrameQuant (local.get $quality) (global.get $avifSampling))
      (call $avifTexture (local.get $width) (local.get $height))))
    (global.set $avifQ (local.get $base))
    (local.set $p (global.get $avifDest))
    (if (local.get $alpha)
      (then (memory.init $avifHeader1 (local.get $p) (i32.const 0) (global.get $avifAlphaPayload)))
      (else (memory.init $avifHeader0 (local.get $p) (i32.const 0) (global.get $avifColorPayload))))
    (local.set $ispe (i32.add (local.get $p) (select (global.get $avifAlphaProperties) (global.get $avifColorProperties) (local.get $alpha))))
    (if (local.get $base) (then (i32.store8 offset=53 (local.get $ispe) (i32.const 6))))
    (call $avifBe (local.get $ispe) (global.get $avifW))
    (call $avifBe (i32.add (local.get $ispe) (i32.const 4)) (global.get $avifH))
    (local.set $data (i32.add (local.get $p) (select (global.get $avifAlphaPayload) (global.get $avifColorPayload) (local.get $alpha))))
    (if (global.get $avifSampling) (then
      (i32.store16 offset=33 (local.get $ispe) (select (i32.const 0x084c) (i32.const 0x0c0c)
        (i32.eq (global.get $avifSampling) (i32.const 2))))))
    (if (global.get $avifGray) (then
      ;; Shorten pixi by two channels and adjust meta, iprp and ipco.
      (i32.store8 offset=11 (local.get $ispe) (i32.const 14))
      (i32.store8 offset=20 (local.get $ispe) (i32.const 1))
      (i32.store16 offset=33 (local.get $ispe) (i32.const 0x1c0c))
      (i32.store8 offset=53 (local.get $ispe) (i32.const 6))
      (call $avifBe (i32.add (local.get $p) (i32.const 28))
        (select (i32.const 378) (i32.const 228) (local.get $alpha)))
      (call $avifBe (i32.sub (local.get $ispe) (i32.const 28))
        (select (i32.const 193) (i32.const 104) (local.get $alpha)))
      (call $avifBe (i32.sub (local.get $ispe) (i32.const 20))
        (select (i32.const 155) (i32.const 73) (local.get $alpha)))
      (local.set $data (i32.sub (local.get $data) (i32.const 2)))
      (memory.copy (i32.add (local.get $ispe) (i32.const 22)) (i32.add (local.get $ispe) (i32.const 24))
        (i32.sub (i32.sub (local.get $data) (local.get $ispe)) (i32.const 22)))))
    (global.set $avifOut (local.get $data))
    (call $avifItem (i32.add (local.get $p) (i32.const 109)) (i32.const 0) (local.get $base))
    (if (local.get $alpha) (then (call $avifItem (i32.add (local.get $p) (i32.const 123)) (i32.const 1) (local.get $base))))
    (local.set $data (i32.sub (local.get $data) (i32.const 8)))
    (call $avifBe (local.get $data) (i32.sub (global.get $avifOut) (local.get $data)))
    (local.set $data (i32.sub (global.get $avifOut) (global.get $avifDest)))
    (if (i32.ne (global.get $avifDest) (global.get $avifWork)) (then
      (call $avifSpan (global.get $avifDest) (local.get $data))
      (call $avifSpan (global.get $avifWork) (local.get $data))
      (memory.copy (global.get $avifWork) (global.get $avifDest) (local.get $data))
      (global.set $avifDest (global.get $avifWork))))
    (local.get $data))
