(memory $__shadow (export "__shadow") 0 121)
(global $__reserved (mut i32) (i32.const 65536))
(global $__arenaPeak (mut i32) (i32.const 0))
(func $__claim (param $end i32)
 (if (i32.gt_u (local.get $end) (global.get $__reserved))
   (then (global.set $__reserved (local.get $end)))))
(func $__check (param $addr i64) (param $n i32) (param $site i32) (param $write i32)
 (param $start i32) (param $len i32) (param $peak i32)
 (local $end i64) (local $p i32) (local $left i32) (local $k i32)
 (local.set $end (i64.add (local.get $addr) (i64.extend_i32_u (local.get $n))))
 (if (i32.or (i64.gt_u (local.get $end) (i64.extend_i32_u (global.get $__reserved)))
             (i64.gt_u (local.get $end) (i64.shl (i64.extend_i32_u (memory.size)) (i64.const 16))))
   (then (call $__fault (local.get $site) (local.get $write) (local.get $addr) (local.get $n)
     (i32.const 0) (global.get $__reserved) (i32.const 0)) unreachable))
 (if (i32.eqz (local.get $n)) (then return))
 (local.set $p (i32.wrap_i64 (local.get $addr)))
 ;; VP8L releases temporary trees and maps by restoring an arena mark.
 ;; A new allocation makes only the reclaimed prefix accessible again.
 (if (i32.lt_u (local.get $p) (local.get $peak)) (then
   (if (i32.and (i32.gt_u (local.get $peak) (global.get $arena))
                (i64.gt_u (local.get $end) (i64.extend_i32_u (global.get $arena))))
     (then (call $__fault (local.get $site) (local.get $write) (local.get $addr) (local.get $n)
       (global.get $arena) (i32.sub (local.get $peak) (global.get $arena)) (i32.const 3)) unreachable))))
 ;; Some kernels use scratch tables below $input as well as a pixel buffer.
 (if (i32.and (i32.ne (local.get $len) (i32.const -1))
      (i32.or (i64.gt_u (local.get $end) (i64.const 32768)) (i32.lt_u (local.get $start) (i32.const 32768))))
   (then
    (if (i32.or (i32.lt_u (local.get $p) (local.get $start))
          (i64.gt_u (local.get $end) (i64.add (i64.extend_i32_u (local.get $start)) (i64.extend_i32_u (local.get $len)))))
      (then (call $__fault (local.get $site) (local.get $write) (local.get $addr) (local.get $n)
        (local.get $start) (local.get $len) (i32.const 1)) unreachable))))
 (if (memory.size $__shadow) (then
   (local.set $left (local.get $n))
   (loop $scan
     (local.set $k (select (i32.const 16) (local.get $left) (i32.gt_u (local.get $left) (i32.const 16))))
     (if (i32.and
           (i32.shr_u (i32.load $__shadow (i32.shr_u (local.get $p) (i32.const 3))) (i32.and (local.get $p) (i32.const 7)))
           (i32.sub (i32.shl (i32.const 1) (local.get $k)) (i32.const 1)))
       (then (call $__fault (local.get $site) (local.get $write) (local.get $addr) (local.get $n)
         (local.get $p) (local.get $k) (i32.const 2)) unreachable))
     (local.set $p (i32.add (local.get $p) (local.get $k)))
     (br_if $scan (local.tee $left (i32.sub (local.get $left) (local.get $k))))))))
