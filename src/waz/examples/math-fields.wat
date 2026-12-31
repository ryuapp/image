(func $one (result i32) (i32.const 1))
(func $two (result i32) (i32.const 2))
(func $sum (result i32)
  (i32.add (call $one) (i32.const 40)))
