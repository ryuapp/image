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
    (local $n i32) (local $last i32) (local $length i32)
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
    (global.set $writePtr (global.get $gifFramedBytes))
    (local.set $length (call $gifBlocks (call $gifWrite (local.get $n) (local.get $last))))
    (if (local.get $last) (then
      (call $requireSpan (global.get $gifFramedBytes) (i32.add (local.get $length) (i32.const 2))
        (i32.shl (memory.size) (i32.const 16)))
      (i32.store16 offset=163840 (local.get $length) (i32.const 0x3b00))
      (local.set $length (i32.add (local.get $length) (i32.add (i32.const 1) (global.get $gwFinal))))))
    (local.get $length))
