(func (export "__probe") (param $n i32) (local $i i32) (local $j i32)
 (loop $outer
   (local.set $j (local.get $n))
   (loop $inner
     (br_if $inner (local.tee $j (i32.sub (local.get $j) (i32.const 1)))))
   (br_if $outer (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (i32.const 3)))))
