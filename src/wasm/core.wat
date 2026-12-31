  ;; Heap and parent links below 4096. Histogram entries become packed codes.
  ;; Green (including length prefixes), red, blue, alpha start at 4096, 5248,
  ;; 6272, 7296; distance codes at 8320. The hash table occupies 16384..32767.
  ;; RIFF output immediately follows the RGBA input.
  (memory $main (export "memory") 1 960)
  (global $memoryLimit i32 (i32.const 62914560)) ;; 960 pages
  ;; Statically partition each memory's tile scratch using offsets relative
  ;; to one owner. Codec-specific views may overlap between processing stages.

  ;; Fixed lookahead for the main decoder. Full payloads can reuse this
  ;; prefix. Strip encoders move their own input cursor past their plans.

  (global $input (export "input") (mut i32) (i32.const 0))
  (global $dst (mut i32) (i32.const 0))
  (global $pending (mut i64) (i64.const 0))
  (global $bits (mut i32) (i32.const 0))
  (data (i32.const 3600) "\11\12\00\01\02\03\04\05\10\06\07\08\09\0a\0b\0c\0d\0e\0f")

  (func $reserve (param $end i32)
    (local $pages i32)
    (if (i32.gt_u (local.get $end) (global.get $memoryLimit)) (then unreachable))
    (local.set $pages (call $mmPages (local.get $end)))
    (if (i32.gt_u (local.get $pages) (memory.size)) (then
      (if (i32.eq (memory.grow (i32.sub (local.get $pages) (memory.size))) (i32.const -1)) (then unreachable)))))
  (func $prepare (export "prepare") (param $bytes i32)
    (call $mmReserve (i32.add (global.get $input) (global.get $inputTail)) (local.get $bytes)))
