# Testing and instrumentation

```zig
const std = @import("std");
const testing = std.testing;
const math = @import("./math.wat");

test "twice" {
    testing.expectEqual(42, math.twice(21));
    testing.expect(math.twice(1) > 0);
}
```

Run `waz test example.waz` directly. The native compiler emits Wasm
and the embedded Wasmtime runtime creates a fresh instance per test.
Wasmtime compiles each suite once with SIMD and multiple memories enabled.
Tests run in declaration order and each has its own store and fuel budget.
Both named and anonymous `test` blocks are supported. Builds omit test declarations. Waz follows
module imports from the entry file and does not scan filenames for tests.
To include a module only in tests, use a top-level block.

```zig
test {
    _ = @import("cases.waz");
}
```

Waz resolves module imports eagerly. Each file is loaded once per build.
A test run fails if no tests match, an assertion fails or a test traps
unexpectedly.

With no file argument, `waz test` uses the test root configured by
`b.setTestRoot("tests/wat/image.waz")` in `build.waz`, or the regular project root.
Use `--test-filter text` to run names containing the given text.
`--test-no-exec -o file.wasm` builds a test module for another host.

- `std.testing.expect(condition)` checks a nonzero i32.
- `std.testing.expectEqual(expected, actual)` compares same-type scalars.
- `std.testing.expectTrap(fn(args))` asks Wasmtime to call a non-inlined function
  on the same instance. Only a Wasm runtime trap satisfies the assertion.
  Argument evaluation and host errors are outside the expected trap.

## WAT instrumentation

For a project using WAT fragments, call `std.wat.instrument();` once inside
a comptime block before cloning fields. Clones then share source IDs.
The image project's [boundary](../../wasm/image.waz) comes before pipeline
specialization. Its [configuration](../../../tests/wat/config.json) is set
by `b.setInstrumentation("tests/wat/config.json")` in the manifest.
In this mode the test root imports the project entry and can call its
named WAT functions through that namespace. Existing exports take precedence.
These extra bindings are only visible to the test compiler.

| Command | Effect |
| --- | --- |
| `waz test --asan` | Check memory accesses with the configured runtime and region rules. |
| `waz test --loops` | Measure peak iterations and stop on a limit violation. |
| `waz test --coverage` | Report WAT functions, branches, lines and instructions. |

Counters are collected across the selected tests. Use `--hits-dir dir`
to include counters from another host running the same probes. Each file
holds little-endian u32 values, one word per loop or one bit per coverage
probe packed low bit first. Use a fresh directory per suite.

Reports default to `waz-out/loop-report.json` or `waz-out/wat-coverage/`
(HTML, LCOV and JSON). Override the parent directory with `--report-dir`.
Use `--strict` to require all production loops or all branch outcomes.
Loop fixtures are excluded from production counts.

[All guides](README.md)
