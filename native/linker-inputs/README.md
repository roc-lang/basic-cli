# Linker inputs

The `Linker inputs` workflow builds native runtime archives independently of the Rust host. Dispatch it manually on the default branch to publish a content-addressed prerelease with an attached `linker-inputs.lock.json` that pins each target archive by URL, SHA-256, and size. Platform builds (`scripts/build.py`) consume the committed [`linker-inputs.lock.json`](../../linker-inputs.lock.json) to download, verify, and unpack those runtime archives alongside the freshly built Rust host.

## What the producer builds

[`recipe.json`](recipe.json) pins musl `1.2.6` and Zig `0.17.0`'s bundled LLVM libunwind source tree:

- **Linux (`x64musl`, `arm64musl`):** compiles `rcrt1.o`, `libc.a`, and `libunwind.a` as PIC for baseline CPUs (`-mcpu=baseline`). A small patch to musl's `ldso/dlstart.c` treats an absent dynamic section in `rcrt1.o` as empty, supporting both static PIE and fixed-address static executables. Native checks test both executable forms with stored function pointers, thread-local storage, and threads.
- **Windows (`x64win`):** builds `windows_support.lib` using `scripts/windows_runtime.py`'s source-verified startup and UCRT/Win32 import-library producer. Its native check tests initializer tables, TLS, security cookies, and MSVC type-info support.

Each archive includes source hashes (`LINKER_INPUTS.json`) and original license texts. The Rust host static libraries (`libhost.a`, `host.lib`) are built separately by the platform consumer workflows.

## Building locally

Local builds require Python 3.12, Zig 0.17.0, and GNU `make` (Linux native checks also require GNU `ld` and `readelf`):

```sh
python3 scripts/linker_inputs.py build --target x64musl --directory dist/linker-inputs
```

Publication requires all three targets (`x64musl`, `arm64musl`, `x64win`) to pass validation on their native OS and architecture.

## Fixed-address compatibility removal

`0.28.1` moved the Roc nightly pin past `roc-lang/roc#12949`, so `Static runtime validation` now tests static PIE loading, development-backend callbacks, and native execution against the official nightly. The currently pinned linker inputs still carry the `rcrt1.o` fixed-address compatibility patch; it is harmless for PIE and was left intact for the `0.28.1` patch release.

At the next linker-input refresh, remove the fixed-address startup patch and `-no-pie` producer check from `scripts/linker_inputs.py`, then publish and pin new inputs built from unpatched `rcrt1.o`.
