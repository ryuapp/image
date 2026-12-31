(func (export "probeRead") (param $p i32) (result i32) (i32.load offset=3 (local.get $p)))
(func $probeBuffer (export "probeBuffer") (param $p i32) (param $bytes i32) (result i32)
  (i32.load offset=4 (local.get $p)))
(func (export "probeStore") (param $p i32) (v128.store (local.get $p) (v128.const i32x4 1 2 3 4)))
(func (export "probeCopy") (param $d i32) (param $s i32) (param $n i32) (memory.copy (local.get $d) (local.get $s) (local.get $n)))
(func (export "probeFill") (param $d i32) (param $n i32) (memory.fill (local.get $d) (i32.const 4) (local.get $n)))


(func (export "probeRelease") (param $p i32)
  (global.set $arena (local.get $p))
  (drop (call $alloc (i32.const 32)))
  (global.set $arena (local.get $p))
  (drop (call $alloc (i32.const 8))))
(func (export "probeArena") (param $p i32) (result i32) (i32.load (local.get $p)))
