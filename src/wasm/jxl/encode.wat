  ;; JPEG XL Modular. The band region owns group scratch and entropy state.
  (global $jxlChannels (mut i32) (i32.const 0))
  (global $jxlCols (mut i32) (i32.const 0))
  (global $jxlCount (mut i32) (i32.const 0))
  ;; Modular stores its four channel planes before the output bitstream.
  (global $jxlPlaneBytes (mut i32) (i32.const 0))

  (func $jxlStart
    (global.set $writePtr (i32.add (global.get $input) (global.get $jxlPlaneBytes)))
    (global.set $dst (global.get $writePtr))
    (global.set $pending (i64.const 0))
    (global.set $bits (i32.const 0)))

  (func $jxlAlign
    (call $put (i32.const 0) (i32.and (i32.sub (i32.const 0) (global.get $bits)) (i32.const 7))))

  (func $jxlSpan (param $p i32) (param $n i32)
    (call $requireSpan (local.get $p) (local.get $n) (i32.shl (memory.size) (i32.const 16))))
  (func $jxlPoolSpan (param $p i32) (param $n i32)
    (call $requireSpan (local.get $p) (local.get $n) (i32.shl (memory.size $pool) (i32.const 16))))

  (func $jxlFinish (result i32)
    (call $jxlAlign)
    (call $jxlSpan (global.get $dst) (i32.const 4))
    (i64.store32 (global.get $dst) (global.get $pending))
    (i32.add (i32.sub (global.get $dst) (global.get $writePtr)) (i32.shr_u (global.get $bits) (i32.const 3))))

  (func $jxlDimension (param $n i32)
    (if (i32.le_u (local.get $n) (i32.const 512))
      (then (call $put (i32.const 0) (i32.const 2)) (call $put (i32.sub (local.get $n) (i32.const 1)) (i32.const 9)) return))
    (if (i32.le_u (local.get $n) (i32.const 8192))
      (then (call $put (i32.const 1) (i32.const 2)) (call $put (i32.sub (local.get $n) (i32.const 1)) (i32.const 13)) return))
    (call $put (i32.const 2) (i32.const 2))
    (call $put (i32.sub (local.get $n) (i32.const 1)) (i32.const 18)))

  (func $jxlHeader
    (local $alpha i32)
    (local.set $alpha (i32.eqz (i32.and (global.get $jxlChannels) (i32.const 1))))
    (call $put (i32.const 0xaff) (i32.const 17))
    (call $jxlDimension (global.get $flowH))
    (call $put (i32.const 0) (i32.const 3))
    (call $jxlDimension (global.get $flowW))
    ;; Integer samples, optional unassociated alpha, no extensions.
    (call $put (i32.const 32) (i32.const 6))
    (if (local.get $alpha) (then (call $put (i32.const 5) (i32.const 3)))
      (else (call $put (i32.const 0) (i32.const 2))))
    (if (i32.lt_u (global.get $jxlChannels) (i32.const 3))
      (then (call $put (i32.const 0x6e28) (i32.const 16)))
      (else (call $put (i32.const 2) (i32.const 2))))
    (call $put (i32.const 4) (i32.const 3))
    (call $jxlAlign)
    (if (i32.eqz (global.get $jxlPlaneBytes)) (then
      ;; Single YCbCr VarDCT pass, no LF smoothing or restoration filters.
      (call $put (i32.const 0x5be0) (i32.const 28))
      (call $put (i32.const 1) (i32.const 12))
      (call $jxlAlign)
      return))
    ;; No resampling, filters, blending or TOC permutation.
    (call $put (i32.const 8) (select (i32.const 11) (i32.const 9) (local.get $alpha)))
    (call $put (i32.const 1) (select (i32.const 9) (i32.const 7) (local.get $alpha)))
    (call $put (i32.const 1) (i32.const 12))
    (call $jxlAlign))

  ;; Single gradient leaf, HybridUint(0,0,0). Both prefix trees occupy
  ;; 38 bits. Lossy prediction favors a one-bit code for zero residuals.
  (func $jxlSparse (result i32)
    (f64.lt (global.get $flowQuality) (f64.const 95)))

  (func $jxlGlobal
    (call $put (i32.const 0x0d8b184b) (i32.const 32))
    (call $put (select (i32.const 0x636311c2) (i32.const 0x636c11c2) (call $jxlSparse)) (i32.const 32))
    (call $put (select (i32.const 0x3fd97c) (i32.const 0x3fd6a8) (call $jxlSparse)) (i32.const 22))
    (if (i32.lt_u (global.get $jxlChannels) (i32.const 3))
      (then (call $put (i32.const 3) (i32.const 4)))
      (else (call $put (i32.const 7) (i32.const 13)))))

  ;; Precombine the reversed prefix and payload for each possible signed
  ;; residual. Co and Cg span -255..255, so zigzag values fit in ten bits.
  (func $jxlCodes
    (local $u i32) (local $token i32) (local $prefix i32) (local $len i32) (local $extra i32)
    ;; Canonical lengths 1,5,5,4,4,3,4,5,5,5,5 or 2,3,3,3,3,4,4,5,5,5,5.
    (v128.store (global.get $jxlPrefixes) (select (v128.const i16x8 1 181 437 84 212 19 52 117)
      (v128.const i16x8 2 35 99 19 83 52 180 117) (call $jxlSparse)))
    (i64.store (global.get $jxlPrefixesTail) (i64.const 0x01f500f50175))
    (i32.store (global.get $jxlResidualCodes) (i32.load16_u (global.get $jxlPrefixes)))
    (loop $codes
      (local.set $u (i32.add (local.get $u) (i32.const 1)))
      (local.set $token (i32.sub (i32.const 31) (i32.clz (local.get $u))))
      (local.set $prefix (call $jxl.jxlPrefixes.i32.load16_u.2 (i32.shl (local.get $token) (i32.const 1))))
      (local.set $len (i32.and (local.get $prefix) (i32.const 15)))
      (local.set $extra (i32.xor (local.get $u) (i32.shl (i32.const 1) (local.get $token))))
      (call $jxl.jxlResidualCodes.i32.store (i32.shl (local.get $u) (i32.const 2))
        (i32.or (i32.add (local.get $prefix) (local.get $token))
          (i32.shl (local.get $extra) (i32.add (local.get $len) (i32.const 4)))))
      (br_if $codes (i32.lt_u (local.get $u) (i32.const 1023)))))

  ;; Minimize 256 * squared error + lambda * encoded bits. All values
  ;; in a HybridUint bucket cost the same, so only its nearest endpoint
  ;; can improve on the exact residual. Never increase the magnitude.
  (func $jxlQuantTable (param $base i32) (param $lambda i32)
    (local $u i32) (local $v i32) (local $best i32) (local $cost i32)
    (local $code i32) (local $score i32) (local $error i32)
    (loop $residual
      (local.set $best (call $jxl.jxlResidualCodes.i32.load (i32.shl (local.get $u) (i32.const 2))))
      (local.set $cost (i32.mul (local.get $lambda) (i32.and (local.get $best) (i32.const 15))))
      (local.set $v (local.get $u))
      (block $done (loop $bucket
        (br_if $done (i32.eqz (local.get $v)))
        ;; Zigzag maps negative values to odd indices. Keep the sign
        ;; when stepping down to the last code in the preceding bucket.
        (local.set $v (select (i32.const 0)
          (i32.or (i32.and (local.get $u) (i32.const 1))
            (i32.sub (i32.shl (i32.const 1) (i32.sub (i32.const 31) (i32.clz (local.get $v)))) (i32.const 2)))
          (i32.eq (local.get $v) (i32.const 1))))
        (local.set $error (i32.shr_u (i32.add (i32.sub (local.get $u) (local.get $v)) (i32.const 1)) (i32.const 1)))
        (local.set $score (i32.shl (i32.mul (local.get $error) (local.get $error)) (i32.const 8)))
        (br_if $done (i32.ge_u (local.get $score) (local.get $cost)))
        (if (i32.ge_u (local.get $v) (i32.const 1024)) (then unreachable))
        (local.set $code (call $jxl.jxlResidualCodes.i32.load (i32.shl (local.get $v) (i32.const 2))))
        (local.set $score (i32.add (local.get $score)
          (i32.mul (local.get $lambda) (i32.and (local.get $code) (i32.const 15)))))
        (if (i32.le_u (local.get $score) (local.get $cost)) (then
          (local.set $cost (local.get $score))
          ;; Bits 0..3 length, 4..17 payload, 18..31 signed reconstruction delta.
          (local.set $best (i32.or (local.get $code) (i32.shl
            (select (local.get $error) (i32.sub (i32.const 0) (local.get $error))
              (i32.and (local.get $u) (i32.const 1))) (i32.const 18))))))
        (br $bucket)))
      (i32.store (call $addr (local.get $base) (local.get $u)) (local.get $best))
      (br_if $residual (i32.lt_u (local.tee $u (i32.add (local.get $u) (i32.const 1))) (i32.const 1024)))))

  (func $jxlQuantizers
    (local $d f64) (local $lambda i32)
    (local.set $d (f64.sub (f64.const 100) (global.get $flowQuality)))
    (if (f64.eq (local.get $d) (f64.const 0)) (then return))
    ;; Weight chroma error less than luma. Keep the original table for alpha.
    (local.set $lambda (i32.add (i32.const 128)
      (i32.trunc_sat_f64_u (f64.mul (local.get $d)
        (f64.add (f64.const 20) (f64.mul (f64.const 1.5) (local.get $d)))))))
    (call $jxlQuantTable (global.get $jxlLumaCodes) (local.get $lambda))
    (if (i32.ge_u (global.get $jxlChannels) (i32.const 3)) (then
      (call $jxlQuantTable (global.get $jxlChromaCodes) (i32.mul (local.get $lambda) (i32.const 2))))))

  (func $jxlColour (param $p i32) (param $pitch i32) (param $w i32) (param $h i32)
    (local $tile i32) (local $line i32) (local $y i32) (local $stride i32) (local $x i32)
    (local $rgba i32) (local $b i32) (local $t i32) (local $co i32) (local $cg i32)
    (local $rg v128) (local $lo v128) (local $hi v128) (local $red v128) (local $blue v128)
    (local $orange v128) (local $green v128) (local $avg v128)
    (if (i32.ge_u (i32.sub (local.get $h) (i32.const 1)) (i32.const 256)) (then unreachable))
    (call $jxlSpan (global.get $jxlPlanes) (i32.const 524288))
    (if (i32.ge_u (i32.sub (local.get $w) (i32.const 1)) (i32.const 256)) (then unreachable))
    (local.set $stride (i32.shl (local.get $w) (i32.const 2)))
    (loop $rows
      ;; Four 256x256 planes of u16. Both writers use the same
      ;; position in the source row, scaled from four to two bytes.
      (local.set $line (i32.shl (i32.mul (local.get $y) (local.get $w)) (i32.const 1)))
      (call $jxlPoolSpan (local.get $p) (local.get $stride))
      (local.set $x (i32.const 0))
      ;; Eight RGBA pixels per pair of loads. Unpack before subtracting:
      ;; the reversible chroma differences need signed 16-bit lanes.
      (block $tail
        (loop $vectors
          (br_if $tail (i32.gt_u (i32.add (local.get $x) (i32.const 32)) (local.get $stride)))
          (local.set $lo (v128.load $pool (i32.add (local.get $p) (local.get $x))))
          (local.set $hi (v128.load $pool offset=16 (i32.add (local.get $p) (local.get $x))))
          (local.set $rg (i8x16.shuffle 0 4 8 12 16 20 24 28 1 5 9 13 17 21 25 29 (local.get $lo) (local.get $hi)))
          (local.set $red (i16x8.extend_low_i8x16_u (local.get $rg)))
          (local.set $blue (i8x16.shuffle 2 6 10 14 18 22 26 30 3 7 11 15 19 23 27 31 (local.get $lo) (local.get $hi)))
          (local.set $tile (i32.add (local.get $line) (i32.shr_u (local.get $x) (i32.const 1))))
          (if (i32.lt_u (global.get $jxlChannels) (i32.const 3))
            (then
              (call $jxl.jxlPlane0.v128.store (local.get $tile) (local.get $red))
              (call $jxl.jxlPlane1.v128.store (local.get $tile) (i16x8.extend_high_i8x16_u (local.get $blue))))
            (else
              (local.set $orange (i16x8.sub (local.get $red) (i16x8.extend_low_i8x16_u (local.get $blue))))
              (local.set $avg (i16x8.add (i16x8.extend_low_i8x16_u (local.get $blue)) (i16x8.shr_s (local.get $orange) (i32.const 1))))
              (local.set $green (i16x8.sub (i16x8.extend_high_i8x16_u (local.get $rg)) (local.get $avg)))
              (call $jxl.jxlPlane0.v128.store (local.get $tile) (i16x8.add (local.get $avg) (i16x8.shr_s (local.get $green) (i32.const 1))))
              (call $jxl.jxlPlane1.v128.store (local.get $tile) (local.get $orange))
              (call $jxl.jxlPlane2.v128.store (local.get $tile) (local.get $green))
              (call $jxl.jxlPlane3.v128.store (local.get $tile) (i16x8.extend_high_i8x16_u (local.get $blue)))))
          (local.set $x (i32.add (local.get $x) (i32.const 32)))
          (br $vectors)))
      (block $done
        (loop $pixels
          (br_if $done (i32.gt_u (i32.add (local.get $x) (i32.const 4)) (local.get $stride)))
          (local.set $rgba (i32.load $pool (i32.add (local.get $p) (local.get $x))))
          (local.set $tile (i32.add (local.get $line) (i32.shr_u (local.get $x) (i32.const 1))))
          (if (i32.lt_u (global.get $jxlChannels) (i32.const 3))
            (then
              (call $jxl.jxlPlane0.i32.store16 (local.get $tile) (i32.and (local.get $rgba) (i32.const 255)))
              (call $jxl.jxlPlane1.i32.store16 (local.get $tile) (i32.shr_u (local.get $rgba) (i32.const 24))))
            (else
              (local.set $b (i32.and (i32.shr_u (local.get $rgba) (i32.const 16)) (i32.const 255)))
              (local.set $co (i32.sub (i32.and (local.get $rgba) (i32.const 255)) (local.get $b)))
              (local.set $t (i32.add (local.get $b) (i32.shr_s (local.get $co) (i32.const 1))))
              (local.set $cg (i32.sub (i32.and (i32.shr_u (local.get $rgba) (i32.const 8)) (i32.const 255)) (local.get $t)))
              (call $jxl.jxlPlane0.i32.store16 (local.get $tile) (i32.add (local.get $t) (i32.shr_s (local.get $cg) (i32.const 1))))
              (call $jxl.jxlPlane1.i32.store16 (local.get $tile) (local.get $co))
              (call $jxl.jxlPlane2.i32.store16 (local.get $tile) (local.get $cg))
              (call $jxl.jxlPlane3.i32.store16 (local.get $tile) (i32.shr_u (local.get $rgba) (i32.const 24)))))
          (local.set $x (i32.add (local.get $x) (i32.const 4)))
          (br $pixels)))
      (local.set $p (i32.add (local.get $p) (local.get $pitch)))
      (br_if $rows (i32.lt_u (local.tee $y (i32.add (local.get $y) (i32.const 1))) (local.get $h)))))

  ;; Gradient predictor clamped to the interval spanned by west and north.
  (func $jxlPredict (param $w i32) (param $n i32) (param $nw i32) (result i32)
    (local $lo i32) (local $hi i32) (local $g i32)
    (local.set $lo (select (local.get $w) (local.get $n) (i32.lt_s (local.get $w) (local.get $n))))
    (local.set $hi (select (local.get $w) (local.get $n) (i32.gt_s (local.get $w) (local.get $n))))
    (local.set $g (i32.sub (i32.add (local.get $w) (local.get $n)) (local.get $nw)))
    (select (local.get $lo) (select (local.get $hi) (local.get $g) (i32.gt_s (local.get $g) (local.get $hi)))
      (i32.lt_s (local.get $g) (local.get $lo))))

  (func $jxlGroup (param $i i32)
    (local $table i32)
    (local $x i32) (local $y i32) (local $w i32) (local $h i32) (local $ch i32)
    (local $p i32) (local $above i32) (local $west i32) (local $north i32) (local $nw i32)
    (local $v i32) (local $u i32) (local $code i32) (local $len i32)
    (local.set $x (i32.shl (i32.rem_u (local.get $i) (global.get $jxlCols)) (i32.const 8)))
    (local.set $y (i32.shl (i32.div_u (local.get $i) (global.get $jxlCols)) (i32.const 8)))
    (global.get $flowData) (i32.shl (global.get $flowW) (i32.const 2))
    (i32.shl (global.get $flowW) (i32.const 2)) (global.get $flowH)
    (i32.shl (local.get $x) (i32.const 2)) (local.get $y) (i32.const 1024) (i32.const 256) call $planeWindow
    (local.set $h) (local.set $w)
    (local.set $w (i32.shr_u (local.get $w) (i32.const 2)))
    (local.get $w) (local.get $h) call $jxlColour
    (loop $planes
      (local.set $table (global.get $jxlResidualCodes))
      ;; Gray has one color plane, RGB has three. Alpha always comes last.
      (if (i32.and (f64.lt (global.get $flowQuality) (f64.const 100))
        (i32.lt_u (local.get $ch) (select (i32.const 1) (i32.const 3)
          (i32.lt_u (global.get $jxlChannels) (i32.const 3))))) (then
        (local.set $table (select (global.get $jxlChromaCodes) (global.get $jxlLumaCodes) (local.get $ch)))))
      (local.set $p (i32.add (global.get $jxlPlanes) (i32.shl (local.get $ch) (i32.const 17))))
      (local.set $y (i32.const 0))
      (loop $rows
        (local.set $above (i32.sub (local.get $p) (i32.shl (local.get $w) (i32.const 1))))
        (local.set $west (if (result i32) (local.get $y) (then (i32.load16_s (local.get $above))) (else (i32.const 0))))
        (local.set $nw (local.get $west))
        (local.set $x (local.get $w))
        (loop $pixels
          (local.set $north (if (result i32) (local.get $y)
            (then (i32.load16_s (local.get $above))) (else (local.get $west))))
          (local.set $v (i32.load16_s (local.get $p)))
          (local.set $u (i32.sub (local.get $v) (call $jxlPredict (local.get $west) (local.get $north) (local.get $nw))))
          (local.set $u (i32.xor (i32.shl (local.get $u) (i32.const 1)) (i32.shr_s (local.get $u) (i32.const 31))))
          (if (i32.ge_u (local.get $u) (i32.const 1024)) (then unreachable))
          (local.set $code (i32.load (call $addr (local.get $table) (local.get $u))))
          ;; Feed reconstructed samples back into both predictors. This bounds error across long rows.
          (local.set $v (i32.add (local.get $v) (i32.shr_s (local.get $code) (i32.const 18))))
          (i32.store16 (local.get $p) (local.get $v))
          (local.set $len (i32.and (local.get $code) (i32.const 15)))
          (call $put (i32.and (i32.shr_u (local.get $code) (i32.const 4)) (i32.const 16383)) (local.get $len))
          (local.set $west (local.get $v))
          (local.set $nw (local.get $north))
          (local.set $p (i32.add (local.get $p) (i32.const 2)))
          (local.set $above (i32.add (local.get $above) (i32.const 2)))
          (br_if $pixels (local.tee $x (i32.sub (local.get $x) (i32.const 1)))))
        (br_if $rows (i32.lt_u (local.tee $y (i32.add (local.get $y) (i32.const 1))) (local.get $h))))
      (br_if $planes (i32.lt_u (local.tee $ch (i32.add (local.get $ch) (i32.const 1))) (global.get $jxlChannels)))))

  (func $jxlLength (param $n i32)
    (if (i32.lt_u (local.get $n) (i32.const 1024)) (then
      (call $put (i32.shl (local.get $n) (i32.const 2)) (i32.const 12)) return))
    (if (i32.lt_u (local.get $n) (i32.const 17408)) (then
      (call $put (i32.const 1) (i32.const 2))
      (call $put (i32.sub (local.get $n) (i32.const 1024)) (i32.const 14)) return))
    (call $put (i32.const 2) (i32.const 2))
    (call $put (i32.sub (local.get $n) (i32.const 17408)) (i32.const 22)))

  (func $jxlOpen (param $w i32) (param $h i32) (param $q f64) (param $channels i32) (param $cache i32)
    (result i32 i32)
    (global.set $flowW (local.get $w)) (global.set $flowH (local.get $h))
    (global.set $flowQuality (local.get $q))
    (global.set $jxlChannels (local.get $channels))
    (global.set $jxlCols (call $ceilShift (local.get $w) (i32.const 8)))
    (global.set $jxlCount (i32.mul (global.get $jxlCols) (call $ceilShift (local.get $h) (i32.const 8))))
    (if (i32.and (i32.eq (local.get $channels) (i32.const 3)) (f64.lt (local.get $q) (f64.const 100))) (then
      (global.set $jxlPlaneBytes (i32.const 0))
      (call $varBegin)
      (global.set $varCache (local.get $cache))
      (return (global.get $varSections) (i32.sub (global.get $varSections) (global.get $jxlCount)))))
    (call $prepare (i32.const 1048576))
    (global.set $jxlPlaneBytes (i32.const 524288))
    (call $jxlCodes)
    (call $jxlQuantizers)
    (global.get $jxlCount) (i32.const 0))

  (func $jxlSection (param $i i32) (param $src i32) (result i32)
    (global.set $flowData (local.get $src))
    (call $jxlStart)
    (if (i32.eqz (global.get $jxlPlaneBytes)) (then (return (call $varSection (local.get $i)))))
    (if (i32.eq (global.get $jxlCount) (i32.const 1))
      (then (call $jxlGlobal)) (else (call $put (i32.const 3) (i32.const 4))))
    (call $jxlGroup (local.get $i))
    (call $jxlFinish))

  (func $jxlDirectory (param $count i32) (result i32)
    (local $n i32) (local $multi i32) (local $i i32)
    (if (i32.gt_u (local.get $count) (i32.const 512)) (then unreachable))
    (call $jxlStart)
    (call $jxlHeader)
    (local.set $multi (i32.and (i32.ne (global.get $jxlPlaneBytes) (i32.const 0)) (i32.gt_u (local.get $count) (i32.const 1))))
    (if (local.get $multi) (then
      (call $jxlLength (select (i32.const 12) (i32.const 13) (i32.lt_u (global.get $jxlChannels) (i32.const 3))))
      (local.set $n (i32.add (i32.const 1) (i32.mul
        (call $ceilShift (global.get $flowW) (i32.const 11)) (call $ceilShift (global.get $flowH) (i32.const 11)))))
      (loop $empty
        (call $jxlLength (i32.const 0))
        (br_if $empty (local.tee $n (i32.sub (local.get $n) (i32.const 1)))))))
    (block $done (loop $lengths
      (br_if $done (i32.ge_u (local.get $i) (local.get $count)))
      (call $jxlLength (i32.load $bandIO offset=4
        (i32.add (global.get $xlSections) (i32.shl (local.get $i) (i32.const 3)))))
      (local.set $i (i32.add (local.get $i) (i32.const 1)))
      (br $lengths)))
    (call $jxlAlign)
    (if (local.get $multi) (then (call $jxlGlobal)))
    (call $jxlFinish))
