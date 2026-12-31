# Control flow and recursion

The analysis tracks selected i32 operations, local assignments and unsigned
guards, as well as selected signed comparisons and variable shifts with
masked shift counts. A repeated read can use equality, truth and unsigned
comparison guards while it still denotes the same immutable expression.
Excluding a known endpoint can eliminate entire disjoint writer or
return ranges. The verifier intersects the read with the hull of the
remaining ranges and never treats an empty set as evidence of safety.
The narrowing applies to the read, so a temporary branch assumption
cannot change the stored value on another edge. Branch joins keep only
facts common to the incoming paths.
Alignment and known low bits follow from address arithmetic, never a
load or store hint. Selected i64 operations preserve their low 32 bits
through projection. If an unsigned i64 value is bounded above by a
zero-extended i32, its low word inherits the upper bound. The reverse
implication is not assumed.
A fixed-point pass combines the initial interval, alignment, capacity
and live extent of each local with all assignments, including nested
loops. It widens changing bounds after three rounds and discards the
candidate invariant if it cannot stabilize within twelve rounds.
During iteration the verifier can evaluate straight-line integer
helpers, including nested calls, when they have no mutable global
reads. Otherwise it uses the unconditional numeric and physical span
summary for each return slot. Only locals with no writes anywhere in
the loop can supply their original symbolic identity to a helper.

Before a local's first write, its read can use the outer header bound.
A nested loop ends this privilege for mutable locals. Within one basic
block a read uses the most recent assignment. Across blocks the loop
pass reads the closed SSA facts for that exact use. Signed bounds are
kept separately so an upper bound checked before a sign test survives
the unsigned interval join. A new assignment leaves earlier stack reads
bound to their original values.
An invariant global can use the value established at loop entry.
After convergence the interval covers the entry and all assignment
results from the final sweep. Remaining iterations propagate tighter
bounds to dependent locals within the same analysis budget.
Prefix reads use independently proved counter
intervals directly so widening a provisional counter cannot erase
the bounds of assignments derived from it.
A loop with no branch to its header executes at most once.
An ascending loop may guard its continuing path with an exit branch
or an enclosing true arm. The latter must end in the unique backedge
with no alternative arm. Both forms require a nonwrapping counter update.
Unsigned comparisons on every backedge can constrain a header index
even for variable or wrapping increments. The first iteration must
also satisfy the bound. Otherwise the solver retains the entry value
as a separate possibility. For mutable global limits the header uses
the upper bound over initialization and all writers. It does not assume
that a later read returns the value compared on the backedge.
Header bounds do not apply to loop exits. When several backedges
compare the same index with different invariant expressions, their
upper bounds are joined. A symbolic comparison survives the join
only if every edge uses the same limit.

Each backedge contributes a set of bounds keyed by local index. The
analysis follows the stack effects of condition operands, including
negation, nonzero bitwise AND and zero bitwise OR. It also uses the
taken arm of enclosing conditionals up to the nearest nested loop.
A write between sampling a local and taking the branch invalidates
that comparison. Within one edge the tightest upper bound applies.
Across edges only locals constrained on every edge survive.

For single-backedge loops the analysis can establish a trip bound from
a positive increment, an invariant limit and a nonwrapping update.
`proof_loop.zig` reads each limit and increment backwards from the
flat instruction stream. It accepts pure integer expressions up to
eight levels deep, including unsigned quotients, masks and shifts.
The comparison may read a counter after a separate update. In that
case a unique top-level assignment must dominate the read. A skipped
update cannot establish a trip bound for a secondary pointer.
For a counted or endpoint walk, `proof_walk.zig` checks the largest
possible displacement plus the size of one element. A completed range
with the same base can establish physical room in that memory, even
when the count is dynamic. The count times the element stride must fit
in a word. Only a current allocation can establish a live extent.
For a subrange the affine pass can cancel a common base and check the
relative end in widened arithmetic. The relative end plus the remaining
gap must fit in a word, even if the absolute end can reach 4 GiB.
Every local in an expression must be unchanged throughout the loop,
including nested blocks. The ordinary memory32 arithmetic rules apply
to the expression before the nonwrapping counter check.
A countdown to zero gives a bound if every possible initial value is
positive and divisible by the invariant decrement. A separate read
may test a unique unconditional update earlier in the loop. For a
decreasing unsigned comparison, the first iteration and the backedge
must both rule out underflow. A sufficient lower bound at the backedge
also handles counts with a nonzero remainder.
For signed comparisons, a nonnegative entry and a nonnegative lower
bound on every continuing edge allow the final subtraction to cross
zero. A strictly positive signed decrement cannot cause signed overflow
from such a header. The negative exit value is outside the invariant.
For increasing counters stopped by equality, a variable endpoint is
allowed when it lies ahead of the initial value and the distance is
always divisible by the fixed stride.

When the induction already proves a nonnegative displacement bounded by
`d`, every visit and the entry lie in the header interval `[l, h]`.
If `h + d` fits in an unsigned word, the distance between them is at
most `min(d, h - l)`. Without a closed induction the interval supplies
no travel bound. The scalar and storage analyses can replay the entry
edges with this displacement. They discard a replay that can overflow.
This retains unchanged indices across nested loops. For a scalar helper
the analysis binds the actual arguments of that invocation and joins
all reachable return edges, including early returns.

For a test at the loop head, an unsigned lower bound on the remaining
count can rule out underflow even with a partial tail. The proof uses
one symbolic visit number for the remaining count and cursors with a
single unconditional constant increment or decrement. A nonzero test alone requires
alignment to the step. A competing counter write invalidates this rule.
For increasing indices, a test at the head can guard the update even
when the backedge is unconditional. The lookahead must still fit on the
last test. When the difference from the initial counter fits in memory32,
division by an exact positive stride recovers the iteration number.
Power-of-two divisors use a logical shift.
This also works for a nonzero initial index and a decreasing counter.
Unconditional constant increments and decrements share that number.
A cursor updated on only some paths retains a separate displacement
bound. Mixed directions invalidate the stride summary.
A guarded backedge can also test the old counter before incrementing
it. The analysis computes a bound on taken edges using widened signed
or unsigned arithmetic and checks that the last update cannot overflow.
It adds sequential pointer increments and takes the larger displacement
of mutually exclusive arms. For a nested guarded loop it multiplies
the displacement by the maximum number of visits, including the first.
This requires an adjacent counter initialization, no competing counter
write or backedge, and bounds invariant throughout the enclosing loop.
An unrecognized pointer write invalidates the displacement estimate.
An increment can also use the numeric range of a single call result
or an unsigned byte or halfword load. The value can be used directly
or read from a local with one dominating assignment in the loop.
The pass walks the operand producers backwards and stops at a control
boundary or an ambiguous definition. A fresh result on each visit
contributes its maximum independently. Its identity, allocation and
contents do not carry between iterations. This rule does not make a
varying loop limit invariant.

`proof_counter.zig` also tracks private globals changed by calls.
Each affecting callee must have a common normal-return summary of the
form `old + constant` or `old - constant` in memory32 arithmetic.
For a single tail backedge, top-level calls contribute their exact
translation. Calls in conditional scopes contribute an interval that
includes zero. Nested loops, direct writes and unknown effects prevent
this inference. A local trip bound can cap increases. For a decreasing
global tested at the tail, the entry value and the unsigned continuation
guard must both rule out underflow of the net decrement. Only then can
its minimum progress bound the displacement of other cursors.
Each such pointer uses its own bounded displacement from the entry
address. Conditional updates need not execute the same number of times.
For a pointer tested against its initial address plus a positive byte
length, a constant step that divides every possible length reaches
the endpoint even with memory32 wrapping. Both unsigned less-than and
inequality stop at equality. If that length is also the live allocation's
extent, one step of storage remains at each header. The witness expires
on a possible rewind and does not apply to the exit pointer.
For a nested walk, the assignment of the endpoint must immediately
precede the loop. Both the distance and the step must be invariant
in the enclosing loop. The analysis rejects competing backedges and
writes to the endpoint or counter. The upper bound on visits can
then scale the movement of another pointer in the enclosing loop.
For a backedge testing `i + k <= limit`, the
pass also checks the entry condition and rules out wrapping of the
increment and lookahead before assuming the relation at the header.
For a positive element count, the verifier can relate a constant-stride
walk to an allocation of `count * stride` bytes. It requires a
nonwrapping length, a counter that advances on every backedge, and at
most one pointer step per iteration. A zero-based index and a countdown
to zero are both supported. The resulting extent covers the current
element, not subsequent elements or the one-past-end pointer.

Only reachable edges participate in joins and normal return summaries.
An unconditional branch to a loop header cannot fall through a chain of
enclosing blocks. Instructions on discarded paths still receive report
entries, and the verifier does not count an empty path set as a proof.
Both arms of an `if` start with the same global values. Writes in one
arm cannot erase the other arm's initial values. A global that cannot
change in either arm has a shared expression identity even if only
one arm reads it. The pass joins each result of a multi-value block in
stack order. A conditional join or `select` may retain a symbolic choice
over the original selector and both values. Reassigning the selector
does not change the captured condition. Solver queries expand at most
six choice definitions, once each. Further choices keep their bounds.
The pass also records up to 64 conditional page minima in scope, meeting
all exits of each arm separately. Repeating the guard can recover the
minimum even during replay of a private call.

Before merging locals, the pass refines their values under each
incoming edge's guards. It intersects facts by SSA identity, allowing
different orders and taking the smaller guaranteed span for a shared
base in the same memory. A bounded search can discard facts.
When the same predicate is tested again, the pass can also restore
physical bounds specific to that arm. It captures at most 32 scalar
facts and 16 dynamic ranges per arm, stopping new captures once 32
arms are in scope. These facts cannot restore overwritten contents
or extend a borrow past its allocation epoch.

On normal returns,
an increment followed by a checked reservation can preserve a lower
bound through calls and loops. Each possible writer must respect the
bound and leave room for the next increment without wrapping.
`proof_cells.zig` tracks up to 32 integer cells. A narrower read can
extract a contained little-endian subword, applying sign extension
after extraction. A wider read can assemble byte bounds from multiple
cells. Missing bytes remain unconstrained and the assembled interval
does not inherit pointer provenance. A fill records its low byte and
guaranteed prefix length in one cell. Calls and branch joins preserve
only the common prefix. A possible overlapping write invalidates the
whole repetition. An eight-byte store invalidates all eight bytes but
retains only the low four bytes in the memory32 domain. Joins
retain facts common to all incoming paths. Calls can transfer cell
contents at absolute addresses and at offsets from arguments and
globals, including links between stored pointers and lengths.
An allocation length can be an expression over parameters, globals and
up to four stored fields. Field references use their memory, base,
offset and width. The verifier binds them after restoring the cells.
Missing fields or different expressions at a join discard the relation.
For `memory.copy`, the verifier snapshots complete fields inside the
guaranteed source prefix before invalidating the possible destination
range. This preserves overlapping copies. A copied pointer retains the
memory and lifetime epoch of its original allocation. Partial copies
do not transfer a field. Copies of repeated bytes keep at most the
repetitions that fit inside the guaranteed copy length.
The pass tracks up to 16 transitive write regions to preserve disjoint
cells. When the region summary is incomplete it invalidates affected
memories. Unknown calls discard all cells.

`proof_loop_state.zig` checks direct stores, bulk operations and
transitive writes against the cells at loop entry. Its first pass
ignores the contents of every memory that might be written. If the
assignment ranges stabilize, cells disjoint from every write can
contribute to a second pass. Otherwise the verifier forgets every
cell in the affected memories. This prevents a cached value from
justifying its own preservation.

For calls returning 2 to 32 values, the verifier records complete tuples
of result ranges, sibling lengths and memory page counts. It keeps up to
16 normal exits and merges overflow into the last row. Guards on any
fresh result can narrow the other results. A bound must hold on every
remaining row, and no bound is inferred from an empty set. Each tuple
belongs to one call. Restoring a pointer requires a matching allocation epoch.
When a comparison against a constant controls a `select` of its operand,
the pass can keep the negative and nonnegative ranges separate across
calls instead of filling the gap in unsigned order.

For private functions with direct recursion, calls from outside the
function seed an induction. The recursive edges preserve minimum page
counts and physical spans of globals that cannot be written transitively.
An argument retains an upper bound when each recursive input is either
no larger than its entry value or independently bounded. Borrowed storage
also requires an unchanged pointer and an unbroken epoch at every
recursive edge. Public entry points never depend on such a seed.

`proof_recursion.zig` also tracks pairs among the first 32 parameters.
It keeps a pair only when the mathematical sum of the unsigned arguments
cannot increase on any recursive edge. For example, advancing one
argument by half of another and halving the other preserves the bound,
even for an odd length. An unsigned addition that wraps only decreases
the result. The sum of the two seed maxima bounds each argument
individually. This does not extend the lifetime of either argument.

For a constant seed, the verifier also follows a finite sequence of
unsigned right shifts. Each edge must either keep the argument unchanged
or shift it by the same amount. If every advancing edge excludes the same
value, and the sequence reaches it, that value is a lower bound. For
example, shifting 64 right by one reaches 4, while shifting 31 right by
one skips 4. A lower bound of 4 and a sum ceiling of 64 leave at most 60
for the companion argument. The subtraction uses the full seed sum
before clipping the result to the word size.

When the ceiling fits in a word, the verifier can forward the sum
relation to a helper through the usual intersection of caller
predicates. For a bulk transfer that shifts both operands right by the
same amount, the sum of the shifted values cannot exceed the shifted
sum. This inference requires both the original addition and the transfer
endpoint to fit without a carry. A second caller without the predicate
can prevent this refinement.

For small memory helpers, `proof_effect.zig` lowers the common instruction
array to numbered expressions and an ordered list of effects. Copies of a
local keep the same expression number. Commutative operators use a common
operand order. A growth check must compare the requested page count with
the current size, grow the same memory by the difference and trap on
failure. The published cursor must be the checked end and the result must
be the old cursor. Unsupported control flow, an unaccounted effect or a
budget limit leaves the helper without this summary.

An unsigned product of two zero-extended memory32 operands fits in 64
bits. When a helper rejects products over a constant limit before wrapping
the same product to 32 bits, normal return bounds both the product and
each factor whose partner has a positive lower bound. Signed comparisons
and checks on another value do not establish this fact.

For a private cursor, the result retains the address sampled before
the call. The pass models rounding the requested size and rounding the
final address separately. Alignment padding never enlarges the payload.
An endpoint computed by nonwrapping additions can retain two lower
bounds relative to one immutable base. One is a constant distance and
the other is a symbolic length. They describe overlapping prefixes
and must never be added together. At a join the smaller constant
survives if the bases are identical. The symbolic prefix also requires
the same length identity on both edges. A checked endpoint can therefore
recover a physical range even when its exact expression is lost.
These bounds do not carry allocation ownership or lifetime.

An endpoint can have zero bytes of remaining capacity. Subtracting a
known distance without underflow establishes physical room to read
back to that endpoint. It does not by itself establish a live borrow.

A join of a pointer and zero keeps a separate conditional bound. Zero
is a legal memory address. Until the value is known to be nonzero, the
physical bound must cover address zero as well, and the conditional
borrow is unavailable. A later nonzero check still requires the original
allocation epoch to be valid. Strict forward movement of a private
cursor within the current function cannot release earlier allocations.

`proof_epochs.zig` snapshots the current version of each memory at
branch entries and reachable exits. An alternate arm starts with the
entry versions. The counter issuing fresh versions never rolls back.
When exit versions differ, the join issues a fresh version and carries
forward only direct borrows still valid on their own incoming edge.
The value join then checks the memory and takes the smaller guaranteed
extent. A returning arm contributes no evidence to fallthrough.
An unresolved branch target discards the lifetime evidence.

[Verification guides](../memory.md#verification-guides) · [All guides](../README.md)
