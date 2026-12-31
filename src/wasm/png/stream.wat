  ;; Output prefixes are published before the first body chunk. The longest
  ;; one is RIFF + VP8X + ANIM (44 bytes). Each writer has its own region.

  ;; Return a host action for each eight-byte record. IDAT can be supplied
  ;; incrementally. Unknown ancillary data is drained with bounded storage.
  (global $pngLength (export "pngLength") (mut i32) (i32.const 0))
  (global $pngPhase (mut i32) (i32.const 0))
  (global $pngUsed (mut i32) (i32.const 0))
  (data $chunkNames "IDATIENDPLTEtRNScICPsRGBcHRMgAMAmDCVcLLIeXIfiCCPacTLfcTLfdATIHDR")
  (func $pngStart (export "pngStart")
    (memory.init $chunkNames (global.get $pngChunkNames) (i32.const 0) (i32.const 60))
    (global.set $pngPhase (i32.const 0))
    (global.set $pngUsed (i32.const 0))
    (global.set $pngPlte (i32.const 0))
    (global.set $pngTrns (i32.const 0)))

  (func $pngKind (export "pngKind") (param $p i32) (result i32)
    (local $tag i32) (local $i i32) (local $v i32)
    (call $pngSpan (local.get $p) (i32.const 8))
    (global.set $pngLength (call $read32be (local.get $p)))
    (if (i32.lt_s (global.get $pngLength) (i32.const 0)) (then unreachable))
    (local.set $tag (i32.load offset=4 (local.get $p)))
    (local.set $v (local.get $tag))
    (loop $letters
      (if (i32.ge_u (i32.sub (i32.and (local.get $v) (i32.const 223)) (i32.const 65)) (i32.const 26)) (then unreachable))
      (local.set $v (i32.shr_u (local.get $v) (i32.const 8)))
      (br_if $letters (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (i32.const 4))))
    (local.set $i (i32.const 0))
    (loop $names
      (if (i32.eq (local.get $tag) (i32.load (call $addr (global.get $pngChunkNames) (local.get $i))))
        (then (return (i32.add (local.get $i) (i32.const 1)))))
      (br_if $names (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (i32.const 15))))
    (if (i32.eqz (i32.and (local.get $tag) (i32.const 32))) (then unreachable))
    (i32.const 0))

  (func $pngRecord (export "pngRecord") (param $p i32) (result i32)
    (local $id i32) (local $n i32)
    (local.set $id (call $pngKind (local.get $p)))
    (local.set $n (global.get $pngLength))
    (if (i32.eq (local.get $id) (i32.const 1)) (then
      (if (i32.or (i32.eq (global.get $pngPhase) (i32.const 2))
        (i32.and (i32.eq (global.get $pngType) (i32.const 3)) (i32.eqz (global.get $pngPlte)))) (then unreachable))
      (global.set $pngPhase (i32.const 1))
      (global.set $pngUsed (i32.or (global.get $pngUsed) (local.get $n)))
      (return (local.get $id))))
    (if (global.get $pngPhase) (then (global.set $pngPhase (i32.const 2))))
    (if (i32.eq (local.get $id) (i32.const 2)) (then
      (if (i32.or (local.get $n) (i32.eqz (global.get $pngUsed))) (then unreachable))
      (return (local.get $id))))
    (if (i32.eq (local.get $id) (i32.const 3)) (then
      (if (i32.or (global.get $pngPhase) (i32.or (global.get $pngPlte) (global.get $pngTrns))) (then unreachable))
      (if (i32.or (i32.eqz (i32.and (global.get $pngType) (i32.const 3)))
        (i32.or (i32.gt_u (i32.sub (local.get $n) (i32.const 1)) (i32.const 767)) (i32.rem_u (local.get $n) (i32.const 3)))) (then unreachable))
      (if (i32.and (i32.eq (global.get $pngType) (i32.const 3))
        (i32.gt_u (local.get $n) (i32.shl (i32.const 3) (global.get $pngDepth)))) (then unreachable))
      (global.set $pngPlte (local.get $n))
      (return (local.get $id))))
    (if (i32.eq (local.get $id) (i32.const 4)) (then
      (if (i32.or (global.get $pngPhase) (i32.or (global.get $pngTrns) (i32.eqz (local.get $n)))) (then unreachable))
      (if (i32.eq (global.get $pngType) (i32.const 3))
        (then (if (i32.gt_u (local.get $n) (i32.div_u (global.get $pngPlte) (i32.const 3))) (then unreachable)))
        (else (if (i32.or (i32.gt_u (global.get $pngType) (i32.const 2))
          (i32.ne (local.get $n) (i32.shl (global.get $pngComponents) (i32.const 1)))) (then unreachable))))
      (global.set $pngTrns (local.get $n))
      (return (local.get $id))))
    (if (i32.le_u (local.get $id) (i32.const 10)) (then
      (return (select (i32.const 0) (local.get $id) (i32.or (global.get $pngPhase) (i32.gt_u (local.get $n) (i32.const 32)))))))
    (select (local.get $id) (i32.const 0) (i32.and (i32.le_u (local.get $id) (i32.const 12))
      (i32.le_u (local.get $n) (i32.const 1048576)))))

  (func $pngPaletteInit (param $colors i32) (param $alpha i32)
    (local $i i32) (local $p i32)
    (local.set $p (global.get $pngColorWords))
    (loop $entries
      (i32.store (call $addr (global.get $pngPaletteRGBA) (local.get $i)) (i32.load (local.get $p)))
      (i32.store8 (call $addr (global.get $pngPaletteAlpha) (local.get $i))
        (select (call $png.pngTransparency.i32.load8_u (local.get $i)) (i32.const 255) (i32.lt_u (local.get $i) (local.get $alpha))))
      (local.set $p (i32.add (local.get $p) (i32.const 3)))
      (br_if $entries (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (local.get $colors)))))

  ;; Keep the active pass dimensions with the reader across suspensions.
  (global $prHistory (mut i32) (i32.const 0))
  (global $prCount (mut i32) (i32.const 0))
  (global $prBytes (mut i32) (i32.const 0))

  ;; Pass 7 denotes the single non-interlaced pass. Return an empty
  ;; descriptor for the passes absent in a small image.
  (func $pngPass (export "pngPass") (param $pass i32) (param $w i32) (param $h i32) (param $bits i32) (result i32)
    (local $x i32) (local $y i32) (local $dx i32) (local $dy i32) (local $row i32)
    (memory.init $passes (global.get $pngPasses) (i32.shl (local.get $pass) (i32.const 2)) (i32.const 4))
    (local.set $x (i32.load8_u (global.get $pngPassX)))
    (local.set $y (i32.load8_u (global.get $pngPassY)))
    (if (i32.or (i32.ge_u (local.get $x) (local.get $w)) (i32.ge_u (local.get $y) (local.get $h)))
      (then (return (i32.const 0))))
    (local.set $dx (i32.load8_u (global.get $pngPassDX)))
    (local.set $dy (i32.load8_u (global.get $pngPassDY)))
    (local.set $w (call $jfDiv (i32.sub (local.get $w) (local.get $x)) (local.get $dx)))
    (local.set $h (call $jfDiv (i32.sub (local.get $h) (local.get $y)) (local.get $dy)))
    (local.set $row (call $jfDiv (i32.mul (local.get $w) (local.get $bits)) (i32.const 8)))
    ;; A new pass has no predecessor. Reset it before publishing the
    ;; new dimensions, even if the pass uses the same row storage.
    (global.set $prHistory (i32.const 0))
    (global.set $prCount (local.get $w))
    (global.set $prBytes (local.get $row))
    (i32.mul (local.get $h) (i32.add (local.get $row) (i32.const 1))))

  (func $isIdat (param $p i32) (result i32)
    (i32.eq (i32.load offset=4 (local.get $p)) (i32.const 0x54414449)))

  ;; IDAT sits directly in the gap before the filtered rows. Prefix it
  ;; in the final eight scratch bytes and append CRC before copying out.
  (func $pngDataChunk (param $size i32) (param $offset i32)
    (param $flags i32) (result i32 i32) (local $n i32) (local $crc i32)
    (loop $blocks
      (local.set $n (call $pngBlock (local.get $size) (local.get $offset) (local.get $n) (local.get $flags)))
      (local.set $offset (i32.add (local.get $offset) (i32.const 65535)))
      (br_if $blocks (i32.and (i32.lt_u (local.get $offset) (local.get $size)) (i32.lt_u (local.get $n) (i32.const 65536)))))
    (if (global.get $writeFdat) (then (return (local.get $offset) (call $tlFdat (local.get $n)))))
    (call $pngSpan (i32.const 32768) (local.get $n))
    (call $pngSpan (i32.add (i32.const 32768) (local.get $n)) (i32.const 4))
    (i32.store (global.get $idatSize) (call $network32 (local.get $n)))
    (i32.store (global.get $idatTag) (i32.const 0x54414449))
    (local.set $crc (call $crcUpdate (i32.const -1) (i32.const 32764) (i32.add (local.get $n) (i32.const 4))))
    (i32.store offset=32768 (local.get $n) (call $network32 (i32.xor (local.get $crc) (i32.const -1))))
    (local.get $offset) (i32.add (local.get $n) (i32.const 12)))

  ;; Stills select an indexed or reduced representation when possible.
  ;; All APNG frames and streaming bands share one RGBA8 header.
  (func $pngEncodeRows (param $w i32) (param $h i32)
    (param $height i32) (param $auto i32) (param $first i32) (result i32 i32 i32)
    (local $type i32) (local $depth i32) (local $bits i32) (local $stride i32)
    (local.set $type (i32.const 6))
    (local.set $depth (i32.const 8))
    ;; A complete image can choose a palette. For a series of bands the
    ;; header must account for every later row, including unseen alpha.
    (if (i32.eq (local.get $auto) (i32.const 2)) (then
      (call $pngPack (local.get $w) (local.get $h) (i32.const 3) (i32.const 8) (i32.const 0))
      (local.set $type (i32.const 2))))
    (if (i32.eq (local.get $auto) (i32.const 1)) (then
      (drop (call $pngAuto (local.get $w) (local.get $h)))
      (local.set $type (global.get $pngType))
      (local.set $depth (global.get $pngDepth))))
    (local.set $bits (i32.mul (call $pngShape (local.get $type) (local.get $depth)) (local.get $depth)))
    (local.set $stride (call $ceilShift (i32.mul (local.get $w) (local.get $bits)) (i32.const 3)))
    (drop (call $pngFilter (local.get $stride) (local.get $h) (call $ceilShift (local.get $bits) (i32.const 3))
      (select (i32.const 0) (i32.const -1) (i32.or (i32.eq (local.get $type) (i32.const 3))
        (i32.lt_u (local.get $depth) (i32.const 8))))))
    (call $crcInit)
    (if (local.get $first) (then
      (call $pngPrefix (global.get $packetPrefix) (local.get $w) (local.get $height) (local.get $depth) (local.get $type) (i32.const 0))))
    (i32.mul (i32.add (local.get $stride) (i32.const 1)) (local.get $h))
    (select (global.get $pngPlte) (i32.const 0) (i32.eq (local.get $type) (i32.const 3)))
    (select (global.get $pngTrns) (i32.const 0) (i32.eq (local.get $type) (i32.const 3))))

  (func $pngDecodePlan (param $w i32) (param $h i32)
    (param $type i32) (param $depth i32) (param $trns i32) (param $small i32)
    (result i32 i32 i32 i32 i32 i32 i32 i32)
    (local $r i32) (local $g i32) (local $b i32) (local $n i32) (local $bits i32) (local $sample i32) (local $line i32)
    (local.set $n (call $pngShape (local.get $type) (local.get $depth)))
    (local.set $bits (i32.mul (local.get $n) (local.get $depth)))
    (local.set $r (i32.const -1))
    (if (i32.and (local.get $trns) (i32.ne (local.get $type) (i32.const 3)))
      (then (local.set $r (call $read16be (global.get $pngTransparency)))))
    (local.set $g (local.get $r)) (local.set $b (local.get $r))
    (if (i32.and (local.get $trns) (i32.eq (local.get $type) (i32.const 2))) (then
      (local.set $g (call $read16be (global.get $pngGreenKey)))
      (local.set $b (call $read16be (global.get $pngBlueKey)))))
    (local.set $line (call $ceilShift (i32.mul (local.get $w) (local.get $bits)) (i32.const 3)))
    (local.set $sample (i32.const 1))
    (if (local.get $small) (then
      (loop $reduce
        (local.set $w (call $ceilShift (local.get $w) (i32.const 1)))
        (local.set $h (call $ceilShift (local.get $h) (i32.const 1)))
        (if (call $largeRaster (local.get $w) (local.get $h)) (then
          (local.set $sample (i32.shl (local.get $sample) (i32.const 1)))
          (br $reduce))))))
    (local.get $n) (local.get $bits) (local.get $r) (local.get $g) (local.get $b)
    (local.get $line) (local.get $sample) (call $ceilShift (local.get $bits) (i32.const 3)))

  ;; Negative means the pass contributes no samples to this reduced row.
  (func $pngRowOffset (param $x i32) (param $y i32)
    (param $sample i32) (param $half i32) (param $stride i32) (result i32)
    (if (i32.and (i32.or (local.get $x) (local.get $y)) (i32.sub (local.get $sample) (i32.const 1)))
      (then (return (i32.const -1))))
    (i32.mul (i32.shr_u (i32.div_u (local.get $y) (local.get $sample)) (local.get $half)) (local.get $stride)))

  (func $pngExpandRgb (param $n i32) (result i32)
    (local $src i32) (local $dst i32)
    (if (i32.gt_u (i32.sub (local.get $n) (i32.const 1)) (i32.const 32767)) (then unreachable))
    (local.set $src (i32.add (global.get $input) (i32.const 1)))
    (local.set $dst (i32.add (local.get $src) (i32.const 98304)))
    (call $pngRgb8 (local.get $src) (local.get $dst) (local.get $n) (i32.const 4))
    (local.get $dst))
