"""Tests of the model in scripts/http_oracle.py.

The cases restate the rules of platform/Http.roc and the expectations of
tests/http-redirects.roc, so the model cannot drift from them unnoticed.
"""
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

import http_oracle as oracle  # noqa: E402

A, B = 1000, 2000


def scenario(routes: dict, method: str = "POST", headers=(), body: bytes = b"payload", max_redirects: int = 1,
             mode: str = "to_end") -> dict:
    return {
        "routes": routes,
        "interrupt": False,
        "request": {"method": method, "port": A, "path": "/s/h0", "body": body.hex(), "headers": list(headers),
                    "max_redirects": max_redirects, "idle": "none", "deadline": 0, "mode": mode},
    }


def redirect(status: int, *locations: str) -> dict:
    return {"status": status, "headers": [("X-Oracle", "r")] + [("Location", l) for l in locations],
            "body": b"moved".hex(), "framing": "length"}


FINAL = {"status": 200, "headers": [("X-Oracle", "f")], "body": b"ok".hex(), "framing": "length"}


class Redirects(unittest.TestCase):
    def test_post_becomes_get_on_301_302_and_303_only(self):
        for status, rewritten in [(301, True), (302, True), (303, True), (307, False), (308, False)]:
            expected = oracle.model(scenario({"/s/h0": redirect(status, "/s/h1"), "/s/h1": FINAL},
                                             headers=[("Content-Type", "application/custom")]))
            second = expected.hops[1]
            self.assertEqual(second.method, "GET" if rewritten else "POST", status)
            self.assertEqual(second.body, b"" if rewritten else b"payload", status)
            self.assertEqual(any(n.lower() == "content-type" for n, _ in second.headers), not rewritten, status)

    def test_303_keeps_put_as_get_but_301_keeps_put(self):
        self.assertEqual(oracle.model(scenario({"/s/h0": redirect(303, "h1"), "/s/h1": FINAL}, method="PUT")).hops[1].method, "GET")
        self.assertEqual(oracle.model(scenario({"/s/h0": redirect(301, "h1"), "/s/h1": FINAL}, method="PUT")).hops[1].method, "PUT")

    def test_secrets_do_not_cross_origins_and_stay_dropped(self):
        headers = [("Authorization", "s"), ("Cookie", "c"), ("X-Public", "kept")]
        routes = {"/s/h0": redirect(307, f"http://127.0.0.1:{B}/s/h1"),
                  "/s/h1": redirect(307, f"//127.0.0.1:{A}/s/h2"), "/s/h2": FINAL}
        hops = oracle.model(scenario(routes, headers=headers, max_redirects=2)).hops
        self.assertEqual([h.port for h in hops], [A, B, A])
        names = [sorted(n for n, _ in h.headers if n != "User-Agent" and n != "Content-Type") for h in hops]
        self.assertEqual(names, [["Authorization", "Cookie", "X-Public"], ["X-Public"], ["X-Public"]])

    def test_hop_by_hop_headers_never_reach_a_server(self):
        headers = [("Connection", "X-Hop"), ("X-Hop", "private"), ("Keep-Alive", "5"), ("X-Public", "kept")]
        first = oracle.model(scenario({"/s/h0": FINAL}, headers=headers)).hops[0]
        self.assertEqual(sorted(n for n, _ in first.headers), ["Content-Type", "User-Agent", "X-Public"])

    def test_defaults_can_be_overridden(self):
        first = oracle.model(scenario({"/s/h0": FINAL}, headers=[("user-agent", "mine")])).hops[0]
        self.assertEqual(first.headers, [("user-agent", "mine"), ("Content-Type", "text/plain")])
        bodyless = oracle.model(scenario({"/s/h0": FINAL}, method="GET", body=b"")).hops[0]
        self.assertEqual(bodyless.headers, [("User-Agent", oracle.USER_AGENT)])

    def test_redirect_edge_cases(self):
        routes = {"/s/h0": redirect(302, "/s/h1"), "/s/h1": FINAL}
        self.assertIs(oracle.model(scenario(routes, max_redirects=0)).final, routes["/s/h0"])
        missing = {"/s/h0": redirect(302), "/s/h1": FINAL}
        self.assertIs(oracle.model(scenario(missing)).final, missing["/s/h0"])
        two = {"/s/h0": redirect(302, "/a", "/b")}
        self.assertEqual(oracle.model(scenario(two)).error, "HttpErr(AmbiguousRedirectLocation)")
        loop = {"/s/h0": redirect(302, "/s/h1"), "/s/h1": redirect(302, "/s/h2"), "/s/h2": FINAL}
        limited = oracle.model(scenario(loop, max_redirects=1))
        self.assertEqual((limited.error, len(limited.hops)), ("HttpErr(RedirectLimitExceeded(1))", 2))
        invalid = oracle.model(scenario({"/s/h0": redirect(302, "http://[::1")}))
        self.assertTrue(invalid.error_prefix and invalid.error.startswith("HttpErr(InvalidRedirectUrl("))


class Bodies(unittest.TestCase):
    def route(self, framing: str, body: bytes = b"abc") -> dict:
        return {"status": 200, "headers": [("X-Oracle", "f")], "body": body.hex(), "framing": framing}

    def test_read_to_end(self):
        self.assertIsNone(oracle.check_body(self.route("length"), "to_end", ["Ok([97, 98, 99])"], None))
        self.assertIsNone(oracle.check_body(self.route("short"), "to_end", ["Err(HttpErr(BadBody))"], None))
        self.assertIsNotNone(oracle.check_body(self.route("length"), "to_end", ["Ok([97, 98])"], None))
        self.assertIsNone(oracle.check_body(self.route("chunked"), "to_end", ["Err(HttpErr(Timeout))"], "HttpErr(Timeout)"))

    def test_max_bytes(self):
        self.assertIsNone(oracle.check_body(self.route("length"), "max-2", ["Err(ReadLimitExceeded(2))"], None))
        self.assertIsNone(oracle.check_body(self.route("length"), "max-3", ["Ok([97, 98, 99])"], None))

    def test_chunks(self):
        route = self.route("chunked")
        self.assertIsNone(oracle.check_body(route, "chunks", ["Ok([97])", "Ok([98, 99])", "end"], None))
        self.assertIsNotNone(oracle.check_body(route, "chunks", ["Ok([97])", "Ok([])", "Ok([98, 99])", "end"], None))
        self.assertIsNone(oracle.check_body(route, "chunks", ["Ok([97])", "Err(HttpErr(Timeout))", "end"], "HttpErr(Timeout)"))
        self.assertIsNotNone(oracle.check_body(route, "chunks", ["Ok([97])", "end"], None))

    def test_a_bounded_read_has_no_idle_timeout(self):
        route = dict(self.route("length"), stall={"at": 1, "ms": oracle.LONG_STALL_MS})
        head = ["status 200", "length Known(3)", f"headers {list(b'X-Oracle: f')}"]
        for mode, last in [("chunks", "Err(HttpErr(Timeout))"), ("within", "Ok([98, 99])"),
                           ("start-within", "Ok([98, 99])")]:
            case = scenario({"/s/h0": route}, mode=mode)
            case["request"]["idle"] = str(oracle.IDLE_MS)
            lines = head + ["Ok([97])", last, "end"]
            self.assertIsNone(oracle.check_result(case, oracle.model(case), lines, False), mode)

    def test_parse(self):
        self.assertEqual(oracle.parse('Err(HttpErr(Other([99, 108])))'), ("err", "HttpErr(Other)"))
        self.assertEqual(oracle.parse("Ok([])"), ("ok", b""))


if __name__ == "__main__":
    unittest.main()
