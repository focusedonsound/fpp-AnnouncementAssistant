"""Tests for aa_duck_overlay_pipewire.sh against a stand-in fppd.

fppd's command API sometimes accepts a request and then never handles it
(seen on a real player: the first "Play Media" of an announcement is never
logged by fppd, and the same request sent a few seconds later is handled in
milliseconds).  The script must not report "no free stream slot" when it merely got no answer
to its slot query, and must never play an announcement twice because it
re-sent a "Play Media" request that fppd was merely slow to run.

Run:  python3 -m unittest discover -s tests -v
"""
import json
import os
import subprocess
import tempfile
import threading
import time
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import unquote

SCRIPT = os.path.join(os.path.dirname(__file__), "..", "scripts",
                      "aa_duck_overlay_pipewire.sh")
PLAY_SECONDS = 2.0


class FakeFppd:
    """A tiny fppd: Media Slot Status, Set Slot Volume, Play Media."""

    def __init__(self, stall_status_first=False, stall_play_first=False,
                 late_play_first=False):
        self.stall_status_first = stall_status_first
        self.stall_play_first = stall_play_first
        self.late_play_first = late_play_first
        self.play_executed = 0
        self.play_requests = 0
        self.status_requests = 0
        self.playing_until = {}
        self.lock = threading.Lock()
        fake = self

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *a):
                pass

            def _send(self, body):
                try:
                    data = body.encode()
                    self.send_response(200)
                    self.send_header("Content-Length", str(len(data)))
                    self.end_headers()
                    self.wfile.write(data)
                except (BrokenPipeError, ConnectionResetError):
                    pass

            def do_GET(self):
                if unquote(self.path).endswith("Media Slot Status"):
                    with fake.lock:
                        fake.status_requests += 1
                        n = fake.status_requests
                    if fake.stall_status_first and n == 1:
                        time.sleep(15)         # accepted, never answered in time
                    now = time.time()
                    with fake.lock:
                        slots = [{"slot": i, "status": "playing"
                                  if fake.playing_until.get(i, 0) > now
                                  else "idle"} for i in range(1, 6)]
                        slots[0]["status"] = "playing"     # the show, slot 1
                    return self._send(json.dumps(slots))
                self._send("")

            def do_POST(self):
                length = int(self.headers.get("Content-Length", 0))
                body = json.loads(self.rfile.read(length) or b"[]")
                name = unquote(self.path).rsplit("/", 1)[-1]
                if name == "Play Media":
                    with fake.lock:
                        fake.play_requests += 1
                        n = fake.play_requests
                    if fake.stall_play_first and n == 1:
                        time.sleep(15)         # never handled
                        return
                    if fake.late_play_first and n == 1:
                        time.sleep(4)          # handled, but long after a 2s timeout
                    with fake.lock:
                        fake.play_executed += 1
                        fake.playing_until[int(body[3])] = time.time() + PLAY_SECONDS
                    return self._send("Playing")
                self._send('{"Status":"OK"}')

        self.server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.server.daemon_threads = True
        self.port = self.server.server_address[1]
        threading.Thread(target=self.server.serve_forever, daemon=True).start()

    def close(self):
        self.server.shutdown()
        self.server.server_close()


def run_script(fake):
    tmp = tempfile.mkdtemp()
    os.makedirs(os.path.join(tmp, "logs"))
    env = dict(os.environ, MEDIADIR=tmp,
               AA_FPP_BASE="http://127.0.0.1:%d" % fake.port,
               AA_CONFIG_FILE=os.path.join(tmp, "none.json"),
               AA_STATE_FILE=os.path.join(tmp, "slot.lock"),
               AA_API_TIMEOUT_S="2", AA_PLAY_TIMEOUT_S="8")
    t0 = time.time()
    r = subprocess.run(["bash", SCRIPT, "/music/x.mp3", "25%"], env=env,
                       capture_output=True, text=True, timeout=60)
    elapsed = time.time() - t0
    with open(os.path.join(
            tmp, "logs", "plugin-fpp-AnnouncementAssistant.log")) as f:
        log = f.read()
    return r.returncode, elapsed, log


class DuckOverlayRetry(unittest.TestCase):
    def test_baseline_plays_once_quickly(self):
        fake = FakeFppd()
        rc, elapsed, log = run_script(fake)
        fake.close()
        self.assertEqual(rc, 0, log)
        self.assertEqual(fake.play_executed, 1)
        self.assertLess(elapsed, 6, log)

    def test_unanswered_slot_query_is_not_reported_as_no_free_slot(self):
        fake = FakeFppd(stall_status_first=True)
        rc, elapsed, log = run_script(fake)
        fake.close()
        self.assertNotIn("no free stream slot", log)
        self.assertEqual(rc, 0, log)
        self.assertEqual(fake.play_executed, 1)

    def test_late_handled_play_request_is_not_played_twice(self):
        # fppd can run a stalled request long after the client gave up on it.
        # Re-sending "Play Media" then plays the announcement twice.
        fake = FakeFppd(late_play_first=True)
        rc, elapsed, log = run_script(fake)
        fake.close()
        self.assertEqual(rc, 0, log)
        self.assertEqual(fake.play_executed, 1,
                         "announcement played %d times\n%s"
                         % (fake.play_executed, log))

    def test_play_request_that_never_gets_an_answer_fails_cleanly(self):
        fake = FakeFppd(stall_play_first=True)
        rc, elapsed, log = run_script(fake)
        fake.close()
        self.assertEqual(fake.play_requests, 1, "Play Media was re-sent\n" + log)
        self.assertNotEqual(rc, 0)
        self.assertIn("Play Media", log)
        self.assertIn("RESTORE", log)       # show volume is still put back


if __name__ == "__main__":
    unittest.main()
