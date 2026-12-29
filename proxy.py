# STAND-IN, not part of OpenCost or Prometheus. It passes every request to Prometheus and returns the reply
# unchanged, except while a fault is switched on: then, for queries that contain the given text, it keeps the
# JSON valid and changes its shape.
#
#   POST /_fault?mode=MODE&match=TEXT    mode is off, array-reply, number-value, string-time or no-samples
import json
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlsplit

UPSTREAM = "http://prometheus:9090"
fault = {"mode": "off", "match": ""}


def reshape(mode, reply):
    """Returns the changed reply and the number of series changed."""
    series = reply["data"]["result"]
    if mode == "array-reply":
        return [reply], len(series)  # the whole reply inside a list instead of an object
    for one in series:
        key = "values" if "values" in one else "value"
        points = one[key] if key == "values" else [one[key]]
        if mode == "number-value":
            points = [[t, float(v)] for t, v in points]  # Prometheus sends the value as a string
        elif mode == "string-time":
            points = [[str(t), v] for t, v in points]  # Prometheus sends the time as a number
        elif mode == "no-samples":
            one.pop(key)
            one["values"] = []  # a range series without samples
            continue
        one[key] = points if key == "values" else points[0]
    return reply, len(series)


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
        if url.path == "/_fault":
            if self.command == "POST":
                fault.update(mode=params["mode"][0], match=params.get("match", [""])[0])
                print("fault:", fault["mode"], fault["match"])
            return self.answer(200, json.dumps(fault).encode())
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
        if body:
            params.update(parse_qs(body.decode()))
        query = params.get("query", [""])[0]
        if fault["mode"] != "off" and status == 200 and fault["match"] in query and url.path.startswith("/api/v1/query"):
            changed, count = reshape(fault["mode"], json.loads(reply))
            if count:
                reply = json.dumps(changed, separators=(",", ":")).encode()
                print(f"changed ({fault['mode']}, {count} series) the reply to: {query}")
        self.answer(status, reply)


ThreadingHTTPServer(("", 9090), Handler).serve_forever()
