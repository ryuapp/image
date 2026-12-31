(module $other
  (func $double (param $x i32) (result i32)
    (i32.mul (local.get $x) (i32.const 2)))
  (func (export "twice") (param i32) (result i32)
    (call $double (local.get 0)))
)
