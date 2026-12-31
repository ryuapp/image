  ;; Natural 8x8 order. Tuned offline with ColorVideoVDP, SSIMULACRA2
  ;; and measured JPEG byte costs. Keep DC and the first axial slopes unchanged.
  (data $jpgQuantizers
    ;; Luma
    "\09\0c\10\16\20\24\37\45"
    "\0c\0c\11\17\23\26\37\45"
    "\10\11\16\18\23\31\40\51"
    "\16\17\18\1e\29\38\46\47"
    "\20\21\23\28\35\40\51\4c"
    "\24\26\31\38\40\4b\4c\50"
    "\37\37\40\46\51\4c\50\54"
    "\45\45\51\47\4c\50\54\56"
    ;; Chroma
    "\0a\0f\1d\28\3e\49\68\5f"
    "\0f\13\20\2c\42\4e\68\5f"
    "\1d\20\27\42\5d\61\6a\83"
    "\28\2c\42\54\6f\68\7d\88"
    "\3e\42\5a\6e\63\77\82\91"
    "\49\4e\61\68\77\80\8b\98"
    "\68\68\6b\7d\82\8b\96\a3"
    "\5f\5f\83\88\8f\98\a3\af")
  (data $jpgJfif "\ff\d8\ff\e0\00\10JFIF\00\01\01\00\00\01\00\01\00\00")
  (func $jpegQuality (export "jpegQuality") (param $q i32)
    (local $scale f64) (local $low f64) (local $k i32) (local $v i32) (local $freq i32)
    (call $jpegInit)
    (memory.init $jpgQuantizers (global.get $jpegSteps) (i32.const 0) (i32.const 128))
    (if (i32.eqz (local.get $q)) (then (local.set $q (i32.const 1))))
    (local.set $scale (if (result f64) (i32.lt_u (local.get $q) (i32.const 50))
      (then (f64.div (f64.const 5000) (f64.convert_i32_u (local.get $q))))
      (else (f64.convert_i32_u (i32.sub (i32.const 200) (i32.mul (local.get $q) (i32.const 2)))))))
    ;; Protect block means and the two axial slopes in both components.
    ;; A soft ceiling on their scale keeps the low bands distinct even
    ;; when the high-frequency entries saturate at 255.
    (local.set $low (f64.div (f64.mul (local.get $scale) (f64.const 1500))
      (f64.add (local.get $scale) (f64.const 1500))))
    (loop $quant
      (local.set $freq (i32.and (local.get $k) (i32.const 63)))
      (local.set $v (i32.trunc_sat_f64_u (f64.add (f64.const 0.5) (f64.div
        (f64.mul (f64.convert_i32_u (call $jpeg.jpegSteps.i32.load8_u (local.get $k)))
          (select (local.get $low) (local.get $scale)
            (i32.or (i32.le_u (local.get $freq) (i32.const 1)) (i32.eq (local.get $freq) (i32.const 8)))))
        (f64.const 100)))))
      (if (i32.eqz (local.get $v)) (then (local.set $v (i32.const 1))))
      (call $jpeg.jpegSteps.i32.store8 (local.get $k) (select (i32.const 255) (local.get $v) (i32.gt_u (local.get $v) (i32.const 255))))
      (br_if $quant (i32.lt_u (local.tee $k (i32.add (local.get $k) (i32.const 1))) (i32.const 128)))))

  ;; Reuse idle scratch after FDCT. 513 weights at 0, parent links at
  ;; 2052, sorted queue at 3080..3593. The fixed data at 3600 stays intact.
  (func $jpgNode (param $offset i32) (result i32)
    (local $node i32)
    (local.set $node (call $jpeg.jpgQueueSlots.i32.load16_u (local.get $offset)))
    (if (i32.gt_u (local.get $node) (i32.const 512)) (then unreachable))
    (local.get $node))

  (func $jpgQueue (param $node i32) (param $n i32) (param $weight i32)
    (local $p i32) (local $other i32)
    (call $jpeg.jpgWeights.i32.store (i32.shl (local.get $node) (i32.const 2)) (local.get $weight))
    (local.set $p (i32.shl (local.get $n) (i32.const 1)))
    (block $insert (loop $seek
      (br_if $insert (i32.eqz (local.get $p)))
      (local.set $other (call $jpgNode (i32.sub (local.get $p) (i32.const 2))))
      (br_if $insert (i32.ge_u (call $jpeg.jpgWeights.i32.load (i32.shl (local.get $other) (i32.const 2))) (local.get $weight)))
      (call $jpeg.jpgQueueSlots.i32.store16 (local.get $p) (local.get $other))
      (local.set $p (i32.sub (local.get $p) (i32.const 2)))
      (br $seek)))
    (call $jpeg.jpgQueueSlots.i32.store16 (local.get $p) (local.get $node)))

  (func $jpgCodes (param $hist i32) (param $dst i32) (result i32)
    (local $i i32) (local $n i32) (local $p i32) (local $k i32) (local $v i32)
    (local $floor i32) (local $len i32) (local $a i32) (local $b i32) (local $node i32)
    (local $queue i32) (local $code i32)
    (loop $sort
      (local.set $v (i32.load (call $addr (local.get $hist) (local.get $i))))
      (if (local.get $v) (then
        (call $jpgQueue (local.get $i) (local.get $n) (local.get $v))
        (local.set $n (i32.add (local.get $n) (i32.const 1)))))
      (br_if $sort (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (i32.const 256))))
    (if (i32.eqz (local.get $n)) (then unreachable))
    (local.set $i (i32.const 0))
    (loop $symbols
      (i32.store8 offset=16 (i32.add (local.get $dst) (local.get $i))
        (call $jpeg.jpgQueueSlots.i32.load16_u (i32.shl (local.get $i) (i32.const 1))))
      (br_if $symbols (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (local.get $n))))
    ;; An extra symbol reserves the all-ones code. Raise the frequency
    ;; floor until every depth fits in the JPEG limit of 16 bits.
    (local.set $floor (i32.const 1))
    (loop $retry
      (memory.fill (local.get $dst) (i32.const 0) (i32.const 16))
      (local.set $queue (i32.const 0))
      (loop $leaves
        (local.set $v (i32.const 0))
        (if (i32.lt_u (local.get $queue) (local.get $n)) (then
          (local.set $v (i32.load (call $addr (local.get $hist) (i32.load8_u offset=16 (i32.add (local.get $dst) (local.get $queue))))))))
        ;; The symbol order is already descending. Applying the same
        ;; frequency floor to every leaf preserves it, including ties.
        (call $jpeg.jpgWeights.i32.store (i32.shl (local.get $queue) (i32.const 2))
          (select (local.get $floor) (local.get $v) (i32.lt_u (local.get $v) (local.get $floor))))
        (call $jpeg.jpgQueueSlots.i32.store16 (i32.shl (local.get $queue) (i32.const 1)) (local.get $queue))
        (br_if $leaves (i32.le_u (local.tee $queue (i32.add (local.get $queue) (i32.const 1))) (local.get $n))))
      (local.set $node (local.get $n))
      (loop $merge
        (local.set $node (i32.add (local.get $node) (i32.const 1)))
        (local.set $queue (i32.sub (local.get $queue) (i32.const 1)))
        (local.set $p (i32.shl (local.get $queue) (i32.const 1)))
        (local.set $a (call $jpgNode (local.get $p)))
        (local.set $b (call $jpgNode (i32.sub (local.get $p) (i32.const 2))))
        (call $jpeg.jpgParents.i32.store16 (i32.shl (local.get $a) (i32.const 1)) (local.get $node))
        (call $jpeg.jpgParents.i32.store16 (i32.shl (local.get $b) (i32.const 1)) (local.get $node))
        (call $jpgQueue (local.get $node) (i32.sub (local.get $queue) (i32.const 1))
          (i32.add (call $jpeg.jpgWeights.i32.load (i32.shl (local.get $a) (i32.const 2))) (call $jpeg.jpgWeights.i32.load (i32.shl (local.get $b) (i32.const 2)))))
        (br_if $merge (i32.gt_u (local.get $queue) (i32.const 1))))
      ;; Parents are created after their children. Walking backwards
      ;; replaces each parent link with its depth after one lookup.
      (local.set $i (local.get $node))
      (call $jpeg.jpgParents.i32.store16 (i32.shl (local.get $i) (i32.const 1)) (i32.const 0))
      (local.set $k (i32.const 0))
      (loop $depths
        (local.set $i (i32.sub (local.get $i) (i32.const 1)))
        (local.set $p (call $jpeg.jpgParents.i32.load16_u (i32.shl (local.get $i) (i32.const 1))))
        (if (i32.le_u (local.get $p) (local.get $i)) (then unreachable))
        (if (i32.gt_u (local.get $p) (local.get $node)) (then unreachable))
        (local.set $len (i32.add (i32.const 1)
          (call $jpeg.jpgParents.i32.load16_u (i32.shl (local.get $p) (i32.const 1)))))
        (if (i32.gt_u (local.get $len) (i32.const 16)) (then
          (local.set $floor (i32.shl (local.get $floor) (i32.const 1)))
          (br $retry)))
        (if (i32.gt_u (local.get $i) (local.get $n))
          (then (call $jpeg.jpgParents.i32.store16 (i32.shl (local.get $i) (i32.const 1)) (local.get $len)))
          (else
            (if (i32.gt_u (local.get $len) (local.get $k)) (then (local.set $k (local.get $len))))
            (local.set $p (i32.add (local.get $dst) (i32.sub (local.get $len) (i32.const 1))))
            (i32.store8 (local.get $p) (i32.add (i32.load8_u (local.get $p)) (i32.const 1)))))
        (br_if $depths (local.get $i))))
    (local.set $p (i32.add (local.get $dst) (i32.sub (local.get $k) (i32.const 1))))
    (i32.store8 (local.get $p) (i32.sub (i32.load8_u (local.get $p)) (i32.const 1)))
    (local.set $i (i32.const 0))
    (local.set $len (i32.const 0))
    (loop $length
      (local.set $k (i32.load8_u (i32.add (local.get $dst) (local.get $len))))
      (local.set $len (i32.add (local.get $len) (i32.const 1)))
      (local.set $code (i32.shl (local.get $code) (i32.const 1)))
      (if (local.get $k) (then (loop $codes
        (local.set $v (i32.load8_u offset=16 (i32.add (local.get $dst) (local.get $i))))
        (i32.store (call $addr (local.get $hist) (local.get $v))
          (i32.or (i32.shl (local.get $code) (i32.const 5)) (local.get $len)))
        (local.set $code (i32.add (local.get $code) (i32.const 1)))
        (local.set $i (i32.add (local.get $i) (i32.const 1)))
        (br_if $codes (local.tee $k (i32.sub (local.get $k) (i32.const 1)))))))
      (br_if $length (i32.lt_u (local.get $len) (i32.const 16))))
    (i32.add (local.get $n) (i32.const 16)))

  ;; The entropy writer starts at 16384. Keep marker data below the
  ;; histograms so a stream can copy the header before the first scan.
  (func $jpegHeader (export "jpegHeader") (param $w i32) (param $h i32)
    (param $nx i32) (param $ny i32) (param $gray i32) (result i32)
    (local $p i32) (local $i i32) (local $k i32) (local $n i32) (local $v i32)
    (memory.init $jpgJfif (global.get $jpgJfifPrefix) (i32.const 0) (i32.const 20))
    (memory.init $jpegOrder (global.get $dctOrder) (i32.const 0) (i32.const 64))
    (local.set $p (global.get $jpgMarkers))
    (local.set $n (select (i32.const 1) (i32.const 2) (local.get $gray)))
    (loop $tables
      (i32.store (local.get $p) (i32.const 0x4300dbff))
      (i32.store8 offset=4 (local.get $p) (local.get $i))
      (local.set $k (i32.const 0))
      (loop $dqt
        (local.set $v (i32.add (i32.shl (local.get $i) (i32.const 6)) (call $jpeg.dctOrder.i32.load8_u (local.get $k))))
        (i32.store8 offset=5 (i32.add (local.get $p) (local.get $k)) (call $jpeg.jpegSteps.i32.load8_u (local.get $v)))
        (br_if $dqt (i32.lt_u (local.tee $k (i32.add (local.get $k) (i32.const 1))) (i32.const 64))))
      (local.set $p (i32.add (local.get $p) (i32.const 69)))
      (br_if $tables (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (local.get $n))))
    (i32.store (local.get $p) (select (i32.const 0x0b00c0ff) (i32.const 0x1100c0ff) (local.get $gray)))
    (i32.store8 offset=4 (local.get $p) (i32.const 8))
    (i32.store offset=5 (local.get $p) (call $network32 (i32.or (i32.shl (local.get $h) (i32.const 16)) (local.get $w))))
    (i32.store8 offset=9 (local.get $p) (select (i32.const 1) (i32.const 3) (local.get $gray)))
    (i32.store8 offset=10 (local.get $p) (i32.const 1))
    (i32.store8 offset=11 (local.get $p) (i32.or (i32.shl (local.get $nx) (i32.const 4)) (local.get $ny)))
    (i64.store offset=12 (local.get $p) (i64.const 0x01110301110200))
    (local.set $p (i32.add (local.get $p) (select (i32.const 13) (i32.const 19) (local.get $gray))))
    (local.set $i (i32.const 0))
    (loop $codes
      (local.set $v (call $jpgCodes (i32.add (global.get $jpgHuffman) (i32.shl (local.get $i) (i32.const 10)))
        (i32.add (local.get $p) (i32.const 5))))
      (i32.store16 (local.get $p) (i32.const 0xc4ff))
      (i32.store8 offset=2 (local.get $p) (i32.shr_u (i32.add (local.get $v) (i32.const 3)) (i32.const 8)))
      (i32.store8 offset=3 (local.get $p) (i32.add (local.get $v) (i32.const 3)))
      (i32.store8 offset=4 (local.get $p) (i32.or (i32.shr_u (local.get $i) (i32.const 1))
        (i32.shl (i32.and (local.get $i) (i32.const 1)) (i32.const 4))))
      (local.set $p (i32.add (local.get $p) (i32.add (local.get $v) (i32.const 5))))
      (br_if $codes (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (i32.shl (local.get $n) (i32.const 1)))))
    (i32.store (local.get $p) (select (i32.const 0x0800daff) (i32.const 0x0c00daff) (local.get $gray)))
    (i32.store offset=4 (local.get $p) (select (i32.const 0x101) (i32.const 0x02000103) (local.get $gray)))
    (if (i32.eqz (local.get $gray)) (then
      (i32.store offset=8 (local.get $p) (i32.const 0x110311))
      (local.set $p (i32.add (local.get $p) (i32.const 4)))))
    (i32.store16 offset=8 (local.get $p) (i32.const 63))
    ;; The prefix occupies 20 bytes and the last marker adds 10.
    (i32.sub (local.get $p) (i32.sub (global.get $jpgMarkers) (i32.const 30))))

  ;; Quantization and MCU layout shared by streaming and contiguous output.
  (func $jpegSetup (param $w i32) (param $h i32) (param $quality i32) (result i32)
    (call $jpegBand (local.get $w) (local.get $h) (local.get $quality)
      (call $jpegSampling (local.get $w) (local.get $h) (local.get $quality))))

  (func $jpegBand (export "jpegBand") (param $w i32) (param $h i32) (param $quality i32) (param $mode i32) (result i32)
    (local $gray i32) (local $nx i32) (local $ny i32) (local $order i32)
    (local $cols i32) (local $blocks i32) (local $src i32)
    (if (i32.gt_u (i32.sub (local.get $w) (i32.const 1)) (i32.const 65534)) (then unreachable))
    (if (i32.eqz (local.get $quality)) (then (local.set $quality (i32.const 1))))
    (local.set $gray (i32.eq (local.get $mode) (i32.const 3)))
    (if (local.get $gray) (then (local.set $mode (i32.const 0))))
    (local.set $nx (select (i32.const 2) (i32.const 1) (local.get $mode)))
    (local.set $ny (select (i32.const 2) (i32.const 1) (i32.eq (local.get $mode) (i32.const 1))))
    (local.set $order (i32.mul (local.get $nx) (local.get $ny)))
    (i64.store (global.get $jpgComponentOrder) (i64.const 0))
    (call $jpeg.jpgComponentOrder.i32.store16 (local.get $order) (i32.const 0x0201))
    (if (i32.eqz (local.get $gray)) (then (local.set $order (i32.add (local.get $order) (i32.const 2)))))
    (local.set $cols (call $jfDiv (local.get $w) (i32.shl (local.get $nx) (i32.const 3))))
    (local.set $blocks (i32.mul (local.get $order) (i32.mul (local.get $cols)
      (call $jfDiv (local.get $h) (i32.shl (local.get $ny) (i32.const 3))))))
    ;; Reserve the complete input once. A coefficient block starts after the
    ;; last pixel, independently of the sampling mode and edge padding.
    (if (i32.eqz (local.get $h)) (then unreachable))
    (local.set $src (call $mmExtend (global.get $input)
      (call $mmBytes (i32.mul (local.get $w) (i32.const 4)) (local.get $h))))
    (call $jpegForward (local.get $w) (local.get $h) (local.get $src) (local.get $mode) (local.get $gray)
      (call $mmBytes (local.get $blocks) (i32.const 128)) (local.get $quality))
    (i32.store (global.get $jpgNx) (local.get $nx))
    (i32.store (global.get $jpgNy) (local.get $ny))
    (i32.store (global.get $jpgCols) (local.get $cols))
    (i32.store (global.get $jpgOrder) (local.get $order))
    (local.get $blocks))

  (func $fileJpeg (param $w i32) (param $h i32) (param $quality i32) (result i32)
    (local $cols i32) (local $blocks i32) (local $src i32) (local $n i32) (local $size i32)
    (local $nx i32) (local $ny i32) (local $gray i32) (local $order i32)
    (local.set $blocks (call $jpegSetup (local.get $w) (local.get $h) (local.get $quality)))
    (local.set $nx (i32.load (global.get $jpgNx)))
    (local.set $ny (i32.load (global.get $jpgNy)))
    (local.set $cols (i32.load (global.get $jpgCols)))
    (local.set $order (i32.load (global.get $jpgOrder)))
    (local.set $gray (i32.eq (local.get $order) (i32.const 1)))
    (local.set $src (call $addr (global.get $input) (i32.mul (local.get $w) (local.get $h))))
    (local.set $n (call $jpegHeader (local.get $w) (local.get $h) (local.get $nx) (local.get $ny) (local.get $gray)))
    (global.set $fileOutput (i32.sub (i32.const 16384) (local.get $n)))
    (local.set $size (call $jpegOutputScan (local.get $src) (i32.const 0) (local.get $blocks)
      (local.get $blocks) (local.get $order)
      (i32.sub (local.get $src) (i32.const 448))))
    (if (i32.ne (global.get $jpgCursor) (local.get $blocks)) (then (return (i32.const -413))))
    (i32.store16 offset=16384 (local.get $size) (i32.const 0xd9ff))
    (memory.copy (global.get $fileOutput) (global.get $jpgHeaderBytes) (local.get $n))
    (i32.add (i32.add (local.get $size) (local.get $n)) (i32.const 2)))
