#!/usr/bin/env python3
"""KRW socket-carrier teardown must restore the receive queue directly.

The old final-send teardown left a fake mbuf with sb_mbcnt == 0 in the receive
queue. Closing the socket then hit sb_empty_assert and panicked in sbflush.
This is a source contract because exercising the real queue needs a live
kernel socket carrier.
"""
import pathlib
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[2]
SRC = (ROOT / "Cyanide/terminus/sources/krw/krw_socket.m").read_text()


def method(text, name):
    start = text.index("- (BOOL)" + name + " {")
    return text[start:text.index("\n}\n", start) + len("\n}\n")]


class SocketCarrierTeardownTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.install = method(SRC, "installStableSocketCarrierWithError:(NSError **)error")
        cls.close = method(SRC, "closeStableSocketCarrierWithError:(NSError **)error")

    def test_setup_failure_restores_all_six_words_without_a_final_send(self):
        start = self.install.index("// Direct queue restore:")
        end = self.install.index("// Log teardown state before closing fds.", start)
        block = self.install[start:end]

        self.assertIn("if (setupWrites && page != MAP_FAILED", block)
        self.assertIn("for (unsigned index = 0; index < 6; ++index)", block)
        self.assertIn("savedQueue[index] == 0", block)
        self.assertIn("zero64AtAddress:", block)
        self.assertIn("write64ExactAtAddress:", block)
        self.assertIn("queueRestored = repaired;", block)
        self.assertIn("else if (setupWrites == 0)", block)
        self.assertNotIn("if (!(setupWrites & (1U << index))) continue;", block)
        self.assertNotIn("finalQueue", block)
        self.assertNotIn("send(", block)
        self.assertNotIn("recv(", block)

        self.assertNotIn("This final short send is the ANE-free teardown", self.install)
        self.assertNotIn("finalQueue", self.install)

    def test_close_restores_the_queue_directly_and_keeps_the_limits_check(self):
        self.assertNotIn("This final send restores the six saved queue words", self.close)
        self.assertNotIn("finalQueue", self.close)
        self.assertNotIn("send(_socket.fds[0]", self.close)
        self.assertNotIn("recv(_socket.fds[1]", self.close)
        self.assertIn("for (unsigned index = 0; index < 6; ++index)", self.close)
        self.assertIn("_socket.savedQueue[index] == 0", self.close)
        self.assertIn("zero64AtAddress:", self.close)
        self.assertIn("write64ExactAtAddress:", self.close)
        self.assertIn("_socket.queueRestored = YES;", self.close)
        self.assertIn("SO_RCVBUF", self.close)
        self.assertIn("SO_RCVLOWAT", self.close)
        self.assertIn("stable socket queue restore failed", self.close)

    def test_the_fake_mbuf_final_send_is_not_left_anywhere(self):
        self.assertNotIn("finalQueue", SRC)
        self.assertNotIn("This final short send is the ANE-free teardown", SRC)
        self.assertNotIn("This final send restores the six saved queue words", SRC)


if __name__ == "__main__":
    unittest.main()
