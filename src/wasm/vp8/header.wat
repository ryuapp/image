  (global $vpQuiet (mut i32) (i32.const 0))
  (func $frameHeader (param $delta i32) (param $q i32) (param $mbs i32) (param $smoothCount i32)
    (local $prob i32)
    (local $i i32)
    (local $mode i32)
    (local $root i32) (local $modes i32)
    (local.set $modes (global.get $vpModes))
    (if (i32.eqz (local.get $mbs)) (then unreachable))
    (call $webpSpan (local.get $modes) (local.get $mbs))
    ;; 0 smooth, 1 low activity, 2 textured. Segment 1 retains finer
    ;; gradients and gets a stronger loop filter at coarse quantization.
    (call $literal (i32.const 29) (i32.const 7)) ;; 00 111 0, Q0 present
    (call $literal (local.get $delta) (i32.const 7))
    (call $literal (i32.const 3) (i32.const 2))
    (call $literal (i32.add (local.get $delta) (call $vpQuietLift (local.get $q))) (i32.const 7))
    (call $literal (i32.const 17) (i32.const 5)) ;; negative Q1, no Q2/Q3/LF0, LF1 present
    (call $literal (i32.shr_u (local.get $q) (i32.const 3)) (i32.const 6))
    (call $literal (i32.const 1) (i32.const 4)) ;; positive LF1, no LF2/LF3, root present
    (local.set $root (i32.add (i32.const 1) (i32.div_u
      (i32.mul (local.get $smoothCount) (i32.const 254)) (local.get $mbs))))
    (call $literal (local.get $root) (i32.const 8))
    (local.set $prob (i32.sub (i32.const 255) (i32.div_u
      (i32.mul (global.get $vpQuiet) (i32.const 254)) (call $maxU (i32.const 1) (local.get $smoothCount)))))
    (call $literal (i32.or (local.get $prob) (i32.const 256)) (i32.const 9))
    (call $literal (i32.const 0) (i32.const 2)) ;; last tree node and filter type
    ;; Limit smoothing across real edges while still filtering block seams.
    ;; Ramp up from zero at fine steps, then add one level per eight indices.
    (call $literal (call $minU
      (i32.shr_u (i32.mul (local.get $q) (i32.const 3)) (i32.const 3))
      (i32.add (i32.shr_u (local.get $q) (i32.const 3)) (i32.const 2))) (i32.const 6))
    (call $literal (i32.const 32) (i32.const 6)) ;; sharpness 4, no deltas, one token partition
    (call $literal (local.get $q) (i32.const 7))
    ;; All five deltas protect the low-frequency luma terms and chroma.
    ;; Only the first-order luma AC uses the unmodified segment index.
    (local.set $mode (call $vpLowBandLift (local.get $q)))
    (if (local.get $mode)
      (then
        (local.set $mode (i32.or (i32.const 33) (i32.shl (local.get $mode) (i32.const 1))))
        (loop $deltas
          (call $literal (local.get $mode) (i32.const 6))
          (br_if $deltas (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (i32.const 5))))
        (local.set $i (i32.const 0))
        (call $literal (i32.const 0) (i32.const 1)))
      (else (call $literal (i32.const 0) (i32.const 6))))
    ;; The live table already contains the probabilities used by the
    ;; token writer. Reuse the retired count area for the defaults.
    (memory.init $defaults (global.get $vpDefaultCopy) (i32.const 0) (i32.const 1056))
    (loop $updates
      (local.set $mode (i32.ne (call $webp.vpDefaultProb.i32.load8_u (local.get $i)) (call $webp.vpDefaultCopy.i32.load8_u (local.get $i))))
      (call $bool (call $webp.vpUpdateProb.i32.load8_u (local.get $i)) (local.get $mode))
      (if (local.get $mode) (then (call $literal (call $webp.vpDefaultProb.i32.load8_u (local.get $i)) (i32.const 8))))
      (br_if $updates (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (i32.const 1056))))
    (call $bool (i32.const 128) (i32.const 0)) ;; no skip flags
    (local.set $i (i32.const 0))
    (loop $modes
      (local.set $mode (i32.load8_u (i32.add (local.get $modes) (local.get $i))))
      (call $bool (local.get $root) (i32.eqz (i32.and (local.get $mode) (i32.const 1))))
      (call $bool (select (local.get $prob) (i32.const 255) (i32.and (local.get $mode) (i32.const 1)))
        (i32.and (local.get $mode) (i32.const 64)))
      ;; Each 4x4 mode uses at most nine decisions of up to seven bits.
      (if (i32.eqz (i32.and (local.get $i) (i32.const 31))) (then
        (call $mmReserve (global.get $dst) (i32.const 8192))))
      (if (i32.and (local.get $mode) (i32.const 32))
        (then
          (call $bool (i32.const 145) (i32.const 0))
          (call $emitSmall (local.get $i)))
        (else
          (call $bool (i32.const 145) (i32.const 1))
          (call $bool (i32.const 156) (i32.and (local.get $mode) (i32.const 4)))
          (call $bool (select (i32.const 128) (i32.const 163) (i32.and (local.get $mode) (i32.const 4)))
            (i32.and (local.get $mode) (i32.const 2)))))
      (local.set $i (i32.add (local.get $i) (i32.const 1)))
      (local.set $mode (i32.and (i32.shr_u (local.get $mode) (i32.const 3)) (i32.const 3)))
      (call $bool (i32.const 142) (local.get $mode))
      (if (local.get $mode) (then
        (call $bool (i32.const 114) (i32.ge_u (local.get $mode) (i32.const 2)))
        (if (i32.ge_u (local.get $mode) (i32.const 2)) (then (call $bool (i32.const 183) (i32.and (local.get $mode) (i32.const 1)))))))
      (br_if $modes (local.tee $mbs (i32.sub (local.get $mbs) (i32.const 1)))))
    (call $endPartition))

  ;; Fold four RGBA vectors before testing the alpha lanes.
  (func $hasAlpha (export "hasAlpha") (param $out i32) (result i32)
    (local $p i32) (local $v v128) (local $n i32) (local $i i32) (local $src i32)
    (local.set $p (global.get $input))
    (local.set $n (i32.sub (local.get $out) (local.get $p)))
    (if (i32.and (local.get $n) (i32.const 3)) (then unreachable))
    (call $webpSpan (local.get $p) (local.get $n))
    (block $tail (loop $scan
      (br_if $tail (i32.ge_u (local.get $i) (i32.and (local.get $n) (i32.const -64))))
      (local.set $src (i32.add (local.get $p) (local.get $i)))
      (local.set $v (v128.and
        (v128.and (v128.load (local.get $src)) (v128.load offset=16 (local.get $src)))
        (v128.and (v128.load offset=32 (local.get $src)) (v128.load offset=48 (local.get $src)))))
      (if (v128.any_true (v128.andnot (i32x4.splat (i32.const 0xff000000)) (local.get $v)))
        (then (return (i32.const 1))))
      (local.set $i (i32.add (local.get $i) (i32.const 64)))
      (br $scan)))
    (block $done (loop $pixels
      (br_if $done (i32.ge_u (local.get $i) (local.get $n)))
      (if (i32.ne (i32.load8_u offset=3 (i32.add (local.get $p) (local.get $i))) (i32.const 255))
        (then (return (i32.const 1))))
      (local.set $i (i32.add (local.get $i) (i32.const 4)))
      (br $pixels)))
    (i32.const 0))

  ;; VP8 has no alpha plane. For transparent images wrap the key frame
  ;; in extended WebP and retain the exact alpha bytes in an ALPH chunk.
  (func $wrapAlpha (param $out i32) (param $size i32) (param $w i32) (param $h i32) (result i32)
    (local $p i32) (local $n i32) (local $extra i32) (local $i i32)
    (if (i32.eqz (call $hasAlpha (local.get $out))) (then (return (local.get $size))))
    (local.set $n (i32.mul (local.get $w) (local.get $h)))
    (local.set $extra (i32.and (i32.add (local.get $n) (i32.const 28)) (i32.const -2)))
    (local.set $p (i32.add (local.get $out) (i32.const 12)))
    (if (i32.lt_u (local.get $size) (i32.const 12)) (then unreachable))
    (call $mmReserve (local.get $p) (local.get $extra))
    (call $mmReserve (i32.add (local.get $p) (local.get $extra)) (i32.sub (local.get $size) (i32.const 12)))
    (memory.copy (i32.add (local.get $p) (local.get $extra)) (local.get $p) (i32.sub (local.get $size) (i32.const 12)))
    (i32.store (local.get $p) (i32.const 0x58385056))
    (i32.store offset=4 (local.get $p) (i32.const 10))
    (i32.store offset=8 (local.get $p) (i32.const 16))
    (i32.store offset=12 (local.get $p) (i32.sub (local.get $w) (i32.const 1)))
    (i32.store offset=15 (local.get $p) (i32.sub (local.get $h) (i32.const 1)))
    (i32.store offset=18 (local.get $p) (i32.const 0x48504c41))
    (i32.store offset=22 (local.get $p) (i32.add (local.get $n) (i32.const 1)))
    (i32.store8 offset=26 (local.get $p) (i32.const 0))
    (local.set $p (i32.add (local.get $p) (i32.const 27)))
    (loop $copy
      (i32.store8 (i32.add (local.get $p) (local.get $i))
        (i32.load8_u offset=3 (call $addr (global.get $input) (local.get $i))))
      (br_if $copy (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (local.get $n))))
    (if (i32.eqz (i32.and (local.get $n) (i32.const 1))) (then
      (i32.store8 (i32.add (local.get $p) (local.get $n)) (i32.const 0))))
    (i32.add (local.get $size) (local.get $extra)))

  ;; Lossless ALPH stores coverage in green. RGB is no longer needed
  ;; after the caller has taken ownership of the VP8 frame.
  (func $alphaToGreen (param $end i32)
    (local $p i32)
    (local.set $p (global.get $input))
    (loop $next
      (i32.store (local.get $p) (i32.or (i32.const 0xff000000)
        (i32.shl (i32.load8_u offset=3 (local.get $p)) (i32.const 8))))
      (br_if $next (i32.lt_u (local.tee $p (i32.add (local.get $p) (i32.const 4))) (local.get $end)))))
