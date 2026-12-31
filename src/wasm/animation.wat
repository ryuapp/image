  (func $rgbaRowBytes (param $w i32) (result i32)
    (if (i32.gt_u (local.get $w) (i32.const 0x3fffffff)) (then unreachable))
    (i32.shl (local.get $w) (i32.const 2)))

  ;; For a subrectangle only the visible bytes of its last row belong
  ;; to the view. The row step can be zero for a single contiguous run.
  (func $canvasSpan (param $p i32) (param $bytes i32) (param $h i32) (param $stride i32)
    (local $last i32)
    (if (i32.eqz (local.get $h)) (then unreachable))
    (local.set $last (i32.sub (local.get $h) (i32.const 1)))
    (if (i32.lt_u (local.get $stride) (local.get $bytes)) (then unreachable))
    (if (i32.gt_u (local.get $last)
          (i32.div_u (i32.sub (i32.const -1) (local.get $bytes)) (local.get $stride))) (then unreachable))
    (call $requireSpan (local.get $p)
      (i32.add (i32.mul (local.get $last) (local.get $stride)) (local.get $bytes)) (call $mainLimit)))

  (func $blit (param $dst i32) (param $src i32) (param $w i32) (param $h i32)
    (param $dstStride i32) (param $srcStride i32)
    (local $bytes i32) (local $y i32)
    (if (i32.eqz (local.get $w)) (then return))
    (local.set $bytes (call $rgbaRowBytes (local.get $w)))
    (call $canvasSpan (local.get $dst) (local.get $bytes) (local.get $h) (local.get $dstStride))
    (call $canvasSpan (local.get $src) (local.get $bytes) (local.get $h) (local.get $srcStride))
    (loop $rows
      (if (i32.ge_u (local.get $y) (local.get $h)) (then return))
      (memory.copy
        (i32.add (local.get $dst) (i32.mul (local.get $y) (local.get $dstStride)))
        (i32.add (local.get $src) (i32.mul (local.get $y) (local.get $srcStride)))
        (local.get $bytes))
      (local.set $y (i32.add (local.get $y) (i32.const 1)))
      (br $rows)))

  (func $clearRect (param $dst i32) (param $w i32) (param $h i32) (param $stride i32) (param $color i32)
    (local $x i32) (local $y i32) (local $p i32)
    (if (i32.eqz (local.get $w)) (then return))
    (if (i32.eq (local.get $h) (i32.const 1))
      (then (local.set $stride (call $rgbaRowBytes (local.get $w)))))
    (call $canvasSpan (local.get $dst) (call $rgbaRowBytes (local.get $w)) (local.get $h) (local.get $stride))
    (loop $line
      (if (i32.ge_u (local.get $y) (local.get $h)) (then return))
      (local.set $x (i32.const 0))
      (local.set $p (i32.add (local.get $dst) (i32.mul (local.get $y) (local.get $stride))))
      (block $done (loop $pixel
        (br_if $done (i32.ge_u (local.get $x) (local.get $w)))
        (i32.store (call $addr (local.get $p) (local.get $x)) (local.get $color))
        (local.set $x (i32.add (local.get $x) (i32.const 1)))
        (br $pixel)))
      (local.set $y (i32.add (local.get $y) (i32.const 1)))
      (br $line)))

  (func $place (export "place") (param $canvas i32) (param $src i32) (param $width i32) (param $height i32)
    (param $x i32) (param $y i32) (param $w i32) (param $h i32) (param $blend i32)
    (param $init i32) (param $color i32)
    (local $dst i32) (local $stride i32) (local $line i32)
    (if (i32.or (i32.or (i32.eqz (local.get $w)) (i32.eqz (local.get $h)))
      (i32.or (i32.gt_u (local.get $w) (local.get $width)) (i32.gt_u (local.get $h) (local.get $height)))) (then unreachable))
    (if (i32.or (i32.gt_u (local.get $x) (i32.sub (local.get $width) (local.get $w)))
      (i32.gt_u (local.get $y) (i32.sub (local.get $height) (local.get $h)))) (then unreachable))
    (local.set $stride (i32.shl (local.get $width) (i32.const 2)))
    (local.set $line (i32.shl (local.get $w) (i32.const 2)))
    (if (local.get $init) (then
      (call $clearRect (local.get $canvas) (local.get $width) (local.get $height) (local.get $stride) (local.get $color))))
    (local.set $dst (call $addr (local.get $canvas) (i32.add (i32.mul (local.get $y) (local.get $width)) (local.get $x))))
    (if (local.get $blend)
      (then (call $composite (local.get $dst) (local.get $src) (local.get $w) (local.get $h) (local.get $stride) (local.get $line) (f32.const 1) (i32.const 0)))
      (else (call $blit (local.get $dst) (local.get $src) (local.get $w) (local.get $h) (local.get $stride) (local.get $line)))))

  (func $disposeRect (param $width i32) (param $x i32) (param $y i32)
    (param $w i32) (param $h i32) (param $color i32)
    (call $clearRect (call $addr (global.get $input) (i32.add (i32.mul (local.get $y) (local.get $width)) (local.get $x)))
      (local.get $w) (local.get $h) (i32.shl (local.get $width) (i32.const 2)) (local.get $color)))

  ;; Convergents of the APNG time fraction, bounded to two unsigned shorts.
  (func $delay (param $ms f64) (result i32)
    (local $a f64) (local $b f64) (local $c f64) (local $d f64)
    (local $x f64) (local $t f64) (local $k f64) (local $n f64) (local $m f64)
    (if (i32.and (f64.le (local.get $ms) (f64.const 65535))
      (f64.eq (local.get $ms) (f64.floor (local.get $ms))))
      (then (return (i32.or (i32.shl (i32.trunc_f64_u (local.get $ms)) (i32.const 16)) (i32.const 1000)))))
    (local.set $x (local.tee $t (f64.div (local.get $ms) (f64.const 1000))))
    (local.set $b (f64.const 1))
    (local.set $c (f64.const 1))
    (block $done (loop $step
      (local.set $k (f64.floor (local.get $x)))
      (local.set $n (f64.add (local.get $a) (f64.mul (local.get $k) (local.get $c))))
      (local.set $m (f64.add (local.get $b) (f64.mul (local.get $k) (local.get $d))))
      (if (f64.gt (f64.max (local.get $n) (local.get $m)) (f64.const 65535)) (then
        (local.set $k (f64.floor (f64.min
          (f64.div (f64.sub (f64.const 65535) (local.get $a)) (local.get $c))
          (f64.div (f64.sub (f64.const 65535) (local.get $b)) (local.get $d)))))
        (local.set $n (f64.add (local.get $a) (f64.mul (local.get $k) (local.get $c))))
        (local.set $m (f64.add (local.get $b) (f64.mul (local.get $k) (local.get $d))))
        (br_if $done (f64.lt (f64.abs (f64.sub (f64.div (local.get $n) (local.get $m)) (local.get $t)))
          (f64.abs (f64.sub (f64.div (local.get $c) (local.get $d)) (local.get $t)))))
        (local.set $n (local.get $c))
        (local.set $m (local.get $d))
        (br $done)))
      (br_if $done (f64.eq (local.get $x) (local.get $k)))
      (br_if $done (f64.le
        (f64.abs (f64.sub (f64.div (f64.mul (local.get $n) (f64.const 1000)) (local.get $m)) (local.get $ms)))
        (f64.mul (f64.const 0x1p-50) (f64.max (f64.const 1) (local.get $ms)))))
      (local.set $a (local.get $c)) (local.set $b (local.get $d))
      (local.set $c (local.get $n)) (local.set $d (local.get $m))
      (local.set $x (f64.div (f64.const 1) (f64.sub (local.get $x) (local.get $k))))
      (br $step)))
    (i32.or (i32.shl (i32.trunc_f64_u (local.get $n)) (i32.const 16)) (i32.trunc_f64_u (local.get $m))))

  (func $pairBE (param $p i32) (param $x i32) (param $y i32)
    (i32.store (local.get $p) (call $network32 (local.get $x)))
    (i32.store offset=4 (local.get $p) (call $network32 (local.get $y))))

  (func $pngControl (export "pngControl") (param $p i32) (param $seq i32) (param $w i32) (param $h i32) (param $ms f64)
    (i32.store (local.get $p) (call $network32 (local.get $seq)))
    (call $pairBE (i32.add (local.get $p) (i32.const 4)) (local.get $w) (local.get $h))
    (i64.store offset=12 (local.get $p) (i64.const 0))
    (i32.store offset=20 (local.get $p) (call $network32 (call $delay (local.get $ms))))
    (i32.store16 offset=24 (local.get $p) (i32.const 0)))

  (func $pngFrame (export "pngFrame") (param $p i32) (param $w i32) (param $h i32) (result f64)
    (local $den i32)
    (call $apSequence (local.get $p))
    (i32.store offset=4 (local.get $p) (call $network32 (i32.load offset=4 (local.get $p))))
    (i32.store offset=12 (local.get $p) (call $network32 (i32.load offset=12 (local.get $p))))
    (if (i32.ge_u (i32.sub (i32.load offset=4 (local.get $p)) (i32.const 1)) (local.get $w)) (then unreachable))
    (if (i32.gt_u (i32.load offset=12 (local.get $p))
      (i32.sub (local.get $w) (i32.load offset=4 (local.get $p)))) (then unreachable))
    (if (i32.and (i32.eqz (global.get $apSeen)) (i32.ne (i32.load offset=4 (local.get $p)) (local.get $w))) (then unreachable))
    (i32.store offset=8 (local.get $p) (call $network32 (i32.load offset=8 (local.get $p))))
    (i32.store offset=16 (local.get $p) (call $network32 (i32.load offset=16 (local.get $p))))
    (if (i32.ge_u (i32.sub (i32.load offset=8 (local.get $p)) (i32.const 1)) (local.get $h)) (then unreachable))
    (if (i32.gt_u (i32.load offset=16 (local.get $p))
      (i32.sub (local.get $h) (i32.load offset=8 (local.get $p)))) (then unreachable))
    (if (i32.and (i32.eqz (global.get $apSeen)) (i32.ne (i32.load offset=8 (local.get $p)) (local.get $h))) (then unreachable))
    (if (i32.or (i32.gt_u (i32.load8_u offset=24 (local.get $p)) (i32.const 2))
      (i32.gt_u (i32.load8_u offset=25 (local.get $p)) (i32.const 1))) (then unreachable))
    (local.set $den (call $read16be (i32.add (local.get $p) (i32.const 22))))
    (f64.div (f64.convert_i32_u (i32.mul (i32.const 1000) (call $read16be (i32.add (local.get $p) (i32.const 20)))))
      (f64.convert_i32_u (select (local.get $den) (i32.const 100) (local.get $den)))))

  (func $webControl (param $p i32) (param $w i32) (param $h i32)
    (param $elapsed f64) (param $ms f64) (param $size i32)
    (i32.store (local.get $p) (i32.const 0x464d4e41))
    (i32.store offset=4 (local.get $p) (i32.add (local.get $size) (i32.const 16)))
    (i64.store offset=8 (local.get $p) (i64.const 0))
    (i32.store offset=14 (local.get $p) (i32.sub (local.get $w) (i32.const 1)))
    (i32.store offset=17 (local.get $p) (i32.sub (local.get $h) (i32.const 1)))
    (i32.store offset=20 (local.get $p) (i32.trunc_f64_u (f64.sub
      (f64.floor (f64.add (f64.add (local.get $elapsed) (local.get $ms)) (f64.const 0.5)))
      (f64.floor (f64.add (local.get $elapsed) (f64.const 0.5))))))
    (i32.store8 offset=23 (local.get $p) (i32.const 2)))

  (func $webAnimHeader (param $p i32) (param $w i32) (param $h i32) (param $loop i32)
    (i32.store (local.get $p) (call $webSwapRB (i32.load (local.get $p))))
    (i32.store16 offset=4 (local.get $p) (local.get $loop))
    (i32.store offset=6 (local.get $p) (i32.const 18))
    (i32.store offset=10 (local.get $p) (i32.sub (local.get $w) (i32.const 1)))
    (i32.store offset=13 (local.get $p) (i32.sub (local.get $h) (i32.const 1))))

  (data $webNames "VP8XANIMANMFRIFFWEBP")
  (func $webTag (param $p i32) (param $name i32) (param $n i32)
    (memory.init $webNames (local.get $p) (i32.shl (local.get $name) (i32.const 2)) (i32.const 4))
    (i32.store offset=4 (local.get $p) (local.get $n)))

  ;; A synthetic inner PNG is decoded for each frame. Its own PNG parser
  ;; can suspend between IDAT chunks, so keep APNG state separate.
  (global $apExpected (mut i32) (i32.const 0))
  (global $apSeq (mut i32) (i32.const 0))
  (global $apSeen (mut i32) (i32.const 0))
  (global $apEnded (mut i32) (i32.const 0))
  (func $apStart (export "apStart")
    (global.set $apExpected (i32.const 0))
    (global.set $apSeq (i32.const 0))
    (global.set $apSeen (i32.const 0))
    (global.set $apEnded (i32.const 0)))
  (func $apCount (export "apCount") (param $p i32) (result i32)
    (global.set $apExpected (call $read32be (local.get $p)))
    (global.get $apExpected))
  (func $apSequence (param $p i32)
    (if (i32.ne (global.get $apSeq) (call $read32be (local.get $p))) (then unreachable))
    (global.set $apSeq (i32.add (global.get $apSeq) (i32.const 1))))
  ;; Outer reader: request a poster, animation control, frame or trailer.
  (func $apRecord (export "apRecord") (param $p i32) (param $frames i32) (result i32)
    (local $id i32)
    (local.set $id (call $pngKind (local.get $p)))
    (if (i32.eq (local.get $id) (i32.const 1)) (then
      (if (i32.or (i32.eqz (global.get $apExpected)) (global.get $apSeen)) (then unreachable))))
    (if (i32.eq (local.get $id) (i32.const 2)) (then
      (if (i32.or (global.get $pngLength) (i32.or (i32.eqz (global.get $apSeen))
        (i32.ne (local.get $frames) (global.get $apExpected)))) (then unreachable))))
    (if (i32.eq (local.get $id) (i32.const 13)) (then
      (if (i32.or (global.get $apExpected) (i32.or (global.get $apSeen)
        (i32.ne (global.get $pngLength) (i32.const 8)))) (then unreachable))))
    (if (i32.eq (local.get $id) (i32.const 14)) (then
      (if (i32.or (i32.ge_u (local.get $frames) (global.get $apExpected))
        (i32.ne (global.get $pngLength) (i32.const 26))) (then unreachable))))
    (if (i32.eq (local.get $id) (i32.const 15)) (then unreachable))
    (local.get $id))
  ;; Return -1 to leave the next control record in the host's window.
  (func $apPayload (export "apPayload") (param $p i32) (param $first i32) (result i32)
    (local $id i32)
    (local.set $id (call $pngKind (local.get $p)))
    (if (i32.eq (local.get $id) (i32.const 1)) (then
      (if (i32.or (i32.eqz (local.get $first)) (global.get $apEnded)) (then unreachable))
      (global.set $apSeen (i32.const 1))
      (return (i32.const 1))))
    (if (global.get $apSeen) (then (global.set $apEnded (i32.const 1))))
    (if (i32.eq (local.get $id) (i32.const 15)) (then
      (if (i32.or (local.get $first) (i32.lt_u (global.get $pngLength) (i32.const 4))) (then unreachable))
      (return (i32.const 2))))
    (select (i32.const -1) (i32.const 0) (i32.or (i32.eq (local.get $id) (i32.const 14))
      (i32.eq (local.get $id) (i32.const 2)))))

  (func $apFrameInfo (export "apFrameInfo") (param $p i32) (param $w i32) (param $h i32)
    (result f64 i32 i32 i32 i32 i32 i32)
    (call $pngFrame (local.get $p) (local.get $w) (local.get $h))
    (i32.load offset=4 (local.get $p)) (i32.load offset=8 (local.get $p))
    (i32.load offset=12 (local.get $p)) (i32.load offset=16 (local.get $p))
    (i32.load8_u offset=24 (local.get $p)) (i32.load8_u offset=25 (local.get $p)))

  (func $webFrameInfo (param $p i32) (param $w i32) (param $h i32)
    (result i32 i32 i32 i32 i32 i32 i32)
    (call $webAnimation (local.get $p) (local.get $w) (local.get $h))
    (i32.load (local.get $p)) (i32.load offset=4 (local.get $p))
    (i32.load offset=8 (local.get $p)) (i32.load offset=12 (local.get $p)) (i32.load offset=16 (local.get $p))
    (i32.and (i32.load offset=20 (local.get $p)) (i32.const 1))
    (i32.eqz (i32.and (i32.load offset=20 (local.get $p)) (i32.const 2))))

  ;; Header, VP8X and ANIM precede all ANMF records. The caller streams
  ;; the frame bodies separately so no full animation buffer is required.
  (func $webAnimPrefix (param $p i32) (param $w i32) (param $h i32)
    (param $loop i32) (param $frames i32) (param $bytes i32)
    (call $webAnimHeader (local.get $p) (local.get $w) (local.get $h) (local.get $loop))
    (memory.copy (i32.add (local.get $p) (i32.const 38)) (local.get $p) (i32.const 6))
    (memory.copy (i32.add (local.get $p) (i32.const 20)) (i32.add (local.get $p) (i32.const 6)) (i32.const 10))
    (call $webTag (local.get $p) (i32.const 3) (i32.add (local.get $bytes)
      (i32.add (i32.const 36) (i32.mul (local.get $frames) (i32.const 24)))))
    (call $webTag (i32.add (local.get $p) (i32.const 8)) (i32.const 4) (i32.const 0))
    (call $webTag (i32.add (local.get $p) (i32.const 12)) (i32.const 0) (i32.const 10))
    (call $webTag (i32.add (local.get $p) (i32.const 30)) (i32.const 1) (i32.const 6)))

  (func $apCrcValid (param $crc i32) (param $p i32) (result i32)
    (i32.eq (i32.xor (local.get $crc) (i32.const -1)) (call $read32be (local.get $p))))

  ;; All formats share the decoded frame budget. Validate the count
  ;; before multiplying, including unsigned acTL counts.
  (func $frameBudget (export "frameBudget") (param $w i32) (param $h i32) (param $n i32) (result i32)
    (if (i32.gt_u (i32.sub (local.get $n) (i32.const 1)) (i32.const 255))
      (then (return (i32.const 0))))
    (i64.le_u (i64.mul (i64.extend_i32_u (local.get $n))
      (i64.mul (i64.extend_i32_u (local.get $w)) (i64.extend_i32_u (local.get $h)))) (i64.const 33554432)))

  ;; 0 composite, 1 reuse as final output, 2 retain a snapshot for the next frame.
  (func $framePlan (export "framePlan") (param $w i32) (param $h i32) (param $fw i32) (param $fh i32)
    (param $blend i32) (param $dispose i32) (param $nw i32) (param $nh i32)
    (param $nextBlend i32) (param $nextDispose i32) (result i32)
    (if (i32.or (i32.or (local.get $blend) (local.get $dispose))
        (i32.or (i32.ne (local.get $w) (local.get $fw)) (i32.ne (local.get $h) (local.get $fh))))
      (then (return (i32.const 0))))
    (if (i32.eqz (local.get $nw)) (then (return (i32.const 1))))
    (select (i32.const 2) (i32.const 1)
      (i32.or (i32.or (local.get $nextBlend) (i32.eq (local.get $nextDispose) (i32.const 2)))
        (i32.or (i32.ne (local.get $nw) (local.get $w)) (i32.ne (local.get $nh) (local.get $h))))))

  (func $gifDisposal (param $more i32) (param $dispose i32)
    (param $transparent i32) (param $bg i32) (result i32 i32 i32)
    (select (local.get $bg) (i32.const 0) (i32.eq (local.get $transparent) (i32.const -1)))
    (i32.and (local.get $more) (i32.eq (local.get $dispose) (i32.const 3)))
    (i32.and (local.get $more) (i32.eq (local.get $dispose) (i32.const 2))))

  (func $frameWindow (param $w i32) (param $fw i32)
    (param $fh i32) (param $y i32) (param $row i32) (result i32 i32 i32 i32 i32)
    (local $rows i32)
    (local.set $rows (call $minU (i32.const 64) (i32.sub (local.get $fh) (local.get $row))))
    (local.get $rows)
    (i32.shl (i32.mul (i32.add (local.get $y) (local.get $row)) (local.get $w)) (i32.const 2))
    (i32.shl (i32.mul (local.get $rows) (local.get $w)) (i32.const 2))
    (i32.shl (i32.mul (local.get $row) (local.get $fw)) (i32.const 2))
    (i32.shl (i32.mul (local.get $rows) (local.get $fw)) (i32.const 2)))

  ;; Keep the original chunk checksum independent of the bounded IDAT
  ;; records delivered to the nested PNG reader. Only the 2016-byte gap
  ;; above the CRC table is free while an inflater is suspended.
  (global $apLeft (mut i32) (i32.const 0))
  (global $apCheck (mut i32) (i32.const 0))
  (global $apNumber (mut i32) (i32.const 0))
  (func $apBegin (export "apBegin") (param $p i32) (param $kind i32)
    (global.set $apCheck (call $crcUpdate (i32.const -1) (i32.add (local.get $p) (i32.const 4)) (i32.const 4)))
    (global.set $apLeft (call $read32be (local.get $p)))
    (global.set $apNumber (i32.eq (local.get $kind) (i32.const 2)))
    (if (local.get $kind) (then (call $ioEnsure (i32.const 2)))))

  ;; After the scan checkpoints, stage 16 CRC batches of 2016 bytes
  ;; plus the IDAT length, type and checksum before the timeline.

  (func $apNeed (export "apNeed") (result i32)
    (select (i32.const 4) (call $minU (global.get $apLeft) (i32.const 32256)) (global.get $apNumber)))

  (func $apBlock (export "apBlock") (param $emit i32) (result i32)
    (local $n i32) (local $i i32) (local $part i32) (local $crc i32)
    (local $head i32)
    (local.set $n (call $apNeed))
    (if (i32.or (i32.gt_u (local.get $n) (global.get $inUsed))
      (i32.gt_u (local.get $n) (global.get $apLeft))) (then unreachable))
    (if (global.get $apNumber) (then
      (call $decStage (global.get $apScratch) (i32.const 4))
      (call $apSequence (global.get $apScratch))
      (global.set $apNumber (i32.const 0))
      (local.set $emit (i32.const 0))))
    (local.set $head (call $inputHead))
    (call $requireSpan (local.get $head) (local.get $n) (call $ioLimit))
    (if (local.get $emit) (then
      (if (i32.lt_u (memory.size $io) (i32.const 2)) (then unreachable))
      (i32.store $io (global.get $apChunk) (call $network32 (local.get $n)))
      (i32.store $io offset=4 (global.get $apChunk) (i32.const 0x54414449))
      (memory.copy $io $io (i32.add (global.get $apChunk) (i32.const 8)) (local.get $head) (local.get $n))
      (i32.store (global.get $apScratch) (i32.const 0x54414449))
      (local.set $crc (call $crcUpdate (i32.const -1) (global.get $apScratch) (i32.const 4)))))
    (loop $copy
      (local.set $part (call $minU (i32.const 2016) (i32.sub (local.get $n) (local.get $i))))
      (memory.copy 0 $io (global.get $apScratch) (i32.add (local.get $head) (local.get $i)) (local.get $part))
      (global.set $apCheck (call $crcUpdate (global.get $apCheck) (global.get $apScratch) (local.get $part)))
      (if (local.get $emit) (then
        (local.set $crc (call $crcUpdate (local.get $crc) (global.get $apScratch) (local.get $part)))))
      (br_if $copy (i32.lt_u (local.tee $i (i32.add (local.get $i) (local.get $part))) (local.get $n))))
    (call $inputDrop (local.get $n))
    (global.set $apLeft (i32.sub (global.get $apLeft) (local.get $n)))
    (if (i32.eqz (local.get $emit)) (then (return (i32.const 0))))
    (call $pipeline.apChunk.i32.store.8 (local.get $n) (call $network32 (i32.xor (local.get $crc) (i32.const -1))))
    (i32.add (local.get $n) (i32.const 12)))

  (func $apEnd (export "apEnd") (param $p i32) (result i32)
    (i32.and (i32.eqz (global.get $apLeft)) (call $apCrcValid (global.get $apCheck) (local.get $p))))

  (func $apHeader (param $p i32) (param $w i32) (param $h i32)
    (call $pairBE (i32.add (local.get $p) (i32.const 16)) (local.get $w) (local.get $h))
    (i32.store offset=29 (local.get $p)
      (call $network32 (call $fileCrc (i32.add (local.get $p) (i32.const 12)) (i32.const 17)))))

  ;; Assemble a synthetic frame directly from the input ring. Keep the
  ;; enclosing record unread for the outer reader. A poster traverses
  ;; the same CRC and sequence checks without publishing output.
  (global $apPhase (mut i32) (i32.const 0))
  (global $apFirst (mut i32) (i32.const 0))
  (global $apFound (mut i32) (i32.const 0))
  (global $apPoster (mut i32) (i32.const 0))

  (func (export "apStreamOpen") (param $poster i32)
    (global.set $apPhase (local.get $poster))
    (global.set $apPoster (local.get $poster))
    (global.set $apFirst (i32.or (local.get $poster) (i32.eqz (global.get $apSeen))))
    (global.set $apFound (i32.const 0)))

  ;; Positive values request lookahead. -1 ancillary, -2 prefix, -3 charge,
  ;; -4 borrowed span in the I/O region, -5 trailer, 0 end.
  (func (export "apStream") (result i32 i32 i32)
    (local $n i32) (local $action i32)
    (loop $next
      (if (i32.le_u (global.get $apPhase) (i32.const 1)) (then
        (if (i32.lt_u (global.get $inUsed) (i32.const 8)) (then
          (return (i32.const 8) (i32.const 0) (i32.const 0))))
        (call $decStage (global.get $apSignature) (i32.const 8))
        (if (i32.eqz (global.get $apPhase)) (then
          (if (i32.eqz (call $apBeforeData (global.get $apSignature))) (then
            (return (i32.const -1) (i32.const 0) (i32.const 0))))
          (global.set $apPhase (i32.const 1))
          (call $apPrefix)
          (return (i32.const -2) (global.get $apSignature) (i32.const 33))))
        (local.set $action (call $apPayload (global.get $apSignature) (global.get $apFirst)))
        (if (i32.lt_s (local.get $action) (i32.const 0)) (then
          (if (i32.eqz (global.get $apFound)) (then unreachable))
          (global.set $apPhase (i32.const 4))
          (if (global.get $apPoster) (then (br $next)))
          (local.set $n (call $writeSmallChunk (i32.const 0x444e4549) (i32.const 0) (i32.const 0)))
          (return (i32.const -5) (global.get $writePtr) (local.get $n))))
        (if (i32.eqz (local.get $action)) (then (return (i32.const -1) (i32.const 0) (i32.const 0))))
        (call $apBegin (global.get $apSignature) (local.get $action))
        (call $inputDrop (i32.const 8))
        (global.set $apPhase (i32.const 2))
        (return (i32.const -3) (i32.const 0) (i32.const 0))))
      (if (i32.eq (global.get $apPhase) (i32.const 2)) (then
        (local.set $n (call $apNeed))
        (if (local.get $n) (then
          (if (i32.lt_u (global.get $inUsed) (local.get $n)) (then
            (return (local.get $n) (i32.const 0) (i32.const 0))))
          (local.set $n (call $apBlock (i32.const 1)))
          (br_if $next (i32.eqz (local.get $n)))
          (global.set $apFound (i32.const 1))
          (br_if $next (global.get $apPoster))
          (return (i32.const -4) (global.get $apChunk) (local.get $n))))
        (global.set $apPhase (i32.const 3))))
      (if (i32.eq (global.get $apPhase) (i32.const 3)) (then
        (if (i32.lt_u (global.get $inUsed) (i32.const 4)) (then
          (return (i32.const 4) (i32.const 0) (i32.const 0))))
        (call $decStage (global.get $apSignature) (i32.const 4))
        (if (i32.eqz (call $apEnd (global.get $apSignature))) (then unreachable))
        (call $inputDrop (i32.const 4))
        (global.set $apPhase (i32.const 1))
        (br $next))))
    (i32.const 0) (i32.const 0) (i32.const 0))

  ;; The current input span remains valid until the next refill. Preserve
  ;; complete records only when the record policy allows them to be replayed.
  (global $recordOffset (mut i32) (i32.const 0))
  (func $recordOpen (result i32 i32 i32 i32 i32)
    (local $id i32) (local $keep i32) (local $at i32)
    (call $decStage (global.get $apSignature) (i32.const 8))
    (call $recordPlan (global.get $apSignature))
    (local.set $keep) (local.set $id)
    (if (i32.lt_s (local.get $keep) (i32.const 0)) (then unreachable))
    (call $apBegin (global.get $apSignature) (i32.const 0))
    (local.set $at (call $inputHead))
    (call $inputDrop (i32.const 8))
    (global.set $recordOffset (i32.const 8))
    (local.get $id) (global.get $apLeft)
    (select (i32.add (global.get $apLeft) (i32.const 12)) (i32.const 0) (local.get $keep))
    (local.get $at) (global.get $recordOffset))

  ;; Keep the source pointer and length together until the copy finishes.
  ;; The input ring advances only after the current span has been consumed.
  (func $recordPull (param $record i32) (result i32)
    (local $n i32) (local $offset i32) (local $trailer i32)
    (local.set $trailer (i32.eqz (global.get $apLeft)))
    (local.set $n (if (result i32) (local.get $trailer)
      (then (i32.const 4)) (else (call $apNeed))))
    (if (i32.gt_u (local.get $n) (global.get $inUsed)) (then (return (local.get $n))))
    (local.set $offset (global.get $recordOffset))
    (if (local.get $record) (then
      (memory.copy 0 $io (call $copySpan (i32.add (local.get $record) (local.get $offset))
        (call $inputHead) (local.get $n) (call $mainLimit) (call $ioLimit)))))
    (if (local.get $trailer) (then
      (call $decStage (global.get $apSignature) (i32.const 4))
      (if (i32.eqz (call $apEnd (global.get $apSignature))) (then unreachable))
      (call $inputDrop (i32.const 4))
      (return (i32.const 0))))
    (drop (call $apBlock (i32.const 0)))
    (global.set $recordOffset (i32.add (local.get $offset) (local.get $n)))
    (i32.const -1))

  ;; The nested PNG reader borrows the same scratch as the outer stream.
  ;; Preserve only the invariant IHDR bytes and logical canvas dimensions.
  (global $arWidth (mut i32) (i32.const 0))
  (global $arHeight (mut i32) (i32.const 0))
  (global $arFrameW (mut i32) (i32.const 0))
  (global $arFrameH (mut i32) (i32.const 0))
  (global $arHead (mut i64) (i64.const 0))
  (global $arType (mut i64) (i64.const 0))
  (global $arTail (mut i64) (i64.const 0))
  (global $arPhase (mut i32) (i32.const 0))
  (global $arKind (mut i32) (i32.const 0))
  (global $arAction (mut i32) (i32.const 0))
  (global $arRecord (mut i32) (i32.const 0))
  (global $arLength (mut i32) (i32.const 0))

  (func (export "apCanvas") (result i32 i32)
    (call $decStage (global.get $apSignature) (i32.const 33))
    (call $inputDrop (i32.const 33))
    (if (call $pngHeader (global.get $apSignature)) (then unreachable))
    (global.set $arHead (i64.load (global.get $apSignature)))
    (global.set $arType (i64.load (global.get $apTypeWord)))
    (global.set $arTail (i64.load (global.get $apTailWord)))
    (global.set $arWidth (global.get $fileWidth))
    (global.set $arHeight (global.get $fileHeight))
    (global.set $arPhase (i32.const 0))
    (call $apStart)
    (global.get $arWidth) (global.get $arHeight))

  (func $apPrefix
    (i64.store (global.get $apSignature) (global.get $arHead))
    (i64.store (global.get $apTypeWord) (global.get $arType))
    (i64.store (global.get $apTailWord) (global.get $arTail))
    (call $apHeader (global.get $apSignature) (global.get $arFrameW) (global.get $arFrameH)))

  (func $apDescriptor (param $index i32)
    (local $p i32)
    ;; apRecord validates fcTL before staging. Its 26-byte payload
    ;; always lives in the inline record, including after a stream yield.
    (local.set $p (global.get $apFrameData))
    (local.get $index)
    (call $apFrameInfo (local.get $p) (global.get $arWidth) (global.get $arHeight))
    (call $tlRecord)
    (global.set $arFrameW (i32.load offset=4 (local.get $p)))
    (global.set $arFrameH (i32.load offset=8 (local.get $p))))

  ;; Scan mode 0 probes, 1 reads outer control records, 2 reads ancillary
  ;; chunks between frame fragments. Only emit a retained span after CRC.
  (func (export "apScan") (param $mode i32) (param $frames i32) (param $shared i32)
    (result i32 i32 i32 i32)
    (local $n i32) (local $size i32)
    (local $p i32) (local $a i32) (local $count i32)
    (if (i32.eqz (global.get $arPhase)) (then
      (if (i32.lt_u (global.get $inUsed) (i32.const 8)) (then
        (return (i32.const 8) (i32.const 0) (i32.const 0) (i32.const 0))))
      (call $decStage (global.get $apSignature) (i32.const 8))
      (if (i32.eqz (local.get $mode))
        (then
          (local.set $a (call $probeRecord (global.get $apSignature)))
          (if (i32.lt_s (local.get $a) (i32.const 0)) (then unreachable))
          (if (i32.ge_u (local.get $a) (i32.const 2)) (then
            (return (i32.const -3) (i32.eq (local.get $a) (i32.const 3)) (i32.const 0) (i32.const 0)))))
        (else
          (if (i32.eq (local.get $mode) (i32.const 1)) (then
            (local.set $a (call $apNext (global.get $apSignature) (local.get $frames)))
            (if (i32.eq (local.get $a) (i32.const 1)) (then
              (return (i32.const -7) (i32.const 0) (i32.const 0) (i32.const 0))))))))
      (call $recordOpen) drop drop (local.set $size) (global.set $arLength) (global.set $arKind)
      (global.set $arRecord (i32.const 0))
      (if (local.get $size) (then
        (local.set $p (select (global.get $apInlineRecord) (global.get $apLargeRecord) (i32.le_u (local.get $size) (i32.const 376))))
        (call $mmReserve (local.get $p) (local.get $size))
        (memory.copy (local.get $p) (global.get $apSignature) (i32.const 8))
        (global.set $arRecord (local.get $p))))
      (global.set $arAction (local.get $a))
      (global.set $arPhase (i32.const 1))
      (return (i32.const -1) (i32.const 0) (i32.const 0) (i32.const 0))))
    (local.set $p (global.get $arRecord))
    (loop $read
      (local.set $n (call $recordPull (local.get $p)))
      (if (i32.gt_s (local.get $n) (i32.const 0)) (then
        (return (local.get $n) (i32.const 0) (i32.const 0) (i32.const 0))))
      (br_if $read (local.get $n)))
    (global.set $arPhase (i32.const 0))
    (local.set $a (global.get $arAction))
    (local.set $size (global.get $arLength))
    (if (i32.eqz (local.get $mode)) (then
      (return (select (i32.const -2) (i32.const 0) (local.get $a))
        (local.get $p) (i32.add (local.get $size) (i32.const 12)) (i32.const 0))))
    (if (i32.eq (local.get $a) (i32.const 2)) (then
      (return (i32.const -8) (i32.const 0) (i32.const 0) (i32.const 0))))
    (if (i32.eq (local.get $a) (i32.const 3)) (then
      (local.set $count (call $apCount (global.get $apControlData)))
      (if (i32.eqz (local.get $count)) (then unreachable))
      (if (i32.eqz (call $frameBudget (global.get $arWidth) (global.get $arHeight) (local.get $count)))
        (then (return (i32.const -12) (i32.const 0) (i32.const 0) (i32.const 0))))
      (return (i32.const -9) (call $read32be (i32.add (global.get $apControlData) (i32.const 4))) (i32.const 0) (i32.const 0))))
    (if (i32.eq (local.get $a) (i32.const 4)) (then
      (call $apDescriptor (local.get $frames))
      (return (i32.sub (i32.const -10) (call $largeRaster (global.get $arWidth) (global.get $arHeight)))
        (i32.const 0) (i32.const 0) (i32.const 0))))
    (local.set $a (call $apAncillary (global.get $arKind) (local.get $size) (local.get $shared)))
    (if (i32.lt_s (local.get $a) (i32.const 0)) (then unreachable))
    (if (i32.and (i32.ne (local.get $p) (i32.const 0)) (i32.ne (local.get $a) (i32.const 0))) (then
      (if (i32.eq (local.get $a) (i32.const 1)) (then
        (return (i32.const -2) (local.get $p) (i32.add (local.get $size) (i32.const 12)) (i32.const 0))))
      (local.set $p (i32.add (local.get $p) (i32.const 8)))
      (if (i32.eq (local.get $a) (i32.const 3)) (then
        (return (i32.const -6) (call $exifOrientation (local.get $p) (local.get $size)) (i32.const 0) (i32.const 0))))
      (return (i32.const -5) (local.get $p) (local.get $size) (i32.sub (global.get $arKind) (i32.const 5)))))
    (i32.const 0) (i32.const 0) (i32.const 0) (i32.const 0))
