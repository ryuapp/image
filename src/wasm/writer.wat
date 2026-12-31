  ;; One active writer per instance. Begin returns the header (if any);
  ;; subsequent pulls return exactly one span and zero bytes at EOF.
  ;; The host must consume each span before resuming or reusing the instance.
  (global $writePtr (export "writePtr") (mut i32) (i32.const 0))
  (global $writeCount (mut i32) (i32.const 0))
  (global $writePos (mut i32) (i32.const 0))
  (global $writeLast (mut i32) (i32.const 0))
  (global $writeFdat (mut i32) (i32.const 0))
  (global $writePalette (mut i32) (i32.const 0))
  (global $writeAlpha (mut i32) (i32.const 0))
  (global $writeFlags (mut i32) (i32.const 0))
  (global $writeCoeffs (mut i32) (i32.const 0))
  (global $writeCodes (mut i32) (i32.const 0))

  (func $pngBegin (param $w i32) (param $rows i32) (param $height i32)
    (param $end i32) (param $auto i32) (result i32) (local $first i32)
    (global.set $writeFdat (i32.const 0))
    (local.set $first (i32.eq (local.get $end) (local.get $rows)))
    (global.set $writeLast (i32.eq (local.get $end) (local.get $height)))
    (global.set $writeFlags (i32.or (i32.eqz (local.get $first))
      (i32.shl (i32.eqz (global.get $writeLast)) (i32.const 1))))
    (global.set $writePos (i32.const 0))
    (call $pngEncodeRows (local.get $w) (local.get $rows) (local.get $height) (local.get $auto) (local.get $first))
    (global.set $writeAlpha) (global.set $writePalette) (global.set $writeCount)
    (global.set $writePtr (global.get $packetPrefix))
    (select (i32.const 33) (i32.const 0) (local.get $first)))

  ;; PLTE, tRNS and IEND fit in the header scratch before the IDAT window.
  (func $writeSmallChunk (param $tag i32) (param $p i32) (param $n i32) (result i32)
    (global.set $writePtr (global.get $smallChunk))
    (i32.store (global.get $smallChunk) (call $network32 (local.get $n)))
    (i32.store (global.get $smallTag) (local.get $tag))
    (memory.copy (global.get $smallData) (local.get $p) (local.get $n))
    (call $pipeline.smallTrailer.i32.store (local.get $n) (call $network32
      (call $fileCrc (i32.const 30756) (i32.add (local.get $n) (i32.const 4)))))
    (i32.add (local.get $n) (i32.const 12)))

  (func $pngPull (result i32) (local $n i32)
    (if (global.get $writePalette) (then
      (local.set $n (global.get $writePalette)) (global.set $writePalette (i32.const 0))
      (return (call $writeSmallChunk (i32.const 0x45544c50) (global.get $pngTriplets) (local.get $n)))))
    (if (global.get $writeAlpha) (then
      (local.set $n (global.get $writeAlpha)) (global.set $writeAlpha (i32.const 0))
      (return (call $writeSmallChunk (i32.const 0x534e5274) (global.get $pngOpacity) (local.get $n)))))
    (if (i32.lt_u (global.get $writePos) (global.get $writeCount)) (then
      (global.set $writePtr (i32.const 32760))
      (call $pngDataChunk (global.get $writeCount) (global.get $writePos) (global.get $writeFlags))
      (local.set $n) (global.set $writePos)
      (return (local.get $n))))
    (if (global.get $writeLast) (then
      (global.set $writeLast (i32.const 0))
      (return (call $writeSmallChunk (i32.const 0x444e4549) (i32.const 0) (i32.const 0)))))
    (i32.const 0))

  (global $writeSampling (mut i32) (i32.const 0))
  (func $jpegBegin (param $w i32) (param $rows i32) (param $height i32)
    (param $end i32) (param $q f64) (param $interval i32) (result i32) (local $n i32)
    (global.set $writeLast (i32.eq (local.get $end) (local.get $height)))
    (global.set $writePos (i32.const 0))
    (global.set $writePtr (i32.const 8000))
    ;; Sampling is a frame property. Never infer monochrome from a prefix.
    (if (local.get $interval)
      (then
        (if (i32.eq (local.get $end) (local.get $rows)) (then
          (global.set $writeSampling (call $colorSampling (local.get $w) (local.get $rows)
            (call $edgeRound (local.get $q)) (i32.const 12240) (i32.const 50)))))
        (global.set $writeCount (call $jpegBand (local.get $w) (local.get $rows)
          (call $edgeRound (local.get $q)) (global.get $writeSampling))))
      (else (global.set $writeCount (call $jpegSetup (local.get $w) (local.get $rows)
        (call $maxU (i32.const 1) (call $edgeRound (local.get $q)))))))
    (global.set $writeCoeffs (call $addr (global.get $input) (i32.mul (local.get $w) (local.get $rows))))
    (if (i32.ne (local.get $end) (local.get $rows)) (then
      (call $requireSpan (global.get $writeCodes) (i32.const 4096) (call $mainLimit))
      (memory.copy (global.get $jpgHuffman) (global.get $writeCodes) (i32.const 4096))
      (call $jpegRestart (i32.div_u (i32.sub (local.get $end) (local.get $rows)) (local.get $interval)))
      (return (i32.const 2))))
    (local.set $n (call $jpegStreamHeader (local.get $w) (local.get $height) (local.get $interval)))
    ;; The first band is full-sized. Later bands never reach beyond
    ;; its coefficient workspace, including a shorter final band.
    (if (i32.eqz (global.get $writeLast)) (then
      (global.set $writeCodes (i32.add (global.get $writeCoeffs) (i32.shl (global.get $writeCount) (i32.const 7))))
      (call $mmReserve (global.get $writeCodes) (i32.const 4096))
      (memory.copy (global.get $writeCodes) (global.get $jpgHuffman) (i32.const 4096))))
    (local.get $n))

  (func $jpegPull (result i32) (local $n i32)
    (global.set $writePtr (i32.const 16384))
    (block $done (loop $blocks
      (br_if $done (i32.ge_u (global.get $writePos) (global.get $writeCount)))
      (local.set $n (call $jpegChunk (global.get $writeCoeffs) (global.get $writePos) (global.get $writeCount)))
      (global.set $writePos (global.get $jpgCursor))
      (if (local.get $n) (then (return (local.get $n))))
      (br $blocks)))
    (if (global.get $writeLast) (then
      (global.set $writeLast (i32.const 0))
      (i32.store16 (global.get $jpegEndMarker) (i32.const 0xd9ff))
      (return (i32.const 2))))
    (i32.const 0))
