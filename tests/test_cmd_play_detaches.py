"""aa_cmd_play.sh must hand the announcement off and return at once.

fppd runs a plugin Command on one of its HTTP worker threads. While the
command runs, that thread serves nothing, and any request that lands on it
waits until the command returns. The plugin sends several requests back to
fppd while an announcement plays, so a command that blocks for the length of
the announcement stalls those requests (seen on a real player: requests
queued behind the command ran 25-36 seconds late, as it finished).

Run:  python3 -m unittest discover -s tests -v
"""
import json
import os
import shutil
import subprocess
import tempfile
import time
import unittest

REPO = os.path.join(os.path.dirname(__file__), "..")


class CmdPlayDetaches(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp()
        plugin = os.path.join(self.tmp, "plugin")
        os.makedirs(os.path.join(plugin, "commands"))
        os.makedirs(os.path.join(plugin, "scripts"))
        shutil.copy(os.path.join(REPO, "commands", "aa_cmd_play.sh"),
                    os.path.join(plugin, "commands"))
        # Stand-in for the real aa_play.sh: "plays" for 3 seconds.
        self.marker = os.path.join(self.tmp, "finished")
        with open(os.path.join(plugin, "scripts", "aa_play.sh"), "w") as f:
            f.write("#!/usr/bin/env bash\nsleep 3\n"
                    "echo \"$@\" > '%s'\n" % self.marker)
        self.media = os.path.join(self.tmp, "media")
        os.makedirs(os.path.join(self.media, "config"))
        os.makedirs(os.path.join(self.media, "logs"))
        with open(os.path.join(self.media, "config",
                               "announcementassistant.json"), "w") as f:
            json.dump({"buttons": [{"file": "/music/x.mp3", "duck": "25%"}]}, f)
        self.cmd = os.path.join(plugin, "commands", "aa_cmd_play.sh")

    def tearDown(self):
        shutil.rmtree(self.tmp, ignore_errors=True)

    def test_returns_immediately_and_playback_carries_on(self):
        env = dict(os.environ, MEDIADIR=self.media)
        t0 = time.time()
        # capture_output: like fppd, wait for the pipes to close as well.
        r = subprocess.run(["bash", self.cmd, "0"], env=env,
                           capture_output=True, text=True, timeout=30)
        elapsed = time.time() - t0
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertLess(elapsed, 1.5, "command blocked for %.1fs" % elapsed)
        self.assertFalse(os.path.exists(self.marker), "ran in the foreground")
        for _ in range(100):                       # playback still happens
            if os.path.exists(self.marker):
                break
            time.sleep(0.1)
        self.assertTrue(os.path.exists(self.marker))
        with open(self.marker) as f:
            self.assertEqual(f.read().strip(), "/music/x.mp3 25% 0")


if __name__ == "__main__":
    unittest.main()
