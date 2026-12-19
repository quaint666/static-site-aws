"""Serve site/ with a stand-in counter, so a browser can run the page before anything is deployed."""

import http.server
import json
import sys
from functools import partial
from pathlib import Path

SITE = Path(__file__).resolve().parents[1] / "site"


class Handler(http.server.SimpleHTTPRequestHandler):
    def reply(self, content_type, body):
        self.send_response(200)
        self.send_header("content-type", content_type)
        self.end_headers()
        self.wfile.write(body.encode())

    def do_GET(self):
        if self.path == "/config.js":
            self.reply("text/javascript", 'window.CONFIG = { apiUrl: "", build: "local" };')
        else:
            super().do_GET()

    def do_POST(self):
        if self.path == "/visit":
            self.reply("application/json", json.dumps({"count": 1, "build": "local"}))
        else:
            self.send_error(404)


if __name__ == "__main__":
    server = http.server.ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), partial(Handler, directory=str(SITE)))
    server.serve_forever()
