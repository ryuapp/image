# Functions and control flow

A Waz function can call imported functions and use inline WAT expressions.
This example comes from [main.waz](../examples/main.waz).

```zig
const math = @import("./math.wat");

fn plusOne(x: i32): i32 {
    return wat { (i32.add (local.get $x) (i32.const 1)) };
}

export fn answer(x: i32): i32 {
    const n = plusOne(x);
    return math.twice(n);
}
```

## Inlining

Use `inline fn` to expand every direct call, including at `-O0`. Use
`noinline fn` to prevent inlining even in optimized builds. An ordinary
`fn` leaves the decision to the backend. Put `pub` or `export` first.

```zig
inline fn square(x: i32): i32 {
    return x * x;
}

noinline fn offset(x: i32): i32 {
    return x + 1;
}

fn twice(x: i32): i32 {
    return x + x;
}

export fn run(x: i32): i32 {
    const a = @call(.always_inline, twice, .{square(x)});
    const b = @call(.never_inline, twice, .{offset(x)});
    return a + b;
}
```

`@call(.auto, f, .{x, y})` is equivalent to `f(x, y)`. Use `.{}` for
zero arguments. Waz supports these three modifiers on direct runtime
calls. Conflicting declaration and call policies are errors. Arguments
are evaluated exactly once, left to right.

Forced expansion requires a Waz body. Recursive expansion, raw WAT control
transfers such as `br` and `return`, and forced expansion of imported WAT
functions are rejected. Waz control flow and early returns are supported.
Binaryen marks a protected callee as non-inlineable, so a `.never_inline`
call may also prevent automatic inlining of other calls to the same function.
Explicit `.always_inline` calls are expanded before Binaryen runs. Other
optimizations can still eliminate dead code.

## Control flow

Use `const` or `var` for local bindings. Parameters are immutable. Use
`if`, `else if`, `else`, `while`, `break`, `continue` and early `return`.
Blocks delimit visibility and local names cannot shadow live bindings.
Conditions use i32, with zero as false. Integer comparisons are signed.
See [main.waz](../examples/main.waz) for a complete example.

## Module declarations

Functions, imports, memories and aliases share one namespace in each module.
You can refer to a declaration before it appears. Waz resolves dependencies
on demand and checks unused declarations too. Duplicate names and cycles in
initializers are errors. Function bodies can call each other because Waz
resolves their signatures first.

This rule applies to module declarations. Local bindings and statements in
`comptime` blocks still run in source order.

## Current limits

- A function returns a single value or void.
- Scalar operators include `+`, `-`, `*` and comparisons. Numeric literals
  default to i32 when there is no expected type.
- Inline `wat { ... }` expressions need a known result type and can access
  existing locals and parameters. Use imported WAT for calls and memory access.

For loops over fields or slices during compilation, see [comptime](comptime.md).

[All guides](README.md)
