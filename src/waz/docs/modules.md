# Modules and linking

## Importing Waz files

```zig
const counter = @import("lib/counter.waz");
const state = @import("lib/state.waz");

export fn run(): i32 {
    return counter.next() * 10 + state.increment();
}
```

[imports.waz](../examples/imports.waz) uses [counter.waz](../examples/lib/counter.waz), which
re-exports a function from [state.waz](../examples/lib/state.waz). Paths resolve
relative to the importing file. A normalized path is compiled once per
build, so both calls operate on the same memory. Cycles are errors.
Use `pub fn` or `export fn` for public functions and `fn` for private ones.

## Naming imported members

`const` gives a member a local name. Use `pub const next = state.increment;`
to let other Waz modules call it as `counter.next()`. At the entry point,
`export const` sets the name visible to the Wasm host.

```zig
const core = @import("provider.wat");
pub const pixels = core.memory;
export const memory = pixels;
export const twice = core.double;
```

Both names refer to the same memory. The host sees only `memory` and
`twice`. Importing this file from another Waz module also exposes `pixels`
to that module. You can also give a local function a public name with
`export const run = calculate;`. Aliases preserve the original signature.

## Importing complete WAT files

```zig
const math = @import("./math.wat");
const other = @import("./other.wat");

export fn answer(x: i32): i32 {
    return math.twice(x) + other.twice(1);
}
```

Paths are relative to the Waz source. Repeated imports of the same normalized
path share state. Separate libraries may use identical internal or exported
names. Function signatures come from WAT declarations. Only explicit Waz exports are
public in the output. Host imports used by the WAT can still be required.
The original named-import syntax remains available for existing code.

## Linking WAT modules

Declare each WAT module under its import namespace. The order of the
declarations does not matter. See [link.waz](../examples/link.waz).

```zig
const consumer = @import("consumer.wat");
const provider = @import("provider.wat");
export const run = consumer.answer;
```

WAT imports from `"provider"` bind to its exported functions, globals and
memories. Only explicit exports are public. Use `export const memory = provider.memory;`
to retain the original name. Unmatched namespaces are errors before
optimization, even in dead code. To keep them as host imports, pass
`--import-symbols` to `waz build` or `waz check`, or set
`root.import_symbols = true;` in `build.waz`. A linked provider must
always export the requested name with a compatible type.

The native linker supports functions, globals, memory32, active and passive
data, and one start function. Use folded control flow and explicit parameter
and result declarations. Scalar, SIMD, bulk memory, multiple memories and
multiple results are supported. The native reader implements a subset of
WAT. Tables, indirect calls, explicit type declarations and linear control
blocks require the optional Binaryen backend (`-O2` to `-O4`). That backend
supports at most one table and one start function across libraries.
Cross-module table and tag imports are unsupported.

For files containing individual WAT fields, see [project builds](build.md).

[All guides](README.md)
