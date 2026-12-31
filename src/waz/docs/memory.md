# Memory and pointers

## Declaring memory

Use `@memory(initial, maximum)` in a module-level constant. Both arguments
are compile-time integers in 64 KiB pages. The maximum defaults to 65,536
pages for memory32. The initial size must be between zero and the maximum.
The binding stays fixed while loads and stores can change the contents.

| Declaration | Visible to |
| --- | --- |
| `const scratch = @memory(0, 16);` | This module |
| `pub const pixels = @memory(1, 256);` | This module and modules that import it |
| `export const output = @memory(1, 256);` | The same modules and, at the entry point, the Wasm host |

An imported module's memories stay internal to the linked Wasm unless
the entry point explicitly forwards them. For example, to expose only
`left` from [banks.waz](../examples/lib/banks.waz) to the host, use
`const banks = @import("lib/banks.waz");` followed by
`export const memory = banks.left;`.

## Single elements

A `*T` points to one element. Use `p.*` to read or write it.
`@ptrFromInt` takes a memory32 byte offset. `@intFromPtr` extracts it.
A pointer crosses the Wasm ABI as an i32.

```zig
export const memory = @memory(1);

export fn increment(): i32 {
    const p: *u8 = @ptrFromInt(32);
    p.* = p.* + 1;
    return p.*;
}
```

The compiler checks known addresses against the initial memory size,
including the full element width. For dynamic addresses, Wasm checks
physical memory on access. A raw pointer does not identify an allocation.

## Slices

A `[]T` carries a byte offset and an element count. Slice bindings are
immutable and the elements are writable. Slices can be arguments and
return values. Use `s.len` for the count.

```zig
export const memory = @memory(1, 4);

fn fill(data: []u8): void {
    var i = 0;
    while (i < data.len) {
        data[i] = 42;
        i = i + 1;
    }
}

export fn run(): void {
    const data: []u8 = memory[32..48];
    const middle = data[4..12];
    fill(middle);
}
```

| Expression | Bound |
| --- | --- |
| `memory[start..end]` | Byte offsets in the initial memory. The default element type is u8. |
| `parent[start..end]` | Element indices within the parent slice. |
| `p[0..1]` | At most one element for a single pointer. |

Ranges exclude the end. An omitted start defaults to zero and an omitted
end defaults to the source capacity. The byte length of a typed memory
range must be a multiple of its element size. For example, assigning
`memory[4..8]` to a `[]u16` yields two elements.
Construction requires a statically known base and count. The compiler uses the initial page count, never the
maximum or an assumed future growth. The exclusive end may equal the byte
capacity. Parent slices cannot be widened, even inside the same page.
A memory binding authorizes the whole initial memory. For a suballocation,
pass the narrowed slice to the function. Waz cannot infer an external
allocator's ownership or lifetime from a numeric address.

Wasm passes a slice as one i64 with the offset in the low 32 bits and
the count in the high 32 bits. The count must fit a nonnegative i32.
A non-inlined function checks ordinary slice parameters on entry.
For private static allocations, the compiler verifies the caller instead.
The memory identity is part of the static type.

## Regions and bounds

Use `*addrspace(input) u8` or `[]addrspace(input) u8` to select a memory
when several are visible. Aliases of one memory count as one. WAT memory
exports such as `left.bytes` also work. See [regions.waz](../examples/regions.waz)
and [memory.waz](../examples/memory.waz).

Types must agree on region and element type. Elements can be `u8`, `i8`,
`u16`, `i16`, `i32`, `i64`, `f32`, `f64`, or `v128`. Narrow loads produce i32
and stores truncate.

Both `waz check` and `waz build` reject unproven indices. They recognize
constant indices, the loop above, and constant accesses inside guards
such as `if (data.len > 0) { return data[0]; }`. The proof for a dynamic
length is specific to that slice. No per-element checks are emitted.
The loop must follow a zero initialization, compare with a strict upper
bound, and increment by one at the end with no other index writes.
More complex safe loops can be rejected. Index expressions retain i32
wrapping semantics.

Imported WAT is outside the Waz slice analysis. Functions using slices cannot
contain inline WAT, including through forced inlining, since it could
overwrite compiler-managed locals.

## Compile-time scratch allocation

Waz provides `std.heap.StaticAllocator` for private, fixed-size memories.
Declare one allocator per managed memory at module scope. The compiler
places each allocation at the first naturally aligned offset that fits
alongside the live allocations in that memory.

```zig
const std = @import("std");
const memory = @memory(1, 1);
const scratch = std.heap.StaticAllocator.init(memory);

export fn example(n: i32): i32 {
    const a = scratch.alloc(u8, 16);
    const b: []u16 = scratch.alloc(u16, 8);
    a[0] = n;
    b[0] = a[0];
    scratch.free(a);
    const c = scratch.alloc(u8, 16);
    c[0] = 1;
    return b[0] + c[0];
}
```

Here `b` starts at byte 16 and `c` reuses the first 16 bytes. Reuse does
not clear the contents. Initialize data before reading it. The memory
itself stays allocated for the lifetime of the Wasm instance.

- Bind `scratch.alloc(T, count)` to a local constant. The count must be
  a positive compile-time integer and specifies how many elements of
  type `T` to allocate.
- A block releases its allocations on exit. Only the original binding can
  release a range early with `scratch.free`, in the same block. All aliases and
  subslices expire with it, even if a new allocation gets the same offset.
- The compiler rejects exhaustion, raw access to managed memory, exporting or
  aliasing that memory, returning its slices and exporting functions that
  accept them. While storage is live, use inline helpers or Waz leaf
  functions without allocation, inline WAT or other function calls.
- Placement and lifetime checks emit no allocator calls or runtime
  bookkeeping. Dynamic allocation in handwritten WAT remains outside
  this analysis.

## Checking memory ranges in the shared IR

Install the Z3 executable on your PATH. From the project root, run
`waz build --verify-memory memory.json`. The optional check writes a
JSON report and, when it generates solver queries, `memory.json.smt2`.
The solver runs only during compilation. Normal builds need no solver.

The report counts static memory operands in reachable Waz and WAT
functions, including inline WAT, after linking and shared IR optimizations
and before Binaryen optimization. Scalar and SIMD
instructions count once. A copy counts both source and destination.
For `memory.init`, only the destination in linear memory is counted.
Data segment initialization and discarded functions are outside the count.
If the source requires Binaryen-only WAT features, the requested check
fails instead of silently skipping those functions.

### Verification guides

| Guide | Topics |
| --- | --- |
| [Reading a verification report](verification/report.md) | Access counts, lifetimes, reachability and redundant checks |
| [Borrows and separation](verification/borrows.md) | Write conflicts, last uses, lending functions and alternative arrays |
| [Analysis pipeline](verification/analysis.md) | Memory SSA, joins, loops and initialized byte ranges |
| [Pointer origins and offsets](verification/provenance.md) | Allocation sources, displacements and alignment |
| [Symbolic bounds and calls](verification/calls.md) | Solver evidence, caller replay, page bounds and global state |
| [Control flow and recursion](verification/loops.md) | Guards, induction, normal returns and epochs |
| [Static storage and views](verification/storage.md) | Storage declarations, overlays and projections |
| [Frames and bulk operations](verification/frames.md) | Variable-length storage, dynamic frames and correlated byte counts |
| [Dynamic allocations](verification/allocations.md) | Cursors, records, pinned prefixes, constructors and releases |

### Function contracts

From the image repository root, run
`waz build --verify-memory memory.json --contracts tests/wat/contracts.json`.
The optional file contains a JSON array of assertions. For example,

```json
[
  { "function": "$ioEnsure", "requires": [{ "param": 0, "min": 1, "max": 2 }] },
  { "function": "$mmFits", "ensures": { "max": 1 } },
  { "function": "$inEnsure", "pages": [{ "memory": 1, "min": 1 }] }
]
```

Use a unique reachable function name. Indices start at zero. Each
`requires` range must hold for all incoming values of the selected i32
parameter. `ensures` checks a single i32 return value. Bounds are inclusive
and default to the full unsigned i32 range. `pages` checks minimum 64 KiB
page counts on normal return. These assertions never supply assumptions.
An unknown function, invalid contract or unproved assertion fails the build.

[All guides](README.md)
