# Not part of OpenCost or Thanos. It passes every request to Thanos Query and every reply back, byte for byte,
# and counts the warnings in the replies, so that there is a number to compare OpenCost's log with.
#
#   GET /_warnings    {"replies": replies that carried warnings, "seen": {warning text: count}}
import json
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

UPSTREAM = "http://thanos-query:9090"
counted = {"replies": 0, "seen": {}}


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def answer(self, status, body):
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        self.handle_request()

    def do_POST(self):
        self.handle_request()

    def handle_request(self):
        body = self.rfile.read(int(self.headers.get("Content-Length") or 0))
        if self.path == "/_warnings":
            return self.answer(200, json.dumps(counted).encode())
        request = urllib.request.Request(UPSTREAM + self.path, data=body or None, method=self.command)
        if self.headers.get("Content-Type"):
            request.add_header("Content-Type", self.headers["Content-Type"])
        try:
            with urllib.request.urlopen(request, timeout=60) as response:
                status, reply = response.status, response.read()
        except urllib.error.HTTPError as error:
            status, reply = error.code, error.read()
        except OSError as error:
            return self.answer(502, json.dumps({"status": "error", "error": str(error)}).encode())
        warnings = json.loads(reply).get("warnings") if reply.startswith(b"{") else None
        if warnings:
            counted["replies"] += 1
            for warning in warnings:
                if warning not in counted["seen"]:
                    print("first time:", warning)
                counted["seen"][warning] = counted["seen"].get(warning, 0) + 1
        self.answer(status, reply)


ThreadingHTTPServer(("", 9090), Handler).serve_forever()
