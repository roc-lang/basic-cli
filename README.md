[![Roc-Lang][roc_badge]][roc_link]

[roc_badge]: https://img.shields.io/endpoint?url=https%3A%2F%2Froc-lang.org%2Fbadge%2Froc.json
[roc_link]: https://github.com/roc-lang/roc

# basic-cli

A Roc [platform](https://github.com/roc-lang/roc/wiki/Roc-concepts-explained#platform) for command-line programs.

`basic-cli` provides effects and types for files, paths, directories, OS strings, environment variables, OS target discovery, standard I/O, terminal raw mode, child processes, signals, HTTP/HTTPS, TCP (including TLS client connections), Unix domain sockets, URLs, SQLite, random seeds, locales, sleeping, durations, and monotonic and UTC clocks.

## Supported targets

CI builds and runs the platform on these targets:

| Roc target | Operating system | Architecture |
| --- | --- | --- |
| `x64mac` | macOS | x86-64 |
| `arm64mac` | macOS | ARM64 |
| `x64musl` | Linux (musl) | x86-64 |
| `arm64musl` | Linux (musl) | ARM64 |
| `x64win` | Windows | x86-64 |

Other targets are not supported. Windows support is x86-64 only and links against the UCRT built into Windows 10 and 11, so applications do not need a separate Visual C++ runtime. Windows library sources, build commands, hashes, and licenses ship inside the platform bundle under `targets/x64win/PROVENANCE.json` and `targets/x64win/licenses/`. The bundle's `THIRD_PARTY_LICENSES.md` contains notices for all third-party code linked into every target's host.

## Host runtime behavior

These host details affect application design:

### HTTP and TLS

- HTTP and HTTPS speak HTTP/1 only. [Issue #455](https://github.com/roc-lang/basic-cli/issues/455) tracks HTTP/2 research and tradeoffs.
- HTTPS and `Tcp.connect_tls!` validate server certificates against bundled WebPKI roots by default. They ignore the OS trust store and `SSL_CERT_FILE`, so certificates trusted only via a local OS root are rejected. Pass `tls: { trust: AddPem(bytes) }` to add PEM trust roots, or `tls: { trust: DangerAcceptInvalidCerts }` during development, in the options for `Http.send!`, `Http.send_streaming!`, or `Tcp.connect_tls!`. That trust setting applies to every redirect hop. [Issue #454](https://github.com/roc-lang/basic-cli/issues/454) tracks default trust-store research.
- The timeout on an HTTP `Request` sets a deadline for the entire exchange, response body included; `NoTimeout` and `TimeoutMilliseconds(0)` leave it unbounded. `Http.send!` and functions built on it buffer the full response body in memory with no configurable size limit ([issue #436](https://github.com/roc-lang/basic-cli/issues/436)).
- `Http.send_streaming!` returns once the status and headers arrive and yields the body in chunks of at most 64 KiB, so downloads do not have to fit in memory. Its `idle_timeout` (default 30 seconds) bounds each individual wait (for headers and for each body chunk), so large downloads can keep the `Request` at `NoTimeout`. After an idle timeout or an acknowledged `Interrupted`, the response can still be read; passing the `Request` deadline is final. Each streaming response owns its connection and closes it when the body ends, hits a permanent error, or has no remaining references to the response or its streams. Request bodies are not streamed.
- HTTP redirects are opt-in via `{ max_redirects: n }` (default `0`). One request deadline covers every hop and the final body. Cross-origin hops strip credentials (`Authorization`, `Cookie`, `Proxy-Authorization`), and HTTPS-to-HTTP downgrades fail with `InsecureRedirect`.
- Requests default to `User-Agent: roc-basic-cli/0.28.1` while preserving any explicit `User-Agent` header. A non-empty body defaults to `Content-Type: text/plain` unless one is set; an empty body adds no `Content-Type`.
- A rejected certificate or failed TLS handshake returns `HttpErr(TlsErr({ host, reason, detail }))`: `host` is the hop that failed, `reason` is a `Tls.Reason` you can match on, and `detail` holds diagnostic text. Unusable `AddPem` roots fail with `HttpErr(BadPem(message))` before any network activity. Several other network failures currently return a generic HTTP transport error ([issue #438](https://github.com/roc-lang/basic-cli/issues/438)).

### TCP and Unix sockets

- TCP reads and writes always have a timeout. Each `Tcp.Connection` keeps the `io_timeout` it was created with (bounding each read or write as a whole), and `with_timeout` returns the same connection with a different timeout. Connect and accept waits are separate; only `accept!` allows `NoTimeout`. `Duration.zero` expires immediately, and expiry always returns `TcpErr(TimedOut)`.
- A TCP read that times out or is interrupted consumes nothing: bytes that already arrived stay buffered for the next read. A write that times out or is interrupted may have sent any prefix.
- `Tcp.connect_tls!` returns a regular `Tcp.Connection`. Its `connect_timeout` covers DNS resolution, TCP connection, and the TLS handshake, and reads and writes keep every TCP guarantee above. A failed handshake returns `TlsErr({ host, reason, detail })`, and bad PEM in `AddPem` returns `BadPem(_)` before any network activity. Post-handshake TLS errors return `TcpErr(Other(message))`, including a peer that closes without TLS `close_notify` (which is not treated as a clean end of input). Releasing the connection sends `close_notify` without waiting.
- `Tcp.Connection.read_until!`, `read_line!`, and `lines` enforce the connection's line limit (default 1 MiB, changed via `with_line_limit`) so an untrusted peer cannot trigger unbounded buffering. The host discards the rest of an over-long record before the next read returns.
- `UnixSocket` pathname streams work on Linux, macOS, and Windows 10 version 1803 (build 17134) or newer, including Windows 11. They share TCP's buffering, timeout, and line-limit rules (reporting `UnixSocketErr(IOErr)`). OS path limits and filesystem naming restrictions apply, and closing a listener does not unlink the socket file.

### Processes and signals

- Releasing the last reference to a spawned `Cmd.Child` kills and reaps it; an unused `_child` binding does not keep the process alive. `Pipe` output is read through `child.read!(duration)` and omitted from `child.wait!()`; use `Capture` to retain output for `wait!`. `.stdout(File(path, Append, {}))` and `.stderr(File(path, Truncate, {}))` write directly to disk with `File.Writer` modes and creation permissions. `MergeWithStdout` shares stdout's open file, and file-backed streams do not count against capture or pending-output budgets.
- `System.target!()` supplies opaque OS witnesses. `Cmd.exec!(unix, path, args)` replaces a Unix process at an exact executable path and bypasses Roc cleanup on success; `Cmd.call!(program, args)` runs a child process and requires exit code 0.
- `Signal.catch!` catches Ctrl-C and, with a `System.Unix` witness, SIGTERM (including default `systemctl stop`), SIGUSR1, SIGUSR2, and SIGWINCH. Blocking effects return bare `Interrupted`. Call `Signal.poll!()` before retrying effects or running application cleanup. Catching a signal does not clean up external resources automatically, and forced termination (such as `SIGKILL` or systemd's stop-timeout escalation) remains uncatchable.

### Files and SQLite

- `File.Writer` options apply `OwnerOnly` or `PublicRead` permissions only when creating a new regular file. Existing files keep their access grants; pair `RequireNew` with `OwnerOnly` for private files. Explicit permissions replace ACL grants and fail if the filesystem cannot enforce the policy.
- `File.Writer` buffers written bytes in the host and hands them to the OS when the buffer fills or on `flush!`. Releasing the last reference flushes remaining bytes and closes the file, but cannot report a flush error, so call `flush!` after the last write or use `File.with_writer!`. A crash loses buffered bytes.
- Every `Sqlite.open!` call opens its own connection; `Sqlite.open_in_memory!` and the path `":memory:"` each open a new private in-memory database. Connections wait up to 5 seconds for another connection's lock unless `busy_timeout` overrides it. A connection closes on `close!`, or when the `Db` and every unfinished `rows` stream created from it are released. Each connection caches up to 32 prepared statements keyed by SQL text, evicting the least recently used.

### Time

- `Utc` provides clock readings and signed epoch conversions. Use a package such as [roc-time](https://github.com/lukewilliamboswell/roc-time) for timestamp parsing, calendar math, and richer formatting. Its documented profiles use microseconds, while `Utc` stores nanoseconds. `Utc.to_iso_8601` displays whole seconds; signed epoch nanoseconds preserve the stored instant.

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
