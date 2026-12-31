  ;; Work in f64 and round the matrix contributions to the f32 tables
  ;; consumed by hdrRow and icc. Matrices here are stored row-major.
  (data $primaries
    "\00\00\00\00\00\00\f0\3f\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\f0\3f\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\f0\3f"
    "\53\5c\55\f6\5d\91\fa\3f\3d\49\ba\66\f2\cd\e2\bf\4a\7b\83\2f\4c\a6\b2\bf\34\80\b7\40\82\e2\bf\bf\e3\36\1a\c0\5b\20\f2\3f\d2\6f\5f\07\ce\19\81\bf\a0\89\b0\e1\e9\95\92\bf\c8\b5\a1\62\9c\bf\b9\bf\83\dd\b0\6d\51\e6\f1\3f"
    "\ef\fe\78\af\5a\99\f3\3f\7b\f7\c7\7b\d5\ca\cc\bf\00\00\00\00\00\00\00\00\62\84\f0\68\e3\88\a5\bf\23\84\47\1b\47\ac\f0\3f\00\00\00\00\00\00\00\00\23\15\c6\16\82\1c\94\bf\fd\4d\28\44\c0\21\b4\bf\34\9d\9d\0c\8e\92\f1\3f")
  (data $adaptation
    "\86\c9\54\c1\a8\a4\ec\3f\b1\e1\e9\95\b2\0c\d1\3f\f0\85\c9\54\c1\a8\c4\bf\c4\b1\2e\6e\a3\01\e8\bf\d1\22\db\f9\7e\6a\fb\3f\27\c2\86\a7\57\ca\a2\3f\09\f9\a0\67\b3\ea\a3\3f\f0\a7\c6\4b\37\89\b1\bf\b7\62\7f\d9\3d\79\f0\3f"
    "\5a\4b\5c\22\72\95\ef\3f\e9\3a\9e\e0\ac\d2\c2\bf\d4\38\8a\62\a8\79\c4\3f\4a\cc\58\d9\e3\aa\db\3f\95\6e\01\57\68\96\e0\3f\93\10\f6\37\b2\3c\a9\3f\60\81\9e\bc\7e\77\81\bf\ea\6a\e1\68\7d\80\a4\3f\03\8d\e3\d1\d7\fd\ee\3f"
    "\ea\95\b2\0c\71\ec\09\40\9c\f9\d5\1c\20\98\f8\bf\d5\ca\84\5f\ea\e7\df\bf\31\ce\df\84\42\04\ef\bf\dc\80\cf\0f\23\04\fe\3f\ba\bd\a4\31\5a\47\a5\3f\cd\e9\b2\98\d8\7c\ac\3f\92\91\b3\b0\a7\1d\ca\bf\ed\99\25\01\6a\ea\f0\3f"
    "\27\88\ba\0f\40\6a\ee\3f\00\00\00\00\00\00\f0\3f\79\75\8e\01\d9\6b\f1\3f")

  (func $transfer (param $x f64) (param $code i32) (param $gamma f64) (result f64)
    (local $p f64)
    (if (i32.eq (local.get $code) (i32.const 8)) (then (return (local.get $x))))
    (if (i32.eq (local.get $code) (i32.const 16)) (then
      (local.set $p (call $power (local.get $x) (f64.const 0.012683313515655966)))
      (return (f64.mul (f64.const 100) (call $power (f64.div
        (f64.max (f64.const 0) (f64.sub (local.get $p) (f64.const 0.8359375)))
        (f64.sub (f64.const 18.8515625) (f64.mul (f64.const 18.6875) (local.get $p)))) (f64.const 6.277394636015326))))))
    (if (i32.eq (local.get $code) (i32.const 18)) (then
      (return (f64.mul (f64.const 10) (if (result f64) (f64.le (local.get $x) (f64.const 0.5))
        (then (f64.div (f64.mul (local.get $x) (local.get $x)) (f64.const 3)))
        (else (f64.div (f64.add (call $exp64 (f64.div (f64.sub (local.get $x) (f64.const 0.55991073))
          (f64.const 0.17883277))) (f64.const 0.28466892)) (f64.const 12))))))))
    (if (i32.eq (local.get $code) (i32.const 13)) (then
      (if (f64.gt (local.get $gamma) (f64.const 0)) (then (return (call $power (local.get $x) (local.get $gamma)))))
      (if (f64.le (local.get $x) (f64.const 0.04045)) (then (return (f64.div (local.get $x) (f64.const 12.92)))))
      (return (call $power (f64.div (f64.add (local.get $x) (f64.const 0.055)) (f64.const 1.055)) (f64.const 2.4)))))
    (if (f64.lt (local.get $x) (f64.const 0.081)) (then (return (f64.div (local.get $x) (f64.const 4.5)))))
    (call $power (f64.div (f64.add (local.get $x) (f64.const 0.099)) (f64.const 1.099)) (f64.const 2.2222222222222223)))

  (func $det3 (param $a i32) (param $b i32) (param $c i32) (result f64)
    (f64.add (f64.add
      (f64.mul (f64.load offset=0 (local.get $a)) (f64.sub
        (f64.mul (f64.load offset=8 (local.get $b)) (f64.load offset=16 (local.get $c)))
        (f64.mul (f64.load offset=16 (local.get $b)) (f64.load offset=8 (local.get $c)))))
      (f64.mul (f64.load offset=8 (local.get $a)) (f64.sub
        (f64.mul (f64.load offset=16 (local.get $b)) (f64.load offset=0 (local.get $c)))
        (f64.mul (f64.load offset=0 (local.get $b)) (f64.load offset=16 (local.get $c))))))
      (f64.mul (f64.load offset=16 (local.get $a)) (f64.sub
        (f64.mul (f64.load offset=0 (local.get $b)) (f64.load offset=8 (local.get $c)))
        (f64.mul (f64.load offset=8 (local.get $b)) (f64.load offset=0 (local.get $c)))))))

  ;; Bradford adaptation from the declared white to D65.
  (func $chrm (param $p i32) (result i32)
    (local $x f64) (local $y f64) (local $det f64) (local $v f64)
    (local $i i32) (local $j i32) (local $q i32)
    (memory.init $adaptation (global.get $pngAdapt) (i32.const 0) (i32.const 240))
    (local.set $q (global.get $pngChromaticity))
    (loop $xy
      (local.set $x (f64.div (f64.convert_i32_u (call $read32be (local.get $p))) (f64.const 100000)))
      (local.set $y (f64.div (f64.convert_i32_u (call $read32be (i32.add (local.get $p) (i32.const 4)))) (f64.const 100000)))
      (f64.store (local.get $q) (f64.div (local.get $x) (local.get $y)))
      (f64.store offset=8 (local.get $q) (f64.const 1))
      (f64.store offset=16 (local.get $q) (f64.div (f64.sub (f64.sub (f64.const 1) (local.get $x)) (local.get $y)) (local.get $y)))
      (local.set $p (i32.add (local.get $p) (i32.const 8)))
      (br_if $xy (i32.lt_u (local.tee $q (i32.add (local.get $q) (i32.const 24))) (i32.add (global.get $pngChromaticity) (i32.const 96)))))
    (local.set $det (call $det3 (i32.add (global.get $pngChromaticity) (i32.const 24)) (i32.add (global.get $pngChromaticity) (i32.const 48)) (i32.add (global.get $pngChromaticity) (i32.const 72))))
    (local.set $v (f64.div (call $det3 (global.get $pngChromaticity) (i32.add (global.get $pngChromaticity) (i32.const 48)) (i32.add (global.get $pngChromaticity) (i32.const 72))) (local.get $det)))
    (if (i32.eqz (i32.and (f64.gt (local.get $v) (f64.const 0)) (f64.lt (local.get $v) (f64.const 8)))) (then (return (i32.const 1))))
    (f64.store (global.get $pngScales) (local.get $v))
    (local.set $v (f64.div (call $det3 (i32.add (global.get $pngChromaticity) (i32.const 24)) (global.get $pngChromaticity) (i32.add (global.get $pngChromaticity) (i32.const 72))) (local.get $det)))
    (if (i32.eqz (i32.and (f64.gt (local.get $v) (f64.const 0)) (f64.lt (local.get $v) (f64.const 8)))) (then (return (i32.const 1))))
    (f64.store (i32.add (global.get $pngScales) (i32.const 8)) (local.get $v))
    (local.set $v (f64.div (call $det3 (i32.add (global.get $pngChromaticity) (i32.const 24)) (i32.add (global.get $pngChromaticity) (i32.const 48)) (global.get $pngChromaticity)) (local.get $det)))
    (if (i32.eqz (i32.and (f64.gt (local.get $v) (f64.const 0)) (f64.lt (local.get $v) (f64.const 8)))) (then (return (i32.const 1))))
    (f64.store (i32.add (global.get $pngScales) (i32.const 16)) (local.get $v))
    (loop $ratios
      (local.set $q (i32.add (global.get $pngAdapt) (i32.mul (local.get $i) (i32.const 3))))
      (local.set $v (f64.div (call $dot3 (local.get $q) (i32.add (global.get $pngAdapt) (i32.const 216))) (call $dot3 (local.get $q) (global.get $pngChromaticity))))
      (if (i32.eqz (i32.and (f64.gt (local.get $v) (f64.const 0)) (f64.lt (local.get $v) (f64.const inf)))) (then (return (i32.const 0))))
      (call $png.pngWhite.f64.store (local.get $i) (local.get $v))
      (br_if $ratios (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 8))) (i32.const 24))))
    (local.set $i (i32.const 0))
    (loop $channels
      (local.set $q (i32.add (i32.add (global.get $pngChromaticity) (i32.const 24)) (i32.mul (local.get $i) (i32.const 3))))
      (f64.store (global.get $pngCone) (f64.mul (call $dot3 (global.get $pngAdapt) (local.get $q)) (f64.load (global.get $pngWhite))))
      (f64.store (i32.add (global.get $pngCone) (i32.const 8)) (f64.mul (call $dot3 (i32.add (global.get $pngAdapt) (i32.const 24)) (local.get $q)) (f64.load (i32.add (global.get $pngWhite) (i32.const 8)))))
      (f64.store (i32.add (global.get $pngCone) (i32.const 16)) (f64.mul (call $dot3 (i32.add (global.get $pngAdapt) (i32.const 48)) (local.get $q)) (f64.load (i32.add (global.get $pngWhite) (i32.const 16)))))
      (f64.store (global.get $pngXYZ) (call $dot3 (i32.add (global.get $pngAdapt) (i32.const 72)) (global.get $pngCone)))
      (f64.store (i32.add (global.get $pngXYZ) (i32.const 8)) (call $dot3 (i32.add (global.get $pngAdapt) (i32.const 96)) (global.get $pngCone)))
      (f64.store (i32.add (global.get $pngXYZ) (i32.const 16)) (call $dot3 (i32.add (global.get $pngAdapt) (i32.const 120)) (global.get $pngCone)))
      (call $png.pngPrimaries.f64.store (local.get $i) (f64.mul (call $png.pngScales.f64.load (local.get $i)) (call $dot3 (i32.add (global.get $pngAdapt) (i32.const 144)) (global.get $pngXYZ))))
      (call $png.pngPrimaries.f64.store.24 (local.get $i) (f64.mul (call $png.pngScales.f64.load (local.get $i)) (call $dot3 (i32.add (global.get $pngAdapt) (i32.const 168)) (global.get $pngXYZ))))
      (call $png.pngPrimaries.f64.store.48 (local.get $i) (f64.mul (call $png.pngScales.f64.load (local.get $i)) (call $dot3 (i32.add (global.get $pngAdapt) (i32.const 192)) (global.get $pngXYZ))))
      (br_if $channels (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 8))) (i32.const 24))))
    (i32.const 1))

  ;; Return -1 for unsupported metadata, zero for SDR, or the HDR shoulder.
  (func $pngColor (export "pngColor") (param $cicp i32) (param $gama i32) (param $chrm i32)
    (param $peak i32) (param $master i32) (result f32)
    (local $matrix i32) (local $code i32) (local $limited i32) (local $gamma f64)
    (local $i i32) (local $c i32) (local $p i32) (local $v f64) (local $white i32)
    (local.set $code (i32.const 13))
    (if (local.get $cicp) (then
      (if (i32.gt_u (i32.load16_u offset=2 (local.get $cicp)) (i32.const 256)) (then (return (f32.const -1))))
      (if (i32.load8_u offset=2 (local.get $cicp)) (then (return (f32.const -1))))
      (local.set $limited (i32.eqz (i32.load8_u offset=3 (local.get $cicp))))
      (local.set $matrix (i32.load8_u (local.get $cicp)))
      (if (i32.eq (local.get $matrix) (i32.const 1))
        (then (local.set $matrix (i32.const 0)))
        (else (if (i32.eq (local.get $matrix) (i32.const 9))
          (then (local.set $matrix (i32.const 72)))
          (else (if (i32.ne (local.get $matrix) (i32.const 12)) (then (return (f32.const -1))))
            (local.set $matrix (i32.const 144))))))
      (local.set $code (i32.load8_u offset=1 (local.get $cicp)))
      (if (i32.or (i32.gt_u (local.get $code) (i32.const 18))
        (i32.eqz (i32.and (i32.shl (i32.const 1) (local.get $code)) (i32.const 0x5e102)))) (then (return (f32.const -1))))))
    (memory.init $primaries (global.get $pngPrimaries) (local.get $matrix) (i32.const 72))
    (if (local.get $gama) (then
      (local.set $gama (call $read32be (local.get $gama)))
      (if (local.get $gama) (then (local.set $gamma (f64.div (f64.const 100000) (f64.convert_i32_u (local.get $gama))))))))
    (if (local.get $chrm) (then (if (i32.eqz (call $chrm (local.get $chrm))) (then (return (f32.const -1))))))
    (loop $samples
      (local.set $v (f64.div (f64.convert_i32_u (local.get $i)) (f64.const 255)))
      (if (local.get $limited) (then
        (local.set $v (call $unit (f64.div (f64.sub (f64.convert_i32_u (local.get $i)) (f64.const 16)) (f64.const 219))))))
      (local.set $v (call $transfer (local.get $v) (local.get $code) (local.get $gamma)))
      (local.set $p (i32.shl (local.get $i) (i32.const 4)))
      (call $png.pngRed.f32.store (local.get $p) (f32.demote_f64 (f64.mul (local.get $v) (f64.load (global.get $pngPrimaries)))))
      (call $png.pngRed.f32.store.4 (local.get $p) (f32.demote_f64 (f64.mul (local.get $v) (f64.load (i32.add (global.get $pngPrimaries) (i32.const 24))))))
      (call $png.pngRed.f32.store.8 (local.get $p) (f32.demote_f64 (f64.mul (local.get $v) (f64.load (i32.add (global.get $pngPrimaries) (i32.const 48))))))
      (call $png.pngGreen.f32.store (local.get $p) (f32.demote_f64 (f64.mul (local.get $v) (f64.load (i32.add (global.get $pngPrimaries) (i32.const 8))))))
      (call $png.pngGreen.f32.store.4 (local.get $p) (f32.demote_f64 (f64.mul (local.get $v) (f64.load (i32.add (global.get $pngPrimaries) (i32.const 32))))))
      (call $png.pngGreen.f32.store.8 (local.get $p) (f32.demote_f64 (f64.mul (local.get $v) (f64.load (i32.add (global.get $pngPrimaries) (i32.const 56))))))
      (call $png.pngBlue.f32.store (local.get $p) (f32.demote_f64 (f64.mul (local.get $v) (f64.load (i32.add (global.get $pngPrimaries) (i32.const 16))))))
      (call $png.pngBlue.f32.store.4 (local.get $p) (f32.demote_f64 (f64.mul (local.get $v) (f64.load (i32.add (global.get $pngPrimaries) (i32.const 40))))))
      (call $png.pngBlue.f32.store.8 (local.get $p) (f32.demote_f64 (f64.mul (local.get $v) (f64.load (i32.add (global.get $pngPrimaries) (i32.const 64))))))
      (br_if $samples (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (i32.const 256))))
    (call $gammaInit)
    (if (i32.eqz (i32.or (i32.eq (local.get $code) (i32.const 16)) (i32.eq (local.get $code) (i32.const 18))))
      (then (return (f32.const 0))))
    (local.set $white (select (i32.const 100000000) (i32.const 10000000) (i32.eq (local.get $code) (i32.const 16))))
    (if (local.get $master) (then
      (local.set $master (call $read32be (i32.add (local.get $master) (i32.const 16))))
      (if (i32.le_u (i32.sub (local.get $master) (i32.const 1000000)) (i32.const 99000000))
        (then (local.set $white (local.get $master))))))
    (if (local.get $peak) (then
      (local.set $peak (call $read32be (local.get $peak)))
      (if (i32.le_u (i32.sub (local.get $peak) (i32.const 1000000)) (i32.const 99000000))
        (then (local.set $white (local.get $peak))))))
    (f32.demote_f64 (f64.add (f64.const 1) (f64.div (f64.const 1000000) (f64.convert_i32_u (local.get $white))))))

  ;; Inspect colour records before asking the host for an RGBA buffer.
  ;; This keeps JPEG coefficients live for direct transcodes. Modes:
  ;; 0 no transform, 1 CMYK, 2 ICC profile, 3 prepared transfer tables.
  (func $profilePlan (param $hdr i32) (param $cmyk i32) (param $icc i32)
    (param $srgb i32) (param $cicp i32) (param $gamma i32) (param $chrm i32)
    (param $peak i32) (param $master i32) (result i32 f32)
    (local $scale f32) (local $code i32)
    (if (i32.and (i32.ne (local.get $cicp) (i32.const 0)) (i32.eqz (local.get $cmyk))) (then
      (call $pngSpan (local.get $cicp) (i32.const 4))
      (local.set $code (i32.load8_u offset=1 (local.get $cicp)))
      (if (i32.or (i32.eqz (local.get $hdr))
        (i32.or (i32.eq (local.get $code) (i32.const 16)) (i32.eq (local.get $code) (i32.const 18)))) (then
        (local.set $scale (call $pngColor (local.get $cicp) (i32.const 0) (i32.const 0)
          (local.get $peak) (local.get $master)))
        (if (f32.ge (local.get $scale) (f32.const 0)) (then (return (i32.const 3) (local.get $scale))))))))
    (if (local.get $hdr) (then (return (i32.const 0) (f32.const 0))))
    (if (local.get $icc) (then (return (i32.const 2) (f32.const 0))))
    (if (local.get $cmyk) (then (return (i32.const 1) (f32.const 0))))
    (if (i32.or (local.get $srgb) (i32.eqz (i32.or (local.get $gamma) (local.get $chrm))))
      (then (return (i32.const 0) (f32.const 0))))
    (local.set $scale (call $pngColor (i32.const 0) (local.get $gamma) (local.get $chrm)
      (local.get $peak) (local.get $master)))
    (select (i32.const 3) (i32.const 0) (f32.ge (local.get $scale) (f32.const 0))) (local.get $scale))

  (func $profileApply (param $mode i32) (param $bytes i32) (param $scale f32)
    (if (i32.eq (local.get $mode) (i32.const 1))
      (then (call $cmyk (local.get $bytes)))
      (else (call $icc (local.get $bytes) (local.get $scale)))))

  ;; Request only the spans consumed by this transform. An invalid ICC
  ;; profile requests a retry with the original samples and fallback fields.
  (global $cmMode (mut i32) (i32.const 0))
  (global $cmScale (mut f32) (f32.const 0))
  (global $cmLength (mut i32) (i32.const 0))
  (global $cmCmyk (mut i32) (i32.const 0))
  (func $colorPlan (export "colorPlan") (param $bytes i32) (param $length i32)
    (param $cmyk i32) (param $cicp i32) (param $srgb i32) (param $chrm i32)
    (param $gamma i32) (param $master i32) (param $peak i32) (result f64)
    (local $hdr i32)
    (local.set $hdr (i32.eqz (local.get $bytes)))
    (if (i32.and (local.get $hdr) (i32.eqz (local.get $cicp))) (then (return (f64.const 0))))
    (if (i32.gt_u (local.get $length) (i32.const 1048576)) (then (local.set $length (i32.const 0))))
    (call $profilePlan (local.get $hdr) (local.get $cmyk) (local.get $length)
      (local.get $srgb) (local.get $cicp) (local.get $gamma) (local.get $chrm)
      (local.get $peak) (local.get $master))
    (global.set $cmScale) (global.set $cmMode)
    (if (local.get $hdr) (then (return (f64.promote_f32 (global.get $cmScale)))))
    (if (i32.eqz (global.get $cmMode)) (then (return (f64.const 0))))
    (global.set $cmCmyk (local.get $cmyk))
    (global.set $cmLength (select (local.get $length) (i32.const 0) (i32.eq (global.get $cmMode) (i32.const 2))))
    (select (f64.const 2) (f64.const 1) (global.get $cmLength)))

  ;; Standalone callers expect the plan to open its own storage.
  (func (export "colorOpen") (param $bytes i32) (param i32 i32 i32 i32 i32 i32 i32 i32) (result f64)
    (local $op f64)
    (local.set $op (call $colorPlan (local.get $bytes) (local.get 1) (local.get 2) (local.get 3)
      (local.get 4) (local.get 5) (local.get 6) (local.get 7) (local.get 8)))
    (if (local.get $bytes) (then
      (if (f64.ne (local.get $op) (f64.const 0)) (then
        (call $prepare (i32.add (local.get $bytes) (global.get $cmLength)))))))
    (local.get $op))

  (func (export "colorRun") (param $bytes i32) (param $size i32) (result i32)
    (if (local.get $size) (then
      (return (call $iccProfile (i32.add (global.get $input) (local.get $bytes))
        (local.get $size) (local.get $bytes) (global.get $cmCmyk)))))
    (call $profileApply (global.get $cmMode) (local.get $bytes) (global.get $cmScale))
    (i32.const 1))

  ;; Metadata is supplied as opaque byte strings. Only expose a writable
  ;; span for a recognised slot with the exact wire length.
  (func (export "colorSlot") (param $slot i32) (param $n i32) (result i32)
    (if (i32.eqz (local.get $slot)) (then
      (return (select (global.get $pngCicpBytes) (i32.const 0) (i32.eq (local.get $n) (i32.const 4))))))
    (if (i32.eq (local.get $slot) (i32.const 1)) (then (return (i32.const -1))))
    (if (i32.eq (local.get $slot) (i32.const 2)) (then
      (return (select (global.get $pngChrmBytes) (i32.const 0) (i32.eq (local.get $n) (i32.const 32))))))
    (if (i32.eq (local.get $slot) (i32.const 3)) (then
      (return (select (global.get $pngGammaBytes) (i32.const 0) (i32.eq (local.get $n) (i32.const 4))))))
    (if (i32.eq (local.get $slot) (i32.const 4)) (then
      (return (select (global.get $pngMasterBytes) (i32.const 0) (i32.eq (local.get $n) (i32.const 24))))))
    (select (global.get $pngLightBytes) (i32.const 0)
      (i32.and (i32.eq (local.get $slot) (i32.const 5)) (i32.eq (local.get $n) (i32.const 8)))))

  (func $colorNeeded (export "colorNeeded") (param $mapped i32) (param $fields i32)
    (param $cmyk i32) (param $profile i32) (result i32)
    (i32.and (i32.eqz (local.get $mapped))
      (i32.ne (i32.or (local.get $fields) (i32.or (local.get $cmyk) (local.get $profile))) (i32.const 0))))
