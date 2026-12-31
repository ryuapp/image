# Comptime functions

[params.waz](../examples/params.waz) calls the public `Buffer` function from
[lib/buffer.waz](../examples/lib/buffer.waz).

```zig
pub fn Buffer(comptime mem: Memory, comptime offset: int) {
    // Declare functions in this namespace.
}
```

Each call creates a distinct namespace. The body can use imports from the
defining file. Relative imports resolve from that file. Use `pub fn` for
functions other Waz modules can call and `export fn` for WebAssembly entry points.

```zig
const banks = @import("lib/banks.waz");
const buffer = @import("lib/buffer.waz");
const pixels = banks.left;
const a = buffer.Buffer(pixels, 0);
const b = buffer.Buffer(banks.right, 0);
```

A `Memory` argument can be a local Waz memory, an imported Waz memory,
or an alias of either. A local memory can stay private. Using it in
`*addrspace(mem) u8` preserves memory identity across function calls. Integer
and boolean parameters can be used as integer constants in function bodies.
Parameters are also available to the module's `comptime` blocks, including
their helper functions. Use `[]const u8` for text and `[]const WatField` for
fields. Parameters also accept fixed arrays, `WatRef` and `Namespace`.
Argument count and types are checked at each call.

Run `waz check examples/params.waz` or `waz build examples/params.waz`.

See [WAT transformations](wat.md) for working with a parameter of type `[]const WatField`.

[All guides](README.md)
