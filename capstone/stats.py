"""The stats server: /stats shows the production visit count and which server answered; /health only says it is up.

Runs on the Python and AWS CLI that Amazon Linux ships, because the servers have no way to download anything.
"""

import json
import os
import subprocess
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer


def parse_count(answer):
    return int(json.loads(answer)["Item"]["visits"]["N"])


def read_count():
    answer = subprocess.run(
        ["aws", "dynamodb", "get-item", "--table-name", os.environ["TABLE_NAME"],
         "--key", '{"id": {"S": "resume"}}', "--output", "json",
         "--cli-connect-timeout", "3", "--cli-read-timeout", "3"],
        capture_output=True, text=True, check=True, timeout=10,
    ).stdout
    return parse_count(answer)


def instance_id():
    base = "http://169.254.169.254/latest"
    token = urllib.request.urlopen(urllib.request.Request(
        base + "/api/token", method="PUT", headers={"X-aws-ec2-metadata-token-ttl-seconds": "60"}), timeout=2).read()
    return urllib.request.urlopen(urllib.request.Request(
        base + "/meta-data/instance-id", headers={"X-aws-ec2-metadata-token": token.decode()}), timeout=2).read().decode()


def respond(path, count, server):
    if path == "/health":
        return 200, json.dumps({"server": server})
    if path != "/stats":
        return 404, json.dumps({"error": "not found"})
    try:
        return 200, json.dumps({"visits": count(), "server": server})
    except Exception as error:  # the reason goes to the journal, not to the page
        stderr = getattr(error, "stderr", "")
        print(f"cannot read the table: {error} {stderr}", flush=True)
        return 503, json.dumps({"error": "cannot read the table", "server": server})


def main():
    server = instance_id()

    class Handler(BaseHTTPRequestHandler):
        def do_GET(self):
            status, body = respond(self.path, read_count, server)
            self.send_response(status)
            self.send_header("content-type", "application/json")
            self.send_header("cache-control", "no-store")
            self.end_headers()
            self.wfile.write(body.encode())

    ThreadingHTTPServer(("", 8080), Handler).serve_forever()


if __name__ == "__main__":
    main()
