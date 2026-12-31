# Pointer origins and offsets

## Pointer provenance

`proof_provenance.zig` builds a reverse graph over the linked SSA values.
The report lists checked allocation calls and static storage references in
`allocation_sources`. Its indices identify instructions, so repeated
invocations of one instruction share an index. Each site's `provenance.sources` lists candidate
indices. The graph follows block arguments, tuple results, calls, selects,
global assignments and address arithmetic. The four most recent calls
match returns to actual arguments. Each distinct call chain reaching
a value keeps its own maximum byte displacement and widening state.
After 16 bindings at a value or 65,536 additional bindings for a site,
the worklist follows all callers for further alternatives. The already
queued bindings still run. A value that crosses a global loses its
caller binding, since the write may outlive the activation.

For a global read, `proof_global_defs.zig` follows each incoming path
to its last write, including back edges. It keeps the current call
context for local definitions and matches a direct caller's write to
its call site. When a callee may write the global, the search starts
at its normal exits. Only paths that reach the callee entry without
a write continue before that invocation. A stored parameter can be
traced through forwarding calls to the argument at each call site.
Computed values retain their defining SSA node. More distant writers
can lose call context.

Provenance and the address range solver share these definitions.
If any path reaches an external entry, encounters an opaque writer,
or exhausts the search budget, both use the module-wide set of
producers for that read. Finding a writer does not extend the
lifetime of the value it stored.

The lifetime walk groups bump allocations by memory, cursor and
publication protocol. At a join, each predecessor must lead to its
own allocation result with enough requested bytes. A longer allocation
on one path cannot cover a shorter one on another. The same rule
applies to the different normal returns of a function and to complete
sets of reaching stores. The report sets `joined_allocation` when a
successful walk actually reaches multiple allocating instructions.
An independently successful caller replay retains its context count.

If a common bound is too weak, the verifier can replay a function with
the numeric arguments of each incoming call. It uses the same invocation
for the requested size of a local bump allocation, the displacement and
the length of a bulk transfer. Every invocation must cover all bytes
and preserve the allocation until use. The reported maximum transfer
length and minimum guaranteed size still describe all calls together.
This replay requires a closed set of calls and excludes recursive bodies.

For a static bulk operand, a caller that passes a literal null and a
provably zero length touches no bytes. That binding supplies no storage
witness. The instruction stays in the report and still needs its linear
memory proof and a concrete origin on the other accessing paths. A length
that might be positive, or a computed address that might equal zero, does
not qualify.

When a helper returns a pointer or publishes it in a global, the lifetime
walk follows the call that produced the pointer. It uses the arguments
of that call to recover a lower bound on the allocation request. The
same call identifies which return edges and intermediate block inputs
can reach the use. The cache derives those edges from whole-module
bounds at the direct call site. A narrower argument from an outer caller
cannot exclude an edge for another invocation. Without a closed solution
the walk keeps every reachable predecessor.

When an intermediate caller computes an index in a loop, the verifier
also keeps the loop's closed scalar bounds for each incoming call.
Forwarding an address through another helper preserves that binding,
including when parameters change order. Only the matching activation
can narrow a value. If no solution is available or the cache is full,
the verifier falls back to the bounds shared by all calls. Numeric
bounds alone never establish which allocation owns an address.

For a placement followed by delayed page allocation, `layout_cursor`
identifies a private cursor and `requested_min` is the lower bound on
the requested byte count. The placement returns the previous cursor and
publishes a checked sum. Several such steps can precede one reservation.
The placement alone supplies zero guaranteed bytes. The `allocations`
counter covers immediate allocations. The source list also includes
placements with a unique target memory.

`proof_layout.zig` walks backward from the use through SSA block
arguments. Every path must reach the same allocation or a placement
followed by a checked reservation of its cursor. Further checked appends
preserve the region. Snapshots of mutable globals follow the slot only
from the read back to the reaching definition. A loop can close when
the address, bulk length, instruction position and publication state
all repeat. A bulk use at zero displacement can match the exact dynamic
byte count requested at allocation. If the size expression changes or
loses its identity, only an independent numeric bound can justify it.
A possible cursor reset, ambiguous memory or exhausted budget prevents
the proof. Calls returning an address retain
their particular argument values. A pointer passed into a helper must
satisfy the proof at every caller, and public entries remain open.
The pass checks the final displacement plus the access width against
requested bytes, excluding any alignment padding. A successful proof
sets `live_allocation` at the use.

A counted loop may access a field of every record in a staged array.
`proof_record_loop.zig` tracks the base and record count together through
block arguments and direct calls. It checks that the index starts at zero,
that the backedge tests the next index against an invariant unsigned
limit, and that the field ends within the stride. The placement must
reject empty requests and use a checked product of that same count and
stride. This also justifies the unconditional first iteration. A branch
guarding the actual pointer can exclude a null predecessor. The ordinary
publication and lifetime checks still cover the full loop, including
instructions following the access on an earlier iteration.

The following evidence is kept separate from allocation sites.

- `fixed_address` is a singleton byte address including the instruction
  offset. It says nothing about the size of the underlying object.
- `static_bases` lists literal bases in scaled address expressions.
  Arithmetic can have several contributing terms.
- `reservations` refers to `reservation_sources`. Each entry records
  a call that reserves a range or checks one against a memory limit.
  References can follow SSA values and mutable global slots. The slot
  can have several definitions. A matching check may be conditional,
  may run later, or may refer to another use of the same address.
- A reservation can follow a sequence of equally sized slices. Its
  `prefix.boundaries` contains the SSA values of all starts and the
  final end. `prefix.publications` lists private global slots whose
  values can be traced to those positions, including the possibility
  of zero. Positions are zero-based. The final position is one past
  the last slice. An untracked write removes the affected summaries,
  including indirect copies. These alternatives describe where a value
  came from. They cannot establish that a slice is still live.

A fresh read can reconstruct a slice from the first internal boundary
of an equal-width partition. The boundary must be a private global
initialized to the typed start. Each store must publish the exact
boundary after the reservation succeeds. Before that first publication
the pitch is zero, so an unsigned length strictly below it is impossible.

The verifier follows the guard back along each incoming edge. A strict
comparison leaves room for a one-byte header. A selection can use either
of the first two starts, and a nullable alternative grants a borrow only
after proving the pointer nonzero. The same length and pointer must travel
together through every call. A possible change to the boundary, rewind,
or replacement of the reservation in the call chain prevents the binding.
The verifier replays the callee with that argument extent, including
the offsets and widths of its own accesses.

For direct proofs, `published_slice` records the reservation, the boundary
slot and the argument pair. A decision index identifies a split outside
loops. Every reachable arm must prove the access. When an arm needs the
solver, `allocation_query` combines the remaining counterexamples with
logical OR. A missing proof on any arm prevents that conclusion.

For a cursor moving through a non-null slice, `published_slice.cursor`
records the access, guarding comparisons and advancing additions by
instruction index. The verifier walks every incoming edge back to the
original pointer. Each advance must preserve unsigned order without
wrap. A separate backwards walk checks that the same address, including
the instruction offset and access width, fits below the sum of the
original pointer and length. A strict inequality accounts for one more
byte. The address bound must exclude carry in the comparison itself.
Neither a guard from a different branch nor a larger underlying memory
can supply missing bytes in this slice.

A private function may receive an advanced pointer and an exclusive
end instead of the original length. `published_endpoint` records both
parameter positions and every supplying call. At each call the end must
come from one addition of the original slice parameters, in either order.
The verifier checks the published slice independently at each caller and
records the additions from the original base to the supplied pointer.
This establishes a lower bound only. The callee must still guard the
entire access against the unchanged end on every path. Recomputing the
end from an advanced pointer cannot establish the original upper bound.
A change of partition, a rewind or an untracked call prevents the proof.

For the checked storage following a partition, `published_tail` records
the two private globals holding the base and exclusive end. Both start
at zero. Their only writes must publish the checked base and its end
together, with no intervening branch, call or possible trap. The request
may include extra storage if the addition cannot wrap. The verifier
matches both arguments at every call and excludes the null alternative
before following any cursor increments. A guard against a last element
can combine with an earlier bound on that element if neither comparison
wraps. Bulk operations require the exact guarded address and length.
A rewind or replacement during the borrow invalidates the result.

For a partial bulk transfer, `published_chunk` records the partition,
boundary, transfer instruction and SSA values for the capacity, offset
and remaining length. The slot must begin at one of the first two
boundaries. A check on every incoming edge must put the offset at or
below the capacity before subtraction. The actual transfer may use
the difference directly or the unsigned minimum of that difference
and another length. Separate reads of a private global must agree
across both blocks, including the effects of intervening calls.

For a packed array, `published_slice.grid_view` instead identifies the
flexible member of the reserved frame. The countdown analysis follows a
checked product from a reservation of `padding + pitch * count` to a
consumer inside a loop. It requires a nonzero initial count and the same
decremented value for the current index, continuation test and loop
backedge. Both the checked pitch and the payload size must remain
invariant. A smaller pitch can describe a denser array occupying part
of the frame. The proof checks the gap before each array independently.

The previous element is available only on the nonzero arm of the index
test. A zero index must select the current element. A call that can
replace the reservation or change its anchor invalidates the binding.
A separately callable consumer cannot inherit this proof. For a unique
call the verifier replays the callee with the inferred extent, including
any fixed trailer, and follows unmodified argument pairs through helpers.
Two layouts can cover some of the same bytes. The resulting bounds do
not imply that simultaneous mutable references are disjoint.

A loop can also receive an end pointer from its caller and read the
frame base locally. The verifier follows every incoming cursor value
through SSA. Each advance must pass an unsigned comparison against
the same limit before reaching the access. The fixed prefix must cover
both the access width including its offset and the largest advance,
even for an unguarded first iteration with zero payload. This also
rules out wrap in the advance. Every caller must derive the limit from
the frame base and a length covered by the reaching reservation. A
replacement between reading that base and entering the loop invalidates
the proof.

`safety.without_candidate` groups sites without an allocation candidate
by the first applicable category above and places the remainder in
`other`. None of those categories grants allocation membership or liveness.

Full i32 loads follow the reaching definitions supplied by Memory SSA.
If a typed record load lacks a complete definition, `proof_fields.zig`
can still follow possible writers in the same array. `record_stores`
on the load lists their site indices. A known offset within the record
and overlapping row ranges are required. This also works when the row
index varies between calls. These edges discard call context and leave
the load unresolved. They do not guarantee that the row was initialized,
that these are the only possible writes, or that a stored pointer is
still live.

Other loads stop the trace. External values, literals, unresolved operations, mixed
memories and unknown offsets remain explicit. A dependency can be
part of address arithmetic without being the base of the access.
Even a single candidate does not establish allocation membership.
The `frontier` list gives one representative stop per category in
breadth-first traversal order. Locations use zero-based linked function,
parameter, result, global, instruction or SSA indices. A literal may be
an offset and a loaded word may itself be a pointer. Neither is identified
as an allocation merely because it contributes to an address.

Only when all paths lead to checked allocations in the requested memory
and every displacement fits does `guaranteed_bytes` report the minimum
remaining physical capacity. The analysis widens repeated increases in
cyclic paths. It never grants a live allocation based on provenance.
The separate lifetime check still requires an unexpired allocation.

`proof.zig` interprets those instructions using ranges, expression
identities and page alternatives from `proof_values.zig`.
`proof_access.zig` checks a typed access with resolved operands,
memory index, offset and width. The opcode determines whether the
access is scalar or bulk. Instruction names are report labels only.
Both endpoints of a copy are checked before recording its effects.

`proof_radix.zig` bounds a flattened index `i + n*j` by `n*m - 1`
when the unsigned digits satisfy `i < n` and `j < m`. For positive
`n`, a quotient `(a*n)/d` satisfies the first inequality if `a < d`.
Unsigned product wrap can only reduce the numerator. The extent
`scale*n*m` must separately fit in a word, and the complete access
must fit the remaining space. A physical bound confers no ownership.
For an allocation the displacement must also belong to the live epoch.

`proof_affine.zig` compares expressions as bounded lists of coefficients
and immutable operands. It combines sums, differences, constant products
and constant left shifts modulo 2^32. After cancelling identical terms,
the interval pass can also expand one layer of constant masks. Clearing
bits subtracts at most the cleared mask, and setting bits adds at most
the set mask. The sign of each coefficient determines which endpoint
receives that correction. Other operations stay opaque.
When two coefficients have opposite signs, an unsigned branch guard
can bound their shared difference. For example, on the edge `i < n`,
`4*n - 4*i` is at least four before projection. Each guard tightens
the original interval independently, so overlapping comparisons
cannot count the same coefficient twice. A signed comparison alone
does not establish an unsigned order.

`proof_order.zig` compares original arguments and returned words at
function boundaries. It intersects unsigned comparisons across all
incoming calls or all normal exits, keeping strict and inclusive bounds
separately. If a function returns a base and a distance, the caller can
recover the endpoint from `base + (end - base)` modulo 2^32. The equality
alone does not establish that `base <= end`. A separate comparison must
justify that order. The comparison matrix has up to 32 slots, including
any reconstructed sums.

`proof_argument_sums.zig` tracks the upper bound of a pair of unsigned
arguments when a caller splits an interval into `start` and `end - start`.
The subtraction must be ordered or the sum of the two upper bounds must
exclude a carry. Each other call contributes its own bound, including
the calls seen before the split was discovered. The callee can then use
`start <= cap - size` with `size <= cap`. This is a numerical relation.
The access still needs an origin, a live allocation and a matching range.

For scalar addresses and bulk endpoints the affine pass can add the
nonnegative slack of an unsigned comparison before projecting another
constraint. For example, if `i < size`, adding `size - i` to `start + i`
recovers the bounded sum, with at least one byte left. Projection keeps
the highest possible period of the padded expression. The instruction's
immediate offset and the scalar width are added separately without wrap.

`proof_linear.zig` projects a compound comparison onto an address
difference. For instance, `3*i + 2*j < 32` implies `i <= 10` for unsigned
words when neither product nor the sum can wrap. The verifier keeps
each possibly wrapping operation as an opaque word. It uses integer
arithmetic to evaluate rational multipliers at the points where a
coefficient changes sign.

When reading several values from the same incoming edge or call, the
verifier shares expanded guards, their minimum gaps and the bounds of
immutable terms. An index maps each term to the comparisons that may
mention it. A second index groups substitutions by operand and direction.
Both preserve guard order and require structural equality. Collisions
add candidates, and the verifier scans guards beyond the first 64 in
full. No cached bound crosses a change of state.

When two address differences have the same ordered expression identities
and coefficients, their constant offsets may still differ. Translating a
bound by an integer commutes with rounding a rational cut. The verifier
therefore stores the projected interval relative to the signed constant
and adds the new constant on lookup. It checks the interval arithmetic
before every lookup and requires enough headroom to exclude saturation.
Neither the allocation identity nor its lifetime follows from this reuse.

The same mask bounds apply to the remaining space in an aligned
reservation. For example, `(n * stride + 15) & -16` can lose at most
15 bytes to masking. The proof must still rule out a wrap that would
make the reservation smaller than the accessed range.

At a pointer addition, the verifier can also subtract the index in
bytes from a checked extent before bounding the difference. It lifts
both affine forms to integers and checks that subtracting the constants
and coefficients preserves their signed values. The lifted index must
be nonnegative and the lifted extent must stay below 2^32. A positive
lower bound on their difference then guarantees that many bytes remain.
For example, `i < n` leaves four bytes at `p + 4*i` in an allocation of
`4*n` bytes if the size calculation cannot wrap. An extra one-byte
offset would require a stronger bound.

An interval is projected back to memory32 only if both ends lie in the
same wrap period. For a previously established byte range, an equal
residue alone cannot prove containment. The end plus its nonnegative
gap must fit below 2^32. For an allocation, all pointer steps count
toward the end and the original lifetime must still be active.

[Verification guides](../memory.md#verification-guides) · [All guides](../README.md)
