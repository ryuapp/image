(module
  (memory (export "memory") 1 2)
  (global (export "base") i32 (i32.const 7))
  (func (export "double") (param i32) (result i32)
    (i32.add (local.get 0) (local.get 0))))
