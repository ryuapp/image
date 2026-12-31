  ;; GIF LZW. Decoder entries follow the input window. Encoding uses
  ;; a separate layout with 8192 packed (prefix,byte,code) hash slots.
  ;; Only references created since the last clear are valid.
  (global $gifSize (mut i32) (i32.const 0))
  (global $gifWidth (mut i32) (i32.const 0))
  (global $gifNext (mut i32) (i32.const 0))
  (global $gifClear (mut i32) (i32.const 0))
  (global $gifPrev (mut i32) (i32.const 0))
  (global $gifCursor (mut i32) (i32.const 0))
  (global $gifEnd (mut i32) (i32.const 0))
  (global $gifBuf (mut i32) (i32.const 0))
  (global $gifBits (mut i32) (i32.const 0))

  (func $gifReset
    (global.set $gifWidth (i32.add (global.get $gifSize) (i32.const 1)))
    (global.set $gifNext (i32.add (global.get $gifClear) (i32.const 2)))
    (global.set $gifPrev (i32.const -1)))

  (func $gifInit (export "gifInit") (param $size i32)
    (global.set $gifSize (local.get $size))
    (global.set $gifClear (i32.shl (i32.const 1) (local.get $size)))
    (global.set $gifBuf (i32.const 0))
    (global.set $gifBits (i32.const 0))
    (global.set $gifCursor (global.get $gifRaster))
    (call $gifReset))

  (func $gifEntry (param $code i32) (result i32)
    (i32.add (global.get $gifEntries) (i32.shl (local.get $code) (i32.const 3))))

  ;; 0 needs another block, 1 saw EOI, -1 invalid.
  (func $gifRead (export "gifRead") (param $p i32) (param $end i32) (param $limit i32) (result i32)
    (local $c i32) (local $at i32) (local $from i32) (local $n i32) (local $entry i32)
    (if (i32.gt_u (local.get $end) (i32.shl (memory.size) (i32.const 16))) (then (return (i32.const -1))))
    (if (i32.gt_u (local.get $limit) (i32.shl (memory.size) (i32.const 16))) (then (return (i32.const -1))))
    (loop $code
      (loop $refill
        (if (i32.lt_u (global.get $gifBits) (global.get $gifWidth)) (then
          (if (i32.ge_u (local.get $p) (local.get $end)) (then (return (i32.const 0))))
          (global.set $gifBuf (i32.or (global.get $gifBuf)
            (i32.shl (i32.load8_u (local.get $p)) (global.get $gifBits))))
          (global.set $gifBits (i32.add (global.get $gifBits) (i32.const 8)))
          (local.set $p (i32.add (local.get $p) (i32.const 1)))
          (br $refill))))
      (local.set $c (i32.and (global.get $gifBuf)
        (i32.sub (i32.shl (i32.const 1) (global.get $gifWidth)) (i32.const 1))))
      (global.set $gifBuf (i32.shr_u (global.get $gifBuf) (global.get $gifWidth)))
      (global.set $gifBits (i32.sub (global.get $gifBits) (global.get $gifWidth)))
      (if (i32.eq (local.get $c) (global.get $gifClear)) (then (call $gifReset) (br $code)))
      (if (i32.eq (local.get $c) (i32.add (global.get $gifClear) (i32.const 1)))
        (then (return (select (i32.const 1) (i32.const -1) (i32.eq (global.get $gifCursor) (local.get $limit))))))
      (local.set $at (global.get $gifCursor))
      (if (i32.ge_u (local.get $at) (local.get $limit)) (then (return (i32.const -1))))
      (if (i32.lt_u (local.get $c) (global.get $gifClear))
        (then
          (i32.store8 (local.get $at) (local.get $c))
          (global.set $gifCursor (i32.add (local.get $at) (i32.const 1))))
        (else
          (if (i32.or (i32.gt_u (local.get $c) (global.get $gifNext))
                      (i32.eq (global.get $gifPrev) (i32.const -1))) (then (return (i32.const -1))))
          (if (i32.eq (local.get $c) (global.get $gifNext))
            (then
              (local.set $from (global.get $gifPrev))
              (local.set $n (i32.sub (local.get $at) (local.get $from))))
            (else
              (local.set $entry (call $gifEntry (local.get $c)))
              (local.set $from (i32.load (local.get $entry)))
              (local.set $n (i32.load offset=4 (local.get $entry)))))
          ;; A dictionary string must already be present in the decoded
          ;; prefix. The extra byte for the next code is appended below.
          (if (i32.lt_u (local.get $from) (global.get $gifRaster)) (then (return (i32.const -1))))
          (if (i32.ge_u (local.get $from) (local.get $at)) (then (return (i32.const -1))))
          (if (i32.gt_u (local.get $n) (i32.sub (local.get $at) (local.get $from))) (then (return (i32.const -1))))
          (if (i32.gt_u (local.get $n) (i32.sub (local.get $limit) (local.get $at)))
            (then (return (i32.const -1))))
          (memory.copy (local.get $at) (local.get $from) (local.get $n))
          (global.set $gifCursor (i32.add (local.get $at) (local.get $n)))
          (if (i32.eq (local.get $c) (global.get $gifNext)) (then
            (if (i32.ge_u (global.get $gifCursor) (local.get $limit)) (then (return (i32.const -1))))
            (i32.store8 (global.get $gifCursor) (i32.load8_u (local.get $from)))
            (global.set $gifCursor (i32.add (global.get $gifCursor) (i32.const 1)))))))
      (if (i32.and (i32.ne (global.get $gifPrev) (i32.const -1))
                   (i32.lt_u (global.get $gifNext) (i32.const 4096))) (then
        (local.set $entry (call $gifEntry (global.get $gifNext)))
        (i32.store (local.get $entry) (global.get $gifPrev))
        (i32.store offset=4 (local.get $entry)
          (i32.sub (i32.add (local.get $at) (i32.const 1)) (global.get $gifPrev)))
        (global.set $gifNext (i32.add (global.get $gifNext) (i32.const 1)))
        (if (i32.and (i32.lt_u (global.get $gifWidth) (i32.const 12))
                     (i32.eq (global.get $gifNext) (i32.shl (i32.const 1) (global.get $gifWidth))))
          (then (global.set $gifWidth (i32.add (global.get $gifWidth) (i32.const 1)))))))
      (global.set $gifPrev (local.get $at))
      (br $code))
    unreachable)

  (func $gifEmit (param $c i32)
    (global.set $gifBuf (i32.or (global.get $gifBuf) (i32.shl (local.get $c) (global.get $gifBits))))
    (global.set $gifBits (i32.add (global.get $gifBits) (global.get $gifWidth)))
    ;; The compressed window ends where sub-block staging starts.
    (if (i32.gt_u (global.get $gifEnd) (i32.const 163836)) (then unreachable))
    (call $gifWriteWord (global.get $gifEnd) (global.get $gifBuf))
    (global.set $gifEnd (i32.add (global.get $gifEnd) (i32.shr_u (global.get $gifBits) (i32.const 3))))
    (global.set $gifBuf (i32.shr_u (global.get $gifBuf) (i32.and (global.get $gifBits) (i32.const 24))))
    (global.set $gifBits (i32.and (global.get $gifBits) (i32.const 7)))
    ;; Encoder dictionary leads the decoder by one entry.
    (if (i32.and (i32.lt_u (global.get $gifWidth) (i32.const 12))
                 (i32.eq (global.get $gifNext) (i32.shl (i32.const 1) (global.get $gifWidth))))
      (then (global.set $gifWidth (i32.add (global.get $gifWidth) (i32.const 1))))))

  (func $gifRestart
    (call $gifEmit (global.get $gifClear))
    (call $gifReset)
    (memory.fill (global.get $gifDictionary) (i32.const 0) (i32.const 32768)))

  ;; Input at 65536, up to 32768 indices per call. Output starts at 98304.
  ;; The index window is free before the first LZW chunk of each frame.
  (func $gifHeader (export "gifHeader") (param $w i32) (param $h i32) (param $bits i32)
    (param $palette i32) (param $first i32) (param $loop i32) (param $flags i32) (param $delay i32)
    (result i32)
    (local $p i32) (local $bytes i32)
    (local.set $p (global.get $gifHeaderBytes))
    (local.set $bytes (i32.shl (i32.const 3) (local.get $bits)))
    (if (local.get $first) (then
      ;; GIF89a and global palette
      (i64.store (local.get $p) (i64.const 0x613938464947))
      (i32.store16 offset=6 (local.get $p) (local.get $w))
      (i32.store16 offset=8 (local.get $p) (local.get $h))
      (i32.store offset=10 (local.get $p) (i32.add (i32.const 239) (local.get $bits)))
      (local.set $p (i32.add (local.get $p) (i32.const 13)))
      (memory.copy (local.get $p) (local.get $palette) (local.get $bytes))
      (local.set $p (i32.add (local.get $p) (local.get $bytes)))
      (if (i32.ne (local.get $loop) (i32.const 1)) (then
        ;; NETSCAPE2.0 loop extension
        (i64.store (local.get $p) (i64.const 0x435354454e0bff21))
        (i64.store offset=8 (local.get $p) (i64.const 0x0103302e32455041))
        (i32.store offset=16 (local.get $p) (select (i32.sub (local.get $loop) (i32.const 1))
          (i32.const 0) (local.get $loop)))
        (local.set $p (i32.add (local.get $p) (i32.const 19)))))))
    (if (local.get $flags) (then
      (i32.store (local.get $p) (i32.or (i32.const 0x04f921) (i32.shl (local.get $flags) (i32.const 24))))
      (i32.store offset=4 (local.get $p) (i32.and (local.get $delay) (i32.const 65535)))
      (local.set $p (i32.add (local.get $p) (i32.const 8)))))
    (i64.store (local.get $p) (i64.const 44))
    (i32.store16 offset=5 (local.get $p) (local.get $w))
    (i32.store16 offset=7 (local.get $p) (local.get $h))
    (i32.store8 offset=9 (local.get $p) (select (i32.const 0) (i32.add (i32.const 127) (local.get $bits)) (local.get $first)))
    (local.set $p (i32.add (local.get $p) (i32.const 10)))
    (if (i32.eqz (local.get $first)) (then
      (memory.copy (local.get $p) (local.get $palette) (local.get $bytes))
      (local.set $p (i32.add (local.get $p) (local.get $bytes)))))
    (i32.store8 (local.get $p) (select (i32.const 2) (local.get $bits) (i32.lt_u (local.get $bits) (i32.const 2))))
    (i32.sub (local.get $p) (i32.sub (global.get $gifHeaderBytes) (i32.const 1))))

  (func $gifWrite (param $n i32) (param $last i32) (result i32)
    (local $i i32) (local $v i32) (local $key i32) (local $slot i32) (local $entry i32)
    (global.set $gifEnd (global.get $gifCompressedBytes))
    (if (i32.eq (global.get $gifPrev) (i32.const -1)) (then
      (call $gifRestart)
      (global.set $gifPrev (i32.load8_u (global.get $gifIndices)))
      (local.set $i (i32.const 1))))
    (block $done (loop $next
      (br_if $done (i32.ge_u (local.get $i) (local.get $n)))
      (local.set $v (call $gif.gifIndices.i32.load8_u (local.get $i)))
      (local.set $i (i32.add (local.get $i) (i32.const 1)))
      (local.set $key (i32.or (i32.shl (global.get $gifPrev) (i32.const 8)) (local.get $v)))
      (local.set $slot (i32.shl (i32.shr_u (i32.mul (local.get $key) (i32.const 0x9e3779b1)) (i32.const 19)) (i32.const 2)))
      (block $miss (loop $probe
        (local.set $entry (call $gif.gifHash.i32.load (local.get $slot)))
        (br_if $miss (i32.eqz (local.get $entry)))
        (if (i32.eq (i32.shr_u (local.get $entry) (i32.const 12)) (local.get $key)) (then
          (global.set $gifPrev (i32.and (local.get $entry) (i32.const 4095)))
          (br $next)))
        (local.set $slot (i32.and (i32.add (local.get $slot) (i32.const 4)) (i32.const 32767)))
        (br $probe)))
      (call $gifEmit (global.get $gifPrev))
      (if (i32.lt_u (global.get $gifNext) (i32.const 4096))
        (then
          (call $gif.gifHash.i32.store (local.get $slot)
            (i32.or (i32.shl (local.get $key) (i32.const 12)) (global.get $gifNext)))
          (global.set $gifNext (i32.add (global.get $gifNext) (i32.const 1))))
        (else (call $gifRestart)))
      (global.set $gifPrev (local.get $v))
      (br $next)))
    (if (local.get $last) (then
      (call $gifEmit (global.get $gifPrev))
      (call $gifEmit (i32.add (global.get $gifClear) (i32.const 1)))
      (if (global.get $gifBits) (then (global.set $gifEnd (i32.add (global.get $gifEnd) (i32.const 1)))))))
    (global.get $gifEnd))
