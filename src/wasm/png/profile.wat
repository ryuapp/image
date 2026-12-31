  ;; Expand iCCP after PNG row reconstruction, reusing the DEFLATE tables.
  ;; Stop before a profile can grow beyond the same 1 MiB limit as the API.
  (func $pngProfile (param $src i32) (param $n i32) (param $pixels i32) (param $bytes i32) (result i32)
    (local $out i32) (local $end i32) (local $p i32)
    (if (i32.lt_u (local.get $n) (i32.const 6)) (then (return (i32.const 0))))
    (local.set $end (i32.add (global.get $zSrc) (local.get $n)))
    (local.set $out (i32.add (local.get $src) (local.get $n)))
    (if (i32.lt_u (local.get $out) (local.get $end)) (then (local.set $out (local.get $end))))
    (call $mmReserve (local.get $out) (i32.const 1114112))
    ;; Relocate the completed canvas first if staging the compressed profile
    ;; would overwrite the beginning of it.
    (if (i32.lt_u (local.get $pixels) (local.get $end)) (then
      (call $mmReserve (local.get $out) (local.get $bytes))
      (memory.copy (local.get $out) (local.get $pixels) (local.get $bytes))
      (local.set $pixels (local.get $out))
      (local.set $out (i32.add (local.get $out) (local.get $bytes)))
      (call $mmReserve (local.get $out) (i32.const 1114112))))
    (memory.copy (global.get $zSrc) (local.get $src) (local.get $n))
    (global.set $zMode (i32.const 0))
    (local.set $p (call $zRun (local.get $out) (local.get $out) (i32.add (local.get $out) (i32.const 1114112))
      (i32.const 0) (i32.add (local.get $out) (i32.const 1048577)) (local.get $n)))
    (local.set $n (i32.sub (local.get $p) (local.get $out)))
    (if (i32.le_u (local.get $n) (i32.const 1048576)) (then
      (call $zCheck)
      (if (i32.ne (call $adler32 (local.get $out) (local.get $p))
        (call $read32be (i32.sub (local.get $end) (i32.const 4)))) (then (local.set $n (i32.const 0))))))
    (memory.copy (global.get $input) (local.get $pixels) (local.get $bytes))
    (call $iccProfile (local.get $out) (local.get $n) (local.get $bytes) (i32.const 0)))

  (func $profileStart (export "profileStart") (param $p i32) (param $n i32) (result i32)
    (local $i i32)
    (call $pngSpan (local.get $p) (call $minU (local.get $n) (i32.const 81)))
    (loop $name
      (if (i32.ge_u (i32.add (local.get $i) (i32.const 7)) (local.get $n)) (then (return (i32.const 0))))
      (if (i32.eqz (i32.load8_u (i32.add (local.get $p) (local.get $i)))) (then
        (if (i32.or (i32.eqz (local.get $i)) (i32.load8_u offset=1 (i32.add (local.get $p) (local.get $i))))
          (then (return (i32.const 0))))
        (return (i32.add (local.get $i) (i32.const 2)))))
      (br_if $name (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (i32.const 80))))
    (i32.const 0))

  ;; ICC APP2 fragments may arrive out of order. First compute destinations
  ;; from the headers alone, then let the host upload each payload once.
  (func $iccOffsets (export "iccOffsets") (param $count i32) (result i32)
    (local $left i32) (local $p i32) (local $q i32) (local $i i32) (local $total i32) (local $size i32)
    (if (i32.gt_u (i32.sub (local.get $count) (i32.const 1)) (i32.const 254))
      (then (return (i32.const 0))))
    (local.set $left (local.get $count))
    (local.set $p (global.get $iccPartHeaders))
    (memory.fill (global.get $iccPartOffsets) (i32.const 0) (i32.const 1024))
    (loop $parts
      (local.set $i (i32.load offset=0 (local.get $p)))
      (local.set $size (i32.load offset=8 (local.get $p)))
      (if (i32.or (i32.ge_u (i32.sub (local.get $i) (i32.const 1)) (local.get $count))
          (i32.ne (i32.load offset=4 (local.get $p)) (local.get $count))) (then (return (i32.const 0))))
      (local.set $q (i32.add (global.get $iccPartOffsets) (i32.shl (local.get $i) (i32.const 2))))
      (if (i32.or (i32.load (local.get $q)) (i32.gt_u (local.get $size) (i32.const 65535)))
        (then (return (i32.const 0))))
      (i32.store (local.get $q) (i32.add (local.get $size) (i32.const 1)))
      (local.set $p (i32.add (local.get $p) (i32.const 12)))
      (br_if $parts (local.tee $left (i32.sub (local.get $left) (i32.const 1)))))
    (local.set $q (global.get $iccPartPrefix))
    (loop $prefix
      (local.set $size (i32.sub (i32.load (local.get $q)) (i32.const 1)))
      (i32.store (local.get $q) (local.get $total))
      (local.set $total (i32.add (local.get $total) (local.get $size)))
      (local.set $q (i32.add (local.get $q) (i32.const 4)))
      (br_if $prefix (local.tee $count (i32.sub (local.get $count) (i32.const 1)))))
    (select (local.get $total) (i32.const 0) (i32.le_u (local.get $total) (i32.const 1048576))))

  ;; The profile grows immediately after the inflate window.
  (func $profileAppend (export "profileAppend") (param $used i32) (param $n i32) (result i32)
    (local $end i32)
    (if (i32.or (i32.gt_u (local.get $used) (i32.const 1048576)) (i32.gt_u (local.get $n) (i32.sub (global.get $profileBytes) (global.get $zOut))))
      (then (return (i32.const -1))))
    (local.set $end (i32.add (local.get $used) (local.get $n)))
    (if (i32.gt_u (local.get $end) (i32.const 1048576)) (then (return (i32.const -1))))
    (call $mmReserve (global.get $profileBytes) (local.get $end))
    (memory.copy (i32.add (global.get $profileBytes) (local.get $used)) (global.get $zOut) (local.get $n))
    (local.get $end))

  ;; Flat, segmented and compressed profiles share one host request. For
  ;; compressed profiles return the slot and bounded name prefix to upload.
  (func (export "profileRequest") (param $mapped i32) (param $parts i32)
    (param $fields i32) (param $flat i32) (result i32 i32)
    (if (local.get $mapped) (then (return (i32.const 0) (i32.const 0))))
    (if (local.get $parts) (then (return (i32.const -1) (i32.const 0))))
    (if (i32.gt_u (local.get $fields) (i32.const 7)) (then (return (i32.const 7) (i32.const 81))))
    (select (i32.const -2) (i32.const 0) (local.get $flat)) (i32.const 0))

  (func (export "profilePart") (param $i i32) (param $tag i32) (param $bytes i32)
    (local $p i32)
    (if (i32.ge_u (local.get $i) (i32.const 256)) (then unreachable))
    (local.set $p (i32.add (global.get $iccPartHeaders) (i32.mul (local.get $i) (i32.const 12))))
    (call $pngSpan (local.get $p) (i32.const 12))
    (i32.store offset=0 (local.get $p) (i32.and (local.get $tag) (i32.const 255)))
    (i32.store offset=4 (local.get $p) (i32.shr_u (local.get $tag) (i32.const 8)))
    (i32.store offset=8 (local.get $p) (local.get $bytes)))

  (func (export "profileOffset") (param $tag i32) (result i32)
    (i32.load (call $addr (global.get $iccPartOffsets) (i32.and (local.get $tag) (i32.const 255)))))
