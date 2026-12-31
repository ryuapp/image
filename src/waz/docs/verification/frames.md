# Frames and bulk operations

## Variable-length frames

```zig
wat.array(math, "$header", "0", 256, "i8", 16);
wat.global(math, "$base").setInitializer(wat.global(math, "$header"));
wat.flex(math, "$tail", "$base");
```

A fixed array or view can also be the prefix. For example,
`wat.flex(math, "$payload", "$header");` gives `$payload` the absolute
end address of `$header`. It adds no static bytes and does not extend
the header. The linker retains the prefix identity even when two
overlaid headers end at the same address.

A `fixed_tail` witness records the prefix, the checked reservation,
the request and the instruction producing the transfer's reference.
The transfer must use a new reference to the same member after the
reservation, in the same basic block. When that reference cannot
escape, the verifier can also bound its lifetime by the invocation.
Publishing the reference prevents this inference. A replacing reservation
or a cursor reset invalidates it. The analysis subtracts the transfer's
offset and length from the request, substituting all three operands on
each incoming edge together. The remaining constant must fit without
carry when added to the maximum demand. This last check prevents a
shortage of one byte from being interpreted as a large positive surplus.

The private mutable global `$base` starts at the header. Its initializer
determines the displacement of `$tail`. The generated immutable global
contains 16 in this example. The tail contributes zero static bytes.
Ordinary WAT can reserve the additional storage with a checked grow.

```wat
(call $reserveRange
  (i32.add (global.get $base) (global.get $tail))
  (local.get $bytes))
```

The verifier follows the actual request through the control flow graph
and private callers. A transfer needs a matching request on every path.
A change to a length source, a replacement or a rewind can end the proof.
Equal numeric ranges alone do not identify the request.

For a helper that returns a frame pointer, the verifier follows the
selected result through all normal exits and block arguments. It checks
the reservation against the actual size argument from that call. Code
before construction can change the base. The returned pointer is valid
only if the base and reservation survive until the transfer in the caller.

A frame can also hold consecutive equal-sized buffers. When a checked
reservation for the last buffer uses the same SSA value as every step
from a stable frame base, the verifier checks each addition for carry
and matches the transfer to a particular boundary and length. The
`flex_extents` entry records the zero-based `slot` and total `slots`.
This establishes placement for that access. It does not establish that
all other users of the frame have stopped accessing it.

A caller can reserve an array at a variable displacement from a typed
frame and pass its start and element count to a private function.
The verifier follows both arguments together through every incoming
edge to the reservation. It checks that the start belongs to the same
frame, the displacement cannot wrap, and the request is exactly the
count times the record stride. The `stride` in `flex_extents` describes
this array. Its placement can overlay the frame prefix and does not
grant exclusive access to those bytes.

For an indexed access, the instruction offset and width must fit one
record and every incoming path must put the index below the count.
For a pointer advanced alongside a loop counter, the verifier instead
substitutes both operands through the CFG to establish that subtracting
the scaled counter always recovers the original base. It checks the
unsigned count and scale separately from this modular identity. A
replaced frame, a cursor rewind or an unverified caller prevents the
proof.

For a fixed-width access through a derived pointer, the verifier adds
the instruction offset, access width and all pointer displacements.
Every path back to the base read must lead to a checked construction
covering that demand. Replacing storage, rewinding the cursor or
changing the base between the read and the access invalidates the
witness, even when the new request has exactly the same size.

A flexible member can also follow a fixed prefix at offset zero from
a movable base. The displacement comes from the size of the prefix.

```zig
wat.relative(math, "$header", "$base", 0, "i32", 16);
wat.flex(math, "$tail", "$header");
```

A bulk operation can use `global.get $tail` as its length when writing
or reading the whole header at `$base`. The linker preserves the edge
to the header declaration. The verifier follows the length operand in
SSA and checks the actual address, the reservation on every incoming
path and the lifetime of that base. An unrelated integer with the same
value carries no header identity.

A checked reservation may also start at a bounded displacement from a
stable frame anchor. The transfer must use the reserved start. The
verifier checks that the displacement cannot wrap and derives the
unused suffix from the two SSA lengths. It accepts that difference
only when adding it back to the transfer length cannot wrap either.
An intervening change to a global invalidates its snapshot. The
reservation supplies no evidence about the gap before its start.

The backward cursor analysis carries a signed displacement interval
through additions, subtractions, call arguments and returns. Subtracting
`[a, b]` decreases the minimum by `b` and the maximum by `a`. A negative
intermediate displacement can be compensated by an earlier positive
index. At the origin the minimum must be nonnegative and the maximum
including the access width and instruction offset must fit. The
instruction offset cannot compensate for an underflowing address.

For a loop with a closed translation of `[-back, ahead]`, the cursor
walk carries the lower demand back by `back` and extends the upper end
by `ahead`. It charges the translation once on each entry path. The
lifetime check still visits every reachable latch, including paths
that can rewind the allocation.

For a strided access in a flexible member, the verifier can follow
a checked end back to the SSA value used to reserve the frame. The
check must reject empty and wrapping spans and ends above the ceiling.
A zero initial index then fits a whole stride. On later iterations the
taken edge must bound the index by the count used to form the length,
with no overflow in the scaling. The last byte of the access must fit
the stride. The verifier also checks the lower bound from the typed
member and rejects paths that replace or rewind the reservation.

The cursor can also stay put on some paths. At the loop header its
displacement from the base lies between zero and `index * stride`.
The verifier checks that the cursor starts at the base, the index
advances by one on every backedge, and each path advances the cursor
by at most the stride. It traces the updates back to the same header
across branch joins. The count bound and the caller's reservation
must cover the largest possible displacement plus the access width.

For a cursor clamped at a branch join, `proof_capped.zig` traces
every incoming upper bound to the same last record in the caller's
array. This requires an unsigned comparison and a nonempty array.
The lower bound is independent. The cursor must originate at the
base and every addition on its way to the join must fit without
wrapping, including steps through a loop.

A pointer walk may instead use the exclusive end returned by a
checked extension at function entry. Every caller must supply a
start derived from the same frame. The verifier follows SSA arguments
through every reachable incoming edge, including row resets. Each
step must fit without carry at the allocation ceiling. A test of the
next pointer against the end covers at most the bytes in that step.
A later reservation can coexist with the walk only if every path
to it places its actual start at or beyond that same end. A rewind
or change of anchor invalidates the proof.

An indexed walk from a global anchor can pass a pointer to a helper.
The verifier carries the helper's byte demand back to the indexing
instruction. It proves the index bound and checks that scaling the
count by the stride cannot wrap. Bytes beyond the last full stride
must fit in the fixed headroom of the same frame. If the index can
equal the count, the entire access, including any displacement, must
fit in that headroom. The fixed part is counted only once.

The verifier substitutes actual arguments at each call to match the
byte product against the reservation. If the request is a sum, each
other addend consumes part of the unsigned arithmetic budget. A bound
at the consumer can cap the matched product only on paths that reach
that consumer. It cannot cap a different summand. A local crossing a
conditional needs one reaching definition. The anchor and any global
factors must remain unchanged through use, including writes through
aliases. A replacement reservation invalidates a captured pointer.

A helper may return without reserving storage. A branch that requires
one particular return component to be nonzero rules out exits that
supply a literal zero in that position at that invocation. Every other
reachable exit still needs a valid frame. An untested result or a test
of another component cannot supply that fact.

For bulk transfers, Waz can trace a pointer and a count to distinct
results of the same invocation. It checks each return against the
caller's count range before joining the possible objects. A count capped
by the unsigned minimum of a request and the remaining capacity fits
only if the subtraction cannot wrap and the pointer uses the same cursor.
A second global read can reuse a branch condition only while the value
is unchanged, including across calls and writes through aliases.

When callers provide both fixed and flexible members, each incoming
binding needs its own witness. Two values joined at a branch are equal
only if they agree on each corresponding incoming edge. The report
records these witnesses in `checked_views`. A fixed member on one path
does not establish disjointness for the other paths.

The placement analysis records both unsigned bounds at each global
read and write. It intersects observations of an unchanged base along
one path, then takes the union of the placements that reach a use.
The interval can cross a call boundary. A call that may replace the
base also contributes the possible replacement values. For example,
a zero initializer cannot reduce the minimum address after every
caller has published a higher base.

For nested loops, the verifier factors the checked byte length and
matches each factor with the stride used in an address term. Given
`rows * pitch`, a term `row * pitch` can consume the row dimension
when every incoming edge establishes `row < rows` and the length
product cannot wrap. The remaining terms and the entire access must
then fit one pitch. Repeating the argument handles inner dimensions.
A strict byte comparison covers a wider access only if the bounds or
the shared low bits of the operands establish enough space.

The factors must refer to the same values evaluated on entry. The
analysis follows block arguments through loops and checks all leaves.
It can also relate a divided index to a rounded-up extent when both
use the same divisor. If the division follows multiplication by the
stride, the verifier requires the index to be a multiple of the
divisor before moving the division across the multiplication. The
checked span still needs a live owner on every incoming call path.

For separation, a checked flexible member starts at its declared
offset and can extend up to the independent address bound of the
access. Its declared size of zero describes the layout only. A fixed
member ending at or before that offset is separate while both uses
share an unchanged private anchor. The verifier compares all incoming
alternatives, including fixed members, and leaves overlapping tails
unresolved.

A transfer may also start in one field and end at the boundary of
the enclosing prefix. The verifier rewrites the start and exclusive
end together on each incoming edge. Two selects share a choice only
when they use the same SSA condition. Losing that condition requires
checking both arms. Each selected field must fit its prefix and the
two endpoints must be ordered inside that prefix. Both base reads
must survive to the transfer, with a live reservation large enough
to rule out address wrap. A successful proof refers to the enclosing
prefix, since the transfer can extend beyond the starting field.

A constructor can initialize a fixed prefix before publishing its
base. In one straight-line block, the checked suffix address must
use the same SSA base and typed displacement as the initializer.
The verifier rules out carry before the addition and rejects a
replacement or rewind. A later store of the same base identifies
the layout only. It supplies no bounds and gives the initializer
no right to borrow the current value of the global.

For a transfer at the end of a sequence of variable-sized slots, the
verifier can recover the exact address and size passed to a checked
reservation. At a join it compares addresses on each incoming edge.
A conditional size can be used only on a matching branch while its
condition and size inputs remain unchanged. The reservation must
still belong to the same frame, and every displacement must fit
without wrapping. For the final addition to the base, an unsigned
comparison that keeps the sum at or above the unchanged base rules
out carry. The verifier follows the same sum on each incoming edge.
This rule covers only the requested trailing span.

## Arrays in a dynamically placed frame

Use a mutable i32 global for the base and declare the array's offset,
element type and count in Waz.

```zig
wat.relative(math, "$bias", "$base", 32, "f32", 8);
```

In WAT, `(i32.add (global.get $base) (global.get $bias))` computes
the first element's address. The second global is an immutable byte
offset. Declaring an offset neither reserves memory nor proves a bound.

An accessor can also put the array displacement in the instruction.

```zig
wat.access(math, "$readBias", "$bias", "f32.load", "0", 0);
```

Call it as `(call $readBias (i32.add (global.get $base) (local.get $byteIndex)))`.
The operand supplies the current frame address plus a byte index. Waz
emits an ordinary `f32.load offset=32`. The verifier checks the operand
against the declared anchor and includes the index, immediate and load
width in the required extent. An equally valued but unrelated global
does not establish that relationship.

The verifier follows control flow and callers back to a write of the
base and a reservation in the same memory. It requires a non-wrapping
endpoint, space for the entire array and room for the access in every
possible array. A write to the base or a possible rewind of the same
memory invalidates the reservation, including changes made in a callee.

A reservation can be conditional on the current memory size. For an
unsigned comparison between the end address and the capacity in bytes,
the verifier checks the capacity on one edge and a matching reservation
on the other. Both paths must reach the same join. The usable length is
the smaller of the two guarantees. The comparison requires a separate
proof that the end address cannot wrap.

A call before the reservation can replace a previously published base.
In that case the possible placements include both the incoming base and
the full range of replacement values. A call that can rewind the arena
still ends the proof. After the reservation any possible replacement
invalidates the view.

A local may hold the base across branches before the offset is added.
The verifier follows copies through joins and `select`, checking that
every path reads the same global and preserves it up to the access.
A literal with the same numeric address cannot stand in for that read.

The base write and the reservation can occur in different functions.
For example, a caller can publish a base and a callee can reserve the
frame before invoking a shared kernel. When several reservations reach
the kernel, the report retains each possible origin. Each bound call
uses the smallest capacity guaranteed on its own incoming paths. The
verifier pairs views with the reservations that reach that call. An
unbound caller must still cover all possibilities. A missing reservation
on any required path prevents this proof. For a computed endpoint, the minimum offset
determines the available space and the maximum offset must fit without
wrapping. A checked range starting at that endpoint can also establish
the prefix, even if the range itself is empty.

For a projected pointer passed as an argument, the analysis follows
each incoming call back to its projection. Every function on that
path must preserve the base and the allocation epoch, including any
calls it makes. An external argument or a possible reset leaves the
access unresolved. This extra restriction applies to absolute
pointers because they can outlive the frame in which they were formed.

When a helper returns a projected pointer, the verifier keeps the call
site with the byte demand through joins and loop edges. This pairs each
array offset with the index and stride supplied by the same invocation.
All normal returns must fit. Crossing a second return boundary can lose
the outer binding, in which case the verifier joins all callers again.
The same scalar analysis serves fixed arrays and relative views. It
cannot establish the lifetime of either one.

For a bulk transfer, each call binding also supplies the byte count
for both operands. The report still records the maximum width over all
calls. The proof must succeed separately for every binding.

A transfer can also start later and get shorter by the same amount.
Waz can trace a start at any position through the one-past address
and combine its displacement with the length in one SSA expression.
It checks the resulting byte range against each possible live view.
For example, moving the last `n - i` bytes from index `i` ends at `n`.
If the sum is known only modulo 2³², Waz excludes every residue above
the view length that the physical memory could hold. It publishes the
result only after separately proving the physical bound. A sum of
exactly 2³² cannot be distinguished from zero by its residue alone.

The report identifies the arrays in
`relative_views` and lists their indices per access in `relative_extents`.
Different indices alone do not establish that two arrays are disjoint.
For each verified placement, `relative_anchor` gives inclusive bounds on
the base over every reaching publication. Across instructions each view
can cover bytes from its lowest possible start to its highest possible
exclusive end. The spatial check intersects these intervals with the
numeric access bounds, keeping gaps between alternatives. It never
assumes that a mutable global has the same value at two different sites.

A loop can advance an offset before adding the base or advance the
resulting pointer. In both cases the verifier works back from the
instruction's displacement and width. For each induction variable it
charges the maximum distance traveled on all completed iterations once,
at loop entry. An offset may come from several callers. Each possible
array must cover the full demand. For a pointer computed in a different
block, this analysis also requires the base and allocation epoch to
remain stable throughout the enclosing function. An unknown step or
a missing bound can leave an access unproved.

## Correlated bulk ranges

For a bulk operation, the start and length may depend on the same SSA
value. For example, a transfer starting at `base + i` with length
`capacity - i` can end at `base + capacity` even when the independent
maxima would exceed the allocation. The verifier combines the affine
expressions and uses the independent bounds to select the highest possible
lift modulo 2^32. The exclusive end can exceed the address space, so it
is kept in wide arithmetic. Any instruction offset is added separately.

For an unsigned guard `L <= R`, the verifier can add the nonnegative
slack `R - L` to the endpoint. This cancels shared terms even when they
contain a wrapped subtraction. Each lift includes the largest possible
slack, so a carry cannot disappear from the bound.

When comparing a transfer with its allocation, a preceding call in the
same block can narrow the upper bound of a spare term. Its bound must
hold on every normal return and apply to the same SSA value. Separate
reads of a global count as one snapshot only if no intervening write
or call can change the slot through any alias.

The report includes `end_bound` only when that upper bound is tighter.
The bound can establish separation or containment. Allocation identity,
liveness and any record boundary must still be checked independently.

A loop can advance two cursors by different amounts. Suppose the
guard proves `p < limit` and the step consumes
`n = min(cap, limit - p)` with a positive unsigned cap. The verifier
bounds the distance from the initial read cursor by the available
input. If the other cursor advances by `a*n + b` for nonnegative
constants, each step advances it by at most `(a+b)*n`. This gives a
bound on total output even when the final iteration is short.
`proof_chunk.zig` checks both origins, the entry and back edges,
the actual operands and the absence of address wrap. It only uses
the bound for accesses contained in the current step.

For a post-tested loop, the first index can equal the limit even
when every back edge requires a strict inequality. The weaker bound
`index <= limit` still excludes subtraction underflow. For a length
such as `min(cap, limit - index)`, the verifier bounds the endpoint
with each operand separately, using that operand's own possible carry.
After cancellation a subset of a nonnegative sum can reuse its upper
bound. Each term must fit a distinct current value of a tracked global.

[Verification guides](../memory.md#verification-guides) · [All guides](../README.md)
