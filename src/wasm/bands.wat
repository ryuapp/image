  (global $stripW (mut i32) (i32.const 0))
  (global $stripH (mut i32) (i32.const 0))
  (global $stripRows (mut i32) (i32.const 0))
  (global $stripY (mut i32) (i32.const 0))
  (global $stripN (mut i32) (i32.const 0))
  (global $stripX (mut i32) (i32.const 0))
  (global $stripLossy (mut i32) (i32.const 0))
  (global $stripAlpha (mut i32) (i32.const 0))
  (global $stripBytes (mut i32) (i32.const 0))
  (global $stripTransparent (mut i32) (i32.const 0))
  (global $stripQ (mut f64) (f64.const 0))

  (func $stripOpen (param $w i32) (param $h i32) (param $rows i32)
    (param $format i32) (param $q f64)
    (global.set $stripW (local.get $w))
    (if (i32.ne (local.get $format) (i32.const 4)) (then
      (call $prepare (i32.add (call $stripBytes (call $minU (local.get $rows) (local.get $h)))
        (i32.add (global.get $pngGap) (local.get $rows))))))
    (global.set $stripH (local.get $h))
    (global.set $stripRows (local.get $rows))
    (global.set $outKind (local.get $format))
    (global.set $stripQ (local.get $q))
    (global.set $stripLossy (call $useVP8 (local.get $w) (local.get $h) (local.get $q)))
    (global.set $stripBytes (i32.const 0))
    (global.set $stripTransparent (i32.const 0))
    (global.set $stripAlpha (i32.const 0))
    (global.set $stripY (i32.const 0)))

  (func (export "stripDone") (result i32)
    (i32.eq (global.get $stripY) (global.get $stripH)))

  (func $stripBytes (param $n i32) (result i32)
    (i32.shl (i32.mul (global.get $stripW) (local.get $n)) (i32.const 2)))

  (func (export "stripPush") (param $bytes i32) (result i32)
    (local $p i32)
    (if (i32.or (i32.ne (local.get $bytes) (call $stripBytes (i32.const 1)))
          (i32.ge_u (global.get $stripY) (global.get $stripH)))
      (then (return (i32.const 0x80000000))))
    (local.set $p (call $stripBytes (i32.rem_u (global.get $stripY) (global.get $stripRows))))
    (global.set $stripY (i32.add (global.get $stripY) (i32.const 1)))
    (global.set $stripN (call $bandRows (global.get $stripY) (global.get $stripH) (global.get $stripRows)))
    (if (global.get $stripN) (then (global.set $stripX (i32.const 0))))
    (local.get $p))

  (func (export "stripNext") (result i32 i32)
    (local $y i32)
    (global.set $stripX (i32.const 0))
    (local.set $y (global.get $stripY))
    (global.set $stripN (call $minU (global.get $stripRows) (i32.sub (global.get $stripH) (local.get $y))))
    (global.set $stripY (i32.add (local.get $y) (global.get $stripN)))
    (call $stripBytes (local.get $y)) (call $stripBytes (global.get $stripY)))

  (func $stripBegin (result i32)
    (call $outReset)
    (global.set $encState (i32.const 2))
    (call $outPublish (call $stripFirst)))

  (func $stripFirst (result i32)
    (if (result i32) (i32.eq (global.get $outKind) (i32.const 1))
      (then (call $jpegBegin (global.get $stripW) (global.get $stripN) (global.get $stripH)
        (global.get $stripY) (global.get $stripQ)
        (select (global.get $stripRows) (i32.const 0) (i32.lt_u (global.get $stripN) (global.get $stripH)))))
      (else (call $pngBegin (global.get $stripW) (global.get $stripN) (global.get $stripH)
        (global.get $stripY) (select (i32.const 1) (select (i32.const 0) (i32.const 2) (global.get $sinkAlpha))
          (i32.and (i32.eqz (global.get $sinkFrame)) (i32.eq (global.get $stripN) (global.get $stripH))))))))

  ;; Persistent ring state belongs to the committed prefix, never to the
  ;; transient scratch allocated at or after the input cursor.
  (func $rowCheck (param $ctx i32) (param $bytes i32)
    (if (i32.gt_u (global.get $input) (i32.shl (memory.size) (i32.const 16))) (then unreachable))
    (if (i32.gt_u (local.get $ctx) (global.get $input)) (then unreachable))
    (if (i32.gt_u (local.get $bytes) (i32.sub (global.get $input) (local.get $ctx))) (then unreachable)))

  ;; Row kernels receive the relative base of a checked stage record.
  ;; 0..63 plan, 64..95 row counters and geometry, 96..171 kernel state.
  ;; A checked stage owns the ring header. Only its pixels live in scratch.
  ;; Fields at 172..191 hold data, stride and capacity, then an aligned
  ;; pair of counters for the head and length.
  (func $mmRingInit (param $r i32) (param $data i32) (param $stride i32) (param $cap i32)
    (call $pipeline.stageRows.i32.store.136 (local.get $r)
      (call $mmRingEnd (local.get $data) (local.get $stride) (local.get $cap)))
    (call $pipeline.stageRows.i32.store.172 (local.get $r) (local.get $data))
    (call $pipeline.stageRows.i32.store.176 (local.get $r) (local.get $stride))
    (call $pipeline.stageRows.i32.store.180 (local.get $r) (local.get $cap))
    (call $pipeline.stageRows.i64.store.184 (local.get $r) (i64.const 0)))

  (func $mmRingAt (param $r i32) (param $index i32) (result i32)
    (i32.add (call $pipeline.stageRows.i32.load.172 (local.get $r)) (i32.mul (local.get $index) (call $pipeline.stageRows.i32.load.176 (local.get $r)))))

  ;; Return zero for backpressure. A contiguous consumer (e.g. row sampling)
  ;; can slide the live suffix on wrap before it borrows the next window.
  (func $mmRingPush (param $r i32) (param $linear i32) (result i32)
    (local $used i32) (local $cap i32) (local $head i32) (local $tail i32)
    (local $data i32) (local $src i32) (local $len i32) (local $stride i32) (local $end i32)
    (local.set $used (call $pipeline.stageRows.i32.load.188 (local.get $r)))
    (local.set $cap (call $pipeline.stageRows.i32.load.180 (local.get $r)))
    (if (i32.ge_u (local.get $used) (local.get $cap)) (then (return (i32.const 0))))
    (local.set $head (call $pipeline.stageRows.i32.load.184 (local.get $r)))
    (local.set $tail (i32.add (local.get $head) (local.get $used)))
    (if (i32.ge_u (local.get $tail) (local.get $cap))
      (then
        (if (local.get $linear)
          (then
            (if (i32.ne (local.get $tail) (local.get $cap)) (then unreachable))
            ;; On a linear wrap the live elements fill the suffix exactly.
            (local.set $data (call $pipeline.stageRows.i32.load.172 (local.get $r)))
            (local.set $stride (call $pipeline.stageRows.i32.load.176 (local.get $r)))
            (local.set $len (call $mmBytes (local.get $used) (local.get $stride)))
            (local.set $end (i32.add (local.get $data) (call $mmBytes (local.get $cap) (local.get $stride))))
            (if (i32.gt_u (local.get $end) (i32.shl (memory.size) (i32.const 16))) (then unreachable))
            (if (i32.gt_u (local.get $data) (local.get $end)) (then unreachable))
            (if (i32.gt_u (local.get $len) (i32.sub (local.get $end) (local.get $data))) (then unreachable))
            (local.set $src (i32.sub (local.get $end) (local.get $len)))
            (memory.copy (local.get $data) (local.get $src) (local.get $len))
            (call $pipeline.stageRows.i32.store.184 (local.get $r) (i32.const 0))
            (local.set $tail (local.get $used)))
          (else (local.set $tail (i32.sub (local.get $tail) (local.get $cap)))))))
    (call $pipeline.stageRows.i32.store.188 (local.get $r) (i32.add (local.get $used) (i32.const 1)))
    (call $mmRingAt (local.get $r) (local.get $tail)))

  (func $mmRingDrop (param $r i32) (param $n i32)
    (local $used i32) (local $head i32) (local $cap i32)
    (local.set $used (call $pipeline.stageRows.i32.load.188 (local.get $r)))
    (if (i32.gt_u (local.get $n) (local.get $used)) (then unreachable))
    (local.set $head (i32.add (call $pipeline.stageRows.i32.load.184 (local.get $r)) (local.get $n)))
    (local.set $cap (call $pipeline.stageRows.i32.load.180 (local.get $r)))
    (if (i32.ge_u (local.get $head) (local.get $cap))
      (then (local.set $head (i32.sub (local.get $head) (local.get $cap)))))
    (call $pipeline.stageRows.i32.store.184 (local.get $r) (local.get $head))
    (call $pipeline.stageRows.i32.store.188 (local.get $r) (i32.sub (local.get $used) (local.get $n))))

  ;; Rolling resize window. Only retain rows sampled again by the next row.

  ;; 0 rsW, 4 rsH, 8 rsSW, 12 rsSH, 16 rsOX, 20 rsOY, 24 rsOW, 28 rsOH, 32 rsArea, 36 rsDst, 40 ring end, 44 rsTop, 48 rsIn, 52 rsOut, 56 rsFirst, 60 rsEnd
  ;; 64 table, 68 vertical, 72 packed u16 left/right (exclusive)
  (func $rsY (param $ctx i32) (result i32)
    (i32.add (call $pipeline.stageRows.i32.load.116 (local.get $ctx)) (i32.shl (call $pipeline.stageRows.i32.load.148 (local.get $ctx)) (i32.const 1))))

  (func $rsWindow (param $ctx i32) (local $end i32) (local $first i32)
    (local $v i32) (local $count i32)
    (if (local.tee $v (call $pipeline.stageRows.i32.load.164 (local.get $ctx)))
      (then
        (if (i32.ge_u (call $pipeline.stageRows.i32.load.148 (local.get $ctx)) (call $pipeline.stageRows.i32.load.124 (local.get $ctx))) (then (return)))
        (call $lanczosWeights (local.get $v) (call $pipeline.stageRows.i32.load.100 (local.get $ctx))
          (call $pipeline.stageRows.i32.load.108 (local.get $ctx)) (call $pipeline.stageRows.i32.load.148 (local.get $ctx))
          (call $pipeline.stageRows.i32.load.116 (local.get $ctx)) (f64.const 0))
        (local.set $count) (local.set $first)
        (local.set $end (i32.add (local.get $first) (local.get $count))))
      (else
        (call $rowWindow (call $pipeline.stageRows.i32.load.100 (local.get $ctx)) (call $pipeline.stageRows.i32.load.108 (local.get $ctx)) (call $rsY (local.get $ctx)) (call $pipeline.stageRows.i32.load.128 (local.get $ctx)))
        (local.set $end) (local.set $first)))
    (call $pipeline.stageRows.i32.store.156 (local.get $ctx) (local.get $end)) (call $pipeline.stageRows.i32.store.152 (local.get $ctx) (local.get $first)))

  (func $rsStart (param $ctx i32) (param $w i32) (param $h i32) (param $sw i32) (param $sh i32)
    (param $ox i32) (param $oy i32) (param $ow i32) (param $oh i32) (param $areaOnly i32)
    (local $area i32) (local $bytes i32) (local $stride i32) (local $data i32)
    (local $useLanczos i32) (local $table i32) (local $vertical i32) (local $left i32) (local $right i32) (local $dst i32)
    (if (i32.or (i32.gt_u (i32.sub (local.get $w) (i32.const 1)) (i32.const 16383))
          (i32.gt_u (i32.sub (local.get $h) (i32.const 1)) (i32.const 16383))) (then unreachable))
    ;; The ring, output and filter tables share the work arena.
    (call $mmBegin (global.get $input))
    (call $rowStorage (local.get $w) (local.get $h) (local.get $sw) (local.get $sh))
    (local.set $bytes) (local.set $area)
    ;; Retain source rows through sampling and the output through the
    ;; consumer's write. Both lifetimes include the sampling stage.
    (local.set $stride (i32.shl (local.get $w) (i32.const 2)))
    (call $resizePlan (local.get $w) (local.get $h) (local.get $sw) (local.get $sh)
      (local.get $ow) (local.get $oh) (i32.const 0)) drop drop (local.set $useLanczos) drop
    (if (local.get $areaOnly) (then (local.set $useLanczos (i32.const 0))))
    (if (local.get $useLanczos) (then
      ;; Up to twelve live taps plus slack to amortize linear ring compaction.
      (local.set $bytes (i32.mul (local.get $stride) (i32.const 24)))))
    (local.set $data (call $mmAppend (local.get $bytes)))
    (local.set $dst (call $mmAppend (call $mmBytes (local.get $ow) (i32.const 4))))
    (if (local.get $useLanczos) (then
      (local.set $vertical (call $mmAppend (i32.add (i32.const 48) (i32.shl (local.get $w) (i32.const 4)))))
      ;; Keep the complete record extent with its table pointer.
      (local.set $table (call $mmAppend (call $mmBytes (local.get $ow) (i32.const 52))))))
    (global.set $input (call $mmCommit))
    (call $pipeline.stageRows.i64.store.160 (local.get $ctx) (i64.const 0))
    (call $pipeline.stageRows.i32.store.132 (local.get $ctx) (local.get $dst))
    (call $pipeline.stageRows.i32.store.96 (local.get $ctx) (local.get $w))
    (call $pipeline.stageRows.i32.store.100 (local.get $ctx) (local.get $h))
    (call $pipeline.stageRows.i32.store.104 (local.get $ctx) (local.get $sw))
    (call $pipeline.stageRows.i32.store.108 (local.get $ctx) (local.get $sh))
    (call $pipeline.stageRows.i32.store.112 (local.get $ctx) (local.get $ox))
    (call $pipeline.stageRows.i32.store.116 (local.get $ctx) (local.get $oy))
    (call $pipeline.stageRows.i32.store.120 (local.get $ctx) (local.get $ow))
    (call $pipeline.stageRows.i32.store.124 (local.get $ctx) (local.get $oh))
    (call $pipeline.stageRows.i32.store.140 (local.get $ctx) (i32.const 0))
    (call $pipeline.stageRows.i32.store.144 (local.get $ctx) (i32.const 0))
    (call $pipeline.stageRows.i32.store.148 (local.get $ctx) (i32.const 0))
    (call $pipeline.stageRows.i32.store.128 (local.get $ctx) (local.get $area))
    (if (local.get $table) (then
      (call $lanczosColumns (local.get $table) (local.get $w) (local.get $sw) (local.get $ow) (local.get $ox))
      (local.set $right) (local.set $left)
      (call $pipeline.stageRows.i32.store.160 (local.get $ctx) (local.get $table))
      (call $pipeline.stageRows.i32.store.164 (local.get $ctx) (local.get $vertical))
      ;; rsStart bounds both column indices by the 16384-pixel input width.
      (call $pipeline.stageRows.i32.store.168 (local.get $ctx)
        (i32.or (local.get $left) (i32.shl (local.get $right) (i32.const 16))))))
    (call $mmRingInit (local.get $ctx) (local.get $data) (local.get $stride)
      (i32.div_u (local.get $bytes) (local.get $stride)))
    (call $rsWindow (local.get $ctx)))

  (func $rsInput (param $ctx i32) (result i32 i32) (local $y i32) (local $ptr i32)
    (call $rowCheck (call $pipeline.stageRows.i32.load.136 (local.get $ctx)) (i32.const 0))
    (local.set $y (call $pipeline.stageRows.i32.load.144 (local.get $ctx)))
    (call $pipeline.stageRows.i32.store.144 (local.get $ctx) (i32.add (local.get $y) (i32.const 1)))
    (if (i32.or (i32.ge_u (call $pipeline.stageRows.i32.load.148 (local.get $ctx)) (call $pipeline.stageRows.i32.load.124 (local.get $ctx))) (i32.lt_u (local.get $y) (call $pipeline.stageRows.i32.load.152 (local.get $ctx))))
      (then (return (i32.const 0) (i32.const 0))))
    (if (i32.eq (local.get $y) (call $pipeline.stageRows.i32.load.152 (local.get $ctx))) (then (call $pipeline.stageRows.i32.store.140 (local.get $ctx) (local.get $y))))
    (local.set $ptr (call $mmRingPush (local.get $ctx) (i32.const 1)))
    (if (i32.eqz (local.get $ptr)) (then unreachable))
    ;; A table-backed sampler can write directly into a matching sink.
    (local.get $ptr) (i32.ne (call $pipeline.stageRows.i32.load.160 (local.get $ctx)) (i32.const 0)))

  (func $rsPull (param $ctx i32) (param $target i32) (result i32)
    (local $first i32) (local $slot i32) (local $table i32) (local $bounds i32)
    (call $rowCheck (call $pipeline.stageRows.i32.load.136 (local.get $ctx)) (i32.const 0))
    (if (i32.and (i32.lt_u (call $pipeline.stageRows.i32.load.148 (local.get $ctx)) (call $pipeline.stageRows.i32.load.124 (local.get $ctx)))
                 (i32.ge_u (call $pipeline.stageRows.i32.load.144 (local.get $ctx)) (call $pipeline.stageRows.i32.load.156 (local.get $ctx))))
      (then
        (if (local.tee $table (call $pipeline.stageRows.i32.load.160 (local.get $ctx)))
          (then
            ;; The linear ring is contiguous from its head. Resolve the
            ;; first live tap once, before walking the source columns.
            (local.set $first (call $pipeline.stageRows.i32.load.152 (local.get $ctx)))
            (local.set $slot (i32.add (call $pipeline.stageRows.i32.load.184 (local.get $ctx))
              (i32.sub (local.get $first) (call $pipeline.stageRows.i32.load.140 (local.get $ctx)))))
            (call $lanczosRow (i32.const 0)
              (i32.add (call $pipeline.stageRows.i32.load.172 (local.get $ctx)) (i32.mul (local.get $slot) (call $pipeline.stageRows.i32.load.176 (local.get $ctx))))
              (select (i32.or (local.get $target) (i32.const 0x80000000))
                (call $pipeline.stageRows.i32.load.132 (local.get $ctx)) (local.get $target)) (call $pipeline.stageRows.i32.load.96 (local.get $ctx))
              (local.get $table) (call $pipeline.stageRows.i32.load.120 (local.get $ctx))
              (i32.sub (call $pipeline.stageRows.i32.load.156 (local.get $ctx)) (local.get $first))
              (call $pipeline.stageRows.i32.load.164 (local.get $ctx))
              (i32.and (local.tee $bounds (call $pipeline.stageRows.i32.load.168 (local.get $ctx))) (i32.const 65535))
              (i32.shr_u (local.get $bounds) (i32.const 16))))
          (else
            (call $sampleStrip (call $pipeline.stageRows.i32.load.172 (local.get $ctx))
              (i32.sub (call $pipeline.stageRows.i32.load.140 (local.get $ctx)) (call $pipeline.stageRows.i32.load.184 (local.get $ctx)))
              (call $pipeline.stageRows.i32.load.132 (local.get $ctx)) (call $pipeline.stageRows.i32.load.96 (local.get $ctx)) (call $pipeline.stageRows.i32.load.100 (local.get $ctx))
              (call $pipeline.stageRows.i32.load.104 (local.get $ctx)) (call $pipeline.stageRows.i32.load.108 (local.get $ctx))
              (call $pipeline.stageRows.i32.load.120 (local.get $ctx)) (i32.const 1) (call $pipeline.stageRows.i32.load.112 (local.get $ctx)) (call $rsY (local.get $ctx)))))
        (call $pipeline.stageRows.i32.store.148 (local.get $ctx) (i32.add (call $pipeline.stageRows.i32.load.148 (local.get $ctx)) (i32.const 1)))
        (call $rsWindow (local.get $ctx))
        (return (i32.const 1))))
    (if (i32.gt_u (call $pipeline.stageRows.i32.load.152 (local.get $ctx)) (call $pipeline.stageRows.i32.load.140 (local.get $ctx)))
      (then
        (call $mmRingDrop (local.get $ctx) (call $minU
          (call $pipeline.stageRows.i32.load.188 (local.get $ctx)) (i32.sub (call $pipeline.stageRows.i32.load.152 (local.get $ctx)) (call $pipeline.stageRows.i32.load.140 (local.get $ctx)))))
        (call $pipeline.stageRows.i32.store.140 (local.get $ctx) (call $pipeline.stageRows.i32.load.152 (local.get $ctx)))))
    (i32.const 0))

  ;; The centre rows can be emitted once their lower filter halo is present.
  ;; 0 haloStride, 4 haloH, 8 haloR, 12 haloLines, 16 haloFirst, 20 haloTop, 24 haloY
  (func $haloOpen (param $ctx i32) (param $w i32) (param $h i32) (param $r i32) (param $rows i32)
    (result i32 i32) (local $size i32) (local $out i32) (local $lines i32)
    (call $pipeline.stageRows.i32.store.96 (local.get $ctx) (i32.shl (local.get $w) (i32.const 2)))
    (call $pipeline.stageRows.i32.store.100 (local.get $ctx) (local.get $h))
    (call $pipeline.stageRows.i32.store.104 (local.get $ctx) (local.get $r))
    (call $pipeline.stageRows.i32.store.112 (local.get $ctx) (i32.const 0))
    (call $pipeline.stageRows.i32.store.116 (local.get $ctx) (i32.const 0))
    (call $pipeline.stageRows.i32.store.120 (local.get $ctx) (i32.const 0))
    (call $paintBand (local.get $h) (local.get $r) (local.get $rows))
    (local.set $out) (local.set $size) (local.set $lines) (call $pipeline.stageRows.i32.store.108 (local.get $ctx) (local.get $lines))
    (i32.mul (local.get $size) (call $pipeline.stageRows.i32.load.96 (local.get $ctx)))
    (i32.mul (local.get $out) (call $pipeline.stageRows.i32.load.96 (local.get $ctx))))

  (func $haloPush (param $ctx i32) (result i32) (local $p i32)
    (local.set $p (i32.mul (call $pipeline.stageRows.i32.load.96 (local.get $ctx)) (i32.sub (call $pipeline.stageRows.i32.load.120 (local.get $ctx)) (call $pipeline.stageRows.i32.load.116 (local.get $ctx)))))
    (call $pipeline.stageRows.i32.store.120 (local.get $ctx) (i32.add (call $pipeline.stageRows.i32.load.120 (local.get $ctx)) (i32.const 1)))
    (select (i32.xor (local.get $p) (i32.const -1)) (local.get $p)
      (i32.or (i32.eq (call $pipeline.stageRows.i32.load.120 (local.get $ctx)) (call $pipeline.stageRows.i32.load.100 (local.get $ctx)))
        (i32.eq (call $pipeline.stageRows.i32.load.120 (local.get $ctx))
          (i32.add (call $pipeline.stageRows.i32.load.112 (local.get $ctx)) (i32.add (call $pipeline.stageRows.i32.load.108 (local.get $ctx)) (call $pipeline.stageRows.i32.load.104 (local.get $ctx))))))))

  (func (export "haloPull") (param $ctx i32) (result i32 i32 i32 i32 i32)
    (local $end i32) (local $next i32)
    (call $bandEnd (call $pipeline.stageRows.i32.load.120 (local.get $ctx)) (call $pipeline.stageRows.i32.load.100 (local.get $ctx)) (call $pipeline.stageRows.i32.load.104 (local.get $ctx)))
    (local.set $next) (local.set $end)
    (call $pipeline.stageRows.i32.load.116 (local.get $ctx))
    (i32.sub (call $pipeline.stageRows.i32.load.120 (local.get $ctx)) (call $pipeline.stageRows.i32.load.116 (local.get $ctx)))
    (i32.sub (call $pipeline.stageRows.i32.load.112 (local.get $ctx)) (call $pipeline.stageRows.i32.load.116 (local.get $ctx)))
    (i32.sub (local.get $end) (call $pipeline.stageRows.i32.load.112 (local.get $ctx)))
    (select (i32.mul (call $pipeline.stageRows.i32.load.96 (local.get $ctx)) (i32.sub (local.get $next) (call $pipeline.stageRows.i32.load.116 (local.get $ctx))))
      (i32.const 0) (call $pipeline.stageRows.i32.load.104 (local.get $ctx)))
    (call $pipeline.stageRows.i32.store.116 (local.get $ctx) (local.get $next))
    (call $pipeline.stageRows.i32.store.112 (local.get $ctx) (local.get $end)))

  ;; Rotate a canvas in narrow strips, reading columns on quarter turns.
  ;; 0 turnW, 4 turnH, 8 turnAngle, 12 turnFlip, 16 turnSwap, 20 turnReverse, 24 turnCount, 28 turnPos, 32 turnCols, 36 turnLines, 40 turnDst, 44 turnSize
  (func $turnOpen (param $ctx i32) (param $w i32) (param $h i32) (param $angle i32) (param $flip i32) (result i32)
    (local $swap i32) (local $reverse i32)
    (call $pipeline.stageRows.i32.store.96 (local.get $ctx) (local.get $w))
    (call $pipeline.stageRows.i32.store.100 (local.get $ctx) (local.get $h))
    (call $pipeline.stageRows.i32.store.104 (local.get $ctx) (local.get $angle))
    (call $pipeline.stageRows.i32.store.108 (local.get $ctx) (local.get $flip))
    (call $orientationPlan (local.get $angle) (local.get $flip) (i32.const 0) (i32.const 1))
    (local.set $reverse) (local.set $swap)
    (call $pipeline.stageRows.i32.store.116 (local.get $ctx) (local.get $reverse)) (call $pipeline.stageRows.i32.store.112 (local.get $ctx) (local.get $swap))
    (call $pipeline.stageRows.i32.store.120 (local.get $ctx) (select (local.get $w) (local.get $h) (call $pipeline.stageRows.i32.load.112 (local.get $ctx))))
    (call $pipeline.stageRows.i32.store.124 (local.get $ctx) (i32.const 0))
    (i32.or (call $pipeline.stageRows.i32.load.112 (local.get $ctx)) (call $pipeline.stageRows.i32.load.116 (local.get $ctx))))

  (func (export "turnNext") (param $ctx i32) (result i32 i32 i32 i32)
    (local $n i32) (local $start i32)
    (local.set $n (call $minU (i32.const 64) (i32.sub (call $pipeline.stageRows.i32.load.120 (local.get $ctx)) (call $pipeline.stageRows.i32.load.124 (local.get $ctx)))))
    (local.set $start (call $pipeline.stageRows.i32.load.124 (local.get $ctx)))
    (call $pipeline.stageRows.i32.store.124 (local.get $ctx) (i32.add (call $pipeline.stageRows.i32.load.124 (local.get $ctx)) (local.get $n)))
    (if (call $pipeline.stageRows.i32.load.116 (local.get $ctx))
      (then (local.set $start (i32.sub (call $pipeline.stageRows.i32.load.120 (local.get $ctx)) (call $pipeline.stageRows.i32.load.124 (local.get $ctx))))))
    (call $pipeline.stageRows.i32.store.128 (local.get $ctx) (select (local.get $n) (call $pipeline.stageRows.i32.load.96 (local.get $ctx)) (call $pipeline.stageRows.i32.load.112 (local.get $ctx))))
    (call $pipeline.stageRows.i32.store.132 (local.get $ctx) (select (call $pipeline.stageRows.i32.load.100 (local.get $ctx)) (local.get $n) (call $pipeline.stageRows.i32.load.112 (local.get $ctx))))
    ;; The previous borrowed output has been consumed before turnNext.
    (call $mmBegin (global.get $input))
    (drop (call $mmCommit))
    (call $pipeline.stageRows.i32.store.140 (local.get $ctx) (call $mmBytes (call $mmBytes (call $pipeline.stageRows.i32.load.128 (local.get $ctx)) (call $pipeline.stageRows.i32.load.132 (local.get $ctx))) (i32.const 4)))
    (drop (call $mmAlloc (call $pipeline.stageRows.i32.load.140 (local.get $ctx))))
    (call $pipeline.stageRows.i32.store.136 (local.get $ctx) (call $mmAlloc (call $pipeline.stageRows.i32.load.140 (local.get $ctx))))
    (i32.shl (select (local.get $start) (i32.mul (local.get $start) (call $pipeline.stageRows.i32.load.96 (local.get $ctx))) (call $pipeline.stageRows.i32.load.112 (local.get $ctx))) (i32.const 2))
    (i32.shl (call $pipeline.stageRows.i32.load.128 (local.get $ctx)) (i32.const 2)) (call $pipeline.stageRows.i32.load.132 (local.get $ctx)) (call $pipeline.stageRows.i32.load.140 (local.get $ctx)))

  (func (export "turnApply") (param $ctx i32) (result i32)
    (call $orient (call $pipeline.stageRows.i32.load.136 (local.get $ctx)) (call $pipeline.stageRows.i32.load.128 (local.get $ctx))
      (call $pipeline.stageRows.i32.load.132 (local.get $ctx)) (call $pipeline.stageRows.i32.load.104 (local.get $ctx)) (call $pipeline.stageRows.i32.load.108 (local.get $ctx)))
    (call $pipeline.stageRows.i32.load.136 (local.get $ctx)))

  ;; Between strips, transforms can overwrite the active code table.
  ;; A first mask band can start without a preceding row transform.
  (data $maskOrder "\11\12\00\01\02\03\04\05\10\06\07\08\09\0a\0b\0c\0d\0e\0f")
  ;; Restore the codebook before losslessBand clears its hash table.
  ;; After encoding, the table is dead until the next band's parse.
  (func (export "maskOpen") (param $size i32) (param $flags i32) (result i32)
    ;; Allocate the strip before touching tables in lazy work memory.
    (call $prepare (local.get $size))
    (if (i32.and (local.get $flags) (i32.const 1))
      (then
        (memory.init $maskOrder (global.get $codeLengthOrder) (i32.const 0) (i32.const 19)))
      (else
        (memory.copy (global.get $bandCodes) (global.get $maskState) (i32.const 4384))
        (global.set $pending (i64.load offset=4384 (global.get $maskState)))
        (global.set $bits (i32.load offset=4392 (global.get $maskState)))))
    (global.get $input))
  (func (export "stripMask") (param $stride i32) (param $size i32) (param $flags i32) (result i32)
    (call $alphaToGreen (i32.add (global.get $input) (local.get $size)))
    (call $losslessBand (local.get $stride) (local.get $size)
      (i32.and (local.get $flags) (i32.const 1)) (i32.and (i32.shr_u (local.get $flags) (i32.const 1)) (i32.const 1)) (i32.const 0))
    (memory.copy (global.get $maskState) (global.get $bandCodes) (i32.const 4384))
    (i64.store offset=4384 (global.get $maskState) (global.get $pending))
    (i32.store offset=4392 (global.get $maskState) (global.get $bits)))

  (func $stripWebp (param $alpha i32) (param $packed i32) (param $mode i32) (result i32 i32 i32 i32)
    (local $size i32) (local $ptr i32) (local $n i32) (local $first i32) (local $last i32)
    (local $carry i32) (local $mask i32)
    (local.set $size (call $stripBytes (global.get $stripN)))
    (local.set $ptr (i32.add (global.get $input) (local.get $size)))
    (local.set $first (i32.eq (global.get $stripY) (global.get $stripN)))
    (local.set $last (i32.eq (global.get $stripY) (global.get $stripH)))
    (if (global.get $stripLossy)
      (then
        (if (local.get $alpha) (then
          (local.set $mask (i32.or (i32.const 4)
            (i32.or (local.get $first) (i32.shl (local.get $last) (i32.const 1)))))
          (if (i32.eqz (global.get $stripTransparent))
            (then (global.set $stripTransparent (call $hasAlpha (local.get $ptr)))))))
        (local.set $n (call $vpBand (global.get $stripW) (global.get $stripN)
          (call $vpQuality (global.get $stripQ)) (i32.sub (global.get $stripY) (global.get $stripN)) (local.get $last) (local.get $packed)))
        (local.set $ptr (global.get $vpBuffer))
        (local.set $carry (i32.load8_u (i32.sub (local.get $ptr) (i32.const 1)))))
      (else
        (if (i32.eq (local.get $mode) (i32.const 2)) (then
          (local.set $ptr (i32.add (local.get $ptr) (call $stripBytes (i32.const 1))))))
        (local.set $n (call $losslessBand (call $stripBytes (i32.const 1)) (local.get $size)
          (local.get $first) (local.get $last) (local.get $mode)))))
    (global.set $stripBytes (i32.add (global.get $stripBytes) (local.get $n)))
    (local.get $ptr) (local.get $n) (local.get $mask) (local.get $carry))

  (func (export "stripMaskSize") (param $n i32)
    (global.set $stripAlpha (i32.add (global.get $stripAlpha) (local.get $n))))

  ;; RIFF spans share the output queue. Negative events request retained
  ;; mask (-1) or colour (-2) partitions from the host.
  (global $riffPhase (mut i32) (i32.const 0))
  (global $riffHeader (mut i32) (i32.const 0))
  (global $riffPrefix (mut i32) (i32.const 0))
  (global $riffPad (mut i32) (i32.const 0))
  (global $riffAlphaPad (mut i32) (i32.const 0))
  (func $stripRiff (result i32) (local $size i32)
    (global.set $riffPhase (i32.const 0))
    (call $webBands (global.get $stripW) (global.get $stripH) (global.get $stripQ)
      (global.get $stripBytes) (select (global.get $stripAlpha) (i32.const 0) (global.get $stripTransparent))
      (global.get $stripLossy))
    (global.set $riffAlphaPad) (global.set $riffPad) (global.set $riffPrefix)
    (local.set $size) (global.set $riffHeader)
    (select (i32.const -1) (local.get $size) (i32.lt_s (global.get $riffHeader) (i32.const 0))))

  (func $riffNext (param $frame i32) (result i32) (local $skip i32)
    (if (i32.eqz (global.get $riffPhase)) (then
      (global.set $riffPhase (select (i32.const 1) (i32.const 3) (global.get $stripTransparent)))
      (if (local.get $frame) (then
        (local.set $skip (select (i32.const 30) (i32.const 12) (global.get $stripTransparent)))))
      (if (i32.gt_u (global.get $riffPrefix) (local.get $skip)) (then
        (return (call $wwSpan (i32.add (global.get $webHeader) (local.get $skip))
          (i32.sub (global.get $riffPrefix) (local.get $skip))))))))
    (if (i32.eq (global.get $riffPhase) (i32.const 1)) (then
      (global.set $riffPhase (i32.const 2)) (return (i32.const -1))))
    (if (i32.eq (global.get $riffPhase) (i32.const 2)) (then
      (global.set $riffPhase (i32.const 3))
      (if (global.get $riffAlphaPad) (then (return (call $riffZero))))))
    (if (i32.eq (global.get $riffPhase) (i32.const 3)) (then
      (global.set $riffPhase (i32.const 4))
      (if (global.get $stripLossy) (then
        (return (call $wwSpan (i32.add (global.get $vpHeader) (i32.const 12))
          (i32.add (global.get $riffHeader) (i32.const 18))))))))
    (if (i32.eq (global.get $riffPhase) (i32.const 4)) (then
      (global.set $riffPhase (i32.const 5)) (return (i32.const -2))))
    (if (i32.eq (global.get $riffPhase) (i32.const 5)) (then
      (global.set $riffPhase (i32.const 6))
      (if (global.get $riffPad) (then (return (call $riffZero))))))
    (i32.const 0))

  (func $riffZero (result i32)
    (i32.store8 (global.get $webHeader) (i32.const 0))
    (call $wwSpan (global.get $webHeader) (i32.const 1)))

  ;; Grid writers have their own region. While cells are being encoded
  ;; the input ring is idle. Use its first 4096 bytes for two size tables.
  (global $gridWidth (mut i32) (i32.const 0))
  (global $gridCols (mut i32) (i32.const 0))
  (global $gridAlpha (mut i32) (i32.const 0))
  (global $gridUsed (mut i32) (i32.const 0))
  (func $gridOpen (param $w i32) (param $h i32) (param $q f64) (param $alpha i32)
    (result i32 i32) (local $th i32)
    (if (i32.or (i32.gt_u (i32.sub (call $maxU (local.get $w) (local.get $h)) (i32.const 1)) (i32.const 16383))
      (i32.gt_u (i32.sub (i32.mul (local.get $w) (local.get $h)) (i32.const 1)) (i32.const 99999999)))
      (then (return (i32.const 0) (i32.const 0))))
    (call $agPlan (local.get $w) (local.get $h))
    (local.set $th) (global.set $gridWidth)
    ;; A single item carries its own dimensions, without grid padding.
    (if (i32.and (i32.ge_u (global.get $gridWidth) (local.get $w)) (i32.ge_u (local.get $th) (local.get $h)))
      (then (global.set $gridWidth (local.get $w)) (local.set $th (local.get $h))))
    (global.set $gridAlpha (local.get $alpha)) (global.set $gridUsed (i32.const 0))
    (call $stripOpen (local.get $w) (local.get $h) (local.get $th) (i32.const 4) (local.get $q))
    (call $prepare (call $rxBytes (global.get $gridWidth) (local.get $th)))
    (call $ioEnsure (i32.const 1))
    (call $stripBytes (i32.const 1)) (call $stripBytes (local.get $th)))

  (func $stripCell (result i32 i32 i32 i32)
    (global.set $gridCols (call $minU (global.get $gridWidth)
      (i32.sub (global.get $stripW) (global.get $stripX))))
    (i32.shl (global.get $stripX) (i32.const 2))
    (i32.shl (global.get $gridWidth) (i32.const 2))
    (i32.shl (global.get $gridCols) (i32.const 2))
    (global.get $stripN)
    (global.set $stripX (i32.add (global.get $stripX) (global.get $gridCols))))

  (func $stripAvif (result i32 i32 i32)
    (local $transparent i32) (local $start i32) (local $end i32) (local $n i32) (local $split i32)
    (if (i32.or (i32.eqz (global.get $gridCols)) (i32.ge_u (global.get $gridUsed) (i32.const 2048)))
      (then unreachable))
    (if (i32.and (i32.eq (global.get $gridCols) (global.get $stripW))
          (i32.eq (global.get $stripN) (global.get $stripH))) (then
      (local.set $n (call $avifEncode (global.get $stripW) (global.get $stripH) (i32.trunc_sat_f64_s (global.get $stripQ))))
      (if (i32.le_s (local.get $n) (i32.const 0)) (then unreachable))
      (local.set $end (i32.add (global.get $avifDest) (local.get $n)))
      (return (global.get $avifDest) (local.get $end) (local.get $end))))
    (call $agEncode (global.get $gridWidth) (global.get $stripRows) (global.get $gridCols) (global.get $stripN)
      (i32.trunc_sat_f64_s (global.get $stripQ)) (global.get $gridAlpha))
    (local.set $transparent) (local.set $end) (local.set $n) (local.set $start)
    (global.set $stripTransparent (i32.or (global.get $stripTransparent) (local.get $transparent)))
    (local.set $split (i32.add (local.get $start) (local.get $n)))
    ;; Both directories contain 512 four-byte lengths.
    (if (i32.eqz (memory.size $io)) (then unreachable))
    (call $pipeline.gridSizes.i32.store (global.get $gridUsed) (local.get $n))
    (call $pipeline.gridAlphaSizes.i32.store (global.get $gridUsed) (i32.sub (local.get $end) (local.get $split)))
    (global.set $gridUsed (i32.add (global.get $gridUsed) (i32.const 4)))
    (local.get $start) (local.get $split)
    (select (local.get $end) (local.get $split) (global.get $gridAlpha)))

  (func $stripGrid (result i32 i32 i32)
    (memory.copy 0 $io (global.get $gridTileLengths) (global.get $gridSizes) (global.get $gridUsed))
    (if (global.get $stripTransparent) (then
      (memory.copy 0 $io (i32.add (global.get $gridTileLengths) (global.get $gridUsed))
        (global.get $gridAlphaSizes) (global.get $gridUsed))))
    (global.get $gridHeader)
    (call $avifGrid (global.get $stripW) (global.get $stripH) (global.get $gridWidth) (global.get $stripRows)
      (global.get $stripTransparent) (f64.lt (global.get $stripQ) (f64.const 100)))
    (global.get $stripTransparent))

  ;; Return row stride and staging capacity for retained strips.
  (global $sinkMode (mut i32) (i32.const 0))
  (global $sinkPhase (mut i32) (i32.const 0))
  (global $sinkFrame (mut i32) (i32.const 0))
  (global $sinkAlpha (mut i32) (i32.const 0))
  (global $sinkHeader (mut i32) (i32.const 0))
  ;; The work region may already own a colour stage before the row sink.
  (global $sinkColored (mut i32) (i32.const 0))
  (func (export "sinkProfile") (param $mapped i32) (param $fields i32) (param $cmyk i32)
    (param $parts i32) (param $icc i32) (result i32)
    (call $colorNeeded (i32.or (global.get $sinkColored) (local.get $mapped))
      (local.get $fields) (local.get $cmyk) (i32.or (local.get $parts) (local.get $icc))))

  (func (export "sinkOpen") (param $w i32) (param $h i32) (param $kind i32) (param $q f64)
    (param $alpha i32) (param $colored i32) (param $frame i32) (result i32 i32)
    (global.set $sinkFrame (local.get $frame))
    (global.set $sinkColored (local.get $colored))
    (global.set $sinkMode (call $stripMode (local.get $kind)))
    (global.set $sinkPhase (i32.const 0))
    (global.set $sinkAlpha (local.get $alpha))
    (if (i32.eq (global.get $sinkMode) (i32.const 2)) (then
      (return (call $gridOpen (local.get $w) (local.get $h) (local.get $q) (local.get $alpha)))))
    (call $stripOpen (local.get $w) (local.get $h) (i32.const 64) (local.get $kind) (local.get $q))
    (call $stripBytes (i32.const 1))
    (select (call $stripBytes (call $minU (i32.const 64) (local.get $h))) (i32.const 0) (global.get $sinkMode)))

  (func (export "sinkFinish") (result i32)
    (if (i32.eq (global.get $sinkMode) (i32.const 1)) (then (return (call $stripRiff))))
    (if (i32.eqz (global.get $gridUsed)) (then
      (global.set $sinkPhase (i32.const 1))
      (global.set $sinkAlpha (i32.const 0))
      (return (i32.const 0))))
    (call $stripGrid)
    (global.set $sinkAlpha) (global.set $sinkHeader) (global.set $writePtr)
    (global.set $sinkPhase (i32.const 0))
    (select (i32.const 0) (i32.const -2) (global.get $sinkHeader)))

  (func (export "sinkNext") (param $frame i32) (result i32)
    (if (i32.eq (global.get $sinkMode) (i32.const 1)) (then (return (call $riffNext (local.get $frame)))))
    (global.set $sinkPhase (i32.add (global.get $sinkPhase) (i32.const 1)))
    (if (i32.eq (global.get $sinkPhase) (i32.const 1)) (then (return (global.get $sinkHeader))))
    (if (i32.eq (global.get $sinkPhase) (i32.const 2)) (then (return (i32.const -2))))
    (select (i32.const -1) (i32.const 0) (i32.and (global.get $sinkAlpha) (i32.eq (global.get $sinkPhase) (i32.const 3)))))

  ;; Bind a stage after the sink has claimed its permanent storage.
  ;; Record: operation, source stride, next input row, height,
  ;; horizontal and vertical offsets, output width and height.
  (func (export "rowOpen") (param $p i32) (param $op i32) (param $w i32) (param $h i32)
    (param $ow i32) (param $oh i32) (param $sw i32) (param $sh i32)
    (param $x i32) (param $y i32) (param $turn i32) (param $flip i32) (param $radius i32)
    (result i32 i32 i32 i32)
    (local $cap i32) (local $out i32)
    (local $blank i32) (local $buffered i32)
    (block $ready
      (if (i32.eq (local.get $op) (i32.const 1)) (then
        (br $ready)))
      (if (i32.eq (local.get $op) (i32.const 2)) (then
        (call $turnOpen (local.get $p) (local.get $w) (local.get $h) (local.get $turn) (local.get $flip))
        (local.set $buffered)
        (if (local.get $buffered)
          (then
            (if (i32.eq (call $rasterClass (local.get $w) (local.get $h)) (i32.const 2))
              (then (return (i32.const 0) (i32.const 0) (i32.const 0) (i32.const 0))))
            (local.set $cap (call $rxBytes (local.get $w) (local.get $h))))
          (else (local.set $op (i32.const 9))))
        (br $ready)))
      (if (i32.or (i32.eq (local.get $op) (i32.const 3)) (i32.eq (local.get $op) (i32.const 10))) (then
        (call $rsStart (local.get $p) (local.get $w) (local.get $h) (local.get $sw) (local.get $sh)
          (local.get $x) (local.get $y) (local.get $ow) (local.get $oh)
          (i32.eq (local.get $op) (i32.const 10)))
        (local.set $op (i32.const 3))
        (br $ready)))
      (if (i32.le_u (i32.sub (local.get $op) (i32.const 5)) (i32.const 1)) (then
        (local.set $blank (i32.shl (local.get $ow) (i32.const 2)))
        (br $ready)))
      ;; Amortize overlapping filter rows. Limit the extra 64 rows to one MiB per buffer.
      (call $haloOpen (local.get $p) (local.get $w) (local.get $h) (local.get $radius)
        (select (i32.const 128) (i32.const 64)
          (i32.and (i32.ne (local.get $radius) (i32.const 0)) (i32.le_u (local.get $w) (i32.const 4096)))))
      (local.set $out) (local.set $cap))
    (call $pipeline.stageRows.i32.store.64 (local.get $p) (local.get $op))
    (call $pipeline.stageRows.i32.store.68 (local.get $p) (i32.shl (local.get $w) (i32.const 2)))
    (call $pipeline.stageRows.i32.store.72 (local.get $p) (i32.const 0))
    (call $pipeline.stageRows.i32.store.76 (local.get $p) (local.get $h))
    (call $pipeline.stageRows.i32.store.80 (local.get $p) (local.get $x))
    (call $pipeline.stageRows.i32.store.84 (local.get $p) (local.get $y))
    (call $pipeline.stageRows.i32.store.88 (local.get $p) (local.get $ow))
    (call $pipeline.stageRows.i32.store.92 (local.get $p) (local.get $oh))
    (local.get $p) (local.get $cap) (local.get $out) (local.get $blank))

  ;; Return an action and three operands. The caller retains the stage handle.
  ;; 0 skip, 1 forward subrange, 2 buffer,
  ;; 3 transpose after buffering, 4 write into ring, 5 surround,
  ;; 6 flush halo, 7 upload one row for horizontal orientation.
  (func (export "rowPush") (param $p i32) (result i32 i32 i32 i32)
    (local $op i32) (local $row i32) (local $pos i32) (local $h i32) (local $direct i32)
    (local.set $op (call $pipeline.stageRows.i32.load.64 (local.get $p)))
    (local.set $row (call $pipeline.stageRows.i32.load.72 (local.get $p)))
    (local.set $h (call $pipeline.stageRows.i32.load.76 (local.get $p)))
    (if (i32.ge_u (local.get $row) (local.get $h)) (then unreachable))
    (call $pipeline.stageRows.i32.store.72 (local.get $p) (i32.add (local.get $row) (i32.const 1)))
    (if (i32.eq (local.get $op) (i32.const 1)) (then
      (local.set $pos (call $windowOffset (local.get $row) (call $pipeline.stageRows.i32.load.84 (local.get $p))
        (call $pipeline.stageRows.i32.load.92 (local.get $p)) (call $pipeline.stageRows.i32.load.80 (local.get $p))))
      (return (i32.ge_s (local.get $pos) (i32.const 0)) (local.get $pos)
        (call $addr (local.get $pos) (call $pipeline.stageRows.i32.load.88 (local.get $p))) (i32.const 0))))
    (if (i32.eq (local.get $op) (i32.const 2)) (then
      (return (i32.add (i32.const 2) (i32.eq (i32.add (local.get $row) (i32.const 1)) (local.get $h)))
        (i32.mul (local.get $row) (call $pipeline.stageRows.i32.load.68 (local.get $p))) (i32.const 0) (i32.const 0))))
    (if (i32.eq (local.get $op) (i32.const 3)) (then
      (call $rsInput (local.get $p)) (local.set $direct) (local.set $pos)
      (return (select (i32.const 4) (i32.const 0) (local.get $pos))
        (local.get $pos) (i32.const 0) (local.get $direct))))
    (if (i32.le_u (i32.sub (local.get $op) (i32.const 5)) (i32.const 1)) (then
      (return (i32.const 5) (i32.shl (call $pipeline.stageRows.i32.load.80 (local.get $p)) (i32.const 2))
        (call $marginRows (local.get $row) (local.get $h)
          (call $pipeline.stageRows.i32.load.84 (local.get $p)) (call $pipeline.stageRows.i32.load.92 (local.get $p))))))
    (if (i32.eq (local.get $op) (i32.const 9)) (then
      (local.set $pos (call $pipeline.stageRows.i32.load.68 (local.get $p)))
      (call $prepare (i32.shl (local.get $pos) (i32.const 1)))
      (return (i32.const 7) (global.get $input) (i32.const 0) (local.get $pos))))
    (local.set $pos (call $haloPush (local.get $p)))
    (if (i32.lt_s (local.get $pos) (i32.const 0)) (then
      (return (i32.const 6) (i32.xor (local.get $pos) (i32.const -1)) (i32.const 0) (local.get $op))))
    (i32.const 2) (local.get $pos) (i32.const 0) (i32.const 0))

  (func (export "rowSample") (param $ctx i32) (param $target i32) (result i32 i32)
    (local $dst i32)
    (if (i32.eqz (call $rsPull (local.get $ctx) (local.get $target)))
      (then (return (i32.const 0) (i32.const 0))))
    (local.set $dst (call $pipeline.stageRows.i32.load.132 (local.get $ctx)))
    (local.get $dst) (call $addr (local.get $dst) (call $pipeline.stageRows.i32.load.120 (local.get $ctx))))

  (func (export "rowTurn") (param $ctx i32) (param $bytes i32) (result i32)
    (local $dst i32)
    (local.set $dst (i32.add (global.get $input) (local.get $bytes)))
    (call $orient (local.get $dst) (call $pipeline.stageRows.i32.load.96 (local.get $ctx)) (i32.const 1)
      (call $pipeline.stageRows.i32.load.104 (local.get $ctx)) (call $pipeline.stageRows.i32.load.108 (local.get $ctx)))
    (local.get $dst))
