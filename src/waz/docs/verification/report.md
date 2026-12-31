# Reading a verification report

## Redundant bounds checks

At `-O1` and above, Waz removes a trap-only guard when the incoming
SSA ranges prove that the condition is always false and the discarded
expression has no effects or traps. The same rule applies to calls to
small check helpers. Exported functions accept unrestricted arguments.
A successful access can establish space at the same address in the same
linear memory. It cannot establish the lifetime of an allocation.

Use `--time-report` for the numbers of guards and calls removed.
`-O0` skips this pass. WebAssembly's own memory checks still apply.
The optional verifier analyzes the resulting IR, so a check cannot
justify its own removal.

## Object, lifetime and separation counts

The JSON report includes `safety` and a list of `cursor_events`. These
are compile-time diagnostics. They grant no optimization permissions.
Use `total` as the denominator for the first four counts. An operand
of a static memory instruction counts once, even inside a loop.

| Field | Evidence |
| --- | --- |
| `with_candidate_source` | The provenance graph reached at least one allocation site. Other origins can remain unresolved. |
| `within_extent` | A live extent proof or a complete provenance trace covers the offset and width. An old allocation can have enough bytes but no longer be live. |
| `current_epoch` | A live extent proof or a direct or derived pointer with a matching memory and current allocation epoch. A derived address can still be out of bounds. |
| `within_live_extent` | Both conditions hold for the same tracked allocation. This equals `within_live_allocation`. |

Use two denominators for [reference separation](borrows.md). For distinct
operands the count proved is `disjoint_site_pairs` plus
`additional_pairs_separate_while_live`, out of
`distinct_site_pairs_with_write`. For two executions of the same write,
compare `repeated_writes_separate_while_live` with `writes`. Each static
write gives one such obligation, even when it is inside a loop. Neither
count measures how often an instruction executes.

`restore_calls` counts direct calls to recognized cursor restore helpers.
`fresh_restores` requires every incoming SSA path to reach a saved value
of that private cursor without a possible intervening invalidation.
The backward worklist follows the SSA slot and instruction position.
A mark can cross an invariant loop. A restore on the backedge consumes
the mark. The pass removes functions with unsupported cursor updates
from the set of prefix-preserving callees until it reaches a fixed point.
This permits recursive calls that unwind their own allocations.
`nonincreasing_restores` counts calls where a checked ceiling prevents
the cursor from moving forward. This weaker fact also applies to computed
endpoints and does not imply a fresh mark.

`restores_preserving_pins` counts checked calls that preserve at least
one published allocation below a protected floor. The event lists those
allocation IDs in `protected_sources`. Every write to the private cursor
must either advance it, respect that floor, or reset the arena after
invalidating the views. A restore can preserve the prefix even if its
effect on objects in the suffix is unknown.

`zero_guarded_restores` counts bounded calls that can only publish a
cursor while a particular private global is zero. The event records
the global in `zero_guard`. Waz follows the delegation chain and proves
that the delegate leaves the guard untouched. For a bitwise OR that
must be zero, both inputs must be zero. A masked test by itself cannot
establish this for the entire global. The guard says nothing about
other globals or aliases of an outstanding buffer.

`single_use_restores` counts calls that consume a saved mark at most
once per publication. For a saved global, `consumption` identifies the private
slot and the instruction clearing it. All paths to the call must test
the current slot for a nonzero value. All other reads may only control
branches. The cursor publication must be terminal and the caller must
clear the slot before a trap, call or branch can interrupt the transition.
This prevents a second use of the same publication. A new store of the
same number starts another publication. The proof of mark freshness
remains separate.

`local_single_use_restores` is the subset proved by tracing local
snapshots. For each fresh, nonincreasing restore with a terminal write,
`local_consumption` lists the cursor reads and any private globals used
to hold their values. Waz follows explicit copies and arithmetic through
SSA joins, loop edges, direct calls and returns. It checks every reader
of each private global without granting those readers another restore.
An escape through a store, an unknown callee or an incomplete analysis
leaves the call unresolved. This establishes single use of that saved
value for restoration. It does not rule out an independently computed
address with the same value or prove that every object is dead.

For a relocated suffix, `relocation_single_use_restores` requires a
fresh cursor read after the copy, followed in the same basic block
by subtraction of a previously defined displacement and a terminal
cursor publication. The move proof equates this result with the exact
end of the copied destination. The same escape analysis used for local
snapshots tracks the read and derived endpoint through later uses.
`relocation_consumption` records the read and any private spills. This
contributes to `single_use_restores` but never to `fresh_restores`,
which requires restoring the unchanged mark. It does not establish
that all handles into the original suffix have expired.

A trim can compute a new endpoint from a base and a reduced length.
`trim_single_use_restores` requires an equality between the current
cursor and the original end on every path. No intervening call or
loop iteration may change that cursor. Block arguments must preserve
the exact base and length. The retained length must be derived from
the original length by scalar operations whose bounds survive every
arithmetic step. Both sums must fit, and the terminal restore checks
the new endpoint against the old. Waz follows all copies of the
computed endpoint to exclude any other consumer. `trim_consumption`
records the comparison, cursor read, upper bounds and endpoint uses.
As for relocation, the proof concerns a single endpoint per evaluation.
It does not grant ownership of the span, prove a fresh unchanged mark,
or prohibit a later independent calculation of the same address.

A checkpoint may authorize more than one exit. For
`slot_single_use_restores`, the private slot starts at a value strictly
above the inferred cursor ceiling. Every reader in the linked module
must belong to exactly one checked transition. A direct release cannot
accept the empty value and must disarm the slot immediately after its
terminal write. A release retaining a prefix must establish
`checkpoint <= base <= base + length <= cursor` before disarming it.
Both checks must hold on the same control edge. The solver traces the
retained endpoint backwards across joins. Every path must use the same
length and either the original base or the checkpoint, with no wrapping
during alignment. The checkpoint and cursor must remain stable until
consumed. `slot_consumption` records the failed-state value, its ceiling,
the read, the invalidation and the endpoint use.

A private forwarding function can publish its argument on behalf of
a caller. `forwarded_single_use_restores` counts the inner edge only
after all call sites have single-use evidence for the same cursor.
`certified_callers` records how many sites supplied that evidence. An
external entry, missing body, unchecked caller or unseeded cycle cannot
supply it. The outer and inner edges both remain in `restore_calls`.

These checks establish one consumption per publication. They do not
prove that a later publisher supplied a fresh object, that relocated
references were updated or that callers no longer hold aliases.

`relocated_tails` counts checked rewinds where a preceding same-memory
copy moved a suffix. The report records the copy instruction and memory.
On every normal path, the source ends at the old cursor and the
destination ends at the new cursor. The proof uses the memory maximum
to exclude wrapping endpoints and requires the copied bytes to survive
until publication. The ranges may overlap. This proves neither that
the cut falls on an object boundary nor that aliases were updated.

`cursor_writes` counts remaining writes to recognized cursors outside
recognized allocation and restore definitions. Cursor writes can also
initialize or grow a region. These counts cannot rule out arbitrary
allocator protocols, stale references or double frees.

`copies` counts instructions with simultaneous source and destination
ranges. `disjoint_copies` accepts an empty range, distinct memory objects,
separated intervals, an affine distance sufficient for the width, or
certified disjoint objects or frame-relative arrays. For a single copy,
`pinned` means that both operands have live views of different allocations
in the same sequence of advances before publication.
The SSA pass follows both addresses and the length together across
joins and calls. If the addresses differ by the copy length modulo 2^32,
the distance in the opposite direction must also cover the copy.
Two imported memories can refer to the same object. The destination
site records `copy_separation`. Overlap is legal for `memory.copy`.

Among the remaining copies, `moves_in_static_object` and
`moves_in_live_frame` count transfers with an independently proven
live range for each operand and one common container. Static views
must be identical, immediately nested, or siblings. A moving frame
needs the same private base to reach both operands unchanged through
the instruction. These counts certify storage for an in-place move.
They do not imply that bytes actually overlap, that the copy is
disjoint, or that unrelated references cannot alias the same bytes.

## Reachability from module entry points

`control_excluded` marks an access when no path from an export or
the start function can reach it in a closed direct call graph. The
walk follows loops and recursive calls. It takes both sides of an
unknown condition. It can resolve a branch using i32 literals, integer
comparisons, and private globals that retain their initial value on
all reachable paths. The walk starts from all external entries together.
It records the targets deferred by each global. When a reachable write
might change the value, the walk adds those targets back, even if the
write occurs in a different invocation or before a trap. A cycle of
writers cannot make itself reachable without an entry into the cycle.

The safety summary counts these sites, including the subset
`control_excluded_without_live_extent` that lack a live allocation
proof. Both are diagnostic counts. Every site remains in the report
and in the existing bounds, lifetime, and pair totals. An address
shown on a dormant path need not occur in any execution.

[Verification guides](../memory.md#verification-guides) · [All guides](../README.md)
