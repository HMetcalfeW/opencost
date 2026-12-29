"""A stand-in for S3 that serves one pricing CSV.

GET /mode/<name> picks what the next reads of the CSV get:
  good     the first prices
  refused  404 NoSuchKey
  cut      the new prices; the connection closes part way through the file
  new      the new prices, whole
"""
import os
import socket
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

NODE = os.environ["NODE_NAME"]
mode = "good"


def csv(prices):
    rows = zip((NODE, "example-node-2", "example-node-3"), prices)
    return ("# test prices\n" + "".join(
        f"2026-01-01 00:00:00 UTC,{node},,node,metadata.name,,{price},\n" for node, price in rows)).encode()


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def reply(self, status, body, send=None):
        self.send_response(status)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body[:send])

    def do_GET(self):
        global mode
        if self.path.startswith("/mode/"):
            mode = self.path.removeprefix("/mode/")
            print(f"mode is now {mode}", flush=True)
            return self.reply(200, b"ok\n")
        if self.path.split("?")[0] != "/pricing_bucket/pricing.csv" or mode == "refused":
            print(f"GET {self.path}: 404 NoSuchKey", flush=True)
            return self.reply(404, b"<Error><Code>NoSuchKey</Code><Message>no such key</Message></Error>")
        body = csv(("0.50", "0.30", "0.40") if mode == "good" else ("0.70", "0.35", "0.45"))
        if mode != "cut":
            print(f"GET {self.path}: 200, sent all {len(body)} bytes", flush=True)
            return self.reply(200, body)
        # Stop in the middle of the second price row, after announcing the whole length.
        send = body.index(b"example-node-2") + len("example-node-2")
        print(f"GET {self.path}: 200, sent {send} of {len(body)} bytes, then closed the connection", flush=True)
        self.reply(200, body, send)
        self.wfile.flush()
        self.connection.shutdown(socket.SHUT_RDWR)
        self.close_connection = True

    def log_message(self, *args):
        pass


ThreadingHTTPServer(("", 8080), Handler).serve_forever()
