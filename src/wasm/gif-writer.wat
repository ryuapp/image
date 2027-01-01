  ;; Palette pass, optional histogram pass, then LZW output. Input is a
  ;; borrowed 128 KiB window. Reset the host offset on each pass change.
  (global $gwW (mut i32) (i32.const 0))
  (global $gwH (mut i32) (i32.const 0))
  (global $gwLoop (mut i32) (i32.const 0))
  (global $gwAnimated (mut i32) (i32.const 0))
  (global $gwClear (mut i32) (i32.const 0))
  (global $gwDelay (mut i32) (i32.const 0))
  (global $gwAlpha (mut i32) (i32.const 0))
  (global $gwColors (mut i32) (i32.const 0))
  (global $gwPhase (mut i32) (i32.const 0))
  (global $gwFinal (mut i32) (i32.const 0))
  (global $gwElapsed (mut f64) (f64.const 0))
  (global $gwTicks (mut i32) (i32.const 0))
  (global $gwPos (mut i32) (i32.const 0))
  ;; The GIF canvas is fixed for the sequence, including all palette replays.
  (global $gwLength (mut i32) (i32.const 0))

  (func $gifBegin (param $w i32) (param $h i32) (param $loop i32) (param $animated i32)
    (call $reserve (i32.const 819200))
    (global.set $gwLength (call $rxBytes (local.get $w) (local.get $h)))
    (global.set $gwW (local.get $w)) (global.set $gwH (local.get $h))
    (global.set $gwLoop (select (local.get $loop) (i32.const 1) (local.get $animated)))
    (global.set $gwAnimated (local.get $animated))
    (global.set $gwElapsed (f64.const 0)) (global.set $gwTicks (i32.const 0))
    (global.set $writePos (i32.const 0)))

  (func $gifFrameStart (param $clear i32) (param $duration f64) (param $last i32) (result i32)
    (global.set $gwFinal (local.get $last))
    (global.set $gwClear (local.get $clear))
    (global.set $gwAlpha (local.get $clear))
    (global.set $gwColors (i32.const 0)) (global.set $gwPhase (i32.const 0))
    (global.set $gwPos (i32.const 0))
    (global.set $gwElapsed (f64.add (global.get $gwElapsed) (local.get $duration)))
    (global.set $gwDelay (call $gifDelay (global.get $gwElapsed) (global.get $gwTicks)))
    (global.set $gwTicks (i32.add (global.get $gwTicks) (global.get $gwDelay)))
    (call $gifExactInit)
    (i32.le_u (global.get $gwDelay) (i32.const 65535)))

  (func $gifWriterHeader (result i32)
    (local $palette i32) (local $bits i32) (local $size i32) (local $flags i32)
    ;; Streaming sequences cannot pre-scan future transparency. Reserve
    ;; disposal index zero unless an exact palette needs all 256 entries.
    (if (i32.and (i32.eq (global.get $gwAnimated) (i32.const 2))
          (i32.ne (global.get $gwColors) (i32.const 256))) (then
      (global.set $gwClear (i32.const 1)) (global.set $gwAlpha (i32.const 1))))
    (call $gifOutputPlan (global.get $gwColors) (global.get $gwAlpha) (global.get $gwClear) (global.get $gwAnimated))
    (local.set $flags) (local.set $size) (local.set $bits) (local.set $palette)
    (global.set $gwPhase (i32.const 2))
    (global.set $gwPos (i32.const 0))
    (global.set $writePtr (global.get $gifHeaderBytes))
    (call $gifInit (local.get $size))
    (call $gifHeader (global.get $gwW) (global.get $gwH) (local.get $bits) (local.get $palette)
      (i32.eqz (global.get $writePos)) (global.get $gwLoop) (local.get $flags) (global.get $gwDelay))
    (global.set $writePos (i32.const 1)))

  ;; Scan all frames until a hole is found. Then replay each frame for
  ;; palette selection and LZW. The host only services bounded byte windows.
  (global $gwScan (mut i32) (i32.const 0))
  (global $gwWindow (mut i32) (i32.const 0))
  (func $gifOpen (param $w i32) (param $h i32) (param $loop i32)
    (param $animated i32) (param $count i32)
    (call $writerReset)
    (global.set $outKind (i32.const 5))
    (call $tlOpen (local.get $count) (i32.const 0))
    (call $gifBegin (local.get $w) (local.get $h) (local.get $loop) (local.get $animated))
    (global.set $gwScan (local.get $animated))
    (global.set $gwClear (i32.const 0))
    (global.set $gwPos (i32.const 0))
    (global.set $gwWindow (i32.const 0)))

  ;; -1 asks for duration, -(4 + n) for pixels, -3 reports an invalid delay.
  (func $gifNext (param $ms f64) (result i32)
    (local $end i32) (local $n i32)
    (if (local.tee $n (call $outNext)) (then (return (local.get $n))))
    (local.set $end (global.get $gwLength))
    (if (i32.eq (global.get $gwWindow) (i32.const -1)) (then
      (if (i32.eqz (call $gifFrameStart (global.get $gwClear) (local.get $ms)
        (i32.eq (i32.add (global.get $tlIndex) (i32.const 1)) (global.get $tlCount))))
        (then (return (i32.const -3))))))
    (if (i32.gt_s (global.get $gwWindow) (i32.const 0)) (then
      (if (global.get $gwScan)
        (then
          (global.set $gwClear (call $gifTransparent (global.get $gwWindow)))
          (global.set $gwPos (i32.add (global.get $gwPos) (global.get $gwWindow))))
        (else (local.set $n (call $gifPush (global.get $gwWindow)))))
      (if (i32.or (i32.eq (global.get $gwPos) (local.get $end))
        (i32.and (global.get $gwScan) (global.get $gwClear))) (then
        (global.set $tlIndex (i32.add (global.get $tlIndex) (i32.const 1)))
        (global.set $gwPos (i32.const 0))
        (if (i32.and (global.get $gwScan) (i32.or (global.get $gwClear)
          (i32.eq (global.get $tlIndex) (global.get $tlCount)))) (then
          (global.set $gwScan (i32.const 0))
          (global.set $tlIndex (i32.const 0))))
        (global.set $gwWindow (i32.const 0))))
      (if (local.get $n) (then
        (if (global.get $gwWindow) (then (global.set $gwWindow (i32.const -2))))
        (return (call $outPublish (local.get $n)))))))
    (if (i32.ge_u (global.get $tlIndex) (global.get $tlCount)) (then (return (i32.const 0))))
    (if (i32.eqz (i32.or (global.get $gwScan) (global.get $gwWindow))) (then
      (global.set $gwWindow (i32.const -1))
      (return (i32.const -1))))
    (global.set $gwWindow (call $minU (i32.const 131072) (i32.sub (local.get $end) (global.get $gwPos))))
    (i32.sub (i32.const 0) (i32.add (i32.const 4) (global.get $gwWindow))))

  (func $gifPush (param $bytes i32) (result i32)
    (local $n i32) (local $last i32)
    (if (i32.or (i32.gt_u (i32.sub (local.get $bytes) (i32.const 1)) (i32.const 131071))
        (i32.and (local.get $bytes) (i32.const 3))) (then unreachable))
    (local.set $n (i32.shr_u (local.get $bytes) (i32.const 2)))
    (global.set $gwPos (i32.add (global.get $gwPos) (local.get $bytes)))
    (local.set $last (i32.eq (global.get $gwPos) (global.get $gwLength)))
    (if (i32.eqz (global.get $gwPhase)) (then
      (call $gifExact (local.get $n) (global.get $gwColors) (global.get $gwAlpha) (i32.const 0))
      (global.set $gwAlpha) (global.set $gwColors)
      (if (i32.lt_s (global.get $gwColors) (i32.const 0)) (then
        (memory.fill (global.get $gifHistogram) (i32.const 0) (i32.const 524288))
        (global.set $gwPhase (i32.const 1)) (global.set $gwPos (i32.const 0))
        (return (i32.const 0))))))
    (if (i32.eq (global.get $gwPhase) (i32.const 1)) (then
      (if (call $gifColors (local.get $n) (i32.const 0)) (then (global.set $gwAlpha (i32.const 1))))))
    (if (i32.lt_u (global.get $gwPhase) (i32.const 2)) (then
      (if (local.get $last) (then (return (call $gifWriterHeader))))
      (return (i32.const 0))))
    (if (i32.lt_s (global.get $gwColors) (i32.const 0))
      (then (drop (call $gifColors (local.get $n) (i32.const 1))))
      (else (call $gifExact (local.get $n) (i32.const 0) (global.get $gwAlpha) (i32.const 1)) (drop) (drop)))
    (call $gifWriteIndices (local.get $n) (local.get $last)))

  (func $gifWriteIndices (param $n i32) (param $last i32) (result i32)
    (local $length i32)
    (global.set $writePtr (global.get $gifFramedBytes))
    (local.set $length (call $gifBlocks (call $gifWrite (local.get $n) (local.get $last))))
    (if (local.get $last) (then
      (call $requireSpan (global.get $gifFramedBytes) (i32.add (local.get $length) (i32.const 2))
        (i32.shl (memory.size) (i32.const 16)))
      (i32.store16 offset=163840 (local.get $length) (i32.const 0x3b00))
      (local.set $length (i32.add (local.get $length) (i32.add (i32.const 1) (global.get $gwFinal))))))
    (local.get $length))

  ;; The decoder still owns main memory while rows arrive. Keep the RGB
  ;; histogram in the pool with 512 hash slots and a one-based RGB palette.
  ;; A 16-bit sample is either a histogram bin, 0x8000 for transparency,
  ;; or 0x8001..0x8100 for a color seen before exact palette overflow.
  (global $gpHistogram (mut i32) (i32.const 0))
  (global $gpSlots (mut i32) (i32.const 0))
  (global $gpPalette (mut i32) (i32.const 0))
  (global $gpColors (mut i32) (i32.const 0))
  (global $gpAlpha (mut i32) (i32.const 0))
  (func $gifPackOpen (param $base i32) (param $slots i32) (param $palette i32)
    (global.set $gpHistogram (local.get $base))
    (global.set $gpSlots (local.get $slots))
    (global.set $gpPalette (local.get $palette))
    (global.set $gpColors (i32.const 0))
    (global.set $gpAlpha (i32.const 0)))

  (func $gifPackColor (param $rgb i32) (param $bin i32) (result i32)
    (local $slot i32) (local $p i32) (local $id i32)
    (local.set $slot (i32.shr_u (i32.mul (local.get $rgb) (i32.const 0x9e3779b1)) (i32.const 23)))
    (loop $probe
      (local.set $p (i32.add (global.get $gpSlots) (i32.shl (local.get $slot) (i32.const 1))))
      (local.set $id (i32.load16_u $pool (local.get $p)))
      (if (i32.eqz (local.get $id)) (then
        (if (i32.ge_u (i32.add (global.get $gpColors) (global.get $gpAlpha)) (i32.const 256))
          (then (global.set $gpColors (i32.const -1)) (return (local.get $bin))))
        (global.set $gpColors (local.tee $id (i32.add (global.get $gpColors) (i32.const 1))))
        (i32.store16 $pool (local.get $p) (local.get $id))
        (i32.store $pool (call $addr (global.get $gpPalette) (local.get $id)) (local.get $rgb))))
      (local.set $slot (i32.and (i32.add (local.get $slot) (i32.const 1)) (i32.const 511)))
      (br_if $probe (i32.ne (i32.load $pool (call $addr (global.get $gpPalette) (local.get $id))) (local.get $rgb))))
    (i32.add (i32.const 32768) (local.get $id)))

  (func $gifPackRow (param $src i32) (param $dst i32) (param $bytes i32)
    (local $v i32) (local $bin i32) (local $p i32) (local $sum v128)
    (loop $pixels
      (local.set $v (i32.load $pool (local.get $src)))
      (if (i32.lt_u (local.get $v) (i32.const 0x80000000))
        (then
          (global.set $gpAlpha (i32.const 1))
          (if (i32.eq (global.get $gpColors) (i32.const 256)) (then (global.set $gpColors (i32.const -1))))
          (local.set $bin (i32.const 32768)))
        (else
          (local.set $bin (call $gifBin (local.get $v)))
          (local.set $p (i32.add (global.get $gpHistogram) (i32.shl (local.get $bin) (i32.const 4))))
          ;; Same [count, red, green, blue] sums as gifColors.
          (local.set $sum (i32x4.extend_low_i16x8_u (i16x8.extend_low_i8x16_u
            (i32x4.splat (i32.or (i32.shl (local.get $v) (i32.const 8)) (i32.const 1))))))
          (v128.store $pool (local.get $p) (i32x4.add (v128.load $pool (local.get $p)) (local.get $sum)))
          (if (i32.ge_s (global.get $gpColors) (i32.const 0)) (then
            (local.set $bin (call $gifPackColor (i32.and (local.get $v) (i32.const 0xffffff)) (local.get $bin)))))))
      (i32.store16 $pool (local.get $dst) (local.get $bin))
      (local.set $src (i32.add (local.get $src) (i32.const 4)))
      (local.set $dst (i32.add (local.get $dst) (i32.const 2)))
      (br_if $pixels (local.tee $bytes (i32.sub (local.get $bytes) (i32.const 4))))))

  (func $gifPackHeader (result i32)
    (local $i i32) (local $p i32) (local $v i32)
    (global.set $gwAlpha (global.get $gpAlpha))
    (global.set $gwColors (global.get $gpColors))
    (if (i32.lt_s (global.get $gpColors) (i32.const 0))
      (then (memory.copy 0 $pool (global.get $gifHistogram) (global.get $gpHistogram) (i32.const 524288))))
    ;; Resolve early palette references once, including a late transparent index.
    (loop $palette
      (local.set $i (i32.add (local.get $i) (i32.const 1)))
      (local.set $p (call $addr (global.get $gpPalette) (local.get $i)))
      (local.set $v (i32.load $pool (local.get $p)))
      (if (i32.lt_s (global.get $gpColors) (i32.const 0))
        (then (i32.store $pool (local.get $p) (call $gifBin (local.get $v))))
        (else (call $gif.gifExactPalette.i32.store (i32.mul (local.get $i) (i32.const 3)) (local.get $v))))
      (br_if $palette (i32.lt_u (local.get $i) (i32.const 256))))
    (call $gifWriterHeader))

  (func $gifPackWrite (param $src i32) (param $bytes i32) (result i32)
    (local $i i32) (local $v i32) (local $n i32)
    (local.set $n (i32.shr_u (local.get $bytes) (i32.const 2)))
    (loop $map
      (local.set $v (i32.load16_u $pool (i32.add (local.get $src) (i32.shl (local.get $i) (i32.const 1)))))
      (if (i32.eq (local.get $v) (i32.const 32768))
        (then (local.set $v (i32.const 0)))
        (else
          (if (i32.lt_s (global.get $gpColors) (i32.const 0))
            (then
              (if (i32.gt_u (local.get $v) (i32.const 32768)) (then
                (local.set $v (i32.load $pool (call $addr (global.get $gpPalette) (i32.sub (local.get $v) (i32.const 32768)))))))
              (local.set $v (call $gif.gifIndexMap.i32.load8_u (local.get $v))))
            (else (local.set $v (i32.sub (i32.add (local.get $v) (global.get $gpAlpha)) (i32.const 32769)))))))
      (call $gif.gifIndices.i32.store8 (local.get $i) (local.get $v))
      (br_if $map (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (local.get $n))))
    (global.set $gwPos (i32.add (global.get $gwPos) (local.get $bytes)))
    (call $gifWriteIndices (local.get $n) (i32.eq (global.get $gwPos) (global.get $gwLength))))
