#!/usr/bin/env python3
"""Run App against a controlling terminal that can really hang up."""

import errno
import fcntl
import os
import pty
import re
import selectors
import select
import signal
import struct
import subprocess
import sys
import termios
import time
import unittest


FIXTURE = sys.argv.pop(1)
QUERY = b"\x1b[c"
DA1 = b"\x1b[?1;2c"
CLIPBOARD_QUERY = b"\x1b[?5522$p"
CLIPBOARD_SUPPORTED = b"\x1b[?5522;2$y"
CLIPBOARD_ENABLE = b"\x1b[?5522h"
CLIPBOARD_DISABLE = b"\x1b[?5522l"
READY = b"fixture:ready\n"
IN_HANDLER = b"fixture:in-handler\n"


class Session:
    def __init__(self, wake=False, paste=False, batch=False):
        self.batch = batch
        self.wake = wake
        self.paste = paste
        self.master, self.slave = pty.openpty()
        self.selector = selectors.DefaultSelector()
        self.output = {"terminal": bytearray(), "stderr": bytearray()}
        self.closed = set()
        self.deadline = time.monotonic() + 5
        self.child = None

    def start(self):
        fcntl.ioctl(self.slave, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 80, 0, 0))
        slave_path = os.ttyname(self.slave)

        def acquire_terminal():
            os.setsid()
            fd = os.open(slave_path, os.O_RDWR | os.O_NOCTTY)
            try:
                fcntl.ioctl(fd, termios.TIOCSCTTY, 0)
            finally:
                os.close(fd)
            # Observe App's reaction to the hung-up descriptor.
            signal.signal(signal.SIGHUP, signal.SIG_IGN)

        self.child = subprocess.Popen(
            [FIXTURE], stdin=subprocess.PIPE, stdout=subprocess.DEVNULL,
            stderr=subprocess.PIPE, preexec_fn=acquire_terminal,
            env={**os.environ, "TERM": "xterm", **({"VAXIS_TEST_WAKE": "1"} if self.wake else {}), **({"VAXIS_TEST_BATCH": "1"} if self.batch else {}), **({"VAXIS_TEST_PASTE": "1"} if self.paste else {})},
        )
        self.selector.register(self.master, selectors.EVENT_READ, "terminal")
        self.selector.register(self.child.stderr, selectors.EVENT_READ, "stderr")

    def wait_for(self, channel, marker):
        while marker not in self.output[channel]:
            if channel in self.closed or not self.pump():
                raise AssertionError(f"waiting for {marker!r}: {self.output!r}")

    def pump(self):
        events = self.selector.select(max(0, self.deadline - time.monotonic()))
        for key, _ in events:
            try:
                data = os.read(key.fd, 4096)
            except OSError as err:
                if key.data != "terminal" or err.errno != errno.EIO:
                    raise
                data = b""
            if data:
                self.output[key.data].extend(data)
            else:
                self.selector.unregister(key.fileobj)
                self.closed.add(key.data)
        return bool(events)

    def hangup(self):
        self.selector.unregister(self.master)
        os.close(self.master)
        self.master = None

    def close(self):
        if self.child is not None:
            if self.child.poll() is None:
                self.child.kill()
                self.child.wait(timeout=5)
            self.child.stdin.close()
            self.child.stderr.close()
        self.selector.close()
        if self.master is not None:
            os.close(self.master)
        os.close(self.slave)


class AppPtyTests(unittest.TestCase):
    wake = False

    def setUp(self):
        self.session = Session(wake=self.wake, paste=self._testMethodName.startswith("test_paste_"), batch=self._testMethodName.startswith("test_paste_batch_"))
        self.addCleanup(self.session.close)
        self.original_termios = termios.tcgetattr(self.session.slave)
        self.session.start()
        # Withhold the DA1 reply until the scenario chooses to finish startup.
        self.session.wait_for("terminal", QUERY)

    def finish_startup(self):
        os.write(self.session.master, DA1)
        self.session.wait_for("stderr", READY)
        if self.wake:
            self.session.wait_for("stderr", b"fixture:wake\n")

        # Wait for the first render so idle hangup exercises input EOF,
        # after the initial resize and render have reached the terminal.
        self.session.wait_for("terminal", b"\x1b[?25l")
        self.session.wait_for("terminal", CLIPBOARD_QUERY)
        os.write(self.session.master, CLIPBOARD_SUPPORTED)

    def assert_result(self, expected, check_termios=False):
        session = self.session
        session.wait_for("stderr", b"fixture:deinit-complete\n")
        session.wait_for("stderr", b"fixture:result:" + expected + b"\n")
        if check_termios:
            self.assertEqual(termios.tcgetattr(session.slave), self.original_termios)
            session.child.stdin.write(b"g")
            session.child.stdin.flush()
        self.assertEqual(session.child.wait(timeout=5), 0, session.output)
        session.output["stderr"].extend(session.child.stderr.read())
        if expected == b"ok":
            diagnostics = [line for line in session.output["stderr"].splitlines()
                           if line.startswith((b"error", b"warning"))]
            self.assertEqual(diagnostics, [])

    def test_hangup_during_startup(self):
        self.session.hangup()
        self.assert_result(b"ok")
        self.assertNotIn(READY, self.session.output["stderr"])

    def test_hangup_while_waiting_for_input(self):
        self.finish_startup()
        self.session.hangup()
        self.assert_result(b"ok")

    def test_hangup_before_clipboard_output(self):
        self.finish_startup()
        os.write(self.session.master, b"w")
        self.session.wait_for("stderr", IN_HANDLER)
        self.session.hangup()
        self.session.child.stdin.write(b"g")
        self.session.child.stdin.flush()
        self.assert_result(b"ok")

    def test_widget_write_failure_propagates_during_hangup(self):
        self.finish_startup()
        os.write(self.session.master, b"e")
        self.session.wait_for("stderr", IN_HANDLER)
        self.session.hangup()
        self.session.child.stdin.write(b"g")
        self.session.child.stdin.flush()
        self.assert_result(b"WriteFailed")

    def assert_widget_read_error(self, key, expected):
        self.finish_startup()
        os.write(self.session.master, key)
        self.session.wait_for("stderr", IN_HANDLER)
        self.session.hangup()
        self.session.child.stdin.write(b"g")
        self.session.child.stdin.flush()
        self.assert_result(expected)

    def test_widget_input_output_error_propagates_during_hangup(self):
        self.assert_widget_read_error(b"i", b"InputOutput")

    def test_widget_eof_propagates_during_hangup(self):
        self.assert_widget_read_error(b"o", b"EndOfStream")

    def test_hangup_during_normal_quit_cleanup(self):
        self.finish_startup()
        os.write(self.session.master, b"c")
        self.session.wait_for("terminal", CLIPBOARD_ENABLE)
        os.write(self.session.master, b"x")
        self.session.wait_for("stderr", IN_HANDLER)
        self.session.hangup()
        self.session.child.stdin.write(b"g")
        self.session.child.stdin.flush()
        self.assert_result(b"ok")

    def test_widget_disconnect_error_survives_failed_cleanup_write(self):
        self.finish_startup()
        os.write(self.session.master, b"c")
        self.session.wait_for("terminal", CLIPBOARD_ENABLE)
        os.write(self.session.master, b"d")
        self.session.wait_for("stderr", IN_HANDLER)
        self.session.hangup()
        self.session.child.stdin.write(b"g")
        self.session.child.stdin.flush()
        self.assert_result(b"TerminalDisconnected")

    def test_paste_before_first_frame_progresses_without_more_input(self):
        os.write(self.session.master, b"\x1b[200~" + DA1)
        self.session.wait_for("stderr", b"fixture:paste-start\n")
        self.session.wait_for("terminal", b"\x1b[?25l")
        os.write(self.session.master, b"text\x1b[201~q")
        self.assert_result(b"ok", check_termios=True)
        self.assertIn(b"fixture:paste-end:text\n", self.session.output["stderr"])

    def test_paste_batch_before_first_frame_reaches_initial_editor(self):
        os.write(self.session.master, b"\x1b[200~early" + DA1)
        self.session.wait_for("stderr", b"fixture:paste-start\n")
        self.session.wait_for("terminal", b"\x1b[?25l")
        os.write(self.session.master, b"later\x1b[201~q")
        self.assert_result(b"ok", check_termios=True)
        self.assertIn(b"fixture:paste-end:earlylater\n", self.session.output["stderr"])

    def test_paste_batch_blur_drains_shortcut_until_end(self):
        self.finish_startup()
        os.write(self.session.master, b"\x1b[200~a\x1b[O\x03\x1b[201~")
        self.session.wait_for("stderr", b"fixture:paste-end:a\n")
        os.write(self.session.master, b"q")
        self.assert_result(b"ok", check_termios=True)
        output = self.session.output["stderr"]
        self.assertIn(b"fixture:paste-blur\n", output)
        self.assertNotIn(b"fixture:paste-shortcut\n", output)
        self.assertEqual(output.count(b"fixture:paste-start\n"), 1)
        self.assertEqual(output.count(b"fixture:paste-end:"), 1)

    def test_paste_batch_across_reads_and_queue_capacity(self):
        self.finish_startup()
        line = "- **word**\t漢🙂é\r\n".encode()
        text = line * 450
        master = self.session.master
        pending = b"\x1b[200~" + text + b"\x1b[201~q"
        os.set_blocking(master, False)
        while pending:
            readable, writable, _ = select.select([master], [master], [], max(0, self.session.deadline - time.monotonic()))
            self.assertTrue(readable or writable, "paste stalled")
            if readable:
                self.session.output["terminal"].extend(os.read(master, 65536))
            if writable:
                pending = pending[os.write(master, pending[:1024]):]
        os.set_blocking(master, True)
        self.assert_result(b"ok", check_termios=True)
        output = self.session.output["stderr"]
        count = int(re.search(rb"fixture:paste-keys:(\d+)", output)[1])
        self.assertLess(count, len(text) // 8)
        self.assertIn(b"fixture:paste-end:" + text.replace(b"\r\n", b"\n") + b"\n", output)

    def test_paste_multiline_remains_on_textarea(self):
        self.finish_startup()
        os.write(self.session.master, b"\x1b[200~hello\r\nworld\x1b[201~")
        self.session.wait_for("stderr", b"fixture:paste-end:hello\nworld\n")
        os.write(self.session.master, b"q")
        self.assert_result(b"ok", check_termios=True)
        output = self.session.output["stderr"]
        self.assertEqual(output.count(b"fixture:paste-start\n"), 1)
        self.assertEqual(output.count(b"fixture:paste-end:"), 1)
        self.assertIn(b"fixture:paste-keys:12\n", output)

    def test_clean_exit_restores_termios(self):
        self.finish_startup()
        self.assertNotEqual(termios.tcgetattr(self.session.slave), self.original_termios)
        os.write(self.session.master, b"c")
        self.session.wait_for("terminal", CLIPBOARD_ENABLE)
        os.write(self.session.master, b"q")
        self.session.wait_for("terminal", CLIPBOARD_DISABLE)
        self.assert_result(b"ok", check_termios=True)


class WakeAppPtyTests(AppPtyTests):
    wake = True


if __name__ == "__main__":
    unittest.main(verbosity=2)
