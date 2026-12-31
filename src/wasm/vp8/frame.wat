  ;; Use ten bins over an unsigned byte for the persistent mode contexts.
  ;; The spacing ceil(256/10) keeps zero as the reset value. Each code
  ;; decodes exactly: floor(26 * m * 10 / 256) = m for m in 0..9.
  (func $vpModeCode (param $mode i32) (result i32)
    (i32.mul (local.get $mode) (i32.const 26)))
  (func $vpModeIndex (param $above i32) (param $left i32) (result i32)
    (i32.add
      (i32.mul (i32.const 10) (i32.shr_u (i32.mul (local.get $above) (i32.const 10)) (i32.const 8)))
      (i32.shr_u (i32.mul (local.get $left) (i32.const 10)) (i32.const 8))))

  (func $vpMacroblock (param $x i32) (param $y i32) (param $cols i32) (param $bits i32) (param $above i32) (param $top i32) (param $map i32) (param $skipProb i32)
    (result i32)
    (local $branch i32) (local $segment i32) (local $skip i32) (local $split i32) (local $mode i32) (local $uv i32) (local $nz i32) (local $i i32) (local $a i32) (local $b i32) (local $p i32) (local $sum i32) (local $neighbor i32) (local $channel i32) (local $plane i32) (local $stride i32) (local $size i32) (local $edgeBase i32) (local $capacity i32) (local $small i32) (local $type i32) (local $base i32) (local $side i32) (local $col i32) (local $row i32) (local $prediction v128) (local $dc i32) (local $level i32)
    (local.set $segment (global.get $vpSegmentSteps))
    (if (local.get $map) (then
      (local.set $branch (call $vpBit (global.get $vpPartitions) (i32.load8_u (global.get $vpMapProb))))
      (local.set $segment (i32.add (global.get $vpSegmentSteps) (i32.mul (i32.const 36) (i32.add (i32.mul (local.get $branch) (i32.const 2)) (call $vpBit (global.get $vpPartitions) (i32.load8_u offset=1 (i32.add (global.get $vpMapProb) (local.get $branch))))))))))
    (if (i32.ne (local.get $skipProb) (i32.const -1)) (then (local.set $skip (call $vpBit (global.get $vpPartitions) (local.get $skipProb)))))
    (local.set $split (i32.eqz (call $vpBit (global.get $vpPartitions) (i32.const 145))))
    (if (local.get $split)
      (then
        (loop $modes
          (local.set $a (i32.add (local.get $top) (i32.and (local.get $i) (i32.const 3))))
          (local.set $b (i32.add (i32.add (global.get $vpLeftContext) (i32.const 12)) (i32.shr_u (local.get $i) (i32.const 2))))
          (local.set $p (i32.add (global.get $vpIntraProb) (i32.mul (i32.const 9)
            (call $vpModeIndex (i32.load8_u (local.get $a)) (i32.load8_u (local.get $b))))))
          (local.set $neighbor (call $vpMode (local.get $p)))
          (local.set $p (call $vpModeCode (local.get $neighbor)))
          (i32.store8 (local.get $a) (local.get $p)) (i32.store8 (local.get $b) (local.get $p))
          (call $webp.vpSplitModes.i32.store8 (local.get $i) (local.get $neighbor))
          (br_if $modes (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (i32.const 16)))))
      (else
        (local.set $mode (if (result i32) (call $vpBit (global.get $vpPartitions) (i32.const 156))
          (then (i32.add (i32.const 2) (call $vpBit (global.get $vpPartitions) (i32.const 128)))) (else (call $vpBit (global.get $vpPartitions) (i32.const 163)))))
        (local.set $neighbor (call $vpModeCode (i32.and (i32.shr_u (i32.const 120) (i32.mul (local.get $mode) (i32.const 2))) (i32.const 3))))
        (memory.fill (local.get $top) (local.get $neighbor) (i32.const 4)) (memory.fill (i32.add (global.get $vpLeftContext) (i32.const 12)) (local.get $neighbor) (i32.const 4))))
    (if (call $vpBit (global.get $vpPartitions) (i32.const 142)) (then
      (local.set $uv (if (result i32) (call $vpBit (global.get $vpPartitions) (i32.const 114))
        (then (i32.add (i32.const 2) (call $vpBit (global.get $vpPartitions) (i32.const 183)))) (else (i32.const 1))))))
    (if (local.get $skip)
      (then
        (memory.fill (local.get $above) (i32.const 0) (i32.sub (i32.const 9) (local.get $split)))
        (memory.fill (global.get $vpLeftContext) (i32.const 0) (i32.sub (i32.const 9) (local.get $split))))
      (else (if (i32.eqz (local.get $split)) (then
        (local.set $nz (call $vpTokens (local.get $bits) (i32.const 1) (i32.add (local.get $segment) (i32.const 8)) (i32.add (local.get $above) (i32.const 8)) (i32.add (global.get $vpLeftContext) (i32.const 8)) (i32.const 0)))
        (call $inverseVP8 (i32.const 1))
        (memory.copy (global.get $vpDcResidual) (global.get $vpCoeffs4) (i32.const 64))))))
    (local.set $capacity (i32.shl (memory.size) (i32.const 16)))
    (loop $channels
      (local.set $plane (i32.add (global.get $vpPlanes) (i32.mul (local.get $channel) (i32.const 16))))
      (local.set $stride (i32.load offset=4 (local.get $plane))) (local.set $size (call $vpPlaneSize (local.get $plane)))
      ;; A row starts at the left reference sample. Check the top halo
      ;; and the last row together before reading a resumed plane.
      (local.set $edgeBase (i32.sub (call $vpOrigin (local.get $plane) (local.get $stride)
        (local.get $size) (local.get $x) (local.get $y)) (i32.const 1)))
      (if (i32.gt_u (local.get $edgeBase) (local.get $capacity)) (then unreachable))
      (if (i32.lt_u (local.get $edgeBase) (local.get $stride)) (then unreachable))
      (if (i32.gt_u (local.get $stride) (i32.shr_u (local.get $capacity) (i32.const 4))) (then unreachable))
      (if (i32.lt_u (local.get $stride) (i32.add (local.get $size) (i32.const 8))) (then unreachable))
      (if (i32.gt_u (i32.add (local.get $edgeBase)
          (i32.add (i32.mul (i32.sub (local.get $size) (i32.const 1)) (local.get $stride))
            (i32.add (local.get $size) (i32.const 1)))) (local.get $capacity)) (then unreachable))
      (local.set $small (i32.and (i32.eqz (local.get $channel)) (local.get $split)))
      (local.set $sum (call $vpGather (local.get $edgeBase) (local.get $stride) (local.get $size)))
      (if (local.get $small)
        (then
          (if (i32.eq (i32.add (local.get $x) (i32.const 1)) (local.get $cols)) (then
            (memory.fill (i32.add (global.get $vpRecon) (i32.const 48))
              (i32.load8_u offset=15 (i32.add (global.get $vpRecon) (i32.const 32))) (i32.const 4)))))
        (else (call $vpPlane (local.get $size) (select (local.get $uv) (local.get $mode) (local.get $channel))
          (local.get $x) (local.get $y) (local.get $sum))))
      (local.set $type (select (i32.const 2) (i32.mul (i32.const 3) (local.get $small)) (local.get $channel)))
      (local.set $base (select (i32.add (i32.mul (i32.const 2) (local.get $channel)) (i32.const 2)) (i32.const 0) (local.get $channel)))
      (local.set $side (i32.shr_u (local.get $size) (i32.const 2)))
      ;; Walk the 4x4 blocks in bitstream order. Each block row advances
      ;; four 32-byte scanlines, independently of the plane width.
      (local.set $row (i32.const 0))
      (loop $blockRows
        (local.set $col (i32.const 0))
        (loop $blockCols
          (local.set $i (i32.add (i32.mul (local.get $row) (local.get $side)) (local.get $col)))
          (local.set $p (i32.add (i32.add (global.get $vpRecon) (i32.const 64))
            (i32.add (i32.shl (local.get $row) (i32.const 7)) (i32.shl (local.get $col) (i32.const 2)))))
          (if (local.get $small) (then
            (local.set $prediction (call $vpSmall (local.get $p) (call $webp.vpSplitModes.i32.load8_u (local.get $i)) (local.get $col)))))
          (block $done
            (br_if $done (local.get $skip))
            (local.set $dc (select (i32.const 0) (i32.load (call $addr (global.get $vpDcResidual) (local.get $i))) (local.get $type)))
            (local.set $a (call $vpTokens (local.get $bits) (local.get $type) (i32.add (local.get $segment) (i32.mul (local.get $type) (i32.const 8)))
              (i32.add (i32.add (local.get $above) (local.get $base)) (local.get $col)) (i32.add (i32.add (global.get $vpLeftContext) (local.get $base)) (local.get $row)) (local.get $dc)))
            (local.set $nz (i32.or (local.get $nz) (local.get $a)))
            (br_if $done (i32.eqz (i32.or (local.get $a) (local.get $dc))))
            (call $inverseVP8 (i32.const 0))
            (if (local.get $small)
              (then (local.set $prediction (call $vpAddResidual (local.get $prediction))))
              (else (call $vpWriteBlock (local.get $p) (call $vpAddResidual (call $vpReadBlock (local.get $p)))))))
          (if (local.get $small) (then (call $vpWriteBlock (local.get $p) (local.get $prediction))))
          (br_if $blockCols (i32.lt_u (local.tee $col (i32.add (local.get $col) (i32.const 1))) (local.get $side))))
        (br_if $blockRows (i32.lt_u (local.tee $row (i32.add (local.get $row) (i32.const 1))) (local.get $side))))
      (call $vpScatter (local.get $edgeBase) (local.get $stride) (local.get $size))
      (br_if $channels (i32.lt_u (local.tee $channel (i32.add (local.get $channel) (i32.const 1))) (i32.const 3))))
    (local.set $level (i32.load8_u offset=32 (i32.add (local.get $segment) (local.get $split))))
    (i32.or (local.get $level) (i32.shl (i32.or (local.get $split) (local.get $nz)) (i32.const 6))))

  (func $vp8Frame (param $h i32) (param $cols i32) (param $rows i32) (param $count i32) (param $map i32) (param $skipProb i32) (param $simple i32) (param $sharp i32) (param $filters i32)
    (param $resume i32) (param $more i32) (result i32)
    (local $x i32) (local $y i32) (local $bits i32) (local $i i32)
    (local $total i32)
    ;; One token context (9 bytes) and four mode bytes per column fit in
    ;; the decoder's first page. The encoder uses separate band memory
    ;; while these rows are live. Only filter levels follow the input.
    (if (i32.gt_u (i32.sub (local.get $cols) (i32.const 1)) (i32.const 1023)) (then unreachable))
    (if (i32.gt_u (i32.sub (local.get $rows) (i32.const 1)) (i32.const 1023)) (then unreachable))
    (if (i32.and (i32.ne (global.get $vpWindow) (i32.const 0))
      (i32.lt_u (global.get $vpWindow) (local.get $rows))) (then
        (local.set $rows (global.get $vpWindow))))
    (local.set $total (i32.mul (local.get $cols) (local.get $rows)))
    (call $webpSpan (local.get $filters) (local.get $total))
    (if (i32.gt_u (local.get $resume) (local.get $total)) (then unreachable))
    (if (local.get $resume) (then
      (local.set $i (i32.sub (local.get $resume) (i32.const 1)))
      (local.set $x (i32.rem_u (local.get $i) (local.get $cols)))
      (local.set $y (i32.div_u (local.get $i) (local.get $cols))))
    (else
      (memory.fill (global.get $vpAboveTokens) (i32.const 0) (i32.mul (local.get $cols) (i32.const 9)))
      (memory.fill (global.get $vpAboveModes) (i32.const 0) (i32.mul (local.get $cols) (i32.const 4)))))
    (loop $rows
      (local.set $bits (i32.add (i32.add (global.get $vpPartitions) (i32.const 20)) (i32.mul (i32.const 20) (i32.rem_u (local.get $y) (local.get $count)))))
      (if (i32.eqz (local.get $x)) (then (memory.fill (global.get $vpLeftContext) (i32.const 0) (i32.const 16))))
      (loop $cols
        ;; The last token partition is a sliding window. Allow a worst-case
        ;; macroblock (25 blocks x 16 coefficients x < 40 range bits).
        (if (i32.and (local.get $more)
          (i32.eq (local.get $bits) (i32.add (global.get $vpPartitions) (i32.mul (local.get $count) (i32.const 20))))) (then
          (if (i32.lt_u (i32.sub (i32.load offset=4 (local.get $bits)) (i32.load (local.get $bits))) (i32.const 16384))
            (then (return (i32.add (local.get $i) (i32.const 1)))))))
        (if (i32.ge_u (local.get $i) (local.get $total)) (then unreachable))
        (i32.store8 (i32.add (local.get $filters) (local.get $i)) (call $vpMacroblock (local.get $x) (local.get $y) (local.get $cols) (local.get $bits)
          (i32.add (global.get $vpAboveTokens) (i32.mul (local.get $x) (i32.const 9))) (call $addr (global.get $vpAboveModes) (local.get $x)) (local.get $map) (local.get $skipProb)))
        (local.set $i (i32.add (local.get $i) (i32.const 1)))
        (br_if $cols (i32.lt_u (local.tee $x (i32.add (local.get $x) (i32.const 1))) (local.get $cols))))
      (local.set $x (i32.const 0))
      (br_if $rows (i32.lt_u (local.tee $y (i32.add (local.get $y) (i32.const 1))) (local.get $rows))))
    (if (i32.lt_u (local.get $rows) (call $jfDiv (local.get $h) (i32.const 16))) (then
      (global.set $vpSlide (i32.add (local.get $i) (i32.const 1)))
      (local.set $rows (i32.sub (local.get $rows) (i32.const 1)))))
    (local.set $total (i32.mul (local.get $cols) (local.get $rows)))
    (local.set $i (global.get $vpFiltered))
    (if (i32.ge_u (local.get $i) (local.get $total)) (then unreachable))
    (loop $filter
      (call $vpFilter (i32.load8_u (i32.add (local.get $filters) (local.get $i))) (local.get $sharp) (local.get $simple) (i32.rem_u (local.get $i) (local.get $cols)) (i32.div_u (local.get $i) (local.get $cols)))
      (br_if $filter (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (local.get $total))))
    (global.set $vpFiltered (local.get $i))
    (global.get $vpSlide))
