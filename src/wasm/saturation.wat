  ;; Decode the 256 sRGB levels once per tile. The shared output table
  ;; encodes linear samples back to sRGB without touching the alpha byte.
  (func $saturationInit
    (local $i i32) (local $v f64)
    (call $gammaInit)
    (loop $levels
      (local.set $v (f64.div (f64.convert_i32_u (local.get $i)) (f64.const 255)))
      (f32.store (call $addr (global.get $saturationLinear) (local.get $i))
        (f32.demote_f64 (if (result f64) (i32.le_u (local.get $i) (i32.const 10))
          (then (f64.div (local.get $v) (f64.const 12.92)))
          (else (call $power (f64.div (f64.add (local.get $v) (f64.const 0.055))
            (f64.const 1.055)) (f64.const 2.4))))))
      (br_if $levels (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (i32.const 256)))))

  (func $saturationSample (param $code i32) (result f32)
    (f32.load (call $addr (global.get $saturationLinear) (local.get $code))))

  ;; Below unity, interpolate toward relative luminance in linear light.
  (func $desaturate (param $r f32) (param $g f32) (param $b f32) (param $s f32) (result v128)
    (local $y f32) (local $rgb v128)
    (local.set $y (f32.add (f32.mul (local.get $r) (f32.const 0.2126))
      (f32.add (f32.mul (local.get $g) (f32.const 0.7152)) (f32.mul (local.get $b) (f32.const 0.0722)))))
    (local.set $rgb (f32x4.replace_lane 2 (f32x4.replace_lane 1
      (f32x4.splat (local.get $r)) (local.get $g)) (local.get $b)))
    (f32x4.add (f32x4.splat (local.get $y)) (f32x4.mul (f32x4.splat (local.get $s))
      (f32x4.sub (local.get $rgb) (f32x4.splat (local.get $y))))))

  ;; The first stage of Oklab takes cube roots of three positive cone
  ;; responses. Divide their biased binary exponents by three for an
  ;; initial estimate, then refine all lanes with Newton's method.
  (func $coneRoots (param $r f32) (param $g f32) (param $b f32) (result v128)
    (local $v v128) (local $x v128) (local $n i32)
    (local.set $v (f32x4.add
      (f32x4.mul (f32x4.splat (local.get $r)) (v128.const f32x4 0.4122214708 0.2119034982 0.0883024619 0))
      (f32x4.add
        (f32x4.mul (f32x4.splat (local.get $g)) (v128.const f32x4 0.5363325363 0.6806995451 0.2817188376 0))
        (f32x4.mul (f32x4.splat (local.get $b)) (v128.const f32x4 0.0514459929 0.1073969566 0.6299787005 0)))))
    (local.set $x (i32x4.trunc_sat_f32x4_s (f32x4.add (f32x4.splat (f32.const 710235477))
      (f32x4.mul (f32x4.convert_i32x4_s (local.get $v)) (f32x4.splat (f32.const 0.3333333333))))))
    (loop $refine
      (local.set $x (f32x4.div (f32x4.add (f32x4.add (local.get $x) (local.get $x))
        (f32x4.div (local.get $v) (f32x4.mul (local.get $x) (local.get $x)))) (f32x4.splat (f32.const 3))))
      (br_if $refine (i32.lt_u (local.tee $n (i32.add (local.get $n) (i32.const 1))) (i32.const 3))))
    (local.get $x))

  ;; Scaling the displacement from neutral in cube-root LMS is equivalent
  ;; to scaling both Oklab chroma coordinates at fixed lightness and hue.
  (func $chromaRgb (param $light v128) (param $delta v128) (param $scale f32) (result v128)
    (local $v v128)
    (local.set $v (f32x4.add (local.get $light) (f32x4.mul (local.get $delta) (f32x4.splat (local.get $scale)))))
    (local.set $v (f32x4.mul (local.get $v) (f32x4.mul (local.get $v) (local.get $v))))
    (f32x4.add
      (f32x4.mul (f32x4.splat (f32x4.extract_lane 0 (local.get $v))) (v128.const f32x4 4.0767416621 -1.2684380046 -0.0041960863 0))
      (f32x4.add
        (f32x4.mul (f32x4.splat (f32x4.extract_lane 1 (local.get $v))) (v128.const f32x4 -3.3077115913 2.6097574011 -0.7034186147 0))
        (f32x4.mul (f32x4.splat (f32x4.extract_lane 2 (local.get $v))) (v128.const f32x4 0.2309699292 -0.3413193965 1.707614701 0)))))

  (func $boostChroma (param $roots v128) (param $s f64) (result v128)
    (local $light v128) (local $delta v128) (local $abs v128) (local $rgb v128)
    (local $lo f32) (local $hi f32) (local $mid f32) (local $n i32)
    (local $x f64) (local $t f64)
    (local.set $light (f32x4.splat (f32.add
      (f32.mul (f32x4.extract_lane 0 (local.get $roots)) (f32.const 0.2104542553))
      (f32.sub (f32.mul (f32x4.extract_lane 1 (local.get $roots)) (f32.const 0.793617785))
        (f32.mul (f32x4.extract_lane 2 (local.get $roots)) (f32.const 0.0040720468))))))
    (local.set $delta (f32x4.sub (local.get $roots) (local.get $light)))
    ;; Find the sRGB gamut boundary along this ray. All three roots
    ;; must stay in [0,1], which bounds the interval for bisection.
    (local.set $abs (f32x4.abs (local.get $delta)))
    (local.set $lo (f32.const 1))
    (local.set $hi (f32.div (f32.const 1) (f32.max (f32x4.extract_lane 0 (local.get $abs))
      (f32.max (f32x4.extract_lane 1 (local.get $abs)) (f32x4.extract_lane 2 (local.get $abs))))))
    (loop $boundary
      (local.set $mid (f32.mul (f32.const 0.5) (f32.add (local.get $lo) (local.get $hi))))
      (local.set $rgb (call $chromaRgb (local.get $light) (local.get $delta) (local.get $mid)))
      (if (v128.any_true (v128.or (f32x4.lt (local.get $rgb) (v128.const i32x4 0 0 0 0))
          (f32x4.gt (local.get $rgb) (f32x4.splat (f32.const 1)))))
        (then (local.set $hi (local.get $mid))) (else (local.set $lo (local.get $mid))))
      (br_if $boundary (i32.lt_u (local.tee $n (i32.add (local.get $n) (i32.const 1))) (i32.const 14))))
    ;; Approximate the measured boost curve in fractions of available
    ;; chroma. Beyond 2.5 the extra boost approaches the gamut boundary.
    (local.set $x (f64.div (f64.const 1) (f64.promote_f32 (local.get $lo))))
    (local.set $t (f64.sub (f64.const 1) (call $power (f64.sub (f64.const 1) (local.get $x))
      (f64.min (f64.const 4) (f64.sub (f64.mul (f64.const 2) (local.get $s)) (f64.const 1))))))
    (if (f64.gt (local.get $s) (f64.const 2.5)) (then
      (local.set $t (f64.min (f64.const 1) (f64.add (local.get $t)
        (f64.mul (f64.sub (local.get $s) (f64.const 2.5))
          (f64.add (f64.const 0.45) (f64.mul (f64.const 0.7) (f64.sqrt (local.get $x))))))))))
    (call $chromaRgb (local.get $light) (local.get $delta)
      (f32.mul (local.get $lo) (f32.demote_f64 (local.get $t)))))

  (func $saturate (param $count i32) (param $s f64)
    (local $p i32) (local $r i32) (local $g i32) (local $b i32)
    (local $red f32) (local $green f32) (local $blue f32) (local $rgb v128)
    (call $rgbaSpan (global.get $input) (local.get $count))
    (call $saturationInit)
    (local.set $p (global.get $input))
    (loop $pixel
      (local.set $r (i32.load8_u (local.get $p)))
      (local.set $g (i32.load8_u offset=1 (local.get $p)))
      (local.set $b (i32.load8_u offset=2 (local.get $p)))
      ;; Neutral pixels have no hue to amplify.
      (if (i32.or (i32.ne (local.get $r) (local.get $g)) (i32.ne (local.get $g) (local.get $b))) (then
        (local.set $red (call $saturationSample (local.get $r)))
        (local.set $green (call $saturationSample (local.get $g)))
        (local.set $blue (call $saturationSample (local.get $b)))
        (local.set $rgb (if (result v128) (f64.lt (local.get $s) (f64.const 1))
          (then (call $desaturate (local.get $red) (local.get $green) (local.get $blue) (f32.demote_f64 (local.get $s))))
          (else (call $boostChroma (call $coneRoots (local.get $red) (local.get $green) (local.get $blue)) (local.get $s)))))
        (call $storeRgb (local.get $p) (local.get $rgb) (f32.const 0))))
      (local.set $p (i32.add (local.get $p) (i32.const 4)))
      (br_if $pixel (local.tee $count (i32.sub (local.get $count) (i32.const 1))))))
