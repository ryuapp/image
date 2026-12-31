  ;; Transport lease. Only streamClose releases the instance.
  ;; 0 idle, 1 refill, 4 drain, 5 reserved, 7 running, 12 pull,
  ;; 13 output awaiting acknowledgement, 16 completed.
  (global $engine (mut i32) (i32.const 0))
  (func $engineState (export "engineState") (result i32) (global.get $engine))
  (func $engineExpect (param $expected i32)
    (if (i32.ne (global.get $engine) (local.get $expected)) (then unreachable)))
  (global (export "defaultQuality") i32 (i32.const 85))

  ;; Only input, output, completion and drain cross the stream boundary.
  ;; The remaining states select a continuation in flow/*.wat.
  (func $streamStep (export "streamStep") (result i32)
    (local $state i32)
    (loop $run
      (local.set $state (call $flowPoll))
      (br_if $run (i32.eqz (local.get $state)))
      (if (i32.le_u (local.get $state) (i32.const 4)) (then (return (local.get $state))))
      (block $invalid
        (block $frame (block $exif (block $finish (block $sequence
        (block $canvas (block $pull (block $render (block $apng
        (block $probe (block $gif (block $plane (block $riff
        (block $png (block $jpeg (block $header (block $start
          (br_table $start $header $jpeg $png $riff $plane $gif $probe
                    $apng $render $pull $canvas $sequence $finish $exif $frame
                    $invalid (i32.sub (local.get $state) (i32.const 5))))
        (call $flowStart)    (br $run))
        (call $flowHeader)   (br $run))
        (call $flowJpeg)     (br $run))
        (call $flowPng)      (br $run))
        (call $flowRiff)     (br $run))
        (call $flowPlane)    (br $run))
        (call $flowGif)      (br $run))
        (call $flowProbe)    (br $run))
        (call $flowApng)     (br $run))
        (call $flowRender)   (br $run))
        (call $xlPull)       (br $run))
        (call $outputStep)   (br $run))
        (call $flowSequence) (br $run))
        (call $flowFinish)   (br $run))
        (call $flowExif)     (br $run))
        (call $flowFrame)    (br $run)))
    unreachable)
