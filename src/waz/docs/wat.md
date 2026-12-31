# WAT transformations

Run `waz build examples/build.waz` for a [working example](../examples/compose.waz).

Each `comptime` block runs once per module instance before lowering.
Blocks run in source order. A typed function can transform a field without knowing the
application that uses it.

```zig
const std = @import("std");
const wat = std.wat;
const math = @import("math");

comptime {
    fn redirect(field: WatField, from: []const u8, to: []const u8) {
        for (field.refs()) |ref| {
            if (ref.op() == "call") {
                if (ref.name() == from) {
                    ref.bind(to);
                }
            }
        }
    }
    const original = wat.func(math, "$sum");
    const copy = original.clone();
    copy.rename("$sum2");
    redirect(copy, "$one", "$two");
    wat.insertAfter(original, copy);
}

export const run = math.run;
```

## WAT objects

Import `std` in each module that needs WAT operations. Use `std.wat`
directly or bind it to a local name. Declare WAT and binary inputs in [build.waz](../examples/build.waz).
`std.wat` operates on fields already loaded by the compiler.
[scopes.waz](../examples/scopes.waz) edits one of two modules with identical symbols.
The inline expression syntax `wat { ... }` is independent of these APIs.

- `fields()` lists the current module's fields. `fields(mod)` lists those of
  an imported module. Each list includes all files added to that module.
- `add(mod, field)` appends a field to its owning module and rejects a
  mismatched destination. Clones retain their source's namespace, so a
  traversal can use `wat.add(source.owner(), copy)`. `insertAfter(source, clone)`
  requires both fields to belong to the same module.
- `func(mod, "$id")`, `global(mod, "$id")`, `memory(mod, "$id")`,
  and `find(mod, kind, id)` accept a module as
  their first argument. Omit it to look only in the current module.
  References resolve locally or through explicit WAT imports. A matching
  name in an unrelated module is never a fallback.
- Use `@field(mod, name)` in compile-time expressions to look up an exported
  WAT field or Waz memory by a computed string, including names with dots.
  It returns `null` for a missing export. A fixed reference such as `mod.sum`
  reports an error when the export is missing.
- `WatField` exposes `kind()`, `name()`, `exportName()`, `mutable()`,
  `initializer()`, `refs()` and `clone()`. On a copy, use `rename(id)`,
  `setExport(name)` (empty to remove) and `append(foldedExpression)`.
  A rename changes the declaration only. Bind references explicitly.
- `field.setInitializer(slot)` replaces an i32 global's constant initializer
  with the address of an array or view in the same module. The global
  declaration emits a standard WAT constant. An immutable global retains
  the selected view's bounds and cannot be reassigned. For a mutable cursor,
  `field.initializer()` uses the bound storage symbol in reset functions,
  including after cloning. The verifier joins later writes separately and
  discards the origin for externally mutable globals.
- `WatRef` exposes `op()`, `kind()`, `name()` and `target()`. Use `bind(id)`
  to change an operand. Supported references include named direct calls,
  global accesses and memory32 loads, stores and bulk operations. The
  default memory has name `"0"`. This API does not model indirect targets.
  The selected backend validates the linked instructions.

## Traversing dependencies

For WAT transformations, pass a list of exported fields such as
`.{ codec.read, codec.write }`. These names refer to inline exports
of imported modules. With `const std = @import("std");` and `const wat = std.wat;`,
use `wat.func(codec, "$helper")` for a private function.
`wat.reachable(roots, shared)` visits each root and its referenced functions,
mutable globals, storage declarations and globals bound to storage once
in breadth-first order. It excludes dependencies in the shared list.
When copying a group to another memory, rebind the address globals and
their storage references together. The traversal follows references
recognized by the WAT field API and excludes indirect calls through tables.

See [instrumentation](instrumentation.md) for external transformations.

[All guides](README.md)
