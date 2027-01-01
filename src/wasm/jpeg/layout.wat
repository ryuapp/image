  ;; Return IDCT scale, decoded dimensions, output dimensions, visible
  ;; dimensions for the caller's limit check, and whether to stream MCU rows.
  (func $jpegPlan (param $w i32) (param $h i32)
    (param $tw i32) (param $th i32) (param $cover i32) (param $aspect i32) (param $squeeze i32)
    (result i32 i32 i32 i32 i32 i32 i32 i32)
    (local $shift i32) (local $x i32) (local $y i32) (local $ow i32) (local $oh i32)
    (local $vw i32) (local $vh i32) (local $ratio f64) (local $bands i32)
    (local.set $shift (call $jpegScale (local.get $w) (local.get $h) (local.get $tw) (local.get $th) (local.get $cover)))
    (local.set $ow (local.tee $x (call $ceilShift (local.get $w) (local.get $shift))))
    (local.set $oh (local.tee $y (call $ceilShift (local.get $h) (local.get $shift))))
    (local.set $bands (i32.and (i32.ne (local.get $shift) (i32.const 0))
      (i32.gt_u (global.get $jfBytes) (i32.const 16777216))))
    (if (i32.and (call $largeRaster (local.get $x) (local.get $y))
        (i32.ne (i32.or (local.get $tw) (local.get $th)) (i32.const 0))) (then
      (local.set $bands (i32.const 1))
      (call $fitImage (global.get $jpegFit) (local.get $w) (local.get $h)
        (local.get $tw) (local.get $th) (local.get $cover)
        (select (i32.const 3) (i32.const 1) (local.get $aspect)) (f64.const 0.5) (f64.const 0.5))
      (local.set $ow (i32.load (global.get $jpegFit)))
      (local.set $oh (i32.load (i32.add (global.get $jpegFit) (i32.const 4))))
      (local.set $vw (select (local.get $tw) (i32.load (i32.add (global.get $jpegFit) (i32.const 8))) (local.get $squeeze)))
      (local.set $vh (select (local.get $th) (i32.load (i32.add (global.get $jpegFit) (i32.const 12))) (local.get $squeeze)))
      ;; Preserve aspect ratio for the later gravity operation.
      (if (call $largeRaster (local.get $ow) (local.get $oh)) (then
        (local.set $ratio (f64.sqrt (f64.div (f64.const 4194304)
          (f64.convert_i32_u (i32.mul (local.get $x) (local.get $y))))))
        (local.set $ow (call $maxU (i32.const 1) (i32.trunc_f64_u
          (f64.mul (local.get $ratio) (f64.convert_i32_u (local.get $x))))))
        (local.set $oh (call $maxU (i32.const 1) (i32.trunc_f64_u
          (f64.mul (local.get $ratio) (f64.convert_i32_u (local.get $y))))))))))
    (local.get $shift) (local.get $x) (local.get $y) (local.get $ow) (local.get $oh)
    (local.get $vw) (local.get $vh) (local.get $bands))

  ;; Reuse the input window for RGBA strips or packed VP8 macroblocks.
  ;; Negative strip count signals an allocation over the 60 MiB workspace.
  (func $jpegWorkspace (param $w i32) (param $h i32) (param $vp i32)
    (result i32 i32)
    (local $strip i32) (local $packed i32) (local $aligned i32) (local $need i32)
    (local $cols i32) (local $i i32) (local $p i32)
    (local.set $strip (call $minU (local.get $h) (i32.div_u (i32.const 65536) (local.get $w))))
    (local.set $aligned (call $maxU (i32.const 65536)
      (i32.and (i32.add (i32.shl (i32.mul (local.get $strip) (local.get $w)) (i32.const 2))
        (i32.const 7)) (i32.const -8))))
    ;; The strip is the smallest candidate. Reserve room for its planes
    ;; first, then compare larger layouts with the remaining capacity.
    (if (i32.gt_u (global.get $jfBytes) (i32.sub (i32.const 62881728) (local.get $aligned)))
      (then (return (i32.const -1) (i32.const 0))))
    (if (local.get $vp) (then
      (if (i32.lt_u (call $maxU (local.get $w) (local.get $h)) (i32.const 16384)) (then
        (local.set $cols (call $ceilShift (local.get $w) (i32.const 4)))
        (local.set $packed (i32.mul (i32.mul (local.get $cols)
          (call $ceilShift (local.get $h) (i32.const 4))) (i32.const 384)))
        (local.set $need (i32.add (local.get $packed) (i32.shl (local.get $cols) (i32.const 6))))
        (if (i32.gt_u (local.get $need) (i32.sub (i32.const 62881728) (global.get $jfBytes)))
          (then (local.set $packed (i32.const 0)))
          (else (local.set $aligned (call $maxU (local.get $aligned) (local.get $need)))))))))
    ;; When no packed tiles are requested, reserve the final canvas before
    ;; the coefficient planes. Keep strip rendering for constrained workspaces.
    (if (i32.eqz (local.get $vp)) (then
      (local.set $need (call $maxU (local.get $aligned)
        (i32.and (i32.add (call $rxBytes (local.get $w) (local.get $h)) (i32.const 7)) (i32.const -8))))
      (if (i32.le_u (local.get $need) (i32.sub (i32.const 62881728) (global.get $jfBytes)))
        (then (local.set $aligned (local.get $need)) (local.set $strip (local.get $h))))))
    (local.set $aligned (i32.add (global.get $input) (local.get $aligned)))
    (call $mmReserve (local.get $aligned) (i32.add (global.get $jfBytes) (i32.const 64)))
    (memory.fill (local.get $aligned) (i32.const 0) (global.get $jfBytes))
    (loop $planes
      (local.set $p (call $jfComponent (local.get $i)))
      (i32.store (local.get $p) (i32.add (i32.load (local.get $p)) (local.get $aligned)))
      (br_if $planes (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (global.get $jfCount))))
    (local.get $strip) (local.get $packed))

  ;; Chroma interpolation needs one MCU row per side. The area filter and
  ;; crop guide also sample across row boundaries and need two per side.
  (func $jpegWindow (param $w i32) (param $h i32)
    (param $ow i32) (param $oh i32) (param $shift i32) (result i32 i32 i32 i32 i32)
    (local $lines i32) (local $batch i32) (local $cap i32) (local $raster i32) (local $span i32)
    (local $resized i32) (local $start i32) (local $rows i32)
    (local.set $lines (i32.shr_u (i32.shl (global.get $jfV) (i32.const 3)) (local.get $shift)))
    (global.set $jbOverlap (select (i32.const 4) (i32.const 2)
      (i32.or (global.get $cropGuide) (i32.or (i32.ne (local.get $w) (local.get $ow))
        (i32.ne (local.get $h) (local.get $oh))))))
    ;; Budget for live coefficients and rendered pixels together.
    (local.set $batch (call $minU (global.get $jfRows) (call $maxU (i32.const 6)
      (i32.div_u (i32.const 3145728) (i32.add (i32.div_u (global.get $jfBytes) (global.get $jfRows))
        (i32.shl (i32.mul (local.get $w) (local.get $lines)) (i32.const 3)))))))
    ;; Decoder storage is live for one strip plus the filter lookahead.
    ;; Align a packed strip to 64 rows, keeping the minimum overlap for
    ;; chroma interpolation on both sides of every window.
    (if (i32.and (global.get $jbTiles) (i32.eq (global.get $jbOverlap) (i32.const 2))) (then
      (local.set $batch (call $minU (local.get $batch)
        (call $maxU (i32.const 5) (i32.add (i32.shr_u (global.get $jbOverlap) (i32.const 1)) (i32.div_u (i32.const 64) (local.get $lines))))))))
    (if (i32.and (i32.ne (global.get $jbWindowRows) (i32.const 0))
          (i32.eq (global.get $jbOverlap) (i32.const 2))) (then
      (local.set $batch (call $minU (local.get $batch)
        (call $maxU (i32.const 6) (i32.div_u (global.get $jbWindowRows) (local.get $lines)))))))
    (local.set $cap (i32.add (local.get $batch) (global.get $jbOverlap)))
    (local.set $raster (i32.add (global.get $input) (i32.const 65536)))
    ;; A guide installed before binding at full resolution only needs the
    ;; jCacheOpen scratch space (256 sets and one packed pixel rectangle).
    (global.set $jbGuideOnly (i32.and (i32.ne (global.get $cropGuide) (i32.const 0)) (i32.eqz (local.get $shift))))
    (if (global.get $jbGuideOnly) (then
      (local.set $start (i32.add (local.get $raster) (i32.const 135280)))
      (return (local.get $batch) (local.get $lines) (local.get $raster) (local.get $start)
        (call $jpegBandPlanes (local.get $start) (local.get $cap)))))
    (local.set $span (i32.mul (local.get $lines) (local.get $cap)))
    ;; Multi-window input must be able to supply a whole VP8 strip plus halo.
    (if (global.get $jbTiles) (then
      ;; Edge replication must fit the writer's existing 64-row input.
      (local.set $rows (call $minU (local.get $h) (i32.const 64)))
      (global.set $jbTiles (i32.and
        (i32.le_u (i32.mul (i32.const 384) (i32.mul (call $ceilShift (local.get $w) (i32.const 4))
          (call $ceilShift (local.get $rows) (i32.const 4))))
          (i32.shl (i32.mul (local.get $w) (local.get $rows)) (i32.const 2)))
        (i32.or (i32.eq (local.get $batch) (global.get $jfRows))
          (i32.and (i32.ge_u (local.get $lines) (i32.const 8))
            (i32.ge_u (local.get $batch) (i32.add (i32.shr_u (global.get $jbOverlap) (i32.const 1)) (i32.div_u (i32.const 64) (local.get $lines))))))))
      ;; APP14 may still change the layout. Reserve the raster after scans.
      (if (global.get $jbTiles) (then
        (return (local.get $batch) (local.get $lines) (i32.const 0) (i32.const 0)
          (call $jpegBandPlanes (local.get $raster) (local.get $cap)))))))
    (local.set $start (local.tee $resized (i32.add (local.get $raster)
      (i32.shl (i32.mul (local.get $span) (local.get $w)) (i32.const 2)))))
    (if (i32.or (i32.ne (local.get $w) (local.get $ow)) (i32.ne (local.get $h) (local.get $oh)))
      (then (local.set $start (i32.add (local.get $start) (i32.shl
        (i32.mul (i32.add (local.get $span) (i32.const 1)) (local.get $ow)) (i32.const 2))))))
    (local.get $batch) (local.get $lines)
    (local.get $raster) (local.get $resized) (call $jpegBandPlanes (local.get $start) (local.get $cap)))

  ;; Seed all legal symbols for subsequent restart intervals before
  ;; constructing the shared Huffman tables. Insert DRI after JFIF.
  (func $jpegStreamHeader (param $w i32) (param $h i32)
    (param $rows i32) (result i32)
    (local $i i32) (local $s i32) (local $p i32) (local $n i32) (local $interval i32)
    (local $ny i32) (local $nx i32)
    (local.set $nx (i32.load (global.get $jpgNx)))
    (local.set $ny (i32.load (global.get $jpgNy)))
    (if (i32.eqz (local.get $rows)) (then
      (return (call $jpegHeader (local.get $w) (local.get $h) (local.get $nx) (local.get $ny)
        (i32.eq (i32.load (global.get $jpgOrder)) (i32.const 1))))))
    (loop $symbols
      (local.set $s (i32.and (local.get $i) (i32.const 255)))
      (if (select
          (i32.or (i32.or (i32.eqz (local.get $s)) (i32.eq (local.get $s) (i32.const 240)))
            (i32.lt_u (i32.sub (i32.and (local.get $s) (i32.const 15)) (i32.const 1)) (i32.const 10)))
          (i32.le_u (local.get $s) (i32.const 11)) (i32.and (local.get $i) (i32.const 256)))
        (then
          (local.set $p (i32.add (global.get $jpgHuffman) (i32.shl (local.get $i) (i32.const 2))))
          (i32.store (local.get $p) (i32.add (i32.load (local.get $p)) (i32.const 1)))))
      (br_if $symbols (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (i32.const 1024))))
    (local.set $interval (i32.div_u (i32.mul (i32.load (global.get $jpgCols)) (local.get $rows))
      (i32.shl (local.get $ny) (i32.const 3))))
    (local.set $n (call $jpegHeader (local.get $w) (local.get $h) (local.get $nx) (local.get $ny) (i32.const 0)))
    (memory.copy (global.get $jpgShiftedMarkers) (global.get $jpgMarkers) (i32.sub (local.get $n) (i32.const 20)))
    (i32.store (global.get $jpgMarkers) (i32.const 0x0400ddff))
    (i32.store8 (global.get $jpgIntervalHi) (i32.shr_u (local.get $interval) (i32.const 8)))
    (i32.store8 (global.get $jpgIntervalLo) (local.get $interval))
    (i32.add (local.get $n) (i32.const 6)))

  ;; A block emits at most 64 * 27 bits, doubled by byte stuffing.
  (func $jpegChunk (param $src i32) (param $i i32) (param $n i32) (result i32)
    (local $end i32)
    (local.set $end (i32.add (local.get $i) (i32.div_u (i32.sub (local.get $src) (i32.const 16400)) (i32.const 432))))
    (call $jpegOutputScan (local.get $src) (local.get $i) (call $minU (local.get $end) (local.get $n))
      (local.get $n) (i32.load (global.get $jpgOrder)) (i32.const 81920)))

  ;; Render an MCU window and return only complete output rows. Keep one
  ;; MCU row per side for chroma, two when sampling across windows.
  (func $jpegFlush (param $raster i32) (param $resized i32)
    (param $w i32) (param $h i32) (param $ow i32) (param $oh i32)
    (param $origin i32) (param $end i32) (param $lines i32)
    (param $shift i32) (param $adobe i32) (param $first i32) (result i32 i32)
    (local $y i32) (local $n i32) (local $last i32) (local $skip i32)
    (local.set $y (i32.mul (local.get $origin) (local.get $lines)))
    (local.set $n (i32.sub (call $minU (local.get $h) (i32.mul (local.get $end) (local.get $lines))) (local.get $y)))
    (local.set $last (local.get $oh))
    (if (i32.lt_u (local.get $end) (global.get $jfRows)) (then
      (local.set $last (call $edgeRound (f64.div
        (f64.convert_i32_u (i32.mul (i32.mul (i32.sub (local.get $end) (i32.shr_u (global.get $jbOverlap) (i32.const 1)))
          (local.get $lines)) (local.get $oh))) (f64.convert_i32_u (local.get $h)))))))
    ;; IDCT needs the overlap, but RGB rows before the first pending
    ;; sample have already been delivered. Area filtering uses the full span.
    (if (i32.and (i32.eq (local.get $w) (local.get $ow)) (i32.eq (local.get $h) (local.get $oh)))
      (then
        (local.set $last (call $minU (local.get $last) (global.get $jbLimit)))
        (if (i32.le_u (local.get $last) (local.get $first))
          (then (local.set $n (i32.const 0)))
          (else
            (local.set $skip (i32.sub (local.get $first) (local.get $y)))
            (local.set $n (i32.sub (local.get $last) (local.get $y)))))))
    (call $jpegBandRender (local.get $raster) (local.get $w) (local.get $n)
      (local.get $origin) (local.get $end) (local.get $shift) (local.get $adobe) (local.get $skip))
    (if (i32.le_u (local.get $last) (local.get $first))
      (then (return (i32.const 0) (local.get $first))))
    (if (i32.or (i32.ne (local.get $w) (local.get $ow)) (i32.ne (local.get $h) (local.get $oh))) (then
      (call $jpegBandArea (local.get $raster) (local.get $resized) (local.get $w)
        (local.get $h) (local.get $ow) (local.get $oh) (local.get $y) (local.get $first) (local.get $last))
      (return (local.get $resized) (local.get $last))))
    (local.get $raster)
    (local.get $last))

  (func $jpegPixelMode (export "jpegPixelMode") (param $shift i32) (param $adobe i32) (result i32 i32)
    (local $mode i32)
    (local.set $mode (call $jfPixels (local.get $shift) (local.get $adobe)))
    (i32.and (local.get $mode) (i32.const 255)) (i32.shr_s (local.get $mode) (i32.const 8)))

  (func $jpegRestart (param $index i32)
    (i32.store16 (global.get $jpgJfifPrefix) (i32.or (i32.const 0xd0ff)
      (i32.shl (i32.and (i32.sub (local.get $index) (i32.const 1)) (i32.const 7)) (i32.const 8)))))

  ;; The output destination, IDCT scale and scratch lease form one decision.
  ;; Row consumers plan their input dimensions before reserving storage.
  (global $jrStrip (mut i32) (i32.const 0))
  (global $jrPacked (mut i32) (i32.const 0))
  (global $jrLayout (mut i32) (i32.const 0))
  (global $jrScale (mut i32) (i32.const 0))
  (global $jrW (mut i32) (i32.const 0))
  (global $jrH (mut i32) (i32.const 0))

  (func (export "jpegBind") (param $sink i32) (param $tw i32) (param $th i32)
    (param $fit i32) (param $rotate i32) (param $orientation i32) (param $tiles i32) (param $rowShift i32)
    (result i32 i32 i32 i32 i32)
    (local $w i32) (local $h i32) (local $ow i32) (local $oh i32)
    (local $vw i32) (local $vh i32) (local $bands i32) (local $shift i32)
    (local $sw i32) (local $sh i32)
    (local.set $sw (global.get $fileWidth)) (local.set $sh (global.get $fileHeight))
    (if (i32.or (local.get $sink) (local.get $rowShift))
      (then
        (local.set $shift (local.get $rowShift))
        (local.set $ow (local.tee $w (call $ceilShift (local.get $sw) (local.get $shift))))
        (local.set $oh (local.tee $h (call $ceilShift (local.get $sh) (local.get $shift))))
        (local.set $bands (i32.const 1)))
      (else
        (call $jpegTarget (local.get $sw) (local.get $sh) (local.get $tw) (local.get $th)
          (local.get $fit) (local.get $rotate) (local.get $orientation))
        (local.set $bands) (local.set $vh) (local.set $vw) (local.set $oh) (local.set $ow)
        (local.set $h) (local.set $w) (local.set $shift)
        (if (i32.or (local.get $vw) (local.get $vh)) (then
          (if (call $rasterClass (local.get $vw) (local.get $vh)) (then
            (return (i32.const -1) (i32.const 0) (i32.const 0) (i32.const 0) (i32.const 0))))))
        (if (call $rasterClass (local.get $ow) (local.get $oh)) (then
          (return (i32.const -1) (i32.const 0) (i32.const 0) (i32.const 0) (i32.const 0))))))
    (if (local.get $bands) (then
      (if (i32.eqz (call $jpegBandsOpen (local.get $w) (local.get $h) (local.get $ow)
        (local.get $oh) (local.get $shift))) (then
          (return (i32.const -2) (i32.const 0) (i32.const 0) (i32.const 0) (i32.const 0))))
      (return (i32.const 1) (local.get $ow) (local.get $oh) (local.get $sw) (local.get $sh))))
    (global.set $jrScale (local.get $shift))
    (global.set $jrW (local.get $w)) (global.set $jrH (local.get $h))
    (call $jpegWorkspace (local.get $w) (local.get $h) (local.get $tiles))
    (global.set $jrPacked) (global.set $jrStrip)
    (i32.shr_s (global.get $jrStrip) (i32.const 31)) (local.get $w) (local.get $h)
    (select (local.get $sw) (i32.const 0) (local.get $shift))
    (select (local.get $sh) (i32.const 0) (local.get $shift)))

  (global $jrTransform (mut i32) (i32.const 0))
  (func $jpegSurface (result i32)
    (call $jpegPixelMode (global.get $jrScale) (global.get $jfAdobe))
    (global.set $jrTransform) (global.set $jrLayout)
    (select (global.get $jrPacked) (i32.const 0) (global.get $jrLayout)))

  (func (export "jpegPack") (result i32)
    (call $jRenderTiles (global.get $input) (global.get $jrW) (global.get $jrH)
      (global.get $jrLayout) (i32.const 0) (i32.add (global.get $input) (global.get $jrPacked)))
    (global.get $jrPacked))
