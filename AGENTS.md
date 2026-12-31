# Setup and build

From the repository root, run `mise trust` and `mise install` to set up Zig.
Run `mise build` to build Waz and generate `waz-out/image.wasm` (development).
Use `mise run build:release` for the optimized Wasm. For the JS package, run
`vp install` and `vp pack`.

# Third-party notices

Read [NOTICE.md](NOTICE.md) before adding or changing third-party code, data,
or models. Keep third-party license texts, attributions, and patent notices
together in the root `NOTICE.md`.

- In source files, comments, and documentation, link or point to `NOTICE.md`.
  Do not copy notice text into those files or create separate per-codec notices.
- Keep third-party terms separate from the project's MIT-0 license.
- When packaging the library, include `NOTICE.md` in full.
