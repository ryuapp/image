  ;; The input lease outlives a single read, but not an inspection.
  ;; Metadata follows the maximum SOF + table checkpoint during parsing.
  (global $resumePart (mut i32) (i32.const 0))
  (global $resumeEnd (mut i32) (i32.const 0))
  (global $resumeExif (mut i32) (i32.const 0))
  (global $inspectBytes (mut i32) (i32.const 0))
  (global $inspectToken (mut i32) (i32.const 0))
  (global $inspectLimit (mut i32) (i32.const 0))
  (global $inspectType (mut i32) (i32.const 0))
  (func $inspectCharge (param $cost i32) (result i32)
    (global.set $inspectToken (call $inputCharge (global.get $inspectToken) (local.get $cost)))
    (global.get $inspectToken))
  (func (export "inspectOpen") (param $kind i32)
    (local $cost i32)
    (if (i32.eqz (call $readerClaim)) (then unreachable))
    (call $readerHost (local.get $kind) (i32.const 1) (i32.const 0) (i32.const 0)
      (i32.const 0) (i32.const 0) (i32.const 0))
    (local.set $cost) drop (global.set $inspectLimit) (global.set $inspectType) drop
    (global.set $inspectToken (i32.const 0))
    (if (local.get $cost) (then (drop (call $inspectCharge (local.get $cost)))))
    (global.set $resumeExif (i32.const 0))
    (global.set $inspectBytes (i32.const 0))
    (if (global.get $inspectType) (then (call $jrBegin (i32.const 0)))))
  ;; Positive results request a contiguous prefix. Stop before pixel decoding.
  (func $inspectStep (export "inspectStep") (param $pending i32) (result i32)
    (local $op i32) (local $value i32) (local $tag i32) (local $n i32)
    (if (global.get $inspectType)
      (then
        (block $sealed
          (loop $marker
            (call $jpegStep (local.get $pending))
            (local.set $n) (local.set $tag) (local.set $value) (local.set $op)
            (if (i32.eq (local.get $op) (i32.const 5))
              (then
                (if (i32.eqz (global.get $resumeExif)) (then (global.set $resumeExif (local.get $value))))
                (br $marker)))
            (if (i32.eq (local.get $op) (i32.const 6))
              (then
                (call $inspectProfile (i32.sub (local.get $value) (global.get $jpegMarkerBytes)) (local.get $tag) (local.get $n))
                (br $marker)))
            (if (i32.eq (local.get $op) (i32.const 8)) (then
              (if (i32.lt_s (call $inspectCharge (local.get $value)) (i32.const 0))
                (then (return (i32.const -3))))
              (br $marker)))
            (if (i32.eq (local.get $op) (i32.const 9)) (then (return (local.get $value))))
            (br_if $sealed (i32.eq (local.get $op) (i32.const 16)))
            (if (i32.eq (local.get $op) (i32.const -1)) (then (return (i32.const -5))))
            (if (i32.ne (local.get $op) (i32.const -3)) (then unreachable))
            ;; JPEG process codes -1..-4 map to inspection errors -5..-8.
            (return (select (i32.sub (local.get $tag) (i32.const 4)) (i32.const -1)
              (i32.lt_u (i32.add (local.get $tag) (i32.const 4)) (i32.const 4))))))
        (call $inspectSeal (local.get $value)))
      (else
        (if (local.tee $op (call $readerHeader)) (then (return (local.get $op))))))
    (local.set $op (call $inspectBounds))
    (if (i32.eq (local.get $op) (i32.const -2)) (then (return (i32.const -9))))
    (select (i32.const -4) (i32.const 0) (i32.eq (local.get $op) (i32.const -1))))
  ;; Reserve the entire input frame, including the checkpoint preceding
  ;; the staged records. Each record has a tag and size before its bytes.
  (func $inspectProfile (param $from i32) (param $tag i32) (param $n i32)
    (local $p i32) (local $used i32) (local $next i32)
    ;; An ICC part must fit in the marker buffer. Only a resumed
    ;; decoder reads from the compacted area after inspection.
    (if (i32.gt_u (local.get $from) (i32.const 65536)) (then unreachable))
    (if (i32.gt_u (local.get $n) (i32.sub (i32.const 65536) (local.get $from))) (then unreachable))
    (local.set $used (global.get $inspectBytes))
    (if (i32.gt_u (local.get $used) (global.get $memoryLimit)) (then unreachable))
    (local.set $next (i32.add (local.get $used) (i32.add (local.get $n) (i32.const 8))))
    (call $mmReserve (global.get $input) (i32.add (i32.const 98304) (local.get $next)))
    (local.set $p (i32.add (global.get $input) (i32.add (local.get $used) (i32.const 98304))))
    (i32.store (local.get $p) (local.get $tag))
    (i32.store offset=4 (local.get $p) (local.get $n))
    (memory.copy (i32.add (local.get $p) (i32.const 8)) (i32.add (global.get $jpegMarkerBytes) (local.get $from)) (local.get $n))
    (global.set $inspectBytes (local.get $next)))

  ;; Collapse the checkpoint gap and put the two trailer words after
  ;; the payload. Keep offsets relative to the same input frame.
  (func $inspectSeal (param $prefix i32)
    (local $p i32) (local $n i32) (local $from i32) (local $end i32)
    (local.set $n (global.get $inspectBytes))
    (call $requireSpan (global.get $input) (local.get $prefix) (i32.shl (memory.size) (i32.const 16)))
    (if (i32.gt_u (i32.or (local.get $prefix) (local.get $n)) (global.get $memoryLimit)) (then unreachable))
    ;; The old and new ranges coexist until the move. An empty source
    ;; starts at input so no space is needed for the staging gap.
    (local.set $from (select (i32.const 98304) (i32.const 0) (local.get $n)))
    (call $requireSpan (i32.add (global.get $input) (local.get $from)) (local.get $n)
      (i32.shl (memory.size) (i32.const 16)))
    (call $mmReserve (global.get $input)
      (i32.add (local.get $n) (call $maxU (local.get $from) (i32.add (local.get $prefix) (i32.const 8)))))
    (memory.copy (i32.add (global.get $input) (local.get $prefix))
      (i32.add (global.get $input) (local.get $from)) (local.get $n))
    (local.set $end (i32.add (local.get $prefix) (local.get $n)))
    (local.set $p (i32.add (global.get $input) (local.get $end)))
    (i32.store (local.get $p) (global.get $resumeExif))
    (i32.store offset=4 (local.get $p) (local.get $prefix))
    (global.set $inspectBytes (i32.add (local.get $end) (i32.const 8))))
  (func $inspectBounds (result i32)
    (local $class i32)
    (local.set $class (call $rasterClass (global.get $fileWidth) (global.get $fileHeight)))
    (if (i32.lt_s (local.get $class) (i32.const 0)) (then (return (local.get $class))))
    (select (i32.const -1) (i32.const 0)
      (i32.and (i32.eq (global.get $inspectLimit) (i32.const 2)) (i32.eq (local.get $class) (i32.const 2)))))
  (func (export "inspectResult") (result i32 i32 i32 i32)
    (call $readerFinish (global.get $reader) (i32.const 0) (global.get $resumeExif)
      (global.get $fileWidth) (global.get $fileHeight))
    (global.set $fileHeight) (global.set $fileWidth) drop
    (global.get $fileWidth) (global.get $fileHeight) (global.get $inspectToken) (global.get $inspectBytes))
