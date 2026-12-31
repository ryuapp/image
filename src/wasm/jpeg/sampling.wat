  ;; Remove luma by comparing R-G and B-G, weighted by opacity over white.
  (func $chromaEdge (param $p i32) (param $q i32) (param $limit i32) (result i32)
    (local $a i32) (local $b i32) (local $g i32) (local $r i32) (local $v i32)
    (local.set $a (i32.load8_u offset=3 (local.get $p)))
    (local.set $b (i32.load8_u offset=3 (local.get $q)))
    (local.set $g (i32.sub (i32.mul (i32.load8_u offset=1 (local.get $p)) (local.get $a))
      (i32.mul (i32.load8_u offset=1 (local.get $q)) (local.get $b))))
    (local.set $r (i32.sub (i32.sub (i32.mul (i32.load8_u (local.get $p)) (local.get $a))
      (i32.mul (i32.load8_u (local.get $q)) (local.get $b))) (local.get $g)))
    (local.set $v (i32.sub (i32.sub (i32.mul (i32.load8_u offset=2 (local.get $p)) (local.get $a))
      (i32.mul (i32.load8_u offset=2 (local.get $q)) (local.get $b))) (local.get $g)))
    (i32.or (i32.gt_u (i32.add (local.get $r) (local.get $limit)) (i32.add (local.get $limit) (local.get $limit)))
      (i32.gt_u (i32.add (local.get $v) (local.get $limit)) (i32.add (local.get $limit) (local.get $limit)))))

  ;; Sample up to 4096 pairs. Keep an axis when at least 2% have strong edges.
  (func $jpegSampling (param $w i32) (param $h i32) (param $q i32) (result i32)
    (if (i32.le_u (call $pngChannels (global.get $input)
      (i32.shl (i32.mul (local.get $w) (local.get $h)) (i32.const 2))) (i32.const 2))
      (then (return (i32.const 3))))
    (call $colorSampling (local.get $w) (local.get $h) (local.get $q) (i32.const 12240) (i32.const 50)))

  ;; Shared by JPEG and AVIF for non-gray pixels. 0=444, 1=420, 2=422.
  (func $colorSampling (param $w i32) (param $h i32) (param $q i32) (param $limit i32) (param $rate i32) (result i32)
    (if (i32.ge_u (local.get $q) (i32.const 90)) (then (return (i32.const 0))))
    (if (i32.lt_u (local.get $w) (i32.const 2)) (then (return (i32.const 0))))
    (if (i32.lt_u (local.get $h) (i32.const 2)) (then (return (i32.const 0))))
    (if (i32.gt_u (local.get $w) (i32.const 65535)) (then unreachable))
    (if (i32.gt_u (local.get $h) (i32.const 16384)) (then unreachable))
    (call $colorPairs (local.get $w) (local.get $h) (local.get $limit) (local.get $rate)))

  (func $colorPairs (param $w i32) (param $h i32) (param $limit i32) (param $rate i32) (result i32)
    (local $p i32) (local $next i32) (local $x i32) (local $y i32) (local $dx i32) (local $dy i32)
    (local $horizontal i32) (local $vertical i32) (local $count i32)
    (local $bytes i32)
    ;; Both axes sample the same complete RGBA frame. Check that the
    ;; input is backed before borrowing it for the duration of the scan.
    (local.set $bytes (i32.shl (i32.mul (local.get $w) (local.get $h)) (i32.const 2)))
    (call $jSpan (global.get $input) (local.get $bytes))
    (call $mmReserve (global.get $input) (local.get $bytes))
    (local.set $dx (i32.shl (call $jfDiv (local.get $w) (i32.const 128)) (i32.const 1)))
    (local.set $dy (i32.shl (call $jfDiv (local.get $h) (i32.const 128)) (i32.const 1)))
    (loop $rows
      (local.set $x (i32.const 0))
      (loop $cols
        (local.set $p (i32.add (global.get $input) (i32.shl
          (i32.add (local.get $x) (i32.mul (local.get $y) (local.get $w))) (i32.const 2))))
        (local.set $next (i32.add (local.get $p) (i32.shl (local.get $w) (i32.const 2))))
        (local.set $horizontal (i32.add (local.get $horizontal) (i32.or
          (call $chromaEdge (local.get $p) (i32.add (local.get $p) (i32.const 4)) (local.get $limit))
          (call $chromaEdge (local.get $next) (i32.add (local.get $next) (i32.const 4)) (local.get $limit)))))
        (local.set $vertical (i32.add (local.get $vertical) (i32.or
          (call $chromaEdge (local.get $p) (local.get $next) (local.get $limit))
          (call $chromaEdge (i32.add (local.get $p) (i32.const 4)) (i32.add (local.get $next) (i32.const 4)) (local.get $limit)))))
        (local.set $count (i32.add (local.get $count) (i32.const 1)))
        (br_if $cols (i32.lt_u (local.tee $x (i32.add (local.get $x) (local.get $dx))) (i32.sub (local.get $w) (i32.const 1)))))
      (br_if $rows (i32.lt_u (local.tee $y (i32.add (local.get $y) (local.get $dy))) (i32.sub (local.get $h) (i32.const 1)))))
    (if (i32.ge_u (i32.mul (local.get $horizontal) (local.get $rate)) (local.get $count)) (then (return (i32.const 0))))
    (select (i32.const 2) (i32.const 1) (i32.ge_u (i32.mul (local.get $vertical) (local.get $rate)) (local.get $count))))
