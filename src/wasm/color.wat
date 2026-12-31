  ;; Shared JPEG and VP8 chroma reconstruction and RGBA output.
  ;; Each half contains four vertically interpolated U or V samples.
  ;; Expand the central tap and its left/right neighbour, then round once.
  (func $expand420 (param $uv v128) (param $edges v128) (param $count i32) (result v128)
    (local $a v128) (local $b v128) (local $mask v128)
    (local.set $a (i16x8.add (i16x8.splat (i32.const 8)) (i16x8.mul (local.get $uv) (i16x8.splat (i32.const 3)))))
    (local.set $b (i8x16.shuffle 16 17 0 1 2 3 4 5 20 21 8 9 10 11 12 13 (local.get $uv) (local.get $edges)))
    (local.set $mask (i16x8.lt_u (v128.const i16x8 2 4 6 8 2 4 6 8) (i16x8.splat (local.get $count))))
    (local.set $edges (v128.bitselect
      (i8x16.shuffle 2 3 4 5 6 7 18 19 10 11 12 13 14 15 22 23 (local.get $uv) (local.get $edges))
      (local.get $uv) (local.get $mask)))
    (local.set $b (i16x8.shr_u (i16x8.add (local.get $a) (local.get $b)) (i32.const 4)))
    (local.set $a (i16x8.shr_u (i16x8.add (local.get $a) (local.get $edges)) (i32.const 4)))
    (i8x16.shuffle 0 16 2 18 4 20 6 22 8 24 10 26 12 28 14 30 (local.get $b) (local.get $a)))

  ;; Each packed pair is formed from exactly four samples in each
  ;; chroma plane, including the replicated row at the image edge.
  (func $chromaPair (param $u i32) (param $v i32) (result v128)
    (call $transformSpan (local.get $u) (i32.const 4))
    (call $transformSpan (local.get $v) (i32.const 4))
    (i16x8.extend_low_i8x16_u
      (v128.load32_lane 1 (local.get $v) (v128.load32_zero (local.get $u)))))

  (func $vertical420 (param $u i32) (param $v i32) (param $dy i32) (result v128)
    (i16x8.add
      (i16x8.mul (i16x8.splat (i32.const 3)) (call $chromaPair (local.get $u) (local.get $v)))
      (call $chromaPair (i32.add (local.get $u) (local.get $dy))
        (i32.add (local.get $v) (local.get $dy)))))

  (func $storeRgb8 (param $dst i32) (param $count i32) (param $r v128) (param $g v128) (param $b v128)
    (local $p i32) (local $rg v128) (local $ba v128)
    (local.set $p (select (local.get $dst) (global.get $rgbTail) (i32.ge_u (local.get $count) (i32.const 8))))
    (call $transformSpan (local.get $p) (i32.const 32))
    (local.set $rg (i8x16.narrow_i16x8_u (local.get $r) (local.get $g)))
    (local.set $ba (i8x16.narrow_i16x8_u (local.get $b) (i16x8.splat (i32.const 255))))
    (v128.store (local.get $p) (i8x16.shuffle 0 8 16 24 1 9 17 25 2 10 18 26 3 11 19 27 (local.get $rg) (local.get $ba)))
    (v128.store offset=16 (local.get $p) (i8x16.shuffle 4 12 20 28 5 13 21 29 6 14 22 30 7 15 23 31 (local.get $rg) (local.get $ba)))
    (if (i32.lt_u (local.get $count) (i32.const 8)) (then
      (call $rgbaSpan (local.get $dst) (local.get $count))
      (memory.copy (local.get $dst) (local.get $p) (i32.shl (local.get $count) (i32.const 2))))))

  (func $slide420 (param $prev v128) (param $cur v128) (param $next v128) (param $count i32) (result v128)
    (call $expand420 (local.get $cur)
      (i8x16.shuffle 6 7 16 17 14 15 24 25 0 0 0 0 0 0 0 0 (local.get $prev) (local.get $next))
      (local.get $count)))
