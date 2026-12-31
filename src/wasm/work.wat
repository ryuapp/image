  (memory $workMemory (export "work.memory") 0 960)
  (func $api_work.reset (export "work.reset")
    (if (i32.eqz (memory.size $workMemory)) (then
      (if (i32.eq (memory.grow $workMemory (i32.const 1)) (i32.const -1)) (then unreachable))))
    (memory.fill $workMemory (global.get $work_codecStorage) (i32.const 0) (i32.const 32768))
  )
