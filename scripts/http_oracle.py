#!/usr/bin/env python3
"""Correctness oracle for `Http`, run end to end through the Roc host.

`tests/http-oracle.roc` sends each request it is given and replies with what
came back. This script runs two HTTP servers on different ports, so redirects
can cross origins. Each scenario scripts one response chain and a model
predicts every request the servers should see and the result the client
should get. The servers misbehave on purpose:

* framing: `Content-Length`, chunked, close-delimited, or a body shorter than
  its `Content-Length`;
* stalls before the head or in the body, longer or shorter than the idle
  timeout or the request deadline, and connections closed with no response;
* redirect chains of 301, 302, 303, 307 and 308, with each form of `Location`
  (absolute path, relative, absolute URL, scheme-relative, another origin),
  missing, duplicated or invalid, and limits below the chain's length.

The rules the model holds `Http` to, from `platform/Http.roc`:

* Redirects are followed only with `max_redirects` above zero. A redirect
  without `Location` is the response. Two are `AmbiguousRedirectLocation`. One
  more redirect than allowed is `RedirectLimitExceeded(max)`.
* POST becomes GET with no body on 301 and 302, and anything but HEAD on 303,
  which also drops `Content-*`, `Digest` and `Expect`. 307 and 308 keep both.
* Hop-by-hop headers, and those `Connection` names, never reach a server.
  `Authorization`, `Cookie` and `Proxy-Authorization` do not cross origins.
* `User-Agent` and, for a body, `Content-Type` get defaults the caller can override.
* The response's status, `content_length` and headers are those of the last
  hop. Its body arrives in full. A short body is `BadBody`. A stall longer
  than the idle timeout or past the deadline is `Timeout`. A connection
  closed with no response is `Other`. `MaxBytes` below the body's size is
  `ReadLimitExceeded`. `chunks` are non-empty and at most 64 KiB, and so is
  what `read_within!` returns, whose own wait replaces the idle timeout.
* `Http.start!` and its waits give what `Http.send_streaming!` gives.
* A caught signal interrupts a waiting request or body read, and is then
  there to acknowledge. This is checked on Unix only.

    python3 scripts/http_oracle.py --fixture ./http-oracle --scenarios 500 --seed random
    python3 scripts/http_oracle.py --fixture ./http-oracle --replay scenario.json

In helper mode (`scripts/test.py`, helper `http-oracle`), the variables
`BASIC_CLI_ORACLE_SESSIONS` and `BASIC_CLI_ORACLE_SEED` set the number of
scenarios and the first seed.
"""
from __future__ import annotations

import argparse
import json
import os
import random
import re
import shlex
import signal
import socket
import subprocess
import sys
import threading
import time
from dataclasses import dataclass, field

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from stream_oracle import Control, FixtureGone, abbreviate, accept_fixture  # noqa: E402

CONTROL_PORT = 8096
DEFAULT_SCENARIOS = 40
USER_AGENT = "roc-basic-cli/0.28.1"
REDIRECTS = (301, 302, 303, 307, 308)
IDLE_MS = 1000
OK_STALL_MS = 50
LONG_STALL_MS = 2500
DEADLINE_MS = 800
INTERRUPT_STALL_MS = 3000
CHUNK_MAX = 64 * 1024
HOP_BY_HOP = {"host", "content-length", "connection", "keep-alive", "proxy-connection", "te",
              "trailer", "transfer-encoding", "upgrade"}
SECRETS = {"authorization", "cookie", "proxy-authorization"}
#: Headers a request may carry. Each scenario sends a random subset.
REQUEST_HEADERS = [
    ("X-Public", "kept"),
    ("Authorization", "secret"),
    ("Cookie", "c=1"),
    ("Proxy-Authorization", "secret"),
    ("Content-Type", "application/x-oracle"),
    ("Content-Language", "en"),
    ("Digest", "sha-256=x"),
    ("Connection", "X-Hop"),
    ("X-Hop", "private"),
    ("Keep-Alive", "timeout=5"),
    ("User-Agent", "oracle-agent"),
]
TRACKED = {name.lower() for name, _ in REQUEST_HEADERS}


# ---- Servers ------------------------------------------------------------------

class Origin:
    """An HTTP/1.1 server on its own port. Responses come from the shared
    route table; every request is logged with the port it arrived on."""

    def __init__(self, routes: dict[str, dict], log: list[dict], lock: threading.Lock) -> None:
        self.routes, self.log, self.lock = routes, log, lock
        self.listener = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        self.listener.bind(("127.0.0.1", 0))
        self.listener.listen(16)
        self.port = self.listener.getsockname()[1]
        threading.Thread(target=self._accept_loop, daemon=True).start()

    def _accept_loop(self) -> None:
        while True:
            try:
                conn, _ = self.listener.accept()
            except OSError:
                return
            threading.Thread(target=self._serve, args=(conn,), daemon=True).start()

    def _serve(self, conn: socket.socket) -> None:
        conn.settimeout(30)
        reader = conn.makefile("rb")
        try:
            while True:
                request = read_request(reader)
                if request is None:
                    return
                request["port"] = self.port
                with self.lock:
                    self.log.append(request)
                    route = self.routes.get(request["path"])
                if route is None:
                    conn.sendall(b"HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n\r\n")
                    continue
                if not respond(conn, route):
                    return
        except OSError:
            return
        finally:
            try:
                conn.close()
            except OSError:
                pass


def read_request(reader) -> dict | None:
    line = reader.readline()
    if not line:
        return None
    method, target, _version = line.decode("latin-1").rstrip("\r\n").split(" ", 2)
    headers = []
    while True:
        raw = reader.readline()
        if raw in (b"\r\n", b"\n", b""):
            break
        name, _, value = raw.decode("latin-1").rstrip("\r\n").partition(":")
        headers.append((name.strip(), value.strip()))
    lowered = {name.lower(): value for name, value in headers}
    body = b""
    if "content-length" in lowered:
        body = reader.read(int(lowered["content-length"]))
    elif lowered.get("transfer-encoding", "").lower() == "chunked":
        while True:
            size = int(reader.readline().split(b";")[0], 16)
            if size == 0:
                reader.readline()
                break
            body += reader.read(size)
            reader.readline()
    return {"method": method, "path": target, "headers": headers, "body": body}


def respond(conn: socket.socket, route: dict) -> bool:
    """Send `route`'s response. Returns whether the connection stays open."""
    if route.get("drop"):
        return False
    stall = route.get("stall")
    if stall and stall["at"] < 0:
        time.sleep(stall["ms"] / 1000)
    body = bytes.fromhex(route["body"])
    framing = route["framing"]
    head = [f"HTTP/1.1 {route['status']} Oracle"]
    head += [f"{name}: {value}" for name, value in route["headers"]]
    if framing == "length":
        head.append(f"Content-Length: {len(body)}")
    elif framing == "short":
        head.append(f"Content-Length: {len(body) + 10}")
    elif framing == "chunked":
        head.append("Transfer-Encoding: chunked")
    else:
        head.append("Connection: close")
    conn.sendall(("\r\n".join(head) + "\r\n\r\n").encode("latin-1"))
    cut = stall["at"] if stall and stall["at"] >= 0 else len(body)
    for number, part in enumerate((body[:cut], body[cut:])):
        if number == 1 and stall and stall["at"] >= 0:
            time.sleep(stall["ms"] / 1000)
        if framing == "chunked":
            for start in range(0, len(part), 7000):
                piece = part[start:start + 7000]
                conn.sendall(f"{len(piece):x}\r\n".encode() + piece + b"\r\n")
        else:
            conn.sendall(part)
    if framing == "chunked":
        conn.sendall(b"0\r\n\r\n")
    return framing in ("length", "chunked")


# ---- Model --------------------------------------------------------------------

@dataclass
class Hop:
    port: int
    method: str
    path: str
    headers: list[tuple[str, str]]
    body: bytes


@dataclass
class Expected:
    hops: list[Hop]
    error: str | None = None          # a failure of send_streaming! or send!
    final: dict | None = None         # the route of the response returned
    error_prefix: bool = False


def with_defaults(headers: list[tuple[str, str]], body: bytes) -> list[tuple[str, str]]:
    names = {name.lower() for name, _ in headers}
    headers = list(headers)
    if "user-agent" not in names:
        headers.append(("User-Agent", USER_AGENT))
    if body and "content-type" not in names:
        headers.append(("Content-Type", "text/plain"))
    return headers


def sanitize(headers: list[tuple[str, str]], cross_origin: bool, drop_body: bool) -> list[tuple[str, str]]:
    listed = {name.strip().lower()
              for value in (v for n, v in headers if n.lower() == "connection")
              for name in value.split(",")}
    kept = []
    for name, value in headers:
        lower = name.lower()
        if lower in HOP_BY_HOP or lower in listed:
            continue
        if cross_origin and lower in SECRETS:
            continue
        if drop_body and (lower.startswith("content-") or lower in ("digest", "expect")):
            continue
        kept.append((name, value))
    return kept


def resolve(location: str, port: int, path: str) -> tuple[int, str] | None:
    """The generated `Location` forms, resolved against port and path."""
    match = re.fullmatch(r"(?:http:)?//127\.0\.0\.1:(\d+)(/.*)", location)
    if match:
        return int(match[1]), match[2]
    if location.startswith("/"):
        return port, location
    if re.fullmatch(r"[A-Za-z0-9._-]+", location):
        return port, path.rsplit("/", 1)[0] + "/" + location
    return None


def model(scenario: dict) -> Expected:
    request = scenario["request"]
    method = request["method"]
    body = bytes.fromhex(request["body"])
    headers = with_defaults([tuple(h) for h in request["headers"]], body)
    port, path = request["port"], request["path"]
    limit = request["max_redirects"]
    remaining = limit
    hops: list[Hop] = []
    while True:
        hops.append(Hop(port, method, path, sanitize(headers, False, False), body))
        route = scenario["routes"][path]
        if route.get("drop"):
            return Expected(hops, error="HttpErr(Other)")
        if limit == 0 or route["status"] not in REDIRECTS:
            return Expected(hops, final=route)
        locations = [value for name, value in route["headers"] if name.lower() == "location"]
        if not locations:
            return Expected(hops, final=route)
        if len(locations) > 1:
            return Expected(hops, error="HttpErr(AmbiguousRedirectLocation)")
        if remaining == 0:
            return Expected(hops, error=f"HttpErr(RedirectLimitExceeded({limit}))")
        target = resolve(locations[0], port, path)
        if target is None:
            return Expected(hops, error="HttpErr(InvalidRedirectUrl(", error_prefix=True)
        status = route["status"]
        rewrite = (status in (301, 302) and method == "POST") or (status == 303 and method != "HEAD")
        headers = sanitize(headers, target[0] != port, rewrite)
        if rewrite:
            method, body = "GET", b""
        port, path = target
        remaining -= 1


# ---- Checking -----------------------------------------------------------------

def parse(line: str) -> tuple[str, object]:
    if line.startswith("Ok([") and line.endswith("])"):
        inner = line[4:-2]
        return ("ok", bytes(int(part) for part in inner.split(", ")) if inner else b"")
    match = re.fullmatch(r"Err\((.*)\)", line)
    if match:
        inner = match[1]
        if inner.startswith("HttpErr(Other("):
            inner = "HttpErr(Other)"
        return ("err", inner)
    return ("unparsed", line)


def check_hops(expected: list[Hop], log: list[dict]) -> str | None:
    if len(log) != len(expected):
        seen = [f"{r['method']} :{r['port']}{r['path']}" for r in log]
        want = [f"{h.method} :{h.port}{h.path}" for h in expected]
        return f"the servers saw requests {seen}, expected {want}"
    for number, (hop, seen) in enumerate(zip(expected, log)):
        where = f"request {number} ({hop.method} :{hop.port}{hop.path})"
        if (seen["port"], seen["method"], seen["path"]) != (hop.port, hop.method, hop.path):
            return f"{where}: the server saw {seen['method']} :{seen['port']}{seen['path']}"
        if seen["body"] != hop.body:
            return f"{where}: body {abbreviate(seen['body'])}, expected {abbreviate(hop.body)}"
        for name in sorted(TRACKED | {"user-agent", "content-type"}):
            want = sorted(v for n, v in hop.headers if n.lower() == name)
            got = sorted(v for n, v in seen["headers"] if n.lower() == name)
            if want != got:
                return f"{where}: header {name} was {got}, expected {want}"
    return None


def check_result(scenario: dict, expected: Expected, lines: list[str], interrupted: bool) -> str | None:
    mode = scenario["request"]["mode"].removeprefix("start-")
    if interrupted:
        if not lines or lines[-1] != "[User1]":
            return f"acknowledging returned {lines[-1:]}, expected [User1]"
        lines = lines[:-1]
    if expected.error:
        actual = parse(lines[0]) if len(lines) == 1 else ("unparsed", lines)
        matches = actual[0] == "err" and (
            str(actual[1]).startswith(expected.error) if expected.error_prefix else actual[1] == expected.error)
        return None if matches else f"returned {lines}, expected Err({expected.error})"
    route = expected.final
    assert route is not None
    stall = route.get("stall")
    head_stall = stall is not None and stall["at"] < 0
    idle, deadline = scenario["request"]["idle"], scenario["request"]["deadline"]
    def too_slow(ms: int) -> str | None:
        if interrupted:
            return "Interrupted"
        if mode != "send" and (head_stall or mode != "within") and idle != "none" and ms > int(idle):
            return "HttpErr(Timeout)"
        if deadline and ms > deadline:
            return "HttpErr(Timeout)"
        return None
    if head_stall and too_slow(stall["ms"]):
        want = too_slow(stall["ms"])
        return None if lines == [f"Err({want})"] else f"returned {lines}, expected Err({want}) from the stall before the head"
    if mode == "send":
        # `Http.send!` reads the whole body before returning, so a body that
        # fails fails the call.
        body_stall = too_slow(stall["ms"]) if stall and not head_stall else None
        failure = body_stall or ("HttpErr(BadBody)" if route["framing"] == "short" else None)
        if failure:
            return None if lines == [f"Err({failure})"] else f"returned {lines[:2]}, expected Err({failure})"
    status_line = f"status {route['status']}"
    if not lines or lines[0] != status_line:
        return f"returned {lines[:2]}, expected {status_line}"
    rest = lines[1:]
    if mode != "send":
        framing = route["framing"]
        body_len = len(bytes.fromhex(route["body"]))
        want_length = (f"Known({body_len})" if framing == "length" else
                       f"Known({body_len + 10})" if framing == "short" else "Unknown")
        if not rest or rest[0] != f"length {want_length}":
            return f"content_length was {rest[:1]}, expected {want_length}"
        rest = rest[1:]
    if not rest or not rest[0].startswith("headers "):
        return f"expected the response headers, got {rest[:1]}"
    header_bytes = parse("Ok(" + rest[0][len("headers "):] + ")")[1]
    header_text = header_bytes.decode("latin-1") if isinstance(header_bytes, bytes) else ""
    marker = dict(route["headers"]).get("X-Oracle")
    if f"x-oracle: {marker}" not in header_text.lower():
        return f"the response headers lacked X-Oracle: {marker}: {header_text!r}"
    return check_body(route, mode, rest[1:], too_slow(stall["ms"]) if stall and not head_stall else None)


def check_body(route: dict, mode: str, lines: list[str], stalled: str | None) -> str | None:
    body = bytes.fromhex(route["body"])
    failure = stalled or ("HttpErr(BadBody)" if route["framing"] == "short" else None)
    if mode in ("send", "to_end") or mode.startswith("max-"):
        if len(lines) != 1:
            return f"expected one body result, got {lines}"
        actual = parse(lines[0])
        if mode.startswith("max-") and len(body) > int(mode[4:]) and not failure:
            want = ("err", f"ReadLimitExceeded({int(mode[4:])})")
        else:
            want = ("err", failure) if failure else ("ok", body)
        if actual != want:
            shown = abbreviate(actual[1]) if isinstance(actual[1], bytes) else actual[1]
            return f"the body read returned {actual[0]} {shown}, expected {want[0]} {abbreviate(want[1]) if isinstance(want[1], bytes) else want[1]}"
        return None
    # chunks and within
    if not lines or lines[-1] != "end":
        return f"malformed chunks reply {lines[-3:]}"
    items = [parse(line) for line in lines[:-1]]
    received = b""
    for number, item in enumerate(items):
        if item[0] == "err":
            if number != len(items) - 1:
                return f"chunk {number} was {item[1]}, but more chunks followed"
            if item[1] != failure:
                return f"the chunks ended with {item[1]}, expected {failure or 'the end of the body'}"
            return None if body.startswith(received) else "the chunks before the error were not a prefix of the body"
        data = item[1]
        if not isinstance(data, bytes) or not data or len(data) > CHUNK_MAX:
            return f"chunk {number} had {len(data) if isinstance(data, bytes) else data} bytes, expected 1 to {CHUNK_MAX}"
        received += data
    if failure:
        return f"the chunks ended without the expected {failure}"
    if received != body:
        return f"the chunks held {abbreviate(received)}, expected {abbreviate(body)}"
    return None


# ---- Scenarios ----------------------------------------------------------------

def generate(rng: random.Random, number: int, ports: tuple[int, int], interrupts: bool) -> dict:
    home, other = ports
    prefix = f"/s{number}"
    chain = rng.choice([0, 0, 1, 1, 2, 3, 4])
    routes: dict[str, dict] = {}
    port = home
    for hop in range(chain):
        path, target = f"{prefix}/h{hop}", f"{prefix}/h{hop + 1}"
        form = rng.choice(["path", "relative", "same", "other", "scheme_relative", "path", "other"])
        to_port = other if form in ("other", "scheme_relative") else port
        location = {
            "path": target,
            "relative": f"h{hop + 1}",
            "same": f"http://127.0.0.1:{port}{target}",
            "other": f"http://127.0.0.1:{other}{target}",
            "scheme_relative": f"//127.0.0.1:{other}{target}",
        }[form]
        headers = [("X-Oracle", f"s{number}-h{hop}"), ("Location", location)]
        oddity = rng.random()
        if oddity < 0.05:
            headers = headers[:1]
        elif oddity < 0.10:
            headers.append(("Location", location))
        elif oddity < 0.13:
            headers[1] = ("Location", "http://[::1")
        routes[path] = {"status": rng.choice(REDIRECTS), "headers": headers,
                        "body": b"moved".hex(), "framing": "length"}
        # A route can be reached on either port; the model tracks which.
        port = to_port
    final_path = f"{prefix}/h{chain}"
    size = rng.choice([0, 10, 1000, 70_000, 200_000])
    body = bytes(rng.randrange(256) for _ in range(min(size, 2000))) * max(1, size // 2000) if size else b""
    body = body[:size]
    mode = rng.choice(["send", "to_end", "to_end", "chunks", "chunks", "within", "within", "max"])
    if mode == "max":
        mode = f"max-{rng.choice([0, 1, max(0, size - 1), size, size + 1])}"
    final = {"status": rng.choice([200, 200, 201, 404, 500]),
             "headers": [("X-Oracle", f"s{number}-h{chain}")],
             "body": body.hex(),
             "framing": rng.choice(["length", "length", "chunked", "close", "short"])}
    idle = rng.choice([str(IDLE_MS), str(IDLE_MS), "none"])
    deadline = 0
    interrupt = False
    roll = rng.random()
    if roll < 0.05:
        final = {"drop": True, "status": 0, "headers": [], "body": "", "framing": "length"}
    elif roll < 0.12 and interrupts:
        interrupt, idle = True, "none"
        # A stall in an empty body need not make the client wait.
        final["stall"] = {"at": rng.choice([-1, size // 2]) if size else -1, "ms": INTERRUPT_STALL_MS}
    elif roll < 0.30:
        at = rng.choice([-1, size // 2]) if size else -1
        final["stall"] = {"at": at, "ms": rng.choice([OK_STALL_MS, LONG_STALL_MS])}
        if rng.random() < 0.3:
            deadline = DEADLINE_MS
    if mode.startswith("max-") and (final.get("stall") or final["framing"] == "short"):
        mode = "to_end"
    if mode == "send" and not interrupt and final.get("stall") and final["stall"]["ms"] >= LONG_STALL_MS and not deadline:
        final["stall"]["ms"] = OK_STALL_MS
    if mode != "send" and rng.random() < 0.4:
        mode = f"start-{mode}"
    routes[final_path] = final
    method = rng.choice(["GET", "POST", "POST", "PUT"])
    body_out = bytes(rng.randrange(256) for _ in range(rng.choice([0, 5, 300]))) if method != "GET" else b""
    headers = [h for h in REQUEST_HEADERS if rng.random() < 0.4]
    scenario = {
        "routes": routes,
        "interrupt": interrupt,
        "request": {"method": method, "port": home, "path": f"{prefix}/h0", "body": body_out.hex(),
                    "headers": headers, "max_redirects": rng.choice([0, 1, 2, 3, 5]),
                    "idle": idle, "deadline": deadline, "mode": mode},
    }
    if interrupt and model(scenario).final is not final:
        # The stalled response is not the one returned, so nothing would be
        # waiting when the signal arrives, and it would hit a later command.
        scenario["interrupt"] = False
        del final["stall"]
    return scenario


def csv(data: bytes) -> str:
    return ",".join(str(byte) for byte in data) if data else "-"


@dataclass
class Servers:
    routes: dict = field(default_factory=dict)
    log: list = field(default_factory=list)
    lock: threading.Lock = field(default_factory=threading.Lock)

    def __post_init__(self) -> None:
        self.origins = (Origin(self.routes, self.log, self.lock), Origin(self.routes, self.log, self.lock))
        self.ports = (self.origins[0].port, self.origins[1].port)


def run_scenario(control: Control, servers: Servers, scenario: dict) -> str | None:
    request = scenario["request"]
    with servers.lock:
        servers.routes.clear()
        servers.routes.update({path: dict(route, headers=[tuple(h) for h in route["headers"]])
                               for path, route in scenario["routes"].items()})
        servers.log.clear()
    header_text = "\n".join(f"{name}: {value}" for name, value in request["headers"]).encode()
    url = f"http://127.0.0.1:{request['port']}{request['path']}"
    command = (f"request {request['method']} {url} {request['max_redirects']} {request['idle']} "
               f"{request['deadline']} {request['mode']} {csv(bytes.fromhex(request['body']))} {csv(header_text)}")
    timer = None
    if scenario["interrupt"]:
        command = "interruptible " + command
        timer = threading.Timer(0.3, lambda: os.kill(control.pid, signal.SIGUSR1))
        timer.start()
    lines, _elapsed = control.call(command)
    if timer is not None:
        timer.join()
    expected = model(scenario)
    problem = check_result(scenario, expected, lines, scenario["interrupt"])
    if problem:
        return problem
    # A request the client gave up on may still be arriving; wait for the log
    # only as long as a stalled response could hold it.
    with servers.lock:
        log = list(servers.log)
    if expected.error or scenario["interrupt"]:
        return None if len(log) >= len(expected.hops) - 1 else check_hops(expected.hops, log)
    return check_hops(expected.hops, log)


def report(seed: int, scenario: dict, problem: str, lines_run: int) -> str:
    return "\n".join([
        f"http oracle: FAILED in scenario {lines_run} (seed {seed})",
        f"problem: {problem}",
        "scenario (replay with scripts/http_oracle.py --replay):",
        json.dumps(scenario),
    ])


def campaign(control: Control, count: int, seed: int, replay: dict | None) -> tuple[bool, str]:
    servers = Servers()
    interrupts = control.pid != 0
    if replay is not None:
        problem = run_scenario(control, servers, replay)
        return (problem is None, report(seed, replay, problem, 1) if problem else "http oracle: replay passed")
    for number in range(count):
        rng = random.Random(seed + number)
        scenario = generate(rng, number, servers.ports, interrupts)
        try:
            problem = run_scenario(control, servers, scenario)
        except FixtureGone as gone:
            return False, report(seed + number, scenario, str(gone), number + 1)
        if problem:
            return False, report(seed + number, scenario, problem, number + 1)
    signals = "with" if interrupts else "without"
    return True, f"http oracle: {count} scenarios passed (seeds {seed}..{seed + count - 1}, {signals} signals)"


def conclude(control: Control | None, passed: bool, text: str) -> None:
    print(text, file=sys.stderr, flush=True)
    if not passed:
        root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
        os.makedirs(os.path.join(root, "target"), exist_ok=True)
        with open(os.path.join(root, "target", "http-oracle-failure.txt"), "w", encoding="utf-8") as file:
            file.write(text + "\n")
    if control is None:
        return
    try:
        control.say(text)
        control.finish(passed)
    except FixtureGone:
        pass


def settings(args: argparse.Namespace) -> tuple[int, int]:
    count = args.scenarios or int(os.environ.get("BASIC_CLI_ORACLE_SESSIONS", DEFAULT_SCENARIOS))
    seed_text = str(args.seed) if args.seed is not None else os.environ.get("BASIC_CLI_ORACLE_SEED", "1")
    return count, random.randrange(1, 2**31) if seed_text == "random" else int(seed_text)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--port", type=int, default=CONTROL_PORT, help="control port in helper mode")
    parser.add_argument("--fixture", help="a built tests/http-oracle.roc to start (standalone mode)")
    parser.add_argument("--wrap", help="a command to run the fixture under, such as valgrind")
    parser.add_argument("--scenarios", type=int)
    parser.add_argument("--seed", help="first seed, or `random`")
    parser.add_argument("--replay", help="a scenario printed by a failure, as JSON")
    args = parser.parse_args()
    count, seed = settings(args)
    replay = None
    if args.replay:
        with open(args.replay, encoding="utf-8") as file:
            replay = json.load(file)
    listener = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    if not args.fixture:
        listener.bind(("127.0.0.1", args.port))
        listener.listen(8)
        while True:
            control = accept_fixture(listener)
            passed, text = campaign(control, count, seed, None)
            conclude(control, passed, text)
    listener.bind(("127.0.0.1", 0))
    listener.listen(8)
    process = subprocess.Popen(shlex.split(args.wrap or "") + [args.fixture, str(listener.getsockname()[1])])
    listener.settimeout(60)
    control = accept_fixture(listener)
    passed, text = campaign(control, count, seed, replay)
    conclude(control, passed, text)
    code = process.wait(timeout=120)
    if passed and code != 0:
        print(f"http oracle: the fixture exited with {code}", file=sys.stderr)
        passed = False
    return 0 if passed else 1


if __name__ == "__main__":
    sys.exit(main())
