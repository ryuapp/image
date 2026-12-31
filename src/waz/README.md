# Waz

Waz is a language for WebAssembly that imports WebAssembly Text Format
(WAT) modules and transforms their fields at compile time.

## Building Waz

Run `mise install` at the repository root, then work from `src/waz`.
Waz uses Zig 0.17.1. Supported hosts are Windows x64
(with MSVC and the Windows SDK), Linux x64 and arm64, and macOS arm64.

The build downloads the [Wasmtime C API](https://github.com/bytecodealliance/wasmtime/releases/tag/v52.0.0)
and links it statically into Waz for tests and compile-time evaluation.
The generated `image.wasm` contains no Wasmtime runtime. Before distributing
Waz binaries, review the license included in the Wasmtime archive.

```sh
zig build -Doptimize=ReleaseFast
zig build test
```

The default CLI in `zig-out/bin` builds development Wasm without Binaryen.
For optimized releases, install the optional `waz-opt` backend alongside it.

```sh
zig build -Doptimize=ReleaseFast -Dwith-binaryen=true
zig build test -Dwith-binaryen=true
```

This option downloads Binaryen 133 and compiles its C++ library on the first
build. Use `-j4` to limit parallel compilation on machines with little memory.

To use an existing Binaryen installation, pass `-Dbinaryen=/path/to/binaryen`
with a directory containing `include/binaryen-c.h` and `lib/`.

## Documentation

Browse the [documentation](docs/README.md) or start with
[the CLI](docs/cli.md), [project builds](docs/build.md), or
[compile-time evaluation](docs/comptime.md).
