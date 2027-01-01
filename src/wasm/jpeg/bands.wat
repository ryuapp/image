  ;; Large stream inputs use a sliding window of MCU rows. Restart numbers
  ;; and DC predictors are absolute; only coefficient addresses are rebased.
  (global $jOrigin (mut i32) (i32.const 0))
  (global $jPartial (mut i32) (i32.const 0))

  ;; Find the end of an entropy-coded segment without decoding its symbols.
  ;; A trailing FF is retained for the next refill. Stuffed FF and RSTn
  ;; belong to the scan, and are checked by the regular entropy decoder.
  (func $jpegEntropy (export "jpegEntropy") (param $n i32) (result i32)
    (local $i i32) (local $j i32) (local $b i32)
    (block $more (loop $next
      (br_if $more (i32.ge_u (local.get $i) (local.get $n)))
      (if (i32.eq (call $jpeg.jpegEntropyWindow.i32.load8_u (local.get $i)) (i32.const 255)) (then
        (local.set $j (local.get $i))
        (loop $fill
          (br_if $more (i32.ge_u (local.tee $j (i32.add (local.get $j) (i32.const 1))) (local.get $n)))
          (br_if $fill (i32.eq (local.tee $b (call $jpeg.jpegEntropyWindow.i32.load8_u (local.get $j))) (i32.const 255))))
        (if (local.get $b) (then
          (if (i32.ge_u (i32.sub (local.get $b) (i32.const 208)) (i32.const 8))
            (then (return (local.get $i))))))
        (local.set $i (local.get $j))))
      (local.set $i (i32.add (local.get $i) (i32.const 1)))
      (br $next)))
    (i32.xor (local.get $i) (i32.const -1)))

  ;; Checkpoint at 29200: scan descriptors, SOS parameters, entropy state.
  ;; Save the restart index modulo 256 (only its low three bits are
  ;; significant) and the bit count as bytes to fit the 64-bit reservoir.
  ;; Huffman tables are versioned by the host when a DHT changes.
  (func $jpegCheckpoint
    (memory.copy (i32.add (global.get $jpegBandState) (i32.const 128)) (global.get $jpegScanState) (i32.const 36))
    (call $jPause))

  (func $jpegBandScan (export "jpegBandScan") (param $origin i32) (param $end i32)
    (local $factor i32) (local $stop i32)
    (memory.copy (global.get $jpegScanPlanes) (global.get $jpegBandState) (i32.const 128))
    (memory.copy (global.get $jpegScanState) (i32.add (global.get $jpegBandState) (i32.const 128)) (i32.const 36))
    (global.set $jMcu (i32.load (i32.add (global.get $jpegBandState) (i32.const 164))))
    (global.set $jRestart (i32.load8_u (i32.add (global.get $jpegBandState) (i32.const 168))))
    (global.set $jWord (i64.load (i32.add (global.get $jpegBandState) (i32.const 176))))
    (global.set $jLeft (i32.load8_u (i32.add (global.get $jpegBandState) (i32.const 169))))
    (global.set $jEob (i32.load (i32.add (global.get $jpegBandState) (i32.const 172))))
    (local.set $factor (i32.load (i32.add (global.get $jpegScanState) (i32.const 32))))
    (global.set $jOrigin (i32.mul (local.get $origin) (local.get $factor)))
    (local.set $stop (i32.mul (local.get $end) (local.get $factor)))
    (global.set $jPartial (i32.lt_u (local.get $stop) (i32.load (i32.add (global.get $jpegScanState) (i32.const 4)))))
    (if (global.get $jPartial) (then (i32.store (i32.add (global.get $jpegScanState) (i32.const 4)) (local.get $stop)))))

  ;; SOS dimensions in the checkpoint must remain the full scan dimensions.
  (func $jPause
    (memory.copy (global.get $jpegBandState) (global.get $jpegScanPlanes) (i32.const 128))
    (i32.store (i32.add (global.get $jpegBandState) (i32.const 164)) (global.get $jMcu))
    (i32.store8 (i32.add (global.get $jpegBandState) (i32.const 168)) (global.get $jRestart))
    (i64.store (i32.add (global.get $jpegBandState) (i32.const 176)) (global.get $jWord))
    (i32.store8 (i32.add (global.get $jpegBandState) (i32.const 169)) (global.get $jLeft))
    (i32.store (i32.add (global.get $jpegBandState) (i32.const 172)) (global.get $jEob))
    (global.set $jOrigin (i32.const 0))
    (global.set $jPartial (i32.const 0)))

  ;; Keep the context on both sides of the output boundary across windows.
  (global $jbTiles (mut i32) (i32.const 0))
  (global $jbWindowRows (mut i32) (i32.const 0))
  (global $jbGuideOnly (mut i32) (i32.const 0))
  (global $jbOverlap (mut i32) (i32.const 4))
  ;; Each component uses capacity rows plus the saved rows. Keep original
  ;; component heights outside the IDCT descriptors, which are strip-local.
  (func $jpegBandPlanes (param $p i32) (param $capacity i32) (result i32)
    (local $i i32) (local $c i32) (local $d i32) (local $stride i32)
    (loop $planes
      (local.set $c (call $jfComponent (local.get $i)))
      (local.set $d (i32.add (global.get $jpegBandDescriptors) (i32.shl (local.get $i) (i32.const 4))))
      (local.set $stride (i32.shl (i32.mul (i32.load offset=4 (local.get $c))
        (i32.load offset=20 (local.get $c))) (i32.const 7)))
      (i32.store (local.get $c) (local.get $p))
      (i32.store (local.get $d) (local.get $stride))
      (i32.store offset=4 (local.get $d) (i32.load offset=12 (local.get $c)))
      (i32.store offset=8 (local.get $d) (i32.shl (i32.load offset=20 (local.get $c)) (i32.const 3)))
      (local.set $p (i32.add (local.get $p) (i32.mul (local.get $stride) (local.get $capacity))))
      (i32.store offset=12 (local.get $d) (local.get $p))
      (local.set $p (i32.add (local.get $p) (i32.mul (local.get $stride) (global.get $jbOverlap))))
      (br_if $planes (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (global.get $jfCount))))
    (i32.sub (local.get $p) (global.get $input)))

  (func $jbCopyRows (param $to i32) (param $from i32) (param $n i32)
    (call $jSpan (local.get $to) (local.get $n))
    (call $jSpan (local.get $from) (local.get $n))
    (memory.copy (local.get $to) (local.get $from) (local.get $n)))

  (func $jpegBandPrepare (param $row i32) (param $end i32)
    (local $i i32) (local $d i32) (local $p i32) (local $stride i32) (local $n i32)
    (loop $planes
      (local.set $d (i32.add (global.get $jpegBandDescriptors) (i32.shl (local.get $i) (i32.const 4))))
      (local.set $p (i32.load (call $jfComponent (local.get $i))))
      (local.set $stride (i32.load (local.get $d)))
      (if (local.get $row) (then
        (local.set $n (i32.mul (local.get $stride) (global.get $jbOverlap)))
        (call $jbCopyRows (local.get $p) (i32.load offset=12 (local.get $d)) (local.get $n))
        (local.set $p (i32.add (local.get $p) (local.get $n)))))
      (local.set $n (i32.mul (i32.sub (local.get $end) (local.get $row)) (local.get $stride)))
      (call $jSpan (local.get $p) (local.get $n))
      (memory.fill (local.get $p) (i32.const 0) (local.get $n))
      (br_if $planes (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (global.get $jfCount)))))

  (func $jpegBandRender (param $dst i32) (param $w i32) (param $h i32)
    (param $origin i32) (param $end i32) (param $shift i32) (param $adobe i32)
    (param $skip i32)
    (local $i i32) (local $d i32) (local $c i32) (local $stride i32) (local $y i32) (local $mode i32)
    (loop $planes
      (local.set $d (i32.add (global.get $jpegBandDescriptors) (i32.shl (local.get $i) (i32.const 4))))
      (local.set $c (call $jfComponent (local.get $i)))
      (local.set $stride (i32.load (local.get $d)))
      (local.set $y (i32.load offset=4 (local.get $d)))
      (if (i32.lt_u (local.get $end) (global.get $jfRows)) (then
        (call $jbCopyRows (i32.load offset=12 (local.get $d))
          (i32.add (i32.load (local.get $c)) (i32.mul (local.get $stride)
            (i32.sub (i32.sub (local.get $end) (local.get $origin)) (global.get $jbOverlap))))
          (i32.mul (local.get $stride) (global.get $jbOverlap)))
        (local.set $y (i32.mul (local.get $end) (i32.load offset=8 (local.get $d))))))
      (i32.store offset=12 (local.get $c) (i32.sub (local.get $y)
        (i32.mul (local.get $origin) (i32.load offset=8 (local.get $d)))))
      (br_if $planes (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (global.get $jfCount))))
    ;; Even a skipped band must preserve the coefficients for the next halo.
    (if (i32.eqz (local.get $h)) (then (return)))
    ;; Reconstruct only the blocks touched by the detector during a guide pass.
    (if (global.get $jbGuideOnly) (then
      (call $jpegGuideRows (local.get $origin) (local.get $end))
      (return)))
    (if (local.get $shift) (then
      (if (global.get $cropGuide) (then (call $jpegGuideRows (local.get $origin) (local.get $end))))))
    (local.set $mode (call $jfPixelRows (local.get $shift) (local.get $adobe) (local.get $skip) (local.get $h)))
    (if (global.get $jbTiles) (then
      (call $jRenderTiles (local.get $dst) (local.get $w) (local.get $h)
        (i32.and (local.get $mode) (i32.const 255)) (local.get $skip) (global.get $jbScaled))
      (return)))
    (call $jpegRender (local.get $dst) (local.get $w) (local.get $h) (global.get $jfCount)
      (i32.shr_u (local.get $mode) (i32.const 8)) (local.get $adobe)
      (i32.and (local.get $mode) (i32.const 255)) (local.get $skip)))

  ;; Reuse the area sampler with absolute image coordinates. The caller
  ;; includes the preceding rows that straddle the output pixel boundary.
  (func $jpegBandArea (export "jpegBandArea") (param $src i32) (param $dst i32)
    (param $w i32) (param $h i32) (param $width i32) (param $height i32)
    (param $origin i32) (param $first i32) (param $last i32)
    (if (i32.lt_u (i32.mul (local.get $first) (local.get $h))
                  (i32.mul (local.get $origin) (local.get $height))) (then unreachable))
    (call $areaFrom
      (i32.sub (local.get $src) (i32.shl (i32.mul (local.get $origin) (local.get $w)) (i32.const 2)))
      (local.get $dst) (local.get $w) (local.get $h) (local.get $width) (local.get $height)
      (local.get $width) (i32.sub (local.get $last) (local.get $first))
      (i32.const 0) (i32.shl (local.get $first) (i32.const 1)) (i32.eq (global.get $jfCount) (i32.const 4))))

  ;; The upper part of the IO memory holds 128 scan checkpoints after
  ;; the 64 KiB lookahead. Each record has 184 bytes plus two cursors.
  ;; DHT generations are external immutable spans, shared between scans.

  (global $jbW (mut i32) (i32.const 0))
  (global $jbH (mut i32) (i32.const 0))
  (global $jbOW (mut i32) (i32.const 0))
  (global $jbOH (mut i32) (i32.const 0))
  (global $jbShift (mut i32) (i32.const 0))
  (global $jbLines (mut i32) (i32.const 0))
  (global $jbBatch (mut i32) (i32.const 0))
  (global $jbRaster (mut i32) (i32.const 0))
  (global $jbScaled (mut i32) (i32.const 0))
  (global $jbTail (mut i32) (i32.const 0))
  (global $jbRow (mut i32) (i32.const 0))
  (global $jbEnd (mut i32) (i32.const 0))
  (global $jbFirst (mut i32) (i32.const 0))
  (global $jbLimit (mut i32) (i32.const 0))

  (func $jpegCropRows (param $y i32) (param $height i32)
    (global.set $jbFirst (local.get $y))
    (global.set $jbLimit (i32.add (local.get $y) (local.get $height))))

  ;; Keep scan cursors as indices. The first 184 bytes of each record
  ;; hold the decoder checkpoint, followed by two 32-bit stream positions.
  ;; A parallel byte array identifies the version of the Huffman tables.
  (func $jbScanIndex (param $i i32) (result i32)
    (if (i32.ge_u (local.get $i) (i32.const 128)) (then unreachable))
    (if (i32.lt_u (memory.size $io) (i32.const 2)) (then unreachable))
    (local.get $i))
  (func $jbScanPtr (param $i i32) (result i32)
    (i32.add (global.get $scanCheckpoints) (i32.mul (call $jbScanIndex (local.get $i)) (i32.const 192))))
  (global $jbSlot (mut i32) (i32.const 0))
  (global $jbStop (mut i32) (i32.const 0))

  (func $jpegBandsOpen (param $w i32) (param $h i32)
    (param $ow i32) (param $oh i32) (param $shift i32) (result i32)
    (global.set $jrBands (i32.const 1))
    (global.set $jbDirty (i32.const 1)) (global.set $jbVersion (i32.const 0))
    (global.set $jbW (local.get $w)) (global.set $jbH (local.get $h))
    (global.set $jbOW (local.get $ow)) (global.set $jbOH (local.get $oh))
    (global.set $jbShift (local.get $shift))
    (global.set $jbRow (i32.const 0)) (global.set $jbFirst (i32.const 0))
    (global.set $jbLimit (local.get $oh))
    (global.set $jbStop (i32.const 0))
    (call $jpegWindow (local.get $w) (local.get $h) (local.get $ow) (local.get $oh) (local.get $shift))
    (global.set $jbTail) (global.set $jbScaled) (global.set $jbRaster)
    (global.set $jbLines) (global.set $jbBatch)
    (if (i32.gt_u (global.get $jbTail) (i32.sub (global.get $memoryLimit)
      (i32.add (global.get $input) (i32.const 64)))) (then (return (i32.const 0))))
    (call $prepare (global.get $jbTail))
    (call $ioEnsure (i32.const 2))
    (i32.const 1))

  (func $jpegSaveScan (param $live i32) (local $p i32)
    (if (local.get $live) (then (global.set $jbStop (i32.const 0))))
    (local.set $p (call $jbScanPtr (global.get $jbStop)))
    (call $jpegCheckpoint)
    (memory.copy $io 0 (local.get $p) (global.get $jpegBandState) (i32.const 184))
    (i32.store $io offset=184 (local.get $p) (global.get $jbTail))
    (global.set $jbStop (i32.add (global.get $jbStop) (i32.const 1))))

  (func $jpegKeep (result i32) (local $tail i32)
    (local.set $tail (call $jpegRetain (global.get $jbTail)))
    (if (i32.eq (local.get $tail) (i32.const -1)) (then (return (i32.const -1))))
    (if (i32.lt_s (local.get $tail) (i32.const 0)) (then
      (global.set $jbTail (i32.xor (local.get $tail) (i32.const -1)))
      (return (i32.const 0))))
    (global.set $jbTail (local.get $tail))
    (i32.store $io offset=188 (call $jbScanPtr (i32.sub (global.get $jbStop) (i32.const 1))) (local.get $tail))
    (i32.const 1))

  (func $jbOrigin (result i32)
    (i32.sub (call $maxU (global.get $jbRow) (global.get $jbOverlap)) (global.get $jbOverlap)))

  (func $jpegBandsNext (result i32)
    (local $halo i32) (local $span i32)
    (if (i32.ge_u (global.get $jbRow) (global.get $jfRows)) (then (return (i32.const 0))))
    (global.set $jbEnd (call $minU (global.get $jfRows) (i32.add (global.get $jbRow) (global.get $jbBatch))))
    ;; Round intermediate boundaries down to whole VP8 strips. Keep
    ;; a halo for the vertical chroma filter past the last output.
    (if (i32.and (global.get $jbTiles) (i32.lt_u (global.get $jbEnd) (global.get $jfRows))) (then
      (local.set $halo (i32.shr_u (global.get $jbOverlap) (i32.const 1)))
      (local.set $span (i32.div_u (i32.const 64) (global.get $jbLines)))
      (global.set $jbEnd (i32.add (local.get $halo) (i32.mul (local.get $span)
        (i32.div_u (i32.sub (global.get $jbEnd) (local.get $halo)) (local.get $span)))))))
    (call $jpegBandPrepare (global.get $jbRow) (global.get $jbEnd))
    (global.set $jbSlot (i32.const 0))
    (i32.const 1))

  (func $jbResume (result i32)
    (if (i32.ge_u (global.get $jbSlot) (global.get $jbStop)) (then unreachable))
    (memory.copy 0 $io (global.get $jpegBandState) (call $jbScanPtr (global.get $jbSlot)) (i32.const 184))
    (call $jpegBandScan (call $jbOrigin) (global.get $jbEnd))
    (i32.ne (global.get $jbRow) (i32.const 0)))

  (func $jbPause
    (call $jPause)
    (memory.copy $io 0 (call $jbScanPtr (global.get $jbSlot)) (global.get $jpegBandState) (i32.const 184))
    (global.set $jbSlot (i32.add (global.get $jbSlot) (i32.const 1))))

  (func $jpegReplay (local $pos i32) (local $end i32) (local $record i32)
    (local.set $record (call $jbScanPtr (global.get $jbSlot)))
    (local.set $end (i32.load $io offset=188 (local.get $record)))
    (local.set $pos (call $jpegContinue (local.get $end) (call $jbResume) (i32.const 0)
      (i32.load $io offset=184 (local.get $record))))
    (if (i32.or (i32.gt_u (local.get $pos) (local.get $end))
        (i32.and (i32.eq (global.get $jbEnd) (global.get $jfRows)) (i32.ne (local.get $pos) (local.get $end))))
      (then unreachable))
    (i32.store $io offset=184 (local.get $record) (local.get $pos))
    (call $jbPause))

  ;; Resolve the actual component layout after the last header. A zero
  ;; layout requires the generic RGBA renderer. Both surfaces are reused
  ;; for every window and start beyond all retained progressive scan data.
  (func $jpegTileWindow
    (local $cols i32) (local $lines i32) (local $layout i32) (local $bytes i32)
    (call $jfPixelLayout) (local.set $layout) drop
    (if (i32.eqz (local.get $layout)) (then (global.set $jbTiles (i32.const 0))))
    (local.set $lines (call $minU (global.get $jbH)
      (i32.mul (global.get $jbLines) (i32.add (global.get $jbBatch) (global.get $jbOverlap)))))
    (global.set $jbRaster (i32.add (global.get $input) (global.get $jbTail)))
    (if (global.get $jbTiles)
      (then
        (local.set $cols (call $ceilShift (global.get $jbW) (i32.const 4)))
        (local.set $bytes (i32.mul (i32.mul (local.get $cols) (i32.const 384)) (call $ceilShift (local.get $lines) (i32.const 4))))
        (global.set $jbScaled (i32.add (global.get $jbRaster) (local.get $bytes)))
        ;; One pair of SIMD sums per eight pixels follows the packed rows.
        (local.set $bytes (i32.add (local.get $bytes) (i32.shl (local.get $cols) (i32.const 6)))))
      (else (local.set $bytes (i32.shl (i32.mul (global.get $jbW) (local.get $lines)) (i32.const 2)))))
    (call $prepare (i32.add (global.get $jbTail) (local.get $bytes))))

  (func $jpegBandsOutput (result i32 i32 i32) (local $last i32) (local $p i32)
    (if (i32.or (i32.ne (global.get $jbSlot) (global.get $jbStop))
      (i32.eqz (global.get $jbStop))) (then unreachable))
    (if (i32.eqz (global.get $jbRaster)) (then (call $jpegTileWindow)))
    (call $jpegFlush (global.get $jbRaster) (global.get $jbScaled) (global.get $jbW) (global.get $jbH)
      (global.get $jbOW) (global.get $jbOH) (call $jbOrigin) (global.get $jbEnd) (global.get $jbLines)
      (global.get $jbShift) (global.get $jfAdobe) (global.get $jbFirst))
    (local.set $last) (local.set $p)
    (global.set $jbRow (global.get $jbEnd))
    (local.get $p)
    (i32.shl (i32.mul (global.get $jbFirst) (global.get $jbOW)) (i32.const 2))
    (i32.shl (i32.mul (i32.sub (local.get $last) (global.get $jbFirst)) (global.get $jbOW)) (i32.const 2))
    (global.set $jbFirst (local.get $last)))

  ;; A table generation is shared by every scan until the next DHT. Keep
  ;; one byte per checkpoint immediately after the 128 checkpoint slots.
  (global $jbDirty (mut i32) (i32.const 0))
  (global $jbVersion (mut i32) (i32.const 0))
  (global $jbLoaded (mut i32) (i32.const 0))
  (global $jbStreaming (mut i32) (i32.const 0))
  (global $jbState (mut i32) (i32.const 0))
  (global $jbBranch (mut i32) (i32.const 0))
  (func $jbVersionPtr (param $i i32) (result i32)
    (i32.add (global.get $scanVersions) (call $jbScanIndex (local.get $i))))

  (func $jpegSnapshot (result i32 i32)
    (local $save i32)
    (local.set $save (global.get $jbDirty))
    (global.set $jbDirty (i32.const 0))
    (global.set $jbVersion (i32.add (global.get $jbVersion) (local.get $save)))
    (call $jpegSaveScan (i32.const 0))
    (i32.store8 $io (call $jbVersionPtr (i32.sub (global.get $jbStop) (i32.const 1))) (global.get $jbVersion))
    (i32.const 8192) (select (i32.const 28672) (i32.const 0) (local.get $save)))

  (func $jpegDrainOpen (param $live i32)
    (global.set $jbLoaded (i32.const 0))
    (global.set $jbState (i32.const 0))
    (global.set $jbStreaming (local.get $live))
    (if (local.get $live) (then (call $jpegSaveScan (i32.const 1)))))

  ;; 1 copy strip, 2 restore immutable span, 3 refill the input ring.
  (func $jpegDrain (result i32 i32 i32 i32)
    (local $version i32) (local $p i32) (local $offset i32) (local $size i32)
    (loop $next
      (if (i32.eqz (global.get $jbState)) (then
        (if (i32.eqz (call $jpegBandsNext)) (then
          (return (i32.const 0) (i32.const 0) (i32.const 0) (i32.const 0))))
        (global.set $jbState (i32.const 1))
        (if (global.get $jbStreaming) (then
          (global.set $jbBranch (call $jbResume))
          (return (i32.const 3) (i32.const 0) (i32.const 0) (i32.const 65536))))))
      (if (global.get $jbStreaming)
        (then
          (if (i32.eqz (call $jpegWindowScan (global.get $jbBranch))) (then
            (global.set $jbBranch (i32.const 1))
            (return (i32.const 3) (i32.const 0) (i32.const 0) (i32.const 65536))))
          (call $jbPause))
        (else
          (if (i32.lt_u (global.get $jbSlot) (global.get $jbStop)) (then
            (local.set $version (i32.load8_u $io (call $jbVersionPtr (global.get $jbSlot))))
            (if (i32.ne (local.get $version) (global.get $jbLoaded)) (then
              (global.set $jbLoaded (local.get $version))
              (return (i32.const 2) (i32.const 8192) (i32.sub (local.get $version) (i32.const 1)) (i32.const 20480))))
            (call $jpegReplay)
            (br $next)))))
      (call $jpegBandsOutput)
      (local.set $size) (local.set $offset) (local.set $p)
      (global.set $jbState (i32.const 0))
      (br_if $next (global.get $jbGuideOnly))
      (br_if $next (i32.eqz (local.get $size))))
    (i32.const 1) (local.get $p) (local.get $offset) (local.get $size))
