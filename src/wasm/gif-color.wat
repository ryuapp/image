  ;; 5 bits per channel. Accumulate counts and original RGB sums so
  ;; palette colors aren't truncated to the histogram's precision.
  (func $gifBin (param $v i32) (result i32)
    (i32.or (i32.and (i32.shr_u (local.get $v) (i32.const 3)) (i32.const 31))
      (i32.or (i32.and (i32.shr_u (local.get $v) (i32.const 6)) (i32.const 992))
        (i32.and (i32.shr_u (local.get $v) (i32.const 9)) (i32.const 31744)))))

  (func $gifColors (export "gifColors") (param $n i32) (param $map i32) (result i32)
    (local $i i32) (local $v i32) (local $p i32) (local $alpha i32)
    (loop $loop
      (local.set $v (call $gif.gifPixels.i32.load (i32.shl (local.get $i) (i32.const 2))))
      (if (i32.lt_u (local.get $v) (i32.const 0x80000000))
        (then
          (local.set $alpha (i32.const 1))
          (call $gif.gifIndices.i32.store8 (local.get $i) (i32.const 0)))
        (else
          (local.set $p (call $gifBin (local.get $v)))
          (if (local.get $map)
            (then (call $gif.gifIndices.i32.store8 (local.get $i) (call $gif.gifIndexMap.i32.load8_u (local.get $p))))
            (else
              (local.set $p (i32.add (global.get $gifHistogram) (i32.shl (local.get $p) (i32.const 4))))
              (i32.store (local.get $p) (i32.add (i32.load (local.get $p)) (i32.const 1)))
              (i32.store offset=4 (local.get $p) (i32.add (i32.load offset=4 (local.get $p))
                (i32.and (local.get $v) (i32.const 255))))
              (i32.store offset=8 (local.get $p) (i32.add (i32.load offset=8 (local.get $p))
                (i32.and (i32.shr_u (local.get $v) (i32.const 8)) (i32.const 255))))
              (i32.store offset=12 (local.get $p) (i32.add (i32.load offset=12 (local.get $p))
                (i32.and (i32.shr_u (local.get $v) (i32.const 16)) (i32.const 255))))))))
      (br_if $loop (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (local.get $n))))
    (local.get $alpha))

  ;; Exact colors use the histogram space until a 257th color is seen.
  ;; RG selects a 256-entry page and B selects the one-based palette index.
  ;; Each new page starts with a new color, so at most 256 pages are needed.
  (func $gifExactInit
    ;; The exact palette and the quantizer share a single writer arena.
    (if (i32.lt_u (i32.shl (memory.size) (i32.const 16)) (i32.const 819200)) (then unreachable))
    (memory.fill (global.get $gifPages) (i32.const 0) (i32.const 131072))
    (memory.fill (global.get $gifExactPalette) (i32.const 0) (i32.const 772)))

  (func $gifExact (param $n i32) (param $count i32) (param $alpha i32)
    (param $map i32) (result i32 i32)
    (local $i i32) (local $v i32) (local $rg i32) (local $page i32) (local $p i32) (local $id i32)
    (loop $pixels
      (local.set $v (call $gif.gifPixels.i32.load (i32.shl (local.get $i) (i32.const 2))))
      (if (i32.lt_u (local.get $v) (i32.const 0x80000000))
        (then
          (local.set $alpha (i32.const 1))
          (call $gif.gifIndices.i32.store8 (local.get $i) (i32.const 0)))
        (else
          (local.set $rg (i32.shl (i32.and (local.get $v) (i32.const 65535)) (i32.const 1)))
          (local.set $page (call $gif.gifPages.i32.load16_u (local.get $rg)))
          (if (i32.eqz (local.get $page)) (then
            (if (i32.ge_u (local.get $count) (i32.const 256)) (then (return (i32.const -1) (local.get $alpha))))
            (local.set $page (i32.add (local.get $count) (i32.const 1)))
            (call $gif.gifPages.i32.store16 (local.get $rg) (local.get $page))
            (memory.fill (i32.add (i32.sub (global.get $gifColorPages) (i32.const 512)) (i32.shl (local.get $page) (i32.const 9)))
              (i32.const 0) (i32.const 512))))
          (if (i32.gt_u (local.get $page) (i32.const 256)) (then unreachable))
          (local.set $p (i32.add (i32.shl (local.get $page) (i32.const 9))
            (i32.and (i32.shr_u (local.get $v) (i32.const 15)) (i32.const 510))))
          (local.set $id (call $gifColorIndex (local.get $p)))
          (if (local.get $map)
            (then (call $gif.gifIndices.i32.store8 (local.get $i)
              (i32.sub (i32.add (local.get $id) (local.get $alpha)) (i32.const 1))))
            (else (if (i32.eqz (local.get $id)) (then
              (if (i32.ge_u (local.get $count) (i32.const 256)) (then (return (i32.const -1) (local.get $alpha))))
              (local.set $count (i32.add (local.get $count) (i32.const 1)))
              (call $gifSetColorIndex (local.get $p) (local.get $count))
              (call $gif.gifExactPalette.i32.store (i32.mul (local.get $count) (i32.const 3))
                (i32.and (local.get $v) (i32.const 0xffffff)))))))))
      (if (i32.gt_u (i32.add (local.get $count) (local.get $alpha)) (i32.const 256))
        (then (return (i32.const -1) (local.get $alpha))))
      (br_if $pixels (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (local.get $n))))
    (local.get $count) (local.get $alpha))

  ;; Palette workspace after gifColors finishes building the histogram:
  ;; 32768..98303 occupied u16 bins, 98304..163839 stable partition scratch,
  ;; 163840..174079 up to 256 box records, 174080..174335 split buckets,
  ;; 175104..176127 RGB palette, 196608..229375 lookup. Only the lookup
  ;; (copied over the histogram) must survive the next raster input chunk.
  ;; Store the 15-bit color in bits 1..15 of each occupied u16.
  ;; Scaling by eight converts that even key to a 16-byte record offset.
  (func $gifHist (param $bin i32) (result i32)
    (if (i32.and (local.get $bin) (i32.const 1)) (then unreachable))
    (i32.add (global.get $gifHistogram) (i32.shl (local.get $bin) (i32.const 3))))

  (func $gifEnergy (param $sum i32) (param $count i32) (result f64)
    (local $v f64)
    (local.set $v (f64.convert_i32_u (local.get $sum)))
    (f64.div (f64.mul (local.get $v) (local.get $v)) (f64.convert_i32_u (local.get $count))))

  ;; Every live box owns a non-empty slice of the packed u16 bin list.
  (func $gifBinRange (param $begin i32) (param $end i32)
    (if (i32.gt_u (local.get $end) (i32.const 65536)) (then unreachable))
    (if (i32.ge_u (local.get $begin) (local.get $end)) (then unreachable))
    (if (i32.and (i32.or (local.get $begin) (local.get $end)) (i32.const 1)) (then unreachable)))

  ;; Box: begin, end, count, sums[3], axis, padding, variance.
  (func $gifBox (param $b i32) (param $begin i32) (param $end i32)
    (local $p i32) (local $h i32) (local $n i32) (local $axis i32)
    (local $sum i32) (local $squares f64) (local $score f64)
    (call $gifBinRange (local.get $begin) (local.get $end))
    (i32.store (local.get $b) (local.get $begin))
    (i32.store offset=4 (local.get $b) (local.get $end))
    (f64.store offset=32 (local.get $b) (f64.const -1))
    (loop $channel
      (local.set $p (local.get $begin))
      (local.set $n (i32.const 0))
      (local.set $sum (i32.const 0))
      (local.set $squares (f64.const 0))
      (loop $bins
        (local.set $h (call $gifHist (call $gifReadBin (local.get $p))))
        (local.set $n (i32.add (local.get $n) (i32.load (local.get $h))))
        (local.set $sum (i32.add (local.get $sum) (i32.load offset=4 (i32.add (local.get $h) (local.get $axis)))))
        (local.set $squares (f64.add (local.get $squares)
          (call $gifEnergy (i32.load offset=4 (i32.add (local.get $h) (local.get $axis))) (i32.load (local.get $h)))))
        (br_if $bins (i32.lt_u (local.tee $p (i32.add (local.get $p) (i32.const 2))) (local.get $end))))
      (i32.store offset=12 (i32.add (local.get $b) (local.get $axis)) (local.get $sum))
      (local.set $score (f64.sub (local.get $squares) (call $gifEnergy (local.get $sum) (local.get $n))))
      (if (f64.gt (local.get $score) (f64.load offset=32 (local.get $b))) (then
        (f64.store offset=32 (local.get $b) (local.get $score))
        (i32.store offset=24 (local.get $b) (local.get $axis))))
      (br_if $channel (i32.lt_u (local.tee $axis (i32.add (local.get $axis) (i32.const 4))) (i32.const 12))))
    (i32.store offset=8 (local.get $b) (local.get $n))
    (if (i32.eq (i32.sub (local.get $end) (local.get $begin)) (i32.const 2))
      (then (f64.store offset=32 (local.get $b) (f64.const -1)))))

  (func $gifBucket (param $bin i32) (param $shift i32) (result i32)
    (i32.add (global.get $gifBuckets) (i32.shl
      (i32.and (i32.shr_u (local.get $bin) (local.get $shift)) (i32.const 31)) (i32.const 3))))

  ;; Maximize the reduction in squared error, retaining the first equal cut.
  (func $gifSplit (param $b i32) (param $new i32) (result i32)
    (local $axis i32) (local $shift i32) (local $p i32) (local $end i32)
    (local $bin i32) (local $h i32) (local $k i32) (local $n i32) (local $sum i32)
    (local $total i32) (local $count i32) (local $best f64) (local $gain f64)
    (local $cut i32) (local $left i32) (local $right i32)
    (local $begin i32)
    (local.set $axis (i32.load offset=24 (local.get $b)))
    (if (i32.gt_u (local.get $axis) (i32.const 8)) (then unreachable))
    (local.set $shift (i32.add (i32.const 1) (i32.mul (i32.shr_u (local.get $axis) (i32.const 2)) (i32.const 5))))
    (local.set $p (i32.load (local.get $b)))
    (local.set $end (i32.load offset=4 (local.get $b)))
    (local.set $begin (local.get $p))
    (call $gifBinRange (local.get $begin) (local.get $end))
    (memory.fill (global.get $gifBuckets) (i32.const 0) (i32.const 256))
    (loop $bins
      (local.set $bin (call $gifReadBin (local.get $p)))
      (local.set $h (call $gifHist (local.get $bin)))
      (local.set $k (call $gifBucket (local.get $bin) (local.get $shift)))
      (i32.store (local.get $k) (i32.add (i32.load (local.get $k)) (i32.load (local.get $h))))
      (i32.store offset=4 (local.get $k) (i32.add (i32.load offset=4 (local.get $k))
        (i32.load offset=4 (i32.add (local.get $h) (local.get $axis)))))
      (br_if $bins (i32.lt_u (local.tee $p (i32.add (local.get $p) (i32.const 2))) (local.get $end))))
    (local.set $total (i32.load offset=12 (i32.add (local.get $b) (local.get $axis))))
    (local.set $count (i32.load offset=8 (local.get $b)))
    (local.set $k (global.get $gifBuckets))
    (local.set $best (f64.const -1))
    (loop $cuts
      (local.set $n (i32.add (local.get $n) (i32.load (local.get $k))))
      (local.set $sum (i32.add (local.get $sum) (i32.load offset=4 (local.get $k))))
      (if (i32.and (i32.ne (local.get $n) (i32.const 0)) (i32.lt_u (local.get $n) (local.get $count))) (then
        (local.set $gain (f64.add (call $gifEnergy (local.get $sum) (local.get $n))
          (call $gifEnergy (i32.sub (local.get $total) (local.get $sum)) (i32.sub (local.get $count) (local.get $n)))))
        (if (f64.gt (local.get $gain) (local.get $best)) (then
          (local.set $best (local.get $gain))
          (local.set $cut (local.get $k))))))
      (br_if $cuts (i32.lt_u (local.tee $k (i32.add (local.get $k) (i32.const 8))) (i32.const 174328))))
    (local.set $p (local.get $begin))
    (if (i32.eqz (local.get $cut)) (then (return (i32.const 0))))
    (local.set $left (local.get $begin))
    (loop $partition
      (local.set $bin (call $gifReadBin (local.get $p)))
      (if (i32.le_u (call $gifBucket (local.get $bin) (local.get $shift)) (local.get $cut))
        (then
          (call $gifWriteBin (local.get $left) (local.get $bin))
          (local.set $left (i32.add (local.get $left) (i32.const 2))))
        (else
          (call $gif.gifRight.i32.store16 (local.get $right) (local.get $bin))
          (local.set $right (i32.add (local.get $right) (i32.const 2)))))
      (br_if $partition (i32.lt_u (local.tee $p (i32.add (local.get $p) (i32.const 2))) (local.get $end))))
    (if (i32.gt_u (local.get $right) (i32.const 65536)) (then unreachable))
    (if (i32.ne (local.get $left) (i32.sub (local.get $end) (local.get $right))) (then unreachable))
    (memory.copy (i32.add (global.get $gifOccupied) (local.get $left)) (global.get $gifRight) (local.get $right))
    (call $gifBox (local.get $b) (local.get $begin) (local.get $left))
    (call $gifBox (local.get $new) (local.get $left) (local.get $end))
    (i32.const 1))

  (func $gifQuantize (param $alpha i32) (result i32)
    (local $bin i32) (local $end i32) (local $b i32) (local $next i32)
    (local $at i32) (local $i i32) (local $p i32) (local $axis i32)
    (local.set $end (i32.const 0))
    (loop $occupied
      (if (i32.load (call $gifHist (local.get $bin))) (then
        (call $gifWriteBin (local.get $end) (local.get $bin))
        (local.set $end (i32.add (local.get $end) (i32.const 2)))))
      (br_if $occupied (i32.lt_u (local.tee $bin (i32.add (local.get $bin) (i32.const 2))) (i32.const 65536))))
    (if (i32.eqz (local.get $end)) (then (return (i32.const 0))))
    (call $gifBox (global.get $gifBoxes) (i32.const 0) (local.get $end))
    (local.set $next (global.get $gifFollowingBoxes))
    (block $done (loop $split
      (local.set $at (global.get $gifBoxes))
      (local.set $b (local.get $at))
      (loop $find
        (if (f64.gt (f64.load offset=32 (local.get $b)) (f64.load offset=32 (local.get $at)))
          (then (local.set $at (local.get $b))))
        (br_if $find (i32.lt_u (local.tee $b (i32.add (local.get $b) (i32.const 40))) (local.get $next))))
      (br_if $done (f64.lt (f64.load offset=32 (local.get $at)) (f64.const 0)))
      (br_if $done (i32.eqz (call $gifSplit (local.get $at) (local.get $next))))
      (local.set $next (i32.add (local.get $next) (i32.const 40)))
      (br_if $split (i32.lt_u (local.get $next) (select (i32.const 174040) (i32.const 174080) (local.get $alpha))))))
    (local.set $b (global.get $gifBoxes))
    (local.set $i (local.get $alpha))
    (memory.fill (global.get $gifPalette) (i32.const 0) (i32.const 768))
    (memory.fill (global.get $gifLookup) (i32.const 0) (i32.const 32768))
    (loop $colors
      (if (i32.ge_u (local.get $i) (i32.const 256)) (then unreachable))
      (local.set $p (i32.load (local.get $b)))
      (local.set $end (i32.load offset=4 (local.get $b)))
      (call $gifBinRange (local.get $p) (local.get $end))
      (loop $map
        (call $gif.gifLookup.i32.store8 (i32.shr_u (call $gifReadBin (local.get $p)) (i32.const 1)) (local.get $i))
        (br_if $map (i32.lt_u (local.tee $p (i32.add (local.get $p) (i32.const 2))) (local.get $end))))
      (local.set $axis (i32.const 0))
      (loop $rgb
        (call $gif.gifPalette.i32.store8 (i32.add (i32.mul (local.get $i) (i32.const 3)) (local.get $axis))
          (i32.trunc_f64_u (f64.add (f64.const 0.5)
            (f64.div (f64.convert_i32_u (i32.load offset=12 (i32.add (local.get $b) (i32.shl (local.get $axis) (i32.const 2)))))
              (f64.convert_i32_u (i32.load offset=8 (local.get $b)))))))
        (br_if $rgb (i32.lt_u (local.tee $axis (i32.add (local.get $axis) (i32.const 1))) (i32.const 3))))
      (local.set $i (i32.add (local.get $i) (i32.const 1)))
      (br_if $colors (i32.lt_u (local.tee $b (i32.add (local.get $b) (i32.const 40))) (local.get $next))))
    (memory.copy (global.get $gifIndexMap) (global.get $gifLookup) (i32.const 32768))
    (local.get $i))

  (func $gifOutputPlan (param $count i32) (param $alpha i32)
    (param $clear i32) (param $animated i32) (result i32 i32 i32 i32)
    (local $address i32) (local $bits i32)
    (if (i32.lt_s (local.get $count) (i32.const 0))
      (then
        (local.set $count (call $gifQuantize (local.get $alpha)))
        (local.set $address (global.get $gifPalette)))
      (else
        (local.set $count (i32.add (local.get $count) (local.get $alpha)))
        (local.set $address (select (global.get $gifExactPalette) (global.get $gifOpaquePalette) (local.get $alpha)))))
    (if (i32.gt_u (i32.sub (local.get $count) (i32.const 1)) (i32.const 255)) (then unreachable))
    (local.set $bits (call $maxU (i32.const 1)
      (i32.sub (i32.const 32) (i32.clz (i32.sub (local.get $count) (i32.const 1))))))
    (local.get $address) (local.get $bits) (call $maxU (local.get $bits) (i32.const 2))
    (select (i32.const 9) (select (i32.const 1)
      (select (i32.const 4) (i32.const 0) (local.get $animated)) (local.get $alpha)) (local.get $clear)))
