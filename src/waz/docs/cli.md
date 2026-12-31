# Command line

With `zig-out/bin` on your PATH, run:

```sh
waz build examples/main.waz
waz build examples/main.waz -o answer.wasm
waz build examples/main.waz --verify-memory memory.json
waz test examples/main.waz
waz check
waz fmt
waz fmt --check
```

`waz build examples/main.waz` writes `waz-out/main.wasm` in the working
directory. Project builds use the directory containing `build.waz` as
the base. Use `-o` to override both the default and `setOutput`.
`check` validates the source and imported WAT without optimization or output.
`fmt` rewrites changed Waz files and prints their paths. `fmt --check` only
reports unformatted files and exits with status 1 if any are found.

With a local `build.waz`, `waz check` checks the project entry point.
Use `waz check .` to scan the whole directory. Without a manifest, the
default is a recursive check. Both `check` and `fmt` accept files and
directories. Directory scans skip hidden directories, `node_modules`,
`zig-pkg`, `zig-out`, and `waz-out`. Formatting only touches `.waz` files.

See [Testing and instrumentation](instrumentation.md) for `waz test` options.

## Build options

| Option | Effect |
| --- | --- |
| `-o path` | Choose the output file. |
| `-O0`, `-O1` | Use Waz's built-in emitter. Both remove unreachable functions. The default `-O1` also folds constant i32 additions, subtractions and multiplications. |
| `-O2` through `-O4` | Run the optional [Binaryen backend](../README.md#building-waz) at the requested level. |
| `--inline-limit N` | Set the always-inline size threshold for Binaryen. |
| `--import-symbols` | Allow WAT imports from unlinked namespaces to be supplied by the host. Also available with `waz check`. |
| `--time-report` | Print timing information for the build stages. |
| `--verify-memory path.json` | [Check memory ranges](memory.md#checking-memory-ranges-in-the-shared-ir) in the shared IR before emission. |
| `--contracts file.json` | Require the memory analysis to prove [function contracts](memory.md#function-contracts). Requires `--verify-memory`. |

An explicit level overrides the [project setting](build.md). Development
builds and `check` use the [native WAT subset](modules.md#linking-wat-modules)
and never automatically invoke Binaryen.

Waz keeps its typed expression IR for language checks. Both Waz and WAT
then lower to a flat list of stack instructions per function. The shared
passes fold constants and optionally check memory ranges. At higher
optimization levels Binaryen reads the emitted module. WAT syntax only
supported by Binaryen still uses its original frontend at those levels.

[All guides](README.md)
