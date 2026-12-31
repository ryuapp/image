  ;; Every region uses byte offsets. Check the remaining capacity before
  ;; adding, including requests whose sum would wrap an i32.
  (func $mmFits (param $base i32) (param $n i32) (param $limit i32) (result i32)
    (i32.and (i32.le_u (local.get $base) (local.get $limit))
      (i32.le_u (local.get $n) (i32.sub (local.get $limit) (local.get $base)))))

  (func $mmPages (param $end i32) (result i32)
    (i32.shr_u (i32.add (local.get $end) (i32.const 65535)) (i32.const 16)))

  (func $mmReserve (param $base i32) (param $n i32)
    (if (i32.eqz (call $mmFits (local.get $base) (local.get $n) (global.get $memoryLimit)))
      (then unreachable))
    (call $reserve (i32.add (local.get $base) (local.get $n))))

  (func $mmExtend (param $base i32) (param $n i32) (result i32)
    (call $mmReserve (local.get $base) (local.get $n))
    (i32.add (local.get $base) (local.get $n)))

  ;; The bitstream arena packs adjacent tables without SIMD padding.
  ;; Preserve its exact cursor while sharing growth with the aligned planner.
  (global $arena (mut i32) (i32.const 0))
  (func $alloc (param $bytes i32) (result i32)
    (global.get $arena)
    (global.set $arena (call $mmExtend (global.get $arena) (local.get $bytes))))

  (func $mmRestore (param $mark i32) (param $floor i32) (param $top i32) (result i32)
    (if (i32.or (i32.lt_u (local.get $mark) (local.get $floor))
        (i32.gt_u (local.get $mark) (local.get $top))) (then unreachable))
    (local.get $mark))

  (func $arenaRewind (param $mark i32)
    (global.set $arena (call $mmRestore (local.get $mark) (global.get $input) (global.get $arena))))

  ;; One plan per owning workspace. Below base are live codec tables or
  ;; input bytes. During planning the uninitialized payload doubles as
  ;; the placement log; commit makes those bytes available to the caller.
  (global $mmBase (mut i32) (i32.const 0))
  (global $mmLog (mut i32) (i32.const 0))
  (global $mmFloor (mut i32) (i32.const 0))
  (global $mmTop (mut i32) (i32.const 0))

  (func $mmAlign (param $n i32) (result i32)
    (if (i32.gt_u (local.get $n) (global.get $memoryLimit)) (then unreachable))
    (i32.and (i32.add (local.get $n) (i32.const 15)) (i32.const -16)))

  (func $mmBytes (param $count i32) (param $size i32) (result i32)
    (local $bytes i64)
    (local.set $bytes (i64.mul (i64.extend_i32_u (local.get $count)) (i64.extend_i32_u (local.get $size))))
    (if (i64.gt_u (local.get $bytes) (i64.extend_i32_u (global.get $memoryLimit))) (then unreachable))
    (i32.wrap_i64 (local.get $bytes)))

  (func $mmBegin (param $base i32)
    (if (i32.lt_u (local.get $base) (global.get $input)) (then unreachable))
    (global.set $mmBase (call $mmAlign (local.get $base)))
    (global.set $mmLog (global.get $mmBase))
    (global.set $mmFloor (global.get $mmBase))
    (global.set $mmTop (i32.const 0)))

  ;; When all buffers are live at once, append their aligned extents and
  ;; grow the memory once at commit. A linear plan has no placement log.
  (func $mmAppend (param $bytes i32) (result i32)
    (local $p i32)
    (if (i32.or (i32.eqz (global.get $mmLog))
          (i32.ne (global.get $mmLog) (global.get $mmBase))) (then unreachable))
    (if (i32.eqz (local.get $bytes)) (then unreachable))
    (local.set $p (global.get $mmFloor))
    (local.set $bytes (call $mmAlign (local.get $bytes)))
    (if (i32.gt_u (local.get $p) (i32.sub (global.get $memoryLimit) (local.get $bytes))) (then unreachable))
    (global.set $mmFloor (i32.add (local.get $p) (local.get $bytes)))
    (local.get $p))

  ;; Online first fit. Stage lifetimes are inclusive, byte ranges half-open.
  ;; Records contain start, end, first use and last use. Each collision
  ;; advances past a conflicting allocation, never past a possible fit.
  (func $mmPlan (param $bytes i32) (param $first i32) (param $last i32) (result i32)
    (local $p i32) (local $end i32) (local $it i32)
    (local $latest i32) (local $next i32)
    (if (i32.or (i32.eqz (global.get $mmLog)) (i32.or (i32.eqz (local.get $bytes))
        (i32.gt_u (local.get $first) (local.get $last)))) (then unreachable))
    ;; A nonempty linear plan has no lifetime records to search.
    (if (i32.and (i32.eq (global.get $mmLog) (global.get $mmBase))
          (i32.ne (global.get $mmFloor) (global.get $mmBase))) (then unreachable))
    (local.set $bytes (call $mmAlign (local.get $bytes)))
    ;; The limit is page aligned, so rounding a checked size to 16 bytes
    ;; stays within it. Check the candidate before adding the aligned size.
    (local.set $latest (i32.sub (global.get $memoryLimit) (local.get $bytes)))
    (if (i32.gt_u (global.get $mmLog) (i32.shl (memory.size) (i32.const 16))) (then unreachable))
    (local.set $p (global.get $mmBase))
    (loop $place
      (if (i32.gt_u (local.get $p) (local.get $latest)) (then unreachable))
      (local.set $end (i32.add (local.get $p) (local.get $bytes)))
      (local.set $it (global.get $mmBase))
      (block $found (loop $check
        (br_if $found (i32.eq (local.get $it) (global.get $mmLog)))
        (if (i32.gt_u (local.get $it) (global.get $mmLog)) (then unreachable))
        (if (i32.lt_u (i32.sub (global.get $mmLog) (local.get $it)) (i32.const 16)) (then unreachable))
        (if (i32.and
          (i32.and (i32.lt_u (local.get $p) (local.tee $next (i32.load offset=4 (local.get $it))))
                   (i32.lt_u (i32.load (local.get $it)) (local.get $end)))
          (i32.and (i32.le_u (local.get $first) (i32.load offset=12 (local.get $it)))
                   (i32.le_u (i32.load offset=8 (local.get $it)) (local.get $last))))
          (then (local.set $p (local.get $next)) (br $place)))
        (local.set $it (i32.add (local.get $it) (i32.const 16)))
        (br $check))))
    (call $mmReserve (local.get $it) (i32.const 16))
    (i32.store (local.get $it) (local.get $p))
    (i32.store offset=4 (local.get $it) (local.get $end))
    (i32.store offset=8 (local.get $it) (local.get $first))
    (i32.store offset=12 (local.get $it) (local.get $last))
    (global.set $mmLog (i32.add (local.get $it) (i32.const 16)))
    (global.set $mmFloor (call $maxU (global.get $mmFloor) (local.get $end)))
    (local.get $p))

  (func $mmCommit (result i32)
    (if (i32.eqz (global.get $mmLog)) (then unreachable))
    (call $reserve (global.get $mmFloor))
    (global.set $mmLog (i32.const 0))
    (global.set $mmTop (global.get $mmFloor))
    (global.get $mmFloor))

  ;; Marks are private to the current plan. Only rewind after the last
  ;; borrower has released its view, including pending async writes.
  (func $mmMark (result i32)
    (if (i32.eqz (global.get $mmTop)) (then unreachable))
    (global.get $mmTop))

  (func $mmAlloc (param $bytes i32) (result i32)
    (local $p i32)
    (local.set $p (call $mmMark))
    (global.set $mmTop (call $mmExtend (local.get $p) (call $mmAlign (local.get $bytes))))
    (local.get $p))

  (func $mmRewind (param $mark i32)
    (if (i32.and (local.get $mark) (i32.const 15)) (then unreachable))
    (global.set $mmTop (call $mmRestore (local.get $mark) (global.get $mmFloor) (call $mmMark))))

  ;; A ring payload lives in the committed part of this arena. Its
  ;; descriptor belongs to a separate memory and cannot alias the data.
  (func $mmRingEnd (param $data i32) (param $stride i32) (param $cap i32) (result i32)
    (local $end i32)
    (local.set $end (i32.add (local.get $data) (call $mmBytes (local.get $stride) (local.get $cap))))
    (if (i32.or (i32.lt_u (local.get $data) (global.get $mmBase))
        (i32.gt_u (local.get $data) (call $mmMark))) (then unreachable))
    (if (i32.or (i32.le_u (local.get $end) (local.get $data))
        (i32.gt_u (local.get $end) (global.get $mmFloor))) (then unreachable))
    (local.get $end))
