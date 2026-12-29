# STAND-IN for a slow Prometheus, not part of OpenCost or Prometheus. It passes every request to Prometheus and
# returns the reply unchanged, after waiting for the set time before each query.
#
#   POST /_delay?seconds=N    sets the delay and resets the count
#   GET  /_delay              {"seconds": N, "steps": allocation steps seen since the last reset}
import json
import time
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlsplit

UPSTREAM = "http://prometheus:9090"
delay = {"seconds": 0.0}
# OpenCost starts each allocation step with one query for the pods that ran in it, so the number of different
# step end times in those queries is the number of steps it has worked on.
step_ends = set()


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
        url = urlsplit(self.path)
        body = self.rfile.read(int(self.headers.get("Content-Length") or 0))
        params = parse_qs(url.query)
        if url.path == "/_delay":
            if self.command == "POST":
                delay["seconds"] = float(params["seconds"][0])
                step_ends.clear()
            return self.answer(200, json.dumps({"seconds": delay["seconds"], "steps": len(step_ends)}).encode())
        if body:
            params.update(parse_qs(body.decode()))
        if url.path.startswith("/api/v1/query"):
            if "kube_pod_container_status_running" in params.get("query", [""])[0]:
                step_ends.add(params.get("time", [""])[0])
            time.sleep(delay["seconds"])
        request = urllib.request.Request(UPSTREAM + self.path, data=body or None, method=self.command)
        if self.headers.get("Content-Type"):
            request.add_header("Content-Type", self.headers["Content-Type"])
        try:
            with urllib.request.urlopen(request, timeout=60) as response:
                status, reply = response.status, response.read()
        except urllib.error.HTTPError as error:
            status, reply = error.code, error.read()
        except OSError as error:
            status, reply = 502, json.dumps({"status": "error", "error": str(error)}).encode()
        self.answer(status, reply)


ThreadingHTTPServer(("", 9090), Handler).serve_forever()
