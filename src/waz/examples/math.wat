(module
  (func $double (export "twice") (param $x i32) (result i32)
    (i32.add (local.get $x) (local.get $x)))
  (func (export "unused") (result i32) (i32.const 0))
)
