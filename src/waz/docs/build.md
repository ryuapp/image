# Project builds

Run `waz build` in a directory with a `build.waz` file. The build function
uses the same evaluator as [comptime](comptime.md). Paths in the function
are relative to the build file.

```zig
const std = @import("std");

pub fn build(b: std.Build) {
    const root = b.addRootModule("src/main.waz");
    const math = b.addWatModule();
    math.addFile("src/math.wat");
    root.addImport("math", math);
    b.setOutput("app.wasm");
    b.setOptimizeLevel(1);
}
```

In `src/math.wat`, write module fields without an outer module.

```wat
(func (export "answer") (result i32) (i32.const 42))
```

In `src/main.waz`, use the registered name and the exported function.

```zig
const math = @import("math");
export fn run(): i32 {
    return math.answer();
}
```

Each call to `addFile` appends fields in order. To add a passive data
segment, use `const size = math.embed("$weights", "weights.bin");`.
The build reads the file once and returns its byte length. Import
`const std = @import("std");` above `pub fn build` and use
`std.debug.assert(size == 1024);` if the consumer requires a specific size.
Only imported modules are linked. By default, every WAT import must resolve
at link time. Set `root.import_symbols = true;` on the root returned by
`b.addRootModule(...)` to let the host supply unlinked namespaces.
The setting defaults to `false`.

Use `addFile` for WAT fragments and [relative imports](modules.md) for complete modules. Before linking, `comptime` can edit the
loaded fields in place or insert generated fields. See [build.waz](../examples/build.waz)
and [compose.waz](../examples/compose.waz).

There is one root per project. Without `setOutput`, a root of `src/main.waz`
produces `waz-out/main.wasm` relative to the build file. The CLI's `-o`
option takes precedence over `setOutput`. Use `waz check`
to validate without writing the binary, or `waz build path/to/build.waz`
to select a project. Direct source builds still support relative imports.

[All guides](README.md)
