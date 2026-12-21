#!/usr/bin/env python3
"""Mock Pinger API for tests/test.sh.

Usage: mock_server.py <state_dir> <cli_file>

- Binds 127.0.0.1 on a random port and writes it to <state_dir>/port.
- POST /v1/ping: appends one line per request to <state_dir>/requests.log
  ("POST <path> x-device-id=<header> body=<raw body>") and answers according to
  <state_dir>/response: "200 <pingIntervalSeconds>", "401", "403", "429" or "500".
- GET /cli: serves <cli_file> (stands in for raw.githubusercontent.com).
"""

import datetime
import json
import os
import sys
from http.server import BaseHTTPRequestHandler, HTTPServer

STATE_DIR = sys.argv[1]
CLI_FILE = sys.argv[2]


def read_mode():
    try:
        with open(os.path.join(STATE_DIR, "response")) as f:
            return f.read().split() or ["200", "300"]
    except FileNotFoundError:
        return ["200", "300"]


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def send_json(self, code, payload):
        data = json.dumps(payload).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        if self.path != "/cli":
            self.send_json(404, {"ok": False, "error": "Not found"})
            return
        with open(CLI_FILE, "rb") as f:
            data = f.read()
        self.send_response(200)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_POST(self):
        length = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(length).decode("utf-8", "replace")
        with open(os.path.join(STATE_DIR, "requests.log"), "a") as f:
            f.write(
                "POST %s x-device-id=%s body=%s\n"
                % (self.path, self.headers.get("X-Device-Id", ""), body.replace("\n", " "))
            )
        mode = read_mode()
        code = int(mode[0])
        if code == 200:
            interval = int(mode[1]) if len(mode) > 1 else 300
            now = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.000Z")
            self.send_json(
                200,
                {
                    "ok": True,
                    "receivedAt": now,
                    "status": "accepted",
                    "pingIntervalSeconds": interval,
                    "source": "test",
                },
            )
        elif code == 401:
            self.send_json(401, {"ok": False, "error": "Invalid Device ID"})
        elif code == 403:
            self.send_json(403, {"ok": False, "error": "Forbidden"})
        elif code == 429:
            self.send_json(429, {"ok": False, "error": "Too many requests"})
        else:
            self.send_json(code, {"ok": False, "error": "Internal error"})


def main():
    server = HTTPServer(("127.0.0.1", 0), Handler)
    port_file = os.path.join(STATE_DIR, "port")
    with open(port_file + ".tmp", "w") as f:
        f.write(str(server.server_address[1]))
    os.replace(port_file + ".tmp", port_file)
    server.serve_forever()


if __name__ == "__main__":
    main()
