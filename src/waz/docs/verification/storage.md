# Static storage and views

## Static storage in Waz

Waz declares typed arrays and access functions during comptime. A WAT
fragment uses ordinary global references, calls and numeric offsets.
The following declarations target the imported WAT module `math`.

```zig
const std = @import("std");
const wat = std.wat;
const math = @import("math");

comptime {
    wat.array(math, "$row", "$work", 256, "f32", 8);
    wat.access(math, "$sample", "$row", "f32.load", "$work", 4);
}
```

The array arguments identify its module, symbol, memory, byte address,
scalar type and element count. Use `"0"` for the default memory. The
access function selects a memory instruction, its memory, an extra byte
displacement and an optional SIMD lane. Its first argument is a byte
index. Stores and lane operations also take the value operand.

For a static array, the displacement can be negative when the resulting
Wasm offset fits an unsigned 32-bit integer. For example, a one-based
table of 16-byte records at address 256 can use displacement `-16`
and byte indices starting at 16. The emitted offset is 240. Index zero
remains outside the table, and a field cannot straddle records.
Relative and parallel projections require nonnegative displacements.

```wat
(func $zero
  (memory.fill $work (global.get $row) (i32.const 0) (i32.const 32)))
(func $next (param $byteIndex i32) (result f32)
  (call $sample (local.get $byteIndex)))
```

Waz emits standard WAT globals and functions for module assembly.
The IR carries storage identities separately. The native linker resolves
imports, checks placement and folds the global or direct call into
a constant or memory instruction. In this example the load has offset
260. Independent arrays in the same memory must be disjoint, naturally
aligned and within the memory maximum. No runtime allocation is emitted.
Each invocation on the instance shares the same bytes.

For an indexed bulk operation, keep the array base in the address
expression even when it is linked at zero. For example,
`(i32.add (local.get $index) (global.get $row))` retains the array's
identity in the IR. If the linked constant is zero, the emitter omits
the constant and the addition.

The report records the layout in `static_objects`. A source with an
`object` index refers to this table. To certify a use, the verifier
checks the memory identity and the full effective byte interval against
that object. A loop of constant pointer steps can preserve the object
identity even if the distance from its base has widened. The verifier
still needs an independent bound for the complete access interval.
Linear memory backing is a separate obligation, since an
array may be placed above the initial page count.

When an unsigned sum wraps, the result is smaller than both operands. A lower bound on
the observed pointer can therefore rule out carry if it reaches either
operand's upper bound. The verifier transports this bound across copies,
joins and matching call edges and discards it at arithmetic operations.

A raw integer with the same value supplies no identity. A second user
of the array, a dynamic allocator or a raw address could still alias it.
Object bounds do not establish exclusive access.

## Views of shared static storage

Use `wat.view` for an offset relative to a scalar array or another
scalar view. The parent can be imported. The linker checks each view
against its immediate parent and checks element alignment at the
absolute address. A record array cannot serve as a parent.

```zig
comptime {
    wat.array(math, "$scratch", "$work", 256, "i8", 128);
    wat.view(math, "$values", "$scratch", 0, "i32", 8);
    wat.view(math, "$flags", "$scratch", 32, "i8", 32);
    wat.view(math, "$status", "$flags", 8, "i32", 2);
    wat.view(math, "$rows", "$scratch", 16, "i32", 4, 4);
}
```

The layout packs two adjacent arrays into the first 64 bytes. The rows
occupy bytes 16 through 79 relative to the owner and overlap both arrays.
The status words cover bytes 40 through 47 of the scratch array.
The report records the root array index in each view's `backing` field.
Loads and stores must stay within their chosen view and respect its
record shape. The compiler compares physical ranges when deciding
whether two accesses may alias. Declaring a view neither ends another
view's lifetime nor proves that two users take turns. The declaration
adds no runtime allocation or pointer arithmetic.

Use `wat.project` to index a parallel view with a pointer into another
view of the same backing allocation.

```zig
comptime {
    wat.array(math, "$pair", "$work", 256, "i8", 64);
    wat.view(math, "$left", "$pair", 0, "i32", 8);
    wat.view(math, "$right", "$pair", 32, "i32", 8);
    wat.project(math, "$readRight", "$right", "i32.load", "$work", 0, "$left");
}
```

The last argument before an optional SIMD lane names the origin. The
linker subtracts its address from the target address and adds the field
offset. Here the load has an immediate offset of 32. The operand must
derive from `$left` on every incoming path, and the entire load must
fit in `$right` and its record. A raw integer at the same address
cannot establish the origin. A projection between different bases
also requires an index inside the source view. When the views start
at the same address, a stable cursor can index the target layout
directly. Ordinary uses of that cursor retain their original bounds.
This proves neither mutual exclusion nor a change of ownership.

Use `wat.window` when a cursor starts at the writable suffix of a
buffer and a reader can look back into the prefix. The byte offset
must be positive and the suffix must end exactly at the parent's end.
Both spans are flat arrays. The following declarations keep a separate
view for updating the prefix.

```zig
comptime {
    wat.array(math, "$ring", "$work", 256, "i8", 128);
    wat.view(math, "$prefix", "$ring", 0, "i8", 32);
    wat.window(math, "$output", "$ring", 32, "i8", 96);
}
```

A read through `$output` may cross the split only if the verifier
recovers that cursor along every path and proves the complete range
inside `$ring`. The report records the immediate parent in
`read_window`. A store through the same cursor still needs to fit
the suffix. The rule does not extend to a view nested inside the
suffix or to an outer container. A one-past pointer can be used to
compute a start address by subtraction. It cannot be dereferenced.
A checked distance can use a different expression on each incoming
edge. For a cursor `p` and distance `d`, the verifier uses
`d <= p - floor` only after proving `floor <= p` and checking that
`floor` lies inside the permitted span. Every predecessor must justify
the bound for its own pair of SSA values. The report retains the
original numeric interval when a separate relational proof establishes
containment. These proofs do not establish whether the prefix contains
initialized data.

For a shared function or a join, the verifier can follow the SSA
address backwards. It charges the access width, instruction offset,
folded displacements and bounded induction travel to each possible
base separately. Every incoming branch must satisfy the demand. When
following a returned pointer into a helper, the analysis binds its
parameters to the arguments of that invocation. An access inside a
shared helper still has to hold for every caller.

An address can refer to the cursor at the start of the previous
iteration. The verifier must show that the access guard is false on
entry and that substituting the next iteration's address on the back
edge recovers the current cursor exactly. For a nested loop with a
unit-step counter, the verifier uses the counter's zero value at exit
to cancel the cursor's movement. This equality uses wrapping i32
arithmetic. The original cursor and all further displacements still
need independent bounds in the same object.

When a pointer can also carry a sentinel, the verifier follows exact
value transfers through joins, selections, parameters and returns.
It can discard an incoming constant only if the operand range at the
access excludes that value before the instruction offset is applied.
Each remaining alternative must name a typed object that covers the
whole access. A numeric literal matching an object's address does not
identify the object. Arithmetic and unknown sources stop this analysis.

If joining all arguments loses precision, the verifier checks the
access separately at each call. It evaluates the index and stride
with the arguments that supplied the base. For example, callers can
pass a two-element array with index 1 and a longer array with index
15. The proof must cover both pairs. A single out-of-range pair or
an external caller rules out this specialization. At the analysis
limit the verifier falls back to the existing interval for the value.

After an indexed addition, the absolute address interval can prove
the bounds only when
the base traces back to an undisplaced array symbol and the index cannot
wrap below it. An unresolved input, unknown loop travel, or exhausted
analysis budget leaves this proof unavailable. A single object is
reported in `static_extent`. When several objects are possible,
`static_alternatives` lists their sorted indices. The space between
these objects is never part of the certified range. Both forms still
require an independent proof of linear memory backing.

For an expression such as `(base + i) - 4`, the verifier carries the
subtraction back through the SSA graph. Each path must supply the
four bytes from the minimum index or an existing displacement inside
its own array. A load's immediate offset cannot make up a shortfall.
The maximum index, access width and record alignment still constrain
the other end of the transfer.

For `memory.copy`, `memory.fill` and `memory.init`, a private helper
can take an array address and a byte count together. The verifier
binds both to the same invocation, even in a straight-line helper.
Each call reaching the access must fit its own array. A copy needs this
check separately for its source and destination. The report keeps the
maximum width across calls, which still applies to record boundaries.

A branch can exclude an invocation only when its numeric solution
rules out every path to the access. For a chain of private helpers,
the verifier checks the forwarding call in each caller's own control
flow graph with the arguments bound by its parent. This also covers a
guard several calls before a straight-line load. An unknown condition
keeps both edges. At least one reachable binding must supply an allocation.

A cursor can start in a table or in a suffix of that table. For a
non-wrapping advance, the verifier keeps each starting symbol and checks
the upper endpoint against every possible view. For subtraction, the
result must also stay above or at every candidate base. Field positions
are relative to the corresponding view, including after a loop backedge.

[Verification guides](../memory.md#verification-guides) · [All guides](../README.md)
