  (func $minU (param $a i32) (param $b i32) (result i32)
    (select (local.get $a) (local.get $b) (i32.lt_u (local.get $a) (local.get $b))))
  (func $maxU (param $a i32) (param $b i32) (result i32)
    (select (local.get $a) (local.get $b) (i32.gt_u (local.get $a) (local.get $b))))
  (func $ceilDiv (param $n i32) (param $d i32) (result i32)
    (i32.add (i32.div_u (i32.sub (local.get $n) (i32.const 1)) (local.get $d)) (i32.const 1)))
  ;; Dimensions have already passed the per-axis limit. Products of
  ;; intermediate cover dimensions can exceed 32 bits.
  (func $largeRaster (export "largeRaster") (param $w i32) (param $h i32) (result i32)
    (i64.gt_u (i64.mul (i64.extend_i32_u (local.get $w)) (i64.extend_i32_u (local.get $h))) (i64.const 4194304)))

  ;; -2 empty, -1 beyond input bounds, 0 inline, 1 canvas, 2 bands.
  (func $rasterClass (export "rasterClass") (param $w i32) (param $h i32) (result i32)
    (local $area i32)
    (if (i32.or (i32.eqz (local.get $w)) (i32.eqz (local.get $h))) (then (return (i32.const -2))))
    (if (i32.or (i32.gt_u (local.get $w) (i32.const 16384)) (i32.gt_u (local.get $h) (i32.const 16384)))
      (then (return (i32.const -1))))
    (local.set $area (i32.mul (local.get $w) (local.get $h)))
    (if (i32.gt_u (local.get $area) (i32.const 200000000)) (then (return (i32.const -1))))
    (i32.add (call $largeRaster (local.get $w) (local.get $h))
      (i32.gt_u (local.get $area) (i32.const 16777216))))

  ;; Fit and crop without disturbing an in-progress decoder's header.
  (func $fitPlan (export "fitPlan") (param $w i32) (param $h i32) (param $tw i32) (param $th i32)
    (param $crop i32) (param $limit i32) (param $gx f64) (param $gy f64)
    (result i32 i32 i32 i32 i32 i32)
    (local $saved v128) (local $tail i64)
    (if (i32.and (i32.eq (local.get $limit) (i32.const 4))
      (i32.and (i32.ne (local.get $tw) (i32.const 0)) (i32.ne (local.get $th) (i32.const 0))))
      (then (return (local.get $tw) (local.get $th) (local.get $tw) (local.get $th) (i32.const 0) (i32.const 0))))
    (local.set $saved (v128.load (global.get $resizeFit)))
    (local.set $tail (i64.load (i32.add (global.get $resizeFit) (i32.const 16))))
    (call $fitImage (global.get $resizeFit) (local.get $w) (local.get $h) (local.get $tw) (local.get $th)
      (local.get $crop) (local.get $limit) (local.get $gx) (local.get $gy))
    (i32.load (global.get $resizeFit)) (i32.load (i32.add (global.get $resizeFit) (i32.const 4)))
    (i32.load (i32.add (global.get $resizeFit) (i32.const 8))) (i32.load (i32.add (global.get $resizeFit) (i32.const 12)))
    (i32.load (i32.add (global.get $resizeFit) (i32.const 16))) (i32.load (i32.add (global.get $resizeFit) (i32.const 20)))
    (v128.store (global.get $resizeFit) (local.get $saved))
    (i64.store (i32.add (global.get $resizeFit) (i32.const 16)) (local.get $tail)))

  ;; Stage 48 source rows only, even for a 16 Mi-pixel canvas.
  (func $sampleCenter (param $i i32) (param $size i32) (result i32)
    (i32.div_u (i32.mul (i32.add (i32.shl (local.get $i) (i32.const 1)) (i32.const 1))
      (local.get $size)) (i32.const 96)))
  (func $sampleRow (param $y i32) (param $w i32)
    (local $x i32) (local $p i32)
    (local.set $p (i32.add (global.get $input) (i32.mul (local.get $y) (i32.const 192))))
    (call $requireSpan (local.get $p) (i32.const 192) (call $mainLimit))
    (call $requireSpan (i32.const 41984) (call $rgbaRowBytes (local.get $w)) (call $mainLimit))
    (loop $sample
      (i32.store (call $addr (local.get $p) (local.get $x)) (i32.load offset=41984
        (i32.shl (call $sampleCenter (local.get $x) (local.get $w)) (i32.const 2))))
      (br_if $sample (i32.lt_u (local.tee $x (i32.add (local.get $x) (i32.const 1))) (i32.const 48)))))

  (func $resizePlan (param $w i32) (param $h i32) (param $sw i32) (param $sh i32)
    (param $ow i32) (param $oh i32) (param $squeeze i32)
    (result i32 i32 i32 i32)
    (local $large i32) (local $useLanczos i32)
    (local.set $large (i32.or (call $largeRaster (local.get $w) (local.get $h))
      (call $largeRaster (local.get $ow) (local.get $oh))))
    ;; Mixed-axis scaling shrinks first so the intermediate fits either buffer.
    (if (local.get $squeeze) (then
      (if (i32.or
        (i32.and (i32.lt_u (local.get $ow) (local.get $w)) (i32.gt_u (local.get $oh) (local.get $h)))
        (i32.and (i32.lt_u (local.get $oh) (local.get $h)) (i32.gt_u (local.get $ow) (local.get $w))))
        (then (return (local.get $large) (i32.const 0) (call $minU (local.get $w) (local.get $ow))
          (call $minU (local.get $h) (local.get $oh)))))))
    ;; Radius-three filtering covers at most twelve samples per axis.
    (block $done
      (br_if $done (local.get $large))
      (br_if $done (i32.lt_u (call $minU (local.get $w) (local.get $h)) (i32.const 12)))
      (br_if $done (i32.or (i32.gt_u (local.get $sw) (local.get $w)) (i32.gt_u (local.get $sh) (local.get $h))))
      (br_if $done (i32.and (i32.eq (local.get $sw) (local.get $w)) (i32.eq (local.get $sh) (local.get $h))))
      (br_if $done (i32.lt_u (i32.shl (local.get $sw) (i32.const 1)) (local.get $w)))
      (br_if $done (i32.lt_u (i32.shl (local.get $sh) (i32.const 1)) (local.get $h)))
      (local.set $useLanczos (i32.const 1)))
    (local.get $large) (local.get $useLanczos) (i32.const 0) (i32.const 0))

  (func $cropOffsets (param $w i32) (param $h i32)
    (param $sw i32) (param $sh i32) (param $ow i32) (param $oh i32)
    (param $ox i32) (param $oy i32) (param $auto i32) (param $align i32)
    (result i32 i32)
    (if (local.get $auto) (then
      (if (i32.gt_u (local.get $sw) (local.get $ow)) (then
        (local.set $ox (i32.shl (call $smartOffset (local.get $w) (local.get $h)
          (i32.const 0) (local.get $sw) (local.get $ow)) (i32.const 1)))))
      (if (i32.gt_u (local.get $sh) (local.get $oh)) (then
        (local.set $oy (i32.shl (call $smartOffset (local.get $w) (local.get $h)
          (i32.const 1) (local.get $sh) (local.get $oh)) (i32.const 1)))))))
    (if (local.get $align) (then
      (local.set $ox (i32.and (i32.add (local.get $ox) (i32.const 1)) (i32.const -2)))
      (local.set $oy (i32.and (i32.add (local.get $oy) (i32.const 1)) (i32.const -2)))))
    (local.get $ox) (local.get $oy))

  ;; Keep the planner log beyond live pixels. Mixed-axis scaling writes
  ;; its final result back into the source slot after the first pass.
  (func $resizeStorage (export "resizeStorage") (param $src i32) (param $out i32) (param $mw i32) (param $mh i32) (result i32)
    (local $dst i32)
    (if (local.get $mw) (then
      (local.set $src (call $maxU (local.get $src) (local.get $out)))
      (local.set $out (call $mmBytes (call $mmBytes (local.get $mw) (local.get $mh)) (i32.const 4)))))
    (call $mmBegin (i32.add (global.get $input) (call $mmAlign (local.get $src))))
    (local.set $dst (call $mmPlan (local.get $out) (i32.const 0) (i32.const 1)))
    (drop (call $mmCommit))
    (local.get $dst))

  (func $sampleCanvas (export "sampleCanvas") (param $source i32) (param $dst i32) (param $w i32) (param $h i32)
    (param $sw i32) (param $sh i32) (param $ow i32) (param $oh i32)
    (param $ox i32) (param $oy i32) (param $useLanczos i32) (param $mw i32) (param $mh i32)
    (result i32) (local $bytes i32)
    (if (local.get $useLanczos) (then
      ;; Column windows, twelve vertical coefficients and one f32x4 row.
      (local.set $bytes (i32.add (i32.mul (local.get $ow) (i32.const 52))
        (i32.add (i32.const 48) (i32.shl (local.get $w) (i32.const 4)))))
      (if (i32.gt_u (local.get $bytes) (global.get $memoryLimit)) (then unreachable))
      (call $lanczosFrom (local.get $source) (local.get $dst) (local.get $w) (local.get $h) (local.get $sw) (local.get $sh)
        (local.get $ow) (local.get $oh) (local.get $ox) (local.get $oy)
        (call $mmAlloc (i32.add (local.get $bytes) (i32.const 64))))
      (return (local.get $dst))))
    ;; Preserve the same trailing vector padding for the other filters.
    (drop (call $mmAlloc (i32.const 64)))
    (if (local.get $mw) (then
      (call $area (local.get $dst) (local.get $w) (local.get $h) (local.get $mw) (local.get $mh)
        (local.get $mw) (local.get $mh) (i32.const 0) (i32.const 0))
      (call $resizeFrom (local.get $dst) (global.get $input) (local.get $mw) (local.get $mh)
        (local.get $sw) (local.get $sh) (local.get $ow) (local.get $oh) (local.get $ox) (local.get $oy))
      (return (global.get $input))))
    (if (i32.or (i32.lt_u (local.get $sw) (local.get $w)) (i32.lt_u (local.get $sh) (local.get $h)))
      (then (call $area (local.get $dst) (local.get $w) (local.get $h) (local.get $sw) (local.get $sh)
        (local.get $ow) (local.get $oh) (local.get $ox) (local.get $oy)))
      (else (call $resize (local.get $dst) (local.get $w) (local.get $h) (local.get $sw) (local.get $sh)
        (local.get $ow) (local.get $oh) (local.get $ox) (local.get $oy))))
    (local.get $dst))

  ;; Execute all effects on one staged tile. Box filtering may alternate
  ;; between the input and output, so normalize only before a second filter.
  (func $paintTile (param $w i32) (param $h i32)
    (param $gamma f64) (param $brightness f64) (param $contrast f64) (param $saturation f64)
    (param $radius i32) (param $amount f64) (param $sigma f64) (param $threshold f32)
    (result i32) (local $n i32) (local $p i32) (local $extra i32)
    (local.set $p (global.get $input))
    (local.set $n (i32.mul (local.get $w) (local.get $h)))
    (if (i32.and (f64.ne (local.get $gamma) (f64.const 1)) (f64.ne (local.get $gamma) (f64.const 0)))
      (then (call $applyGamma (local.get $n) (local.get $gamma))))
    (if (i32.or (f64.ne (local.get $brightness) (f64.const 1))
        (i32.or (f64.ne (local.get $contrast) (f64.const 1)) (f64.ne (local.get $saturation) (f64.const 1))))
      (then (call $adjustColor (local.get $n) (local.get $brightness) (local.get $contrast) (local.get $saturation))))
    (if (i32.eqz (i32.or (local.get $radius) (f64.gt (local.get $amount) (f64.const 0))))
      (then (return (local.get $p))))
    (local.set $n (i32.shl (local.get $n) (i32.const 2)))
    (local.set $extra (i32.shl (local.get $w) (i32.const 4)))
    (if (f64.gt (local.get $sigma) (f64.const 0)) (then
      (local.set $extra (call $maxU (local.get $extra) (local.get $n)))))
    (call $mmReserve (i32.add (local.get $p) (i32.const 64))
      (i32.add (i32.shl (local.get $n) (i32.const 1)) (local.get $extra)))
    (if (local.get $radius) (then
      (local.set $p (call $boxFilter (local.get $w) (local.get $h) (local.get $radius) (f32.const 0)))))
    (if (f64.eq (local.get $amount) (f64.const 0)) (then (return (local.get $p))))
    (if (i32.ne (local.get $p) (global.get $input))
      (then
        (memory.copy (call $copySpan (global.get $input) (local.get $p) (local.get $n) (call $mainLimit) (call $mainLimit)))))
    (if (result i32) (f64.gt (local.get $sigma) (f64.const 0))
      (then (call $blurImage (local.get $w) (local.get $h) (local.get $sigma)
        (f32.demote_f64 (local.get $amount)) (local.get $threshold)))
      (else (call $boxFilter (local.get $w) (local.get $h) (i32.const 1) (f32.demote_f64 (local.get $amount))))))

  (func $previewSize (param $w i32) (param $h i32) (result i32 i32)
    (local $scale f64)
    (local.set $scale (f64.sqrt (f64.div (f64.const 16777216)
      (f64.convert_i32_u (i32.mul (local.get $w) (local.get $h))))))
    (call $maxU (i32.const 1) (i32.trunc_f64_u (f64.mul (local.get $scale) (f64.convert_i32_u (local.get $w)))))
    (call $maxU (i32.const 1) (i32.trunc_f64_u (f64.mul (local.get $scale) (f64.convert_i32_u (local.get $h))))))

  ;; Coordinates are in half pixels. A narrow cover crop can have a
  ;; scaled dimension much larger than its visible rectangle.
  (func $rowWindow (param $h i32) (param $sh i32)
    (param $offset i32) (param $area i32) (result i32 i32)
    (local $first i32) (local $d f64)
    (local.set $d (f64.convert_i32_u (i32.shl (local.get $sh) (i32.const 1))))
    (if (local.get $area) (then
      (return
        (i32.trunc_f64_u (f64.div (f64.mul (f64.convert_i32_u (local.get $offset))
          (f64.convert_i32_u (local.get $h))) (local.get $d)))
        (i32.trunc_f64_u (f64.ceil (f64.div (f64.mul (f64.convert_i32_u (i32.add (local.get $offset) (i32.const 2)))
          (f64.convert_i32_u (local.get $h))) (local.get $d)))))))
    (local.set $first (i32.trunc_sat_f64_u (f64.sub (f64.div
      (f64.mul (f64.convert_i32_u (i32.add (local.get $offset) (i32.const 1)))
        (f64.convert_i32_u (local.get $h))) (local.get $d)) (f64.const 0.5))))
    (local.get $first) (call $minU (local.get $h) (i32.add (local.get $first) (i32.const 2))))

  ;; The host supplies rows from an external canvas. Account for one
  ;; neighbour on either side of every strip before requesting bytes.
  (func $stripHeight (param $w i32) (param $h i32) (param $sh i32) (result i32)
    (if (i32.and (call $largeRaster (local.get $w) (local.get $h))
      (i32.gt_u (i32.mul (i32.add (call $ceilDiv (local.get $h) (local.get $sh)) (i32.const 3))
        (local.get $w)) (i32.const 8388608))) (then (return (i32.const 0))))
    (call $maxU (i32.const 1) (call $minU (i32.const 64)
      (i32.trunc_sat_f64_u (f64.div (f64.mul (f64.const 524288) (f64.convert_i32_u (local.get $sh)))
        (f64.convert_i32_u (i32.mul (local.get $w) (local.get $h))))))))

  (func $stripWindow (param $h i32) (param $sh i32)
    (param $offset i32) (param $rows i32) (result i32 i32)
    (local $d f64) (local $a f64) (local $b f64)
    (local.set $d (f64.convert_i32_u (i32.shl (local.get $sh) (i32.const 1))))
    (local.set $a (f64.div (f64.mul (f64.convert_i32_u (local.get $offset)) (f64.convert_i32_u (local.get $h))) (local.get $d)))
    (local.set $b (f64.div (f64.mul (f64.convert_i32_u (i32.add (local.get $offset)
      (i32.shl (local.get $rows) (i32.const 1)))) (f64.convert_i32_u (local.get $h))) (local.get $d)))
    (i32.trunc_sat_f64_u (f64.sub (local.get $a) (f64.const 1)))
    (call $minU (local.get $h) (i32.add (i32.trunc_f64_u (f64.ceil (local.get $b))) (i32.const 1))))

  (func $sampleStrip (param $base i32) (param $start i32) (param $dst i32) (param $w i32) (param $h i32)
    (param $sw i32) (param $sh i32) (param $ow i32) (param $oh i32) (param $ox i32) (param $oy i32)
    (local $src i32)
    (local.set $src (i32.sub (local.get $base) (i32.shl (i32.mul (local.get $start) (local.get $w)) (i32.const 2))))
    (if (i32.or (i32.lt_u (local.get $sw) (local.get $w)) (i32.lt_u (local.get $sh) (local.get $h)))
      (then (call $areaFrom (local.get $src) (local.get $dst) (local.get $w) (local.get $h) (local.get $sw) (local.get $sh)
        (local.get $ow) (local.get $oh) (local.get $ox) (local.get $oy) (i32.const 0)))
      (else (call $resizeFrom (local.get $src) (local.get $dst) (local.get $w) (local.get $h) (local.get $sw) (local.get $sh)
        (local.get $ow) (local.get $oh) (local.get $ox) (local.get $oy)))))

  ;; Flip flags are horizontal = 1 and vertical = 2. Strips may be read
  ;; in source order or requested in output order by a downstream encoder.
  (func $orientationPlan (param $turn i32) (param $flip i32)
    (param $exif i32) (param $output i32) (result i32 i32)
    (local $swap i32) (local $reverse i32)
    (if (local.get $exif) (then
      (return (i32.ge_u (local.get $exif) (i32.const 5))
        (i32.and (i32.shr_u (i32.const 216) (local.get $exif)) (i32.const 1)))))
    (local.set $swap (i32.and (local.get $turn) (i32.const 1)))
    (local.set $reverse (if (result i32) (local.get $output)
      (then (i32.xor (i32.ge_u (local.get $turn) (i32.const 2))
        (i32.ne (i32.and (local.get $flip) (select (i32.const 1) (i32.const 2) (local.get $swap))) (i32.const 0))))
      (else (i32.xor (i32.lt_u (i32.sub (local.get $turn) (i32.const 1)) (i32.const 2))
        (i32.shr_u (local.get $flip) (i32.const 1))))))
    (local.get $swap) (local.get $reverse))

  (func $effectRadius (export "effectRadius") (param $blur i32) (param $sharp f64) (param $sigma f64) (result i32)
    (if (f64.eq (local.get $sharp) (f64.const 0)) (then (return (local.get $blur))))
    (i32.add (local.get $blur) (call $maxU (i32.const 1)
      (i32.trunc_f64_u (f64.ceil (f64.mul (f64.const 3) (local.get $sigma)))))))

  ;; Both the pipeline and the stream sink must agree on whether an
  ;; encoder needs strips. AVIF also has a per-cell dimension limit.
  (func $needsBands (param $w i32) (param $h i32) (param $avif i32) (result i32)
    (i32.or (call $largeRaster (local.get $w) (local.get $h))
      (i32.and (local.get $avif) (i32.gt_u (call $maxU (local.get $w) (local.get $h)) (i32.const 4096)))))

  ;; VP8 stores dimensions in 14 bits. VP8L supports one more pixel.
  (func $useVP8 (param $w i32) (param $h i32) (param $q f64) (result i32)
    (i32.and (f64.lt (local.get $q) (f64.const 100)) (i32.lt_u (call $maxU (local.get $w) (local.get $h)) (i32.const 16384))))

  ;; Tiles include a read-only halo. The host copies only the returned
  ;; centre into the destination, using byte offsets into external buffers.
  (func $tileWindow (param $w i32) (param $h i32) (param $x i32)
    (param $y i32) (param $size i32) (param $rows i32) (param $r i32) (param $outY i32)
    (result i32 i32 i32 i32 i32 i32 i32 i32)
    (local $l i32) (local $t i32) (local $tw i32) (local $th i32) (local $right i32)
    (local.set $l (i32.sub (call $maxU (local.get $x) (local.get $r)) (local.get $r)))
    (local.set $t (i32.sub (call $maxU (local.get $y) (local.get $r)) (local.get $r)))
    (local.set $right (call $minU (local.get $w) (i32.add (local.get $x) (local.get $size))))
    (local.set $rows (call $minU (local.get $rows) (i32.sub (local.get $h) (local.get $y))))
    (local.set $tw (i32.sub (call $minU (local.get $w) (i32.add (local.get $right) (local.get $r))) (local.get $l)))
    (local.set $th (i32.sub (call $minU (local.get $h)
      (i32.add (local.get $y) (i32.add (local.get $rows) (local.get $r)))) (local.get $t)))
    (local.get $tw) (local.get $th)
    (i32.shl (i32.add (i32.mul (local.get $t) (local.get $w)) (local.get $l)) (i32.const 2))
    (i32.shl (i32.add (i32.mul (i32.sub (local.get $y) (local.get $t)) (local.get $tw))
      (i32.sub (local.get $x) (local.get $l))) (i32.const 2))
    (i32.shl (i32.add (i32.mul (local.get $outY) (local.get $w)) (local.get $x)) (i32.const 2))
    (i32.shl (i32.sub (local.get $right) (local.get $x)) (i32.const 2))
    (local.get $rows) (local.get $right))

  (func $paintBand (param $h i32) (param $r i32) (param $rows i32)
    (result i32 i32 i32) (local $n i32)
    (local.set $n (call $maxU (local.get $rows) (local.get $r)))
    (local.get $n)
    (call $minU (local.get $h) (i32.add (local.get $n) (i32.shl (local.get $r) (i32.const 1))))
    (call $minU (local.get $h) (i32.add (local.get $n) (local.get $r))))

  (func $bandEnd (param $y i32) (param $h i32) (param $r i32)
    (result i32 i32) (local $end i32)
    (local.set $end (select (local.get $y) (i32.sub (local.get $y) (local.get $r))
      (i32.eq (local.get $y) (local.get $h))))
    (local.get $end) (i32.sub (call $maxU (local.get $r) (local.get $end)) (local.get $r)))

  (func $tileBackground (param $p i32) (param $w i32) (param $h i32)
    (param $rgba i32) (result i32) (local $out i32) (local $n i32)
    (local.set $n (i32.shl (i32.mul (local.get $w) (local.get $h)) (i32.const 2)))
    (local.set $out (select (i32.add (global.get $input) (local.get $n)) (global.get $input)
      (i32.eq (local.get $p) (global.get $input))))
    (call $mmReserve (local.get $out) (local.get $n))
    (call $place (local.get $out) (local.get $p) (local.get $w) (local.get $h) (i32.const 0) (i32.const 0)
      (local.get $w) (local.get $h) (i32.shr_u (local.get $rgba) (i32.const 24)) (i32.const 1) (local.get $rgba))
    (local.get $out))

  (func $drawPhase (param $y f64) (param $h i32) (param $axes i32) (result i32)
    (if (result i32) (i32.and (local.get $axes) (i32.const 2))
      (then (i32.rem_s (i32.trunc_sat_f64_s (local.get $y)) (local.get $h)))
      (else (i32.trunc_sat_f64_s (local.get $y)))))

  ;; Clip one overlay repetition against a strip. Empty intersections
  ;; terminate the iterator, even for origins outside the signed i32 range.
  (func $drawWindow (param $pos i32) (param $rows i32) (param $w i32)
    (param $h i32) (param $axes i32) (result i32 i32 i32 i32 i32)
    (local $top i32) (local $n i32) (local $start i32) (local $stride i32)
    (if (i32.or (i32.ge_s (local.get $pos) (local.get $rows))
        (i32.le_s (local.get $pos) (i32.sub (i32.const 0) (local.get $h))))
      (then (return (i32.const 0) (i32.const 0) (i32.const 0) (i32.const 0) (local.get $rows))))
    (local.set $top (select (local.get $pos) (i32.const 0) (i32.gt_s (local.get $pos) (i32.const 0))))
    (local.set $start (i32.sub (local.get $top) (local.get $pos)))
    (local.set $n (call $minU (i32.sub (local.get $h) (local.get $start))
      (i32.sub (local.get $rows) (local.get $top))))
    (local.set $stride (i32.shl (local.get $w) (i32.const 2)))
    (i32.mul (local.get $start) (local.get $stride))
    (i32.mul (i32.add (local.get $start) (local.get $n)) (local.get $stride))
    (local.get $top) (local.get $n)
    (select (i32.add (local.get $pos) (local.get $h)) (local.get $rows)
      (i32.and (local.get $axes) (i32.const 2))))

  (func $rowStorage (param $w i32) (param $h i32) (param $sw i32) (param $sh i32)
    (result i32 i32)
    (i32.or (i32.lt_u (local.get $sw) (local.get $w)) (i32.lt_u (local.get $sh) (local.get $h)))
    (call $mmBytes (call $mmBytes (local.get $w) (i32.const 4))
      (i32.add (call $ceilDiv (local.get $h) (local.get $sh)) (i32.const 2))))

  ;; A positive return value completes a band, including a short final band.
  (func $bandRows (param $end i32) (param $h i32) (param $size i32) (result i32)
    (local $r i32)
    (local.set $r (i32.rem_u (local.get $end) (local.get $size)))
    (select (select (local.get $r) (i32.const 0) (i32.eq (local.get $end) (local.get $h)))
      (local.get $size) (local.get $r)))

  (func $vpStripRows (param $w i32) (param $h i32) (param $small i32) (result i32)
    (select (i32.const 1) (call $minU (local.get $h) (i32.div_u (i32.const 65536) (local.get $w)))
      (local.get $small)))
