#!/usr/bin/env python3
"""Correctness oracle for byte streams, run end to end through the Roc host.

`tests/stream-oracle.roc` is a client that obeys commands sent over a control
connection and replies with each result. This script is everything else: a
peer that misbehaves on purpose and a model of the documented rules that
every reply is checked against. The peer fragments its sends, sends records
longer than the limit, invalid UTF-8 and binary data, ends its output, resets
the connection, and stops reading. It also interrupts calls that are waiting.

One campaign uses one transport, named by the fixture's second argument:

* `tcp`: `Tcp.connect!`.
* `tls`: `Tcp.connect_tls!` to a TLS peer with the test certificate. Sessions
  also start with handshakes the trust options must reject.
* `unix`: `UnixSocket.connect!`. This transport has no resets.

All three share `src/socket.rs`, so the model is the same:

* A read returns the peer's bytes in order. Nothing is lost, repeated or made up.
* A zero timeout expires at once and does nothing.
* A read that times out consumes nothing, unless it was discarding the tail of
  an over-long record. A long timeout never expires while the model can
  complete the read.
* `read_until` and `read_line` follow the limit, discard and end-of-input rules.
  `read_line` strips one `\\n` and one `\\r` before it, and reports `BadUtf8`
  at the index of the first invalid byte.
* `chunks` and `lines` are those reads repeated, ending with the first error or
  at the end of input.
* A write that succeeded reaches the peer in full. A write that failed reaches
  it as a prefix, before anything a later write sends. A zero-timeout write
  sends nothing.
* A caught signal interrupts a waiting call, which consumes nothing. The event
  stays pending, so the next call is interrupted at once, until acknowledged.
  This is checked on Unix only, where the fixture reports its process id.
* Dropping the connection closes it.

Sessions come from a seeded generator that consults the model, so a read is
only given a long timeout when the model can complete it. A failing session is
shrunk to a shorter trace that still fails, and printed with its seed.

Run it the way CI does, through `scripts/test.py` (helper `stream-oracle`), or
on its own against a built fixture. That is the way to run a long campaign, or
to run under a wrapper such as valgrind:

    python3 scripts/stream_oracle.py --fixture ./stream-oracle --transport tls --sessions 2000 --seed 7
    python3 scripts/stream_oracle.py --fixture ./stream-oracle --wrap "valgrind -q --error-exitcode=99"
    python3 scripts/stream_oracle.py --fixture ./stream-oracle --replay failure.json

In helper mode, `BASIC_CLI_ORACLE_SESSIONS` and `BASIC_CLI_ORACLE_SEED` (a
number, or `random`) override the campaign size and first seed.
"""
from __future__ import annotations

import argparse
import json
import os
import queue
import random
import re
import shlex
import signal
import socket
import ssl
import tempfile
import struct
import subprocess
import sys
import threading
import time
from dataclasses import dataclass, field
from typing import Callable, Iterator

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
CERT = os.path.join(ROOT, "tests", "tls", "localhost-cert.pem")
KEY = os.path.join(ROOT, "tests", "tls", "localhost-key.pem")

CONTROL_PORT = 8095
DEFAULT_SESSIONS = 40
LONG_MS = 5000
SHORT_MS = (1, 5, 20, 50)
CHUNK_MAX = 64 * 1024
DEFAULT_LIMIT = 1_048_576
#: Enough to outgrow every OS's loopback buffers while the peer is not reading.
BLOCKING_WRITE = 32 * 1024 * 1024
#: Bytes a paused peer can hold without a small write blocking.
PAUSED_BUDGET = 16 * 1024
QUIET_S = 0.1
SETTLE_LIMIT_S = 15.0
MAX_STEPS = 30
LIMITS = (1, 2, 3, 5, 8, 16, 64, DEFAULT_LIMIT)
SHRINK_ATTEMPTS = 150
VERBOSE = bool(os.environ.get("BASIC_CLI_ORACLE_VERBOSE"))


# ---- Results ------------------------------------------------------------------

TIMED_OUT = ("err", "TcpErr(TimedOut)")
INTERRUPTED = ("err", "Interrupted")


def parse_result(text: str) -> tuple[str, object]:
    """One `Str.inspect` of a `Try`, as ("ok", bytes | None) or ("err", str)."""
    if text == "Ok({})":
        return ("ok", None)
    match = re.fullmatch(r"Ok\(\[(.*)\]\)", text)
    if match:
        inner = match[1]
        return ("ok", bytes(int(part) for part in inner.split(", ")) if inner else b"")
    match = re.fullmatch(r"Err\((.*)\)", text)
    if match:
        inner = match[1]
        bad_utf8 = re.fullmatch(r"BadUtf8\(\{.*\bindex: (\d+).*\}\)", inner)
        if bad_utf8:
            return ("err", f"BadUtf8@{bad_utf8[1]}")
        tls = re.fullmatch(r"TlsErr\(\{.*\breason: (\w+).*\}\)", inner)
        if tls:
            return ("err", f"TlsErr@{tls[1]}")
        # The connection types share one model; only the wrapper differs.
        if inner.startswith("UnixSocketErr("):
            inner = "TcpErr(" + inner[len("UnixSocketErr("):]
        return ("err", inner)
    return ("unparsed", text)


def show(result: object) -> str:
    if isinstance(result, tuple) and len(result) == 2 and result[0] == "ok":
        payload = result[1]
        if isinstance(payload, (bytes, bytearray)):
            return f"Ok({abbreviate(bytes(payload))})"
        return "Ok({})"
    if isinstance(result, tuple) and len(result) == 2:
        return f"{result[0].capitalize()}({result[1]})"
    return repr(result)


def abbreviate(data: bytes, keep: int = 48) -> str:
    if len(data) <= keep:
        return repr(data)
    return f"{data[:keep]!r}... ({len(data)} bytes)"


# ---- Model --------------------------------------------------------------------

class Block:
    """The read cannot complete with the bytes the peer has sent."""


BLOCK = Block()


@dataclass
class Exact:
    """The read completes with `result` and consumes `consume` bytes."""
    result: tuple[str, object]
    consume: int = 0
    discard_after: int | None = None


@dataclass
class UpTo:
    """The read completes with 1 to `most` of the next bytes."""
    most: int


Outcome = Block | Exact | UpTo


@dataclass
class Model:
    """What the client has been sent and not yet consumed.

    An over-long record is dropped as soon as it is reported: through its
    delimiter if that has been sent, otherwise everything sent so far, and
    bytes sent later up to and including the delimiter (`discarding`). The
    host drops them lazily, on its next read, but no read can see the
    difference, so the model can keep one stream.
    """
    pending: bytearray = field(default_factory=bytearray)
    discarding: int | None = None
    eof: bool = False
    reset: bool = False

    def send(self, data: bytes) -> None:
        if self.discarding is not None:
            index = data.find(bytes([self.discarding]))
            if index < 0:
                return
            data = data[index + 1:]
            self.discarding = None
        self.pending += data

    def close(self) -> None:
        self.eof = True
        self.discarding = None

    def apply(self, outcome: Exact) -> None:
        del self.pending[:outcome.consume]
        if outcome.discard_after is not None and not self.eof:
            self.discarding = outcome.discard_after


def read_up_to(model: Model, count: int) -> Outcome:
    if count == 0:
        return Exact(("ok", b""))
    if not model.pending:
        return Exact(("err", "EndOfInput")) if model.eof else BLOCK
    return UpTo(min(count, len(model.pending)))


def read_exactly(model: Model, count: int) -> Outcome:
    if count == 0:
        return Exact(("ok", b""))
    if len(model.pending) >= count:
        return Exact(("ok", bytes(model.pending[:count])), count)
    return Exact(("err", "UnexpectedEndOfInput")) if model.eof else BLOCK


def read_until(model: Model, delimiter: int, limit: int) -> Outcome:
    pending = model.pending
    index = pending.find(bytes([delimiter]), 0, limit)
    if index >= 0:
        return Exact(("ok", bytes(pending[:index + 1])), index + 1)
    if len(pending) > limit:
        exceeded = ("err", f"ReadLimitExceeded({limit})")
        tail = pending.find(bytes([delimiter]), limit)
        if tail >= 0:
            return Exact(exceeded, tail + 1)
        return Exact(exceeded, len(pending), discard_after=delimiter)
    if model.eof:
        if pending:
            return Exact(("ok", bytes(pending)), len(pending))
        return Exact(("err", "EndOfInput"))
    return BLOCK


def read_line(model: Model, limit: int) -> Outcome:
    outcome = read_until(model, ord("\n"), limit)
    if not isinstance(outcome, Exact) or outcome.result[0] != "ok":
        return outcome
    line = outcome.result[1]
    assert isinstance(line, bytes)
    if line.endswith(b"\n"):
        line = line[:-1]
        if line.endswith(b"\r"):
            line = line[:-1]
    try:
        line.decode("utf-8")
    except UnicodeDecodeError as error:
        return Exact(("err", f"BadUtf8@{error.start}"), outcome.consume)
    return Exact(("ok", line), outcome.consume)


def check_read(
    model: Model, outcome: Outcome, timeout_ms: int, actual: tuple[str, object],
) -> str | None:
    """Check one read's result against the model, and advance the model."""
    if timeout_ms == 0:
        return None if actual == TIMED_OUT else f"zero timeout returned {show(actual)}, not TcpErr(TimedOut)"
    if model.reset:
        return check_after_reset(model, actual)
    if actual == TIMED_OUT:
        if isinstance(outcome, Block) or timeout_ms < LONG_MS:
            return None
        return f"timed out after {timeout_ms} ms although the model can complete the read"
    if isinstance(outcome, Block):
        return f"returned {show(actual)}, but the peer has not sent enough to complete the read"
    if isinstance(outcome, UpTo):
        data = actual[1] if actual[0] == "ok" else None
        if not isinstance(data, bytes) or not data:
            return f"returned {show(actual)}, expected 1 to {outcome.most} bytes"
        if len(data) > outcome.most or data != bytes(model.pending[:len(data)]):
            return (
                f"returned {abbreviate(data)}, which is not a prefix of at most {outcome.most} of "
                f"the next bytes {abbreviate(bytes(model.pending))}"
            )
        del model.pending[:len(data)]
        return None
    if actual != outcome.result:
        return f"returned {show(actual)}, expected {show(outcome.result)}"
    model.apply(outcome)
    return None


def check_after_reset(model: Model, actual: tuple[str, object]) -> str | None:
    """Once the peer resets, the OS may drop what it had not delivered. A read
    may still return sent bytes, or fail, but never return bytes nobody sent."""
    if actual[0] == "err":
        # Any error a read can report: the bytes that did arrive may still
        # make a record too long, or invalid UTF-8.
        return None
    if actual[0] == "ok" and isinstance(actual[1], bytes):
        if actual[1] and actual[1] not in model.pending:
            return f"after a reset, returned {abbreviate(actual[1])}, which the peer never sent"
        return None
    return f"after a reset, returned {show(actual)}"


def check_stream(
    model: Model,
    items: list[tuple[str, object]],
    timeout_ms: int,
    step: Callable[[Model], Outcome],
    continues: Callable[[tuple[str, object]], bool],
) -> str | None:
    """`chunks` or `lines`: the read repeated until it ends the stream.

    `items` excludes the trailing `end`. A stream ends at the end of input
    (no item) or with the first error that does not concern a single item.
    """
    for position, item in enumerate(items):
        last = position == len(items) - 1
        if item[0] == "err" and not continues(item):
            if not last:
                return f"item {position} ended the stream with {show(item)}, but more items followed"
            return check_read(model, step(model), timeout_ms, item)
        problem = check_read(model, step(model), timeout_ms, item)
        if problem:
            return f"item {position}: {problem}"
    if model.reset:
        return None
    ending = step(model)
    if timeout_ms == 0 or not (isinstance(ending, Exact) and ending.result == ("err", "EndOfInput")):
        return f"the stream ended after {len(items)} items, but the model has not reached the end of input"
    return None


def chunk_continues(_item: tuple[str, object]) -> bool:
    return False


def line_continues(item: tuple[str, object]) -> bool:
    return str(item[1]).startswith(("BadUtf8@", "ReadLimitExceeded("))


# ---- Peer ---------------------------------------------------------------------

class Peer:
    """The server end of one session's data connection.

    A writer thread sends queued bytes, fragmented as asked, and ends the
    output (`eof`) or resets the connection in order with them. A reader
    thread drains whatever the client writes, unless paused.
    """

    def __init__(self, transport: str = "tcp") -> None:
        self.transport = transport
        self.directory: str | None = None
        if transport == "unix":
            self.directory = tempfile.mkdtemp(prefix="stream-oracle-")
            self.path = os.path.join(self.directory, "peer.sock")
            self.listener = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        else:
            self.listener = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        # A small receive buffer, inherited by the accepted socket, so a peer
        # that stops reading fills up quickly.
        try:
            self.listener.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 16 * 1024)
        except OSError:
            pass
        if transport == "unix":
            self.listener.bind(self.path)
        else:
            self.listener.bind(("127.0.0.1", 0))
            self.port = self.listener.getsockname()[1]
        self.listener.listen(4)
        self.sock: socket.socket | None = None
        self.outgoing: queue.Queue[tuple[str, bytes, list[int], float]] = queue.Queue()
        self.received = bytearray()
        self.last_received = time.monotonic()
        self.lock = threading.Lock()
        self.reading = threading.Event()
        self.reading.set()
        self.stopped = threading.Event()
        # Set when the client's end closes. Closing with unread input makes
        # the OS reset the connection rather than end it, so either counts.
        self.saw_close = threading.Event()
        self.threads: list[threading.Thread] = []

    def accept(self, timeout: float) -> bool:
        self.listener.settimeout(timeout)
        try:
            self.sock, _ = self.listener.accept()
        except socket.timeout:
            return False
        self.sock.settimeout(0.05)
        for target in (self._write_loop, self._read_loop):
            thread = threading.Thread(target=target, daemon=True)
            thread.start()
            self.threads.append(thread)
        return True

    def has_waiting_client(self) -> bool:
        return self.accept_raw(0.1)

    def accept_raw(self, timeout: float) -> bool:
        self.listener.settimeout(timeout)
        try:
            stray, _ = self.listener.accept()
        except socket.timeout:
            return False
        stray.close()
        return True

    def send(self, data: bytes, fragments: list[int], delay_ms: float) -> None:
        self.outgoing.put(("send", data, fragments, delay_ms))

    def end_output(self) -> None:
        self.outgoing.put(("eof", b"", [], 0))

    def reset(self) -> None:
        self.outgoing.put(("reset", b"", [], 0))

    def _write_loop(self) -> None:
        assert self.sock is not None
        while not self.stopped.is_set():
            try:
                kind, data, fragments, delay_ms = self.outgoing.get(timeout=0.05)
            except queue.Empty:
                continue
            try:
                if kind == "eof":
                    self.sock.shutdown(socket.SHUT_WR)
                elif kind == "reset":
                    # Close with a zero linger time: a reset, not an end.
                    linger = struct.pack("HH" if os.name == "nt" else "ii", 1, 0)
                    self.sock.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, linger)
                    self.sock.close()
                    return
                else:
                    bounds = [0] + [cut for cut in fragments if 0 < cut < len(data)] + [len(data)]
                    for number, (start, end) in enumerate(zip(bounds, bounds[1:])):
                        if number:
                            time.sleep(delay_ms / 1000)
                        self._send_all(data[start:end])
            except OSError:
                return

    def _send_all(self, data: bytes) -> None:
        assert self.sock is not None
        view = memoryview(data)
        while view and not self.stopped.is_set():
            try:
                sent = self.sock.send(view)
            except socket.timeout:
                continue
            view = view[sent:]

    def _read_loop(self) -> None:
        assert self.sock is not None
        while not self.stopped.is_set():
            if not self.reading.wait(0.05):
                continue
            try:
                data = self.sock.recv(256 * 1024)
            except socket.timeout:
                continue
            except OSError:
                self.saw_close.set()
                return
            if not data:
                self.saw_close.set()
                return
            with self.lock:
                self.received += data
                self.last_received = time.monotonic()

    def received_len(self) -> int:
        with self.lock:
            return len(self.received)

    def wait_for(self, count: int, limit_s: float = SETTLE_LIMIT_S) -> bool:
        deadline = time.monotonic() + limit_s
        while self.received_len() < count:
            if time.monotonic() > deadline:
                return False
            time.sleep(0.002)
        return True

    def wait_quiet(self) -> None:
        """Wait until nothing has arrived for `QUIET_S`, counting from the
        start of the wait at the earliest: a paused reader has a backlog."""
        started = time.monotonic()
        deadline = started + SETTLE_LIMIT_S
        while time.monotonic() < deadline:
            with self.lock:
                idle = time.monotonic() - max(self.last_received, started)
            if idle >= QUIET_S:
                return
            time.sleep(0.01)

    def close(self) -> None:
        self.stopped.set()
        for thread in self.threads:
            thread.join(timeout=2)
        for sock in (self.sock, self.listener):
            if sock is not None:
                try:
                    sock.close()
                except OSError:
                    pass
        if self.directory is not None:
            try:
                os.unlink(self.path)
            except OSError:
                pass
            os.rmdir(self.directory)


class TlsPeer(Peer):
    """A TLS server end. One thread drives the session through memory BIOs:
    Python's TLS objects must not be read and written from two threads.

    Pausing stops reading the socket itself, so the client's writes back up
    exactly as they do over plain TCP. Records already read are still
    decrypted. Ending the output sends `close_notify` and then the TCP end;
    the peer keeps reading after both.
    """

    def __init__(self) -> None:
        super().__init__("tcp")
        self.context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        self.context.load_cert_chain(CERT, KEY)
        self.handshaken = threading.Event()

    def serve_rejected_handshake(self) -> threading.Thread:
        """Answer one handshake that the client is expected to abort."""
        def serve() -> None:
            self.listener.settimeout(10)
            try:
                raw, _ = self.listener.accept()
            except OSError:
                return
            raw.settimeout(10)
            try:
                with self.context.wrap_socket(raw, server_side=True):
                    pass
            except (OSError, ssl.SSLError):
                pass
            finally:
                raw.close()
        thread = threading.Thread(target=serve, daemon=True)
        thread.start()
        return thread

    def begin_accept(self) -> None:
        """Accept and handshake in the background: the client's connect does
        not return until the server has answered its handshake."""
        def run() -> None:
            self.listener.settimeout(15)
            try:
                self.sock, _ = self.listener.accept()
            except OSError:
                return
            self.sock.setblocking(False)
            self._pump()
        thread = threading.Thread(target=run, daemon=True)
        thread.start()
        self.threads.append(thread)

    def accept(self, timeout: float) -> bool:
        return self.handshaken.wait(timeout)

    def _pump(self) -> None:
        assert self.sock is not None
        incoming, outgoing = ssl.MemoryBIO(), ssl.MemoryBIO()
        session = self.context.wrap_bio(incoming, outgoing, server_side=True)
        unsent = bytearray()
        pieces: list[bytes] = []
        next_piece_at = 0.0
        delay_s = 0.0
        shutdown_after_flush = False
        can_send = True
        import select
        while not self.stopped.is_set():
            reading = not self.handshaken.is_set() or self.reading.is_set()
            if reading or unsent:
                readable, _, _ = select.select(
                    [self.sock] if reading else [], [self.sock] if unsent else [], [], 0.01
                )
            else:
                # Winsock select requires at least one socket, even with a timeout.
                self.stopped.wait(0.01)
                readable = []
            if readable:
                try:
                    data = self.sock.recv(256 * 1024)
                    if data:
                        incoming.write(data)
                    else:
                        incoming.write_eof()
                except BlockingIOError:
                    pass
                except OSError:
                    self.saw_close.set()
                    return
            if not self.handshaken.is_set():
                try:
                    session.do_handshake()
                    self.handshaken.set()
                except ssl.SSLWantReadError:
                    pass
                except (ssl.SSLError, OSError):
                    return
            else:
                # Decrypt whatever has been read, paused or not: pausing only
                # stops reading the socket. A record left undecrypted would be
                # discarded by the shutdown that ends our output.
                while True:
                    try:
                        plain = session.read(256 * 1024)
                    except ssl.SSLWantReadError:
                        break
                    except OSError:
                        self.saw_close.set()
                        return
                    if not plain:
                        self.saw_close.set()
                        return
                    with self.lock:
                        self.received += plain
                        self.last_received = time.monotonic()
            if can_send and self.handshaken.is_set() and not pieces and not shutdown_after_flush:
                try:
                    kind, data, fragments, delay_ms = self.outgoing.get_nowait()
                except queue.Empty:
                    kind = None
                if kind == "send":
                    bounds = [0] + [cut for cut in fragments if 0 < cut < len(data)] + [len(data)]
                    pieces = [data[a:b] for a, b in zip(bounds, bounds[1:])]
                    delay_s = delay_ms / 1000
                    next_piece_at = time.monotonic()
                elif kind == "eof":
                    try:
                        session.unwrap()
                    except (ssl.SSLWantReadError, ssl.SSLError):
                        pass
                    shutdown_after_flush = True
                elif kind == "reset":
                    linger = struct.pack("HH" if os.name == "nt" else "ii", 1, 0)
                    self.sock.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, linger)
                    self.sock.close()
                    return
            if pieces and time.monotonic() >= next_piece_at:
                session.write(pieces.pop(0))
                next_piece_at = time.monotonic() + delay_s
            if can_send:
                unsent += outgoing.read()
            if unsent:
                try:
                    sent = self.sock.send(unsent)
                    del unsent[:sent]
                except BlockingIOError:
                    pass
                except OSError:
                    # The peer can close while our TLS records are still queued.
                    # Keep reading so EOF or reset can confirm the close.
                    can_send = False
                    pieces.clear()
                    unsent.clear()
            if shutdown_after_flush and not unsent:
                try:
                    self.sock.shutdown(socket.SHUT_WR)
                except OSError:
                    pass
                shutdown_after_flush = False


def make_peer(transport: str) -> Peer:
    return TlsPeer() if transport == "tls" else Peer(transport)


def closed_port() -> int:
    probe = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    probe.bind(("127.0.0.1", 0))
    port = probe.getsockname()[1]
    probe.close()
    return port


# ---- Control connection -------------------------------------------------------

class FixtureGone(Exception):
    """The fixture closed the control connection or stopped answering."""


class Control:
    def __init__(self, sock: socket.socket) -> None:
        self.sock = sock
        self.sock.settimeout(120)
        self.reader = sock.makefile("rb")
        # The fixture's first line: `hello <transport> <pid>`. A readiness
        # probe closes without one.
        try:
            hello = self.reader.readline().decode().split()
        except OSError as error:
            raise FixtureGone(f"no hello: {error}") from error
        if len(hello) != 3 or hello[0] != "hello":
            raise FixtureGone(f"expected a hello, got {hello!r}")
        self.transport = hello[1]
        self.pid = int(hello[2])

    def call(self, command: str) -> tuple[list[str], float]:
        # Older Windows Python versions use a coarse clock for monotonic().
        started = time.perf_counter_ns()
        try:
            self.sock.sendall(command.encode() + b"\n")
            lines = []
            while True:
                raw = self.reader.readline()
                if not raw:
                    raise FixtureGone(f"the fixture closed the control connection during `{command[:80]}`")
                line = raw.decode().rstrip("\n")
                if line == ".":
                    return lines, (time.perf_counter_ns() - started) / 1_000_000
                lines.append(line)
        except (OSError, socket.timeout) as error:
            raise FixtureGone(f"control connection failed during `{command[:80]}`: {error}") from error

    def say(self, text: str) -> None:
        for line in text.splitlines() or [""]:
            self.call(f"say {line}")

    def finish(self, passed: bool) -> None:
        try:
            self.sock.sendall(f"finish {'ok' if passed else 'fail'}\n".encode())
        except OSError:
            pass


# ---- Sessions -----------------------------------------------------------------

@dataclass
class Session:
    """One data connection: the model, the peer and what the client wrote."""
    control: Control
    peer: Peer
    model: Model = field(default_factory=Model)
    expected: bytearray = field(default_factory=bytearray)
    failed_write: tuple[int, int] | None = None  # (byte, at most this many sent)
    paused: bool = False
    paused_bytes: int = 0
    peer_gone: bool = False
    connected: bool = False
    output_ended: bool = False
    trace: list[dict] = field(default_factory=list)
    limit_hint: int = 8

    def settle(self, complete: bool = False, then: bytes = b"") -> str | None:
        """Wait until the client's bytes stop arriving, then check them.

        `complete` says the peer has seen the end of the client's output, so
        everything has arrived. `then` is what a write that just succeeded
        sent. A failed write may arrive as any prefix of itself, and more of
        it may follow later (from the OS's buffers, or a TLS session's, at the
        next call), but all of it must come before the bytes of any later
        write. So the prefix is only settled once a later write or the end
        shows where it stops.
        """
        if self.peer_gone or self.paused:
            return None
        if not complete:
            self.peer.wait_quiet()
        with self.peer.lock:
            received = bytes(self.peer.received)
        if received[:len(self.expected)] != bytes(self.expected):
            return first_difference("the peer received", received, bytes(self.expected))
        extra = received[len(self.expected):]
        if then:
            if not extra.endswith(then):
                return first_difference("after the last write, the peer received", extra[-len(then):], then)
            extra = extra[:-len(then)]
        if self.failed_write is not None:
            byte, most = self.failed_write
            if len(extra) > most or extra.strip(bytes([byte])):
                return (
                    f"after a failed write of {most} x {byte}, the peer received "
                    f"{abbreviate(extra)}, which is not a prefix of it"
                )
            if complete or then:
                self.expected += extra
                self.failed_write = None
            if then:
                self.expected += then
            return None
        if extra:
            return f"the peer received {abbreviate(extra)} that no write sent (a deferred or duplicated write)"
        self.expected += then
        return None


def first_difference(what: str, actual: bytes, expected: bytes) -> str:
    index = next((i for i, (a, b) in enumerate(zip(actual, expected)) if a != b), min(len(actual), len(expected)))
    return (
        f"{what} {len(actual)} bytes, expected {len(expected)}; first difference at byte {index}: "
        f"{abbreviate(actual[index:index + 16])} vs {abbreviate(expected[index:index + 16])}"
    )


def bytes_csv(data: bytes) -> str:
    return ",".join(str(byte) for byte in data) if data else "-"


def run_step(session: Session, step: dict) -> str | None:
    """Perform one step and check what came back. Returns a problem, if any."""
    model, peer, control = session.model, session.peer, session.control
    kind = step["kind"]
    if kind == "send":
        data = bytes.fromhex(step["data"])
        peer.send(data, step.get("fragments", []), step.get("delay_ms", 0))
        model.send(data)
        return None
    if kind == "eof":
        peer.end_output()
        model.close()
        session.output_ended = True
        return None
    if kind == "reset":
        peer.reset()
        model.reset = True
        session.peer_gone = True
        return None
    if kind == "pause":
        problem = session.settle() if session.failed_write is not None else None
        peer.reading.clear()
        session.paused = True
        session.paused_bytes = 0
        return problem
    if kind == "resume":
        peer.reading.set()
        session.paused = False
        return session.settle()
    if kind == "connect":
        return connect(session, step)
    if kind == "interrupt":
        return interrupt(session, step["call"])
    if kind == "drop":
        # Check the client's output first: if the close resets the connection,
        # the OS may discard what the peer has not read yet.
        if not session.peer_gone:
            if session.paused:
                peer.reading.set()
                session.paused = False
            problem = session.settle()
            if problem:
                return problem
        control.call("drop")
        session.connected = False
        if session.peer_gone:
            return None
        if not peer.saw_close.wait(10):
            return "the peer never saw the dropped connection close"
        return session.settle(complete=True)

    ms = step["ms"]
    if kind in ("read_up_to", "read_exactly", "read_until", "read_line"):
        lines, elapsed = control.call(command_for(step))
        return check_single(model, outcome_for(model, step), ms, lines, elapsed)
    if kind == "chunks":
        lines, _ = control.call(f"chunks {ms}")
        if not lines or lines[-1] != "end":
            return f"malformed chunks reply {lines!r}"
        items = [parse_result(line) for line in lines[:-1]]
        return check_stream(model, items, ms, lambda m: read_up_to(m, CHUNK_MAX), chunk_continues)
    if kind == "lines":
        lines, _ = control.call(f"lines {ms} {step['limit']}")
        if not lines or lines[-1] != "end":
            return f"malformed lines reply {lines!r}"
        items = [parse_result(line) for line in lines[:-1]]
        return check_stream(model, items, ms, lambda m: read_line(m, step["limit"]), line_continues)
    if kind in ("write", "write_repeat"):
        lines, elapsed = control.call(command_for(step))
        actual = parse_result(lines[0]) if len(lines) == 1 else ("unparsed", lines)
        data, byte, size = written_by(step)
        return check_write(session, ms, actual, elapsed, data, byte, size)
    return f"unknown step {step!r}"


def command_for(step: dict) -> str:
    """The fixture command for a call on the data connection."""
    kind, ms = step["kind"], step["ms"]
    if kind == "read_up_to":
        return f"read_up_to {ms} {step['count']}"
    if kind == "read_exactly":
        return f"read_exactly {ms} {step['count']}"
    if kind == "read_until":
        return f"read_until {ms} {step['limit']} {step['delimiter']}"
    if kind == "read_line":
        return f"read_line {ms} {step['limit']}"
    if kind == "write":
        return f"write {ms} {bytes_csv(bytes.fromhex(step['data']))}"
    if kind == "write_repeat":
        return f"write_repeat {ms} {step['byte']} {step['count']}"
    raise ValueError(f"no command for {step!r}")


def outcome_for(model: Model, step: dict) -> Outcome:
    kind = step["kind"]
    if kind == "read_up_to":
        return read_up_to(model, step["count"])
    if kind == "read_exactly":
        return read_exactly(model, step["count"])
    if kind == "read_until":
        return read_until(model, step["delimiter"], step["limit"])
    return read_line(model, step["limit"])


def written_by(step: dict) -> tuple[bytes | None, int, int]:
    """A write step's bytes (None for a repeat), first byte and size."""
    if step["kind"] == "write":
        data = bytes.fromhex(step["data"])
        return data, (data[0] if data else 0), len(data)
    return None, step["byte"], step["count"]


def connect(session: Session, step: dict) -> str | None:
    """Connect over the campaign's transport. `refused` targets nothing; a
    zero timeout must not reach the listener; for TLS, `trust` and `host`
    choose a handshake the trust options accept or must reject."""
    peer, control, transport, ms = session.peer, session.control, session.control.transport, step["ms"]
    expected_reason = None
    rejected = None
    if transport == "unix":
        target = os.path.join(peer.directory or "", "missing.sock") if step.get("refused") else peer.path
        command = f"connect_unix {target} {ms}"
    else:
        port = closed_port() if step.get("refused") else peer.port
        if transport == "tls":
            trust = step.get("trust", "pem")
            host = step.get("host", "localhost")
            trust_arg = trust
            if trust == "pem":
                # Send bytes so the client needn't interpret the helper's native path.
                with open(CERT, "rb") as certificate:
                    trust_arg = bytes_csv(certificate.read())
            command = f"connect_tls {host} {port} {ms} {trust_arg}"
            if trust == "default":
                expected_reason = "UnknownIssuer"
            elif host != "localhost" and trust == "pem":
                expected_reason = "NameMismatch"
            if expected_reason and not step.get("refused") and ms:
                rejected = peer.serve_rejected_handshake()  # type: ignore[attr-defined]
            elif not step.get("refused") and ms:
                peer.begin_accept()  # type: ignore[attr-defined]
        else:
            command = f"connect {port} {ms}"
    (line,), _ = control.call(command)
    actual = parse_result(line)
    if rejected is not None:
        rejected.join(10)
    if step.get("refused"):
        if actual not in (("err", "TcpErr(ConnectionRefused)"), ("err", "TcpErr(NotFound)"), TIMED_OUT):
            return f"connecting to nothing returned {show(actual)}"
        return None
    if ms == 0:
        if actual != TIMED_OUT:
            return f"a zero connect timeout returned {show(actual)}"
        if peer.has_waiting_client():
            return "a connect with a zero timeout still reached the listener"
        return None
    if expected_reason:
        if actual != ("err", f"TlsErr@{expected_reason}"):
            return f"a handshake the trust must reject returned {show(actual)}, expected TlsErr {expected_reason}"
        return None
    if actual != ("ok", None):
        return f"connect returned {show(actual)}"
    if not peer.accept(10):
        return "connect succeeded but the peer never accepted"
    session.connected = True
    return None


def interrupt(session: Session, call: dict) -> str | None:
    """Signal the fixture while `call` waits. The call and an immediate repeat
    must both be interrupted, consuming nothing, and the event must then be
    there to acknowledge."""
    pid = session.control.pid
    timer = threading.Timer(0.05, lambda: os.kill(pid, signal.SIGUSR1))
    timer.start()
    lines, elapsed = session.control.call("interruptible " + command_for(call))
    timer.join()
    if len(lines) != 3:
        return f"expected two results and the caught events, got {lines!r}"
    first, second, caught = parse_result(lines[0]), parse_result(lines[1]), lines[2]
    if first != INTERRUPTED:
        return f"a call waiting when the signal arrived returned {show(first)}, not Interrupted"
    if second != INTERRUPTED:
        return f"with the event still pending, the next call returned {show(second)}, not Interrupted"
    if caught != "[User1]":
        return f"acknowledging returned {caught}, expected [User1]"
    if elapsed > LONG_MS * 0.8:
        return f"the interrupted call took {elapsed:.0f} ms, close to its {LONG_MS} ms timeout"
    if call["kind"] == "write_repeat":
        session.failed_write = (call["byte"], call["count"])
    return None


def check_single(model: Model, outcome: Outcome, ms: int, lines: list[str], elapsed: float) -> str | None:
    if len(lines) != 1:
        return f"expected one result line, got {lines!r}"
    actual = parse_result(lines[0])
    if actual == TIMED_OUT and ms > 0 and elapsed < ms * 0.9 - 1:
        return f"timed out after {elapsed:.1f} ms, before its {ms} ms timeout"
    return check_read(model, outcome, ms, actual)


def check_write(
    session: Session, ms: int, actual: tuple[str, object], elapsed: float,
    data: bytes | None, byte: int, size: int,
) -> str | None:
    if ms == 0:
        if actual != TIMED_OUT:
            return f"a zero-timeout write returned {show(actual)}"
        if session.failed_write is None:
            session.failed_write = (byte, 0)
        return None
    if session.peer_gone or session.model.reset:
        if actual == ("ok", None) or (actual[0] == "err" and str(actual[1]).startswith("TcpErr(")):
            return None
        return f"a write after a reset returned {show(actual)}"
    if actual == ("ok", None):
        written = data if data is not None else bytes([byte]) * size
        if session.failed_write is not None and not session.paused:
            return session.settle(then=written)
        session.expected += written
        if session.paused:
            session.paused_bytes += size
            return None
        if not session.peer.wait_for(len(session.expected)):
            return f"a write of {size} bytes succeeded, but the peer received only {session.peer.received_len() - (len(session.expected) - size)} of them"
        with session.peer.lock:
            tail = bytes(session.peer.received[len(session.expected) - size:len(session.expected)])
        if tail != written:
            return first_difference("the peer received", tail, written)
        return None
    if actual == TIMED_OUT:
        if ms >= LONG_MS and not session.paused:
            return f"a write of {size} bytes timed out after {elapsed:.0f} ms to a peer that was reading"
        if elapsed < ms * 0.9 - 1:
            return f"a write timed out after {elapsed:.1f} ms, before its {ms} ms timeout"
        session.failed_write = (byte, size)
        return None
    return f"a write returned {show(actual)}"


# ---- Generator ----------------------------------------------------------------

def generate_data(rng: random.Random, limit: int) -> bytes:
    kind = rng.choices(
        ["line", "crlf", "piece", "pipes", "binary", "bad_utf8", "at_limit", "big"],
        weights=[20, 8, 12, 8, 10, 8, 10, 4],
    )[0]
    word = lambda: "".join(rng.choice("abcxyz éλ") for _ in range(rng.randint(0, 8))).encode()
    if kind == "line":
        return word() + b"\n"
    if kind == "crlf":
        return word() + b"\r\n"
    if kind == "piece":
        return word()
    if kind == "pipes":
        return b"|".join(word() for _ in range(rng.randint(1, 3))) + b"|"
    if kind == "binary":
        return bytes(rng.choice([0, 10, 13, 124, 255, 128, rng.randrange(256)]) for _ in range(rng.randint(1, 24)))
    if kind == "bad_utf8":
        return rng.choice([b"\xff\n", b"ok\xc3\n", b"\xe2\x82\n", b"\xed\xa0\x80\n", b"\xc0\x80\n", b"ab\xf0\x9f\x98\n"])
    if kind == "at_limit":
        # Records around the limit, terminated or not: the boundary where a
        # read must wait, return the record, or report it too long.
        size = max(0, min(limit, 64) + rng.choice([-2, -1, 0, 1]))
        return b"x" * size + rng.choice([b"\n", b"|", b""])
    size = rng.randint(CHUNK_MAX - 100, 3 * CHUNK_MAX)
    blob = bytearray(b"y" * size)
    if rng.random() < 0.6:
        blob[rng.randrange(size)] = ord("\n")
    return bytes(blob)


def fragments_for(rng: random.Random, size: int) -> list[int]:
    if size < 2 or rng.random() < 0.6:
        return []
    return sorted(rng.sample(range(1, size), min(size - 1, rng.randint(1, 4))))


def read_timeout(rng: random.Random, completes: bool) -> int:
    if completes:
        return rng.choices([LONG_MS, rng.choice(SHORT_MS), 0], weights=[75, 15, 10])[0]
    return rng.choices([rng.choice(SHORT_MS), 0], weights=[85, 15])[0]


def generate_step(rng: random.Random, session: Session) -> dict:
    model = session.model
    transport = session.control.transport
    # Mostly the session's own limit, so the data generated around it meets
    # reads that use it.
    limit = session.limit_hint if rng.random() < 0.7 else rng.choice(LIMITS)
    can_send = not session.output_ended and not session.peer_gone
    choices: list[tuple[str, int]] = [("read", 45), ("stream", 8), ("write", 12)]
    if can_send:
        choices += [("send", 30), ("eof", 4)]
        if transport != "unix":
            choices += [("reset", 1)]
    if not session.peer_gone:
        choices += [("pause_write", 3)]
    if session.control.pid and not model.eof and not session.peer_gone:
        choices += [("interrupt", 3)]
    choices += [("drop", 1)]
    kind = rng.choices([name for name, _ in choices], weights=[weight for _, weight in choices])[0]

    if kind == "send":
        data = generate_data(rng, limit)
        return {"kind": "send", "data": data.hex(), "fragments": fragments_for(rng, len(data)),
                "delay_ms": rng.choice([0, 0, 1, 3])}
    if kind in ("eof", "reset", "drop"):
        return {"kind": kind}
    if kind == "interrupt":
        # A call that must wait: more bytes than the peer has sent, or a
        # write a paused peer cannot take.
        if session.paused and session.failed_write is None:
            last = session.trace[-1] if session.trace else {}
            call = {"kind": "write_repeat", "byte": (last.get("byte", 0) % 255) + 1,
                    "count": BLOCKING_WRITE, "ms": LONG_MS}
        else:
            call = {"kind": "read_exactly", "count": len(model.pending) + 1, "ms": LONG_MS}
        return {"kind": "interrupt", "call": call}
    if kind == "read":
        op = rng.choice(["read_up_to", "read_exactly", "read_until", "read_line"])
        if op == "read_up_to":
            count = rng.choice([0, 1, 2, 3, 7, 64, CHUNK_MAX, 1_000_000])
            return {"kind": op, "count": count, "ms": read_timeout(rng, not isinstance(read_up_to(model, count), Block))}
        if op == "read_exactly":
            count = rng.choice([0, 1, 2, 5, 16, len(model.pending), len(model.pending) + 1, len(model.pending) + 1, 70_000])
            return {"kind": op, "count": count, "ms": read_timeout(rng, not isinstance(read_exactly(model, count), Block))}
        if op == "read_until":
            delimiter = rng.choice([ord("|"), ord("\n"), 0])
            outcome = read_until(model, delimiter, limit)
            return {"kind": op, "delimiter": delimiter, "limit": limit,
                    "ms": read_timeout(rng, not isinstance(outcome, Block))}
        return {"kind": op, "limit": limit, "ms": read_timeout(rng, not isinstance(read_line(model, limit), Block))}
    if kind == "stream":
        op = rng.choice(["chunks", "lines"])
        # A long timeout would only expire at the end, so use one only once the
        # stream is certain to reach the end of input.
        ms = LONG_MS if model.eof and rng.random() < 0.7 else rng.choice(SHORT_MS + (0,))
        step = {"kind": op, "ms": ms}
        if op == "lines":
            step["limit"] = limit
        return step
    if kind == "write":
        if session.paused:
            if session.failed_write is not None or session.paused_bytes > PAUSED_BUDGET:
                return {"kind": "resume"}
            return {"kind": "write", "data": bytes(rng.randrange(256) for _ in range(rng.randint(1, 512))).hex(), "ms": LONG_MS}
        if rng.random() < 0.15:
            return {"kind": "write_repeat", "byte": rng.randrange(1, 256), "count": 1_000_000, "ms": LONG_MS}
        data = bytes(rng.randrange(256) for _ in range(rng.randint(0, 64)))
        return {"kind": "write", "data": data.hex(), "ms": rng.choice([LONG_MS] * 9 + [0])}
    # pause_write: stop reading, then a write that cannot fit times out.
    if session.paused:
        if session.failed_write is not None or session.paused_bytes > PAUSED_BUDGET:
            return {"kind": "resume"}
        last = session.trace[-1] if session.trace else {}
        byte = (last.get("byte", 0) % 255) + 1
        return {"kind": "write_repeat", "byte": byte, "count": BLOCKING_WRITE, "ms": rng.choice([20, 50])}
    return {"kind": "pause"}


def preamble(rng: random.Random, transport: str) -> list[dict]:
    steps = []
    roll = rng.random()
    if roll < 0.08:
        steps.append({"kind": "connect", "refused": True, "ms": LONG_MS})
    elif roll < 0.16:
        steps.append({"kind": "connect", "ms": 0})
    elif transport == "tls" and roll < 0.24:
        steps.append({"kind": "connect", "trust": "default", "ms": LONG_MS})
    elif transport == "tls" and roll < 0.32:
        steps.append({"kind": "connect", "host": "127.0.0.1", "ms": LONG_MS})
    connect_step = {"kind": "connect", "ms": LONG_MS}
    if transport == "tls" and rng.random() < 0.3:
        # Accepting any certificate also accepts one for another name.
        connect_step.update(trust="danger", host="127.0.0.1")
    steps.append(connect_step)
    return steps


def adjust(step: dict, session: Session) -> dict | None:
    """Make a recorded step valid in a replay whose state differs (shrinking)."""
    model = session.model
    kind = step["kind"]
    if kind == "interrupt":
        call = step["call"]
        if model.eof or session.peer_gone or (call["kind"] == "write_repeat") != session.paused:
            return None
        if call["kind"] == "read_exactly":
            return {"kind": "interrupt", "call": dict(call, count=len(model.pending) + 1)}
        return step
    if kind in ("send", "eof", "reset") and (session.output_ended or session.peer_gone):
        return None
    if kind in ("pause", "resume") and session.peer_gone:
        return None
    step = dict(step)
    if step.get("ms") == LONG_MS:
        if kind == "read_up_to" and isinstance(read_up_to(model, step["count"]), Block) \
                or kind == "read_exactly" and isinstance(read_exactly(model, step["count"]), Block) \
                or kind == "read_until" and isinstance(read_until(model, step["delimiter"], step["limit"]), Block) \
                or kind == "read_line" and isinstance(read_line(model, step["limit"]), Block) \
                or kind in ("chunks", "lines") and not model.eof:
            step["ms"] = 50
    if kind in ("write", "write_repeat") and session.paused and step.get("ms") == LONG_MS \
            and step.get("count", len(step.get("data", "")) // 2) > PAUSED_BUDGET:
        step["ms"] = 50
    return step


# ---- Running ------------------------------------------------------------------

@dataclass
class Failure:
    seed: int | None
    problem: str
    trace: list[dict]
    fixture_gone: bool = False


def run_session(control: Control, steps: Iterator[dict] | Callable[[Session], dict | None]) -> Failure | None:
    """Run one session. `steps` is a fixed trace, or a generator that is given
    the session and returns the next step (or None to stop)."""
    peer = make_peer(control.transport)
    session = Session(control, peer)
    problem = None
    gone = False
    try:
        source = steps if callable(steps) else (lambda s, it=iter(steps): next(it, None))
        while True:
            step = source(session)
            if step is None:
                break
            if not callable(steps):
                step = adjust(step, session)
                if step is None:
                    continue
                if step["kind"] not in ("connect",) and not session.connected and step["kind"] not in ("send", "eof", "reset", "pause", "resume"):
                    continue
            session.trace.append(step)
            started = time.monotonic()
            problem = run_step(session, step)
            if VERBOSE:
                shown = {key: value for key, value in step.items() if key not in ("kind", "data")}
                print(f"  {step['kind']} {shown} {(time.monotonic() - started) * 1000:.0f} ms"
                      + (f" -> {problem}" if problem else ""), file=sys.stderr, flush=True)
            if problem or step["kind"] == "drop":
                break
        if problem is None and session.connected:
            session.trace.append({"kind": "drop"})
            problem = run_step(session, {"kind": "drop"})
        elif problem is None:
            problem = session.settle()
    except FixtureGone as error:
        problem, gone = str(error), True
    finally:
        if session.connected and not gone:
            try:
                control.call("drop")
            except FixtureGone:
                gone = True
        peer.close()
    return Failure(None, problem, session.trace, gone) if problem else None


def generated(seed: int, transport: str) -> Callable[[Session], dict | None]:
    rng = random.Random(seed)
    opening = preamble(rng, transport)
    count = rng.randint(4, MAX_STEPS)
    limit = rng.choice(LIMITS[:-1])

    def next_step(session: Session) -> dict | None:
        session.limit_hint = limit
        if opening:
            return opening.pop(0)
        if len(session.trace) >= count + 3:
            # Reads after the end of input or a reset are where consuming
            # too much shows, so carry on for a few steps after either.
            last_end = max((i for i, step in enumerate(session.trace) if step["kind"] in ("eof", "reset")), default=None)
            if last_end is None or len(session.trace) - last_end > 6:
                return None
        if session.peer_gone and len(session.trace) > count // 2 + 3:
            return None
        return generate_step(rng, session)

    return next_step


def shrink(failure: Failure, attempt: Callable[[list[dict]], Failure | None]) -> Failure:
    """Remove steps while the trace still fails, in windows of halving size."""
    best = failure
    tries = 0
    size = max(1, len(best.trace) // 2)
    while size >= 1 and tries < SHRINK_ATTEMPTS:
        start = 0
        while start < len(best.trace) and tries < SHRINK_ATTEMPTS:
            candidate = best.trace[:start] + best.trace[start + size:]
            if not any(step["kind"] == "connect" and not step.get("refused") and step.get("ms") != 0
                       and step.get("trust") != "default" and not (step.get("host") and step.get("trust", "pem") == "pem")
                       for step in candidate):
                start += size
                continue
            tries += 1
            result = attempt(candidate)
            if result is not None:
                best = Failure(failure.seed, result.problem, result.trace)
            else:
                start += size
        size //= 2
    return best


def report(failure: Failure, sessions_run: int) -> str:
    lines = [
        f"stream oracle: FAILED in session {sessions_run} (seed {failure.seed})",
        f"problem: {failure.problem}",
        "trace (replay with scripts/stream_oracle.py --replay):",
        json.dumps({"seed": failure.seed, "trace": failure.trace}),
    ]
    for number, step in enumerate(failure.trace):
        shown = {key: (abbreviate(bytes.fromhex(value)) if key == "data" else value)
                 for key, value in step.items() if key != "kind"}
        lines.append(f"  {number:>3}. {step['kind']} {shown if shown else ''}".rstrip())
    return "\n".join(lines)


class Campaign:
    """Sessions with consecutive seeds. `connect` returns the fixture's
    control connection; it is called again after the fixture dies only if
    `can_restart`, which shrinking needs."""

    def __init__(self, sessions: int, seed: int, connect: Callable[[], Control], can_restart: bool) -> None:
        self.sessions = sessions
        self.seed = seed
        self.connect = connect
        self.can_restart = can_restart
        self.control: Control | None = None
        self.started = False

    def live_control(self) -> Control:
        if self.control is None:
            if self.started and not self.can_restart:
                raise FixtureGone("the fixture is gone and cannot be restarted")
            self.started = True
            self.control = self.connect()
        return self.control

    def attempt(self, run: Callable[[Control], Failure | None]) -> Failure | None:
        try:
            failure = run(self.live_control())
        except FixtureGone as gone:
            failure = Failure(None, str(gone), [], True)
        if failure is not None and failure.fixture_gone:
            self.control = None
        return failure

    def run(self, replay: list[dict] | None = None) -> tuple[bool, str]:
        if replay is not None:
            failure = self.attempt(lambda control: run_session(control, replay))
            return (failure is None, report(failure, 1) if failure else "stream oracle: replay passed")
        for number in range(self.sessions):
            seed = self.seed + number
            failure = self.attempt(lambda control: run_session(control, generated(seed, control.transport)))
            if failure is None:
                continue
            failure.seed = seed
            print(f"stream oracle: session {number + 1} (seed {seed}) failed: {failure.problem}; shrinking",
                  file=sys.stderr, flush=True)
            if failure.trace and (self.can_restart or not failure.fixture_gone):
                shrunk = shrink(failure, lambda trace: self.attempt(lambda control: run_session(control, trace)))
                shrunk.seed = seed
                failure = shrunk
            return False, report(failure, number + 1)
        transport = self.control.transport if self.control else "?"
        signals = "with" if self.control and self.control.pid else "without"
        return True, (f"stream oracle: {self.sessions} {transport} sessions passed "
                      f"(seeds {self.seed}..{self.seed + self.sessions - 1}, {signals} signals)")

    def conclude(self, passed: bool, text: str) -> None:
        print(text, file=sys.stderr, flush=True)
        if not passed:
            # The fixture may be gone, so keep the report where it can be found.
            path = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "target", "stream-oracle-failure.txt")
            os.makedirs(os.path.dirname(path), exist_ok=True)
            with open(path, "w", encoding="utf-8") as file:
                file.write(text + "\n")
        try:
            control = self.live_control()
            control.say(text)
            control.finish(passed)
        except FixtureGone:
            pass


def campaign_settings(args: argparse.Namespace) -> tuple[int, int]:
    sessions = args.sessions or int(os.environ.get("BASIC_CLI_ORACLE_SESSIONS", DEFAULT_SESSIONS))
    seed_text = str(args.seed) if args.seed is not None else os.environ.get("BASIC_CLI_ORACLE_SEED", "1")
    seed = random.randrange(1, 2**31) if seed_text == "random" else int(seed_text)
    return sessions, seed


def accept_fixture(listener: socket.socket) -> Control:
    """Accept the fixture, skipping readiness probes (which close at once)."""
    while True:
        sock, _ = listener.accept()
        try:
            return Control(sock)
        except FixtureGone:
            sock.close()


def serve(args: argparse.Namespace) -> int:
    """Helper mode: wait for fixtures on the control port, one campaign each."""
    listener = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    listener.bind(("127.0.0.1", args.port))
    listener.listen(8)
    while True:
        first = accept_fixture(listener)
        sessions, seed = campaign_settings(args)
        controls = iter([first])
        campaign = Campaign(sessions, seed, lambda: next(controls), can_restart=False)
        passed, text = campaign.run()
        campaign.conclude(passed, text)


def spawn(args: argparse.Namespace) -> int:
    """Standalone mode: start the fixture ourselves, again after each crash."""
    listener = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    listener.bind(("127.0.0.1", 0))
    listener.listen(8)
    port = listener.getsockname()[1]
    processes: list[subprocess.Popen[bytes]] = []

    def start() -> Control:
        command = shlex.split(args.wrap or "") + [args.fixture, str(port), args.transport]
        processes.append(subprocess.Popen(command))
        listener.settimeout(60)
        sock, _ = listener.accept()
        return Control(sock)

    sessions, seed = campaign_settings(args)
    campaign = Campaign(sessions, seed, start, can_restart=True)
    replay = None
    if args.replay:
        with open(args.replay, encoding="utf-8") as file:
            replay = json.load(file)["trace"]
    passed, text = campaign.run(replay)
    campaign.conclude(passed, text)
    for process in processes:
        try:
            code = process.wait(timeout=60)
        except subprocess.TimeoutExpired:
            process.kill()
            code = None
        if passed and code not in (0, None):
            print(f"stream oracle: the fixture exited with {code}", file=sys.stderr)
            passed = False
    return 0 if passed else 1


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--port", type=int, default=CONTROL_PORT, help="control port in helper mode")
    parser.add_argument("--fixture", help="a built tests/stream-oracle.roc to start (standalone mode)")
    parser.add_argument("--transport", choices=["tcp", "tls", "unix"], default="tcp", help="standalone mode only")
    parser.add_argument("--wrap", help="a command to run the fixture under, such as valgrind")
    parser.add_argument("--sessions", type=int)
    parser.add_argument("--seed", help="first seed, or `random`")
    parser.add_argument("--replay", help="a JSON trace printed by a failure")
    args = parser.parse_args()
    if args.fixture:
        return spawn(args)
    return serve(args)


if __name__ == "__main__":
    sys.exit(main())
