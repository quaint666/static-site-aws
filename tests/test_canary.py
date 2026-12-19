"""setup/canary/index.js, the hourly check, run with node against a stand-in site."""

import http.server
import json
import os
import shutil
import subprocess
import threading
import unittest
from pathlib import Path

CANARY = Path(__file__).resolve().parents[1] / "setup" / "canary" / "index.js"


class Site(http.server.BaseHTTPRequestHandler):
    page = '<span id="count">'
    visit = {"count": 7, "build": "abc"}
    visit_status = 200
    probes = []

    def log_message(self, *args):
        pass

    def reply(self, status, body):
        self.send_response(status)
        self.end_headers()
        self.wfile.write(body.encode())

    def do_GET(self):
        self.reply(200, self.page)

    def do_POST(self):
        type(self).probes.append(self.headers.get("x-probe"))
        self.reply(self.visit_status, json.dumps(self.visit))


@unittest.skipUnless(shutil.which("node"), "needs node")
class CanaryTest(unittest.TestCase):
    def run_canary(self, **site):
        handler = type("Stub", (Site,), {"probes": [], **site})
        server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), handler)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        url = f"http://127.0.0.1:{server.server_port}"
        self.probes = handler.probes
        return subprocess.run(
            ["node", "-e", f"require({json.dumps(str(CANARY))}).handler().catch(e => {{ console.error(e.message); process.exit(1) }})"],
            env=dict(os.environ, SITE_URL=url, API_URL=url), capture_output=True, text=True, timeout=60)

    def test_a_working_site_passes_without_counting_a_visit(self):
        result = self.run_canary()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.probes, ["1"])

    def test_fails_when_the_page_is_not_the_site(self):
        result = self.run_canary(page="<h1>Error</h1>")
        self.assertEqual(result.returncode, 1)
        self.assertIn("page", result.stderr)

    def test_fails_when_the_counter_errors(self):
        result = self.run_canary(visit_status=500)
        self.assertEqual(result.returncode, 1)
        self.assertIn("counter answered 500", result.stderr)

    def test_fails_when_the_counter_returns_no_number(self):
        result = self.run_canary(visit={"message": "ok"})
        self.assertEqual(result.returncode, 1)
        self.assertIn("no count", result.stderr)


if __name__ == "__main__":
    unittest.main()
