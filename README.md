[![Roc-Lang][roc_badge]][roc_link]

[roc_badge]: https://img.shields.io/endpoint?url=https%3A%2F%2Froc-lang.org%2Fbadge%2Froc.json
[roc_link]: https://github.com/roc-lang/roc

# basic-cli

A Roc [platform](https://github.com/roc-lang/roc/wiki/Roc-concepts-explained#platform) for command-line programs.

`basic-cli` provides filesystem, process, terminal, networking (HTTP, TCP/TLS, Unix sockets), SQLite, environment, random, locale, and clock effects for native CLI apps.

## Supported targets

CI builds and runs the platform on these targets:

| Roc target | Operating system | Architecture |
| --- | --- | --- |
| `x64mac` | macOS | x86-64 |
| `arm64mac` | macOS | ARM64 |
| `x64musl` | Linux (musl) | x86-64 |
| `arm64musl` | Linux (musl) | ARM64 |
| `x64win` | Windows | x86-64 |

Release bundles ship prebuilt hosts only for these common targets to keep archive size down. If you need another target, you can build the platform host from source (see [CONTRIBUTING.md](CONTRIBUTING.md)).

Prebuilt Windows support is x86-64 only and links against the UCRT built into Windows 10 and 11, so applications do not need a separate Visual C++ runtime. Windows library sources, build commands, hashes, and licenses ship inside the platform bundle under `targets/x64win/PROVENANCE.json` and `targets/x64win/licenses/`. The bundle's `THIRD_PARTY_LICENSES.md` contains notices for all third-party code linked into every target's host.

## Examples

The [examples](examples/) directory has runnable CLI programs covering files, commands, URLs, HTTP, SQLite, TCP/TLS, terminal raw mode, and standard I/O.

The checked-in examples pin the [`0.28.1` release](https://github.com/roc-lang/basic-cli/releases/tag/0.28.1):

```roc
app [main!] { pf: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst" }
```

Use Roc **`nightly-2026-11-13-03dce41`** or later.

To run examples against a local checkout, build the platform first and point the header to `"../platform/main.roc"`; see [CONTRIBUTING.md](CONTRIBUTING.md).

HTTP examples use Roc's builtin `Json` parser and encoder directly through `Http.get!` and `Http.send_json!`.

## Documentation

- [`0.28.1` release documentation](https://roc-lang.github.io/basic-cli/0.28.1/)
- [latest main branch](https://roc-lang.github.io/basic-cli/main/)

## Nix

Fetch the pinned published platform without rebuilding its Rust hosts:

```sh
nix build github:roc-lang/basic-cli#platform  # result/main.roc and result/targets/
nix build github:roc-lang/basic-cli#bundle    # result is the original release archive
```

The default package is `platform`. Both outputs fetch the release recorded in [`nix/release.json`](nix/release.json) instead of building this checkout's platform sources. The flake also exposes the compiler and dependency pins needed for offline application builds; see [nix/README.md](nix/README.md).

## Help

Ask questions on [Roc Zulip](https://roc.zulipchat.com), especially in `#beginners`.

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md) for local setup, verification, generated glue, API conventions, and docs publishing.
