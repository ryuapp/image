# Waz documentation

Commands in these guides assume you are in `src/waz/` with `zig-out/bin` on your PATH.
Example imports resolve relative to the source file.

| Guide | What you can do |
| --- | --- |
| [Command line](cli.md) | Build, test, check, and format Waz files. |
| [Project builds](build.md) | Define `build.waz`, register WAT fragments, and embed data. |
| [Functions and control flow](language.md) | Write runtime functions, use scalar types, and embed inline WAT. |
| [Modules and linking](modules.md) | Import Waz and WAT files, share state, and export symbols. |
| [Memory and pointers](memory.md) | Choose a memory, load and store elements, and convert byte offsets. |
| [Compile-time evaluation](comptime.md) | Use `comptime`, arrays, byte slices, `std.mem`, and `std.ArrayList`. |
| [Comptime functions](parameters.md) | Create module instances with typed arguments. |
| [WAT transformations](wat.md) | Inspect and edit fields and references with `std.wat`. |
| [Testing and instrumentation](instrumentation.md) | Run tests with Wasmtime and measure WAT coverage. |
| [Image arithmetic](verification/image.md) | Verify image coordinates, compositing, color, JPEG transforms and lossless predictors. |
| [Resampling proofs](verification/resampling.md) | Check image coordinates, filter weights and RGBA8 rounding with Zig and Z3. |

The [examples](../examples/) directory contains runnable programs and
the modules they import.
