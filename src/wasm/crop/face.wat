  ;; Fully convolutional face detector. See NOTICE.md for training sources.
  (global $scFace (mut i32) (i32.const 0))
  (global $faceScore (mut f32) (f32.const 0))
  (global $faceThreshold f32 (f32.const 1))
  (global $faceX (mut f32) (f32.const 0))
  (global $faceY (mut f32) (f32.const 0))
  (global $faceSpanX (mut f32) (f32.const 0))
  (global $faceSpanY (mut f32) (f32.const 0))

  ;; Round the short side to the nearest pixel. Never crop the field of view.
  (func $faceFit (param $w i32) (param $h i32) (param $limit i32) (result i32 i32)
    (local $long i32)
    (local.set $long (call $maxU (local.get $w) (local.get $h)))
    (if (i32.le_u (local.get $long) (local.get $limit))
      (then (return (local.get $w) (local.get $h))))
    (call $faceScale (local.get $w) (local.get $limit) (local.get $long))
    (call $faceScale (local.get $h) (local.get $limit) (local.get $long)))

  (func $faceScale (param $axis i32) (param $edge i32) (param $long i32) (result i32)
    (call $maxU (i32.const 1) (i32.div_u
      (i32.add (i32.mul (local.get $axis) (local.get $edge)) (i32.shr_u (local.get $long) (i32.const 1)))
      (local.get $long))))

  ;; Pack 4x4 patches as 16 channels. Replicate only the last pixels
  ;; to align the grid to eight. Padded cells cannot shift the coordinates.
  (func $faceIndex (param $x i32) (param $width i32) (param $src i32) (result i32)
    (i32.div_u (i32.mul (i32.add (i32.shl
      (call $minU (local.get $x) (i32.sub (local.get $width) (i32.const 1))) (i32.const 1)) (i32.const 1))
      (local.get $src)) (i32.shl (local.get $width) (i32.const 1))))

  (func $faceInput (param $pixels i32) (param $w i32) (param $h i32)
    (param $width i32) (param $height i32) (param $pitch i32) (param $rows i32) (param $map i32)
    (local $x i32) (local $y i32) (local $row i32) (local $src i32)
    (local $dst i32) (local $p i32) (local $lum i32)
    (local $base i32) (local $bytes i32) (local $tile i32) (local $limit i32)
    (if (i32.gt_u (local.get $w) (i32.const 0x3fffffff)) (then unreachable))
    (if (i32.lt_u (local.get $pitch) (i32.const 4)) (then unreachable))
    (if (i32.gt_u (local.get $pitch) (i32.const 1024)) (then unreachable))
    (if (i32.and (local.get $pitch) (i32.const 3)) (then unreachable))
    (local.set $bytes (i32.shl (local.get $w) (i32.const 2)))
    (local.set $limit (i32.shl (select (memory.size $pool) (memory.size) (global.get $faceGuide)) (i32.const 16)))
    (loop $rows
      (local.set $row (i32.mul (local.get $w) (call $faceIndex (local.get $y) (local.get $height) (local.get $h))))
      (local.set $row (call $addr (local.get $pixels) (local.get $row)))
      (drop (call $scTensorEnd (local.get $limit) (local.get $row) (local.get $bytes)))
      (local.set $base (call $scPtr (i32.add (local.get $map)
        (i32.add (i32.mul (i32.shr_u (local.get $y) (i32.const 2)) (i32.shl (local.get $pitch) (i32.const 4)))
          (i32.shl (i32.and (local.get $y) (i32.const 3)) (i32.const 4))))))
      (local.set $tile (local.get $base))
      ;; Each tile contains four 16-byte rows, including padded edge samples.
      (local.set $x (i32.const 0))
      (loop $tiles
        (drop (call $scTensorEnd (i32.shl (memory.size) (i32.const 16)) (local.get $tile) (i32.const 16)))
        (local.set $dst (i32.const 0))
        (loop $cols
          (local.set $src (call $faceIndex (local.get $x) (local.get $width) (local.get $w)))
          (if (i32.ge_u (local.get $src) (local.get $w)) (then unreachable))
          (local.set $p (call $addr (local.get $row) (local.get $src)))
          (local.set $p (if (result i32) (global.get $faceGuide)
            (then (i32.load $pool (local.get $p))) (else (i32.load (local.get $p)))))
          (local.set $lum (i32.sub (i32.add (i32.and (local.get $p) (i32.const 255))
            (i32.add (i32.and (i32.shr_u (local.get $p) (i32.const 7)) (i32.const 510))
              (i32.and (i32.shr_u (local.get $p) (i32.const 16)) (i32.const 255)))) (i32.const 512)))
          (f32.store (i32.add (local.get $tile) (local.get $dst)) (f32.mul (f32.const 0.00000765931372549)
            (f32.convert_i32_s (i32.mul (local.get $lum) (i32.shr_u (local.get $p) (i32.const 24))))))
          (local.set $x (i32.add (local.get $x) (i32.const 1)))
          (br_if $cols (i32.lt_u (local.tee $dst (i32.add (local.get $dst) (i32.const 4))) (i32.const 16))))
        (local.set $tile (i32.add (local.get $tile) (i32.const 64)))
        (br_if $tiles (i32.lt_u (local.get $x) (local.get $pitch))))
      (br_if $rows (i32.lt_u (local.tee $y (i32.add (local.get $y) (i32.const 1))) (local.get $rows)))))

  ;; Pool each 2x2 neighbourhood into the destination map. The first
  ;; reduction has 16 channels, the second 32. An odd edge repeats its
  ;; final cell, so both layouts share the same row and channel walk.
  (func $facePool (param $limit i32) (param $tmp i32) (param $cols i32) (param $rows i32) (param $cell i32)
    (local $src i32) (local $dst i32) (local $pitch i32) (local $outPitch i32)
    (local $x i32) (local $y i32) (local $k i32)
    (local $top i32) (local $bottom i32) (local $left i32) (local $right i32)
    (local $out i32) (local $to i32) (local $l i32) (local $r i32) (local $corner i32)
    (local.set $src (call $scPtr (global.get $faceMaps)))
    (local.set $dst (call $scPtr (local.get $tmp)))
    (local.set $pitch (i32.mul (local.get $cols) (local.get $cell)))
    (local.set $outPitch (i32.mul (call $ceilDiv (local.get $cols) (i32.const 2)) (local.get $cell)))
    (drop (call $scTensorEnd (local.get $limit) (local.get $src) (i32.mul (local.get $pitch) (local.get $rows))))
    (drop (call $scTensorEnd (local.get $limit) (local.get $dst)
      (i32.mul (local.get $outPitch) (call $ceilDiv (local.get $rows) (i32.const 2)))))
    (loop $downRows
      (local.set $top (i32.add (local.get $src) (i32.mul (local.get $y) (local.get $pitch))))
      (local.set $bottom (i32.add (local.get $src) (i32.mul (local.get $pitch)
        (call $minU (i32.add (local.get $y) (i32.const 1)) (i32.sub (local.get $rows) (i32.const 1))))))
      (local.set $out (i32.add (local.get $dst)
        (i32.mul (i32.shr_u (local.get $y) (i32.const 1)) (local.get $outPitch))))
      (local.set $x (i32.const 0))
      (loop $downCols
        (local.set $left (i32.mul (local.get $x) (local.get $cell)))
        (local.set $right (i32.mul (local.get $cell)
          (call $minU (i32.add (local.get $x) (i32.const 1)) (i32.sub (local.get $cols) (i32.const 1)))))
        (local.set $corner (i32.add (local.get $bottom) (local.get $right)))
        (drop (call $scTensorEnd (local.get $limit) (local.get $corner) (local.get $cell)))
        (local.set $to (i32.add (local.get $out) (i32.shr_u (local.get $left) (i32.const 1))))
        (local.set $k (i32.const 0))
        (loop $channels
          (local.set $l (i32.add (local.get $left) (local.get $k)))
          (local.set $r (i32.add (local.get $right) (local.get $k)))
          (v128.store (i32.add (local.get $to) (local.get $k)) (f32x4.max
            (f32x4.max (v128.load (i32.add (local.get $top) (local.get $l)))
                       (v128.load (i32.add (local.get $top) (local.get $r))))
            (f32x4.max (v128.load (i32.add (local.get $bottom) (local.get $l)))
                       (v128.load (i32.add (local.get $corner) (local.get $k))))))
          (br_if $channels (i32.lt_u (local.tee $k (i32.add (local.get $k) (i32.const 16))) (local.get $cell))))
        (br_if $downCols (i32.lt_u (local.tee $x (i32.add (local.get $x) (i32.const 2))) (local.get $cols))))
      (br_if $downRows (i32.lt_u (local.tee $y (i32.add (local.get $y) (i32.const 2))) (local.get $rows)))))

  ;; Both coarse maps reuse the second ping-pong buffer.
  (func $facePyramid (param $limit i32) (param $tmp i32) (param $cols i32) (param $rows i32)
    (local $cw i32) (local $ch i32) (local $out i32) (local $x i32) (local $y i32)
    (local $a i32) (local $b i32) (local $offset i32)
    (local.set $cw (call $ceilDiv (local.get $cols) (i32.const 2)))
    (local.set $ch (call $ceilDiv (local.get $rows) (i32.const 2)))
    (local.set $out (i32.add (local.get $tmp)
      (i32.shl (i32.mul (local.get $cw) (local.get $ch)) (i32.const 7))))
    (call $facePool (local.get $limit) (local.get $tmp) (local.get $cols) (local.get $rows) (i32.const 128))
    (call $scConv32 (local.get $limit) (local.get $tmp) (local.get $out) (global.get $faceKernel6) (global.get $faceBias6)
      (local.get $cw) (local.get $ch) (i32.const 128) (i32.const 1) (i32.const 0))
    ;; Nearest upsample and lateral addition, in place.
    (local.set $a (call $scPtr (global.get $faceMaps)))
    (local.set $y (i32.const 0))
    (loop $upRows
      (local.set $x (i32.const 0))
      (loop $upCols
        (local.set $b (call $scPtr (i32.add (local.get $out) (i32.shl (i32.add
          (i32.mul (i32.shr_u (local.get $y) (i32.const 1)) (local.get $cw))
          (i32.shr_u (local.get $x) (i32.const 1))) (i32.const 7)))))
        (drop (call $scTensorEnd (local.get $limit) (local.get $a) (i32.const 128)))
        (drop (call $scTensorEnd (local.get $limit) (local.get $b) (i32.const 128)))
        (local.set $offset (i32.const 0))
        (loop $add
          (v128.store (i32.add (local.get $a) (local.get $offset))
            (f32x4.add (v128.load (i32.add (local.get $a) (local.get $offset)))
              (v128.load (i32.add (local.get $b) (local.get $offset)))))
          (br_if $add (i32.lt_u (local.tee $offset (i32.add (local.get $offset) (i32.const 16))) (i32.const 128))))
        (local.set $a (i32.add (local.get $a) (i32.const 128)))
        (br_if $upCols (i32.lt_u (local.tee $x (i32.add (local.get $x) (i32.const 1))) (local.get $cols))))
      (br_if $upRows (i32.lt_u (local.tee $y (i32.add (local.get $y) (i32.const 1))) (local.get $rows)))))

  ;; Highest 64 candidates across all scales, sorted by descending logit.
  ;; Store normalized bounds and the score in a 32-byte record.
  (global $faceCount (mut i32) (i32.const 0))
  (func $faceBox (param $i i32) (result i32)
    (call $scPtr (i32.add (global.get $faceCandidates) (i32.shl (local.get $i) (i32.const 5)))))
  (func $faceCandidate (param $score f32) (param $x f32) (param $y f32)
    (param $rx f32) (param $ry f32)
    (local $i i32) (local $p i32)
    (local.set $i (global.get $faceCount))
    (block $found (loop $sort
      (br_if $found (i32.eqz (local.get $i)))
      (br_if $found (f32.ge (f32.load offset=16 (call $faceBox (i32.sub (local.get $i) (i32.const 1)))) (local.get $score)))
      (local.set $i (i32.sub (local.get $i) (i32.const 1)))
      (br $sort)))
    (if (i32.eq (local.get $i) (i32.const 64)) (then return))
    (global.set $faceCount (call $minU (i32.const 64) (i32.add (global.get $faceCount) (i32.const 1))))
    (local.set $p (call $faceBox (local.get $i)))
    (memory.copy (i32.add (local.get $p) (i32.const 32)) (local.get $p)
      (i32.shl (i32.sub (i32.sub (global.get $faceCount) (local.get $i)) (i32.const 1)) (i32.const 5)))
    (f32.store (local.get $p) (f32.max (f32.const 0) (f32.sub (local.get $x) (local.get $rx))))
    (f32.store offset=4 (local.get $p) (f32.max (f32.const 0) (f32.sub (local.get $y) (local.get $ry))))
    (f32.store offset=8 (local.get $p) (f32.min (f32.const 1) (f32.add (local.get $x) (local.get $rx))))
    (f32.store offset=12 (local.get $p) (f32.min (f32.const 1) (f32.add (local.get $y) (local.get $ry))))
    (f32.store offset=16 (local.get $p) (local.get $score)))

  (func $faceArea (param $p i32) (result f32)
    (f32.mul (f32.sub (f32.load offset=8 (local.get $p)) (f32.load (local.get $p)))
      (f32.sub (f32.load offset=12 (local.get $p)) (f32.load offset=4 (local.get $p)))))
  (func $faceOverlap (param $a i32) (param $b i32) (result i32)
    (local $area f32)
    (local.set $area (f32.mul
      (f32.max (f32.const 0) (f32.sub
        (f32.min (f32.load offset=8 (local.get $a)) (f32.load offset=8 (local.get $b)))
        (f32.max (f32.load (local.get $a)) (f32.load (local.get $b)))))
      (f32.max (f32.const 0) (f32.sub
        (f32.min (f32.load offset=12 (local.get $a)) (f32.load offset=12 (local.get $b)))
        (f32.max (f32.load offset=4 (local.get $a)) (f32.load offset=4 (local.get $b)))))))
    (f32.gt (local.get $area) (f32.mul (f32.const 0.3)
      (f32.sub (f32.add (call $faceArea (local.get $a)) (call $faceArea (local.get $b))) (local.get $area)))))

  ;; Suppress duplicate boxes. The focus is the center of the enclosing rectangle.
  (func $faceGroup (param $cutoff f32) (result i32)
    (local $i i32) (local $j i32) (local $kept i32) (local $p i32)
    (local $left f32) (local $top f32) (local $right f32) (local $bottom f32)
    (local.set $left (f32.const 1))
    (local.set $top (f32.const 1))
    (block $done (loop $next
      (br_if $done (i32.ge_u (local.get $i) (global.get $faceCount)))
      (local.set $p (call $faceBox (local.get $i)))
      (br_if $done (f32.lt (f32.load offset=16 (local.get $p)) (local.get $cutoff)))
      (local.set $i (i32.add (local.get $i) (i32.const 1)))
      (local.set $j (i32.const 0))
      (block $unique (loop $check
        (br_if $unique (i32.ge_u (local.get $j) (local.get $kept)))
        (br_if $next (call $faceOverlap (local.get $p) (call $faceBox (local.get $j))))
        (local.set $j (i32.add (local.get $j) (i32.const 1)))
        (br $check)))
      (memory.copy (call $faceBox (local.get $kept)) (local.get $p) (i32.const 32))
      (local.set $kept (i32.add (local.get $kept) (i32.const 1)))
      (local.set $left (f32.min (local.get $left) (f32.load (local.get $p))))
      (local.set $top (f32.min (local.get $top) (f32.load offset=4 (local.get $p))))
      (local.set $right (f32.max (local.get $right) (f32.load offset=8 (local.get $p))))
      (local.set $bottom (f32.max (local.get $bottom) (f32.load offset=12 (local.get $p))))
      (br $next)))
    (global.set $faceSpanX (f32.sub (local.get $right) (local.get $left)))
    (global.set $faceSpanY (f32.sub (local.get $bottom) (local.get $top)))
    (global.set $faceX (f32.mul (f32.const 0.5) (f32.add (local.get $left) (local.get $right))))
    (global.set $faceY (f32.mul (f32.const 0.5) (f32.add (local.get $top) (local.get $bottom))))
    (local.get $kept))

  (func $faceCoordinate (param $cell i32) (param $delta f32) (param $size i32) (result f32)
    (f32.div (f32.mul (f32.const 8) (f32.add (f32.convert_i32_u (local.get $cell))
      (f32.add (f32.const 0.5) (f32.max (f32.const -1) (f32.min (f32.const 1) (local.get $delta))))))
      (f32.convert_i32_u (local.get $size))))

  (func $facePredict (param $w i32) (param $h i32)
    (local $levelPenalty f32)
    (local $pixels i32) (local $edge i32) (local $long i32) (local $width i32) (local $height i32)
    (local $bytes i32) (local $tmp i32) (local $end i32)
    (if (global.get $faceGuide) (then
      (if (i32.ne (global.get $faceGuideY) (global.get $faceGuideH)) (then unreachable))
      (local.set $w (global.get $faceGuideW)) (local.set $h (global.get $faceGuideH))))
    (local.set $long (call $maxU (local.get $w) (local.get $h)))
    (local.set $edge (call $maxU (i32.const 96) (call $minU (i32.const 1024) (local.get $long))))
    ;; The first map spans four 16-channel cells per 8x8 tile. After
    ;; pooling, two 32-channel maps fit in the same space.
    (local.set $width (call $faceScale (local.get $w) (local.get $edge) (local.get $long)))
    (local.set $height (call $faceScale (local.get $h) (local.get $edge) (local.get $long)))
    (local.set $bytes (i32.shl (i32.mul (call $ceilDiv (local.get $width) (i32.const 8))
      (call $ceilDiv (local.get $height) (i32.const 8))) (i32.const 8)))
    ;; Bound the map offsets before forming the end pointer. The fixed
    ;; prefix then fits whenever the addition to the base does not wrap.
    (if (i32.gt_u (local.get $bytes) (i32.const 4194304)) (then unreachable))
    (local.set $tmp (i32.add (global.get $faceMaps) (i32.shr_u (local.get $bytes) (i32.const 1))))
    ;; Leave two 16-channel rows for the sliding convolution. This also
    ;; covers the extra coarse cells when the last row or column is odd.
    (local.set $end (call $scPtr (i32.add (i32.add (global.get $faceMaps) (local.get $bytes))
      (i32.shl (call $ceilDiv (local.get $width) (i32.const 8)) (i32.const 8)))))
    (if (i32.lt_u (local.get $end) (global.get $scBase)) (then unreachable))
    (call $mmReserve (local.get $end) (i32.const 0))
    (local.set $pixels (select (global.get $faceGuide) (global.get $input) (global.get $faceGuide)))
    (memory.init $faceWeights (i32.add (global.get $scBase) (global.get $facePackedModel)) (i32.const 0) (i32.const 36756))
    ;; Expanded kernels end at 144000. The two output projections use 660
    ;; bytes, followed by aligned candidate storage and then the feature maps.
    (memory.copy (call $scPtr (global.get $faceProjection)) (call $scPtr (global.get $facePackedProjection)) (i32.const 660))
    (call $scExpand (global.get $facePacked6) (global.get $faceLayer6) (i32.const 9216) (i32.const 32))
    (call $scExpand (global.get $facePacked5) (global.get $faceLayer5) (i32.const 9216) (i32.const 32))
    (call $scExpand (global.get $facePacked4) (global.get $faceLayer4) (i32.const 9216) (i32.const 32))
    (call $scExpand (global.get $facePacked3) (global.get $faceLayer3) (i32.const 4608) (i32.const 32))
    (call $scExpand (global.get $facePacked2) (global.get $faceLayer2) (i32.const 2304) (i32.const 16))
    (call $scExpand (global.get $facePacked1) (global.get $faceLayer1) (i32.const 256) (i32.const 16))
    (global.set $faceCount (i32.const 0))
    (global.set $faceScore (f32.const -inf))
    ;; Reuse the same filters at successive scales for large faces.
    (block $done (loop $levels
      (call $faceLevel (local.get $end) (local.get $pixels) (local.get $w) (local.get $h)
        (local.get $width) (local.get $height) (local.get $tmp))
      (br_if $done (i32.le_u (local.get $edge) (i32.const 96)))
      (local.set $levelPenalty (f32.add (local.get $levelPenalty) (f32.const 0.15)))
      (local.set $edge (call $maxU (i32.const 96) (i32.shr_u (local.get $edge) (i32.const 1))))
      (local.set $width (call $faceScale (local.get $w) (local.get $edge) (local.get $long)))
      (local.set $height (call $faceScale (local.get $h) (local.get $edge) (local.get $long)))
      (br $levels)))
    ;; Discard weak outliers before taking the union. Penalize an isolated
    ;; peak for extra scales only when no distinct face corroborates it.
    (if (i32.lt_u (call $faceGroup (f32.max (f32.const 0.75)
      (f32.sub (f32.sub (global.get $faceScore) (local.get $levelPenalty)) (f32.const 1.25)))) (i32.const 2))
      (then (global.set $faceScore (f32.sub (global.get $faceScore) (local.get $levelPenalty))))))

  (func $faceLevel (param $limit i32) (param $pixels i32) (param $w i32) (param $h i32)
    (param $width i32) (param $height i32) (param $tmp i32)
    (local $i i32) (local $p i32) (local $q i32) (local $offset i32)
    (local $sum v128) (local $r i32) (local $bh f32)
    (local $v v128) (local $score f32) (local $x f32) (local $y f32)
    (local $cols i32) (local $rows i32) (local $count i32) (local $penalty f32)
    (local.set $cols (call $ceilDiv (local.get $width) (i32.const 8)))
    (local.set $rows (call $ceilDiv (local.get $height) (i32.const 8)))
    (local.set $count (i32.mul (local.get $cols) (local.get $rows)))
    ;; The pointwise layer reads a complete cell before writing it. The
    ;; 3x3 layer writes row y over input row y-2, outside its neighbourhood.
    (local.set $p (i32.add (global.get $faceMaps) (i32.shl (local.get $cols) (i32.const 8))))
    (call $faceInput (local.get $pixels) (local.get $w) (local.get $h)
      (local.get $width) (local.get $height) (i32.shl (local.get $cols) (i32.const 3))
      (i32.shl (local.get $rows) (i32.const 3)) (local.get $p))
    (call $scConv16 (local.get $limit) (local.get $p) (local.get $p) (global.get $faceKernel1) (global.get $faceBias1) (i32.shl (local.get $cols) (i32.const 1)) (i32.shl (local.get $rows) (i32.const 1)) (i32.const 64) (i32.const 0) (i32.const 0))
    (call $scConv16 (local.get $limit) (local.get $p) (global.get $faceMaps) (global.get $faceKernel2) (global.get $faceBias2) (i32.shl (local.get $cols) (i32.const 1)) (i32.shl (local.get $rows) (i32.const 1)) (i32.const 64) (i32.const 1) (i32.const 0))
    (call $facePool (local.get $limit) (global.get $faceMaps)
      (i32.shl (local.get $cols) (i32.const 1)) (i32.shl (local.get $rows) (i32.const 1)) (i32.const 64))
    (memory.copy (call $scPtr (local.get $tmp)) (call $scPtr (global.get $faceMaps)) (i32.shl (local.get $count) (i32.const 6)))
    (call $scConv32 (local.get $limit) (local.get $tmp) (global.get $faceMaps) (global.get $faceKernel3) (global.get $faceBias3) (local.get $cols) (local.get $rows) (i32.const 64) (i32.const 1) (i32.const 0))
    (call $scConv32 (local.get $limit) (global.get $faceMaps) (local.get $tmp) (global.get $faceKernel4) (global.get $faceBias4) (local.get $cols) (local.get $rows) (i32.const 128) (i32.const 1) (i32.const 0))
    (call $scConv32 (local.get $limit) (local.get $tmp) (global.get $faceMaps) (global.get $faceKernel5) (global.get $faceBias5) (local.get $cols) (local.get $rows) (i32.const 128) (i32.const 1) (i32.const 0))
    (call $facePyramid (local.get $limit) (local.get $tmp) (local.get $cols) (local.get $rows))
    ;; More locations create more opportunities for isolated false peaks.
    (local.set $penalty (f32.mul (f32.const 0.4) (f32.convert_i32_u
      (i32.sub (i32.const 31) (i32.clz (i32.add (i32.const 1)
        (i32.div_u (local.get $count) (i32.const 288))))))))
    (local.set $p (call $scPtr (global.get $faceMaps)))
    (loop $cells
      (local.set $v (v128.load (call $scPtr (global.get $faceProjectionBias))))
      (local.set $q (call $scPtr (global.get $faceProjection)))
      (drop (call $scTensorEnd (local.get $limit) (local.get $p) (i32.const 128)))
      (local.set $offset (i32.const 0))
      (loop $dot
        (local.set $v (f32x4.add (local.get $v)
          (f32x4.mul (v128.load32_splat (i32.add (local.get $p) (local.get $offset))) (v128.load (local.get $q)))))
        (local.set $q (i32.add (local.get $q) (i32.const 16)))
        (br_if $dot (i32.lt_u (local.tee $offset (i32.add (local.get $offset) (i32.const 4))) (i32.const 128))))
      (local.set $p (i32.add (local.get $p) (i32.const 128)))
      (local.set $score (f32.sub (f32x4.extract_lane 0 (local.get $v)) (local.get $penalty)))
      (if (f32.ge (local.get $score) (f32.const 0.75)) (then
        (local.set $x (call $faceCoordinate (i32.rem_u (local.get $i) (local.get $cols))
          (f32x4.extract_lane 1 (local.get $v)) (local.get $width)))
        (local.set $y (call $faceCoordinate (i32.div_u (local.get $i) (local.get $cols))
          (f32x4.extract_lane 2 (local.get $v)) (local.get $height)))
        (if (i32.and (f32.le (f32.abs (f32.sub (local.get $x) (f32.const 0.5))) (f32.const 0.5))
            (f32.le (f32.abs (f32.sub (local.get $y) (f32.const 0.5))) (f32.const 0.5))) (then
          ;; First four outputs are logit, x/y offsets and width. Evaluate the
          ;; fifth projection only for valid candidates, with SIMD across channels.
          (local.set $sum (v128.const i32x4 0 0 0 0))
          (local.set $r (i32.sub (local.get $p) (i32.const 128)))
          (local.set $q (call $scPtr (global.get $faceHeightProjection)))
          (loop $heightDot
            (local.set $sum (f32x4.add (local.get $sum)
              (f32x4.mul (v128.load (local.get $q)) (v128.load (local.get $r)))))
            (local.set $q (i32.add (local.get $q) (i32.const 16)))
            (br_if $heightDot (i32.lt_u (local.tee $r (i32.add (local.get $r) (i32.const 16))) (local.get $p))))
          (local.set $bh (f32.add (f32.load (local.get $q)) (f32.add
            (f32.add (f32x4.extract_lane 0 (local.get $sum)) (f32x4.extract_lane 1 (local.get $sum)))
            (f32.add (f32x4.extract_lane 2 (local.get $sum)) (f32x4.extract_lane 3 (local.get $sum))))))
          (global.set $faceScore (f32.max (global.get $faceScore) (local.get $score)))
          (call $faceCandidate (local.get $score) (local.get $x) (local.get $y)
            (f32.div (f32.max (f32.const 1) (f32.mul (f32.const 20) (f32x4.extract_lane 3 (local.get $v))))
              (f32.convert_i32_u (local.get $width)))
            (f32.div (f32.max (f32.const 1) (f32.mul (f32.const 20) (local.get $bh)))
              (f32.convert_i32_u (local.get $height))))))))
      (br_if $cells (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (local.get $count)))))

  (func $faceOffset (param $vertical i32) (param $len i32) (param $size i32) (result i32)
    (local $pos f32)
    (if (i32.or (i32.eqz (local.get $size)) (i32.gt_u (local.get $size) (local.get $len))) (then unreachable))
    (local.set $pos (f32.mul (select (global.get $faceY) (global.get $faceX) (local.get $vertical))
      (f32.convert_i32_u (local.get $len))))
    (call $minU (i32.sub (local.get $len) (local.get $size))
      (i32.trunc_sat_f32_u (f32.nearest (f32.sub (local.get $pos)
        (f32.mul (f32.const 0.5) (f32.convert_i32_u (local.get $size))))))))
