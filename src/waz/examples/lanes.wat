(module
  (func $last (param $x v128) (result i32)
    (i32x4.extract_lane 3 (local.get $x)))
  (func (export "through") (result i32)
    (call $last (v128.const i32x4 1 2 3 42)))
  (global $count (mut i32) (i32.const 0))
  (func (export "next") (result i32)
    (global.set $count (i32.add (global.get $count) (i32.const 1)))
    (global.get $count)))
