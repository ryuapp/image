  ;; A push borrows the current inflater output window. Resume with -1
  ;; after draining a row. Never advance inflate until the window is empty.
  (global $prPass (mut i32) (i32.const 0))
  (global $prLast (mut i32) (i32.const 0))
  ;; 0 means no history, 1 and 2 identify the last completed slot.
  (global $prWritten (mut i32) (i32.const 0))
  (global $prBits (mut i32) (i32.const 0))
  (global $prBpp (mut i32) (i32.const 0))
  (global $prSample (mut i32) (i32.const 0))
  (global $prSecond (mut i32) (i32.const 0))
  (global $prDst (mut i32) (i32.const 0))
  (global $prSrc (mut i32) (i32.const 0))
  (global $prLeft (mut i32) (i32.const 0))
  (global $prY (mut i32) (i32.const 0))
  (global $prColors (mut i32) (i32.const 0))
  (global $prR (mut i32) (i32.const 0))
  (global $prG (mut i32) (i32.const 0))
  (global $prB (mut i32) (i32.const 0))
  (global $prPacked (mut i32) (i32.const 0))
  (global $prSmall (mut i32) (i32.const 0))
  (global $prHdr (mut f32) (f32.const 0))
  (global $prSize (mut i32) (i32.const 0))
  (global $prEnd (mut i32) (i32.const 0))
  (global $prOffset (mut i32) (i32.const 0))
  (global $prIndex (mut i32) (i32.const 0))

  (func $pngReadInit (param $colors i32) (param $alpha i32)
    (param $small i32) (param $grow i32) (param $hdr f32) (result i32)
    (local $p i32) (local $line i32) (local $rgba i32)
    (local $stride i32) (local $second i32) (local $dst i32) (local $extra i32)
    ;; Bound the pixel width before deriving the scanline size. The
    ;; largest valid PNG pixel uses 64 bits.
    (local.set $rgba (call $mmBytes (global.get $fileWidth) (i32.const 4)))
    (global.set $prHdr (local.get $hdr))
    (global.set $prColors (local.get $colors))
    (global.set $prSmall (local.get $small))
    (call $pngDecodePlan (global.get $fileWidth) (global.get $fileHeight) (global.get $pngType)
      (global.get $pngDepth) (i32.ne (local.get $alpha) (i32.const 0))
      (i32.and (local.get $small) (global.get $pngInterlace)))
    (global.set $prBpp) (global.set $prSample) (local.set $line)
    (global.set $prB) (global.set $prG) (global.set $prR) (global.set $prBits) (drop)
    (if (local.get $colors) (then (call $pngPaletteInit (local.get $colors) (local.get $alpha))))
    (global.set $prPacked (i32.and (i32.and (local.get $grow) (i32.eqz (local.get $alpha)))
      (i32.and (i32.eq (global.get $pngType) (i32.const 2)) (i32.eq (global.get $pngDepth) (i32.const 8)))))
    (global.set $prPass (select (i32.const 0) (i32.const 7) (global.get $pngInterlace)))
    (global.set $prLast (select (i32.const 7) (i32.const 8) (global.get $pngInterlace)))
    (global.set $prY (global.get $fileHeight))
    (global.set $prLeft (i32.const 0))
    ;; Compute both scanline slots once. Publish the derived addresses
    ;; to the suspended reader only after the reservation succeeds.
    (local.set $stride (i32.add (local.get $line) (i32.const 1)))
    (local.set $second (i32.add (global.get $prFirstFilter) (local.get $stride)))
    (local.set $dst (i32.add (local.get $second) (local.get $stride)))
    (local.set $extra (select (call $maxU (local.get $line) (local.get $rgba))
      (i32.const 0) (i32.or (local.get $small) (global.get $pngInterlace))))
    (call $mmReserve (local.get $dst) (i32.add (local.get $rgba) (local.get $extra)))
    (local.set $p (i32.add (local.get $dst) (local.get $rgba)))
    (global.set $prSecond (local.get $second))
    (global.set $prDst (local.get $dst))
    (global.set $prScratch (local.get $p))
    ;; The row consumer borrows RGB, RGBA or the reduced Adam7 width.
    ;; prSample counts additional reductions after the initial half step.
    (if (i32.and (local.get $small) (global.get $pngInterlace)) (then
      (local.set $rgba (i32.shl (call $ceilShift (global.get $fileWidth)
        (i32.add (i32.const 1) (i32.ctz (global.get $prSample)))) (i32.const 2)))))
    (global.set $prEnd (i32.mul (global.get $fileWidth) (global.get $fileHeight)))
    (global.set $prSize (select (i32.mul (global.get $fileWidth) (i32.const 3)) (local.get $rgba) (global.get $prPacked)))
    (global.set $prPending (i32.const 0))
    (global.set $prRows (i32.and (local.get $small) (i32.eqz (global.get $pngInterlace))))
    (local.get $p))

  (func $prNextPass (result i32) (local $n i32)
    (loop $next
      (if (i32.ge_u (global.get $prPass) (global.get $prLast)) (then (return (i32.const 0))))
      (local.set $n (call $pngPass (global.get $prPass) (global.get $fileWidth)
        (global.get $fileHeight) (global.get $prBits)))
      (global.set $prPass (i32.add (global.get $prPass) (i32.const 1)))
      (br_if $next (i32.eqz (local.get $n))))
    (global.set $prWritten (i32.const 0))
    (global.set $prY (i32.load8_u (global.get $pngPassY)))
    (i32.const 1))

  ;; 0 = complete, -1 = request input, -2 = load previous Adam7 row.
  ;; A positive address points to a decoded row at pngIndex.
  (func $pngRead (param $n i32) (result i32)
    (local $after i32) (local $bytes i32) (local $need i32) (local $p i32) (local $count i32) (local $y i32)
    (local $second i32) (local $odd i32) (local $slot i32) (local $write i32) (local $prev i32)
    (if (i32.ge_s (local.get $n) (i32.const 0)) (then
      (if (i32.or (global.get $prLeft) (i32.gt_u (local.get $n) (i32.const 131072))) (then unreachable))
      (global.set $prSrc (global.get $zOut))
      (global.set $prLeft (local.get $n))))
    (loop $next
      (if (i32.ge_u (global.get $prY) (global.get $fileHeight)) (then
        (if (i32.eqz (call $prNextPass)) (then
          (if (global.get $prLeft) (then unreachable))
          (return (i32.const 0))))))
      ;; Reconstruct both addresses from this reservation. Each slot
      ;; contains one filter byte followed by the active pass's samples.
      (local.set $bytes (global.get $prBytes))
      (local.set $second (global.get $prSecond))
      (if (i32.ge_u (local.get $bytes) (i32.sub (local.get $second) (global.get $prFirstFilter))) (then unreachable))
      (local.set $odd (i32.eq (global.get $prHistory) (i32.const 1)))
      (local.set $slot (select (local.get $second) (global.get $prFirstFilter) (local.get $odd)))
      (local.set $need (i32.add (local.get $bytes) (i32.const 1)))
      (if (i32.gt_u (global.get $prWritten) (local.get $need)) (then unreachable))
      (local.set $write (i32.add (local.get $slot) (global.get $prWritten)))
      (local.set $n (call $minU (i32.sub (local.get $need) (global.get $prWritten)) (global.get $prLeft)))
      (call $pngSpan (local.get $write) (local.get $n))
      (call $pngSpan (global.get $prSrc) (local.get $n))
      (memory.copy (local.get $write) (global.get $prSrc) (local.get $n))
      (global.set $prSrc (i32.add (global.get $prSrc) (local.get $n)))
      (global.set $prLeft (i32.sub (global.get $prLeft) (local.get $n)))
      (if (i32.ne (local.tee $after (i32.add (global.get $prWritten) (local.get $n))) (local.get $need)) (then
        (global.set $prWritten (local.get $after))
        (return (i32.const -1))))
      (local.set $count (global.get $prCount))
      (local.set $p (i32.add (local.get $slot) (i32.const 1)))
      (local.set $prev (select (global.get $prFirstFilter) (local.get $second) (local.get $odd)))
      (call $pngUnpack (local.get $p)
        (select (i32.add (local.get $prev) (i32.const 1)) (i32.const 0) (global.get $prHistory))
        (local.get $bytes) (global.get $prBpp)
        (select (i32.const 0) (global.get $prDst) (global.get $prPacked)) (local.get $count) (i32.const 4)
        (global.get $pngType) (global.get $pngDepth) (global.get $pngComponents) (global.get $prColors)
        (global.get $prR) (global.get $prG) (global.get $prB) (global.get $prScratch))
      (if (f32.gt (global.get $prHdr) (f32.const 0)) (then
        (call $hdrRow (local.get $p) (global.get $prDst) (local.get $count)
          (i32.shl (global.get $pngComponents) (i32.const 1)) (global.get $prHdr))))
      (global.set $prHistory (i32.add (local.get $odd) (i32.const 1)))
      (global.set $prWritten (i32.const 0))
      (local.set $y (global.get $prY))
      (global.set $prY (i32.add (local.get $y) (i32.load8_u (global.get $pngPassDY))))
      (global.set $prIndex (local.get $y))
      (if (global.get $prPacked) (then (return (local.get $p))))
      (if (i32.eqz (global.get $pngInterlace)) (then (return (global.get $prDst))))
      (global.set $prIndex (call $pngRowOffset (i32.load8_u (global.get $pngPassX)) (local.get $y)
        (global.get $prSample) (global.get $prSmall) (i32.const 1)))
      (br_if $next (i32.lt_s (global.get $prIndex) (i32.const 0))))
    (select (global.get $prDst) (i32.const -2) (i32.and (i32.eqz (global.get $prSmall))
      (i32.eq (i32.load8_u (global.get $pngPassDX)) (i32.const 1)))))

  (func $pngMerge (param $dst i32)
    (local $x i32) (local $dx i32) (local $n i32)
    (local.set $x (i32.load8_u (global.get $pngPassX)))
    (local.set $dx (i32.load8_u (global.get $pngPassDX)))
    (local.set $n (global.get $prCount))
    (if (global.get $prSmall)
      (then (call $adamHalf (local.get $dst) (global.get $prDst) (global.get $fileWidth)
        (local.get $x) (local.get $dx) (local.get $n) (global.get $prSample)))
      (else (call $adamScatter (local.get $dst) (global.get $prDst)
        (local.get $x) (local.get $dx) (local.get $n)))))

  ;; Common transfer contract for host-backed decoders. Return the action,
  ;; Wasm address, host offset or row index, byte length, and requested capacity.
  (global $prPending (mut i32) (i32.const 0))
  (global $prScratch (mut i32) (i32.const 0))
  (global $prRows (mut i32) (i32.const 0))

  (func $pngTransfer (param $n i32) (param $capacity i32)
    (result i32 i32 i32 i32 i32)
    (local $ptr i32) (local $count i32) (local $size i32)
    (if (i32.eq (global.get $prPending) (i32.const 1)) (then
      (global.set $prPending (i32.const 0))
      (call $pngMerge (global.get $prScratch))
      (return (i32.const 1) (global.get $prScratch) (global.get $prOffset) (global.get $prSize) (i32.const 0))))
    (if (i32.eq (global.get $prPending) (i32.const 3)) (then
      (global.set $prPending (i32.const 2))
      (return (i32.const 1) (call $pngExpandRgb (global.get $prSize)) (global.get $prOffset)
        (i32.shl (global.get $prSize) (i32.const 2)) (i32.const 0))))
    (if (i32.eqz (global.get $prPending)) (then
      (local.set $ptr (call $pngRead (local.get $n)))
      (if (i32.eq (local.get $ptr) (i32.const -1)) (then
        (return (i32.const -1) (i32.const 0) (i32.const 0) (i32.const 0) (i32.const 0))))
      (if (local.get $ptr) (then
        (if (global.get $prRows) (then
          (return (i32.const 2) (local.get $ptr) (global.get $prIndex) (global.get $prSize) (i32.const 0))))
        (global.set $prOffset (i32.mul (global.get $prIndex) (global.get $prSize)))
        (if (i32.gt_u (i32.add (global.get $prOffset) (global.get $prSize)) (local.get $capacity))
          (then (local.set $size (call $minU (i32.mul (global.get $prSize) (global.get $fileHeight))
            (i32.add (local.get $capacity) (i32.const 262144))))))
        (if (i32.eq (local.get $ptr) (i32.const -2)) (then
          (global.set $prPending (i32.const 1))
          (return (i32.const 3) (global.get $prScratch) (global.get $prOffset) (global.get $prSize) (local.get $size))))
        (return (i32.const 1) (local.get $ptr) (global.get $prOffset) (global.get $prSize) (local.get $size))))
      ;; Finish the container and CRC checks before expanding packed pixels.
      (global.set $prPending (i32.const 2))
      (return (i32.const -2) (i32.const 0) (i32.const 0) (i32.const 0) (i32.const 0))))
    (if (i32.or (i32.eqz (global.get $prPacked)) (i32.eqz (global.get $prEnd))) (then
      (return (i32.const 0) (i32.const 0) (i32.const 0) (i32.const 0) (i32.const 0))))
    (local.set $count (call $minU (global.get $prEnd) (i32.const 32768)))
    (global.set $prEnd (i32.sub (global.get $prEnd) (local.get $count)))
    (global.set $prSize (local.get $count))
    (global.set $prOffset (i32.shl (global.get $prEnd) (i32.const 2)))
    (global.set $prPending (i32.const 3))
    (local.set $size (call $rxBytes (global.get $fileWidth) (global.get $fileHeight)))
    (i32.const 3) (i32.add (global.get $input) (i32.const 1))
    (i32.mul (global.get $prEnd) (i32.const 3)) (i32.mul (local.get $count) (i32.const 3))
    (select (local.get $size) (i32.const 0) (i32.ne (local.get $size) (local.get $capacity))))

  ;; 0 open, 1 records before image data, 2 waiting for a destination,
  ;; 3 drain pixels, 4 next inflate window, 5 validate tail, 6 expand RGB.
  (global $pdPhase (mut i32) (i32.const 0))
  (global $pdWindow (mut i32) (i32.const 0))
  (global $pdSeen (mut i32) (i32.const 0))
  (func (export "pngBegin")
    (global.set $pdPhase (i32.const 0)) (global.set $pdSeen (i32.const 0)))

  ;; The final palette storage at [4096,5120) is idle until row setup.
  ;; Keep PLTE and tRNS there while the record reader reuses its window.
  (func (export "pngBind") (param $sink i32) (param $resize i32) (param $available i32)
    (param $scale f32) (result i32 i32 i32 i32 i32)
    (local $dest i32) (local $grow i32) (local $size i32) (local $ptr i32)
    (if (i32.ne (global.get $pdPhase) (i32.const 2)) (then unreachable))
    (call $pngDestination (global.get $fileWidth) (global.get $fileHeight)
      (global.get $pngInterlace) (local.get $sink) (local.get $resize))
    (local.set $grow) (local.set $dest)
    (if (i32.lt_s (local.get $dest) (i32.const 0)) (then
      (return (i32.const -1) (i32.const 0) (i32.const 0) (i32.const 0) (i32.const 0))))
    (memory.copy (global.get $pngColors) (global.get $pngRawColors) (global.get $pngPlte))
    (memory.copy (global.get $pngTransparency) (global.get $pngRawTransparency) (global.get $pngTrns))
    (local.set $ptr (call $pngReadInit
      (select (i32.div_u (global.get $pngPlte) (i32.const 3)) (i32.const 0)
        (i32.eq (global.get $pngType) (i32.const 3)))
      (global.get $pngTrns) (i32.ge_u (local.get $dest) (i32.const 2)) (local.get $grow) (local.get $scale)))
    (local.set $size (call $rxBytes (global.get $fileWidth) (global.get $fileHeight)))
    (if (i32.and (i32.eq (local.get $dest) (i32.const 1)) (i32.ne (local.get $available) (local.get $size)))
      (then (local.set $dest (i32.const 0))))
    (global.set $pdPhase (i32.const 3))
    (local.get $dest) (local.get $grow) (local.get $size) (local.get $ptr)
    (f32.gt (local.get $scale) (f32.const 0)))

  ;; 1..3 pixel transfers, 4 input span, 5 charge, 6 header,
  ;; 7 metadata, 8 request output storage. No suspension between windows
  ;; when all remaining input and output already reside in linear memory.
  (func (export "pngDrive") (param $n i32) (param $capacity i32) (result i32 i32 i32 i32 i32)
    (local $op i32) (local $ptr i32) (local $off i32) (local $size i32) (local $grow i32)
    (local $bit i32)
    (loop $step
      (if (i32.or (i32.eq (global.get $pdPhase) (i32.const 3)) (i32.eq (global.get $pdPhase) (i32.const 6))) (then
        (call $pngTransfer (global.get $pdWindow) (local.get $capacity))
        (local.set $grow) (local.set $size) (local.set $off) (local.set $ptr) (local.set $op)
        (global.set $pdWindow (i32.const -1))
        (if (i32.ge_s (local.get $op) (i32.const 0)) (then
          (return (local.get $op) (local.get $ptr) (local.get $off) (local.get $size) (local.get $grow))))
        (global.set $pdPhase (i32.sub (i32.const 3) (local.get $op)))))
      (if (i32.eqz (global.get $pdPhase))
        (then (global.set $pdPhase (i32.const 1)) (local.set $op (call $pngOpen)))
        (else (local.set $op (call $pngPush (local.get $n)))))
      (local.set $n (i32.const 0))
      (if (i32.gt_s (local.get $op) (i32.const 0)) (then
        (return (i32.const 4) (global.get $piPtr) (i32.const 0) (local.get $op) (i32.const 0))))
      (if (i32.eqz (local.get $op)) (then
        (if (i32.ne (global.get $pdPhase) (i32.const 5)) (then unreachable))
        (global.set $pdPhase (i32.const 6)) (br $step)))
      (if (i32.eq (local.get $op) (i32.const -13)) (then
        (if (i32.eq (global.get $pdPhase) (i32.const 5)) (then unreachable))
        (global.set $pdWindow (global.get $piBytes))
        (if (i32.eq (global.get $pdPhase) (i32.const 1)) (then
          (global.set $pdPhase (i32.const 2))
          (return (i32.const 8) (i32.ne (i32.or (global.get $pngTrns) (i32.and (global.get $pngType) (i32.const 4))) (i32.const 0))
            (i32.eq (global.get $pngDepth) (i32.const 16)) (i32.const 0) (i32.const 0))))
        (global.set $pdPhase (i32.const 3)) (br $step)))
      (if (i32.eq (local.get $op) (i32.const -1)) (then
        (return (i32.const 6) (global.get $fileWidth) (global.get $fileHeight) (i32.const 0) (i32.const 0))))
      (if (i32.eq (local.get $op) (i32.const -2)) (then
        (return (i32.const 5) (i32.const 0) (i32.const 0) (i32.const 0) (i32.const 0))))
      (if (i32.ge_s (local.get $op) (i32.const -4)) (then
        ;; PLTE has at most 256 RGB triples. A tRNS table has one byte per entry.
        (if (i32.gt_u (global.get $piBytes)
          (select (i32.const 768) (i32.const 256) (i32.eq (local.get $op) (i32.const -3)))) (then unreachable))
        (call $pngSpan (global.get $piPtr) (global.get $piBytes))
        (memory.copy (select (global.get $pngRawColors) (global.get $pngRawTransparency) (i32.eq (local.get $op) (i32.const -3)))
          (global.get $piPtr) (global.get $piBytes))
        (br $step)))
      (local.set $off (i32.sub (i32.const -5) (local.get $op)))
      (if (i32.ge_u (local.get $off) (i32.const 6)) (then
        (local.set $bit (i32.shl (i32.const 1) (local.get $off)))
        (br_if $step (i32.and (global.get $pdSeen) (local.get $bit)))
        (global.set $pdSeen (i32.or (global.get $pdSeen) (local.get $bit)))))
      (if (i32.eq (local.get $off) (i32.const 6)) (then
        (return (i32.const 9) (call $exifOrientation (global.get $piPtr) (global.get $piBytes))
          (i32.const 0) (i32.const 0) (i32.const 0))))
      (return (i32.const 7) (global.get $piPtr) (local.get $off) (global.get $piBytes) (i32.const 0)))
    unreachable)
