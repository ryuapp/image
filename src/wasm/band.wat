  (memory $bandMemory (export "band.memory") 0 960)
  ;; The channel holds the input window, AVIF grid lengths and the row plan.
  (memory $bandIO (export "channel") 0 8192)
  (export "band.ioMemory" (memory $bandIO))
  (data $bandSeed "\11\12\00\01\02\03\04\05\10\06\07\08\09\0a\0b\0c\0d\0e\0f")
  (func $api_band.reset (export "band.reset")
    (if (i32.eqz (memory.size $bandMemory)) (then
      (if (i32.eq (memory.grow $bandMemory (i32.const 1)) (i32.const -1)) (then unreachable))))
    (memory.fill $bandMemory (global.get $band_codecStorage) (i32.const 0) (i32.const 32768))
    (memory.init $bandMemory $bandSeed (global.get $band_codeLengthOrder) (i32.const 0) (i32.const 19))
  )
  (memory $pool (export "transport") 0 8192)
