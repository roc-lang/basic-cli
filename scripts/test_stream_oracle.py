"""Tests of the model in scripts/stream_oracle.py.

The cases mirror the expectations in tests/tcp-server.roc, so the model and
the hand-written fixture state the same rules. A model that drifts from the
platform's documented behaviour fails here rather than as a false alarm in a
campaign.
"""
import ssl
import sys
import threading
import unittest
from pathlib import Path
from unittest.mock import Mock, patch

sys.path.insert(0, str(Path(__file__).resolve().parent))

import stream_oracle as oracle  # noqa: E402
from stream_oracle import BLOCK, LONG_MS, TIMED_OUT, Exact, Model, UpTo  # noqa: E402


def model(*sends: bytes, eof: bool = False) -> Model:
    m = Model()
    for data in sends:
        m.send(data)
    if eof:
        m.close()
    return m


def read(m: Model, outcome, actual, ms: int = LONG_MS):
    return oracle.check_read(m, outcome, ms, actual)


class ParseResult(unittest.TestCase):
    def test_forms(self):
        self.assertEqual(oracle.parse_result("Ok({})"), ("ok", None))
        self.assertEqual(oracle.parse_result("Ok([])"), ("ok", b""))
        self.assertEqual(oracle.parse_result("Ok([0, 255, 10])"), ("ok", b"\x00\xff\n"))
        self.assertEqual(oracle.parse_result("Err(TcpErr(TimedOut))"), TIMED_OUT)
        self.assertEqual(oracle.parse_result("Err(ReadLimitExceeded(8))"), ("err", "ReadLimitExceeded(8)"))
        self.assertEqual(
            oracle.parse_result("Err(BadUtf8({ index: 3, problem: InvalidStartByte }))"),
            ("err", "BadUtf8@3"),
        )
        self.assertEqual(oracle.parse_result("garbage")[0], "unparsed")
        # The transports share one model.
        self.assertEqual(oracle.parse_result("Err(UnixSocketErr(TimedOut))"), TIMED_OUT)
        self.assertEqual(
            oracle.parse_result('Err(TlsErr({ detail: "x", host: "localhost", reason: UnknownIssuer }))'),
            ("err", "TlsErr@UnknownIssuer"),
        )


class Reads(unittest.TestCase):
    def test_line_strips_one_crlf(self):
        m = model(b"hello\r\n")
        self.assertEqual(oracle.read_line(m, oracle.DEFAULT_LIMIT), Exact(("ok", b"hello"), 7))

    def test_limit_rules_from_tcp_server_fixture(self):
        m = model(b"this line is too long\nshort\n1234567\n12345678\nfield|next|")
        expected = [
            (lambda: oracle.read_line(m, 8), ("err", "ReadLimitExceeded(8)")),
            (lambda: oracle.read_line(m, 8), ("ok", b"short")),
            (lambda: oracle.read_line(m, 8), ("ok", b"1234567")),
            (lambda: oracle.read_line(m, 8), ("err", "ReadLimitExceeded(8)")),
            (lambda: oracle.read_until(m, ord("|"), 8), ("ok", b"field|")),
            (lambda: oracle.read_until(m, ord("|"), 3), ("err", "ReadLimitExceeded(3)")),
        ]
        for outcome, result in expected:
            self.assertIsNone(read(m, outcome(), result))
        self.assertEqual(bytes(m.pending), b"")

    def test_over_long_record_is_discarded_through_a_later_delimiter(self):
        m = model(b"abcdefgh")
        self.assertIsNone(read(m, oracle.read_line(m, 4), ("err", "ReadLimitExceeded(4)")))
        self.assertEqual(m.discarding, ord("\n"))
        m.send(b"ij\nnext\n")
        self.assertIsNone(m.discarding)
        # The terminator counts towards the limit.
        self.assertIsNone(read(m, oracle.read_line(m, 5), ("ok", b"next")))

    def test_end_of_input_clears_a_discard_and_ends_reads(self):
        m = model(b"abcdefgh")
        read(m, oracle.read_line(m, 4), ("err", "ReadLimitExceeded(4)"))
        m.close()
        self.assertEqual(oracle.read_line(m, 4), Exact(("err", "EndOfInput")))

    def test_a_final_unterminated_record_is_returned(self):
        m = model(b"last", eof=True)
        self.assertEqual(oracle.read_line(m, 64), Exact(("ok", b"last"), 4))

    def test_short_exact_read_at_the_end_consumes_nothing(self):
        m = model(b"ab", eof=True)
        self.assertIsNone(read(m, oracle.read_exactly(m, 3), ("err", "UnexpectedEndOfInput")))
        self.assertEqual(bytes(m.pending), b"ab")

    def test_zero_counts_are_data_not_the_end(self):
        m = model(eof=True)
        self.assertEqual(oracle.read_up_to(m, 0), Exact(("ok", b"")))
        self.assertEqual(oracle.read_exactly(m, 0), Exact(("ok", b"")))
        self.assertEqual(oracle.read_up_to(m, 1), Exact(("err", "EndOfInput")))

    def test_bad_utf8_is_reported_at_its_index_and_consumes_the_line(self):
        m = model(b"ok\xc3\nnext\n")
        self.assertEqual(oracle.read_line(m, 64), Exact(("err", "BadUtf8@2"), 4))

    def test_reads_that_need_more_block(self):
        m = model(b"partial")
        self.assertIs(oracle.read_line(m, 64), BLOCK)
        self.assertIs(oracle.read_exactly(m, 8), BLOCK)
        self.assertIs(oracle.read_up_to(model(), 1), BLOCK)


class Checking(unittest.TestCase):
    def test_read_up_to_accepts_any_nonempty_prefix(self):
        m = model(b"abcdef")
        self.assertEqual(oracle.read_up_to(m, 4), UpTo(4))
        self.assertIsNone(read(m, UpTo(4), ("ok", b"ab")))
        self.assertEqual(bytes(m.pending), b"cdef")
        self.assertIn("not a prefix", read(model(b"abc"), UpTo(3), ("ok", b"b")))
        self.assertIn("not a prefix", read(model(b"abc"), UpTo(2), ("ok", b"abc")))

    def test_zero_timeout_always_times_out(self):
        m = model(b"line\n")
        self.assertIsNone(read(m, oracle.read_line(m, 64), TIMED_OUT, ms=0))
        self.assertIn("zero timeout", read(m, oracle.read_line(m, 64), ("ok", b"line"), ms=0))
        self.assertEqual(bytes(m.pending), b"line\n")

    def test_a_long_timeout_must_not_expire_when_the_read_can_complete(self):
        m = model(b"line\n")
        self.assertIn("timed out", read(m, oracle.read_line(m, 64), TIMED_OUT))
        self.assertIsNone(read(m, oracle.read_line(m, 64), TIMED_OUT, ms=20))

    def test_data_where_the_model_blocks_is_made_up(self):
        m = model(b"partial")
        self.assertIn("not sent enough", read(m, oracle.read_line(m, 64), ("ok", b"partial"), ms=20))

    def test_after_a_reset_only_sent_bytes_may_appear(self):
        m = model(b"abc")
        m.reset = True
        self.assertIsNone(read(m, oracle.read_line(m, 64), ("err", "TcpErr(ConnectionReset)")))
        self.assertIsNone(read(m, oracle.read_line(m, 64), ("ok", b"ab")))
        self.assertIn("never sent", read(m, oracle.read_line(m, 64), ("ok", b"zz")))

    def test_chunks_end_only_at_the_end_of_input(self):
        step = lambda m: oracle.read_up_to(m, oracle.CHUNK_MAX)
        ended = model(b"abc", eof=True)
        self.assertIsNone(oracle.check_stream(ended, [("ok", b"ab"), ("ok", b"c")], LONG_MS, step, oracle.chunk_continues))
        open_ = model(b"abc")
        self.assertIn("end of input", oracle.check_stream(open_, [("ok", b"abc")], 20, step, oracle.chunk_continues))
        timed = model(b"abc")
        self.assertIsNone(oracle.check_stream(timed, [("ok", b"abc"), TIMED_OUT], 20, step, oracle.chunk_continues))

    def test_lines_carry_on_after_per_item_errors(self):
        m = model(b"a\n\xff\nmuch too long\nb\n", eof=True)
        items = [("ok", b"a"), ("err", "BadUtf8@0"), ("err", "ReadLimitExceeded(8)"), ("ok", b"b")]
        self.assertIsNone(oracle.check_stream(m, items, LONG_MS, lambda s: oracle.read_line(s, 8), oracle.line_continues))


class TlsPeerClose(unittest.TestCase):
    def test_write_failure_keeps_reading_until_close(self):
        peer = oracle.TlsPeer()
        self.addCleanup(peer.close)
        peer.handshaken.set()
        peer.sock = Mock()
        peer.sock.recv.side_effect = [BlockingIOError, b""]
        peer.sock.send.side_effect = BrokenPipeError
        session = Mock()
        session.read.side_effect = [ssl.SSLWantReadError, b"last bytes", b""]

        def wrap_bio(incoming, outgoing, *, server_side):
            outgoing.write(b"pending TLS record")
            return session

        with patch.object(peer.context, "wrap_bio", side_effect=wrap_bio), \
                patch("select.select", side_effect=lambda reads, writes, errors, timeout: (reads, writes, errors)):
            peer._pump()

        self.assertTrue(peer.saw_close.is_set())
        self.assertEqual(peer.received, b"last bytes")
        self.assertEqual(peer.sock.recv.call_count, 2)


class FakePeer:
    """The parts of `Peer` that `Session.settle` uses."""

    def __init__(self) -> None:
        self.received = bytearray()
        self.lock = threading.Lock()

    def wait_quiet(self) -> None:
        pass


class Writes(unittest.TestCase):
    def session(self) -> oracle.Session:
        return oracle.Session(control=None, peer=FakePeer())  # type: ignore[arg-type]

    def test_a_failed_write_may_arrive_as_a_prefix(self):
        s = self.session()
        s.failed_write = (7, 100)
        s.peer.received += bytes([7]) * 40
        self.assertIsNone(s.settle())
        # Still open: more may follow until a later write or the end.
        self.assertEqual((len(s.expected), s.failed_write), (0, (7, 100)))
        self.assertIsNone(s.settle(complete=True))
        self.assertEqual((len(s.expected), s.failed_write), (40, None))

    def test_more_of_a_failed_write_may_arrive_before_the_next_write(self):
        # A TLS session flushes what it had buffered at the next call.
        s = self.session()
        s.failed_write = (7, 100)
        s.peer.received += bytes([7]) * 40
        self.assertIsNone(s.settle())
        s.peer.received += bytes([7]) * 10 + b"next"
        self.assertIsNone(s.settle(then=b"next"))
        self.assertEqual(bytes(s.expected), bytes([7]) * 50 + b"next")
        self.assertIsNone(s.failed_write)

    def test_nothing_of_a_failed_write_may_follow_a_later_write(self):
        s = self.session()
        s.failed_write = (7, 100)
        s.peer.received += bytes([7]) * 40 + b"next" + bytes([7])
        self.assertIsNotNone(s.settle(then=b"next"))

    def test_a_settled_failed_write_cannot_grow(self):
        s = self.session()
        s.failed_write = (7, 100)
        s.peer.received += bytes([7]) * 40
        self.assertIsNone(s.settle(complete=True))
        s.peer.received += bytes([7])
        self.assertIn("no write sent", s.settle(complete=True))

    def test_a_zero_timeout_write_sends_nothing(self):
        s = self.session()
        s.failed_write = (7, 0)
        s.peer.received += b"\x07"
        self.assertIn("not a prefix", s.settle())

    def test_a_successful_write_arrives_in_full_and_in_order(self):
        s = self.session()
        s.expected += b"abc"
        s.peer.received += b"abd"
        self.assertIn("first difference at byte 2", s.settle())


if __name__ == "__main__":
    unittest.main()
