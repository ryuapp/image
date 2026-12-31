# Symbolic bounds and calls

For a symbolic check, `proof_query.zig` lowers the relevant facts into
one flat obligation in `proof_ir.zig`. Operands index earlier words.
The goal distinguishes linear memory, an allocation extent and a data
segment. Only linear memory admits page-capacity evidence. For example,
a completed access ending at byte offset 65537 establishes at least
two 64 KiB pages, even though it says nothing about the size of the
allocation. The IR validator checks references and clause kinds before
`proof_smt.zig` renders a counterexample query. `proof_report.zig`
manages solver runs and the report. None of these obligations are
emitted as Wasm instructions.

Each proof concerns the physical bounds of one linear memory. Address
arithmetic wraps at 32 bits. The immediate offset and access width are
added to the resulting address in 64 bits.

| Status | Evidence |
| --- | --- |
| `constant` | Fixed range within the memory's initial pages |
| `interval` | An unsigned range fits the initial pages or a tracked live allocation |
| `dominated` | A previous successful access, checked growth or caller guarantee establishes capacity |
| `smt` | Z3 returned `unsat` for the out-of-bounds condition |
| `unproven` | Insufficient information, skipped obligation, or inconclusive result |

For an SMT query, `prior_access` records inclusion of a local capacity
fact. For transitive dependencies use `independent` below. A memory can
grow but cannot shrink. Proofs
using prior accesses apply only when execution reaches the instruction.
They do not establish that the earlier access succeeds.

The report also includes `without_prior_access`. This lower bound comes
from a separate run that ignores all capacity facts derived from successful
loads, stores and bulk operations, including facts propagated through calls.
This run has its own SMT obligations. The two analyses can run concurrently.
They read the same linked IR but have separate summaries, scratch storage
and memoized results. The verifier joins them before merging sites and
admitting queries in a fixed order. If a worker is unavailable, both
analyses still run sequentially.

Each site proved without prior accesses has `independent: true`. This
distinction concerns physical capacity only. Only `live_allocation` marks
sites where the pass also established a live extent. The diagnostic
`allocation_origin` describes the address before the width check.
`direct` includes pointers with a tracked remaining extent after an
offset. `derived` retains a chain of offsets to check against the original
extent. `expired` means the lifetime may have ended, and `other_memory`
means the memory indices differ. `none` includes static data as well as
pointers whose allocation could not be traced.

The linear-memory counts include the destination of `memory.init`.
Its separate `segment_source` field checks the offset plus length against
the guaranteed available bytes of the decoded data segment. The bound
is zero for active segments and segments with any linked `data.drop`.
When independent upper bounds are too loose, the verifier replays
complete caller sets and checks correlated offsets and lengths with a
64-bit sum. Source queries and caller counts belong to `segment_source`.
For example, an offset masked to 0..7 and a length of 8 minus that
offset fit an eight-byte segment, even though the two maxima sum to 15.
Unsigned minima and maxima expressed with `select` retain their operand
relationships. Signed comparisons require both operands to be nonnegative
before they can justify unsigned ordering. A minimum retains physical room
from either operand, even when only one operand has a known endpoint.
The other operand can be smaller and belong to a different allocation,
so this does not transfer its ownership or lifetime.
The source does not contribute another linear-memory site. A successful
bulk operation can narrow later offsets and lengths using a memory's
declared maximum or a fixed segment size. Neither endpoint can justify
the other in the same operation.

A later branch on the original base or length can increase the minimum
page count for the completed range. The verifier uses immutable value
identities, so replacing a local cannot transfer that evidence to a
different value. For a checked range of length `n` and an index `i < n`,
the distance to the end is at least the common power-of-two alignment
of `i` and `n`. This proves physical room only, without reviving a borrow.

The verifier can summarize up to twelve physical intervals per function
entry and exit. It expresses the base and byte length in terms of the
original parameters and the globals current at that boundary. The
verifier first installs the corresponding global values, then binds the
expressions. A previous read of a global cannot stand in for its current
value after a replacement.

For a single result the verifier also intersects physical ranges
separately for zero and nonzero returns. An ambiguous exit contributes
to both sets. The caller binds the expressions at the call and activates
them only when a branch establishes the matching result. A wrapper can
forward the same immutable result. These ranges carry no ownership or
allocation lifetime.

For floating-point values the tracked integer is the result of signed
saturating truncation to i32. This projection preserves copies, selection,
exact promotion from f32 to f64 and signed i32 conversion to f64.
Trapping signed truncation agrees on normal exits. NaNs project to zero.
General floating-point arithmetic and bit reinterpretation remain unknown.

Entry facts must hold at every call to a private function. Exit facts
must hold on every normal return. For a scalar access through a compound
address the shortest common prefix survives the join. A different return
path or a missing caller fact can remove a relation. These facts never
establish the lifetime of an allocation. The independent pass builds its
own summaries without relying on earlier successful accesses.

For an interior pointer the verifier projects the remaining byte count
onto the arguments visible across a call. For example, a caller can
allocate `prefix + n` bytes and pass `base + prefix` and `n` to a helper.
The helper can infer an extent of `n` even if it never sees `prefix`.
The same projection applies to returned pointers, globals and tracked
memory fields. If the exact expression uses an unavailable local,
a guaranteed lower bound can still survive the boundary.
The verifier checks that the displacement and suffix are nonnegative
and their mathematical sum fits a memory32 word before cancelling terms.
Only formal indices, constants and operations are stored in the projected
expression. Each invocation rebinds them to its own values.

Physical ranges and live allocations use separate evidence. A live
suffix requires an unexpired displacement chain in one memory, rooted
in the same extent. A physical range alone grants no allocation lifetime.
When the caller or return paths disagree, only common guarantees survive.

Up to twelve common comparisons per entry and exit can also relate
parameters and globals. The verifier reconstructs both operands and
the branch direction. Comparisons that depend on an unavailable local
or disagree across paths are dropped.

When replaying an indexed address, `proof_scalar_slice.zig` retains
the branch restrictions on a forwarded parameter. It evaluates the
other operand of an unsigned comparison or equality with the same
caller's arguments. This pairs each table with its own count even
when a wrapper forwards the address through another helper. Only
mandatory predecessor edges can contribute. At a merge or a replay
budget limit, the solver keeps the bounds already established.

For private functions with at most twelve direct calls, the verifier
can replay the body separately with each caller's arguments, path
conditions, memory facts and allocation epochs. The ordinary summaries
include every syntactic call. Replay accounts separately for calls cut
off by control flow or disjoint condition intervals. It requires at
least one reachable caller. Each access must also be reachable in at
least one replay, and every replay reaching it must establish its bounds.
Temporary facts and dynamic spans from a taken branch are restored to
their previous state before analyzing fallthrough or another table arm.
Starting with the ordinary
summary pass, up to three more rounds propagate these snapshots through
private wrappers. Calls carrying an allocation or a derived pointer can
trigger three further rounds. Only changed callers trigger expansion,
but every incoming edge participates each time. If a caller has no complete set of snapshots, its
ordinary body contributes all its calls with the original summary inputs.
This allows other callers of the same helper to specialize independently.
Each expansion must cover every incoming edge with at most twelve
contexts in total. If full expansion exceeds the budget, reserve one
slot per direct call and specialize whole caller families in ascending
order of additional cost. Other callers use their unrestricted inputs.
This mixed replay may establish bounds directly. The previous complete
family remains available for deeper propagation and solver queries.
Recursion cannot trigger unbounded replay. The solver checks
whether **any** caller admits a counterexample. A missing obligation
disables that proof. Public roots retain unrestricted inputs.
`call_contexts` records the number of contexts used for an additional
proof or solver query. The address and width columns and
`allocation_origin` still describe the merged entry state.

For larger families a separate pass streams complete caller contexts
through private callees. It retains one source invocation and one
callee replay at a time, then intersects the evidence for each reached
access. Missing edges cancel the proof. An access that no context
reaches receives no credit. This pass adds no solver assumptions or
queries. It skips the entire family if it would exceed 256 contexts
or 131,072 callee instructions across those contexts.
If no remaining context can improve any bound, lifetime, segment or
joined witness, the verifier can discard the entire partial replay.
Only a complete family can publish new evidence.

Private functions taking two to 32 parameters also retain argument
tuples independently of replay. Each tuple ties the actual arguments
to their page counts and live extents at one call. A guard on a parameter
can refine its siblings. The verifier can also evaluate address and
width arithmetic separately for each feasible tuple. For this check
`call_contexts` counts the calls represented by the entry summary.
The sixteenth tuple includes every further call by conservative union.
An extent can refer to a sibling argument or return value. Merging rows
keeps this relationship only when every contributing row relates the
same slots in the same memory. The solver computes the exclusive end
in 64 bits before rounding up to a page boundary.
Every feasible tuple must cover the access. A rewind invalidates its
allocation evidence even if the physical memory remains available.

During scalar replay the verifier computes the exclusive end of a
bulk transfer within each invocation before joining the results.
A copy has separate source and destination ends with a shared length.
An unknown operand retains the unconditional bound. The verifier
publishes the endpoints only after closing the complete call region.
They constrain the accessed bytes without changing the maximum length.

For separate caller replay, the verifier shares 24 KiB across the
distinct counterexample formulas for up to 12 callers. If they exceed
that budget, it discards the entire replay query.

For physical memory queries, the proof IR can retain alternative rows
of argument or return values. The solver considers the bounds, alignment,
available bytes and page count of each row together. Independent calls
use separate groups. Identical projected fields share the smaller page
count. The projection budget is 96 fields per query. Exceeding it omits
an entire constraint, never individual alternatives. These rows do not
establish allocation lifetime or the size of a data segment.
For scalar stores and exits, disjoint ranges can still constrain an
address when all rows have the same page count. The verifier checks
for gaps in their union and skips redundant scalar projections when
the query already includes the corresponding tuple bounds.

For modules with up to 64 memories, `proof_pages.zig` checks page
lower bounds by induction across calls and global state transitions.
It seeds public entries, disconnected functions and ranges overlapping
the initializer with their ordinary bounds. Other entries can propose
stronger bounds. Each call and each write weakens any candidate it
cannot establish, including every overlapping global range. A complete
pass must validate all candidates without changes before any are used.
The same pass checks bounds conditional on a private argument or a
function result. For each call and normal exit, it meets all overlapping
source and destination ranges. Public parameters receive no candidate
from internal callers. This
allows a loop to dispatch on a returned global and carry a capacity
guarantee across state transitions. An exit with no matching source
partition contributes only the capacity known on that path and facts
implied by its guards.
Changes to incoming pages or argument cases schedule a visit to the
callee. Changes to outgoing pages or result cases schedule its callers.
Changes to a global case schedule readers of that global. These edges
only determine the work order. After a partial pass stabilizes, the
verifier checks every candidate again. Only a full pass without any
decrease can publish the proposed bounds.

If this takes more than 32 passes the ordinary bounds stand. The proof
uses the fact that linear memories cannot shrink. It grants no borrow.
Subsequent summary rounds can merge ranges. The verifier retains
validated page floors by splitting each new range at prior endpoints.
It meets all covering prior rows per memory, leaves gaps unchanged,
and keeps the fresh summary intact if the split exceeds the row budget.

A separate induction checks normal returns from recursive calls.
Removing zero-indegree functions repeatedly excludes acyclic callers
that cannot participate in a cycle. The remaining functions with
complete exit summaries propose a page bound per memory, starting
at the declared maximum. Each normal return weakens that bound.
The hypothesis applies to smaller finite call trees, with entry and
global facts held fixed. A stable pass must check every return edge
within 32 iterations. Otherwise no proposed return bounds are used.
Once those bounds stabilize, a single reverse topological sweep
rechecks the peeled functions. This propagates improved page floors
through arbitrarily deep acyclic call chains. Each function meets all
normal exits, including early returns. If no exit was observed, the
previous summary stands.

For a global initialized to zero, observations separate zero from
nonzero values. A nonzero sum requires at least one nonzero operand,
so the weaker of their page guarantees applies. A nonzero product
requires both, so either guarantee applies. An unsigned upper bound
on a nonzero operand must also be nonzero. These implications use
the original expression identities even after a global is reassigned.
The same implications apply on a branch testing a computed word.
Inverse arithmetic bounds also filter the page alternatives of each
source read, including a global read used directly on the stack. For a
signed comparison the verifier first projects the allowed signed range
onto the unsigned interval of the operand. It keeps both pieces when
the interval crosses zero.
Exhausting the traversal budget contributes no additional pages.

The verifier also partitions paths at individual `if`, `select` and
local `br_if` instructions outside loops. Each executes at most once
per invocation.
Both outcomes include paths bypassing the decision. Both operands of
`select` execute before the decision, so the discarded operand still
needs a proof. A linear scan ranks up to ten decisions, favoring
changes in capacity. If the first two both involve capacity changes,
they are also checked together in all four combinations. Ranking
cannot establish a fact. An access needs at least one visit and a
proof on every path that reaches it.

For a split with unresolved paths, the verifier joins their
counterexample formulas with logical OR. A missing formula on any
unresolved path disqualifies the entire split. The verifier keeps
the shortest complete alternative within 24 KiB per site and queues
it after ordinary and caller queries. The report records `path_query`
and `independent_path_query` separately. Only an unsatisfiable result
proves the bound.

`proof_updates.zig` summarizes up to eight global writes for functions
with at most 24 parameters. Each expression can use the global's entry
value, immutable arguments and a single return value. The recipe must
agree on every normal exit. If a guard already refers to the updated
global, the verifier retains that identity and adds the equality.
Reserving the unsigned maximum of several ends covers each end, so
the caller can establish multiple physical ranges at once. Inferring
an extent from an end still requires proving the addition cannot wrap.
These relations confer no lifetime guarantees.

When a comparison precedes a global write and a reservation, the
analyzer can split an unsigned input at that boundary. It interprets
both complementary ranges from entry. The comparison only suggests
where to split. It never supplies the result of a branch. Private callees
join the region only after all non-recursive callers have joined.
On self recursion, only minimum page counts and globals that cannot
change carry over from the specialized entry. Calls keep their ordinary
return and mutation summaries. At least one path must reach the access,
and every partition that reaches it must establish the relevant bound.

A function can preserve a private global by saving its entry value
in an unchanged local and restoring it on every normal exit. Wrappers
can inherit this fact when every possible write preserves the value.
Temporary writes remain visible within the call, and restoring a value
does not undo an allocation rewind.

The analyzer propagates unsigned ranges, computed alignment, minimum page
counts, and pointer and length relationships across direct calls until
summaries stabilize or 24 rounds have run. The report records `rounds`.
At the first fixed point or after 16 rounds, whichever comes first,
the pass checks global and page invariants and feeds them back into
the remaining rounds. This lets a result with multiple return paths
use the refined input bounds. Replay intersects caller snapshots with
the common entry bounds. Only numeric bounds, alignment and page floors
are carried forward by this intersection.
Each round starts from conservative summaries. Exported functions and
the start function retain unrestricted inputs. Inferred global ranges
include the initializer and every writer.

`proof_globals.zig` also checks numeric invariants across repeated
entries. It starts with the initial globals and propagates observed
arguments to private callees. Each round joins every write and every
call into candidate intervals and low-bit alignment. After four outward
changes to an endpoint, that endpoint falls back to its ordinary bound.
Disconnected functions enter with the ordinary argument bounds. A
complete round with no changes is required before publishing any
invariant. If 40 rounds are insufficient, the pass discards the entire
candidate. These hypotheses carry no allocation identities.

`proof_capacity.zig` checks how many bytes remain after a private
global address, including when globals copy each other. It computes
separate guarantees for all values and for nonzero values in each of
the first 64 memories. A zero initializer constrains the unconditional
bound. Every writer must preserve the candidate, including writes in
other exported functions. Only a stable sweep publishes physical
capacity. If 12 sweeps do not suffice the candidate is discarded.
The minimum address plus the guaranteed span gives a lower bound on
the memory's page count. A nonzero-only guarantee is used for this
calculation only after the address has been shown to be nonzero.

For a private global, `proof_global_update.zig` can prove that a write
preserves its unsigned upper bound. It traces both operands of a
subtraction along the same predecessor edges and checks that the
amount removed cannot exceed the old value. Repeated tests of the
same global can exclude contradictory edges while the tested value
is unchanged. A direct or transitive write that may change the flag
discards that information. Initializers and every other assignment
still participate in the invariant.

`proof_balance.zig` infers unsigned sum bounds for up to 64 pairs of
private globals. Subtracting a global when assigning another suggests a
pair. The pass checks initialization and every write before using any
candidate. It checks for underflow before cancelling a subtraction.
Transferring a quantity from one component to the other must fit their
combined entry values. A write that cannot be explained this way
contributes its full interval plus that of the other component.
Sums reaching the word limit give no refinement. A later addition can
use a proved bound only while both operands still denote the current
values of the pair.

For each memory the same pass records the minimum space remaining
after a positive sum. A transfer that cannot increase the sum preserves
that space because memory cannot shrink. All other writes must supply
fresh evidence from a page floor or a checked extent. When the sum is
zero no capacity is inferred. Either nonzero component can use the
common guarantee. A bulk access can use space beyond its length to
cover the base address, since their mathematical sum is symmetric.
This says nothing about which allocation owns the bytes.

A partial transfer can debit one member before crediting another.
The debit must subtract from the source value at function entry without
underflow. The credit cannot exceed that debit, and the destination
before credit cannot exceed its own entry value. For a three-word sum,
the remaining member must also stay within its entry bound. This
preserves the sum even if the destination addition wraps.

`proof_totals.zig` proposes up to 32 three-word sums by looking for a
third private global written in a function that also writes a member
of a discovered pair. Each candidate is checked against initialization
and every function that writes any member. A credit followed by a debit
can preserve the sum if the debit covers the credit without underflow.
The verifier permits only straight-line, nontrapping integer operations
and reads between these two writes. Calls, branches, memory operations
and possible traps end the opportunity to combine them.

The resulting capacity bound applies only to bulk operations. Each
operand must decompose into constants and terms bounded by distinct
current members of the sum. A previous read of a changed global does
not qualify by its index. The constant portion must fit even when all
terms are zero unless a positive sum follows from the operand bounds.

An unsigned mask, logical right shift or unsigned division cannot
increase the left operand. A remainder is strictly below its nonzero
divisor. Such bounds preserve physical room in the same memory. For
aligned addresses, the distance to a page boundary is a multiple of
the alignment up to the page size. Rounding up a guaranteed span by
that rule never increases the recorded length of an allocation.

For the first 64 memories the pass intersects the available bytes
at each private global write, including initialization. A second
intersection considers all writes that can produce a nonzero address.
It applies only when the address is known to be nonzero or the current
page count also covers the zero case. Externally mutable globals start
unconstrained. Distinct globals defined in the linked module have
separate storage. Imported globals may alias one another. Normal
returns contribute to a common result and capacity
summary. The pass tracks argument bounds on normal exits and replays a
returned expression over parameters, current globals and up to four
memory fields if all exits agree. Predicates and accessed ranges can
also refer to these fields. A field must still hold the referenced
value at the boundary. Rebinding uses the memory index, base, offset and
width after accounting for writes. It does not imply a successful load.
Stored globals and integer fields can also carry an expression over
parameters and constants when all paths agree. Replaying these bindings
does not depend on the order in which other locations are installed.

`proof_trace.zig` follows short chains of private global updates in
execution order when the caller determines a single normal path.
For example, copying a parameter into two globals can establish that
an equality test immediately exits a loop. The trace records writes
and checked reservation endpoints until the entire call returns.
An unresolved branch, a back edge, a write to an imported global or
an exhausted budget discards the trace and keeps the ordinary summary.
The pass tracks physical capacity without extending allocation lifetimes.
It never assumes that a stored value can be read back from memory.

An unchanged local retains its expression identity across a join.
When an argument exceeds the expression budget, repeated uses of that
parameter in a pure helper share a fresh symbol for that invocation.

Summaries can rebuild conditional choices, comparisons and unsigned minima and maxima
with the actual arguments at each call. A choice needs both arms and its
original condition. The pass discards the expression if any component
cannot be named at the boundary or the expanded tree exceeds 25 nodes.
For a returned address expression, operand spans and displacements
can be reconstructed after the callee's effects have been applied.
An allocation extent is eligible only if its epoch is still current.
Joins intersect
available bytes on each incoming edge before merging page and address
bounds. Each result of a multi-value call has its own summary. If a
sibling result is the allocation length on every normal exit, the caller
recovers that relationship. For each private parameter, global and
return value the pass groups possible unsigned values by the minimum
page counts at their definitions. Forwarding the value through a call
or storing it in a global preserves these alternatives. A guard can
recover only the pages guaranteed by every matching definition. A bit
test can exclude ranges by their common high bits. A fresh choice at
a branch join can retain the page minima of both predecessors. Before
induction, overlapping ranges are split at definition endpoints and
at the zero/nonzero boundary. Each piece inherits the smallest page
count of all its sources. Each list holds up to 64 ranges, merging excess
ranges conservatively. A split that would exceed this limit keeps
the original list intact. Page counts remain valid after later writes since
linear memory cannot shrink.

For branch tables with up to 128 explicit labels, the pass analyzes
each index and the default edge separately and intersects their facts
at shared targets. Equality guards can undo a constant offset modulo
2^32. Larger tables disable return summaries and precise table edges
for that function.
Small acyclic integer expressions are evaluated with the actual abstract
arguments at each call. Replay is limited to six levels and 96 operations.
Both summary collection and final checking give unknown instruction
results fresh symbolic identities. The two passes can therefore follow
aliases of a sampled byte count without equating separate samples.
Guards on a sampled `memory.size` establish minimum pages for that
memory on the appropriate branch. The solver also uses the sampled
page count as a symbolic lower bound for the same memory, widening it
before converting pages to bytes. A bound on a logical right shift
retains all possible values of the discarded bits when propagated back
to the input. A past sample cannot give a current
upper bound. An unchecked `memory.grow` can fail and establishes no
additional pages.
The pass recognizes a trap on a failed grow and selected checked reserve
sequences. `established_pages` records a lower bound used beyond initial capacity.
If the requested page count is selected by a condition or adds a
comparison result to a constant, a successful call preserves the two
page floors under that condition. For an unsigned comparison the
cheaper arm may also bound an endpoint. The pass subtracts the largest
possible endpoint on each arm from its guaranteed capacity. Only the
smaller nonnegative slack can flow through a wrapper as a guarantee
on the argument. This grants no allocation or ownership facts.
The declared maximum page count bounds the address of an established
span. It never grants additional capacity. The pass propagates guards
back through unsigned arithmetic. It retains both possibilities when
the inverse of a wrapping translation crosses zero and neither piece
can be excluded. Splitting a reserved sum into a base and a guaranteed
span requires a proof that the addition cannot wrap.
For variable operands, `proof_arithmetic.zig` computes both inverse
intervals in widened arithmetic before projecting them to memory32.
The unsigned guard `x <= x + y` excludes a carry. The alternative
`x <= limit - y` also needs evidence that `y <= limit`. A completed
physical range can provide a bound on the sum if its memory has a
maximum below 4 GiB. At exactly 4 GiB a valid end can wrap to zero.

A completed access establishes a physical span at both operands of a
nonwrapping sum or a bitwise OR, including when one operand may be zero.
For subtraction the pass subtracts the largest possible decrement from
the guaranteed span. Unsigned underflow can only raise the resulting
address relative to mathematical subtraction. These deductions do not
grant a live allocation or replace the original access in the solver.
Repeated addresses with the same symbolic base can transfer remaining
capacity across constant offsets. A backward step needs bounds excluding
wrap. Otherwise the full unsigned forward distance must fit in the
established span.

[Verification guides](../memory.md#verification-guides) · [All guides](../README.md)
