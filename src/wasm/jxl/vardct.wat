  ;; Fixed VarDCT models overlay the tile storage used by other encoders.

  ;; Single-pass VarDCT, 4:4:4 YCbCr. One LF group covers 8x8 AC groups.
  ;; The profiling scratch space and packed AC blocks share a workspace.
  ;; The inverse ANS slots follow, then a two-ended section buffer.
  (global $varSlotsBase (mut i32) (i32.const 0))
  (global $varEnd (mut i32) (i32.const 0))
  (global $varLFCols (mut i32) (i32.const 0))
  (global $varLFCount (mut i32) (i32.const 0))
  (global $varSections (mut i32) (i32.const 0))
  (global $varMaskedHF (mut i32) (i32.const 0))
  (global $varHF (mut i32) (i32.const 0))
  (global $varLF (mut i32) (i32.const 0))

  (global $varWide (mut i32) (i32.const 0))

  (func $varSigned (param $ctx i32) (param $v i32)
    (call $varSymbol (local.get $ctx) (i32.xor (i32.shl (local.get $v) (i32.const 1)) (i32.shr_s (local.get $v) (i32.const 31)))))

  (func $varZeros (param $n i32)
    (loop $batch
      (if (i32.ge_u (local.get $n) (i32.const 32)) (then
        (call $put (i32.const 0) (i32.const 32))
        (local.set $n (i32.sub (local.get $n) (i32.const 32)))
        (br $batch))))
    (call $put (i32.const 0) (local.get $n)))

  (func $varLog (param $n i32) (result i32)
    (i32.sub (i32.const 32) (i32.clz (i32.sub (local.get $n) (i32.const 1)))))

  (func $varLFGlobal
    (local $i i32)
    (global.set $varWide (call $varNeedsWideDC))
    ;; Quantize the mean independently for luminance and chroma.
    (call $put (i32.const 0) (i32.const 1))
    (call $put (i32.load16_u (global.get $varChromaDC)) (i32.const 16))
    (call $put (i32.load16_u (global.get $varLumaDC)) (i32.const 16))
    (call $put (i32.load16_u (global.get $varChromaDC)) (i32.const 16))
    (call $put (i32.const 16382) (i32.const 14))
    (call $put (i32.sub (i32.shl (global.get $varLF) (i32.const 2)) (i32.const 2)) (i32.const 10))
    ;; One block context for all channels and transforms, no thresholds.
    (call $varZeros (i32.const 17))
    (call $put (i32.const 1) (i32.const 3))
    (call $varZeros (i32.const 31))
    (call $put (i32.const 0x80800) (i32.const 20))
    ;; Prepacked DC decision tree and ANS distributions (LSB first).
    (call $put (i32.const 0xb219c0a5) (i32.const 32))
    (call $put (i32.const 0xabe81b21) (i32.const 32))
    (call $put (i32.const 0xb396ce2a) (i32.const 32))
    (call $put (i32.const 0xdb386d0b) (i32.const 32))
    (call $put (i32.const 0xf2bb386c) (i32.const 32))
    (call $put (i32.const 0xf0e1b170) (i32.const 32))
    (call $put (i32.const 0x386c1b42) (i32.const 32))
    (call $put (i32.const 0xbc386cdc) (i32.const 32))
    (call $put (i32.const 0x670d8cf2) (i32.const 32))
    (call $put (i32.const 0x9c360d8b) (i32.const 32))
    (call $put (i32.const 0xedb386c5) (i32.const 32))
    (call $put (i32.const 0x8b870d90) (i32.const 32))
    (call $put (i32.const 0xc61c360d) (i32.const 32))
    (call $put (i32.const 0x6cdc386) (i32.const 32))
    (call $put (i32.const 0xc1b06c1b) (i32.const 32))
    (call $put (i32.const 0x18aaaaab) (i32.const 32))
    (call $put (i32.const 0x111986) (i32.const 26))
    ;; Six DC HybridUint configs. With 12 symbols, split exponent 2
    ;; represents 0..1023 and exponent 1 reaches 2047. No MSB/LSB bits.
    (loop $config
      (call $put (select (i32.const 1) (i32.const 2) (global.get $varWide))
        (select (i32.const 5) (i32.const 7) (global.get $varWide)))
      (br_if $config (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (i32.const 6))))
    (call $put (i32.const 0xd8097dc) (i32.const 28))
    (call $put (i32.const 0x99cbcd0e) (i32.const 32))
    (call $put (i32.const 0x67370ea1) (i32.const 32))
    (call $put (i32.const 0x172be880) (i32.const 32))
    (call $put (i32.const 0x76c0bee) (i32.const 32))
    (call $put (i32.const 0x40ccdd60) (i32.const 32))
    (call $put (i32.const 0x7c2ae2eb) (i32.const 32))
    (call $put (i32.const 0xc1dcc027) (i32.const 32))
    (call $put (i32.const 0x2354a97d) (i32.const 32))
    (call $put (i32.const 0x94639700) (i32.const 32))
    (call $put (i32.const 0xb139c9e1) (i32.const 32))
    (call $put (i32.const 0x1b4eea77) (i32.const 32))
    (call $put (i32.const 0xa92025f7) (i32.const 32))
    (call $put (i32.const 0xb99999ca) (i32.const 32))
    (call $put (i32.const 0x5c8560ac) (i32.const 32))
    (call $put (i32.const 0x4bee00) (i32.const 32))
    (call $put (i32.const 0x33337a30) (i32.const 32))
    (call $put (i32.const 0x604fa9d3) (i32.const 32))
    (call $put (i32.const 0xc00a9d46) (i32.const 32))
    (call $put (i32.const 0xed817d) (i32.const 32))
    (call $put (i32.const 0xc5199bac) (i32.const 32))
    (call $put (i32.const 0xde1b6762) (i32.const 32))
    (call $put (i32.const 0x10022c) (i32.const 25))
  )

  ;; DCT4 uses the radial prior, flattened progressively at high quality.
  (func $varDelta (result i32)
    (select (i32.const 0) (select (i32.const 0xbaf7) (i32.const 0xc100)
      (f64.ge (global.get $flowQuality) (f64.const 93)))
      (f64.ge (global.get $flowQuality) (f64.const 97))))

  (func $varMatrix (param $y i32) (param $c i32)
    ;; With a flat matrix give chroma the full luma precision.
    (if (i32.eqz (call $varDelta)) (then (local.set $c (local.get $y))))
    (call $put (i32.const 14) (i32.const 7))
    (call $put (local.get $c) (i32.const 16))
    (call $put (call $varDelta) (i32.const 16))
    (call $put (local.get $y) (i32.const 16))
    (call $put (call $varDelta) (i32.const 16))
    (call $put (local.get $c) (i32.const 16))
    (call $put (call $varDelta) (i32.const 16)))

  ;; 3.5 ^ (-hypot(u, v) / sqrt(98)), indexed by coefficient position.
  (data $varWeights
    "\00\00\80\3f\d9\91\61\3f\b2\c1\46\3f\7a\21\2f\3f\33\50\1a\3f\67\f8\07\3f\92\9d\ef\3e\01\22\d3\3e"
    "\d9\91\61\3f\e4\0c\56\3f\24\e8\40\3f\2b\92\2b\3f\8a\ed\17\3f\f2\46\06\3f\77\1e\ed\3e\15\3e\d1\3e"
    "\b2\c1\46\3f\24\e8\40\3f\8e\f9\32\3f\2a\36\22\3f\08\5d\11\3f\75\80\01\3f\32\f9\e5\3e\a2\c7\cb\3e"
    "\7a\21\2f\3f\2b\92\2b\3f\2a\36\22\3f\a0\a5\15\3f\67\f8\07\3f\f9\cb\f4\3e\2d\13\db\3e\15\4e\c3\3e"
    "\33\50\1a\3f\8a\ed\17\3f\08\5d\11\3f\67\f8\07\3f\fa\3f\fa\3e\bc\b2\e3\3e\31\91\cd\3e\6d\93\b8\3e"
    "\67\f8\07\3f\f2\46\06\3f\75\80\01\3f\f9\cb\f4\3e\bc\b2\e3\3e\15\3e\d1\3e\9d\8e\be\3e\ee\61\ac\3e"
    "\92\9d\ef\3e\77\1e\ed\3e\32\f9\e5\3e\2d\13\db\3e\31\91\cd\3e\9d\8e\be\3e\6f\f4\ae\3e\36\6e\9f\3e"
    "\01\22\d3\3e\15\3e\d1\3e\a2\c7\cb\3e\15\4e\c3\3e\6d\93\b8\3e\ee\61\ac\3e\36\6e\9f\3e\25\49\92\3e")

  (func $varHFGlobal
    (local $row i32)
    (call $put (i32.const 0) (i32.const 1))
    (call $put (i32.const 86) (i32.const 7))
    (call $varBands (global.get $varChromaBands))
    (call $varBands (global.get $varLumaBands))
    (call $varBands (global.get $varChromaBands))
    (call $put (i32.const 0) (i32.const 6))
    (call $varMatrix (i32.const 14976) (global.get $varWeightsTable))
    (call $varZeros (i32.const 39))
    (call $put (i32.const 0) (call $varLog (global.get $jxlCount)))
    (loop $model
      (call $put (call $jxl.varHeaderBits.i32.load (local.get $row)) (i32.const 32))
      (br_if $model (i32.lt_u (local.tee $row (i32.add (local.get $row) (i32.const 4))) (i32.const 192))))
    (call $put (call $jxl.varHeaderBits.i32.load (i32.const 192)) (i32.const 14))
    (local.set $row (i32.const 0))
    (loop $histograms
      (call $varHistogram (local.get $row))
      (br_if $histograms (i32.lt_u (local.tee $row (i32.add (local.get $row) (i32.const 1))) (i32.const 8)))))

  ;; Estimate D + lambda R from all 64 luma samples. Project the block
  ;; to four rows of 2x2 sums. Both candidates use this same projection.
  (func $varPairs (param $p i32) (result v128)
    (i8x16.shuffle 0 1 2 3 4 5 6 7 16 17 18 19 20 21 22 23
      (f32x4.demote_f64x2_zero (f64x2.add (v128.load (local.get $p)) (v128.load offset=64 (local.get $p))))
      (f32x4.demote_f64x2_zero (f64x2.add (v128.load offset=16 (local.get $p)) (v128.load offset=80 (local.get $p))))))

  (func $varRow (param $p i32) (result v128)
    (local $a v128) (local $b v128)
    (local.set $a (call $varPairs (local.get $p)))
    (local.set $b (call $varPairs (i32.add (local.get $p) (i32.const 32))))
    (f32x4.add
      (i8x16.shuffle 0 1 2 3 8 9 10 11 16 17 18 19 24 25 26 27 (local.get $a) (local.get $b))
      (i8x16.shuffle 4 5 6 7 12 13 14 15 20 21 22 23 28 29 30 31 (local.get $a) (local.get $b))))

  (func $varTranspose (param $a v128) (param $b v128) (param $c v128) (param $d v128)
    (result v128 v128 v128 v128)
    (local $x v128) (local $y v128) (local $z v128) (local $w v128)
    (local.set $x (i8x16.shuffle 0 1 2 3 16 17 18 19 4 5 6 7 20 21 22 23 (local.get $a) (local.get $b)))
    (local.set $y (i8x16.shuffle 8 9 10 11 24 25 26 27 12 13 14 15 28 29 30 31 (local.get $a) (local.get $b)))
    (local.set $z (i8x16.shuffle 0 1 2 3 16 17 18 19 4 5 6 7 20 21 22 23 (local.get $c) (local.get $d)))
    (local.set $w (i8x16.shuffle 8 9 10 11 24 25 26 27 12 13 14 15 28 29 30 31 (local.get $c) (local.get $d)))
    (i8x16.shuffle 0 1 2 3 4 5 6 7 16 17 18 19 20 21 22 23 (local.get $x) (local.get $z))
    (i8x16.shuffle 8 9 10 11 12 13 14 15 24 25 26 27 28 29 30 31 (local.get $x) (local.get $z))
    (i8x16.shuffle 0 1 2 3 4 5 6 7 16 17 18 19 20 21 22 23 (local.get $y) (local.get $w))
    (i8x16.shuffle 8 9 10 11 12 13 14 15 24 25 26 27 28 29 30 31 (local.get $y) (local.get $w)))

  (func $varFullAxis (param $a v128) (param $b v128) (param $c v128) (param $d v128)
    (result v128 v128 v128 v128)
    (local $u v128) (local $v v128)
    (local.set $u (f32x4.sub (local.get $a) (local.get $d)))
    (local.set $v (f32x4.sub (local.get $b) (local.get $c)))
    (local.set $a (f32x4.add (local.get $a) (local.get $d)))
    (local.set $b (f32x4.add (local.get $b) (local.get $c)))
    (f32x4.add (local.get $a) (local.get $b))
    (f32x4.add (f32x4.mul (local.get $u) (f32x4.splat (f32.const 1.306563)))
      (f32x4.mul (local.get $v) (f32x4.splat (f32.const 0.541196))))
    (f32x4.sub (local.get $a) (local.get $b))
    (f32x4.sub (f32x4.mul (local.get $u) (f32x4.splat (f32.const 0.541196)))
      (f32x4.mul (local.get $v) (f32x4.splat (f32.const 1.306563)))))

  (func $varSplitAxis (param $a v128) (param $b v128) (param $c v128) (param $d v128)
    (result v128 v128 v128 v128)
    (f32x4.add (local.get $a) (local.get $b))
    (f32x4.add (local.get $c) (local.get $d))
    (f32x4.sub (local.get $a) (local.get $b))
    (f32x4.sub (local.get $c) (local.get $d)))

  ;; Fold normalization into the quantizers once per frame. Four 2x2
  ;; sums per axis give a divisor of 8 for a full DCT and 4 for a
  ;; quadrant. Its four means undergo the additional DC transform.
  (func $varCostTable (param $dst i32) (param $q i32) (param $split i32)
    (local $i i32) (local $scale f64)
    (loop $row
      (local.set $scale (select
        (select (f64.const 0.0625) (f64.const 0.25) (i32.eqz (i32.and (local.get $i) (i32.const 18))))
        (f64.const 0.125) (local.get $split)))
      (f32.store (i32.add (local.get $dst) (i32.shl (local.get $i) (i32.const 2)))
        (f32.demote_f64 (f64.mul (local.get $scale)
          (f64.load (i32.add (local.get $q) (i32.shl (local.get $i) (i32.const 3)))))))
      (local.set $i (i32.add (local.get $i) (i32.const 1)))
      (if (i32.eqz (i32.and (local.get $i) (i32.const 3))) (then (local.set $i (i32.add (local.get $i) (i32.const 4)))))
      (br_if $row (i32.lt_u (local.get $i) (i32.const 32))))
    (f32.store (local.get $dst) (f32.const 0)))

  ;; Work in quantizer units. The exponent of 1 + |level| estimates
  ;; magnitude bits, plus a nonzero token and sign. Charge the squared
  ;; rounding residual even for coefficients that disappear.
  (func $varCost (param $v v128) (param $q i32) (result v128)
    (local $level v128) (local $err v128) (local $bits v128)
    (local.set $v (f32x4.mul (f32x4.abs (local.get $v)) (v128.load (local.get $q))))
    (local.set $level (f32x4.nearest (local.get $v)))
    (local.set $err (f32x4.sub (local.get $v) (local.get $level)))
    (local.set $bits (i32x4.sub
      (i32x4.shr_u (f32x4.add (local.get $level) (f32x4.splat (f32.const 1))) (i32.const 23))
      (i32x4.splat (i32.const 125))))
    (local.set $bits (v128.and (local.get $bits) (i32x4.ne (local.get $level) (v128.const i32x4 0 0 0 0))))
    (f32x4.add (f32x4.mul (local.get $err) (local.get $err))
      (f32x4.mul (f32x4.convert_i32x4_s (local.get $bits)) (f32x4.splat (f32.const 0.125)))))

  (func $varScore (param $a v128) (param $b v128) (param $c v128) (param $d v128) (param $q i32) (result v128)
    (f32x4.add
      (f32x4.add (call $varCost (local.get $a) (local.get $q))
        (call $varCost (local.get $b) (i32.add (local.get $q) (i32.const 32))))
      (f32x4.add (call $varCost (local.get $c) (i32.add (local.get $q) (i32.const 64)))
        (call $varCost (local.get $d) (i32.add (local.get $q) (i32.const 96))))))

  (func $varSelect (param $hf i32) (result i32)
    (local $a v128) (local $b v128) (local $c v128) (local $d v128)
    (local $u v128) (local $v v128) (local $full v128) (local $split v128)
    (local $q i32) (local $delta v128)
    (local.set $q (select (global.get $varNormalCosts) (global.get $varMaskedCosts) (i32.eq (local.get $hf) (global.get $varHF))))
    (local.set $a (call $varRow (global.get $varYBlock)))
    (local.set $b (call $varRow (i32.add (global.get $varYBlock) (i32.const 128))))
    (local.set $c (call $varRow (i32.add (global.get $varYBlock) (i32.const 256))))
    (local.set $d (call $varRow (i32.add (global.get $varYBlock) (i32.const 384))))
    (call $varFullAxis (local.get $a) (local.get $b) (local.get $c) (local.get $d))
    call $varTranspose
    call $varFullAxis
    (local.get $q)
    call $varScore
    local.set $full
    (call $varSplitAxis (local.get $a) (local.get $b) (local.get $c) (local.get $d))
    call $varTranspose
    call $varSplitAxis
    local.set $d local.set $c local.set $b local.set $a
    ;; Combine the four DCs, leaving the AC lanes in quadrant order.
    (local.set $u (f32x4.add (local.get $a) (local.get $b)))
    (local.set $v (f32x4.sub (local.get $a) (local.get $b)))
    (local.set $a (i8x16.shuffle 0 1 2 3 4 5 6 7 24 25 26 27 28 29 30 31
      (f32x4.sub (local.get $u) (i8x16.shuffle 4 5 6 7 0 1 2 3 8 9 10 11 12 13 14 15 (local.get $u) (local.get $u))) (local.get $a)))
    (local.set $b (i8x16.shuffle 0 1 2 3 4 5 6 7 24 25 26 27 28 29 30 31
      (f32x4.add (i8x16.shuffle 4 5 6 7 0 1 2 3 8 9 10 11 12 13 14 15 (local.get $v) (local.get $v))
        (f32x4.mul (local.get $v) (v128.const f32x4 1 -1 1 1))) (local.get $b)))
    (local.set $split (call $varScore (local.get $a) (local.get $b) (local.get $c) (local.get $d)
      (i32.add (local.get $q) (i32.const 128))))
    (local.set $delta (f32x4.sub (local.get $full) (local.get $split)))
    (local.set $delta (f32x4.add (local.get $delta)
      (i8x16.shuffle 8 9 10 11 12 13 14 15 0 1 2 3 4 5 6 7 (local.get $delta) (local.get $delta))))
    ;; Include the cost of signaling a change of transform.
    (select (i32.const 3) (i32.const 0)
      (f32.gt (f32.add (f32x4.extract_lane 0 (local.get $delta)) (f32x4.extract_lane 1 (local.get $delta)))
        (f32.const 3.5))))

  (func $varAbsDiff (param $a i32) (param $b i32) (result i32)
    (select (i32.sub (local.get $a) (local.get $b)) (i32.sub (local.get $b) (local.get $a)) (i32.gt_s (local.get $a) (local.get $b))))

  ;; Give shadows finer AC steps. The sum is already computed for DC,
  ;; so both cached and single-group encodes use the same 8x8 decision.
  (func $varMultiplier (param $sumY f64) (result i32)
    (select (global.get $varMaskedHF) (global.get $varHF)
      (f64.gt (local.get $sumY) (f64.const 8192))))

  ;; A block record is three signed DC words, a selector and a multiplier.
  ;; All groups, including single-group frames, write it during the AC pass.
  ;; Layout is raster order within each LF group, without edge padding.
  (global $varCache (mut i32) (i32.const 0))
  (func $varRecords (param $x i32) (param $y i32) (result i32 i32)
    (local $left i32) (local $top i32) (local $rows i32) (local $cols i32) (local $base i32)
    (local.set $left (i32.and (local.get $x) (i32.const -2048)))
    (local.set $top (i32.and (local.get $y) (i32.const -2048)))
    (local.set $cols (call $ceilShift (global.get $flowW) (i32.const 3)))
    (local.set $rows (call $minU (i32.const 256) (call $ceilShift (i32.sub (global.get $flowH) (local.get $top)) (i32.const 3))))
    ;; Each aligned pixel coordinate already includes the eight bytes
    ;; per record. Count preceding strips, then groups within this strip.
    (local.set $base (i32.add (global.get $varCache)
      (i32.add (i32.mul (local.get $top) (local.get $cols)) (i32.mul (local.get $left) (local.get $rows)))))
    (local.set $cols (call $minU (i32.const 256) (i32.sub (local.get $cols) (i32.shr_u (local.get $left) (i32.const 3)))))
    (i32.add (local.get $base) (i32.add (i32.sub (local.get $x) (local.get $left))
      (i32.mul (i32.sub (local.get $y) (local.get $top)) (local.get $cols))))
    (i32.shl (local.get $cols) (i32.const 3)))

  (func $varLuma (param $r f64) (param $g f64) (param $b f64) (result f64)
    (f64.add (f64.add (f64.mul (local.get $r) (f64.const 0.299)) (f64.mul (local.get $g) (f64.const 0.587)))
      (f64.mul (local.get $b) (f64.const 0.114))))

  ;; The 12-symbol DC model normally carries 10-bit zigzag values.
  ;; Check the actual gradient residuals before committing the LF header.
  (func $varOutsideDC (param $v i32) (param $pred i32) (result i32)
    (i32.ge_u (i32.add (i32.sub (local.get $v) (local.get $pred)) (i32.const 512)) (i32.const 1024)))

  (func $varNeedsWideDC (result i32)
    (local $x i32) (local $y i32) (local $p i32) (local $pitch i32) (local $rows i32)
    ;; Eight times the centered block mean is bounded by 8 * 128.
    ;; The clamped predictor stays between adjacent samples.
    (if (f64.le (f64.nearest (f64.div (f64.const 1024)
        (f64.min (global.get $varDCY) (global.get $varDCC)))) (f64.const 255))
      (then (return (i32.const 0))))
    (loop $strip
      (local.set $rows (call $minU (i32.const 256)
        (call $ceilShift (i32.sub (global.get $flowH) (local.get $y)) (i32.const 3))))
      (local.set $x (i32.const 0))
      (loop $group
        (call $varRecords (local.get $x) (local.get $y))
        (local.set $pitch) (local.set $p)
        (if (call $varDCGroup (local.get $p) (i32.shr_u (local.get $pitch) (i32.const 3))
              (local.get $rows) (i32.const 1))
          (then (return (i32.const 1))))
        (br_if $group (i32.lt_u (local.tee $x (i32.add (local.get $x) (i32.const 2048))) (global.get $flowW))))
      (br_if $strip (i32.lt_u (local.tee $y (i32.add (local.get $y) (i32.const 2048))) (global.get $flowH))))
    (i32.const 0))

  (func $varDCGroup (param $base i32) (param $w i32) (param $h i32) (param $check i32) (result i32)
    (local $n i32) (local $c i32) (local $i i32) (local $stop i32) (local $plane i32) (local $cap i32)
    (local $gx i32) (local $gy i32) (local $diff i32) (local $nw i32) (local $a i32) (local $b i32) (local $v i32)
    (local $pred i32)
    ;; One LF group spans at most 256 x 256 blocks. It is contiguous
    ;; even at the bottom and right edges of the frame.
    (if (i32.gt_u (i32.sub (local.get $w) (i32.const 1)) (i32.const 255)) (then unreachable))
    (if (i32.gt_u (i32.sub (local.get $h) (i32.const 1)) (i32.const 255)) (then unreachable))
    (local.set $cap (i32.shl (memory.size $pool) (i32.const 16)))
    (if (i32.gt_u (local.get $base) (local.get $cap)) (then unreachable))
    (local.set $n (i32.mul (local.get $w) (local.get $h)))
    (if (i32.gt_u (i32.add (local.get $base) (i32.shl (local.get $n) (i32.const 3))) (local.get $cap)) (then unreachable))
    (local.set $c (i32.const 3))
    ;; Read one channel at a time in reverse raster order. The same
    ;; block index addresses both this sample and its northern neighbour.
    (loop $plane
      (local.set $c (i32.sub (local.get $c) (i32.const 1)))
      (local.set $plane (i32.add (local.get $base) (i32.shl (local.get $c) (i32.const 1))))
      (local.set $i (local.get $n))
      (loop $row
        (if (i32.lt_u (local.get $i) (local.get $w)) (then unreachable))
        (if (i32.gt_u (local.get $i) (local.get $n)) (then unreachable))
        (local.set $stop (i32.sub (local.get $i) (local.get $w)))
        (local.set $i (i32.sub (local.get $i) (i32.const 1)))
        (local.set $v (i32.load16_s $pool (i32.add (local.get $plane) (i32.shl (local.get $i) (i32.const 3)))))
        (local.set $b (if (result i32) (i32.ge_u (local.get $i) (local.get $w))
          (then (i32.load16_s $pool (i32.add (local.get $plane) (i32.shl (i32.sub (local.get $i) (local.get $w)) (i32.const 3)))))
          (else (i32.const 0))))
        (if (i32.gt_u (local.get $i) (local.get $stop)) (then
          (loop $dc
            (local.set $i (i32.sub (local.get $i) (i32.const 1)))
            (local.set $a (i32.load16_s $pool (i32.add (local.get $plane) (i32.shl (local.get $i) (i32.const 3)))))
            (local.set $pred (local.get $a))
            (local.set $diff (i32.const 0))
            (if (i32.ge_u (local.get $i) (local.get $w)) (then
              (local.set $nw (i32.load16_s $pool (i32.add (local.get $plane) (i32.shl (i32.sub (local.get $i) (local.get $w)) (i32.const 3)))))
              (local.set $gx (call $varAbsDiff (local.get $a) (local.get $nw)))
              (local.set $gy (call $varAbsDiff (local.get $nw) (local.get $b)))
              (local.set $diff (call $maxU (local.get $gx) (local.get $gy)))
              (local.set $pred (call $jxlPredict (local.get $a) (local.get $b) (local.get $nw)))
              (local.set $b (local.get $nw))))
            (if (local.get $check)
              (then
                (if (call $varOutsideDC (local.get $v) (local.get $pred)) (then (return (i32.const 1)))))
              (else
                (call $varSigned (select
                  (i32.add (i32.add (i32.const 12) (i32.gt_u (local.get $diff) (i32.const 0))) (i32.gt_u (local.get $diff) (i32.const 2)))
                  (select (i32.add (i32.add (i32.const 9) (i32.gt_u (local.get $diff) (i32.const 2))) (i32.gt_u (local.get $diff) (i32.const 12)))
                    (i32.const 8) (i32.gt_u (local.get $diff) (i32.const 2))) (local.get $c))
                  (i32.sub (local.get $v) (local.get $pred)))))
            (local.set $v (local.get $a))
            (br_if $dc (i32.gt_u (local.get $i) (local.get $stop))))))
        ;; The first column predicts from above, or zero at the origin.
        (if (local.get $check)
          (then
            (if (call $varOutsideDC (local.get $v) (local.get $b)) (then (return (i32.const 1)))))
          (else
            (call $varSigned (select (i32.const 12) (i32.const 8) (local.get $c)) (i32.sub (local.get $v) (local.get $b)))))
        (br_if $row (local.get $i)))
      (br_if $plane (local.get $c)))
    (i32.const 0))

  (func $varMetadata (param $base i32) (param $w i32) (param $h i32)
    (local $n i32) (local $i i32) (local $p i32) (local $nw i32)
    (local $a i32) (local $b i32) (local $v i32) (local $m i32)
    (call $put (i32.const 12) (i32.const 6))
    (call $varStart)
    (drop (call $varDCGroup (local.get $base) (local.get $w) (local.get $h) (i32.const 0)))
    (local.set $n (i32.mul (local.get $w) (local.get $h)))
    (call $varFlush)
    (call $put (i32.sub (local.get $n) (i32.const 1)) (call $varLog (local.get $n)))
    (call $put (i32.const 0x362c6122) (i32.const 32))
    (call $put (i32.const 0x12fb8080) (i32.const 32))
    (call $put (i32.const 0xfff17ff8) (i32.const 32))
    (call $put (i32.const 0xd08f77f) (i32.const 31))
    (call $varStart)
    (call $varBlank (local.get $n))
    ;; Carry the last selector between the multiplier and selector scans.
    (local.set $i (i32.sub (local.get $n) (i32.const 1)))
    (local.set $p (i32.load16_u $pool offset=6 (i32.add (local.get $base) (i32.shl (local.get $i) (i32.const 3)))))
    (local.set $v (i32.and (local.get $p) (i32.const 255)))
    (local.set $b (local.get $v))
    (local.set $m (i32.shr_u (local.get $p) (i32.const 8)))
    (if (local.get $i) (then
      (loop $multipliers
        (local.set $i (i32.sub (local.get $i) (i32.const 1)))
        (local.set $p (i32.load16_u $pool offset=6 (i32.add (local.get $base) (i32.shl (local.get $i) (i32.const 3)))))
        (local.set $nw (i32.and (local.get $p) (i32.const 255)))
        (local.set $a (i32.shr_u (local.get $p) (i32.const 8)))
        (call $varSigned (i32.const 9) (i32.sub (local.get $m) (call $jxlPredict (local.get $a) (local.get $b) (local.get $nw))))
        (local.set $m (local.get $a))
        (local.set $b (local.get $nw))
        (br_if $multipliers (local.get $i)))))
    (call $varSigned (i32.const 9) (i32.sub (local.get $m) (local.get $b)))
    (local.set $i (i32.sub (local.get $n) (i32.const 1)))
    (if (local.get $i) (then
      (loop $types
        (local.set $i (i32.sub (local.get $i) (i32.const 1)))
        (local.set $a (i32.load8_u $pool offset=6 (i32.add (local.get $base) (i32.shl (local.get $i) (i32.const 3)))))
        (call $varSigned (i32.const 9) (i32.sub (local.get $v) (local.get $a)))
        (local.set $v (local.get $a))
        (br_if $types (local.get $i)))))
    (call $varSigned (i32.const 9) (local.get $v))
    (call $varBlank (i32.mul (i32.const 2) (i32.mul (call $ceilShift (local.get $w) (i32.const 3)) (call $ceilShift (local.get $h) (i32.const 3)))))
    (call $varFlush))

  (func $varBlank (param $n i32)
    (loop $zero
      (call $varSymbol (i32.const 9) (i32.const 0))
      (br_if $zero (local.tee $n (i32.sub (local.get $n) (i32.const 1))))))

  ;; Fixed HF context map: 64 row selectors, eight 128-byte bands, then
  ;; 64 count selectors. Keep the packed header in sync with this map.
  (data $varContexts
    "\00\00\01\02\02\03\03\03\03\04\04\04\04\05\05\05\05\05\05\05\05\06\06\06\06\06\06\06\06\06\06\06"
    "\06\07\07\07\07\07\07\07\07\07\07\07\07\07\07\07\07\07\07\07\07\07\07\07\07\07\07\07\07\07\07\07"
    "\00\00\00\01\06\06\00\00\01\01\01\01\05\00\00\00\01\01\01\00\05\05\00\00\01\01\01\01\00\00\05\00"
    "\00\00\00\00\01\01\01\01\05\00\05\00\05\00\05\00\00\00\00\00\05\05\05\05\05\02\05\02\05\00\05\00"
    "\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\05\00\05\00\05\00\05\00\00\00\00\00\00\00\00\00"
    "\05\00\05\00\05\00\05\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\01\01\01\01\01\01\01\01"
    "\00\00\00\06\06\06\00\01\01\02\01\02\00\00\01\01\01\01\01\01\05\00\00\01\01\01\01\01\01\01\05\00"
    "\00\01\00\01\01\01\01\01\05\02\05\02\00\00\00\00\00\01\00\01\05\00\05\00\05\02\05\02\00\01\00\01"
    "\00\01\00\01\00\01\00\01\00\01\00\01\00\01\00\01\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00"
    "\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\01\00\01\00\01\00\01\06\01\06\01\06\01\06\01"
    "\00\00\00\06\03\03\01\02\02\06\02\02\01\01\02\02\02\02\02\02\00\01\01\02\02\02\01\02\00\01\05\00"
    "\01\02\01\02\01\02\01\02\05\02\05\02\00\01\00\01\01\01\01\01\05\00\05\00\05\02\05\02\00\01\00\01"
    "\00\01\00\01\00\01\00\01\00\01\00\01\00\01\00\01\00\01\00\01\00\01\00\01\01\01\01\01\01\01\01\01"
    "\00\00\00\00\00\00\00\00\01\01\01\01\01\01\01\01\01\01\01\01\01\01\01\01\06\06\06\06\06\06\06\06"
    "\00\00\03\00\03\07\02\02\06\03\06\06\01\02\02\06\06\06\02\06\00\02\02\06\06\06\02\02\00\02\05\02"
    "\01\02\01\02\02\02\02\02\00\02\00\02\01\02\01\02\02\02\02\02\05\00\05\00\05\02\05\02\01\02\01\02"
    "\01\02\01\02\01\02\01\02\01\02\01\02\01\02\01\02\00\01\00\01\00\01\00\01\02\02\02\02\02\02\02\02"
    "\00\01\00\01\00\01\00\01\02\02\02\02\02\02\02\02\06\06\06\06\06\06\06\06\00\00\00\00\00\00\00\00"
    "\00\00\07\00\07\07\06\03\03\07\03\03\02\06\03\03\03\03\03\03\01\06\06\03\03\03\06\03\02\02\00\02"
    "\02\06\02\06\06\03\06\03\00\02\00\02\02\06\02\06\06\06\06\06\00\02\00\02\00\01\00\01\02\06\02\06"
    "\02\02\02\02\02\02\02\02\01\02\01\02\01\02\01\02\02\02\02\02\02\02\02\02\06\06\06\06\06\06\06\06"
    "\01\01\01\01\01\01\01\01\06\06\06\06\06\06\06\06\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00"
    "\00\00\04\00\04\04\03\07\07\07\03\07\06\03\03\07\07\07\03\07\02\03\03\07\03\07\03\03\02\03\00\02"
    "\06\03\06\03\03\03\03\03\01\02\01\02\06\03\06\03\03\03\03\03\02\02\02\02\01\02\01\02\06\03\06\03"
    "\06\06\06\06\06\06\06\06\02\02\02\02\02\02\02\02\06\06\06\06\06\06\06\06\06\03\06\03\06\03\06\03"
    "\06\01\06\01\06\01\06\01\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00"
    "\00\00\04\00\04\04\07\04\07\04\07\07\03\07\07\07\07\07\07\07\03\03\07\07\07\07\07\07\03\03\02\06"
    "\03\07\03\07\07\07\07\07\02\06\02\06\03\03\03\03\07\07\07\07\02\03\02\03\02\02\02\02\03\03\03\03"
    "\03\03\03\03\03\03\03\03\06\02\06\02\06\02\06\02\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00"
    "\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00"
    "\00\00\04\00\04\04\04\04\04\04\04\04\07\07\04\04\04\04\07\07\07\07\07\07\04\04\07\04\07\07\03\03"
    "\07\07\07\07\04\07\04\07\03\03\03\03\06\07\06\07\00\04\00\04\00\00\00\00\00\00\00\00\00\00\00\00"
    "\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00"
    "\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00"
    "\05\01\06\03\03\03\07\07\07\07\07\07\04\04\04\04\04\04\04\04\04\04\04\04\04\04\04\04\04\04\04\04"
    "\04\04\04\04\04\04\04\04\04\04\04\04\04\04\04\04\04\04\04\04\04\04\00\00\00\00\00\00\00\00\00\00")
  ;; Each row has twelve u32 priors summing to 4096 and four unused slots.
  ;; The first group still adapts the HF histograms at encode time.
  (data $varHist
    "\e6\0b\00\00\ef\01\00\00\f7\01\00\00\10\00\00\00\15\00\00\00\03\00\00\00\02\00\00\00\02\00\00\00\02\00\00\00\02\00\00\00\02\00\00\00\02\00\00\00" "\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00"
    "\5d\08\00\00\10\04\00\00\07\03\00\00\3f\00\00\00\3c\00\00\00\05\00\00\00\02\00\00\00\02\00\00\00\02\00\00\00\02\00\00\00\02\00\00\00\02\00\00\00" "\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00"
    "\b0\06\00\00\9c\03\00\00\b1\03\00\00\b3\00\00\00\1a\01\00\00\25\00\00\00\06\00\00\00\03\00\00\00\02\00\00\00\02\00\00\00\02\00\00\00\02\00\00\00" "\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00"
    "\78\02\00\00\b6\02\00\00\11\03\00\00\11\02\00\00\3b\04\00\00\2e\01\00\00\35\00\00\00\09\00\00\00\03\00\00\00\02\00\00\00\02\00\00\00\02\00\00\00" "\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00"
    "\b7\00\00\00\a4\00\00\00\aa\00\00\00\a3\00\00\00\67\02\00\00\99\03\00\00\48\04\00\00\69\02\00\00\91\00\00\00\12\00\00\00\02\00\00\00\02\00\00\00" "\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00"
    "\29\0e\00\00\44\01\00\00\6c\00\00\00\0c\00\00\00\0b\00\00\00\04\00\00\00\02\00\00\00\02\00\00\00\02\00\00\00\02\00\00\00\02\00\00\00\02\00\00\00" "\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00"
    "\ed\03\00\00\65\04\00\00\73\04\00\00\31\01\00\00\b6\01\00\00\41\00\00\00\09\00\00\00\02\00\00\00\02\00\00\00\02\00\00\00\02\00\00\00\02\00\00\00" "\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00"
    "\84\01\00\00\86\01\00\00\92\01\00\00\6d\01\00\00\cb\04\00\00\a5\03\00\00\3d\01\00\00\3a\00\00\00\09\00\00\00\03\00\00\00\02\00\00\00\02\00\00\00" "\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00"
    "\9f\04\00\00\d4\01\00\00\e1\01\00\00\e6\01\00\00\0c\04\00\00\44\01\00\00\3f\00\00\00\1a\00\00\00\0c\00\00\00\07\00\00\00\06\00\00\00\04\00\00\00" "\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00"
    "\70\0f\00\00\03\00\00\00\03\00\00\00\03\00\00\00\48\00\00\00\34\00\00\00\03\00\00\00\02\00\00\00\02\00\00\00\02\00\00\00\01\00\00\00\01\00\00\00" "\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00"
    "\d0\02\00\00\5d\01\00\00\5c\01\00\00\85\01\00\00\8e\04\00\00\ef\02\00\00\02\01\00\00\4c\00\00\00\17\00\00\00\07\00\00\00\05\00\00\00\04\00\00\00" "\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00"
    "\c6\00\00\00\72\00\00\00\70\00\00\00\93\00\00\00\e7\01\00\00\c4\02\00\00\38\03\00\00\ef\02\00\00\ea\01\00\00\ce\00\00\00\36\00\00\00\05\00\00\00" "\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00"
    "\fa\0d\00\00\57\00\00\00\56\00\00\00\41\00\00\00\ab\00\00\00\48\00\00\00\0f\00\00\00\06\00\00\00\04\00\00\00\04\00\00\00\04\00\00\00\04\00\00\00" "\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00"
    "\62\05\00\00\9d\02\00\00\7d\02\00\00\81\01\00\00\19\03\00\00\ba\00\00\00\1a\00\00\00\06\00\00\00\04\00\00\00\04\00\00\00\04\00\00\00\04\00\00\00" "\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00"
    "\8a\03\00\00\62\01\00\00\67\01\00\00\1b\01\00\00\3f\04\00\00\de\02\00\00\16\01\00\00\41\00\00\00\10\00\00\00\06\00\00\00\04\00\00\00\04\00\00\00" "\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00")
  (data $varHeader
    "\7a\e3\6d\ff\4f\92\24\49\92\24\49\92\04\00\00\b1\81\24\29\80\24\68\81\24\01\0a\20\29\0a\a0\ad\0a"
    "\00\28\80\02\00\12\d8\46\a2\08\48\92\a4\40\92\24\29\90\a4\02\90\a2\42\10\04\00\00\00\71\e0\2d\92"
    "\a5\44\92\24\24\92\22\a4\88\a2\0a\49\8a\0a\41\10\24\01\92\c4\1e\76\c9\b3\23\d9\96\21\d9\96\a0\2a"
    "\92\a0\48\2a\aa\28\8a\10\09\91\ec\e3\f7\f6\4d\de\b6\2d\f6\36\4f\82\64\0f\92\6d\08\91\a5\48\b2\13"
    "\9b\20\f7\7f\f7\f6\7f\d7\f6\7d\d3\20\6f\8b\bc\4d\8a\3c\5b\b2\3d\87\20\cf\f3\df\ff\ff\df\fe\ff\df"
    "\e4\fd\97\b7\5f\93\b6\cd\02\08\92\24\c9\9f\24\ff\ff\27\cf\7f\fb\f9\cd\07\01\00\80\40\20\10\08\04"
    "\02\01\00\00")
  (data $varExponents
    "\0b\04\0f\04\03\04\09\04\07\04\04\03\02\03\05\03\06\03\00\03\21\06\01\07")

  (func $varHFCodes
    (local $i i32) (local $n i32)
    (memory.init $varContexts (global.get $varPredictContext) (i32.const 1088) (i32.const 64))
    (memory.init $varContexts (global.get $varNonzeroContext) (i32.const 0) (i32.const 1088))
    (memory.init $varHist (global.get $varFrequencies) (i32.const 0) (i32.const 960))
    (memory.init $varHeader (global.get $varHeaderBits) (i32.const 0) (i32.const 196))
    (memory.init $varExponents (global.get $varExponentBits) (i32.const 0) (i32.const 24))
    (v128.store (global.get $varTokens) (v128.const i32x4 0 16 32 48))
    (local.set $i (i32.const 4))
    (loop $token
      (local.set $n (i32.sub (i32.const 31) (i32.clz (local.get $i))))
      (call $jxl.varTokens.i32.store (i32.shl (local.get $i) (i32.const 2))
        (i32.add (i32.mul (local.get $n) (i32.const 17)) (i32.const 32)))
      (br_if $token (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (i32.const 1024))))
    (local.set $i (i32.const 8))
    (loop $fixed
      (call $varAlias (local.get $i))
      (br_if $fixed (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (i32.const 15)))))

  ;; Reuse model scratch. Counts occupy 23872..24383, bucket sizes
  ;; 24400..24527 and the two stacks 24528..24591 (32 entries each).
  (func $varSlots (param $at i32) (param $slot i32) (param $n i32)
    (local $cap i32)
    ;; A model contributes a run to the shared 16-bit inverse table.
    (if (i32.gt_u (local.get $at) (i32.const 65536)) (then unreachable))
    (if (i32.gt_u (local.get $n) (i32.sub (i32.const 65536) (local.get $at))) (then unreachable))
    (local.set $cap (i32.shl (memory.size) (i32.const 16)))
    (local.set $at (i32.add (global.get $varSlotsBase) (i32.shl (local.get $at) (i32.const 1))))
    (if (i32.gt_u (local.get $at) (local.get $cap)) (then unreachable))
    (if (i32.gt_u (local.get $n) (i32.shr_u (i32.sub (local.get $cap) (local.get $at)) (i32.const 1))) (then unreachable))
    (if (i32.eqz (local.get $n)) (then return))
    (loop $fill
      (i32.store16 (local.get $at) (local.get $slot))
      (local.set $slot (i32.add (local.get $slot) (i32.const 1)))
      (local.set $at (i32.add (local.get $at) (i32.const 2)))
      (br_if $fill (local.tee $n (i32.sub (local.get $n) (i32.const 1))))))

  ;; Invert the decoder's alias partition. Each bucket owns 128 slots.
  ;; Pop the last donor and last short bucket to preserve decoder order.
  (func $varAlias (param $ctx i32)
    (local $hist i32) (local $base i32) (local $i i32) (local $f i32)
    (local $short i32) (local $long i32) (local $d i32) (local $n i32)
    (local.set $hist (i32.add (global.get $varFrequencies) (i32.shl (local.get $ctx) (i32.const 6))))
    (local.set $base (i32.shl (local.get $ctx) (i32.const 12)))
    (memory.fill (global.get $varBucketTail) (i32.const 0) (i32.const 80))
    (loop $init
      (local.set $f (i32.load16_u (i32.add (local.get $hist) (local.get $i))))
      (i32.store16 offset=2 (i32.add (local.get $hist) (local.get $i)) (local.get $base))
      (local.set $base (i32.add (local.get $base) (local.get $f)))
      (call $jxl.varBuckets.i32.store (local.get $i) (local.get $f))
      (br_if $init (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 4))) (i32.const 48))))
    (local.set $i (i32.const 0))
    (loop $partition
      (local.set $f (call $jxl.varBuckets.i32.load (local.get $i)))
      (if (i32.lt_u (local.get $f) (i32.const 128)) (then
        (call $jxl.varShortStack.i32.store8 (local.get $short) (local.get $i))
        (local.set $short (i32.add (local.get $short) (i32.const 1)))))
      (if (i32.gt_u (local.get $f) (i32.const 128)) (then
        (call $jxl.varLongStack.i32.store8 (local.get $long) (local.get $i))
        (local.set $long (i32.add (local.get $long) (i32.const 1)))))
      (br_if $partition (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 4))) (i32.const 128))))
    (loop $balance
      (local.set $long (i32.sub (local.get $long) (i32.const 1)))
      (local.set $short (i32.sub (local.get $short) (i32.const 1)))
      ;; A transfer consumes one donor and one short bucket.
      (if (i32.ge_u (i32.or (local.get $short) (local.get $long)) (i32.const 32)) (then unreachable))
      (local.set $i (call $jxl.varLongStack.i32.load8_u (local.get $long)))
      (local.set $d (call $jxl.varShortStack.i32.load8_u (local.get $short)))
      (local.set $f (call $jxl.varBuckets.i32.load (local.get $d)))
      (local.set $n (i32.sub (i32.const 128) (local.get $f)))
      (local.set $base (i32.sub (call $jxl.varBuckets.i32.load (local.get $i)) (local.get $n)))
      (call $jxl.varBuckets.i32.store (local.get $i) (local.get $base))
      (call $varSlots (i32.add (i32.load16_u offset=2 (i32.add (local.get $hist) (local.get $i))) (local.get $base))
        (i32.add (i32.shl (local.get $d) (i32.const 5)) (local.get $f)) (local.get $n))
      (if (i32.lt_u (local.get $base) (i32.const 128)) (then
        (call $jxl.varShortStack.i32.store8 (local.get $short) (local.get $i))
        (local.set $short (i32.add (local.get $short) (i32.const 1)))))
      (local.set $long (i32.add (local.get $long) (i32.gt_u (local.get $base) (i32.const 128))))
      (br_if $balance (local.get $long)))
    (local.set $i (i32.const 0))
    (loop $own
      (local.set $f (call $jxl.varBuckets.i32.load (local.get $i)))
      (if (local.get $f) (then
        (call $varSlots (i32.load16_u offset=2 (i32.add (local.get $hist) (local.get $i)))
          (i32.shl (local.get $i) (i32.const 5)) (local.get $f))))
      (br_if $own (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 4))) (i32.const 48)))))

  ;; Sampling shares the coefficient walk but leaves the ANS state unchanged.
  ;; The token builder initializes one descriptor per 10-bit input.
  (func $varToken (param $v i32) (result i32)
    (if (i32.ge_u (local.get $v) (i32.const 1024)) (then unreachable))
    (call $jxl.varTokens.i32.load (i32.shl (local.get $v) (i32.const 2))))

  ;; A token packs a four-bit symbol above a four-bit payload length.
  ;; Append the symbol to the context and address a 32-bit slot. Training
  ;; uses three context bits, encoding uses four including the LF models.
  (func $varModelOffset (param $ctx i32) (param $token i32) (param $mask i32) (result i32)
    (i32.and (i32.or (i32.shl (local.get $ctx) (i32.const 6))
      (i32.shr_u (local.get $token) (i32.const 2))) (local.get $mask)))

  (func $varObserve (param $ctx i32) (param $v i32)
    (param $state i32) (param $len i32) (param $tail i32) (param $ptr i32) (result i32 i32 i32 i32)
    (local $p i32)
    (local.set $p (call $varModelOffset (local.get $ctx) (call $varToken (local.get $v)) (i32.const 508)))
    (call $jxl.varCounts.i32.store (local.get $p) (i32.add (call $jxl.varCounts.i32.load (local.get $p)) (i32.const 1)))
    (local.get $state) (local.get $len) (local.get $tail) (local.get $ptr))

  ;; Mix observations with the prior so symbols missing from the first
  ;; group remain encodable. Give rounding error to the most likely token.
  (func $varNormalize (param $ctx i32)
    (local $i i32) (local $end i32) (local $max i32) (local $largest i32)
    (local $total i32) (local $sum i32) (local $f i32)
    (local.set $i (i32.shl (local.get $ctx) (i32.const 6)))
    (local.set $end (i32.add (local.get $i) (i32.const 48)))
    (loop $count
      (local.set $f (i32.add (call $jxl.varFrequencies.i32.load16_u (local.get $i))
        (i32.shl (call $jxl.varCounts.i32.load (local.get $i)) (i32.const 2))))
      (call $jxl.varCounts.i32.store (local.get $i) (local.get $f))
      (if (i32.gt_u (local.get $f) (local.get $max)) (then
        (local.set $max (local.get $f)) (local.set $largest (local.get $i))))
      (local.set $total (i32.add (local.get $total) (local.get $f)))
      (br_if $count (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 4))) (local.get $end))))
    ;; At most 1024 * 3 * 64 observations, so the numerator fits u32.
    (loop $normalize
      (local.set $i (i32.sub (local.get $i) (i32.const 4)))
      (local.set $f (call $maxU (i32.const 1) (i32.div_u
        (i32.add (i32.shl (call $jxl.varCounts.i32.load (local.get $i)) (i32.const 12))
          (i32.shr_u (local.get $total) (i32.const 1))) (local.get $total))))
      (call $jxl.varFrequencies.i32.store16 (local.get $i) (local.get $f))
      (local.set $sum (i32.add (local.get $sum) (local.get $f)))
      (br_if $normalize (i32.gt_u (local.get $i) (i32.sub (local.get $end) (i32.const 48)))))
    (call $jxl.varFrequencies.i32.store16 (local.get $largest)
      (i32.add (call $jxl.varFrequencies.i32.load16_u (local.get $largest)) (i32.sub (i32.const 4096) (local.get $sum))))
    (call $jxl.varLargest.i32.store16 (i32.shl (local.get $ctx) (i32.const 1)) (local.get $largest))
    (call $varAlias (local.get $ctx)))

  ;; Precision 13 with twelve positive frequencies. Omit the largest
  ;; frequency; the decoder recovers it from the total of 4096.
  (func $varHistogram (param $ctx i32)
    (local $i i32) (local $end i32) (local $largest i32) (local $e i32) (local $f i32)
    (local.set $largest (call $jxl.varLargest.i32.load16_u (i32.shl (local.get $ctx) (i32.const 1))))
    (local.set $i (i32.shl (local.get $ctx) (i32.const 6)))
    (local.set $end (i32.add (local.get $i) (i32.const 48)))
    (call $put (i32.const 6108) (i32.const 15))
    (loop $exponents
      (local.set $e (select (i32.const 11) (i32.sub (i32.const 31) (i32.clz (call $jxl.varFrequencies.i32.load16_u (local.get $i))))
        (i32.eq (local.get $i) (local.get $largest))))
      (if (i32.ge_u (local.get $e) (i32.const 12)) (then unreachable))
      (local.set $e (i32.shl (local.get $e) (i32.const 1)))
      (call $put (call $jxl.varExponentBits.i32.load8_u (local.get $e)) (call $jxl.varExponentBits.i32.load8_u.1 (local.get $e)))
      (br_if $exponents (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 4))) (local.get $end))))
    (local.set $i (i32.sub (local.get $end) (i32.const 48)))
    (loop $mantissas
      (if (i32.ne (local.get $i) (local.get $largest)) (then
        (local.set $f (call $jxl.varFrequencies.i32.load16_u (local.get $i)))
        (local.set $e (i32.sub (i32.const 31) (i32.clz (local.get $f))))
        (call $put (i32.xor (local.get $f) (i32.shl (i32.const 1) (local.get $e))) (local.get $e))))
      (br_if $mantissas (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 4))) (local.get $end)))))

  (global $varState (mut i32) (i32.const 0))
  (global $varPtr (mut i32) (i32.const 0))
  (global $varTail (mut i32) (i32.const 0))
  (global $varLen (mut i32) (i32.const 0))

  ;; Encode one HybridUint in reverse. At most 9 payload bits, one
  ;; 16-bit normalization and 7 pending bits fit in a single store.
  (func $varStep (param $ctx i32) (param $v i32)
    (param $varState i32) (param $varLen i32) (param $varTail i32) (param $varPtr i32) (result i32 i32 i32 i32)
    (call $varEmit (local.get $ctx) (local.get $v) (call $varToken (local.get $v))
      (local.get $varState) (local.get $varLen) (local.get $varTail) (local.get $varPtr)))

  (func $varEmit (param $ctx i32) (param $v i32) (param $t i32)
    (param $varState i32) (param $varLen i32) (param $varTail i32) (param $varPtr i32) (result i32 i32 i32 i32)
    (local $n i32) (local $f i32) (local $x i32) (local $q i32)
    (local $out i32) (local $bits i32) (local $skip i32)
    (local.set $n (i32.and (local.get $t) (i32.const 15)))
    (local.set $t (call $jxl.varFrequencies.i32.load (call $varModelOffset (local.get $ctx) (local.get $t) (i32.const 1020))))
    (local.set $f (i32.and (local.get $t) (i32.const 65535)))
    (local.set $x (local.get $varState))
    (local.set $skip (select (i32.const 16) (i32.const 0)
      (i32.ge_u (local.get $x) (i32.shl (local.get $f) (i32.const 20)))))
    (local.set $out (i32.or
      (i32.shl (i32.or (i32.shl (local.get $varTail) (local.get $n))
        (i32.and (local.get $v) (i32.sub (i32.shl (i32.const 1) (local.get $n)) (i32.const 1)))) (local.get $skip))
      (select (i32.and (local.get $x) (i32.const 65535)) (i32.const 0) (local.get $skip))))
    (local.set $bits (i32.add (local.get $varLen) (i32.add (local.get $n) (local.get $skip))))
    (local.set $varLen (i32.and (local.get $bits) (i32.const 7)))
    ;; High bits fall off the next left-aligned store. Mask once at flush.
    (local.set $varTail (local.get $out))
    (call $jxlSpan (i32.sub (local.get $varPtr) (i32.const 4)) (i32.const 4))
    (i32.store (i32.sub (local.get $varPtr) (i32.const 4))
      (i32.shl (local.get $out) (i32.sub (i32.const 32) (local.get $bits))))
    (local.set $varPtr (i32.sub (local.get $varPtr) (i32.shr_u (local.get $bits) (i32.const 3))))
    (local.set $x (i32.shr_u (local.get $x) (local.get $skip)))
    (local.set $q (i32.div_u (local.get $x) (local.get $f)))
    (local.set $t (i32.add (i32.shr_u (local.get $t) (i32.const 16))
      (i32.sub (local.get $x) (i32.mul (local.get $q) (local.get $f)))))
    (local.set $t (i32.add (global.get $varSlotsBase) (i32.shl (local.get $t) (i32.const 1))))
    (call $jxlSpan (local.get $t) (i32.const 2))
    (local.set $varState (i32.or (i32.shl (local.get $q) (i32.const 12)) (i32.load16_u (local.get $t))))
    (local.get $varState) (local.get $varLen) (local.get $varTail) (local.get $varPtr))

  (func $varSymbol (param $ctx i32) (param $v i32)
    (local $t i32)
    (if (i32.lt_u (global.get $varPtr) (i32.add (global.get $dst) (i32.const 32)))
      (then (global.set $varPtr (call $varExtend (global.get $varPtr)))))
    ;; Selector and multiplier metadata (context 9) has its own code.
    (if (i32.and (i32.ne (local.get $ctx) (i32.const 9)) (global.get $varWide))
      (then
        (if (i32.ge_u (local.get $v) (i32.const 2048)) (then unreachable))
        (local.set $t (if (result i32) (i32.lt_u (local.get $v) (i32.const 2))
          (then (i32.shl (local.get $v) (i32.const 4)))
          (else (i32.add (i32.const 16) (i32.mul (i32.const 17)
            (i32.sub (i32.const 31) (i32.clz (local.get $v))))))))
        ;; Seven pending bits plus ten literal bits and a 16-bit ANS
        ;; renormalization can span 33 bits. Drain the first byte early.
        (if (i32.and (i32.eq (global.get $varLen) (i32.const 7)) (i32.ge_u (local.get $v) (i32.const 1024))) (then
          (global.set $varPtr (i32.sub (global.get $varPtr) (i32.const 1)))
          (call $jxlSpan (global.get $varPtr) (i32.const 1))
          (i32.store8 (global.get $varPtr) (i32.or (i32.shl (global.get $varTail) (i32.const 1))
            (i32.and (i32.shr_u (local.get $v) (i32.const 9)) (i32.const 1))))
          (global.set $varLen (i32.const 0))
          (local.set $t (i32.sub (local.get $t) (i32.const 1))))))
      (else (local.set $t (call $varToken (local.get $v)))))
    (call $varEmit (local.get $ctx) (local.get $v) (local.get $t) (global.get $varState) (global.get $varLen) (global.get $varTail) (global.get $varPtr))
    (global.set $varPtr) (global.set $varTail) (global.set $varLen) (global.set $varState))

  ;; Move only the live suffix. Offsets into the forward header, tables
  ;; and coefficient planes stay valid across memory.grow.
  (func $varExtend (param $p i32) (result i32)
    (local $end i32) (local $cap i32)
    (local.set $end (global.get $varEnd))
    (if (i32.gt_u (local.get $p) (local.get $end)) (then unreachable))
    (if (i32.gt_u (local.get $end) (i32.shl (memory.size) (i32.const 16))) (then unreachable))
    (if (i32.ge_u (local.get $end) (i32.add (global.get $varSlotsBase) (i32.const 786432))) (then unreachable))
    (global.set $varEnd (i32.add (local.get $end) (i32.const 65536)))
    (call $prepare (i32.sub (global.get $varEnd) (global.get $input)))
    (local.set $cap (i32.shl (memory.size) (i32.const 16)))
    (if (i32.gt_u (i32.add (local.get $end) (i32.const 65536)) (local.get $cap)) (then unreachable))
    (memory.copy (i32.add (local.get $p) (i32.const 65536)) (local.get $p)
      (i32.sub (local.get $end) (local.get $p)))
    (i32.add (local.get $p) (i32.const 65536)))

  (func $varStart
    (global.set $varState (i32.const 0x130000))
    (global.set $varPtr (global.get $varEnd))
    (global.set $varLen (i32.const 0))
    (global.set $varTail (i32.const 0)))

  (func $varFlush
    (local $left i32) (local $p i32) (local $end i32) (local $cap i32)
    (call $put (global.get $varState) (i32.const 32))
    (call $put (i32.and (global.get $varTail) (i32.sub (i32.shl (i32.const 1) (global.get $varLen)) (i32.const 1))) (global.get $varLen))
    (local.set $p (global.get $varPtr))
    (local.set $end (global.get $varEnd))
    (local.set $cap (i32.shl (memory.size) (i32.const 16)))
    ;; The final masked word may include up to three padding bytes.
    (if (i32.gt_u (global.get $dst) (local.get $p)) (then unreachable))
    (if (i32.gt_u (local.get $p) (local.get $end)) (then unreachable))
    (if (i32.gt_u (local.get $end) (local.get $cap)) (then unreachable))
    (if (i32.gt_u (i32.add (local.get $end) (i32.const 3)) (local.get $cap)) (then unreachable))
    (local.set $left (i32.sub (local.get $end) (local.get $p)))
    (loop $copy
      (if (i32.ge_u (local.get $left) (i32.const 4)) (then
        (call $put (i32.load (local.get $p)) (i32.const 32))
        (local.set $p (i32.add (local.get $p) (i32.const 4)))
        (local.set $left (i32.sub (local.get $left) (i32.const 4)))
        (br $copy))))
    (if (local.get $left) (then
      (call $jxlSpan (local.get $p) (i32.const 4))
      (local.set $left (i32.shl (local.get $left) (i32.const 3)))
      (call $put (i32.and (i32.load (local.get $p))
        (i32.sub (i32.shl (i32.const 1) (local.get $left)) (i32.const 1))) (local.get $left)))))

  ;; Each half of the four-point basis operates on one half of a row.
  ;; Interleave the output frequencies and fold the four means separately.
  (func $varTables
    (local $i i32) (local $j i32) (local $k i32)
    (call $jpegInit)
    (memory.init $varWeights (global.get $varWeightsTable) (i32.const 0) (i32.const 256))
    (if (i32.ne (call $varDelta) (i32.const 0xc100)) (then
      (loop $weights
        (call $jxl.varWeightsTable.v128.store (local.get $i)
          (select (f32x4.sqrt (call $jxl.varWeightsTable.v128.load (local.get $i)))
            (v128.const f32x4 1 1 1 1) (call $varDelta)))
        (br_if $weights (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 16))) (i32.const 256))))
      (local.set $i (i32.const 0))))
    ;; Even rows of the 8-point basis give the 4-point frequencies.
    (memory.fill (global.get $varBasis) (i32.const 0) (i32.const 512))
    (loop $basis
      (local.set $j (i32.add (i32.and (local.get $i) (i32.const 7)) (i32.add (i32.shl (i32.and (local.get $i) (i32.const 24)) (i32.const 1)) (i32.shl (i32.and (local.get $i) (i32.const 4)) (i32.const 1)))))
      (call $jxl.varBasis.f64.store (i32.shl (local.get $j) (i32.const 3))
        (f64.mul (call $jxl.dctBasis.f64.load (i32.shl (i32.and (local.get $j) (i32.const 51)) (i32.const 3))) (f64.const 1.4142135623730951)))
      (br_if $basis (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (i32.const 32))))
    (local.set $i (i32.const 0))
    (loop $transpose
      (local.set $j (i32.or (i32.shl (i32.and (local.get $i) (i32.const 7)) (i32.const 3)) (i32.shr_u (local.get $i) (i32.const 3))))
      (local.set $k (call $jxl.dctOrder.i32.load8_u (local.get $i)))
      (call $jxl.varOrder.i32.store8 (local.get $i) (i32.or (i32.shl (i32.and (local.get $k) (i32.const 7)) (i32.const 3)) (i32.shr_u (local.get $k) (i32.const 3))))
      ;; In DCT4 the quadrant bits remain in raster order; transpose only
      ;; the frequency coordinates. The first 2x2 DC transform is unsplit.
      (call $jxl.varSplitOrder.i32.store8 (local.get $i) (select (call $jxl.varOrder.i32.load8_u (local.get $i))
        (i32.or (i32.and (local.get $k) (i32.const 9)) (i32.and (call $jxl.varOrder.i32.load8_u (local.get $i)) (i32.const 54)))
        (i32.eqz (i32.and (local.get $k) (i32.const 54)))))
      (call $jxl.varRank.i32.store8 (call $jxl.varOrder.i32.load8_u (local.get $i)) (local.get $i))
      (call $jxl.varSplitRank.i32.store8 (call $jxl.varSplitOrder.i32.load8_u (local.get $i)) (local.get $i))
      (call $jxl.dctColumns.f64.store (i32.shl (local.get $j) (i32.const 3)) (call $jxl.dctBasis.f64.load (i32.shl (local.get $i) (i32.const 3))))
      (call $jxl.varColumns.f64.store (i32.shl (local.get $j) (i32.const 3)) (call $jxl.varBasis.f64.load (i32.shl (local.get $i) (i32.const 3))))
      (br_if $transpose (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (i32.const 64)))))

  (func $varSplitDC (param $p i32)
    (local $a f64) (local $b f64) (local $c f64) (local $d f64)
    (local.set $a (f64.mul (f64.load offset=0 (local.get $p)) (f64.const 0.25)))
    (local.set $b (f64.mul (f64.load offset=8 (local.get $p)) (f64.const 0.25)))
    (local.set $c (f64.mul (f64.load offset=64 (local.get $p)) (f64.const 0.25)))
    (local.set $d (f64.mul (f64.load offset=72 (local.get $p)) (f64.const 0.25)))
    (f64.store offset=8 (local.get $p) (f64.add (f64.sub (local.get $a) (local.get $b)) (f64.sub (local.get $c) (local.get $d))))
    (f64.store offset=64 (local.get $p) (f64.sub (f64.add (local.get $a) (local.get $b)) (f64.add (local.get $c) (local.get $d))))
    (f64.store offset=72 (local.get $p) (f64.sub (f64.sub (local.get $a) (local.get $b)) (f64.sub (local.get $c) (local.get $d)))))

  (func $varScale (param $table i32) (param $scale f64)
    (local $i i32)
    (loop $fill
      (f64.store (i32.add (local.get $table) (local.get $i))
        (f64.mul (local.get $scale) (f64.promote_f32 (call $jxl.varWeightsTable.f32.load (i32.shr_u (local.get $i) (i32.const 1))))))
      (br_if $fill (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 8))) (i32.const 512)))))

  ;; Offset the decoder's reconstruction bias for nonzero AC levels.
  ;; The low word of 1.5 * 2^52 + x is x rounded to nearest-even.
  (func $varRound (param $x v128) (param $bias v128) (result v128)
    (local $v v128)
    (local.set $v (f64x2.add (local.get $x)
      (v128.or (v128.and (local.get $x) (v128.const f64x2 -0.0 -0.0)) (v128.const f64x2 0.035 0.035))))
    (v128.and (f64x2.ge (f64x2.abs (local.get $x)) (local.get $bias))
      (f64x2.add (local.get $v) (v128.const f64x2 0x1.8p52 0x1.8p52))))

  ;; Sample eight AC magnitudes away from DC. Raise the zero threshold
  ;; gradually with local contrast, capping the effect on sharp edges.
  ;; This changes only the coefficient decisions, not the decoder's scale.
  (func $varCutoff (param $p i32) (result f64)
    (local $ac v128) (local $energy f64) (local $y i32)
    (local.set $y (i32.eq (local.get $p) (global.get $varYBlock)))
    (if (f64.ge (global.get $flowQuality) (f64.const 93)) (then
      (return (select (f64.const 0.535) (f64.const 0.61) (local.get $y)))))
    (local.set $ac (f64x2.add
      (f64x2.add (f64x2.abs (v128.load offset=16 (local.get $p))) (f64x2.abs (v128.load offset=80 (local.get $p))))
      (f64x2.add (f64x2.abs (v128.load offset=128 (local.get $p))) (f64x2.abs (v128.load offset=192 (local.get $p))))))
    (local.set $energy (f64.add (f64x2.extract_lane 0 (local.get $ac)) (f64x2.extract_lane 1 (local.get $ac))))
    (f64.min (f64.const 0.57) (f64.add
      (select (f64.const 0.49) (f64.const 0.5) (local.get $y))
      (f64.mul (local.get $energy) (select (f64.const 0.0015625) (f64.const 0.0025) (local.get $y))))))

  ;; Pack two rounded pairs into four i32 lanes. Preserve binary64
  ;; arithmetic up to the exact same rounding point on both transforms.
  (func $varFour (param $p i32) (param $q i32) (param $bias v128) (result v128)
    (i8x16.shuffle 0 1 2 3 8 9 10 11 16 17 18 19 24 25 26 27
      (call $varRound (f64x2.mul (v128.load (local.get $p)) (v128.load (local.get $q))) (local.get $bias))
      (call $varRound (f64x2.mul (v128.load offset=16 (local.get $p)) (v128.load offset=16 (local.get $q))) (local.get $bias))))

  (func $varEight (param $p i32) (param $q i32) (param $bias v128) (result v128)
    (i16x8.narrow_i32x4_s
      (call $varFour (local.get $p) (local.get $q) (local.get $bias))
      (call $varFour (i32.add (local.get $p) (i32.const 32)) (i32.add (local.get $q) (i32.const 32)) (local.get $bias))))

  (func $varQuant (param $dest i32) (param $p i32) (param $q i32) (param $order i32) (result i32)
    (local $i i32) (local $max v128) (local $a v128) (local $b v128)
    (local $nz i32) (local $mask v128) (local $bias v128)
    (call $jxlSpan (local.get $dest) (i32.const 128))
    (local.set $bias (f64x2.splat (call $varCutoff (local.get $p))))
    (loop $rows
      (local.set $a (call $varEight (local.get $p) (local.get $q) (local.get $bias)))
      (local.set $b (call $varEight (i32.add (local.get $p) (i32.const 64)) (i32.add (local.get $q) (i32.const 64)) (local.get $bias)))
      (v128.store (i32.add (local.get $dest) (i32.shl (local.get $i) (i32.const 1))) (local.get $a))
      (v128.store offset=16 (i32.add (local.get $dest) (i32.shl (local.get $i) (i32.const 1))) (local.get $b))
      ;; Saturation preserves zero vs nonzero. Scan positions fit in a
      ;; byte; DC has position zero and is excluded from both reductions.
      (local.set $mask (v128.andnot (v128.load (i32.add (local.get $order) (local.get $i)))
        (i8x16.eq (i8x16.narrow_i16x8_s (local.get $a) (local.get $b)) (v128.const i32x4 0 0 0 0))))
      (local.set $max (i8x16.max_u (local.get $max) (local.get $mask)))
      (local.set $nz (i32.add (local.get $nz) (i32.popcnt (i8x16.bitmask
        (i8x16.ne (local.get $mask) (v128.const i32x4 0 0 0 0))))))
      (local.set $p (i32.add (local.get $p) (i32.const 128)))
      (local.set $q (i32.add (local.get $q) (i32.const 128)))
      (br_if $rows (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 16))) (i32.const 64))))
    (local.set $max (i8x16.max_u (local.get $max) (i8x16.shuffle 8 9 10 11 12 13 14 15 0 1 2 3 4 5 6 7 (local.get $max) (local.get $max))))
    (local.set $max (i8x16.max_u (local.get $max) (i8x16.shuffle 4 5 6 7 0 1 2 3 12 13 14 15 8 9 10 11 (local.get $max) (local.get $max))))
    (local.set $max (i8x16.max_u (local.get $max) (i8x16.shuffle 2 3 0 1 6 7 4 5 10 11 8 9 14 15 12 13 (local.get $max) (local.get $max))))
    ;; Low byte is the count, high byte is the last scan position.
    (i32.or (local.get $nz) (i32.shl
      (call $maxU (i8x16.extract_lane_u 0 (local.get $max)) (i8x16.extract_lane_u 1 (local.get $max))) (i32.const 8))))

  (func $varAC (param $dest i32) (param $p i32) (param $split i32) (param $table i32)
    (local $i i32)
    (drop (call $jpegFDCT (select (global.get $varBasis) (global.get $dctBasis) (local.get $split)) (local.get $p) (global.get $dctScratch) (i32.const 0)))
    (drop (call $jpegFDCT (global.get $dctScratch) (select (global.get $varColumns) (global.get $dctColumns) (local.get $split)) (local.get $p) (i32.const 0)))
    (if (local.get $split) (then (call $varSplitDC (local.get $p))))
    (local.set $i (call $varQuant (local.get $dest) (local.get $p) (i32.add (local.get $table) (i32.sub (local.get $p) (global.get $varYBlock)))
      (select (global.get $varSplitRank) (global.get $varRank) (local.get $split))))
    (i32.store16 (local.get $dest) (i32.or (local.get $i) (i32.shl (local.get $split) (i32.const 14)))))

  ;; The decoder predicts the count from top and left. Keep count,
  ;; last scan index and split flag in the otherwise unused DC slot.
  (func $varSend (param $varState i32) (param $varLen i32) (param $varTail i32) (param $varPtr i32)
    (param $src i32) (param $x i32) (param $y i32) (param $stride i32) (result i32 i32 i32 i32)
    (local $order i32) (local $i i32) (local $v i32) (local $nz i32) (local $pred i32) (local $prev i32)
    (local $idx i32)
    (call $jxlSpan (local.get $src) (i32.const 128))
    (local.set $i (i32.load8_u offset=1 (local.get $src)))
    (local.set $order (select (global.get $varSplitOrder) (global.get $varOrder) (i32.and (local.get $i) (i32.const 64))))
    (local.set $i (i32.and (local.get $i) (i32.const 63)))
    (if (local.get $i) (then
      ;; The previous scan position supplies both the context bit and
      ;; the next level in this reverse walk.
      (local.set $idx (i32.load8_u (i32.add (local.get $order) (local.get $i))))
      (if (i32.ge_u (local.get $idx) (i32.const 64)) (then unreachable))
      (local.set $prev (i32.load16_s (i32.add (local.get $src) (i32.shl (local.get $idx) (i32.const 1)))))
      (loop $encode
        (local.set $v (local.get $prev))
        (local.set $nz (i32.add (local.get $nz) (i32.ne (local.get $v) (i32.const 0))))
        ;; Position zero holds metadata. The first AC context needs only nz.
        (if (i32.eq (local.get $i) (i32.const 1))
          (then (local.set $pred (i32.le_u (local.get $nz) (i32.const 4))))
          (else
            (local.set $idx (i32.load8_u (i32.sub (i32.add (local.get $order) (local.get $i)) (i32.const 1))))
            (if (i32.ge_u (local.get $idx) (i32.const 64)) (then unreachable))
            (local.set $prev (i32.load16_s (i32.add (local.get $src) (i32.shl (local.get $idx) (i32.const 1)))))
            (local.set $pred (i32.ne (local.get $prev) (i32.const 0)))))
        (call $varStep
          (call $jxl.varNonzeroContext.i32.load8_u.64 (i32.add (i32.and (i32.shl (call $jxl.varNonzeroContext.i32.load8_u (local.get $nz)) (i32.const 7)) (i32.const 896))
            (i32.add (i32.shl (local.get $i) (i32.const 1)) (local.get $pred))))
          (i32.xor (i32.shl (local.get $v) (i32.const 1)) (i32.shr_s (local.get $v) (i32.const 31)))
          (local.get $varState) (local.get $varLen) (local.get $varTail) (local.get $varPtr))
        (local.set $varPtr) (local.set $varTail) (local.set $varLen) (local.set $varState)
        (br_if $encode (local.tee $i (i32.sub (local.get $i) (i32.const 1)))))))
    (local.set $pred (i32.const 32))
    (if (local.get $x) (then
      (if (i32.lt_u (local.get $src) (i32.const 384)) (then unreachable))
      (local.set $pred (i32.load8_u (i32.sub (local.get $src) (i32.const 384))))))
    (if (local.get $y) (then
      (if (i32.lt_u (local.get $src) (local.get $stride)) (then unreachable))
      (local.set $v (i32.load8_u (i32.sub (local.get $src) (local.get $stride))))
      (local.set $pred (select (i32.shr_u (i32.add (i32.add (local.get $pred) (local.get $v)) (i32.const 1)) (i32.const 1)) (local.get $v) (local.get $x)))))
    (call $varStep (call $jxl.varPredictContext.i32.load8_u (i32.and (local.get $pred) (i32.const 63))) (local.get $nz) (local.get $varState) (local.get $varLen) (local.get $varTail) (local.get $varPtr)))

  (func $varTrain (param $w i32) (param $h i32) (param $stride i32)
    (local $x i32) (local $y i32) (local $p i32) (local $i i32)
    (memory.fill (global.get $varCounts) (i32.const 0) (i32.const 512))
    (local.set $p (global.get $input))
    (loop $row
      (local.set $x (i32.const 0))
      (loop $col
        ;; The generated sampling walk passes through the unused ANS state.
        (i32.const 0) (i32.const 0) (i32.const 0) (i32.const 0)
        (local.get $p) (local.get $x) (local.get $y) (local.get $stride) call $varSample
        (i32.add (local.get $p) (i32.const 128)) (local.get $x) (local.get $y) (local.get $stride) call $varSample
        (i32.add (local.get $p) (i32.const 256)) (local.get $x) (local.get $y) (local.get $stride) call $varSample
        drop drop drop drop
        (local.set $p (i32.add (local.get $p) (i32.const 384)))
        (br_if $col (i32.lt_u (local.tee $x (i32.add (local.get $x) (i32.const 1))) (local.get $w))))
      (br_if $row (i32.lt_u (local.tee $y (i32.add (local.get $y) (i32.const 1))) (local.get $h))))
    (loop $models
      (call $varNormalize (local.get $i))
      (br_if $models (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (i32.const 8)))))

  ;; Each call reads two independently clamped pixels. Keep the RGB sums
  ;; in eight u16 lanes (at most 32 * 255 each) until the block is complete.
  (func $varPair (param $row i32) (param $x0 i32) (param $x1 i32) (param $i i32) (result v128)
    (local $p v128) (local $r v128) (local $g v128) (local $b v128) (local $l v128)
    (local.set $row (i32.add (local.get $row) (local.get $x0)))
    ;; Clamped adjacent columns coincide at the right edge.
    (if (i32.eq (local.get $x0) (local.get $x1))
      (then (call $jxlPoolSpan (local.get $row) (i32.const 4))
        (local.set $p (v128.load32_splat $pool (local.get $row))))
      (else (call $jxlPoolSpan (local.get $row) (i32.const 8))
        (local.set $p (v128.load64_zero $pool (local.get $row)))))
    (local.set $r (f64x2.convert_low_i32x4_s (v128.and (local.get $p) (i32x4.splat (i32.const 255)))))
    (local.set $g (f64x2.convert_low_i32x4_s (v128.and (i32x4.shr_u (local.get $p) (i32.const 8)) (i32x4.splat (i32.const 255)))))
    (local.set $b (f64x2.convert_low_i32x4_s (v128.and (i32x4.shr_u (local.get $p) (i32.const 16)) (i32x4.splat (i32.const 255)))))
    (local.set $l (f64x2.add (f64x2.add
      (f64x2.mul (local.get $r) (f64x2.splat (f64.const 0.299)))
      (f64x2.mul (local.get $g) (f64x2.splat (f64.const 0.587))))
      (f64x2.mul (local.get $b) (f64x2.splat (f64.const 0.114)))))
    (call $jxl.varYBlock.v128.store (local.get $i) (local.get $l))
    (call $jxl.varBBlock.v128.store (local.get $i) (f64x2.sub (local.get $b) (local.get $l)))
    (call $jxl.varRBlock.v128.store (local.get $i) (f64x2.sub (local.get $r) (local.get $l)))
    (i16x8.extend_low_i8x16_u (local.get $p)))

  (func $varColumn (param $x i32) (result i32)
    (i32.shl (call $minU (local.get $x) (i32.sub (global.get $flowW) (i32.const 1))) (i32.const 2)))

  (func $varLoad (param $x i32) (param $y i32) (result f64 f64 f64)
    (local $sum v128) (local $row i32) (local $i i32)
    (local $x0 i32) (local $x1 i32) (local $x2 i32) (local $x3 i32)
    (local $x4 i32) (local $x5 i32) (local $x6 i32) (local $x7 i32)
    (local.set $x0 (call $varColumn (i32.add (local.get $x) (i32.const 0))))
    (local.set $x1 (call $varColumn (i32.add (local.get $x) (i32.const 1))))
    (local.set $x2 (call $varColumn (i32.add (local.get $x) (i32.const 2))))
    (local.set $x3 (call $varColumn (i32.add (local.get $x) (i32.const 3))))
    (local.set $x4 (call $varColumn (i32.add (local.get $x) (i32.const 4))))
    (local.set $x5 (call $varColumn (i32.add (local.get $x) (i32.const 5))))
    (local.set $x6 (call $varColumn (i32.add (local.get $x) (i32.const 6))))
    (local.set $x7 (call $varColumn (i32.add (local.get $x) (i32.const 7))))
    (loop $row
      (local.set $row (i32.add (global.get $flowData) (i32.shl
        (i32.mul (call $minU (local.get $y) (i32.sub (global.get $flowH) (i32.const 1)))
          (global.get $flowW)) (i32.const 2))))
      (local.set $sum (i16x8.add (local.get $sum) (i16x8.add
        (i16x8.add
          (call $varPair (local.get $row) (local.get $x0) (local.get $x1) (local.get $i))
          (call $varPair (local.get $row) (local.get $x2) (local.get $x3) (i32.add (local.get $i) (i32.const 16))))
        (i16x8.add
          (call $varPair (local.get $row) (local.get $x4) (local.get $x5) (i32.add (local.get $i) (i32.const 32)))
          (call $varPair (local.get $row) (local.get $x6) (local.get $x7) (i32.add (local.get $i) (i32.const 48)))))))
      (local.set $y (i32.add (local.get $y) (i32.const 1)))
      (br_if $row (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 64))) (i32.const 512))))
    (local.set $sum (i16x8.add (local.get $sum) (i8x16.shuffle 8 9 10 11 12 13 14 15 0 1 2 3 4 5 6 7 (local.get $sum) (local.get $sum))))
    (f64.convert_i32_u (i16x8.extract_lane_u 0 (local.get $sum)))
    (f64.convert_i32_u (i16x8.extract_lane_u 1 (local.get $sum)))
    (f64.convert_i32_u (i16x8.extract_lane_u 2 (local.get $sum))))

  (func $varBlock (param $dest i32) (param $x i32) (param $y i32) (param $p i32)
    (local $sumR f64) (local $sumG f64) (local $sumB f64) (local $sumY f64)
    (local $split i32) (local $s f64) (local $hf i32) (local $table i32)
    (call $varLoad (local.get $x) (local.get $y))
    (local.set $sumB) (local.set $sumG) (local.set $sumR)
    (local.set $sumY (call $varLuma (local.get $sumR) (local.get $sumG) (local.get $sumB)))
    (local.set $hf (call $varMultiplier (local.get $sumY)))
    (local.set $split (call $varSelect (local.get $hf)))
    (local.set $table (select
      (select (global.get $varSplitQuant) (global.get $varQuant) (local.get $split))
      (select (global.get $varMaskedSplitQuant) (global.get $varMaskedQuant) (local.get $split))
      (i32.eq (local.get $hf) (global.get $varHF))))
    (i32.store8 $pool offset=7 (local.get $p) (i32.sub (local.get $hf) (i32.const 1)))
    (i32.store8 $pool offset=6 (local.get $p) (local.get $split))
    (local.set $s (f64.div (f64.const 0.125) (global.get $varDCY)))
    (i32.store16 $pool (local.get $p) (i32.trunc_f64_s (f64.nearest (f64.mul (local.get $s) (f64.sub (local.get $sumY) (f64.const 8192))))))
    (local.set $s (f64.div (f64.const 0.125) (global.get $varDCC)))
    (i32.store16 $pool offset=2 (local.get $p) (i32.trunc_f64_s (f64.nearest (f64.mul (local.get $s) (f64.div (f64.sub (local.get $sumB) (local.get $sumY)) (f64.const 1.772))))))
    (i32.store16 $pool offset=4 (local.get $p) (i32.trunc_f64_s (f64.nearest (f64.mul (local.get $s) (f64.div (f64.sub (local.get $sumR) (local.get $sumY)) (f64.const 1.402))))))
    (call $varAC (i32.add (local.get $dest) (i32.const 256)) (global.get $varRBlock) (local.get $split) (local.get $table))
    (call $varAC (i32.add (local.get $dest) (i32.const 128)) (global.get $varBBlock) (local.get $split) (local.get $table))
    (call $varAC (i32.add (local.get $dest) (i32.const 0)) (global.get $varYBlock) (local.get $split) (local.get $table)))

  (func $varGroup (param $id i32) (param $lf i32)
    (local $records i32) (local $pitch i32) (local $line i32) (local $cap i32) (local $cols i32) (local $size i32) (local $sx i32) (local $sy i32)
    (local $w i32) (local $h i32) (local $x i32) (local $y i32) (local $i i32)
    (local $varState i32) (local $varLen i32) (local $varTail i32) (local $varPtr i32)
    (local.set $cols (select (global.get $varLFCols) (global.get $jxlCols) (local.get $lf)))
    (local.set $size (select (i32.const 2048) (i32.const 256) (local.get $lf)))
    (local.set $sx (i32.mul (i32.rem_u (local.get $id) (local.get $cols)) (local.get $size)))
    (local.set $sy (i32.mul (i32.div_u (local.get $id) (local.get $cols)) (local.get $size)))
    (local.set $w (call $minU (local.get $size) (i32.sub (global.get $flowW) (local.get $sx))))
    (local.set $h (call $minU (local.get $size) (i32.sub (global.get $flowH) (local.get $sy))))
    (call $varRecords (local.get $sx) (local.get $sy))
    (local.set $pitch) (local.set $records)
    (local.set $w (call $ceilShift (local.get $w) (i32.const 3)))
    (local.set $h (call $ceilShift (local.get $h) (i32.const 3)))
    (if (local.get $lf) (then
      (call $varMetadata (local.get $records) (local.get $w) (local.get $h))
      return))
    (local.set $cap (i32.shl (memory.size $pool) (i32.const 16)))
    (loop $row
      (local.set $line (i32.add (local.get $records) (i32.mul (local.get $y) (local.get $pitch))))
      (if (i32.gt_u (local.get $line) (local.get $cap)) (then unreachable))
      (if (i32.gt_u (local.get $w) (i32.shr_u (i32.sub (local.get $cap) (local.get $line)) (i32.const 3))) (then unreachable))
      (local.set $x (i32.const 0))
      (loop $col
        (call $varBlock (i32.add (global.get $input) (i32.mul (local.get $i) (i32.const 384)))
          (i32.add (local.get $sx) (i32.shl (local.get $x) (i32.const 3)))
          (i32.add (local.get $sy) (i32.shl (local.get $y) (i32.const 3)))
          (i32.add (local.get $line) (i32.shl (local.get $x) (i32.const 3))))
        (local.set $i (i32.add (local.get $i) (i32.const 1)))
        (br_if $col (i32.lt_u (local.tee $x (i32.add (local.get $x) (i32.const 1))) (local.get $w))))
      (br_if $row (i32.lt_u (local.tee $y (i32.add (local.get $y) (i32.const 1))) (local.get $h))))
    ;; A single group emits LF before AC in the same section. The AC
    ;; coefficients stay live while metadata reads only the pool.
    (if (i32.eq (global.get $jxlCount) (i32.const 1)) (then
      (call $varLFGlobal)
      (call $varMetadata (local.get $records) (local.get $w) (local.get $h))))
    (local.set $cols (i32.mul (local.get $w) (i32.const 384)))
    (local.set $i (i32.add (global.get $input) (i32.mul (local.get $i) (i32.const 384))))
    ;; All HF groups share a single model. Sample the first packed
    ;; group before sending it, without repeating the DCT or quantizer.
    (if (i32.eqz (local.get $id)) (then
      (call $varTrain (local.get $w) (local.get $y) (local.get $cols))
      (if (i32.eq (global.get $jxlCount) (i32.const 1)) (then (call $varHFGlobal)))))
    (call $varStart)
    (global.get $varState) (global.get $varLen) (global.get $varTail) (global.get $varPtr)
    (local.set $varPtr) (local.set $varTail) (local.set $varLen) (local.set $varState)
    (loop $emitRow
      (local.set $y (i32.sub (local.get $y) (i32.const 1)))
      (local.set $x (local.get $w))
      (loop $emit
        (local.set $x (i32.sub (local.get $x) (i32.const 1)))
        (local.set $i (i32.sub (local.get $i) (i32.const 384)))
        ;; ANS consumes planes in reverse. Thread its four words through
        ;; all three scans, keeping them off the global store path.
        ;; At most 3 * 64 symbols with four-byte stores, plus flush space.
        (if (i32.lt_u (local.get $varPtr) (i32.add (global.get $dst) (i32.const 800)))
          (then (local.set $varPtr (call $varExtend (local.get $varPtr)))))
        (local.get $varState) (local.get $varLen) (local.get $varTail) (local.get $varPtr)
        (i32.add (local.get $i) (i32.const 256)) (local.get $x) (local.get $y) (local.get $cols) call $varSend
        (i32.add (local.get $i) (i32.const 128)) (local.get $x) (local.get $y) (local.get $cols) call $varSend
        (local.get $i) (local.get $x) (local.get $y) (local.get $cols) call $varSend
        (local.set $varPtr) (local.set $varTail) (local.set $varLen) (local.set $varState)
        (br_if $emit (local.get $x)))
      (br_if $emitRow (local.get $y)))
    (local.get $varState) (local.get $varLen) (local.get $varTail) (local.get $varPtr)
    (global.set $varPtr) (global.set $varTail) (global.set $varLen) (global.set $varState)
    (call $varFlush))

  (func $varSection (param $i i32) (result i32)
    (if (i32.eq (local.get $i) (i32.sub (global.get $varSections) (global.get $jxlCount))) (then (call $varProfile)))
    (global.set $writePtr (i32.add (global.get $varSlotsBase) (i32.const 131072)))
    (global.set $dst (global.get $writePtr))
    (block $done
      (if (i32.eqz (local.get $i)) (then
        (if (i32.ne (global.get $jxlCount) (i32.const 1))
          (then (call $varLFGlobal) (br $done)))
        ;; A single group has no padding between the four logical sections.
        (call $varGroup (i32.const 0) (i32.const 0))
        (br $done)))
      (if (i32.le_u (local.get $i) (global.get $varLFCount)) (then
        (call $varGroup (i32.sub (local.get $i) (i32.const 1)) (i32.const 1))
        (br $done)))
      (local.set $i (i32.sub (local.get $i) (i32.add (global.get $varLFCount) (i32.const 1))))
      (if (local.get $i) (then (call $varGroup (i32.sub (local.get $i) (i32.const 1)) (i32.const 0))) (else (call $varHFGlobal))))
    (call $jxlFinish))

  (func $varBegin
    (local $q f64) (local $s f64) (local $l f64) (local $delta i32)
    (local $w i32) (local $h i32) (local $ac i32) (local $size i32)
    ;; Packed AC groups need three 64-word planes per 8x8 block.
    (local.set $w (call $ceilShift (global.get $flowW) (i32.const 3)))
    (local.set $h (call $ceilShift (global.get $flowH) (i32.const 3)))
    (local.set $ac (i32.mul (call $minU (local.get $w) (i32.const 32)) (call $minU (local.get $h) (i32.const 32))))
    (local.set $size (call $maxU (i32.const 8192) (i32.mul (local.get $ac) (i32.const 384))))
    (local.set $size (i32.and (i32.add (local.get $size) (i32.const 63)) (i32.const -64)))
    (global.set $varSlotsBase (i32.add (global.get $input) (local.get $size)))
    ;; Reserve 128 KiB for the slot tables and at least 24 KiB for the
    ;; section. Use the rest of the final Wasm page up to prepare's guard.
    (local.set $size (i32.add (global.get $varSlotsBase) (i32.const 131072)))
    (global.set $varEnd (i32.sub (i32.shl (call $ceilShift
      (i32.add (local.get $size) (i32.const 24640)) (i32.const 16)) (i32.const 16)) (i32.const 64)))
    (call $prepare (i32.sub (global.get $varEnd) (global.get $input)))
    (call $varTables)
    (call $varHFCodes)
    (local.set $q (f64.max (f64.const 1) (f64.sub (f64.const 100) (global.get $flowQuality))))
    ;; Cap the scales so signed DC residuals and AC fit the 10-bit alphabet.
    (global.set $varHF (i32.trunc_f64_u (f64.nearest (f64.div (f64.const 410)
      (f64.max (f64.const 5.3) (f64.add (f64.const 2.5) (local.get $q)))))))
    ;; A small number of levels keeps multiplier residuals inexpensive.
    ;; Keep the original upper bound for the 10-bit coefficient alphabet.
    (local.set $delta (call $minU (i32.const 2)
      (i32.shr_u (i32.add (global.get $varHF) (i32.const 9)) (i32.const 4))))
    (global.set $varMaskedHF (i32.sub (global.get $varHF) (local.get $delta)))
    (global.set $varHF (call $minU (i32.const 77) (i32.add (global.get $varHF) (local.get $delta))))
    (global.set $varLF (i32.trunc_f64_u (f64.div (f64.const 3500)
      (f64.max (f64.const 15) (f64.add (f64.const 11) (local.get $q))))))
    (local.set $s (f64.div (f64.convert_i32_u (global.get $varHF)) (f64.const 255)))
    (local.set $l (f64.mul (local.get $s) (f64.const 1.625)))
    (local.set $s (f64.mul (local.get $s) (select (f64.const 1.625) (f64.const 1.0625) (i32.eqz (call $varDelta)))))
    (call $varScale (global.get $varQuantR) (f64.div (local.get $s) (f64.const 1.402)))
    (call $varScale (global.get $varQuantB) (f64.div (local.get $s) (f64.const 1.772)))
    (call $varScale (global.get $varQuantY) (local.get $l))
    (memory.copy (global.get $varSplitQuant) (global.get $varQuant) (i32.const 1536))
    (global.set $varLFCols (call $ceilShift (global.get $flowW) (i32.const 11)))
    (global.set $varLFCount (i32.mul (global.get $varLFCols) (call $ceilShift (global.get $flowH) (i32.const 11))))
    (global.set $varSections (select (i32.const 1) (i32.add (i32.add (global.get $jxlCount) (global.get $varLFCount)) (i32.const 2)) (i32.eq (global.get $jxlCount) (i32.const 1)))))
  ;; Profile a bounded set of blocks from the first input stripe. Each
  ;; plane has a DC residual score per candidate step and AC histograms
  ;; indexed by rounded radial frequency and coefficient magnitude.
  (global $varDCY (mut f64) (f64.const 0))
  (global $varDCC (mut f64) (f64.const 0))

  (func $varMeasure (param $p i32) (param $base i32) (param $scale f64)
    (local $i i32) (local $v f64) (local $e f64) (local $bin i32) (local $a i32)
    (drop (call $jpegFDCT (global.get $dctBasis) (local.get $p) (global.get $dctScratch) (i32.const 0)))
    (drop (call $jpegFDCT (global.get $dctScratch) (global.get $dctColumns) (local.get $p) (i32.const 0)))
    (local.set $v (f64.abs (f64.sub (f64.mul (f64.load (local.get $p)) (local.get $scale))
      (select (f64.const 1024) (f64.const 0) (i32.eq (local.get $p) (global.get $varYBlock))))))
    (if (f64.gt (local.get $v) (f64.const 6)) (then
      (i32.store (local.get $base) (i32.add (i32.load (local.get $base)) (i32.const 1)))
      (local.set $i (i32.const 5))
      (loop $steps
        (local.set $e (f64.div (local.get $v) (f64.convert_i32_u (local.get $i))))
        (local.set $e (f64.sub (local.get $e) (f64.nearest (local.get $e))))
        (local.set $a (i32.add (local.get $base) (i32.shl (local.get $i) (i32.const 3))))
        (f64.store (local.get $a) (f64.add (f64.load (local.get $a)) (f64.mul (local.get $e) (local.get $e))))
        (br_if $steps (i32.le_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (i32.const 15))))))
    (local.set $i (i32.const 1))
    (loop $bins
      (local.set $bin (i32.trunc_f64_u (f64.nearest (f64.abs (f64.mul (local.get $scale)
        (f64.load (i32.add (local.get $p) (i32.shl (local.get $i) (i32.const 3)))))))))
      (if (i32.lt_u (local.get $bin) (i32.const 48)) (then
        (local.set $a (i32.add (local.get $base) (i32.add (i32.shl (local.get $bin) (i32.const 2))
          (i32.shl (call $jxl.varRadius.i32.load8_u (local.get $i)) (i32.const 8)))))
        (i32.store (local.get $a) (i32.add (i32.load (local.get $a)) (i32.const 1)))))
      (br_if $bins (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (i32.const 64)))))

  (func $varPeriod (param $base i32) (param $step f64) (result f64)
    (local $n i32) (local $i i32) (local $best f64) (local $cost f64) (local $t f64) (local $result f64)
    (local.set $n (i32.load (local.get $base)))
    (local.set $result (local.get $step))
    (local.set $best (f64.mul (f64.convert_i32_u (local.get $n)) (f64.const 0.05)))
    (local.set $i (i32.const 5))
    (loop $candidates
      (local.set $t (f64.convert_i32_u (local.get $i)))
      (local.set $cost (f64.add (f64.const 1.5) (f64.load (i32.add (local.get $base) (i32.shl (local.get $i) (i32.const 3))))))
      (if (i32.and (f64.lt (local.get $cost) (local.get $best))
            (i32.and (f64.ge (local.get $t) (local.get $step)) (f64.le (local.get $t) (f64.mul (local.get $step) (f64.const 2.8))))) (then
        (local.set $best (local.get $cost))
        (local.set $result (local.get $t))))
      (br_if $candidates (i32.le_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (i32.const 15))))
    (local.get $result))

  (func $varPeak (param $p i32) (param $step f64) (result f64)
    (local $i i32) (local $a i32) (local $v i32) (local $max i32) (local $peak i32) (local $total i32)
    (local.set $i (i32.const 2))
    (loop $count
      (local.set $a (i32.add (local.get $p) (i32.shl (local.get $i) (i32.const 2))))
      (local.set $v (i32.load (local.get $a)))
      (local.set $total (i32.add (local.get $total) (local.get $v)))
      (if (i32.gt_u (local.get $v) (local.get $max)) (then
        (local.set $max (local.get $v)) (local.set $peak (local.get $i))))
      (br_if $count (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (i32.const 48))))
    (if (i32.or (i32.lt_u (local.get $max) (i32.const 10))
          (i32.lt_u (i32.mul (local.get $max) (i32.const 6)) (local.get $total))) (then (return (local.get $step))))
    (local.set $a (i32.add (local.get $p) (i32.shl (local.get $peak) (i32.const 2))))
    (local.set $v (i32.load (i32.sub (local.get $a) (i32.const 4))))
    (local.set $i (i32.load offset=4 (local.get $a)))
    (call $varBoundStep (local.get $step) (f64.mul (f64.const 1.04) (f64.add (f64.convert_i32_u (local.get $peak))
      (f64.div (f64.convert_i32_s (i32.sub (local.get $i) (local.get $v)))
        (f64.convert_i32_u (i32.add (local.get $max) (i32.add (local.get $i) (local.get $v)))))))))

  (func $varBoundStep (param $base f64) (param $value f64) (result f64)
    (select (local.get $value) (local.get $base)
      (i32.and (f64.ge (local.get $value) (f64.mul (local.get $base) (f64.const 0.88)))
        (f64.le (local.get $value) (f64.mul (local.get $base) (f64.const 2.7))))))

  (func $varHalf (param $x f64) (result i32)
    (local $v i32) (local $m i32)
    (local.set $v (i32.reinterpret_f32 (f32.demote_f64 (local.get $x))))
    (local.set $m (i32.and (local.get $v) (i32.const 0x7fffffff)))
    (if (i32.lt_u (local.get $m) (i32.const 0x38800000)) (then (return (i32.const 0))))
    (i32.or (i32.and (i32.shr_u (local.get $v) (i32.const 16)) (i32.const 32768))
      (i32.shr_u (i32.sub (local.get $m) (i32.const 0x37fff000)) (i32.const 13))))

  (func $varFit (param $base i32) (param $table i32) (param $scale f64) (param $growth f64)
    (local $i i32) (local $a i32) (local $j i32) (local $r f64) (local $t f64) (local $prev f64) (local $radius i32)
    (local $f f64) (local $q f64) (local $step f64)
    (local.set $f (f64.div (f64.const 255) (f64.convert_i32_u (global.get $varHF))))
    (if (i32.ne (call $varDelta) (i32.const 0xc100)) (then
      (local.set $growth (select (f64.const 1.064646) (f64.const 1) (call $varDelta)))
      (local.set $scale (select (f64.const 1.625) (f64.const 1.0625)
        (i32.or (i32.eqz (call $varDelta)) (i32.eq (local.get $base) (global.get $varLumaStats)))))))
    (local.set $step (f64.div (local.get $f) (local.get $scale)))
    ;; Fit eleven radial steps. Encode adjacent ratios as binary16.
    (loop $knots
      (local.set $t (if (result f64) (local.get $i)
        (then (call $varPeak (i32.add (local.get $base) (i32.shl (local.get $i) (i32.const 8))) (local.get $step)))
        (else (local.get $step))))
      (local.set $t (f64.max (f64.const 2.03125) (local.get $t)))
      (call $jxl.varKnots.f64.store (i32.shl (local.get $i) (i32.const 3)) (local.get $t))
      (local.set $r (local.get $scale))
      (if (local.get $i) (then
        (local.set $r (select (f64.sub (f64.const 1) (f64.div (local.get $t) (local.get $prev)))
          (f64.sub (f64.div (local.get $prev) (local.get $t)) (f64.const 1))
          (f64.gt (local.get $t) (local.get $prev))))))
      (i32.store16 (i32.add (local.get $table) (i32.shl (local.get $i) (i32.const 1))) (call $varHalf (local.get $r)))
      (local.set $prev (local.get $t))
      (local.set $step (f64.mul (local.get $step) (local.get $growth)))
      (br_if $knots (i32.le_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (i32.const 10))))
    (local.set $i (i32.const 0))
    (loop $expand
      (local.set $radius (call $jxl.varFixedRadius.i32.load16_u (i32.shl (local.get $i) (i32.const 1))))
      (local.set $a (i32.shl (i32.shr_u (local.get $radius) (i32.const 12)) (i32.const 3)))
      (local.set $t (call $jxl.varKnots.f64.load (local.get $a)))
      (local.set $q (f64.div (call $jxl.varKnots.f64.load.8 (local.get $a)) (local.get $t)))
      ;; Interpolate geometrically from the Q4.12 radius, MSB first.
      (local.set $j (i32.const 2048))
      (loop $interp
        (local.set $q (f64.sqrt (local.get $q)))
        (if (i32.and (local.get $radius) (local.get $j)) (then
          (local.set $t (f64.mul (local.get $t) (local.get $q)))))
        (br_if $interp (local.tee $j (i32.shr_u (local.get $j) (i32.const 1)))))
      (call $jxl.varWeightsTable.f32.store (i32.shl (local.get $i) (i32.const 2)) (f32.demote_f64 (f64.div (local.get $f) (local.get $t))))
      (br_if $expand (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (i32.const 64)))))

  (func $varProfile
    (local $i i32) (local $w i32) (local $count i32) (local $inc i32) (local $ratio v128) (local $r f64) (local $t f64) (local $s f64)
    (loop $radii
      (local.set $r (f64.convert_i32_u (i32.and (local.get $i) (i32.const 7))))
      (local.set $t (f64.convert_i32_u (i32.shr_u (local.get $i) (i32.const 3))))
      (local.set $r (f64.sqrt (f64.add (f64.mul (local.get $r) (local.get $r)) (f64.mul (local.get $t) (local.get $t)))))
      (call $jxl.varRadius.i32.store8 (local.get $i) (i32.trunc_f64_u (f64.nearest (local.get $r))))
      ;; Twelve bisections consume exactly the high twelve fraction bits.
      (call $jxl.varFixedRadius.i32.store16 (i32.shl (local.get $i) (i32.const 1))
        (i32.trunc_f64_u (f64.mul (f64.mul (local.get $r) (f64.const 1.01015254)) (f64.const 4096))))
      (br_if $radii (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (i32.const 64))))
    (memory.fill (global.get $varHistograms) (i32.const 0) (i32.const 8192))
    (local.set $w (call $ceilShift (global.get $flowW) (i32.const 3)))
    (local.set $count (i32.mul (local.get $w) (call $ceilShift (call $minU (global.get $flowH) (i32.const 256)) (i32.const 3))))
    (local.set $inc (call $maxU (i32.const 4) (i32.or (i32.const 1) (i32.div_u (local.get $count) (i32.const 768)))))
    (local.set $i (i32.const 0))
    (loop $samples
      (call $varLoad (i32.shl (i32.rem_u (local.get $i) (local.get $w)) (i32.const 3))
        (i32.shl (i32.div_u (local.get $i) (local.get $w)) (i32.const 3))) drop drop drop
      (call $varMeasure (global.get $varYBlock) (global.get $varLumaStats) (f64.const 1))
      (call $varMeasure (global.get $varBBlock) (global.get $varChromaStats) (f64.const 0.5643340858))
      (call $varMeasure (global.get $varRBlock) (global.get $varChromaStats) (f64.const 0.7132667618))
      (br_if $samples (i32.lt_u (local.tee $i (i32.add (local.get $i) (local.get $inc))) (local.get $count))))
    (local.set $t (f64.div (f64.const 541.875) (f64.convert_i32_u (global.get $varLF))))
    (global.set $varDCY (call $varPeriod (global.get $varLumaStats) (local.get $t)))
    (global.set $varDCC (call $varPeriod (global.get $varChromaStats) (local.get $t)))
    (local.set $s (f64.div (f64.const 1) (f64.mul (local.get $t) (f64.const 0.23529411764705882))))
    (i32.store16 (global.get $varLumaDC) (call $varHalf (f64.mul (global.get $varDCY) (local.get $s))))
    (i32.store16 (global.get $varChromaDC) (call $varHalf (f64.mul (global.get $varDCC) (local.get $s))))
    (local.set $s (f64.div (f64.convert_i32_u (global.get $varHF)) (f64.const 255)))
    ;; Preserve slow gradients in luma and chroma. Increase the step faster for
    ;; fine chroma detail, where larger errors are less conspicuous.
    ;; At coarse steps, spend more precision on the first luma bands.
    ;; Steepen the radial falloff to recover those bits at high frequencies.
    (local.set $t (f64.min (f64.const 1) (f64.max (f64.const 0)
      (f64.mul (f64.sub (f64.const 75) (global.get $flowQuality)) (f64.const 0.025)))))
    (call $varFit (global.get $varLumaStats) (global.get $varLumaBands)
      (f64.add (f64.const 2) (local.get $t))
      (f64.add (f64.const 1.2) (f64.mul (local.get $t) (f64.const 0.13))))
    (call $varScale (global.get $varQuantY) (local.get $s))
    (call $varFit (global.get $varChromaStats) (global.get $varChromaBands)
      (f64.const 1.25) (f64.const 1.28))
    (call $varScale (global.get $varQuantR) (f64.div (local.get $s) (f64.const 1.402)))
    (call $varScale (global.get $varQuantB) (f64.div (local.get $s) (f64.const 1.772)))
    ;; Pre-scale both transform bases once. No extra per-coefficient work.
    (local.set $ratio (f64x2.splat (f64.div (f64.convert_i32_u (global.get $varMaskedHF))
      (f64.convert_i32_u (global.get $varHF)))))
    (local.set $i (i32.const 0))
    (loop $matrices
      (call $jxl.varMaskedQuant.v128.store (local.get $i) (f64x2.mul (local.get $ratio) (call $jxl.varQuant.v128.load (local.get $i))))
      (call $jxl.varMaskedSplitQuant.v128.store (local.get $i) (f64x2.mul (local.get $ratio) (call $jxl.varSplitQuant.v128.load (local.get $i))))
      (br_if $matrices (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 16))) (i32.const 1536))))
    (call $varCostTable (global.get $varNormalCosts) (global.get $varQuant) (i32.const 0))
    (call $varCostTable (global.get $varSplitCosts) (global.get $varSplitQuant) (i32.const 1))
    (call $varCostTable (global.get $varMaskedCosts) (global.get $varMaskedQuant) (i32.const 0))
    (call $varCostTable (global.get $varMaskedSplitCosts) (global.get $varMaskedSplitQuant) (i32.const 1)))

  (func $varBands (param $p i32)
    (local $i i32)
    (loop $write
      (call $put (i32.load16_u (i32.add (local.get $p) (local.get $i))) (i32.const 16))
      (br_if $write (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 2))) (i32.const 22)))))
