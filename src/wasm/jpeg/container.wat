  ;; Scan order may differ from frame order. Keep each descriptor table
  ;; contiguous, with four 32-byte records and one byte per coefficient
  ;; for successive approximation. Plane records start on a cache line.

  ;; T.81 marker parser. Per-component descriptors contain
  ;; sample pointer, blocks/row, width, height, sampling X/Y, id, quantizer.
  ;; Quantizers start at 7168 and eight unpacked Huffman tables at 8192.
  (global $jfCount (export "jfCount") (mut i32) (i32.const 0))
  (global $jfCols (mut i32) (i32.const 0))
  (global $jfRows (mut i32) (i32.const 0))
  (global $jfH (mut i32) (i32.const 0))
  (global $jfV (mut i32) (i32.const 0))
  (global $jfProgressive (mut i32) (i32.const 0))
  (global $jfPrecision (mut i32) (i32.const 0))
  (global $jfInterval (mut i32) (i32.const 0))
  (global $jfAdobe (mut i32) (i32.const -1))
  (global $jfTables (export "jfTables") (mut i32) (i32.const 0))

  (global $jfBytes (mut i32) (i32.const 0))
  (func $jfStart (export "jpegStart")
    (memory.fill (global.get $jpegSeen) (i32.const 0) (i32.const 4))
    (global.set $jOrigin (i32.const 0))
    (global.set $jPartial (i32.const 0))
    (call $jpegInit)
    (global.set $jfCount (i32.const 0))
    (global.set $jfTables (i32.const 0))
    (global.set $jfInterval (i32.const 0))
    (global.set $jfAdobe (i32.const -1))
    (memory.fill (global.get $jpegApproximation) (i32.const 255) (i32.const 256)))

  (func $jfDiv (param $x i32) (param $n i32) (result i32)
    (i32.div_u (i32.add (local.get $x) (i32.sub (local.get $n) (i32.const 1))) (local.get $n)))
  (func $jfComponent (param $i i32) (result i32)
    (i32.add (global.get $jpegComponents) (i32.shl (local.get $i) (i32.const 5))))
  (func $jfQuant (param $i i32) (result i32)
    (if (i32.ge_u (local.get $i) (i32.const 4)) (then unreachable))
    (i32.add (global.get $jpegQuantizers) (i32.shl (local.get $i) (i32.const 7))))
  (func $jfTable (param $i i32) (result i32)
    (i32.add (global.get $jpegDecoders) (i32.mul (local.get $i) (i32.const 2560))))
  (func $jfHas (param $i i32) (result i32)
    (i32.and (global.get $jfTables) (i32.shl (i32.const 1) (local.get $i))))

  (func $jfDht (param $p i32) (param $end i32)
    (local $id i32)
    (loop $table
      (if (i32.ge_u (local.get $p) (local.get $end)) (then unreachable))
      (local.set $id (i32.load8_u (local.get $p)))
      (if (i32.and (local.get $id) (i32.const 236)) (then unreachable))
      (if (i32.and (local.get $id) (i32.const 16)) (then (local.set $id (i32.sub (local.get $id) (i32.const 12)))))
      (local.set $p (i32.add (local.get $p) (i32.const 1)))
      (local.set $p (i32.add (local.get $p) (call $jpegTable (call $jfTable (local.get $id))
        (local.get $p) (i32.sub (local.get $end) (local.get $p)))))
      (global.set $jfTables (i32.or (global.get $jfTables) (i32.shl (i32.const 1) (local.get $id))))
      (br_if $table (i32.lt_u (local.get $p) (local.get $end)))))

  (func $jfDqt (param $p i32) (param $end i32)
    (local $id i32) (local $wide i32) (local $sample i32) (local $row i32) (local $k i32) (local $v i32)
    (call $jSpan (local.get $end) (i32.const 0))
    (loop $table
      (if (i32.ge_u (local.get $p) (local.get $end)) (then unreachable))
      (local.set $id (i32.load8_u (local.get $p)))
      (if (i32.and (local.get $id) (i32.const 236)) (then unreachable))
      (local.set $wide (i32.shr_u (local.get $id) (i32.const 4)))
      (local.set $id (i32.and (local.get $id) (i32.const 3)))
      ;; An eight-bit array index packs the table number above the
      ;; six-bit natural coefficient index. Scale the combined index once.
      (local.set $row (i32.shl (local.get $id) (i32.const 6)))
      (global.set $jfTables (i32.or (global.get $jfTables) (i32.shl (i32.const 256) (local.get $id))))
      (local.set $p (i32.add (local.get $p) (i32.const 1)))
      (if (i32.lt_u (i32.sub (local.get $end) (local.get $p)) (i32.shl (i32.const 64) (local.get $wide))) (then unreachable))
      (call $jSpan (local.get $p) (i32.shl (i32.const 64) (local.get $wide)))
      (local.set $k (i32.const 0))
      (loop $quant
        (local.set $sample (i32.add (local.get $p) (i32.shl (local.get $k) (local.get $wide))))
        (local.set $v (if (result i32) (local.get $wide)
          (then (call $read16be (local.get $sample))) (else (i32.load8_u (i32.add (local.get $p) (local.get $k))))))
        (if (i32.eqz (local.get $v)) (then unreachable))
        (call $jpeg.jpegQuantizers.i32.store16
          (i32.shl (i32.or (local.get $row) (call $jpeg.dctOrder.i32.load8_u (local.get $k))) (i32.const 1))
          (local.get $v))
        (br_if $quant (i32.lt_u (local.tee $k (i32.add (local.get $k) (i32.const 1))) (i32.const 64))))
      (local.set $p (i32.add (local.get $p) (i32.shl (i32.const 64) (local.get $wide))))
      (br_if $table (i32.lt_u (local.get $p) (local.get $end)))))

  (func $jfFrame (param $p i32) (param $n i32) (param $marker i32) (param $workspace i32)
    (local $w i32) (local $h i32) (local $i i32) (local $c i32) (local $x i32) (local $y i32)
    (local $q i32) (local $samples i32) (local $first i32) (local $id i32) (local $k i32)
    (local $count i32)
    (if (i32.or (global.get $jfCount) (i32.lt_u (local.get $n) (i32.const 6))) (then unreachable))
    ;; Only publish a complete descriptor count to scan and band readers.
    (local.set $count (i32.load8_u offset=5 (local.get $p)))
    (if (i32.or (i32.gt_u (i32.sub (local.get $count) (i32.const 1)) (i32.const 3))
        (i32.eq (local.get $count) (i32.const 2))) (then unreachable))
    (if (i32.ne (local.get $n) (i32.add (i32.const 6) (i32.mul (local.get $count) (i32.const 3)))) (then unreachable))
    (global.set $jfCount (local.get $count))
    (global.set $jfProgressive (i32.eq (local.get $marker) (i32.const 194)))
    (global.set $jfPrecision (i32.load8_u (local.get $p)))
    (if (i32.ne (global.get $jfPrecision) (i32.const 8)) (then
      (if (i32.or (i32.eq (local.get $marker) (i32.const 192)) (i32.ne (global.get $jfPrecision) (i32.const 12))) (then unreachable))
      (loop $scale
        (call $jpeg.dctBasis.f64.store (local.get $i) (f64.mul (call $jpeg.dctBasis.f64.load (local.get $i)) (f64.const 0.25)))
        (br_if $scale (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 8))) (i32.const 512))))))
    (global.set $fileWidth (local.tee $w (call $read16be (i32.add (local.get $p) (i32.const 3)))))
    (global.set $fileHeight (local.tee $h (call $read16be (i32.add (local.get $p) (i32.const 1)))))
    ;; A zero workspace only plans the planes. The stream caller reserves
    ;; space for reduced IDCT strips or direct VP8 tiles before binding them.
    (if (local.get $workspace) (then
      (if (i32.eqz (call $fileSizeOk (local.get $w) (local.get $h))) (then unreachable))))
    (global.set $jfH (i32.const 0))
    (global.set $jfV (i32.const 0))
    (local.set $p (i32.add (local.get $p) (i32.const 6)))
    (local.set $i (i32.const 0))
    (loop $sampling
      (local.set $c (call $jfComponent (local.get $i)))
      (local.set $id (i32.load8_u (local.get $p)))
      (local.set $k (i32.const 0))
      (block $unique (loop $prior
        (br_if $unique (i32.ge_u (local.get $k) (local.get $i)))
        (if (i32.eq (local.get $id) (i32.load offset=24 (call $jfComponent (local.get $k)))) (then unreachable))
        (local.set $k (i32.add (local.get $k) (i32.const 1)))
        (br $prior)))
      (local.set $x (i32.shr_u (i32.load8_u offset=1 (local.get $p)) (i32.const 4)))
      (local.set $y (i32.and (i32.load8_u offset=1 (local.get $p)) (i32.const 15)))
      (local.set $q (i32.load8_u offset=2 (local.get $p)))
      (if (i32.or (i32.gt_u (local.get $q) (i32.const 3)) (i32.or
        (i32.gt_u (i32.sub (local.get $x) (i32.const 1)) (i32.const 3))
        (i32.gt_u (i32.sub (local.get $y) (i32.const 1)) (i32.const 3)))) (then unreachable))
      (i32.store offset=16 (local.get $c) (local.get $x))
      (i32.store offset=20 (local.get $c) (local.get $y))
      (i32.store offset=24 (local.get $c) (local.get $id))
      (i32.store offset=28 (local.get $c) (local.get $q))
      (if (i32.gt_u (local.get $x) (global.get $jfH)) (then (global.set $jfH (local.get $x))))
      (if (i32.gt_u (local.get $y) (global.get $jfV)) (then (global.set $jfV (local.get $y))))
      (local.set $p (i32.add (local.get $p) (i32.const 3)))
      (br_if $sampling (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (global.get $jfCount))))
    (global.set $jfCols (call $jfDiv (local.get $w) (i32.shl (global.get $jfH) (i32.const 3))))
    (global.set $jfRows (call $jfDiv (local.get $h) (i32.shl (global.get $jfV) (i32.const 3))))
    (local.set $first (call $addr (global.get $input) (i32.mul (local.get $w) (local.get $h))))
    (if (i32.gt_u (local.get $workspace) (local.get $first)) (then
      (local.set $first (i32.and (i32.add (local.get $workspace) (i32.const 7)) (i32.const -8)))))
    (local.set $i (i32.const 0))
    (if (i32.eqz (local.get $workspace)) (then (local.set $first (i32.const 0))))
    (loop $planes
      (local.set $c (call $jfComponent (local.get $i)))
      (local.set $x (i32.load offset=16 (local.get $c)))
      (local.set $y (i32.load offset=20 (local.get $c)))
      (i32.store (local.get $c) (i32.add (local.get $first) (local.get $samples)))
      (i32.store offset=4 (local.get $c) (i32.mul (global.get $jfCols) (local.get $x)))
      (i32.store offset=8 (local.get $c) (call $jfDiv (i32.mul (local.get $w) (local.get $x)) (global.get $jfH)))
      (i32.store offset=12 (local.get $c) (call $jfDiv (i32.mul (local.get $h) (local.get $y)) (global.get $jfV)))
      (local.set $samples (i32.add (local.get $samples) (i32.shl
        (i32.mul (i32.load offset=4 (local.get $c)) (i32.mul (global.get $jfRows) (local.get $y))) (i32.const 7))))
      (br_if $planes (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (global.get $jfCount))))
    (global.set $jfBytes (local.get $samples))
    (if (i32.eqz (local.get $workspace)) (then return))
    (call $mmReserve (local.get $first) (local.get $samples))
    (memory.fill (local.get $first) (i32.const 0) (local.get $samples)))

  (func $jpegSegment (param $marker i32) (param $n i32)
    (local $end i32)
    (local.set $end (i32.add (global.get $jpegMarkerBytes) (local.get $n)))
    (if (i32.eq (local.get $marker) (i32.const 196))
      (then (call $jfDht (global.get $jpegMarkerBytes) (local.get $end)))
      (else (call $jfDqt (global.get $jpegMarkerBytes) (local.get $end)))))

  (func $jpegContinue (param $size i32) (param $resume i32) (param $more i32) (param $pos i32) (result i32)
    (call $jpegScan (local.get $pos) (local.get $size)
      (i32.load (global.get $jpegScanState)) (i32.load (i32.add (global.get $jpegScanState) (i32.const 4))) (i32.load (i32.add (global.get $jpegScanState) (i32.const 8)))
      (i32.load (i32.add (global.get $jpegScanState) (i32.const 12))) (i32.load (i32.add (global.get $jpegScanState) (i32.const 16))) (i32.load (i32.add (global.get $jpegScanState) (i32.const 20)))
      (i32.load (i32.add (global.get $jpegScanState) (i32.const 24))) (i32.load (i32.add (global.get $jpegScanState) (i32.const 28))) (global.get $jfPrecision)
      (local.get $resume) (local.get $more)))

  (func $jfScan (param $p i32) (param $n i32) (param $size i32) (result i32)
    (local $pos i32) (local $count i32) (local $start i32) (local $end i32) (local $high i32) (local $low i32)
    (local $cols i32) (local $rows i32) (local $blocks i32) (local $dc i32) (local $ac i32)
    (local $i i32) (local $j i32) (local $k i32) (local $c i32) (local $d i32) (local $level i32)
    (if (i32.lt_u (local.get $n) (i32.const 6)) (then unreachable))
    (local.set $count (i32.load8_u (local.get $p)))
    (if (i32.or (i32.eqz (local.get $count)) (i32.gt_u (local.get $count) (global.get $jfCount))) (then unreachable))
    (if (i32.ne (local.get $n) (i32.add (i32.const 4) (i32.shl (local.get $count) (i32.const 1)))) (then unreachable))
    (local.set $pos (i32.add (local.get $p) (local.get $n)))
    (local.set $start (i32.load8_u (i32.sub (local.get $pos) (i32.const 3))))
    (local.set $end (i32.load8_u (i32.sub (local.get $pos) (i32.const 2))))
    (local.set $low (i32.load8_u (i32.sub (local.get $pos) (i32.const 1))))
    (local.set $high (i32.shr_u (local.get $low) (i32.const 4)))
    (local.set $low (i32.and (local.get $low) (i32.const 15)))
    (if (global.get $jfProgressive)
      (then
        (if (i32.or (i32.gt_u (local.get $end) (i32.const 63)) (i32.gt_u (local.get $start) (local.get $end))) (then unreachable))
        (if (select (i32.ne (local.get $count) (i32.const 1)) (local.get $end) (local.get $start)) (then unreachable))
        (if (i32.or (i32.gt_u (local.get $low) (i32.const 13)) (i32.gt_u (local.get $high) (i32.const 13))) (then unreachable))
        (if (local.get $high) (then (if (i32.ne (local.get $high) (i32.add (local.get $low) (i32.const 1))) (then unreachable)))))
      (else (if (i32.or (i32.or (local.get $low) (local.get $high))
           (i32.or (local.get $start) (i32.ne (local.get $end) (i32.const 63)))) (then unreachable))))
    (local.set $cols (global.get $jfCols))
    (local.set $rows (global.get $jfRows))
    (local.set $d (global.get $jpegScanPlanes))
    (loop $components
      (local.set $j (i32.const 0))
      (block $found (loop $find
        (if (i32.ge_u (local.get $j) (global.get $jfCount)) (then unreachable))
        (local.set $c (call $jfComponent (local.get $j)))
        (br_if $found (i32.eq (i32.load offset=24 (local.get $c)) (i32.load8_u offset=1 (local.get $p))))
        (local.set $j (i32.add (local.get $j) (i32.const 1)))
        (br $find)))
      (local.set $dc (i32.shr_u (i32.load8_u offset=2 (local.get $p)) (i32.const 4)))
      (local.set $ac (i32.and (i32.load8_u offset=2 (local.get $p)) (i32.const 15)))
      (if (i32.gt_u (i32.or (local.get $dc) (local.get $ac)) (i32.const 3)) (then unreachable))
      (local.set $ac (i32.add (local.get $ac) (i32.const 4)))
      (if (i32.eqz (i32.or (i32.or (local.get $start) (local.get $high)) (call $jfHas (local.get $dc)))) (then unreachable))
      (if (local.get $end) (then (if (i32.eqz (call $jfHas (local.get $ac))) (then unreachable))))
      (if (i32.eqz (call $jfHas (i32.add (i32.const 8) (i32.load offset=28 (local.get $c))))) (then unreachable))
      (local.set $k (local.get $start))
      ;; A progressive component retains its first quantizer across scans.
      (if (i32.eqz (call $jpeg.jpegSeen.i32.load8_u (local.get $j))) (then
        (memory.copy (i32.add (global.get $jpegScanSteps) (i32.shl (local.get $j) (i32.const 7)))
          (call $jfQuant (i32.load offset=28 (local.get $c))) (i32.const 128))
        (call $jpeg.jpegSeen.i32.store8 (local.get $j) (i32.const 1))))
      (loop $levels
        (local.set $level (i32.add (local.get $k) (i32.shl (local.get $j) (i32.const 6))))
        (if (i32.ne (call $jpeg.jpegApproximation.i32.load8_u (local.get $level))
          (select (local.get $high) (i32.const 255) (local.get $high))) (then unreachable))
        (call $jpeg.jpegApproximation.i32.store8 (local.get $level) (local.get $low))
        (br_if $levels (i32.le_u (local.tee $k (i32.add (local.get $k) (i32.const 1))) (local.get $end))))
      (i64.store (local.get $d) (i64.load (local.get $c)))
      (if (i32.eq (local.get $count) (i32.const 1))
        (then
          (i64.store offset=8 (local.get $d) (i64.const 0x100000001))
          (local.set $cols (call $jfDiv (i32.load offset=8 (local.get $c)) (i32.const 8)))
          (local.set $rows (call $jfDiv (i32.load offset=12 (local.get $c)) (i32.const 8))))
        (else
          (i64.store offset=8 (local.get $d) (i64.load offset=16 (local.get $c)))
          (local.set $blocks (i32.add (local.get $blocks)
            (i32.mul (i32.load offset=16 (local.get $c)) (i32.load offset=20 (local.get $c)))))))
      ;; Retain table numbers across scan suspension, never raw addresses.
      (i32.store offset=16 (local.get $d) (local.get $dc))
      (i32.store offset=20 (local.get $d) (local.get $ac))
      (local.set $d (i32.add (local.get $d) (i32.const 32)))
      (local.set $p (i32.add (local.get $p) (i32.const 2)))
      (br_if $components (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (local.get $count))))
    (if (i32.gt_u (local.get $blocks) (i32.const 10)) (then unreachable))
    (if (i32.le_s (local.get $size) (i32.const 0)) (then
      (i32.store (global.get $jpegScanState) (local.get $cols))
      (i32.store (i32.add (global.get $jpegScanState) (i32.const 4)) (local.get $rows))
      (i32.store (i32.add (global.get $jpegScanState) (i32.const 8)) (local.get $count))
      (i32.store (i32.add (global.get $jpegScanState) (i32.const 12)) (i32.sub (i32.const 0) (local.get $size)))
      (i32.store (i32.add (global.get $jpegScanState) (i32.const 16)) (local.get $start))
      (i32.store (i32.add (global.get $jpegScanState) (i32.const 20)) (local.get $end))
      (i32.store (i32.add (global.get $jpegScanState) (i32.const 24)) (local.get $high))
      (i32.store (i32.add (global.get $jpegScanState) (i32.const 28)) (local.get $low))
      (i32.store (i32.add (global.get $jpegScanState) (i32.const 32)) (select (i32.load offset=20 (local.get $c)) (i32.const 1) (i32.eq (local.get $count) (i32.const 1))))
      ;; A sequential scan carrying every component can stream directly.
      (return (i32.and (i32.eqz (global.get $jfProgressive)) (i32.eq (local.get $count) (global.get $jfCount))))))
    (i32.add (global.get $input) (call $jpegScan (i32.sub (local.get $pos) (global.get $input))
      (local.get $size) (local.get $cols) (local.get $rows) (local.get $count) (global.get $jfInterval)
      (local.get $start) (local.get $end) (local.get $high) (local.get $low) (global.get $jfPrecision)
      (i32.const 0) (i32.const 0))))

  ;; Reduced 4x4, 2x2 and 1x1 bases. Keep the same rounding as the full IDCT.
  (data $jpegReduced
    "\cd\3b\7f\66\9e\a0\d6\3f\cd\3b\7f\66\9e\a0\d6\3f\cd\3b\7f\66\9e\a0\d6\3f\cd\3b\7f\66\9e\a0\d6\3f\cd\3b\7f\66\9e\a0\d6\3f\cd\3b\7f\66\9e\a0\d6\3f\cd\3b\7f\66\9e\a0\d6\3f\cd\3b\7f\66\9e\a0\d6\3f"
    "\46\8d\32\cf\6b\90\dd\3f\64\a9\ae\a6\e2\7d\c8\3f\62\a9\ae\a6\e2\7d\c8\bf\46\8d\32\cf\6b\90\dd\bf\47\8d\32\cf\6b\90\dd\bf\6d\a9\ae\a6\e2\7d\c8\bf\67\a9\ae\a6\e2\7d\c8\3f\44\8d\32\cf\6b\90\dd\3f"
    "\cd\3b\7f\66\9e\a0\d6\3f\cc\3b\7f\66\9e\a0\d6\bf\ce\3b\7f\66\9e\a0\d6\bf\cb\3b\7f\66\9e\a0\d6\3f\ce\3b\7f\66\9e\a0\d6\3f\c5\3b\7f\66\9e\a0\d6\bf\c9\3b\7f\66\9e\a0\d6\bf\c4\3b\7f\66\9e\a0\d6\3f"
    "\64\a9\ae\a6\e2\7d\c8\3f\47\8d\32\cf\6b\90\dd\bf\44\8d\32\cf\6b\90\dd\3f\65\a9\ae\a6\e2\7d\c8\bf\71\a9\ae\a6\e2\7d\c8\bf\46\8d\32\cf\6b\90\dd\3f\43\8d\32\cf\6b\90\dd\bf\5f\a9\ae\a6\e2\7d\c8\3f"
    "\07\5c\14\33\26\a6\81\3c\0a\8a\9e\4c\39\79\9a\bc\09\73\d9\bf\af\0f\a6\3c\0c\a1\63\d9\c2\e2\ae\bc\88\e7\76\f9\ea\da\b3\3c\a2\ff\8e\21\1d\11\d6\bc\3a\75\7f\f6\00\a9\c1\bc\23\8b\f1\e7\e1\45\d8\bc"
    "\62\a9\ae\a6\e2\7d\c8\bf\44\8d\32\cf\6b\90\dd\3f\46\8d\32\cf\6b\90\dd\bf\73\a9\ae\a6\e2\7d\c8\3f\5f\a9\ae\a6\e2\7d\c8\3f\48\8d\32\cf\6b\90\dd\bf\4e\8d\32\cf\6b\90\dd\3f\7d\a9\ae\a6\e2\7d\c8\bf"
    "\cc\3b\7f\66\9e\a0\d6\bf\ce\3b\7f\66\9e\a0\d6\3f\c4\3b\7f\66\9e\a0\d6\3f\cb\3b\7f\66\9e\a0\d6\bf\c2\3b\7f\66\9e\a0\d6\bf\cd\3b\7f\66\9e\a0\d6\3f\bf\3b\7f\66\9e\a0\d6\3f\d0\3b\7f\66\9e\a0\d6\bf"
    "\46\8d\32\cf\6b\90\dd\bf\65\a9\ae\a6\e2\7d\c8\bf\73\a9\ae\a6\e2\7d\c8\3f\4d\8d\32\cf\6b\90\dd\3f\48\8d\32\cf\6b\90\dd\3f\57\a9\ae\a6\e2\7d\c8\3f\81\a9\ae\a6\e2\7d\c8\bf\44\8d\32\cf\6b\90\dd\bf"
    "\cd\3b\7f\66\9e\a0\d6\3f\cd\3b\7f\66\9e\a0\d6\3f\cd\3b\7f\66\9e\a0\d6\3f\cd\3b\7f\66\9e\a0\d6\3f\cd\3b\7f\66\9e\a0\d6\3f\cd\3b\7f\66\9e\a0\d6\3f\cd\3b\7f\66\9e\a0\d6\3f\cd\3b\7f\66\9e\a0\d6\3f"
    "\cd\3b\7f\66\9e\a0\d6\3f\cc\3b\7f\66\9e\a0\d6\bf\ce\3b\7f\66\9e\a0\d6\bf\cb\3b\7f\66\9e\a0\d6\3f\ce\3b\7f\66\9e\a0\d6\3f\c5\3b\7f\66\9e\a0\d6\bf\c9\3b\7f\66\9e\a0\d6\bf\c4\3b\7f\66\9e\a0\d6\3f"
    "\07\5c\14\33\26\a6\81\3c\0a\8a\9e\4c\39\79\9a\bc\09\73\d9\bf\af\0f\a6\3c\0c\a1\63\d9\c2\e2\ae\bc\88\e7\76\f9\ea\da\b3\3c\a2\ff\8e\21\1d\11\d6\bc\3a\75\7f\f6\00\a9\c1\bc\23\8b\f1\e7\e1\45\d8\bc"
    "\cc\3b\7f\66\9e\a0\d6\bf\ce\3b\7f\66\9e\a0\d6\3f\c4\3b\7f\66\9e\a0\d6\3f\cb\3b\7f\66\9e\a0\d6\bf\c2\3b\7f\66\9e\a0\d6\bf\cd\3b\7f\66\9e\a0\d6\3f\bf\3b\7f\66\9e\a0\d6\3f\d0\3b\7f\66\9e\a0\d6\bf"
    "\00\00\00\00\00\00\e0\bf\00\00\00\00\00\00\e0\bf\00\00\00\00\00\00\e0\bf\00\00\00\00\00\00\e0\bf\00\00\00\00\00\00\e0\bf\00\00\00\00\00\00\e0\bf\00\00\00\00\00\00\e0\bf\00\00\00\00\00\00\e0\bf"
    "\ce\3b\7f\66\9e\a0\d6\bf\c4\3b\7f\66\9e\a0\d6\3f\cc\3b\7f\66\9e\a0\d6\3f\c0\3b\7f\66\9e\a0\d6\bf\d0\3b\7f\66\9e\a0\d6\bf\d3\3b\7f\66\9e\a0\d6\3f\ea\3b\7f\66\9e\a0\d6\3f\b9\3b\7f\66\9e\a0\d6\bf"
    "\0a\8a\9e\4c\39\79\9a\bc\88\e7\76\f9\ea\da\b3\3c\23\8b\f1\e7\e1\45\d8\bc\6e\8e\ea\b9\db\ab\b1\bc\a6\2d\19\3b\30\e4\de\bc\39\f7\67\25\bb\9a\a1\3c\14\68\20\47\3f\c1\e2\bc\d3\42\a9\6f\4b\a3\c1\3c"
    "\cb\3b\7f\66\9e\a0\d6\3f\cb\3b\7f\66\9e\a0\d6\bf\c0\3b\7f\66\9e\a0\d6\bf\e7\3b\7f\66\9e\a0\d6\3f\d2\3b\7f\66\9e\a0\d6\3f\d6\3b\7f\66\9e\a0\d6\bf\b5\3b\7f\66\9e\a0\d6\bf\c5\3b\7f\66\9e\a0\d6\3f"
    "\cd\3b\7f\66\9e\a0\d6\3f\cd\3b\7f\66\9e\a0\d6\3f\cd\3b\7f\66\9e\a0\d6\3f\cd\3b\7f\66\9e\a0\d6\3f\cd\3b\7f\66\9e\a0\d6\3f\cd\3b\7f\66\9e\a0\d6\3f\cd\3b\7f\66\9e\a0\d6\3f\cd\3b\7f\66\9e\a0\d6\3f"
    "\07\5c\14\33\26\a6\81\3c\0a\8a\9e\4c\39\79\9a\bc\09\73\d9\bf\af\0f\a6\3c\0c\a1\63\d9\c2\e2\ae\bc\88\e7\76\f9\ea\da\b3\3c\a2\ff\8e\21\1d\11\d6\bc\3a\75\7f\f6\00\a9\c1\bc\23\8b\f1\e7\e1\45\d8\bc"
    "\00\00\00\00\00\00\e0\bf\00\00\00\00\00\00\e0\bf\00\00\00\00\00\00\e0\bf\00\00\00\00\00\00\e0\bf\00\00\00\00\00\00\e0\bf\00\00\00\00\00\00\e0\bf\00\00\00\00\00\00\e0\bf\00\00\00\00\00\00\e0\bf"
    "\0a\8a\9e\4c\39\79\9a\bc\88\e7\76\f9\ea\da\b3\3c\23\8b\f1\e7\e1\45\d8\bc\6e\8e\ea\b9\db\ab\b1\bc\a6\2d\19\3b\30\e4\de\bc\39\f7\67\25\bb\9a\a1\3c\14\68\20\47\3f\c1\e2\bc\d3\42\a9\6f\4b\a3\c1\3c"
    "\00\00\00\00\00\00\e0\3f\00\00\00\00\00\00\e0\3f\00\00\00\00\00\00\e0\3f\00\00\00\00\00\00\e0\3f\00\00\00\00\00\00\e0\3f\00\00\00\00\00\00\e0\3f\00\00\00\00\00\00\e0\3f\00\00\00\00\00\00\e0\3f"
    "\09\73\d9\bf\af\0f\a6\3c\23\8b\f1\e7\e1\45\d8\bc\d5\c0\c0\40\91\b1\a1\bc\54\22\ef\e3\dc\a6\e1\bc\d3\42\a9\6f\4b\a3\c1\3c\d4\01\35\58\6e\aa\d1\3c\bb\56\f0\65\5f\f6\f4\3c\d8\db\db\c3\b4\ae\ec\bc"
    "\00\00\00\00\00\00\e0\bf\00\00\00\00\00\00\e0\bf\00\00\00\00\00\00\e0\bf\00\00\00\00\00\00\e0\bf\00\00\00\00\00\00\e0\bf\00\00\00\00\00\00\e0\bf\00\00\00\00\00\00\e0\bf\00\00\00\00\00\00\e0\bf"
    "\0c\a1\63\d9\c2\e2\ae\bc\6e\8e\ea\b9\db\ab\b1\bc\54\22\ef\e3\dc\a6\e1\bc\3b\cb\8d\9f\9a\c1\f2\3c\a5\d5\df\96\c9\81\ca\3c\71\fd\e8\ea\cb\77\da\3c\6d\79\50\28\1f\8c\f0\bc\09\32\65\a8\d2\16\d6\bc")

  (func $jfPixelLayout (result i32 i32)
    (local $rgb i32) (local $layout i32) (local $x i32) (local $y i32)
    (local.set $rgb (i32.eqz (global.get $jfAdobe)))
    (if (i32.and (i32.eq (global.get $jfAdobe) (i32.const -1)) (i32.eq (global.get $jfCount) (i32.const 3))) (then
      (local.set $rgb (i32.and (i32.eq (i32.load offset=24 (global.get $jpegComponents)) (i32.const 82))
        (i32.and (i32.eq (i32.load offset=56 (global.get $jpegComponents)) (i32.const 71)) (i32.eq (i32.load offset=88 (global.get $jpegComponents)) (i32.const 66)))))))
    (if (i32.eq (global.get $jfCount) (i32.const 1)) (then (local.set $layout (i32.const 4))))
    (if (i32.and (i32.eq (global.get $jfCount) (i32.const 3))
        (i32.and (i32.eq (i32.load offset=16 (global.get $jpegComponents)) (global.get $jfH))
          (i32.eq (i32.load offset=20 (global.get $jpegComponents)) (global.get $jfV)))) (then
      (if (i64.eq (i64.load offset=48 (global.get $jpegComponents)) (i64.load offset=80 (global.get $jpegComponents))) (then
        (local.set $x (i32.load offset=48 (global.get $jpegComponents)))
        (local.set $y (i32.load offset=52 (global.get $jpegComponents)))
        (if (i32.eqz (i32.or (i32.rem_u (global.get $jfH) (local.get $x))
            (i32.rem_u (global.get $jfV) (local.get $y)))) (then
          (local.set $layout (call $jfLayout (i32.div_u (global.get $jfH) (local.get $x))
            (i32.div_u (global.get $jfV) (local.get $y)) (local.get $rgb)))))))))
    (local.get $rgb) (local.get $layout))

  (func $jfPixels (export "jpegPixels") (param $shift i32) (param $adobe i32) (result i32)
    (call $jfPixelRows (local.get $shift) (local.get $adobe) (i32.const 0) (i32.const 0)))

  (func $jfPixelRows (param $shift i32) (param $adobe i32) (param $skip i32) (param $end i32) (result i32)
    (local $i i32) (local $c i32) (local $d i32) (local $rgb i32) (local $layout i32)
    (local $scale i32) (local $pack i32)
    (local $first i32) (local $last i32) (local $cols i32) (local $base i32)
    (if (i32.eqz (global.get $jfCount)) (then unreachable))
    (global.set $jfAdobe (local.get $adobe))
    (local.set $scale (i32.shl (i32.const 1) (local.get $shift)))
    (if (i32.or (local.get $shift) (global.get $jCache)) (then
      (if (local.get $shift) (then (memory.init $jpegReduced (global.get $dctBasis)
        (i32.shl (i32.sub (local.get $shift) (i32.const 1)) (i32.const 9)) (i32.const 512)))
        (else (memory.init $jpegBasis (global.get $dctBasis) (i32.const 0) (i32.const 512))))
      (if (i32.eq (global.get $jfPrecision) (i32.const 12)) (then
        (loop $normalize
          (call $jpeg.dctBasis.f64.store (local.get $i) (f64.mul (call $jpeg.dctBasis.f64.load (local.get $i)) (f64.const 0.25)))
          (br_if $normalize (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 8))) (i32.const 512))))
        (local.set $i (i32.const 0))))))
    (call $jfPixelLayout) (local.set $layout) (local.set $rgb)
    (local.set $pack (select (local.get $shift) (i32.const 0) (local.get $layout)))
    (local.set $d (global.get $jpegScanPlanes))
    (loop $idct
      (if (i32.eq (call $jpeg.jpegApproximation.i32.load8_u (i32.shl (local.get $i) (i32.const 6))) (i32.const 255)) (then unreachable))
      (local.set $c (call $jfComponent (local.get $i)))
      (if (i32.eqz (global.get $jCache)) (then
        (memory.copy (global.get $jpegSteps) (i32.add (global.get $jpegScanSteps) (i32.shl (local.get $i) (i32.const 7))) (i32.const 128))
        ;; Only vertically subsampled chroma reads past the output rows.
        ;; Keep whole packed tiles at the leading edge of a reduced IDCT.
        (local.set $cols (i32.load offset=4 (local.get $c)))
        (local.set $last (call $ceilShift (i32.load offset=12 (local.get $c)) (i32.const 3)))
        (local.set $first (i32.const 0))
        (if (i32.and (i32.ne (local.get $layout) (i32.const 0)) (i32.gt_u (local.get $end) (local.get $skip))) (then
          (if (i32.or (i32.eqz (local.get $i)) (i32.ne (local.get $layout) (i32.const 2))) (then
            (local.set $first (i32.shl (i32.shr_u (local.get $skip) (i32.const 3)) (local.get $shift)))
            (local.set $last (call $minU (local.get $last) (call $ceilShift (i32.shl (local.get $end) (local.get $shift)) (i32.const 3))))))))
        (if (i32.ge_u (local.get $first) (local.get $last)) (then unreachable))
        (local.set $base (i32.add (i32.load (local.get $c))
          (i32.shl (i32.mul (local.get $first) (local.get $cols)) (i32.const 7))))
        (call $jpegIDCT (local.get $base)
          (i32.mul (local.get $cols) (i32.sub (local.get $last) (local.get $first)))
          (local.get $shift) (select (i32.load offset=4 (local.get $c)) (i32.const 0) (local.get $pack)))))
      (v128.store (local.get $d) (v128.load (local.get $c)))
      (if (local.get $pack) (then
        (i32.store offset=4 (local.get $d) (call $jfDiv (i32.load offset=4 (local.get $d)) (local.get $scale)))
        (if (local.get $first) (then
          (i32.store (local.get $d) (i32.sub (local.get $base)
            (i32.shl (i32.mul (i32.shr_u (local.get $first) (local.get $shift))
              (i32.load offset=4 (local.get $d))) (i32.const 7))))))))
      (i32.store offset=8 (local.get $d) (call $jfDiv (i32.load offset=8 (local.get $d)) (local.get $scale)))
      (i32.store offset=12 (local.get $d) (call $jfDiv (i32.load offset=12 (local.get $d)) (local.get $scale)))
      (f64.store offset=16 (local.get $d) (f64.div (f64.convert_i32_u (i32.load offset=16 (local.get $c))) (f64.convert_i32_u (global.get $jfH))))
      (f64.store offset=24 (local.get $d) (f64.div (f64.convert_i32_u (i32.load offset=20 (local.get $c))) (f64.convert_i32_u (global.get $jfV))))
      (local.set $d (i32.add (local.get $d) (i32.const 32)))
      (br_if $idct (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (global.get $jfCount))))
    (i32.or (local.get $layout) (i32.shl (select (i32.eq (global.get $jfAdobe) (i32.const 2)) (i32.eqz (local.get $rgb)) (i32.eq (global.get $jfCount) (i32.const 4))) (i32.const 8))))

  (func $jfRender
    (local $mode i32)
    (local.set $mode (call $jfPixels (i32.const 0) (global.get $jfAdobe)))
    (call $jpegRender (global.get $input) (global.get $fileWidth) (global.get $fileHeight) (global.get $jfCount)
      (i32.shr_u (local.get $mode) (i32.const 8))
      (global.get $jfAdobe) (i32.and (local.get $mode) (i32.const 255)) (i32.const 0)))

  (func $jfLayout (param $x i32) (param $y i32) (param $rgb i32) (result i32)
    (if (i32.eq (i32.or (local.get $x) (local.get $y)) (i32.const 1))
      (then (return (select (i32.const 5) (i32.const 1) (local.get $rgb)))))
    (if (i32.or (local.get $rgb) (i32.ne (local.get $x) (i32.const 2))) (then (return (i32.const 0))))
    (if (i32.eq (local.get $y) (i32.const 2)) (then (return (i32.const 2))))
    (i32.mul (i32.const 3) (i32.eq (local.get $y) (i32.const 1))))

  (func $fileReadJpeg (param $size i32) (result i32)
    (local $p i32) (local $end i32) (local $marker i32) (local $n i32) (local $next i32)
    (local $parts i32) (local $icc i32) (local $count i32) (local $seq i32) (local $pos i32)
    (local $profile i32) (local $pixels i32) (local $cmyk i32) (local $ok i32)
    (call $jfStart)
    (memory.fill (i32.const 0) (i32.const 0) (i32.const 2048))
    (local.set $p (i32.add (global.get $input) (i32.const 2)))
    (local.set $end (i32.add (global.get $input) (local.get $size)))
    (loop $markers
      (if (i32.ge_u (local.get $p) (local.get $end)) (then unreachable))
      (if (i32.ne (i32.load8_u (local.get $p)) (i32.const 255)) (then unreachable))
      (loop $padding
        (if (i32.ge_u (local.tee $p (i32.add (local.get $p) (i32.const 1))) (local.get $end)) (then unreachable))
        (br_if $padding (i32.eq (local.tee $marker (i32.load8_u (local.get $p))) (i32.const 255))))
      (local.set $p (i32.add (local.get $p) (i32.const 1)))
      (if (i32.eq (local.get $marker) (i32.const 217)) (then
        (if (i32.eqz (global.get $jfCount)) (then unreachable))
        ;; Collect APP2 chunks before rendering overwrites the JPEG input.
        (if (i32.and (i32.gt_s (local.get $parts) (i32.const 0)) (i32.le_u (local.get $icc) (i32.const 1048576))) (then
          (local.set $profile (i32.add (i32.load (global.get $jpegComponents)) (global.get $jfBytes)))
          (call $mmReserve (local.get $profile) (local.get $icc))
          (local.set $seq (i32.const 8))
          (loop $join
            (if (i32.eqz (i32.load (local.get $seq)))
              (then (local.set $profile (i32.const 0)))
              (else
                (memory.copy (i32.add (local.get $profile) (local.get $pos)) (i32.load (local.get $seq)) (i32.load offset=4 (local.get $seq)))
                (local.set $pos (i32.add (local.get $pos) (i32.load offset=4 (local.get $seq))))
                (br_if $join (i32.le_u (local.tee $seq (i32.add (local.get $seq) (i32.const 8))) (local.get $parts))))))))
        (call $jfRender)
        (local.set $pixels (i32.shl (i32.mul (global.get $fileWidth) (global.get $fileHeight)) (i32.const 2)))
        (local.set $cmyk (i32.eq (global.get $jfCount) (i32.const 4)))
        (if (local.get $profile) (then
          (local.set $ok (call $iccProfile (local.get $profile) (local.get $icc) (local.get $pixels) (local.get $cmyk)))))
        (if (i32.and (local.get $cmyk) (i32.eqz (local.get $ok))) (then (call $cmyk (local.get $pixels))))
        (return (i32.const 0))))
      (if (i32.lt_u (i32.sub (local.get $end) (local.get $p)) (i32.const 2)) (then unreachable))
      (local.set $n (call $read16be (local.get $p)))
      (local.set $next (i32.add (local.get $p) (local.get $n)))
      (if (i32.or (i32.lt_u (local.get $n) (i32.const 2)) (i32.gt_u (local.get $next) (local.get $end))) (then unreachable))
      (local.set $p (i32.add (local.get $p) (i32.const 2)))
      (local.set $n (i32.sub (local.get $n) (i32.const 2)))
      (if (i32.le_u (i32.sub (local.get $marker) (i32.const 192)) (i32.const 2))
        (then (call $jfFrame (local.get $p) (local.get $n) (local.get $marker) (local.get $end)))
        (else (if (i32.eq (local.get $marker) (i32.const 196))
          (then (call $jfDht (local.get $p) (local.get $next)))
          (else (if (i32.le_u (i32.sub (local.get $marker) (i32.const 192)) (i32.const 15))
            (then (return (i32.const -415))))))))
      (if (i32.and (i32.eq (local.get $marker) (i32.const 226)) (i32.ge_u (local.get $n) (i32.const 14))) (then
        (if (i32.and (i64.eq (i64.load (local.get $p)) (i64.const 0x464f52505f434349))
                     (i32.eq (i32.load offset=8 (local.get $p)) (i32.const 0x00454c49))) (then
          (local.set $seq (i32.shl (i32.load8_u offset=12 (local.get $p)) (i32.const 3)))
          (local.set $count (i32.shl (i32.load8_u offset=13 (local.get $p)) (i32.const 3)))
          (if (i32.eqz (local.get $parts)) (then (local.set $parts (local.get $count))))
          (if (i32.or (i32.or (i32.ne (local.get $parts) (local.get $count)) (i32.eqz (local.get $seq)))
            (i32.or (i32.gt_u (local.get $seq) (local.get $count)) (i32.load (local.get $seq))))
            (then (local.set $parts (i32.const -1)))
            (else
              (i32.store (local.get $seq) (i32.add (local.get $p) (i32.const 14)))
              (i32.store offset=4 (local.get $seq) (i32.sub (local.get $n) (i32.const 14)))
              (local.set $icc (i32.add (local.get $icc) (i32.load offset=4 (local.get $seq))))))))))
      (if (i32.and (i32.eq (local.get $marker) (i32.const 225)) (i32.ge_u (local.get $n) (i32.const 6))) (then
        (if (i32.and (i32.eqz (global.get $fileExif)) (i32.and (i32.eq (i32.load (local.get $p)) (i32.const 0x66697845))
          (i32.eqz (i32.load16_u offset=4 (local.get $p)))))
          (then (global.set $fileExif (call $exifOrientation (local.get $p) (local.get $n)))))))
      (if (i32.eq (local.get $marker) (i32.const 219)) (then (call $jfDqt (local.get $p) (local.get $next))))
      (if (i32.eq (local.get $marker) (i32.const 221)) (then
        (if (i32.ne (local.get $n) (i32.const 2)) (then unreachable))
        (global.set $jfInterval (call $read16be (local.get $p)))))
      (if (i32.and (i32.eq (local.get $marker) (i32.const 238)) (i32.ge_u (local.get $n) (i32.const 12))) (then
        (if (i32.and (i32.eq (i32.load (local.get $p)) (i32.const 0x626f6441)) (i32.eq (i32.load8_u offset=4 (local.get $p)) (i32.const 101)))
          (then (global.set $jfAdobe (i32.load8_u offset=11 (local.get $p)))))))
      (if (i32.eq (local.get $marker) (i32.const 218)) (then
        (local.set $next (call $jfScan (local.get $p) (local.get $n) (local.get $size)))))
      (local.set $p (local.get $next))
      (br $markers))
    unreachable)

  ;; The host only refills the marker window. Repeated FF fill may cross reads.
  (func $jpegFill (export "jpegFill") (param $n i32) (result i32)
    (local $i i32)
    (loop $fill
      (if (i32.ne (i32.load8_u (i32.add (global.get $jpegMarkerBytes) (local.get $i))) (i32.const 255))
        (then (return (local.get $i))))
      (br_if $fill (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (local.get $n))))
    (local.get $n))

  (func $jpegApp (export "jpegApp") (param $marker i32) (param $n i32) (result i32)
    (local $p i32)
    (local.set $p (global.get $inputPrefix))
    (if (i32.and (i32.eq (local.get $marker) (i32.const 225)) (i32.ge_u (local.get $n) (i32.const 6)))
      (then (if (i32.and (i32.eq (i32.load (local.get $p)) (i32.const 0x66697845))
        (i32.eqz (i32.load16_u offset=4 (local.get $p)))) (then (return (i32.const 1))))))
    (if (i32.and (i32.eq (local.get $marker) (i32.const 226)) (i32.ge_u (local.get $n) (i32.const 14)))
      (then (if (i32.and (i64.eq (i64.load (local.get $p)) (i64.const 0x464f52505f434349))
        (i32.eq (i32.load offset=8 (local.get $p)) (i32.const 0x00454c49)))
        (then (return (i32.load16_u offset=12 (local.get $p)))))))
    (if (i32.and (i32.eq (local.get $marker) (i32.const 238)) (i32.ge_u (local.get $n) (i32.const 12)))
      (then (if (i32.and (i32.eq (i32.load (local.get $p)) (i32.const 0x626f6441))
        (i32.eq (i32.load8_u offset=4 (local.get $p)) (i32.const 101)))
        (then (return (i32.load8_u offset=11 (local.get $p)))))))
    (i32.const -1))

  (func $jpegScale (export "jpegScale") (param $w i32) (param $h i32) (param $tw i32) (param $th i32)
    (param $cover i32) (result i32)
    (local $shift i32) (local $x i32) (local $y i32)
    (if (i32.eqz (i32.or (local.get $tw) (local.get $th))) (then (return (i32.const 0))))
    (loop $reduce
      (local.set $x (i32.gt_u (local.get $tw) (local.tee $w (i32.shr_u (local.get $w) (i32.const 1)))))
      (local.set $y (i32.gt_u (local.get $th) (local.tee $h (i32.shr_u (local.get $h) (i32.const 1)))))
      (if (select (i32.or (local.get $x) (local.get $y)) (i32.and (local.get $x) (local.get $y))
        (i32.or (local.get $cover) (i32.or (i32.eqz (local.get $tw)) (i32.eqz (local.get $th)))))
        (then (return (local.get $shift))))
      (br_if $reduce (i32.lt_u (local.tee $shift (i32.add (local.get $shift) (i32.const 1))) (i32.const 3))))
    (local.get $shift))

  ;; A zero action drains a comment or unused APP segment. Negative
  ;; actions carry a reason for an unsupported JPEG coding mode.
  (func $jpegAction (export "jpegAction") (param $p i32) (result i32)
    (local $m i32)
    (local.set $m (i32.load8_u (local.get $p)))
    (if (i32.eq (local.get $m) (i32.const 0xdc)) (then (return (i32.const -1))))
    (if (i32.eq (local.get $m) (i32.const 0xc3)) (then (return (i32.const -2))))
    (if (i32.eq (local.get $m) (i32.const 0xcb)) (then (return (i32.const -2))))
    (if (i32.eq (local.get $m) (i32.const 0xc9)) (then (return (i32.const -3))))
    (if (i32.eq (local.get $m) (i32.const 0xca)) (then (return (i32.const -3))))
    (if (i32.eq (local.get $m) (i32.const 0xcc)) (then (return (i32.const -3))))
    (if (i32.eq (local.get $m) (i32.const 0xde)) (then (return (i32.const -4))))
    (if (i32.eq (local.get $m) (i32.const 0xdf)) (then (return (i32.const -4))))
    (if (i32.eq (local.get $m) (i32.const 0xc5)) (then (return (i32.const -4))))
    (if (i32.eq (local.get $m) (i32.const 0xc6)) (then (return (i32.const -4))))
    (if (i32.eq (local.get $m) (i32.const 0xc7)) (then (return (i32.const -4))))
    (if (i32.eq (local.get $m) (i32.const 0xcd)) (then (return (i32.const -4))))
    (if (i32.eq (local.get $m) (i32.const 0xce)) (then (return (i32.const -4))))
    (if (i32.eq (local.get $m) (i32.const 0xcf)) (then (return (i32.const -4))))
    (if (i32.eq (local.get $m) (i32.const 0xfe)) (then (return (i32.const 0))))
    (if (i32.lt_u (i32.sub (local.get $m) (i32.const 224)) (i32.const 16)) (then
      (if (i32.and (i32.ne (local.get $m) (i32.const 225))
        (i32.and (i32.ne (local.get $m) (i32.const 226)) (i32.ne (local.get $m) (i32.const 238))))
        (then (return (i32.const 0))))))
    (if (i32.eqz (local.get $m)) (then unreachable))
    (local.get $m))

  (func $jpegSof (export "jpegSof") (param $p i32) (param $m i32) (result i32)
    (if (i32.and (i32.eq (local.get $m) (i32.const 192))
      (i32.ne (i32.load8_u (local.get $p)) (i32.const 8))) (then unreachable))
    (call $read16be (i32.add (local.get $p) (i32.const 1))))
