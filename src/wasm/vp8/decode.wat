  ;; RFC 6386 section 11.5. Contexts are indexed by the top and left modes.
  (data $intraModes
    "\e7\78\30\59\73\71\78\98\70\98\b3\40\7e\aa\76\2e\46\5f\af\45\8f\50\55\52\48\9b\67\38\3a\0a\ab\da\bd\11\0d\98"
    "\90\47\0a\26\ab\d5\90\22\1a\72\1a\11\a3\2c\c3\15\0a\ad\79\18\50\c3\1a\3e\2c\40\55\aa\2e\37\13\88\a0\21\ce\47"
    "\3f\14\08\72\72\d0\0c\09\e2\51\28\0b\60\b6\54\1d\10\24\86\b7\59\89\62\65\6a\a5\94\48\bb\64\82\9d\6f\20\4b\50"
    "\42\66\a7\63\4a\3e\28\ea\80\29\35\09\b2\f1\8d\1a\08\6b\68\4f\0c\1b\d9\ff\57\11\07\4a\2b\1a\92\49\a6\31\17\9d"
    "\41\26\69\a0\33\34\1f\73\80\57\44\47\2c\72\33\0f\ba\17\2f\29\0e\6e\b6\b7\15\11\c2\42\2d\19\66\c5\bd\17\12\16"
    "\58\58\93\96\2a\2e\2d\c4\cd\2b\61\b7\75\55\26\23\b3\3d\27\35\c8\57\1a\15\2b\e8\ab\38\22\33\68\72\66\1d\5d\4d"
    "\6b\36\20\1a\33\01\51\2b\1f\27\1c\55\ab\3a\a5\5a\62\40\22\16\74\ce\17\22\2b\a6\49\44\19\6a\16\40\ab\24\e1\72"
    "\22\13\15\66\84\bc\10\4c\7c\3e\12\4e\5f\55\39\32\30\33\c1\65\23\9f\d7\6f\59\2e\6f\3c\94\1f\ac\db\e4\15\12\6f"
    "\70\71\4d\55\b3\ff\26\78\72\28\2a\01\c4\f5\d1\0a\19\6d\64\50\08\2b\9a\01\33\1a\47\58\2b\1d\8c\a6\d5\25\2b\9a"
    "\3d\3f\1e\9b\43\2d\44\01\d1\8e\4e\4e\10\ff\80\22\c5\ab\29\28\05\66\d3\b7\04\01\dd\33\32\11\a8\d1\c0\17\19\52"
    "\7d\62\2a\58\68\55\75\af\52\5f\54\35\59\80\64\71\65\2d\4b\4f\7b\2f\33\80\51\ab\01\39\11\05\47\66\39\35\29\31"
    "\73\15\02\0a\66\ff\a6\17\06\26\21\0d\79\39\49\1a\01\55\29\0a\43\8a\4d\6e\5a\2f\72\65\1d\10\0a\55\80\65\c4\1a"
    "\39\12\0a\66\66\d5\22\14\2b\75\14\0f\24\a3\80\44\01\1a\8a\1f\24\ab\1b\a6\26\2c\e5\43\57\3a\a9\52\73\1a\3b\b3"
    "\3f\3b\5a\b4\3b\a6\5d\49\9a\28\28\15\74\8f\d1\22\27\af\39\2e\16\18\80\01\36\11\25\2f\0f\10\b7\22\df\31\2d\b7"
    "\2e\11\21\b7\06\62\0f\20\b7\41\20\49\73\1c\80\17\80\cd\28\03\09\73\33\c0\12\06\df\57\25\09\73\3b\4d\40\15\2f"
    "\68\37\2c\da\09\36\35\82\e2\40\5a\46\cd\28\29\17\1a\39\36\39\70\b8\05\29\26\a6\d5\1e\22\1a\85\98\74\0a\20\86"
    "\4b\20\0c\33\c0\ff\a0\2b\33\27\13\35\dd\1a\72\20\49\ff\1f\09\41\ea\02\0f\01\76\49\58\1f\23\43\66\55\37\ba\55"
    "\38\15\17\6f\3b\cd\2d\25\c0\37\26\46\7c\49\66\01\22\62\66\3d\47\25\22\35\1f\f3\c0\45\3c\47\26\49\77\1c\de\25"
    "\44\2d\80\22\01\2f\0b\f5\ab\3e\11\13\46\92\55\37\3e\46\4b\0f\09\09\40\ff\b8\77\10\25\2b\25\9a\64\a3\55\a0\01"
    "\3f\09\5c\88\1c\40\20\c9\55\56\06\1c\05\40\ff\19\f8\01\38\08\11\84\89\ff\37\74\80\3a\0f\14\52\87\39\1a\79\28"
    "\a4\32\1f\89\9a\85\19\23\da\33\67\2c\83\83\7b\1f\06\9e\56\28\40\87\94\e0\2d\b7\80\16\1a\11\83\f0\9a\0e\01\d1"
    "\53\0c\0d\36\c0\ff\44\2f\1c\2d\10\15\5b\40\de\07\01\c5\38\15\27\9b\3c\8a\17\66\d5\55\1a\55\55\80\80\20\92\ab"
    "\12\0b\07\3f\90\ab\04\04\f6\23\1b\0a\92\ae\ab\0c\1a\80\be\50\23\63\b4\50\7e\36\2d\55\7e\2f\57\b0\33\29\14\20"
    "\65\4b\80\8b\76\92\74\80\55\38\29\0f\b0\ec\55\25\09\3e\92\24\13\1e\ab\ff\61\1b\14\47\1e\11\77\76\ff\11\12\8a"
    "\65\26\3c\8a\37\46\2b\1a\8e\8a\2d\3d\3e\db\01\51\bc\40\20\29\14\75\97\8e\14\15\a3\70\13\0c\3d\c3\80\30\04\18")

  (func $initVP8
    (memory.init $defaults (global.get $vpDefaultProb) (i32.const 0) (i32.const 1056))
    (memory.init $updates (global.get $vpUpdateProb) (i32.const 0) (i32.const 1056))
    (memory.init $dcSteps (global.get $vpDCStep) (i32.const 0) (i32.const 128))
    (memory.init $acSteps (global.get $vpACStep) (i32.const 0) (i32.const 256))
    (memory.init $scan (global.get $vpScanOrder) (i32.const 0) (i32.const 16))
    (memory.init $bands (global.get $vpBandOrder) (i32.const 0) (i32.const 16))
    (memory.init $extras (global.get $vpExtraProb) (i32.const 0) (i32.const 26)))

  (func $initVP8Decoder (export "initVP8Decoder")
    (call $initVP8)
    (memory.init $intraModes (global.get $vpIntraProb) (i32.const 0) (i32.const 900)))

  ;; Decode one dequantized block in place, sharing the encoder butterflies.
  (func $inverseVP8 (param $walshBlock i32)
    (if (local.get $walshBlock)
      (then
        (call $walsh (global.get $vpCoeffs4))
        (call $walsh (global.get $vpCoeffs4))
        (call $matrixShift (global.get $vpCoeffs4) (i32.const 3) (i32.const 3)))
      (else
        (call $idct (global.get $vpCoeffs4))
        (call $idct (global.get $vpCoeffs4))
        (call $matrixShift (global.get $vpCoeffs4) (i32.const 4) (i32.const 3)))))
