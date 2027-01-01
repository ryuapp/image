  ;; Fixed records are staged at $inputPrefix only between LZW streams.
  (func $gifTableSize (param $flags i32) (result i32)
    (select (i32.shl (i32.const 2) (i32.and (local.get $flags) (i32.const 7)))
      (i32.const 0) (i32.and (local.get $flags) (i32.const 128))))

  (func $gifScreen (export "gifScreen") (result i32 i32 i32 i32)
    (local $version i32)
    (local.set $version (i32.load16_u offset=4 (global.get $inputPrefix)))
    (if (i32.or (i32.ne (i32.load (global.get $inputPrefix)) (i32.const 0x38464947))
      (i32.and (i32.ne (local.get $version) (i32.const 0x6137)) (i32.ne (local.get $version) (i32.const 0x6139))))
      (then (return (i32.const -1) (i32.const 0) (i32.const 0) (i32.const 0))))
    (i32.load16_u offset=6 (global.get $inputPrefix)) (i32.load16_u offset=8 (global.get $inputPrefix))
    (call $gifTableSize (i32.load8_u offset=10 (global.get $inputPrefix))) (i32.load8_u offset=11 (global.get $inputPrefix)))

  (func $gifPalette (export "gifPalette") (param $n i32)
    ;; Expand RGB backwards in place. Read only initialized bytes.
    (local $p i32)
    (if (i32.gt_u (i32.sub (local.get $n) (i32.const 1)) (i32.const 255)) (then unreachable))
    (call $requireSpan (global.get $gifRgbTable) (i32.mul (local.get $n) (i32.const 3))
      (i32.shl (memory.size) (i32.const 16)))
    (loop $colors
      (local.set $n (i32.sub (local.get $n) (i32.const 1)))
      (local.set $p (i32.add (global.get $gifRgbTable) (i32.mul (local.get $n) (i32.const 3))))
      (call $gif.gifRgbaTable.i32.store (i32.shl (local.get $n) (i32.const 2))
        (i32.or (i32.const 0xff000000) (i32.or (i32.load16_u (local.get $p))
          (i32.shl (i32.load8_u offset=2 (local.get $p)) (i32.const 16)))))
      (br_if $colors (local.get $n))))

  (func $gifControl (result i32 i32 i32)
    (local $f i32)
    (if (i32.or (i32.ne (i32.load8_u (global.get $inputPrefix)) (i32.const 4))
      (i32.load8_u offset=5 (global.get $inputPrefix))) (then (return (i32.const -1) (i32.const 0) (i32.const 0))))
    (local.set $f (i32.load8_u offset=1 (global.get $inputPrefix)))
    (i32.and (i32.shr_u (local.get $f) (i32.const 2)) (i32.const 7))
    (i32.mul (i32.load16_u offset=2 (global.get $inputPrefix)) (i32.const 10))
    (select (i32.load8_u offset=4 (global.get $inputPrefix)) (i32.const -1) (i32.and (local.get $f) (i32.const 1))))

  (func $gifLoopTag (result i32)
    (local $name i64) (local $suffix i32)
    (local.set $name (i64.load (global.get $inputPrefix)))
    (local.set $suffix (i32.load16_u offset=8 (global.get $inputPrefix)))
    (i32.and (i32.eq (i32.load8_u offset=10 (global.get $inputPrefix)) (i32.const 48))
      (i32.or (i32.and (i64.eq (local.get $name) (i64.const 0x455041435354454e)) (i32.eq (local.get $suffix) (i32.const 0x2e32)))
        (i32.and (i64.eq (local.get $name) (i64.const 0x535458454d494e41)) (i32.eq (local.get $suffix) (i32.const 0x2e31))))))

  (func $gifLoops (result i32) (local $n i32)
    (if (i32.ne (i32.load16_u (global.get $inputPrefix)) (i32.const 259)) (then (return (i32.const -1))))
    (local.set $n (i32.load16_u offset=2 (global.get $inputPrefix)))
    (select (i32.add (local.get $n) (i32.const 1)) (i32.const 0) (local.get $n)))

  (func $gifRect (param $width i32) (param $height i32)
    (result i32 i32 i32 i32 i32 i32)
    (local $x i32) (local $y i32) (local $w i32) (local $h i32) (local $f i32)
    (local.set $x (i32.load16_u (global.get $inputPrefix)))
    (local.set $y (i32.load16_u offset=2 (global.get $inputPrefix)))
    (local.set $w (i32.load16_u offset=4 (global.get $inputPrefix)))
    (local.set $h (i32.load16_u offset=6 (global.get $inputPrefix)))
    (local.set $f (i32.load8_u offset=8 (global.get $inputPrefix)))
    (if (i32.or (i32.gt_u (i32.add (local.get $x) (local.get $w)) (local.get $width))
                (i32.gt_u (i32.add (local.get $y) (local.get $h)) (local.get $height)))
      (then (local.set $w (i32.const 0))))
    (local.get $x) (local.get $y) (local.get $w) (local.get $h)
    (call $gifTableSize (local.get $f)) (i32.and (local.get $f) (i32.const 64)))

  ;; Read interlaced rows in display order. For passes 2..4 the
  ;; preceding rows occupy ceil(height / pass spacing) entries.
  (func $gifLine (export "gifLine") (param $w i32) (param $h i32) (param $y i32)
    (param $interlace i32) (param $transparent i32) (param $size i32) (param $dst i32) (result i32)
    (local $shift i32) (local $src i32) (local $i i32) (local $v i32)
    (if (local.get $interlace) (then
      (local.set $shift (i32.ctz (local.get $y)))
      (local.set $y (if (result i32) (i32.ge_u (local.get $shift) (i32.const 3))
        (then (i32.shr_u (local.get $y) (i32.const 3)))
        (else
          (local.set $shift (i32.add (local.get $shift) (i32.const 1)))
          (i32.add (call $ceilShift (local.get $h) (local.get $shift))
            (i32.shr_u (local.get $y) (local.get $shift))))))))
    ;; Width, height and interlaced row numbers come from the 16-bit
    ;; image descriptor. A row must fit both the index and RGBA planes.
    (if (i32.ge_u (i32.sub (local.get $w) (i32.const 1)) (i32.const 65535)) (then (return (i32.const 0))))
    (if (i32.ge_u (local.get $y) (local.get $h)) (then (return (i32.const 0))))
    (if (i32.gt_u (local.get $h) (i32.const 65535)) (then (return (i32.const 0))))
    (local.set $src (i32.add (global.get $gifRaster) (i32.mul (local.get $w) (local.get $y))))
    (call $requireSpan (local.get $src) (local.get $w) (i32.shl (memory.size) (i32.const 16)))
    (call $requireSpan (local.get $dst) (i32.shl (local.get $w) (i32.const 2)) (i32.shl (memory.size) (i32.const 16)))
    (loop $pixel
      (local.set $v (i32.load8_u (i32.add (local.get $src) (local.get $i))))
      (if (i32.ne (local.get $v) (local.get $transparent)) (then
        (if (i32.ge_u (local.get $v) (local.get $size)) (then (return (i32.const 0))))
        (i32.store (i32.add (local.get $dst) (i32.shl (local.get $i) (i32.const 2)))
          (call $gif.gifRgbaTable.i32.load (i32.shl (local.get $v) (i32.const 2))))))
      (br_if $pixel (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (local.get $w))))
    (i32.const 1))

  (func $gifTransparent (param $n i32) (result i32)
    (local $i i32)
    (loop $pixels
      (if (i32.lt_u (i32.load8_u offset=163843 (local.get $i)) (i32.const 128)) (then (return (i32.const 1))))
      (br_if $pixels (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 4))) (local.get $n))))
    (i32.const 0))

  ;; Stage sub-blocks in the consumed raster window, keeping the partial
  ;; LZW output byte at the end of the compressed window intact.
  (func $gifBlocks (param $end i32) (result i32)
    (local $p i32) (local $out i32) (local $n i32)
    ;; One size byte for each complete or partial group of 255 bytes.
    (if (i32.lt_u (local.get $end) (global.get $gifCompressedBytes)) (then unreachable))
    (if (i32.gt_u (local.get $end) (global.get $gifFramedBytes)) (then unreachable))
    (local.set $p (global.get $gifCompressedBytes))
    (local.set $out (global.get $gifFramedBytes))
    (block $done (loop $next
      (br_if $done (i32.ge_u (local.get $p) (local.get $end)))
      (local.set $n (call $minU (i32.const 255) (i32.sub (local.get $end) (local.get $p))))
      (call $requireSpan (local.get $out) (i32.add (local.get $n) (i32.const 1)) (i32.shl (memory.size) (i32.const 16)))
      (i32.store8 (local.get $out) (local.get $n))
      (local.set $out (i32.add (local.get $out) (i32.const 1)))
      (memory.copy (local.get $out) (local.get $p) (local.get $n))
      (local.set $p (i32.add (local.get $p) (local.get $n)))
      (local.set $out (i32.add (local.get $out) (local.get $n)))
      (br $next)))
    (i32.sub (local.get $out) (global.get $gifFramedBytes)))

  ;; 0 trailer, 1 image, 2 graphic control, 3 application,
  ;; 4 plain text, 5 skip extension. A trailer needs only one byte.
  (func $gifRecord (param $n i32) (result i32)
    (local $m i32)
    (if (i32.eqz (local.get $n)) (then (return (i32.const -1))))
    (local.set $m (i32.load8_u (global.get $inputPrefix)))
    (if (i32.eq (local.get $m) (i32.const 59)) (then (return (i32.const 0))))
    (if (i32.eq (local.get $m) (i32.const 44)) (then (return (i32.const 1))))
    (if (i32.ne (local.get $m) (i32.const 33)) (then (return (i32.const -1))))
    (if (i32.lt_u (local.get $n) (i32.const 2)) (then (return (i32.const -2))))
    (local.set $m (i32.load8_u offset=1 (global.get $inputPrefix)))
    (if (i32.eq (local.get $m) (i32.const 249)) (then (return (i32.const 2))))
    (if (i32.eq (local.get $m) (i32.const 255)) (then (return (i32.const 3))))
    (select (i32.const 4) (i32.const 5) (i32.eq (local.get $m) (i32.const 1))))

  (func $gifReadStart (param $size i32) (param $w i32) (param $h i32)
    (result i32) (local $limit i32)
    (if (i32.gt_u (i32.sub (local.get $size) (i32.const 2)) (i32.const 6)) (then (return (i32.const 0))))
    (local.set $limit (call $mmExtend (global.get $gifRaster) (i32.mul (local.get $w) (local.get $h))))
    (call $gifInit (local.get $size))
    (local.get $limit))

  ;; Some 1x1 tracking GIFs omit the high bit of the EOI. Require a
  ;; complete clear and literal followed by the two low EOI bits.
  (func $gifShortEnd (param $limit i32) (param $n i32) (result i32)
    (if (i32.ne (local.get $limit) (i32.add (global.get $gifRaster) (i32.const 1))) (then (return (i32.const 0))))
    (if (i32.ne (global.get $gifSize) (i32.const 2)) (then (return (i32.const 0))))
    (if (i32.ne (local.get $n) (i32.const 1)) (then (return (i32.const 0))))
    (i32.eq (i32.and (i32.load8_u (global.get $gifSubblocks)) (i32.const 0xe7)) (i32.const 0x44)))

  (func $gifDelay (param $elapsed f64) (param $ticks i32) (result i32)
    (i32.sub (call $edgeRound (f64.div (local.get $elapsed) (f64.const 10))) (local.get $ticks)))

  ;; GIF sub-block boundaries are independent of transport boundaries.
  ;; Decode directly from the window, leaving the next descriptor unread.
  (global $grLeft (mut i32) (i32.const 0))
  (global $grDone (mut i32) (i32.const 0))
  (global $grTotal (mut i32) (i32.const 0))
  (global $grFirst (mut i32) (i32.const 0))
  (func $gifBlocksOpen
    (global.set $grLeft (i32.const 0))
    (global.set $grDone (i32.const 0))
    (global.set $grTotal (i32.const 0)))

  (func $gifBlocksPush (param $limit i32) (param $bytes i32)
    (result i32 i32 i32) (local $p i32) (local $end i32)
    (local $n i32) (local $cost i32)
    (local.set $p (global.get $gifSubblocks))
    (local.set $end (i32.add (global.get $gifSubblocks) (local.get $bytes)))
    (loop $block
      (if (i32.eqz (global.get $grLeft)) (then
        (global.set $grLeft (i32.load8_u (local.get $p)))
        (local.set $p (i32.add (local.get $p) (i32.const 1)))
        (if (i32.eqz (global.get $grLeft)) (then
          (if (i32.and (i32.ne (local.get $limit) (i32.const 0)) (i32.eqz (global.get $grDone))) (then
            (i32.store8 (global.get $gifSubblocks) (global.get $grFirst))
            (if (i32.eqz (call $gifShortEnd (local.get $limit) (global.get $grTotal))) (then unreachable))))
          (return (i32.sub (local.get $p) (global.get $gifSubblocks)) (local.get $cost) (i32.const 1))))
        (local.set $cost (i32.add (local.get $cost) (i32.const 1)))))
      (local.set $n (call $minU (global.get $grLeft) (i32.sub (local.get $end) (local.get $p))))
      (if (i32.and (i32.ne (local.get $limit) (i32.const 0)) (i32.eqz (global.get $grDone))) (then
        (if (i32.and (i32.eqz (global.get $grTotal)) (i32.lt_u (local.get $p) (local.get $end)))
          (then (global.set $grFirst (i32.load8_u (local.get $p)))))
        (global.set $grTotal (i32.add (global.get $grTotal) (local.get $n)))
        (global.set $grDone (call $gifRead (local.get $p) (i32.add (local.get $p) (local.get $n)) (local.get $limit)))
        (if (i32.lt_s (global.get $grDone) (i32.const 0)) (then unreachable))))
      (global.set $grLeft (i32.sub (global.get $grLeft) (local.get $n)))
      (local.set $p (i32.add (local.get $p) (local.get $n)))
      (br_if $block (i32.lt_u (local.get $p) (local.get $end))))
    (local.get $bytes) (local.get $cost) (i32.const 0))

  ;; Descriptor requests: -2 charge a record, -3 append extension tag,
  ;; -4 drain sub-blocks, positive values read into the record window.
  (global $gdPhase (mut i32) (i32.const 0))
  (global $gdDispose (mut i32) (i32.const 0))
  (global $gdDelay (mut i32) (i32.const 0))
  (global $gdKey (mut i32) (i32.const 0))
  (global $gdLoop (mut i32) (i32.const 0))
  (global $gdLength (mut i32) (i32.const 0))
  (func $gdReset
    (global.set $gdDispose (i32.const 0)) (global.set $gdDelay (i32.const 0))
    (global.set $gdKey (i32.const -1)))
  (func $gdRequest (param $phase i32) (param $n i32) (result i32)
    (global.set $gdPhase (local.get $phase))
    (local.get $n))
  (func $gifDescriptor (param $start i32) (param $loop i32) (result i32)
    (local $tag i32)
    (if (local.get $start) (then
      (call $gdReset)
      (global.set $gdLoop (local.get $loop))
      (return (call $gdRequest (i32.const 1) (i32.const -2)))))
    (if (i32.eq (global.get $gdPhase) (i32.const 1)) (then
      (return (call $gdRequest (i32.const 2) (i32.const 1)))))
    (if (i32.le_u (global.get $gdPhase) (i32.const 3)) (then
      (local.set $tag (call $gifRecord (i32.sub (global.get $gdPhase) (i32.const 1))))
      (if (i32.eq (local.get $tag) (i32.const -2)) (then
        (return (call $gdRequest (i32.const 3) (i32.const -3)))))
      (if (i32.le_s (local.get $tag) (i32.const 1)) (then
        (global.set $gdPhase (local.get $tag))
        (return (i32.shr_s (local.get $tag) (i32.const 31)))))
      (if (i32.eq (local.get $tag) (i32.const 2)) (then
        (return (call $gdRequest (i32.const 4) (i32.const 6)))))
      (if (i32.eq (local.get $tag) (i32.const 3)) (then
        (return (call $gdRequest (i32.const 5) (i32.const 1)))))
      (if (i32.eq (local.get $tag) (i32.const 4)) (then (call $gdReset)))
      (return (call $gdRequest (i32.const 8) (i32.const -4)))))
    (if (i32.eq (global.get $gdPhase) (i32.const 4)) (then
      (call $gifControl)
      (global.set $gdKey) (global.set $gdDelay) (global.set $gdDispose)
      (if (i32.lt_s (global.get $gdDispose) (i32.const 0)) (then (return (i32.const -1))))))
    (if (i32.eq (global.get $gdPhase) (i32.const 5)) (then
      (global.set $gdLength (i32.load8_u (global.get $inputPrefix)))
      (if (global.get $gdLength) (then (return (call $gdRequest (i32.const 6) (global.get $gdLength)))))))
    (if (i32.eq (global.get $gdPhase) (i32.const 6)) (then
      (if (i32.eq (global.get $gdLength) (i32.const 11)) (then
        (if (call $gifLoopTag) (then (return (call $gdRequest (i32.const 7) (i32.const 4)))))))
      (return (call $gdRequest (i32.const 8) (i32.const -4)))))
    (if (i32.eq (global.get $gdPhase) (i32.const 7)) (then
      (global.set $gdLoop (call $gifLoops))
      (if (i32.lt_s (global.get $gdLoop) (i32.const 0)) (then (return (i32.const -1))))
      (return (call $gdRequest (i32.const 8) (i32.const -4)))))
    (call $gdRequest (i32.const 1) (i32.const -2)))

  ;; Borrow up to 64 KiB of consumed input for a contiguous group of rows.
  (global $gdW (mut i32) (i32.const 0))
  (global $gdH (mut i32) (i32.const 0))
  (global $gdStride (mut i32) (i32.const 0))
  (global $gdStart (mut i32) (i32.const 0))
  (global $gdRestore (mut i32) (i32.const 0))
  (global $gdClear (mut i32) (i32.const 0))
  (global $gdColor (mut i32) (i32.const 0))
  (global $gdRows (mut i32) (i32.const 0))
  (global $gdY (mut i32) (i32.const 0))
  (func $gifCanvas (param $width i32) (param $x i32) (param $y i32)
    (param $w i32) (param $h i32) (param $more i32) (param $dispose i32)
    (param $key i32) (param $bg i32) (result i32 i32 i32)
    (global.set $gdW (local.get $w)) (global.set $gdH (local.get $h))
    (global.set $gdStride (local.get $width))
    (global.set $gdStart (i32.add (i32.mul (local.get $width) (local.get $y)) (local.get $x)))
    (global.set $gdY (i32.const 0))
    (call $gifDisposal (local.get $more) (local.get $dispose) (local.get $key) (local.get $bg))
    (global.set $gdClear) (global.set $gdRestore) (global.set $gdColor)
    (global.get $gdColor) (global.get $gdRestore) (global.get $gdClear))
  (func $gifSpan (result i32 i32)
    (global.set $gdRows (call $minU (i32.sub (global.get $gdH) (global.get $gdY))
      (select (i32.div_u (i32.const 16384) (global.get $gdW)) (i32.const 1)
        (i32.eq (global.get $gdStride) (global.get $gdW)))))
    (global.get $gdStart) (i32.mul (global.get $gdRows) (global.get $gdW)))
  (func $gifClear (param $ptr i32) (param $count i32)
    (if (i32.or (i32.eqz (local.get $count)) (i32.gt_u (local.get $count) (i32.const 16384))) (then unreachable))
    (call $clearRect (local.get $ptr) (local.get $count) (i32.const 1) (i32.const 0) (global.get $gdColor)))
  (func $gifPaint (param $p i32) (param $interlace i32) (param $key i32)
    (param $size i32) (result i32)
    (loop $line
      (if (i32.eqz (call $gifLine (global.get $gdW) (global.get $gdH) (global.get $gdY)
        (local.get $interlace) (local.get $key) (local.get $size) (local.get $p))) (then (return (i32.const 0))))
      (global.set $gdY (i32.add (global.get $gdY) (i32.const 1)))
      (global.set $gdStart (i32.add (global.get $gdStart) (global.get $gdStride)))
      (local.set $p (call $addr (local.get $p) (global.get $gdW)))
      (global.set $gdRows (i32.sub (global.get $gdRows) (i32.const 1)))
      (br_if $line (global.get $gdRows)))
    (i32.const 1))

  ;; A descriptor can be suspended across a nested input (draw). Export its
  ;; continuation values at frame boundaries, never pointers into LZW scratch.
  (global $gfLimit (mut i32) (i32.const 0))
  (global $gfRead (mut i32) (i32.const 0))
  (global $gfX (mut i32) (i32.const 0))
  (global $gfY (mut i32) (i32.const 0))
  (global $gfW (mut i32) (i32.const 0))
  (global $gfH (mut i32) (i32.const 0))
  (global $gfKey (mut i32) (i32.const 0))
  (global $gfDispose (mut i32) (i32.const 0))
  (global $gfTable (mut i32) (i32.const 0))
  (global $gfInterlace (mut i32) (i32.const 0))
  (global $gfCount (mut i32) (i32.const 0))
  (global $gfOffset (mut i32) (i32.const 0))

  (func $gifFrameOpen (param $width i32) (param $height i32) (param $index i32)
    (param $key i32) (param $dispose i32) (param $loop i32) (result i32)
    (global.set $gfLimit (i32.const 0))
    (global.set $gdLoop (local.get $loop))
    (global.set $gfKey (local.get $key))
    (global.set $gfDispose (local.get $dispose))
    (global.set $gdStride (local.get $width))
    (global.set $gdH (local.get $height))
    (global.set $gfRead (select (i32.const 1) (i32.const 5) (local.get $index)))
    (call $frameBudget (local.get $width) (local.get $height) (call $maxU (i32.const 1) (local.get $index))))

  ;; 1 fixed record, 2 bounded refill, 3 retain palette, 4 charge, 0 done.
  (func $gifReadStep (param $n i32) (result i32 i32 i32)
    (local $state i32) (local $event i32) (local $done i32) (local $cost i32)
    (local.set $state (global.get $gfRead))
    (if (i32.eq (local.get $state) (i32.const 1)) (then
      (global.set $gfRead (i32.const 2))
      (return (i32.const 1) (i32.const 9) (i32.const 0))))
    (if (i32.eq (local.get $state) (i32.const 2)) (then
      (call $gifRect (global.get $gdStride) (global.get $gdH))
      (global.set $gfInterlace) (global.set $gfTable) (global.set $gfH) (global.set $gfW)
      (global.set $gfY) (global.set $gfX)
      (if (i32.eqz (i32.mul (global.get $gfW) (global.get $gfH))) (then
        (return (i32.const -1) (i32.const 0) (i32.const 0))))
      (if (global.get $gfTable) (then
        (global.set $gfRead (i32.const 3))
        (return (i32.const 3) (global.get $gfTable) (i32.const 0))))))
    (if (i32.le_u (local.get $state) (i32.const 3)) (then
      (global.set $gfRead (i32.const 4))
      (return (i32.const 1) (i32.const 1) (i32.const 0))))
    (if (i32.eq (local.get $state) (i32.const 4)) (then
      (global.set $gfLimit (call $gifReadStart (i32.load8_u (global.get $inputPrefix))
        (global.get $gfW) (global.get $gfH)))
      (if (i32.eqz (global.get $gfLimit)) (then (return (i32.const -1) (i32.const 0) (i32.const 0))))
      (call $gifBlocksOpen)
      (global.set $gfRead (i32.const 7))
      (return (i32.const 2) (i32.const 65536) (i32.const 0))))
    (if (i32.ge_u (local.get $state) (i32.const 7)) (then
      (if (i32.eqz (local.get $n)) (then (return (i32.const -1) (i32.const 0) (i32.const 0))))
      (call $decoderGifBlocks (select (global.get $gfLimit) (i32.const 0)
        (i32.eq (local.get $state) (i32.const 7))) (local.get $n))
      (local.set $done) (local.set $cost)
      (if (i32.eqz (local.get $done)) (then
        (return (i32.const 2) (select (i32.const 65536) (i32.const 32768)
          (i32.eq (local.get $state) (i32.const 7))) (local.get $cost))))
      (global.set $gfRead (i32.sub (local.get $state) (i32.const 2)))
      (return (i32.const 4) (local.get $cost) (i32.const 0))))
    (global.set $gfRead (i32.const 6))
    (local.set $event (call $gifDescriptor (i32.eq (local.get $state) (i32.const 5)) (global.get $gdLoop)))
    (if (i32.eq (local.get $event) (i32.const -4)) (then
      (call $gifBlocksOpen)
      (global.set $gfRead (i32.const 8))
      (return (i32.const 2) (i32.const 512) (i32.const 0))))
    (if (i32.eq (local.get $event) (i32.const -3)) (then (return (i32.const 1) (i32.const 1) (i32.const 1))))
    (if (i32.eq (local.get $event) (i32.const -2)) (then (return (i32.const 4) (i32.const 4) (i32.const 0))))
    (select (i32.const 1) (local.get $event) (i32.gt_s (local.get $event) (i32.const 0)))
    (local.get $event) (i32.const 0))

  (func $gifFrameBind (param $bg i32) (param $size i32) (result i32 i32 i32 i32)
    (local $fork i32) (local $clear i32)
    (global.set $gfTable (local.get $size))
    (global.set $gfRead (i32.const 0))
    (call $gifCanvas (global.get $gdStride) (global.get $gfX) (global.get $gfY)
      (global.get $gfW) (global.get $gfH) (global.get $gdPhase)
      (global.get $gfDispose) (global.get $gfKey) (local.get $bg))
    (local.set $clear) (local.set $fork)
    (local.set $fork (i32.or (local.get $fork) (local.get $clear)))
    (local.get $fork) (i32.and (global.get $gdPhase) (i32.eqz (local.get $fork)))
    (global.get $gifRows))

  ;; Request a read from the previous canvas or a write to one of two sinks.
  (func (export "frameBlit") (result i32 i32 i32 i32)
    (local $op i32)
    (if (i32.eq (global.get $gfRead) (i32.const 2)) (then
      (global.set $gfRead (i32.const 0))
      (call $gifClear (global.get $gifRows) (global.get $gfCount))
      (local.set $op (i32.const 3)))
    (else
      (if (i32.eqz (global.get $gfRead)) (then
        (call $gifSpan)
        (global.set $gfCount) (global.set $gfOffset)
        (if (i32.eqz (global.get $gfCount)) (then (return (i32.const 0) (i32.const 0) (i32.const 0) (i32.const 0))))
        (if (i32.ne (global.get $gfKey) (i32.const -1)) (then
          (global.set $gfRead (i32.const 1)) (local.set $op (i32.const 1))))))
      (if (i32.eqz (local.get $op)) (then
        (local.set $op (select (i32.const 2) (i32.const -1)
          (call $gifPaint (global.get $gifRows) (global.get $gfInterlace) (global.get $gfKey) (global.get $gfTable))))
        (global.set $gfRead (i32.shl (global.get $gdClear) (i32.const 1)))))))
    (local.get $op) (global.get $gifRows) (i32.shl (global.get $gfOffset) (i32.const 2))
    (i32.shl (global.get $gfCount) (i32.const 2)))

  ;; Raster continuation. Only immutable memory spans and the checkpoint
  ;; cross a suspension. Re-entering the same instance to draw an overlay
  ;; may replace all of these globals between frames.
  (global $grPhase (mut i32) (i32.const 0))
  (global $grW (mut i32) (i32.const 0))
  (global $grH (mut i32) (i32.const 0))
  (global $grColors (mut i32) (i32.const 0))
  (global $grIndex (mut i32) (i32.const 0))
  (global $grBg (mut i32) (i32.const 0))
  (global $grTime (mut i32) (i32.const 0))
  (global $grCopy (mut i32) (i32.const 0))
  (global $grFork (mut i32) (i32.const 0))
  (func (export "frameResume") (param $index i32) (param $w i32) (param $h i32)
    (param $colors i32) (param $bg i32) (param $delay i32) (param $key i32) (param $dispose i32) (param $loop i32)
    (global.set $grPhase (select (i32.const 3) (i32.const 0) (local.get $index)))
    (global.set $grIndex (local.get $index))
    (global.set $grW (local.get $w)) (global.set $grH (local.get $h))
    (global.set $grColors (local.get $colors)) (global.set $grBg (local.get $bg))
    (global.set $gdDelay (local.get $delay)) (global.set $gdKey (local.get $key))
    (global.set $gdDispose (local.get $dispose)) (global.set $gdLoop (local.get $loop)))
  (func (export "frameSave") (result i32 i32 i32 i32 i32 i32 i32 i32 i32)
    (global.get $grIndex) (global.get $grW) (global.get $grH)
    (global.get $grColors) (global.get $grBg) (global.get $gdDelay)
    (global.get $gdKey) (global.get $gdDispose) (global.get $gdLoop))

  ;; Host events: record, refill, save span, charge, restore span, allocate,
  ;; compose, publish. Slot zero survives the frame, slot one is temporary.
  (func (export "frameRead") (param $n i32) (result i32 i32 i32 i32)
    (local $state i32) (local $op i32) (local $a i32) (local $b i32)
    (local $size i32)
    (loop $step
      (local.set $state (global.get $grPhase))
      (if (i32.eqz (local.get $state)) (then
        (global.set $grPhase (i32.const 1))
        (return (i32.const 1) (i32.const 13) (i32.const 0) (i32.const 0))))
      (if (i32.eq (local.get $state) (i32.const 1)) (then
        (call $gifScreen)
        (global.set $grBg) (global.set $grColors) (global.set $grH) (global.set $grW)
        (if (i32.lt_s (global.get $grW) (i32.const 0)) (then unreachable))
        (local.set $a (call $rasterClass (global.get $grW) (global.get $grH)))
        (if (i32.eq (local.get $a) (i32.const -2)) (then unreachable))
        (if (i32.gt_u (local.get $a) (i32.const 1)) (then
          (return (i32.const -2) (i32.const 0) (i32.const 0) (i32.const 0))))
        (global.set $gdLoop (i32.const 1))
        (if (global.get $grColors) (then
          (global.set $grPhase (i32.const 2))
          (return (i32.const 1) (i32.mul (global.get $grColors) (i32.const 3)) (i32.const 0) (i32.const 0))))
        (global.set $grBg (i32.const 0))
        (global.set $grPhase (i32.const 3)) (br $step)))
      (if (i32.eq (local.get $state) (i32.const 2)) (then
        (call $gifPalette (global.get $grColors))
        (global.set $grBg (if (result i32) (i32.lt_u (global.get $grBg) (global.get $grColors))
          (then (call $gifBackgroundColor (call $addr (global.get $input) (global.get $grBg)))) (else (i32.const 0))))
        (global.set $grPhase (i32.const 3))
        (return (i32.const 3) (global.get $gifRgbaTable) (i32.shl (global.get $grColors) (i32.const 2)) (i32.const 0))))
      (if (i32.eq (local.get $state) (i32.const 3)) (then
        (global.set $grTime (global.get $gdDelay))
        (if (i32.eqz (call $gifFrameOpen (global.get $grW) (global.get $grH) (global.get $grIndex)
          (global.get $gdKey) (global.get $gdDispose) (global.get $gdLoop))) (then
            (return (i32.const -2) (i32.const 0) (i32.const 0) (i32.const 0))))
        (global.set $grPhase (i32.const 4)) (br $step)))
      (if (i32.eq (local.get $state) (i32.const 5)) (then
        (call $gifPalette (global.get $gfTable))
        (global.set $grPhase (i32.const 4))
        (return (i32.const 3) (global.get $gifRgbaTable) (i32.shl (global.get $gfTable) (i32.const 2)) (i32.const 1))))
      (if (i32.eq (local.get $state) (i32.const 4)) (then
        (call $gifReadStep (local.get $n)) (local.set $b) (local.set $a) (local.set $op)
        (if (i32.eq (local.get $op) (i32.const 3)) (then
          (global.set $grPhase (i32.const 5))
          (return (i32.const 1) (i32.mul (local.get $a) (i32.const 3)) (i32.const 0) (i32.const 0))))
        (if (local.get $op) (then (return (local.get $op) (local.get $a) (local.get $b) (i32.const 0))))
        (if (i32.eqz (global.get $grIndex)) (then
          (if (i32.eqz (global.get $gdPhase)) (then unreachable))
          (global.set $grIndex (i32.const 1))
          (global.set $grPhase (i32.const 3)) (br $step)))
        (local.set $a (i32.ne (global.get $gfTable) (i32.const 0)))
        (local.set $size (select (global.get $gfTable) (global.get $grColors) (local.get $a)))
        (if (i32.eqz (local.get $size)) (then unreachable))
        (call $gifFrameBind (global.get $grBg) (local.get $size))
        drop (global.set $grCopy) (global.set $grFork) drop
        (global.set $grPhase (i32.const 6))
        (return (i32.const 5) (global.get $input) (local.get $a) (i32.const 0))))
      (if (i32.eq (local.get $state) (i32.const 6)) (then
        (global.set $grPhase (i32.const 7))
        (if (i32.eq (global.get $grIndex) (i32.const 1)) (then
          (return (i32.const 6) (call $rxBytes (global.get $grW) (global.get $grH))
            (global.get $gdColor) (global.get $gifRows))))
        (br $step)))
      (if (i32.eq (local.get $state) (i32.const 7)) (then
        (global.set $grPhase (i32.const 8))
        (return (i32.const 7) (global.get $grFork) (global.get $grCopy) (i32.const 0))))
      (global.set $grIndex (i32.add (global.get $grIndex) (i32.const 1))))
    (i32.const 0) (global.get $grW) (global.get $grH) (global.get $grTime))
  (func (export "frameStatus") (result i32 i32)
    (global.get $gdPhase) (global.get $gdLoop))

  ;; A single frame covering the screen does not need a compositing canvas.
  (func $gifSingleScreen (result i32)
    (i32.eqz (i32.or (global.get $gdPhase)
      (i32.or (i32.xor (global.get $gdW) (global.get $grW))
        (i32.xor (global.get $gdH) (global.get $grH))))))
