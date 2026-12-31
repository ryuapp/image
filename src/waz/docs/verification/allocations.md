# Dynamic allocations

## Persistent cursors

A pair of private words can represent the unused part of an array.
`proof_window_cursor.zig` starts from a typed initializer and checks
every assignment to either word. Resetting the pointer to its original
base restores the room for a new count. Clearing the count is always
safe. Advancing the pointer requires a matching subtraction from the
same count, by a value no greater than that count. Only non-trapping
local operations may intervene. A transfer must use the current values
and cannot exceed the remaining length. The separate physical bounds
obligation still applies when the backing memory grows on demand.

## Fixed-size records

An array element can be a record of contiguous scalars. For example,
`wat.array(math, "$rows", "$work", 256, "i32", 100, 8)` declares 100 records of 32 bytes each, aligned to four bytes. The last argument gives the number of scalars per record. Views support the same record shape.
There is no padding between records.

The verifier checks that each field access fits in one record. It uses the
effective byte interval relative to the array base or the possible low
six address bits inferred from SSA. Every
possible start must leave room for the entire access. This can prove a
field access across a range of indices without assuming that an index
identifies a currently occupied slot. Reuse of a slot and exclusive
access require separate reasoning.

A bulk transfer may also span a sequence of complete records. Its
start and length must be exact, and both ends must fall on record
boundaries within the array. A maximum length alone is insufficient.

For other strides the report can include a `congruence` for the address
before the instruction offset. The greatest common divisor of the
coefficients in the affine address expression gives the stride. When it
does not divide 2^32 the verifier requires a single possible lift before
using the residue. If the address is known modulo `m`, the verifier can
divide each record into cells of size `gcd(m, record_bytes)`. A field
contained in one such cell stays inside its record. For example, a
four-byte field aligned relative to a twenty-byte record fits even when
the low six bits do not identify its exact position in that record.
This check also applies with `m = 64` for every possible low-bit value.
It does not prove that the record itself is inside the array.
The verifier follows a returned pointer through all reachable return
edges and checks the field position relative to the array base.

For static arrays the verifier can also follow the address backward
through block parameters, selections and direct callers. It tracks an
interval of possible field offsets modulo the record size. Adding a
bounded displacement shifts the start by its minimum. Subtracting it
shifts the start back by its maximum. Both operations widen the interval
by the difference between those bounds. At each array origin the entire
interval plus the access width must fit in one record. An exact residue
shifts the interval without widening it.
A scaled displacement preserves the field position if its
scale is divisible by the record size and the product fits in a word.
The verifier checks pointer additions for overflow and requires
subtractions to stay within the object.

For a fixed-width access through several possible arrays, each symbolic
path supplies its own upper bound on the byte displacement. If the sum
cannot wrap, intersect the resulting address interval with the possible
ranges and low bits at the access. The last possible start plus the
instruction offset and width must fit in the original array. This cannot
turn an integer address into an allocation or switch the origin to an
adjacent array. Variable-length transfers keep their separate length
proof because the address and length may vary together.

When a helper returns an index, Waz replays the scalar expression
with the arguments of the same call that supplied the array. For an
unchanged parameter it follows single-predecessor edges and uses the
comparisons required by each edge. A true AND or a false OR constrains
both operands. A true OR alone cannot constrain either one. The gap
between the compared values is computed before replacing either
operand by a bound. This preserves alignment when the caller supplies
a more precise length. All possible return values still contribute.

These checks also preserve a lower bound when a loop join loses the
minimum address. Every initial pointer has to start in a candidate
array, and every update must preserve its lower bound. An unsigned
upper guard after a wrapping addition is insufficient. At a site with
an existing linear memory proof the declared maximum memory size can
bound the exclusive end. This keeps address and length correlated for
bulk operations and supplies no evidence about the origin by itself.

When a call checks an element count, a subsequent addition in the
same block may use a byte step calculated before that call. The
verifier traces the step and the checked argument together along
every incoming edge. It applies the return bound only to matching
affine expressions whose scaled maximum fits in a word. A different
count on one branch or an unresolved recurrence prevents that inference.

The worklist merges identical demands, including the field interval.
A loop that changes the offset must satisfy every reachable position.
Every incoming path must be accounted for and the search must reach a
linked array symbol. A matching integer literal, an external argument
or an exhausted worklist budget leaves this proof unavailable. The
effective byte interval and linear memory backing still need independent
proofs.

## Patching a committed prefix

A producer can keep a pointer to a field, advance its private write
cursor, append a payload and then fill in the length. A
`retained_prefix` witness links that later access to the earlier
`owner_site` in the same function. The owner must already have a
checked fixed view and a bounded offset from its base. The later
access must fit that view for every initial offset. Its `start` and
`end` describe the resulting half-open interval in the original view.

The verifier walks the control flow backwards from the patch. Each
path must carry the original pointer through SSA copies and publish
a cursor at least as far as the end of the patch, without unsigned
wrap. The witness lists the instruction indices of those publications.
A write to the cursor before publication or an intervening allocator
rewind invalidates the proof. After publication a nested call can
advance the cursor if every update adds a nonwrapping displacement
to the current value. The analysis follows transitive calls and
checks for stale reads between the read and the update.

The cursor update can use a separate snapshot of the same position.
The verifier compares both values on each common incoming edge and
matches pure integer expressions within the same execution of a block.
Two reads of a private global must have no intervening write or call
that could alter it. Equal values establish only the numeric bound.
The later patch borrows from the original member's address producers,
including any escapes from that member.

This proves access to the saved prefix only. The cursor now describes
a different position, so the witness cannot establish separation
from a projection through the current cursor.

## Pinned prefixes of dynamic arenas

A private byte length can describe a live allocation across separate
calls. The verifier requires an initially empty length and checks every
write to the length, base, cursor and floor. In one basic block the owner
must clear the length before resetting the cursor, allocate the requested
span, save a cursor covering the allocation, and only then publish the
length. Every rewind must enforce the same lower bound. Failure before
publication gives no access through the length.

An arena can start after an area of fixed storage. A constant base must
match the cursor computed from the reset and any intervening fixed-size
reservations, including alignment padding. A variable-size reservation
makes that position unknown. The allocation can still use a separate
private global that captures its return value. In either case the published
length must be the SSA value passed to that allocation. Reaching the same
length check with a different base does not authorize the view.

A helper can check a widened relative position plus a constant byte count
against this length before narrowing to memory32 and adding the base.
The wide operations must themselves be free of overflow. For a stride
of `2^k`, an unsigned check of `index < (length >> k)` also proves that
a complete record fits at `base + (index << k)`. This excludes partial
records and padding.

For a private sequence of checked appends, `appended_record` gives the
base and limit global indices, the byte stride and an index into
`reservation_sources`. Every caller must start with an empty sequence
or continue the same sequence through earlier appends. Each successful
append reserves one stride at the old limit and publishes the exact
end. A scan starts at the base, tests equality with the limit and
advances by one stride on every backedge. Each read on the unequal
branch must fit inside that record. Changing either cursor between
calls or replacing the backing storage breaks this inference.

The verifier also propagates the arithmetic bound through calls. When
`base + length` fits in a memory32 word, a returned position `p` satisfies
`base <= p` and `p + width <= base + length`. Subtracting that endpoint
from the same limit then gives a bounded remaining length. The fact is
tied to the values observed at the call. Replacing a global does not
transfer the relation to its new value. This calculation alone does not
identify a live allocation.

The reset value is a lower bound on all addresses derived this way.
It can separate a dynamic view from a fixed array below the arena even
if the exact start of the allocation varies between calls. The verifier
propagates the remaining view size along SSA edges, across parameters
and return values, and through constant byte offsets. At a join the
smallest incoming guarantee wins. Republishing the prefix expires old
views, including across calls and on loop backedges. The report records
the allocation site in `pinned_source` only after convergence.

The proof establishes that a range is live within the original request.
It does not imply exclusive access, initialization, or the freshness of
a particular rewind mark.

## Allocation calls and forwarding constructors

For a live bump allocation, `birth` identifies the private cursor and
the call path from its publication out through forwarding constructors.
Each constructor must forward one allocation of the requested size.
An initializer and its caller can observe the same bytes, so neither
equal paths nor a path and its prefix establish separation. Two paths
that diverge at a call on the same cursor describe separate advances
while both reservations are live. A rewind may reuse their addresses.

For a bulk operation on the original allocation result, its count may
be the very same SSA value as the request within one basic block. The
proof still checks lifetime and requires no displacement. Matching
numeric ranges alone are insufficient. When a call passes arguments
through as results, the verifier maps each result to the argument
returned along every reachable normal exit. The result order may differ
from the input order. The lifetime check still includes the call.

A global read captures the slot at that instruction. The backward
search follows stores on incoming CFG edges, including loop backedges,
and normal returns from callees that can update the slot. It checks
the epoch from each publication through to the original access, even
when a local retains a copy across a later write. Reaching an external
entry without finding a store leaves the demand unresolved. Neither
the slot's initial integer nor the set of possible writers proves that
the allocation is live.

`pairs_separated_by_birth_while_live` counts the extra pairs proved
by divergent paths after checking pinned allocations. It is a subset
of `additional_pairs_separate_while_live`. These pairs do not increase
the count of permanently disjoint addresses. Both operands of a single
copy are evaluated together, so the same argument can prove that copy
disjoint. This does not imply exclusive use within an allocation.

## Dynamic storage

`allocations` counts recognized call sites, including wrappers. A site with
`live_allocation` fits a tracked extent. The pass also recognizes an
inlined append when a local captures a private cursor, the cursor advances
by a positive constant without wrapping, and a checked reservation of the
new end returns normally. Only the captured local receives this new extent.
It uses the lifetime epoch after publication.

For initialization before publication, the verifier checks that the
reserved base equals the current private cursor, either by expression
identity or a dominating equality. The next cursor must be that base
plus the exact reserved constant length. Only direct accesses within
the straight-line initialization sequence receive this evidence. No
borrow from that sequence escapes through a local or stored pointer.
Neither form of inline append adds a call to `allocations`.

A tracked extent
can survive bounded pointer additions and direct calls with known effects.
The pass carries a dynamic extent into a function when all callers agree
on an expression over arguments and constants. It can carry an extent back
to the caller when all normal exits agree on such an expression.
Globals can carry an extent linked to a parameter or another global
when every incoming edge agrees. Overwriting a length does not change
the original allocation size. A potential cursor rewind
invalidates borrows in the affected memory, including through nested calls
and loop backedges. Unknown imports invalidate all borrows. Memory indices
share 64 invalidation buckets, so collisions may discard unrelated facts.
Physical page bounds may still hold after a rewind.

For a bulk transfer within one basic block, the verifier subtracts
the displacement and the transferred byte count from the original
allocation request. Identical SSA terms cancel. Reads of a mutable
global can cancel only while their value is stable across intervening
writes and calls. The maximum remaining space plus the maximum demand
must fit in a memory32 address. This last check distinguishes a genuine
prefix of a combined allocation from a sum that may have wrapped.

An indexed access can also take the form
`base + ((row + skip) * columns + column) * stride + displacement`.
The verifier normalizes the address in the memory32 residue ring. It
checks that the complete byte count fits in a word before using the
expression as an offset. The row bound includes any additional rows
and the column bound includes every record occupied by the access.
In particular, `i < n - k` leaves at least `k + 1` elements only if
`n >= k`. No unit increment is required. The initial value and every
backedge must establish the same inequalities.

An unsigned comparison can leave more space than the operator alone
implies. For each edge Waz uses the two operands as they were compared.
If their lowest `k` bits are known, the gap from the smaller to the
larger operand has a known residue modulo `2^k`. A strict comparison
with residue zero guarantees at least one whole period. A non-strict
comparison allows zero. Waz also computes possible differences from the
two sets of residues modulo 64. For example, if `i` is a multiple of
eight and `n` is congruent to six or seven modulo eight, `i <= n`
leaves at least six elements. An increment or decrement in the guard
contributes to this gap only when its arithmetic cannot wrap. The
initial iteration and all incoming edges still require separate proofs.

An unsigned clamp can also supply the space for a multi-element
access. For `j = min_u(i, n - d)`, Waz checks that the minuend is the
original count, the maximum of `d` is at most the minimum of `n`,
and the minimum of `d` covers the required width `w`. This proves
`j + w <= n - d + w <= n` without assuming a fixed tail length.
The same argument applies to `j = n - d` directly. A signed minimum
does not give this unsigned inequality.

Both dimensions travel together to each reaching reservation. If each
path proves a non-wrapping reservation in the correct memory, the frame
also establishes physical backing for a fixed-width access. The largest
of the reservation ceilings then bounds the end. A change to the frame
or its anchor, an unmatched dimension, or an unchecked caller prevents
this proof. A bound on the number of pages alone cannot establish an
individual allocation.

An indexed walk can also advance one pointer per row and reset a
column counter for each row. For nested post-tested loops Waz checks
the two zero initializers and the exact increments on the backedges.
It substitutes the address at both headers and requires the column
stride times the column count to equal the row advance on every path.
The highest byte of each access must fit within one element. The
product of both counts and the stride must fit in memory32 and match
the actual reservation. Each count must be positive on every path to
the access. A completed division by a multiple of a count can establish
this even when its numeric interval includes zero.

The two counts can be separate results of one private call. Waz keeps
their SSA identities in the block where the storage was reserved.
These local expressions cannot escape into a function summary.
A changed stride, another entry into a loop, a reservation that
replaces the frame or a cursor rewind invalidates the proof.

For transfers from a flexible frame, the verifier also follows the
sum of displacement and length back through block arguments and
private call sites. It substitutes both operands on the same edge.
Each reachable path must lead to a matching constructor for the
same anchor, with enough room for the entire transfer. A replacement,
rewind or anchor change invalidates the old frame. The verifier bounds
the unsigned sum independently before comparing affine expressions,
so equal wrapped values cannot establish containment.

When a helper can replace a flexible frame, the verifier walks its
normal returns back to the latest construction on each path. A path
without a construction resumes before the same call. The lower bound
on the reserved size can use arguments from that chain of calls.
For a conditional constructor the walk also checks reachability at
the matched call, including when the constructor returns the base
as one of several results.
An opaque reservation, a possible rewind or a replacement after the
address was captured prevents reuse of the earlier frame.

During this search a later checked range in the same memory may
coexist with the frame. Its upper endpoint must be at or below the
frame base, or its lower endpoint must be at or above the end of the
entire original reservation, including any prefix. The walk carries
the tightest upper limit for that end along each path through branches
and nested calls. A gap between the individual accesses is insufficient.

An exact copy of the frame base can reach a reservation through an
earlier write to a private global in the same block. An affine helper
must forward one unscaled base with zero displacement. The verifier
checks for changes since the original typed read, including changes
before the copy was saved. Numeric equality alone cannot identify the
frame.

The backward extent analysis in `proof_cursor.zig` keeps matching
caller frames across nested returns and writes to globals. A helper
called with two different allocations therefore returns to the arguments
of the invocation under analysis. The worklist shares identical caller
chains. A repeated call edge widens the outer context to all possible
callers. Intervening calls and writes still contribute their lifetime
effects, including a reset before the pointer is published.

If a function saves a private cursor on entry or later and restores
only its own saved marks, it can preserve the caller's live extents.
Both inference and the cursor report use the same backward SSA walk
in `proof_cursor_prefix.zig`. It checks every incoming definition of
the mark, including loop backedges. A fixed point over normal returns
allows recursive helpers to preserve their callers' prefixes. A memory
retains its rewind effect if any of its cursors can revoke an incoming
extent. A local restore still ends the lifetime of later allocations.

At function depth the verifier also snapshots live local
borrows when a private cursor is saved. Only unchanged locals can retain
their original extent after the matching restore. A write to the mark
or an intervening invalidation prevents recovery. Borrows issued after
the snapshot expire normally. Reversing
a pointer addition with the same immutable displacement can recover
the previous extent only while its allocation epoch is current.

The report includes unsigned address and width upper bounds, static
offsets and guaranteed page counts. A query can combine path conditions,
dynamic range checks and page alignment. Allocation queries add the
individual pointer displacements in 64 bits before comparing the result
with the extent. Address expressions are limited to 25 nodes.

For a physical access, the solver can use page minima associated with
the possible values of a global, parameter or return. It can also use
the span of an original SSA operand even if arithmetic on the address
lost the span of the result. Both constraints are memory-specific.

For an unproven access without a primary query, `query_skip` records
whether the address or width expression was missing, a limit was hit,
or no relation was selected (`no_relation`). Caller and independent
queries have separate identifiers. A skipped query proves nothing.

An upper bound on an unsigned maximum or bitwise OR constrains both
operands. A lower bound on an unsigned minimum or bitwise AND does
the same. For the opposite direction on a minimum or maximum, a
single operand must supply the result when the other operand falls
strictly outside the allowed interval. Equality at the boundary still
leaves both choices possible. These rules refine numeric bounds only.

For `q <= floor(n / d)` and `k <= d` in unsigned arithmetic, the
product `q * k` fits in `n` on every normal exit from the division.
The verifier follows minima and masks on both operands so that
clamping a row count preserves the bound on the total byte count.

For unsigned integers with `a <= d` and `r < d`, the quotient
`(a*b + r) / d` is at most `b`. Wrapping multiplication or addition
can only decrease this upper bound. This includes rounding with
`r = d >> 1` or `r = d - 1` when the divisor is nonzero.

For `q = (x + r) / d` this gives `q <= x`. When a helper returns a
value bounded by one of its arguments, the dataflow pass records that
SSA operand at the call. To bound `x - q` it follows both operands
through the same incoming edges and checks that the dividend is still
the same value. A backedge or ambiguous predecessor stops this trace.

Unsigned quotient bounds include all possible remainders. For example,
`x / 10 < 100` implies `x <= 999`. The analysis widens the inverse
calculation to 64 bits. On paths that continue after `i32.rem_u`, the
remainder is strictly below the divisor because a zero divisor traps.
For a nonliteral divisor, the solver sees a bounded variable shared by
uses of the same result. This can lose precision but keeps variable
division out of the solver's bit-vector circuits.

For `clz`, `ctz` and `popcnt`, the interval analysis uses the operand's
range and guaranteed low zero bits. For 64-bit operands the upper
word remains unknown. A nonzero low word fixes the trailing zero
count independently of those high bits.

A separate backward pass tracks whether the whole operand is nonzero.
It follows block arguments on every reachable predecessor, including
loop entries and back edges. A test must refer to the exact SSA value
passed on that edge. A nonzero 64-bit operand bounds `ctz` and `clz`
by 63 and `popcnt` from below by one. It cannot exclude zero after
truncation to 32 bits. Unknown definitions and exhausted worklists
leave the ordinary interval unchanged.

The pass distributes up to 4,096 distinct queries round-robin across up
to four concurrent Z3 processes. Each query starts with a limit of
300,000 solver units. Only inconclusive queries are retried, with
1,500,000 units in fresh batches followed by a final attempt for any
inconclusive results. Up to 16 initial inconclusive results go straight
to the final attempt. For at most 64 remaining queries the final attempt
resets the solver between queries and uses the bit-vector tactic directly
to avoid dependence on preceding solver state. These isolated attempts
use 6,000,000 units and a 2.5-second timeout. Other attempts have a
one-second timeout. The SMT script
labels each attempt with the original query index. Only an unsatisfiable
query counts as a proof. `solver_retries` counts second attempts and
`solver_unknown` counts unresolved queries, which can be shared by
multiple sites. Missing solver executables and invalid solver output fail
the requested check.

Unproven sites do not fail a build. This analysis does not establish
disjointness of independent allocators, general memory safety or termination.
Requesting a verification report does not change the generated code.

[Verification guides](../memory.md#verification-guides) · [All guides](../README.md)
