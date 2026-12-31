# Borrows and separation

## Separation of memory accesses

`distinct_site_pairs_with_write` counts unordered pairs of different
static memory operands, at least one of which writes. A sweep of the
half-open address ranges counts `disjoint_site_pairs` without enumerating
every pair. This measure omits repeated executions of the same site.
It includes mutually exclusive branches and sequential reuse. Raw WAT
addresses do not specify exclusive borrow lifetimes, so the remainder
cannot be interpreted as a count of invalid aliases.

### Repeated execution of one write

`repeated_writes_separate_while_live` counts a separate obligation for
each static write. Its denominator is `writes`, including writes without
a known owner and those with zero maximum width. None of these obligations
change the count of pairs of distinct sites. To qualify, a nonempty
write must have a proven live extent in private storage and a local
reference or a complete set of lending owners in a closed synchronous
call graph.

- `repeated_writes_by_stack` requires a unique operand stack chain that
  ends at the write. No branch or call can interrupt the chain. A later
  iteration can only start a new chain after the previous one ends.
- `repeated_writes_by_activation` covers other local references when the
  write lies outside all enclosing loops (`once_per_activation`). In
  structured Wasm a second execution then requires another invocation.
  Every call that may suspend the live reference must exclude a path
  back to its function. A recursive call before the root is created can
  be harmless, while one during the lifetime blocks this proof.
- `repeated_writes_by_iteration` covers a local reference inside a loop
  when no live value derived from it crosses an edge from a block at or
  after the write's block back to that block or an earlier one
  (`no_live_backedge`). Every path from the write to itself crosses
  such an edge. The liveness analysis checks every incoming argument,
  including copies passed through calls. A dead local can retain the
  bits. Reentry during the lifetime still prevents this proof.
- `repeated_writes_by_owner` requires a bound of one visit to the write
  during each possible lender's invocation, including all descendant
  calls (`once_per_owner`). If two loans were live together, their
  enclosing invocations would coincide or nest on the synchronous stack.
  The outer invocation would then contain both writes.
- `repeated_writes_by_borrow` allows multiple visits in a lender when
  each live interval excludes a second visit (`once_while_borrowed`).
  Every lender must satisfy either this condition or the whole-invocation
  bound. The refinement requires complete loan traces.

For the owner proof, `proof_multiplicity.zig` counts visits to the
write's block. Each block contributes its own visit, if any, plus
the sum of its callees' entry bounds and the maximum of its successor
bounds. Values saturate at two, which means the verifier cannot exclude
multiple visits. The worklist propagates each increase through every
direct call site. Starting at zero covers successively longer finite
executions, including recursive invocations. Only a fixed point with a
positive bound of one for every owner qualifies. A missing graph or
exhausted budget leaves the obligation open.

For a lender whose invocation can visit the write more than once,
Waz takes the union of the paths on which a loan is live. Within a
basic block an edge survives only if a single lifetime covers both
instructions. At a block boundary all successors with a live first
instruction are considered. Each live call contributes the bound on
visits in its entire subtree. A bound of two rules out this proof.
Starting at every possible visit, a search for another visit follows
the surviving edges. Returning to the starting instruction also counts.

If two loans overlap in one invocation, their lifetimes cover a
continuous path between the two uses. The search includes this path
even when the uses come from different address producers. For nested
invocations the outer loan covers the suspended call, including the
inner write. Two successive calls can therefore use freshly acquired
references, while a live copy spanning both calls prevents the proof.

Each write contributes to at most one of these counts. The proof concerns
two dynamic executions of this operand. Other users of the storage still
need their own separation proofs.

### Different sites

The three fields in `unresolved_pairs` partition the remainder. The sweep
counts broad intervals without materializing their pairs. When either
interval has more precise evidence, the verifier tries every applicable
separation rule before recording the first missing condition.

- `missing_extent` means at least one operand lacks an independently
  established live extent in private storage.
- `missing_owner` means both extents are available but at least one
  operand has no complete set of lending activations.
- `lifetime_not_separated` means the possible owners are known and the
  available call and instruction ranges still allow an overlap.

`additional_pairs_separate_while_live` counts pairs left over from the
address comparison whose views cannot overlap during a common lifetime.
The `pin` record identifies the reset, cursor, floor, allocation and
publication in the initializing function. Two distinct reservations in
the same sequence can use overlapping address ranges across different
resets. The reset expires both views, so only one initialization can
supply two simultaneously live pointers. These pairs are counted
separately from `disjoint_site_pairs`.

`pairs_separated_by_projection_while_live` counts additional pairs
whose addresses use the same private base global. Each projection
has to retain its base value from acquisition through the access. If
these spans overlap, the two base values agree at the common point.
Every possible pair of touched ranges must then occupy disjoint bytes.
`relative_spans` records half-open byte ranges from the base, taking
the smallest start and largest end across all paths to each view.
Loop travel can extend the end. A proof of only the starting pointer
leaves the whole view in the comparison. The subset requiring these
finer bounds alone is `pairs_separated_by_subrange_while_live`.

For comparisons across different bindings, each fixed view's touched
interval is translated by the full range of possible bases. This can
separate accesses even when the two bases change independently. A
flexible tail still uses the absolute upper bound on the access.

Repeated fields can have overlapping byte intervals while never using
the same bytes. The `phase` on a relative span records the common low
bits of its starting offsets from the private base. A phase with zero
bits carries no constraint. The analysis combines SSA residue sets
with affine coefficients, carries the result through calls, and keeps
only bits shared by all alternatives. An exact induction step contributes
the bits preserved by every multiple of that step, including zero.
`pairs_separated_by_phase_while_live` counts the subset that also needs
this relation. If both directional distances modulo the common period
fit the respective access widths, the fields are separate. Otherwise,
Waz looks for a possible shared byte inside the intersection of the two
spans. Each step skips only bytes ruled out by a field's period and
width. A fixed starting offset clips the intersection directly. If the
search reaches its step limit, separation remains unproved. This test
cannot establish that an operand is in bounds or that the base is still live.
This argument covers only those spans. A later assignment can reuse
the storage, and other references can outlive either span.

## References confined to one invocation

A `local_reference` records a typed address whose entire use fits in
one function invocation. Waz collects this evidence while SSA is
available, even when a solver query for the extent is still pending.
Only references with a proven live extent contribute to temporal
separation or the safety counts. A lifetime alone grants no capacity.
The witness gives the function index and the instruction indices of
the root and the access. A `memarg` uses a relocation on the instruction
itself. A `local` starts at a relocated address constant. The verifier
traces additions and subtractions back to that constant. A block
argument must have one producer across all reachable incoming edges.
Copies through locals retain their SSA identity.

A `projection` starts where an instruction forms a full address in a
live view of a private base. For a typed memory operand the verifier
tracks the base read. For a pure address helper it tracks the result
at the call site. Passing the displacement through another function
does not create a reference. The range analysis records all address
definitions across incoming paths and caller contexts. This includes
variable-length views when a loop guard establishes the extent. The
guard alone cannot establish a reference lifetime. The verifier discards
partial evidence before retrying a different range proof. A definition
that reaches any normal return from its own function rules out a local
lifetime even if every caller immediately drops the result.

Multiple uses may share an address. The verifier starts at possible
escapes, including stored data and operands of unsupported operations.
A branch or select consumes its condition. Other uses of the same
predicate are checked independently, including stores after a local
tee. Both the escape and return passes follow SSA definitions backwards
through scalar arithmetic, conversions, comparisons, both value operands
of a select and block arguments. A widened address used only in a bounds
comparison stays local. Storing the converted value or a predicate derived
from it still marks the original address. This lets a helper validate an address without
keeping a reference after the call. A captured entry parameter
marks its matching argument at every reachable direct call. An
incomplete callee analysis marks every parameter. A marked root or
an exhausted origin search cannot justify the witness.

For each return position, the verifier follows all normal exits to the
parameters that can supply that address. Nested calls propagate these
dependencies back to the corresponding arguments until no new values
appear, including through recursive calls. If a caller stores a returned
address, only arguments that can contribute to that result at that
call site are marked by this use. Dropping another call's result does
not make its argument escape. Returning a relocation created inside
the callee always ends the claim that it stays local to the callee.
If the return analysis is incomplete, every return is an escape sink.

When a helper selects between static addresses, Waz keeps every
relocation instruction through copies, joins and direct returns. Two
instructions that construct the same address can have different escape
paths. The verifier follows each returned value through every receiving
call, including wrappers, and includes the producing call in its lifetime.
A stable global can also supply a symbol when each assignment
reconstructs the same relocation. The verifier checks all incoming
definitions of the pointer against that symbol and follows each return
lane through the caller. A stored result rules out the confinement claim
unless a separate path proof excludes that use. Unknown bindings and
unsupported transfers leave the owner unresolved.

For a stored or returned distance, Waz cancels a common storage relocation only
when every path back through additions, subtractions and joins contains
that base. The cursor must be within the object or one past it and the
distance must be nonnegative and strictly below the object's address.
Displacements still contribute to the result. Returning the cursor in
another result or storing it elsewhere still counts as an escape.

A second case cancels the exact same function parameter on both sides.
An entry value without a backedge is invariant within one activation.
On every predecessor the advancing cursor must come from that parameter
through additions, subtractions, selections or checked helper translations.
The base cancels under modular integer subtraction. Each remaining term
retains its own dependencies, including any further use of the parameter
inside a displacement. This rule supplies no bound on the distance.

The subtraction may feed another expression or cross a block boundary.
For a cursor advanced by a helper, Waz traces the selected result position
on every normal exit. Each path must start at the same formal parameter.
The verifier follows the displacement operands separately, including
loop backedges. If an offset also carries the cursor parameter, the
ordinary escape analysis keeps the original dependency. The caller
retains all arguments used by offsets, even when an argument also
supplies a different tuple component. An incomplete walk keeps the
ordinary dependencies.

Reading a private global can create a local reference to a static
object if its initializer and every assignment use the same relocation
at the object's base. The read must have no escaping uses and cannot
contribute to a return value. The reference starts at the read. The
global binding and the object keep their original lifetimes.

When that read supplies an argument, the lending invocation is the
reader. A relocation consumed directly by a reset of the same invariant
binding defines the cell. The verifier still traces the actual argument
through every caller and checks each read for returns and publication.
A raw integer equal to the base does not establish this invariant.

For parallel arrays, a projected access uses the target array for byte
bounds and follows the source pointer for lifetime analysis. A pointer
passed by a caller must trace back to a nonescaping source on every
incoming path. A fixed displacement alone cannot make that pointer local.

A multi-value return can use a single position for an address on one
path and a scalar on another. In an acyclic receiver, a test of a sibling
result can rule out a publication of that address. Both values must come
from the same invocation. On every normal return the tag must exclude
the tested value or the payload must be independent of the address.
The check follows nested returns and tests each origin separately.
It retains all uses when computing the lifetime of a confined loan.

An access can also be confined within the producer when the only
escape of its static base is a return along a separate path. Starting
at the access and every call that may reach it, the verifier computes
both predecessor and successor closures, including loop back edges.
For every possible return lane it follows SSA dependencies on all
paths that can include the access. A return on a later iteration still
counts. This result applies to just that use. Lifetime ranges and call
sets shared between uses remain conservative over all branches.

The same distinction can survive across calls in two private globals.
The initial state must exclude the tested tag. Every write that can
establish it must publish the tag and pointer from the same invocation,
with no intervening trap, call, branch or global read. Independent
pointer writes invalidate the proof. A reader must capture both fields
without an intervening write or call. The verifier follows all matching
arguments and checks the access against each original allocation.

A `result` starts at a call that constructs a typed static address.
The helper must have one result and use one relocation. An acyclic
helper can call a setup function with no results before the relocation.
Such a call cannot receive the new reference or return an alias.
An acyclic constructor can also call a scalar index helper while the
relocated base is on the stack. Its arguments must come directly from
the constructor parameters. The helper may use integer operations,
control flow and `memory.size`. Global access, embedded addresses,
memory reads and writes, and further calls rule it out.
Every normal exit must derive its address from that relocation.
The caller must use the result within its own invocation. A stored
copy or a dependency of a caller return rules this out. Other calls
to the same helper create separate values. The verifier checks the
object range independently and keeps the call in the lifetime analysis.

A separate affine summary can trace a returned address to its base
argument. This requires agreement across all normal exits and exactly
one unscaled parameter with no global terms. At a call that passes a
literal multiplier or shift count, Waz can fold that argument into
the coefficient of an index. It follows unchanged block arguments and
checks every normal exit again with that binding. The result applies
only to this call and result slot. A different caller must supply its
own evidence. The call still interrupts a stack-only lifetime.

`activation_calls` lists direct callees by function index. The analysis
requires a closed, synchronous call graph. If two invocations are active
at the same time, one must reach the other through the call stack.
The verifier traverses intermediate functions even when they have no
memory accesses. Incomplete graphs and exhausted searches give no
separation evidence.

A `stack_only` reference lasts at most from its root instruction through
the access, inclusive. A relocated memory operand has a single instruction
in this interval. A computed address must stay within one basic block,
with no intervening call. A verified constructor starts the interval
at its return. Operand stack depth identifies assignments that consume
or duplicate the address itself. Assignments of unrelated operands above
it leave the interval intact. Only addition and subtraction may continue
the address chain through another instruction. In one function, both
references need this property and their intervals must be disjoint.
Across functions, a stack-only reference cannot remain live while its
owner calls the other function. The reverse direction must also be
checked when the functions are mutually recursive.

`local_references` counts these witnesses on nonempty accesses.
`pairs_separated_by_activation` counts pairs excluded by the call graph
alone. `pairs_separated_by_stack` counts additional pairs excluded by
the instruction intervals. Both contribute only to
`additional_pairs_separate_while_live`. The underlying storage may
persist across both calls. These witnesses do not cover other aliases
of that storage or repeated uses of a single access site.

## Addresses borrowed from callers

A private helper can receive an address from multiple call sites.
When there is no single local root, `reference_owners` records the
function indices of the invocations that supplied the address. The
verifier walks backwards from the access through block arguments,
select arms, address arithmetic and matching call arguments. Every
reachable entry must lead to a typed relocation that cannot escape.
When the same constructor supplies different alternatives, each
receiver must keep its result local. A stable global initializer also
requires a nonescaping read on each path. The initializer alone never
identifies the function holding a reference.
A loop may carry the address through an update if the initial value
and all back edges pass the same checks. The access must already have
a live static object, a proved set of static alternatives, or a live
reservation for a flexible member.

For a flexible member, every reservation and every recorded address
source must agree on the same stable prefix in the selected memory.
The prefix identifies where to start tracing references. Its size
does not justify accesses to the dynamically reserved tail. Using a
derived page count for `memory.grow` consumes that count. Saving the
address to a global or storing it in memory still prevents a local
lifetime proof.

For a relative view, the possible owners come from all definitions
recorded during the range proof. Each must stay within its defining
invocation. One escaping definition invalidates the entire set. The
allocation may predate all of these invocations.

A public parameter, a missing definition, an escaping argument or an
exhausted search leaves the owner list empty. `scoped_references`
counts nonempty accesses with a proved owner list. For two accesses,
the verifier considers the cross product of their possible owners,
using the enclosing function for a local reference. Each combination
must exclude simultaneous use. A shared owner prevents this conclusion
from the owner list alone. At this stage, a borrowed reference can
span any call in its owner's invocation. The
other reference may still have a shorter stack lifetime. The additional pairs are
reported in `pairs_separated_by_owner`, a subset of
`additional_pairs_separate_while_live`.

## Calls after the creation of a reference

For a local reference that can survive a call, `suspension_calls` records
the possible direct callees after the producer returns. The walk follows
all outgoing edges. A loop back to the producer's block includes calls
before the producer on the next iteration. The walk continues after the
access because the reference may still have local copies. An empty list
rules out suspension. A null list leaves the entire call graph in play.

For distinct owners, each callee and all its descendants are checked
against the other owner, in both directions. A missing closure or an
exhausted budget cannot establish separation. Pairs proved only by this
step contribute to `pairs_separated_by_suspension` and to
`additional_pairs_separate_while_live`.

## Last use in the lending function

When a callee uses a borrowed address, the report's `borrows` array
identifies each value that could have supplied it. The verifier traces
the value forward in the lending function. Its lifetime covers calls
that receive it, any results that could forward it, and later uses of
copies, including those carried around loops. If any origin lacks a
complete trace, the access retains only its original owner set.

When a private helper returns a projected address, the trace starts
at each receiving call. Each borrow records the call instruction and
its zero-based `root_result` index. If two results can carry the same
address, the verifier follows both. Saving an unrelated result does
not publish the address. The lifetime includes the entire execution
of the helper, even when several helpers relay the result. Every
possible receiver must keep the address local and have a complete trace.
If an immediate sequence of `drop` instructions discards a result,
an access inside that call's subtree can still borrow the address.
The lifetime covers the call through the corresponding `drop`. A
separate call that retains the same result is checked independently.

For a pinned allocation, a checked window can create a new reference
each time its address is requested. The verifier tracks the receiving
calls through constant offsets, branches and calls to other functions.
A join takes the minimum remaining capacity and the union of possible
lenders. It tracks up to 64 distinct receiving calls per pinned prefix.
An untracked origin on any path prevents a lifetime conclusion for
the joined reference. The separate capacity proof still applies.

For a published slice the verifier traces the address back to the
pointer parameter named by the slice proof. It follows the corresponding
arguments in every caller up to the reads of a partition boundary or
the base of a reserved array. Every non-null choice must lead to a
known source. A pointer shared by a record and its predecessor keeps
both uses live. If the caller saves that pointer beyond its activation,
neither use receives a local lifetime.

The same trace applies to a separately published base and end, a
forwarded endpoint, and a partial transfer. For a pair, only the base
read lends the pointer. For a partial transfer, the recorded displacement
identifies which operand of the addition is the slot. A null choice on
either side of a selection can be skipped only when the extent proof
excludes it at the access.

For both local and borrowed addresses, each result of a call has its
own set of input dependencies. For example, a helper can return an
address and an unrelated count. Keeping only the count does not extend
the address's lifetime. The verifier follows argument permutations
through nested calls. Without a complete return summary it treats all
results as possible copies.

Two references from the same function can be separated when their
instruction ranges are disjoint and neither can survive a recursive
call back to that function. For distinct owners, neither may be
suspended while the other runs. The verifier checks every combination
of possible origins. This proves a property of the references only.
Their underlying storage can still overlap.

`sites_with_borrow_lifetimes` counts sites with complete traces.
`pairs_separated_by_borrow_lifetime` counts additional pairs within
`additional_pairs_separate_while_live` that require this reasoning.

## Static array alternatives

When a call selects among static record arrays with different base
alignments, the verifier can check each alternative separately. It
carries the displacement from that origin through argument bindings,
returns and induction steps. The common period of the displacement
and the record stride must leave room for the complete access.

If the period alone leaves a possible crossing, the verifier also
checks the reachable start intervals. An access of width `w` can cross
only when its first byte falls in the final `w - 1` bytes of a record.
The verifier shifts those positions back by the instruction offset,
then intersects them with each interval, the possible low six bits
and the affine start congruence. An unknown low-bit set permits every
residue. An exhausted intersection search leaves the crossing possible.
This test proves only containment within a record. Array identity and
extent are checked separately.

For `table + (member - origin)`, the difference can be a byte offset
when both operands of the subtraction name ordered views of one parent.
The verifier checks exact bases through all incoming calls, selections
and joins. An external argument or an unanchored cycle prevents this
inference. The table must have its own complete set of static origins.
The access must still fit each destination, including the instruction
offset and the full load or store width.

For `(cursor + step) - step`, both operands can travel together across a
single-predecessor chain. The addition and subtraction must use the same
SSA value of `step` on that path. Equal intervals are insufficient. The
identity also holds for wrapping i32 arithmetic. It recovers the cursor
for the object walk without proving that the resulting access fits.

For a variable retreat `p - n`, let `lo <= n <= hi` be the unsigned
range in the current call and branch. The walk represents a demand at
`p` by a lower requirement `p >= base + debit` and an exclusive upper
requirement `p - debit + end <= limit`. Substituting the retreat adds
`hi` to the debit and `hi - lo` to the end. Thus the earliest start
uses the largest retreat and the latest end uses the smallest one.
The instruction offset cannot cancel the debit. A product by a known
stride retains its period in either direction when multiplication
cannot wrap. Each candidate array must still cover the full field.

When a transfer consumes the same SSA length `n` at address `p - n`,
its exclusive end is exactly `p` plus any instruction offset. This
rule requires the subtraction to supply the transfer operand directly
in the same block. The lower requirement still accounts for the
largest possible length. Equal ranges on two different operands do
not establish this identity.

If a branch forwards an address computed before the index check, the
verifier can replay the integer displacement on that particular edge.
Only the SSA operand tested by the branch gets the refined interval.
The replay stops at block entries and never applies the condition to
a different iteration, an earlier access or another function.

For each operand in module-defined memory, the verifier intersects the
numeric byte interval with the union of its proven object ranges.
For example, a store in bytes 16 through 23 of a 64-byte buffer cannot
touch a load restricted to the first or last eight bytes of that buffer.
This remains true if the store also has a view spanning the whole buffer.
A variable-size transfer can select between differently sized objects.
If the unique reachable incoming edge bounds the length by a select
with the same predicate as the address, the verifier checks each
address arm against its own cap. It follows forwarded SSA values and
pure integer expressions. A global read must be unchanged across
the edge, including intervening calls. The report retains the overall
maximum width for other consumers.

An unsigned guard on `index + length` can constrain a transfer at
`base + index` when both operands reach the use unchanged. The verifier
first requires an independent upper bound below 2³² for the mathematical
transfer endpoint. It can then bound that endpoint by the base plus the
guard limit, since the endpoint is the least unsigned representative
of their corresponding modular sum. The same rule covers equality
with a difference, such as `index == limit - length`. For an unsigned
inequality such as `index <= limit - length`, the verifier must also
prove that the subtraction cannot underflow. A check on a different
length cannot provide this bound.

For a direct transfer operand `base + index`, the same comparison
can also bound the relative demand before selecting an array. Here
the separate bound below 2³² must hold for `index + length` itself.
Every incoming base must cover that relative end plus the instruction
offset. The largest absolute address cannot stand in for this check
on a smaller array. The record test retains the full width.

The verifier also tracks up to eight disjoint unsigned intervals per SSA
value. It joins incoming control flow, private global assignments, call
arguments and returns, and reaching stores. A conditional edge can exclude
a sentinel. Modular arithmetic splits an interval at wraparound. On
overflow of the interval budget, the nearest gap is filled. Growing
recurrences widen to their independently established bounds. The pass
publishes nothing unless the whole graph reaches a fixed point.

`address_ranges` records alternatives for the starting address before
the memory instruction's offset. An empty list leaves the ordinary
bounds in force. Every interval is extended by the offset and maximum
width and intersected with every possible object window. No ordering
relationship is assumed between alternatives from different analyses.
The final interval and residue bounds also clip the published ranges.

A comparison between two SSA values restricts each operand to the
values possible on that edge. Equality intersects both sets. Inequality
excludes a point only when the other set is a singleton. Ordered
comparisons use the other operand's corresponding extremum, rotating
signed values at the sign bit. A nonzero AND and a zero OR constrain
both operands. Replaying all edges to convergence includes constraints
that relax after a new caller or loop iteration becomes reachable.
A select joins the arms allowed by its current condition set.

For bitwise AND, OR and XOR the scalar and disjoint analyses share
the exact unsigned extrema for a pair of independent input intervals.
Correlated inputs may occupy a strict subset. No conclusion about
which bits are actually addresses follows from these operations.
These address facts alone grant no lifetime or ownership.

When induction bounds the displacement on every back edge, a second
fixed point expands each entry interval by the proved backward and
forward distances. The expansion includes zero displacement, splits at
unsigned wrap, and runs again whenever a new entry value arrives.
This preserves gaps between distant bases over long loops. Ordinary
edge propagation can retain finer gaps between individual iterations.
The report intersects both completed results. An incomplete iteration
contributes no refinement.

The sweep revisits overlapping pairs when a proven object set or address
pattern can rule out shared bytes. Each separation contributes once to
the totals. The `pairs_separated_by_*` and `copies_separated_by_*`
counters distinguish four reasons.

- `object` means that the clipped object ranges do not intersect.
- `interval` means that gaps between SSA address alternatives exclude
  every remaining intersection of the object ranges.
- `residue` means that the sets of touched bytes modulo 64 are disjoint.
- `pattern` uses the remaining intervals and any affine address strides.
  For example, two four-byte accesses at offsets 0 and 4 in 12-byte
  records share possible byte positions modulo 64 but never overlap.
  The verifier compares fields modulo the greatest common divisor of
  their strides and skips excluded bytes within each interval. If the
  search reaches its limit, it leaves the pair unresolved.

Every check includes displacement and access width. An address pattern
alone establishes neither object identity nor lifetime.

For copies the site field `copy_separation` retains the result of the
interval and distance analysis or records `relative` when both operands
refer to the same unchanged base and every pair of possible arrays is
disjoint. This last test applies only within one copy instruction.

[Verification guides](../memory.md#verification-guides) · [All guides](../README.md)
