# Analysis pipeline

## Verification pipeline

Both front ends lower to the instruction array in `stack_ir.zig`.
During verification `flow_ir.zig` resolves structured labels once per
linked body. Block boundaries, branch targets, fallthrough edges, table
selectors, loop headers and the function exit share instruction indices.
The symbolic interpreter, trace replay, loop analysis and path partitioner
use this graph. The emitter still reads the original instruction array.

`ssa_ir.zig` represents joins as block arguments. Each incoming edge
supplies its local versions, the surviving operand stack prefix and any
result values carried by the branch. A local write changes the binding
without renaming earlier reads. A backwards worklist finds live arguments.
An opaque operand carries no identity, including between two opaque values.
Calls retain every argument and assign distinct identities to each result.

`proof_alignment.zig` infers guaranteed low zero bits jointly for globals,
arguments and results. Initializers, reachable writes, call sites and return
edges all constrain the same fixed point. External inputs start unknown.
The solver discards provisional alignments if it runs out of iterations.

A successful low-bit test on an OR constrains each operand. For example,
if a function rejects `(start | end) & 3`, both endpoints are multiples
of four on the surviving edge. The verifier follows the values of the
original arguments through local copies. Only alignment common to every
normal return reaches the caller, where it also constrains SSA loop
inputs. A test on a replacement value cannot align the original argument.

`proof_dataflow.zig` evaluates the graph with signed and unsigned bounds,
known low zero bits and physical spans. When both operands of a binary
operation come from the same merge, it evaluates each incoming pair
before joining the results. This preserves correlations such as a large
offset paired with a short length. A subsequent independent assignment
breaks that pairing. The pass allowing prior accesses records a successful
scalar or bulk operation only after evaluating all operands. Later uses
and outgoing edges can use the new bounds. Earlier reads keep their
original facts, including the source and destination of a single copy.
Branch guards and completed operations share an inverse transfer over
SSA expressions. Addition and subtraction use modular intervals. A
wrapping sum cannot transfer its physical span to either summand.
Multiplication and left shift propagate bounds through positive scale
factors when the product fits. A bounded traversal may lose precision.
The independent pass starts over without this evidence. At a merge, a
span survives only for a common memory and the shortest guaranteed length.
These facts cannot renew an expired allocation.

On each conditional edge, `proof_ranges.zig` projects comparisons back
through modular sums and differences. A nonzero product implies both
factors are nonzero even if multiplication wraps. The solver then
recomputes derived values carried by that edge using the restricted
operands, including individual results of calls with exact summaries.
It only replays expressions from the block containing the test. The
original definitions and the other successor retain their own bounds.

`proof_point_values.zig` uses the same arithmetic to recover the value
of a call argument, a global assignment or an address at its use. It
replays completed operations in program order within each block. For
example, a reservation whose length includes a logical right shift
can bound the original count, including all discarded low bits. A
pointer computed earlier from that count may then have a tighter range
at a later call. The reservation cannot constrain a preceding call
or either operand of its own check. The independent pass does not use
prior loads or stores as evidence.

At block boundaries, the replay evaluates each incoming argument under
its own edge condition and joins the results before narrowing the new
block argument. A back edge not yet replayed contributes its previously
established bounds. Return values use the same join per result slot.
If any reachable edge lacks a value, that edge contributes the full
range. The refinement applies only to the successor or call result.

Forward edges use program order. Loop headers include the initial entry
and every reachable back edge. Widening stops unstable endpoints from
growing indefinitely. For cyclic graphs the solver first closes the
intervals, then uses paired operands during descending passes. Acyclic
graphs use paired operands directly. Unfinished solutions and graphs exceeding
the storage budget supply no SSA facts. The JSON report's `flow` object
counts functions, blocks (including exits), edges, functions with SSA,
closed solutions and live block arguments. A closed solution may contain
unknown values and does not certify every access.

`ssa_copies.zig` groups block arguments and `select` results into
strongly connected components of the copy graph. A value saved during
one iteration and reused after a retry must have entered its component
through an outside input. After the numeric solution closes, the solver
joins the bounds of all those inputs, including initial values and
alternate loop entries. Each invocation uses its own bounds. An unknown
input prevents narrowing. A computed replacement, including an increment,
contributes its full result range. The interval does not imply equality
with the current counter or establish a pointer's lifetime.

`proof_induction.zig` uses the closed SSA bounds to trace each loop
argument from every reachable back edge to its header definition.
For a translation by an interval of increments, it joins the smallest
and largest increments across paths. A strictly monotone counter gives
a bound on the number of back edges only when the header or the
returning values exclude wraparound. A second rule follows pairs of
exact translations. When their initial difference is a positive
integer multiple of their relative step, equality must hold at that
iteration in modular arithmetic. Every back edge must exclude equality.

For a single back edge, the verifier can also trace both sides of a
comparison through successive loop updates. For example, if a counter
starts at `-d`, advances by `d` and repeats while `i < d`, its third
test compares `d` with itself. This bounds the loop even when the
interval for `d` contains zero. The comparison must guard every repeat
and fail on the same visit for every entry path. The verifier preserves
32-bit wraparound and never cancels a shared operand from an inequality.
It tries up to 16 visits and retains the previous bound if inconclusive.

For an integer call result, `proof_result_slice.zig` collects arithmetic
from the SSA values on every reachable normal return. At each call
site it substitutes the numeric bounds of the actual arguments. This
can bound a result such as `value & ((1 << bits) - 1)` when the callee
also updates state. Opaque values retain the full unsigned range.
A select joins both arms. An unknown return cannot be dropped, and
the summary cannot transfer pointer identity or extend a lifetime.

For a self-loop whose entry values agree, `proof_finite.zig` can also
evaluate one header argument's exact sequence. Both the back-edge test
and the next value must be computable from that argument and constants.
Only an exit or a return to a known state closes the sequence. Unknown
inputs, other back edges and budget exhaustion discard the trace.
The resulting interval constrains the header value. Repetition proves
no termination bound and grants no additional storage lifetime.

For a single-block loop with one entry and one conditional back edge,
`proof_orbit.zig` can follow several header arguments together. It
evaluates nested selects on the entry edge over at most four independent
inputs and sixteen combinations. Repeated uses of the same SSA input
share its value through simultaneous updates. Each computed
word is exact or unknown. A load or an opaque call may produce an
unknown word without discarding unrelated scalar counters. Every
choice must exit or repeat an abstract state. A missing condition or
an exhausted budget discards all observations for that loop.

The joined ranges describe each instruction at the point it executes.
In particular, the last value assigned before an exit need not reach
a read at the top of the loop. These ranges can refine an index, but
the allocation and lifetime proofs still require their own evidence.

A proven trip count limits travel of sibling arguments. Their
initial range and worst-case travel must fit in an unsigned word before
the solver can narrow a header or preserve unused physical capacity.
Descending sweeps propagate these invariants through the loop body.
When the enclosing loop tightens the starting position of an inner
cursor, the next sweep joins all reachable entry edges again. It can
add the proven nonnegative travel to that tighter entry range only
if the sum cannot wrap. This keeps the relative demand and the
absolute memory bound separate.
Unknown updates, untracked edges and exhausted traversal budgets for
a candidate provide no evidence for that candidate. A nested loop may
forward a local if it never writes that local on any returning path.
The analysis does not assume that dynamically loaded links point to
valid records, or transfer allocation lifetime through pointer arithmetic.

## Region inclusion and deferred reservations

`proof_inclusion.zig` follows unsigned order between immutable values.
Each path retains a minimum distance to the endpoint. For example,
`x < y` and `y < end` leave at least two units between `x` and `end`.
Known low bits can strengthen each gap. Distances add along a path.
Separate paths to the same value contribute only their maximum.
An advance within that distance cannot overflow or pass the endpoint.
An addition used to derive a distance must first exclude carry.
At a join, a selected upper bound must work for both alternatives.
A minimum can use either operand's upper bound. A subtraction can use
its first operand's upper bound only after excluding underflow.
For a region of length N, a slice starting at D with length L must
satisfy both D <= N and L <= N - D. The checks can occur in either
order. The second comparison alone cannot exclude subtraction underflow.
Physical capacity and membership in a live allocation are separate facts.
The latter also requires the correct memory and allocation epoch.

For a static view, `proof_static_path.zig` can follow a displacement
such as `p + (i - j)` even when the difference can be negative. It
checks the lower and upper endpoints using widened arithmetic, including
the limit on representable pointer values. The original pointer still
needs a known origin. For records, the two index terms are projected
separately so a borrow in the difference cannot change the field offset.

`proof_windows.zig` projects remaining capacity through unsigned guards
on immutable values. The exclusive end is a valid cursor with zero
readable bytes. A strict comparison supplies at least one additional byte, or one
unit of the endpoints' common power-of-two alignment.
`proof_strides.zig` uses a quotient bound to show that multiplying a
count by its stride fits the available bytes. An index below that count
selects a complete element. This needs the same stride and a proof that
the multiplication cannot wrap. A bound on a wrapped product alone
cannot justify the element access.

`proof_endpoints.zig` compares a bulk operation's end with the end of
a known physical range. It cancels equal terms and uses each remaining
term at most once. It expands sums on the capacity side only after
ruling out carry, and differences on the request side only after ruling
out borrow.

Function summaries intersect inequalities across normal returns. A
global limit can preserve an earlier limit or cover a returned offset
plus an argument length. These facts survive hidden padding when the
analysis can bound it and rule out carry. A successful reservation of
the limit establishes physical capacity for covered spans. Planning
alone grants no capacity. The search visits at most 64 expressions per
closure and drops additional candidates without assuming an ordering.

The report's `endpoint_relations` counts monotone function/global pairs
and returned spans by function, global and length argument. These counts
describe summaries, not allocated objects or proven accesses.

## Page boundaries and residue sets

`proof_residues.zig` tracks the possible low six bits of each integer
as a set of residues modulo 64. It unions alternatives at control-flow
merges, call entries, returns, global assignments and resolved word
loads. External inputs and unsupported operations admit every residue.
For right shifts the solver keeps the low bits that survive the
shift and admits every possible combination of incoming high bits
unless the operand is known more precisely. `proof_scales.zig` tracks
zero and each power of two separately across branches, calls and
unsigned shifts by a literal. This keeps the actual sizes of recursive
subdivisions even when their low bits coincide. A comparison can remove
a stopping size only on the edge that excludes that exact SSA value.
A non-dyadic size discards this additional precision. The resulting
residues can trim both endpoints of intermediate SSA intervals
before arithmetic and again at the access. An empty intersection
never supplies a containment proof.

After the disjoint interval analysis converges, Waz projects each
interval onto the low six bits before taking the outer bounds. A fresh
solve applies the resulting sets to SSA definitions, including loop
parameters and individual call results. For example, when `tag < 5`,
the expression `((x << 6) | tag) & 63` yields a value from 0 through 4
even when a helper packs the word. Every caller contributes to the
bound. The independent verification pass builds its own sets.

For a write of at most `w` bytes at offset `k`, an initializer covering
`[a, b)` can be affected only by
a nonempty write whose raw start is between `a + 1 - w - k` and
`b - 1 - k`, inclusive. The analysis intersects that interval with the
possible starts and checks the residues within each remaining part.
For loads from a known data segment, the same test excludes unreachable
starting bytes before decoding the values. Unknown residues permit all
starts.

For a read with a proven initializer, Waz can also record the residues
of the values it decoded. A fresh solve carries that set through block
arguments and function calls. For example, if a table contains only
0, 5 and 66, masking a lookup result with 3 gives at most 2. Using
only the interval from 0 to 66 would also admit 3. If the table could
have changed, the verifier cannot use its original contents.

On the zero edge of `x & mask`, every bit selected by the mask is
clear in `x`. The unsigned upper bound is the complement of the mask,
and the low six bits restrict the possible residues. A zero OR implies
that both operands are zero. The opposite edge carries no such fact.
The solver publishes only a closed fixed point. Exhausting the iteration
budget leaves the ordinary interval analysis in place.

Intervals can exclude impossible endpoints even if the alternatives
have no common alignment. After a successful scalar operation, the
minimum distance from any possible end to the next multiple of 64
also fits in physical memory because Wasm pages are multiples of 64.
Only the pass using prior accesses may consume this additional space.
It cannot enlarge a logical allocation.

## Memory SSA

`memory_ssa.zig` builds a sparse graph of definitions, block-entry
merges and uses. Each store or call links to the preceding version.
For each reachable i32.load, the analysis asks which full i32 stores
reach that address. The worklist tracks the memory index, SSA address
and displacement. It translates block arguments along predecessor edges
and deduplicates identical demands in loops. It skips unrelated writes
only when the memories or byte ranges are disjoint. A constant-length
memory.copy can redirect a demand to its source in the pre-copy version.
For an unmodified scalar or vector load stored in the same basic block,
the corresponding version is the one immediately before the load.
The entire requested field must fit in the copied bytes. For example,
an i32 read of the upper half of an i64 transfer follows the source at
byte displacement four, even if a later store changed that source.
Caller lookup keeps the source memory index with each address, including
when two incoming paths use the same offset in different memories.

After the first range pass, `ssa_footprints.zig` tests unresolved word
reads against absolute write footprints. A call is transparent for this
read only if its transitive write set misses every possible byte. The
analysis closes recursive calls before using a result and discards the
footprint when a copy changes the demand. The provenance pass keeps its
own SSA rows for these additional definitions (`refined_words`). They
cannot justify the earlier range facts or change the original histogram.

`ssa_address.zig` normalizes sums, differences, constant products and
constant shifts into a displacement and scaled SSA terms modulo 2^32.
Every incoming edge substitutes its block arguments. Global reads can
share an identity only when the function and its callees cannot change
the global. The common power of two dividing the coefficient differences
can separate fields even when two array indices are unrelated. If an
intervening store can replace the entire word or miss it, both the new
and earlier definitions contribute. A possible partial overwrite stops
the search. Modular equality identifies content on successful accesses
and never justifies the bounds of the accesses themselves.

The same backward walk projects call results and write footprints onto
entry parameters and stable globals. Every i32 result is checked independently. Each
reachable normal exit must agree on its expression. Tuple projections
retain their own SSA IDs, so an unrelated opaque result cannot supply an
address for a sibling or prevent a valid summary. A trapping branch
has no return value. Calls keep their write effects even if the result
is known. A write's address and length travel together along each edge,
so paths cannot exchange bounds. A repeated loop demand must match the
entire tuple and every reachable entry must still be visited.

For a loop-header load with a closed set of reaching stores,
`proof_induction.zig` joins the values entering the loop and traces
each in-loop update back to the load. The step interval includes zero
to allow skipped updates. A proven upper bound on back edges limits the
accumulated change. Uncontrolled writes, unsupported cycles or possible
wraparound prevent that refinement. No allocation identity is inferred
from a numeric recurrence.

Nested loops contribute the union of their back-edge changes, including
zero iterations. The final partial iteration is traced separately.
A write after an early exit can still reach that exit on the next
iteration. A cursor paired with a decreasing counter retains a physical
window only when every back edge consumes enough bytes to cover its
advance without unsigned underflow.

All paths must resolve. An unresolved alias, partial write, call that may
modify the memory, or exhausted search budget prevents forwarding.
For a field inherited from a function's entry, provenance can consult
one level of direct callers if all bodies are available, the reader has
no external entry and every call supplies a complete definition.
The numeric solver joins local definitions using their definition-time
bounds. Neither pass revives an allocation or bypasses an epoch check.

For a stored bump allocation, the lifetime walk goes back to the value
at each defining store. Each value must satisfy the entire byte demand.
The walk checks that the cursor can only advance between store and load.
For direct calls this includes both the caller up to the call and the
reader up to the load. When the endpoints are outside the entry block,
the preservation check conservatively covers the whole function.
An indirect chain of stores without a complete epoch history cannot
establish this proof.

The report's `memory_ssa` counts reachable word loads. `forwarded` counts
local resolutions, with `cross_block` and `multiple_definitions` as
subsets. `caller_forwarded` counts additional caller resolutions. The
other counters describe why the local search stopped. These counts
are distinct from the number of memory accesses whose address depends
on a load. A single unresolved load can affect many access sites.
For a representative unresolved word load, the provenance frontier
includes the local search stop in `memory_stop`. This is one witness,
not an exhaustive list of dependencies.

During scalar propagation, each result slot is also replayed with
the arguments of its own call. Nested calls retain their caller and
return index, including tuple results. Every reachable normal return
contributes to the join. At a depth or work limit replay keeps the
already established interval. This step neither identifies an object
nor assumes that an invocation leaves storage unchanged.

## Loop-local partitions

For a loop argument with a small closed range, Waz can analyze each
possible header value for one visit. Other header arguments start with
their unconditional bounds, including effects from earlier visits. A
nested loop joins its own back edges to a fixed point. The enclosing
back edge never feeds a partition into the next visit. This preserves
correlations between an offset and a count selected by the same loop
variable, including a count returned through an integer helper.

Only the join over all header values can tighten an interval inside the
loop body. An unresolved definition keeps its unconditional interval.
Running out of work or failing to converge discards the whole split.
A smaller interval still needs an independent allocation witness.

The same block solver can start at a function entry. A bounded region
of the call graph is seeded with every incoming call from outside.
Each tuple retains its constant positions. Tuples with matching
constants can merge overlapping intervals componentwise. Disjoint
or merely adjacent intervals stay separate. A closed set of address
alternatives can also refine an access without changing its extrema.
Each invocation also propagates possible low bits through the active
control flow. These masks must stabilize on all back edges before
they constrain alignments or are passed to another invocation.
A loop input still gaining residues late in the iteration widens to
the residues allowed by its closed intervals. Unrelated values keep
their own masks. Failure to reach closure discards all tentative masks.
Solutions for different caller depths are intersected only after
each region has independently closed its incoming edges.
A widened tuple is evaluated again, including when a recursive call
changes its own input. Only a closed worklist can refine the target.
External entries remain open. A missing argument, an incomplete call
graph or a resource limit leaves existing bounds in place.

## Repeated tests of a stable value

Branches and selects can test an entry parameter or the result of an
instruction outside all loops. Copies must agree on a single producer
across all reachable predecessors. Two reads of the same address count
as different producers. Waz partitions the value by equality to a
constant or by an unsigned threshold. Reversed comparisons and
complementary conditions such as `x <= 42` and `43 <= x` share a cut.
A test of zero can use the value directly or apply `i32.eqz`. For each case the verifier follows all compatible edges,
including loop backedges and paths that bypass a test. It joins the
two results at each instruction before publishing unconditional bounds.
When only one case reaches an access, the verifier traces its address
through compatible joins and selects. It can use a single relocation
only if all reaching definitions agree on that instruction. Numeric
equality alone cannot distinguish views with the same starting address.
Extent and escape checks still apply to the selected object.
No check or branch is emitted for this analysis.

## Initialized ranges

`proof_storage.zig` tracks bulk writes with a singleton destination
and a constant length in a defined memory. A read's `initializer` is
an index into `sites`. The same write must cover the entire read on
every reaching path. If a write to another field prevents a proof for
the full initializer, the verifier repeats the analysis on the byte
interval required by the read. It includes every possible start and
the full width. A store that may touch even one required byte, an
unknown call or a tracked cursor update invalidates the evidence.
A copy reads before its destination takes effect.

For a fixed destination, `proof_vector_bytes.zig` interprets a
`v128.store` as sixteen unsigned byte intervals. Lane shuffles, masks,
unsigned clamps and arithmetic can bound individual lanes even if some
operands are unknown. A wrapping operation that crosses a byte boundary
widens that lane to its full range. A scalar load must have a reaching
definition for every byte it reads, including the instruction offset.
After numeric propagation narrows possible addresses, the verifier can
repeat the reaching-definition analysis up to twice. Each pass uses
only bounds established before it began. These bounds describe values
and cannot establish a new allocation or extend a borrow.

Function summaries describe the output for both empty and full input
sets of definitions. The analysis computes normal returns to a fixed
point, then intersects incoming definitions across callers with empty
inputs at external entries. The count `safety.reads_from_initializer`
is separate from live allocations because a write may initialize only
part of an object.

The scalar replay and the disjoint interval solver both evaluate
`i32.clz`, `i32.ctz` and `i32.popcnt` on the input of each invocation.
The zero argument is included. In particular both zero counts can
produce 32, so a subtraction from 31 can still wrap.

For a mutable global read, Waz walks backwards to the last assignments
on all reachable paths. Each query summarizes the possible last writes
of each callee and whether any normal return preserves the incoming
value. A preserving path resumes the search at the matching calls,
including calls waiting on a recursive summary. Only a search that
reaches the original function's entry without a write needs to join
all its possible callers. When a search reaches
an external entry or cannot close, it discards the partial result.
For a private cell with a known initializer, a second analysis joins
that initializer and every store in the linked module, including
stores preceding a trap. Missing writer information or an exhausted
budget discards this fallback. For recurrent updates, Waz proposes
unsigned lower and upper bounds for the reads and loop parameters
together. It checks each proposal against every reaching assignment,
including initializers. Each read used in the induction precedes the
write it supports. A private argument joins all callers in a closed
graph. A call result joins all normal returns for its own position,
including results from recursive calls. If the returned word is at
least a parameter on every normal exit, the call inherits that
argument's lower bound. The reverse relation propagates an upper
bound. A checked non-wrapping extension inherits the lower bounds
of both operands. These relations participate in the
induction and its final replay, so an unrelated caller with a smaller
argument need not weaken an otherwise monotone cursor. Exported
arguments retain their original bounds. Each SSA definition
has one equation, including joins on back edges. A branch that rejoins
another path shares the same predecessor equations. At each join the
verifier restricts the incoming operand by comparisons on its own edge
before taking the union. Both bounds participate in the induction.
For a cursor that can be zero, the analysis also tracks a lower bound
on its positive values. A join of zero and a position in `[300, 400]`
can thus prove a lower bound of 300 on a branch that excludes zero.
The separate bound is checked in the same replay before any interval
is published. After replay, a bounded descending pass revisits guards
using the proven intervals. This lets later iterations supply a first
positive value without losing precision on the zero-only entry edge.
None of these numeric facts establishes that the pointer is live.

For example, a proposed upper bound can exclude carry when deriving
the lower bound of a sum. The final check replays both inequalities
after every dependency has stabilized. A failed
invariant check publishes no inductive facts. Repeated changes widen
only the affected endpoint. Its dependents are queued again, including
self references and back edges.

A relocation on a memory instruction identifies the accessed object.
A scalar read from it can serve as a displacement from a separate
typed base. Waz still requires a bound for the entire access, including
the instruction offset and width, and a separate origin for the base.

A partial zero fill can imply a conditional address bound. When a load
would fit entirely inside a known zero suffix for every start at or
above an offset, a nonzero result implies a smaller offset. Waz checks
that the fill reaches the load and follows the tested value together
with its index along each incoming edge. This implication establishes
neither initialization of the preceding bytes nor ownership.

A byte array can also have an initialized prefix of variable length.
For a read at index k, Waz works backwards from a demand for k + 1
bounded bytes, capped at the end of the possible read range. A bounded
write to index k reduces this demand to k. The proof translates counts
through SSA edges, checks both outcomes of predicates and requires the
empty prefix at entry. An earlier visit to the read can discharge a
shorter demand. Intervening writes must preserve the bound, including
writes through calls. Unknown effects or exhausted analysis budgets
leave the original range unchanged.

A helper can return the smaller or larger of two integers. The SSA
analysis recognizes a select when it compares the same two operands.
It checks every normal exit for each return position separately and
preserves the comparison's signedness through wrappers. Each caller
applies that operation to its own argument ranges. For example, the
unsigned minimum of either 7 or 1007 and a cap of 399 can only be 7
or 399. The analysis can therefore exclude the intervening bytes.
Different argument pairs or different orders at two exits prevent
that summary. These numeric facts cannot establish a borrow.

For an unsigned cursor advance `p + min(n, stop - p)`, Waz bounds the
sum by `stop` only after proving `p <= stop`. It follows the cursor and
remaining count together through predecessor edges. An increment before
the subtraction consumes the corresponding amount of slack. A back edge
needs its own guard or an independent bound. A guard on the first
iteration cannot justify later increments. The same rule bounds the
exclusive end of a bulk transfer without separating its operands.

A bound learned after a call or load can enter a loop through a value
copied unchanged on the back edge. The later storage analysis revisits
the same copy cycles as the first dataflow pass. It joins all incoming
values from outside the cycle and uses their interval for every copy.
This does not identify two iterations of the same instruction with
each other or transfer an allocation's lifetime.

Affine address expressions are evaluated in the i32 residue ring. For a
scaled interval the sign of the shortest coefficient determines which
endpoint contributes to its starting residue. The width never wraps.
Scalar propagation takes an unsigned hull, while the final address pass
keeps the two pieces of a wrapped interval separate. At joins the pass
substitutes all terms along the same edge, including affine call results.
At a loop or an exhausted budget it includes the full remaining interval
at that frontier. Numeric refinements cannot establish a pointer's origin.

For a dynamic request, Waz subtracts the required end from the reserved
length. It accepts the remaining space only when its unsigned interval
does not wrap and adding it to the largest required end cannot overflow.
This allows signed coefficients to cancel while the displacement and
access width still have to fit as byte counts. For an unsigned maximum
in the request or an unsigned minimum in the demand, Waz can substitute
one operand and bound the nonnegative difference separately. The SSA
operand must refer to the same value at the comparison point. This rule
covers overlapping moves where either end can be the larger one.

For a cursor moving in one direction through a fixed relative view,
the loop entry and its invariant stop can bound the whole traversal.
Waz requires a nonwrapping step, an unsigned comparison of the updated
cursor on the back edge and an unchanged stop on that edge. It checks
both endpoints against the same reservation and checks the entire loop
for rebinding. The reported span includes the intermediate bytes even
if both endpoints happen to have the same alignment.

For a flexible frame, a helper can take the origin and the end as
separate parameters. Waz traces the address back to the origin through
nonwrapping increments. It also solves for the upper bounds that hold
on every incoming edge. Either the incoming value or an unsigned
comparison on that edge can supply a bound. This preserves both arms
of a clipped limit. An initial access at the origin only needs to fit
in the fixed prefix. A later access may start as far as the end
parameter if its width and offset still fit in that prefix.

Every caller must bind those parameters to the same unchanged base
and a length covered by a reaching reservation. If the caller also
reserves a later range, Waz requires the exact original request and
checks that the later range starts beyond the whole frame. A rewind,
a conflicting reservation or an unfinished fixed point leaves the
access unproved.

A helper may also receive a slice that starts partway through a frame.
Waz follows the base and byte count together through forwarding calls.
For a guard of the form `index <= length - batch`, the subtraction
must be nonwrapping and the batch must cover the full access, including
any immediate offset. The checked limit can itself be bounded by
another value. Waz follows unsigned comparisons back through the SSA
arguments on each incoming edge until it reaches the length parameter.
A loop back edge can preserve that relation only if the initial entry
also establishes it.

Each caller must reserve enough space for both
the displacement from the frame base and the slice length. A change
of frame or a rewind along the forwarding chain invalidates this proof.

For nested calls, the outer limit must bound both the cursor and the
clipped stop passed to the inner walk. Waz follows the two arguments
together at every call. It can discard a control edge if the predicate
has a known truth value in the current invocation set. It recomputes
reachability before joining the remaining paths. It checks the lifetime
through every intermediate function, including functions that forward
the same arguments through several different calls.

In a closed direct call graph, the constant control analysis can rule
out individual calls when joining arguments and binding a walk to its
owners. It uses no inferred address bounds. A walk still requires a
reachable owner and a valid frame at every feasible invocation. Every
access remains in the report, even in blocks with no reachable caller.

For a flexible frame, the backward walk keeps the required end and
the block that must be reachable for this demand. At a function entry
it checks each direct call with the arguments at that call site.
An optional argument may bypass the read entirely. Waz can skip that
call only if its closed numeric solution rules out every incoming edge
of the target block. An unknown solution keeps the call. When the walk
continues into the caller, the forwarding call becomes the new target.
The proof still requires a reaching reservation and checks the lifetime
from that reservation to the access.

Two cursors can use one limit if their order holds on entry and survives
every loop edge. Waz checks paired SSA arguments on each predecessor.
The trailing cursor must advance by at most the leading cursor's step,
and neither addition may wrap. At each call the trailing argument must
lie between the enclosing frame's origin and the leading argument.
Across all enclosing calls the minimum possible origin also bounds
the raw address before the instruction offset. This numeric bound
can separate two addresses even when a later reservation makes the
original frame's lifetime uncertain. It does not establish that the
frame is live.

A caller can reserve one frame for several adjacent regions and pass
a cursor and a stop to a helper. Waz keeps each call site separate. It
checks that construction precedes both address reads and that no path
to the call replaces the frame or changes its anchor. A loop or branch
between the reads and the call must preserve the same allocation on
every arm. To cover a load that reaches past the stop, the verifier
uses the minimum size of the other addends in the reservation. Their
maximum sizes must also leave enough room for the sum to avoid wrap.

An indexed table can carry earlier cursor values across iterations.
For the full footprint of a word load, every caller must first fill
the table with a known byte. Waz excludes the repeated-byte value
at the use, by an interval or a dominating comparison. It checks all
overlapping writes in the invocation and its callees. Each must be a
whole aligned word in the same invocation, derived from the same
frame parameter. A partial update, a write from another invocation,
or an unguarded sentinel prevents this inference. The table proves
only a lower bound. A separate upper bound and an uninterrupted
frame lifetime are still required.

The same order analysis bounds a difference before a shift or return.
For `cursor - start`, each step must preserve the lower bound. For
`stop - cursor`, Waz also checks the order on entry. A guard on the
latch alone says nothing about the first iteration. A bound on
`cursor + step` applies to the cursor only when the addition cannot
carry. These facts flow into callers through the usual range analysis.

For a read at `cursor - n`, Waz can follow the cursor and the step back
to a guard on `n <= cursor - start`. Another proof uses a strict advance
past the start and the smallest positive step on any path. For example,
after steps of four or six, a cursor that has advanced can look back
four bytes even though it is only known to be aligned to two.

When the reaching write is a `memory.init` with a constant source index,
Waz can read the corresponding bytes from the passive data segment.
For `memory.fill`, it can use the low byte of a constant fill value.
The verifier joins all possible little-endian i32 loads in the interval,
including unaligned starts and sign extension, then propagates the bounds
through arithmetic, selects and control-flow joins. The solver also
joins every reachable argument for private functions and propagates
each return slot separately across all normal exits. A comparison
against a global also applies to a later read along mandatory edges
until a possible write to that global or one of its aliases. Each sweep visits
shared SSA expressions once. It intersects only with bounds that already
hold on every execution, including all incoming loop edges. Stopping
early retains a conservative result. For example, a byte lookup
that can only produce 0 through 3 can index a four-element array after
scaling by the element size. The array still needs its own origin and
extent proof. A copy, a missing definition or an exhausted scan budget
provides no new bound.

[Verification guides](../memory.md#verification-guides) · [All guides](../README.md)
