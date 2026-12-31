(module $buffer
  (memory (export "bytes") 1)
  (data (i32.const 0) "\07")
  (func $peek (export "read") (result i32) (i32.load8_u (i32.const 0))))
