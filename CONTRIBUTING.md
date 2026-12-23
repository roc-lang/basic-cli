# Contributing

Thanks for helping improve `basic-cli`.

CI uses a pinned Roc nightly from [`roc-lang/nightlies`](https://github.com/roc-lang/nightlies). For local work, match the `nightly-tag` pinned in [`.github/workflows/ci.yml`](.github/workflows/ci.yml) so your compiler matches the committed host ABI. Download the archive for that tag and OS from [`roc-lang/nightlies` releases](https://github.com/roc-lang/nightlies/releases).

## Code of Conduct

We follow the Roc [Code of Conduct](https://github.com/roc-lang/roc/blob/main/CODE_OF_CONDUCT.md).

## Version Requirements

Check your local compiler version:

```sh
roc version
```

To install the pinned nightly locally, extract the downloaded archive and add the directory containing `roc` to your `PATH`.

## Nix Development Environment

On supported Linux and macOS systems with Nix's `nix-command` and `flakes` features enabled, the flake provides the pinned Roc nightly, the Rust toolchain and cross-compilation standard libraries, Zig, Python, Valgrind (Linux only), and `simple-http-server` for previewing docs. Enter it with:

```sh
nix develop
```

To load the shell automatically, install [`direnv`](https://direnv.net/) and hook it into your shell. The checked-in `.envrc` uses `use flake`; install [`nix-direnv`](https://github.com/nix-community/nix-direnv) as well if your `direnv` version does not include it, then approve `.envrc` once:

```sh
direnv allow
```

`flake.lock` pins every flake input. `flake.nix` pins the Roc nightly by release tag, and that tag must match the workflows so the devshell and CI stay aligned (see [Updating Roc Glue](#updating-roc-glue)). Tags come from [`roc-overlay`](https://github.com/roc-lang/roc-overlay), which mirrors [`roc-lang/nightlies`](https://github.com/roc-lang/nightlies). After changing the tag, refresh the input:

```sh
nix flake update roc-overlay
```

When bumping `channel` in `rust-toolchain.toml` to a version newer than the locked [`rust-overlay`](https://github.com/oxalica/rust-overlay) manifests, update `rust-overlay` too:

```sh
nix flake update rust-overlay
```

## Updating Roc Glue

CI pins a specific nightly so the compiler and committed host ABI glue stay in sync. When updating the nightly pin in the workflows:

1. Update `flake.nix` to the same `rocpkgs` release tag and run `nix flake update roc-overlay`.
2. Run `python3 scripts/check_roc_nightly.py` to confirm every workflow and `flake.nix` pin matches.
3. Run `./ci/regenerate_glue.sh` to refresh `src/roc_platform_abi.rs`.
4. Reconcile `src/lib.rs` and host modules if generated names or layouts changed.
5. Run the Rust checks under [Verification](#verification) and `./scripts/test.py`.

## Verification

### Rust host checks

CI formats, lints, and unit-tests the Rust host on Linux, macOS, and Windows. Run these before pushing host changes:

```sh
cargo fmt --all -- --check
cargo clippy --locked --all-targets -- -D warnings
cargo test --locked --all-targets
```

Clippy runs with warnings denied. Because `src/roc_platform_abi.rs` is generated, relax any Clippy lint it needs on its `mod` declaration in `src/lib.rs` with a comment explaining why, never by hand-editing the generated file or adding a crate-wide allow.

### End-to-end test suite

Run the full local suite before opening release or CI-facing changes:

```sh
./scripts/test.py
```

Set `ROC` to test with a specific compiler without editing `PATH`, or pass `--no-build` to reuse an already built host:

```sh
ROC=/path/to/roc ./scripts/test.py
./scripts/test.py --no-build
```

The default command builds and bundles the native host, serves that bundle over localhost, and formats, checks, tests, builds, and runs every example. During validation and build operations, `scripts/test.py` temporarily rewrites example headers to the localhost bundle URL and restores them afterward. That lets checked-in examples stay pinned to the latest published release while local runs and PRs test the current checkout. Process input, environment, fixtures, helper servers, exit codes, and separate stdout/stderr assertions all work on Unix and Windows.

`scripts/test_spec.json` is the source of truth for the test matrix. Every `.roc` app under `examples/`, `tests/`, and `tests/resource-lifetimes/` must have one entry. Set `enabled` to `false` to skip an app, or set a stage flag to `false` under `stages` or `platforms.windows` to skip a single stage without editing the runner. Add named entries to an app's `cases` array to run one compiled binary with different arguments, stdin, environment, fixtures, helper servers, exit codes, or output checks (`happy` is just a naming convention).

The runner uses the compiler cache by default on Unix, except `roc check` on `platform/main.roc` (which always runs with `--no-cache` to catch dependency warnings and compile-time literal issues) and all Windows runs (which pass `--no-cache`). `scripts/test.py` also keeps a targeted `--no-cache` fallback for `x64musl` and `x64mac` builds when running `nightly-2026-10-12-2664a27`, where a cache warmed by `roc check` and `roc test` caused the command stress helper to SIGSEGV ([reproduction](https://github.com/roc-lang/basic-cli/actions/runs/39512913704)).

CI splits source validation, cross-target compilation, and native execution across all five targets declared in `platform/main.roc` (`x64mac`, `arm64mac`, `x64win`, `x64musl`, `arm64musl`), then executes each target's binaries on a matching native runner (including arm64 Linux for `arm64musl`). You can run each stage independently:

```sh
./scripts/test.py --operation validate
./scripts/test.py --operation build --target x64musl --artifact-dir dist/example-binaries
./scripts/test.py --operation run --target x64musl --artifact-dir dist/example-binaries
```

On Linux, pass `--valgrind` with Valgrind 3.28 or newer to run native artifacts under Memcheck. Valgrind 3.28 fixed a false positive on Roc tag-union padding ([Valgrind bug 523434](https://bugs.kde.org/show_bug.cgi?id=523434)):

```sh
./scripts/test.py --operation run --target x64musl --artifact-dir dist/example-binaries --valgrind
```

CI also runs focused checks for OS witness boundaries (`python3 scripts/test_system_api.py`), musl allocator syscall churn on Linux (`python3 scripts/test_musl_allocator.py`, requiring `strace`), and real systemd stop cleanup on Linux musl targets (`sudo python3 scripts/test_systemd_cleanup.py dist/example-binaries/<target>/signal-cleanup`).

### Resource lifetime checks

Every OS checks native resource handles (file readers and writers, sockets, listeners, child processes, HTTP responses, and SQLite connections and row streams) during the test suite. A run case with `"live_handles": 0` in `scripts/test_spec.json` sets `BASIC_CLI_LIVE_HANDLES`, causing the host to report open handles to stderr after `main!` returns and fail if the total is non-zero:

```text
live handles: 0
live handles[Child]: 0
live handles[FileReader]: 0
...
```

The report covers normal returns, errors, and exit codes (it is skipped on crashes). Every example that opens a handle carries this assertion, along with the fixtures in `tests/resource-lifetimes/` (covering port release, stream EOF, shared aliases, command reuse, and early returns). Add `"live_handles": 0` to any new app that opens a handle. Unit tests in `src/resources.rs` verify exactly-once native finalization, and command tests verify child reaping.

These counters are the only check that catches a leaked handle. Handle boxes live in the host's typed address ranges instead of the general heap (see `src/resources.rs`), so Valgrind cannot see them, and the native value behind a leaked handle stays reachable from its slot instead of showing up as lost.

On statically linked musl binaries, the static allocator is also invisible to Valgrind's heap accounting, so zero reported allocations alone does not prove cleanup. On x86-64 glibc Linux, run the same diagnostic CI uses:

```sh
ROC=/path/to/pinned/roc python3 scripts/test_resource_lifetimes.py
```

This builds an isolated glibc diagnostic platform under `target/` and runs `tests/resource-lifetimes/` against a debug host under Valgrind. It rejects memory errors, definite or indirect leaks, and non-zero live-handle totals, and tracks file descriptors (process-owned reactor descriptors and reachable service state can stay open until exit).

### Correctness oracles

Example cases test expected outputs you write by hand. The correctness oracles test every result against a state model of the documented rules across seeded sessions that exercise failure paths. Each oracle pairs a thin Roc fixture obeying commands over a control socket with a Python script holding the misbehaving peer, model, and generator:

- **Streams** (`tests/stream-oracle.roc`, `scripts/stream_oracle.py`): covers `Tcp.Connection` (plain TCP and TLS) and `UnixSocket.Connection`, which share `src/socket.rs`. The peer fragments sends, sends records around the line limit, sends invalid UTF-8 and large blobs, closes output, resets connections, and stalls reads to force write timeouts. TLS sessions also test handshakes that trust options must reject.
- **HTTP** (`tests/http-oracle.roc`, `scripts/http_oracle.py`): runs two servers on separate ports so redirects can cross origins. It scripts redirect chains with every form of `Location` (including missing, duplicated, and invalid values), all body framings, truncated bodies, stalls around the idle timeout and request deadline, and connections closed without a response. The model follows `platform/Http.roc` hop by hop, checking every request the servers received (method, body, kept and stripped headers) plus final status, length, headers, and body.

On Unix, both fixtures catch `SIGUSR1` and report their PID so the oracles can interrupt waiting calls and verify that reads consume nothing and events stay pending until acknowledged.

Failures print a seed and replayable JSON trace or scenario (the stream oracle shrinks failing traces first). CI runs fixed campaigns via the `stream-oracle` and `http-oracle` helpers in `scripts/test_spec.json` on every target and under Valgrind. To run longer campaigns or replay a failure locally:

```sh
roc build tests/stream-oracle.roc --output=target/stream-oracle
python3 scripts/stream_oracle.py --fixture target/stream-oracle --transport tls --sessions 2000 --seed random
python3 scripts/stream_oracle.py --fixture target/stream-oracle --wrap "valgrind -q --error-exitcode=99"
python3 scripts/stream_oracle.py --fixture target/stream-oracle --replay failure.json

roc build tests/http-oracle.roc --output=target/http-oracle
python3 scripts/http_oracle.py --fixture target/http-oracle --scenarios 1000 --seed random
```

Set `BASIC_CLI_ORACLE_SESSIONS` and `BASIC_CLI_ORACLE_SEED` to adjust the campaigns run by `scripts/test.py`, and `BASIC_CLI_ORACLE_VERBOSE=1` to print each stream step. Under `scripts/test.py`, failures print through the fixture and are also saved to `target/stream-oracle-failure.txt` or `target/http-oracle-failure.txt` in case the fixture crashes. Test the oracle models with:

```sh
python3 -m unittest scripts/test_stream_oracle.py scripts/test_http_oracle.py
```

Update the model and its tests whenever you change a documented rule. When adding a transport backed by `src/socket.rs`, wire it into both the stream fixture and the oracle peer.

### Native linker inputs and static runtime

The `Linker inputs` workflow builds native runtime archives independently of the Rust host. `linker-inputs.lock.json` pins each target archive by URL, SHA-256, and size. Normal host builds fetch the required target archive into a shared content-addressed cache, verify it, and unpack the runtime beside the freshly built Rust host (GitHub Actions caches those archives). Published platform bundles include all runtime inputs, provenance, and licenses.

To update runtime inputs: edit the producer recipe (`native/linker-inputs/recipe.json`), run its native matrix, and dispatch `Linker inputs` on the default branch. Download the published `linker-inputs.lock.json`, run `python3 scripts/pin_linker_inputs.py /path/to/linker-inputs.lock.json`, regenerate third-party notices, and commit the updated lock and metadata files. Keep generated target objects and libraries out of Git.

The pinned Roc nightly emits static PIE executables on Linux. The `Static runtime validation` workflow checks randomized loading, development-backend callbacks, and native execution against the pinned runtime release. Linux Rust and C host code compiles as PIC, and the producer validates startup with stored function pointers, thread-local data, and threads on both Linux architectures.

### Windows host inputs

Building the host on Windows x64 requires Python 3.11 or newer, the pinned Rust toolchain, Zig 0.17.0 on `PATH` (or via `ZIG`), and the Windows SDK/MSVC build tools used by Rust's MSVC target. Install Rust's notices and LLVM tools with:

```sh
rustup component add rust-docs llvm-tools-preview
```

The Rust target is `x86_64-pc-windows-msvc`, and `zig cc` compiles `ring` and SQLite against that ABI and the Windows SDK headers using a small flag-translating adapter (no separate LLVM/`clang-cl` install is needed). Every Windows build step uses the same version-checked Zig executable. The adapter is snapshotted into a path keyed by the compiler path, compiler SHA-256, and adapter file hashes so changing any of them invalidates Cargo's native build cache.

Run `python scripts/build.py --target x64win`, then `python -m unittest scripts/test_windows_runtime.py`. `scripts/build.py` compiles `host.lib`, restores the pinned `windows_support.lib` archive (startup code plus UCRT/Win32 import libraries built by `scripts/windows_runtime.py` in the `Linker inputs` workflow) from `linker-inputs.lock.json`, collects the actual Cargo and Rust notices, and validates the result. `python scripts/windows_runtime.py --check` verifies the library and notice inventories independently before bundling. Release artifacts must transfer the full `platform/targets/x64win/` directory, including `PROVENANCE.json` and `licenses/`. Empty target placeholders are allowed only when passing `--stub-missing-targets` for local test bundles.

The Windows runtime links against the UCRT built into Windows 10 and 11. Vendored Roc sources are checked against `native/windows/UPSTREAM.json`; update the recorded commit, hashes, and original license together when changing them. New native dependencies or license expressions need review before adding them to the accepted set in `scripts/windows_runtime.py`.

### Third-party notices

`THIRD_PARTY_LICENSES.md` ships in every bundle. Everything below its marker comment is generated; do not edit that part by hand. Regenerate it after changing `Cargo.lock`, `rust-toolchain.toml`, or pinned native inputs:

```sh
python3 scripts/third_party_notices.py
```

The script runs `cargo metadata` for every Roc target, walks normal dependencies (excluding build and dev dependencies), and embeds every license file and top-of-file source copyright notice from each linked package. It fails on any license expression outside the reviewed set in `scripts/windows_runtime.py` or on any package missing a license file. CI and the release workflow run `--check` and fail if the committed file is stale.

### Nix release checks

After changing Nix release outputs, run `nix flake check`. This builds and runs an application against the pinned published platform inside the Nix sandbox; see [`nix/README.md`](nix/README.md).

### Release tooling and workflow

Run the release-tooling regression tests with:

```sh
python3 -m unittest scripts/test_check_release_version.py scripts/test_check_release_branch.py scripts/test_check_version_bump.py scripts/test_update_nix_release.py scripts/test_check_roc_nightly.py scripts/test_windows_runtime.py scripts/test_third_party_notices.py scripts/test_linker_inputs.py
```

Stable releases must be dispatched from the default branch. To publish a branch candidate, dispatch the `Release` workflow on that branch with an `X.Y.Z-rcN` version. Branch candidates run the same build and bundle tests, publish a GitHub prerelease with `docs.tar.gz`, and skip default-branch follow-up PRs and GitHub Pages publication. Commit the matching Cargo version on the candidate branch before dispatching so the release tag points to versioned sources.

The `Release` workflow runs `scripts/check_version_bump.py` with a 120-second timeout on `roc bump` and saves its output in `.release/bump-output.txt`. It currently runs with `--mode warn` so comparison errors and timeouts warn without blocking publication. That mode was originally kept because `roc bump` cannot extract a public API mentioning an unexposed type, and `0.25.0`'s `Sqlite` row decoders took the unexposed `Host.SqliteStmt`; switch to `--mode require` once verified against post-0.25 predecessors.

## Rust Glue

The Rust host ABI is generated from `platform/main.roc` using Roc's `RustGlue.roc` generator:

```sh
./ci/regenerate_glue.sh
./ci/regenerate_glue.sh --check
```

Commit `src/roc_platform_abi.rs` alongside any platform API change and the matching Rust host updates.

By default, the script looks for a sibling `../roc` checkout. Override paths when needed:

```sh
ROC=../roc/zig-out/bin/roc ROC_SRC=../roc ./ci/regenerate_glue.sh
```

Use `ci/regenerate_glue.sh --check` when reviewing platform ABI changes; CI treats the committed Rust glue as the host ABI source of truth. Do not edit generated glue by hand.

## API conventions

New public APIs are reviewed against these rules. A proposal states its decisions and assumptions, not open questions.

### Methods

- An operation on a value is a method on that value's type, called with receiver syntax (`reader.lines()`). Module-level functions are for constructors, entry points (`Tcp.connect!`, `Duration.seconds(5)`), and process-global operations (`Stdin.line!()`).
- Prefer dispatched names: `to_str`, `to_inspect`, `is_eq`, operators, and `map`.

### Options

- One function per operation. Put tuning parameters in a trailing nominal options record with defaulted fields (`{}` for all defaults); do not add `_with` twins or an options argument where nothing needs tuning.
- Positional arguments are the subject, the data, and the requested amount. A single mandatory value is positional.
- A setting that outlives one call (such as a timeout or line limit) lives on the handle and changes via a pure `with_…` method.

### Timeouts and limits

- Timeouts use `Duration`, and `Duration.zero` expires immediately. Mandatory timeouts are positional; optional ones use `timeout : [NoTimeout, After(Duration)] ?? NoTimeout`, or a finite default where waiting forever is unsafe.
- Builders take `timeout(Duration)`; omitting it means no deadline.
- The wait to connect or accept is separate from the resulting connection's I/O timeout.
- Timeout expiry is never a bare `TimedOut` beside a wrapper. Where the cause is `IOErr`, use that variant (`TcpErr(TimedOut)`). Inside a module's nominal error, use `IOErr(TimedOut)`; a whole-operation deadline may be its own variant (`Cmd.Err.TimedOut(PartialOutput)`). HTTP follows [#438](https://github.com/roc-lang/basic-cli/issues/438).
- Byte limits use `max_bytes : U64`, or `[NoLimit, MaxBytes(U64)]` when unlimited is valid; exceeding a limit returns `ReadLimitExceeded(U64)`. Only network reads have a default line limit.

### Cooperative stop requests and OS-specific effects

- Cooperative cancellation returns bare `Interrupted` beside the module's normal errors and takes precedence over a simultaneously expired timeout. Pending caught events stay sticky until `Signal.poll!()` acknowledges them.
- Register signal handlers before acquiring resources. Interrupted reads keep unread bytes; interrupted writes can make partial progress. Return only after any worker acknowledges cancellation so it cannot write later. Cleanup operations must remain available while an event is pending.
- Keep shared APIs portable. Obtain opaque OS evidence from `System.target!` and require it explicitly for Unix-only operations; do not add pure witness factories, codecs, or environment-based target detection.

### End of input and streams

- A single read ends with `Err(EndOfInput)`; a short fixed-size read returns `Err(UnexpectedEndOfInput)`; an empty `Ok` is real data. Lines strip the `\n` terminator and at most one preceding `\r`.
- `BadUtf8` is always the builtin `BadUtf8({ problem : Str.Utf8Problem, index : U64 })` from `Str.from_utf8(bytes)?`, never re-wrapped.
- `chunks`, `lines`, and `rows` are pure, infallible, and perform no I/O. `chunks` takes no argument on any source; the host chooses chunk sizes up to 64 KiB.
- Stream items are `Try(value, err)`. A source error (including a timeout) is the final item; the handle stays usable and a new stream can be started. An error about one item (`BadUtf8`, `ReadLimitExceeded` on a single network line, or a row that fails to decode) is not terminal. An error that would recur on every item (such as a missing column) is a source error, reported once.
- Examples name every per-item error tag; none writes `Err(_) => {}` on a stream item.
- No read-ahead in Roc: a stream over a source that direct calls also read (`Stdin`, `File.Reader`, `Tcp.Connection`) buffers nothing a later direct read would miss. Batch in the host instead.

### Naming

- Use `!` if and only if effectful. Use `_utf8` and `_bytes` only to distinguish two existing forms of the same operation.
- Keep builtin names' builtin meanings; unit constructors (`Duration.seconds(5)`) omit `from_`.
- Omit `..` from result types (the compiler warns on it).

### Errors

- The `err` of every public `Try` is a structural tag union; nominal types appear as payloads only. Only typed values cross the host boundary.
- A module's failures arrive under `<Module>Err(cause)`, where `cause` is `IOErr` or the module's nominal error (in which an OS failure is `IOErr(IOErr)`). A second wrapper needs a different payload and a stated reason: `PathErr(IOErr, Path)` carries the path, and `SourceErr(err)` carries a caller's stream error.
- Every nominal error type declares `is_eq : _` and `to_str`, and may declare `to_inspect`.
- Conditions callers match on sit bare beside the wrapper: `EndOfInput`, `UnexpectedEndOfInput`, `BadUtf8`, `ReadLimitExceeded`, `Closed`, `NoRows`, `BadExitStatus`.

### Handles

- Handles clean up on last release; add `close!` only when closing can fail or its timing matters.
- `Closed` is one bare tag, used only on types with `close!` (no `DbClosed`). A scoped function that closes for the caller (`File.with_writer!`) does not return it.

### At a call site

A module following these rules reads like this:

```roc
conn = Demo.connect!("example.org", { connect_timeout: Duration.seconds(1), io_timeout: Duration.seconds(5) })?
expect conn.with_timeout(Duration.zero).read_line!() == Err(DemoErr(TimedOut))

for! item in conn.lines() {
    match item {
        Ok(line) => Stdout.line!(line)?
        Err(BadUtf8(_)) => {}
        Err(ReadLimitExceeded(_)) => {}
        Err(DemoErr(err)) => { return Err(DemoErr(err)) }
    }
}
```

## Examples

Every checked-in example should pass `roc check`, `roc test`, and `roc build` with the pinned nightly.

Examples are runnable programs showing realistic workflows; they do not try to cover every public function. Include a top-level `main!` type annotation. When the full platform error row would clutter an example, map low-level errors into a small example-domain error or use `_` for the error type. Prefer postfix `?`, infix `?`, or `??` for effect results instead of discarding them.

HTTP examples use Roc's builtin `Json` parser and encoder directly through `Http.get!` and `Http.send_json!`.

Examples intentionally kept out of CI while an API or compiler blocker is tracked use the `.todoroc` extension and must carry a TODO comment linking to a GitHub issue. Rename them back to `.roc` once they check and build with the current nightly.

## Documentation

Generate platform docs from `platform/main.roc` (the package applications consume):

```sh
ROC_DOCS_URL_ROOT=/basic-cli/main roc docs --output=generated-docs platform/main.roc
```

Preview generated docs locally:

```sh
cd generated-docs
simple-http-server --nocache --index
```

The `Release` workflow attaches `docs.tar.gz`, reconstructs the versioned docs site from release assets, deploys it to GitHub Pages, and opens a follow-up PR updating `Cargo.toml`, `Cargo.lock`, checked-in examples, and `nix/release.json`. The `Deploy docs to Pages` workflow reconstructs released docs and adds freshly generated `main` docs without committing generated HTML to the repository.
