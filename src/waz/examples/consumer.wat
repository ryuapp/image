(module
  (import "provider" "memory" (memory $mem 1 2))
  (import "provider" "base" (global $g i32))
  (import "provider" "double" (func $f (param i32) (result i32)))
  (func (export "answer") (result i32)
    (i32.store (global.get $g) (call $f (i32.const 21)))
    (i32.load (global.get $g))))
