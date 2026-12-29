"""Stand-in network-costs exporter. MODE decides what it sends for GET, and every request is logged."""
import os
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

MODE = os.environ["MODE"]  # normal, negative, cut-off or endless
POD = os.environ.get("REPORT_POD", "flood")  # the workload pod the metrics are about
NAMESPACE = os.environ["NAMESPACE"]
START = time.time()
replies = 0


def line(pod, service, value):
    return (
        f'kubecost_pod_network_egress_bytes_total{{pod_name="{pod}",namespace="{NAMESPACE}",'
        f'internet="true",same_region="false",same_zone="false",service="{service}"}} {value}\n'
    )


def growing():
    return int((time.time() - START) * 100 * 1024 * 1024)  # a counter that grows by 100 MiB a second


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def do_GET(self):
        global replies
        replies += 1
        stamp = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
        print(f"{stamp} from {self.client_address[0]} GET {self.path}", flush=True)
        self.send_response(200)
        self.send_header("Content-Type", "text/plain; version=0.0.4")
        try:
            getattr(self, MODE.replace("-", "_"))()
        except (BrokenPipeError, ConnectionResetError):
            print(f"{stamp} the client closed the connection", flush=True)
        self.close_connection = True

    def send(self, text):
        body = text.encode()
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def normal(self):
        # One busy pod and 2000 quiet ones.
        self.send(line(POD, "", growing()) + "".join(line(f"quiet-{i}", "", 0) for i in range(2000)))

    def negative(self):
        # The same traffic as the normal target, plus 5 GiB that never changes. Every third reply says -1 for it.
        fixed = -1 if replies % 3 == 0 else 5 * 1024**3
        self.send(line(POD, "a", growing()) + line(POD, "b", fixed))

    def cut_off(self):
        # Declare 1 MiB, send one line and close.
        self.send_header("Content-Length", str(1024 * 1024))
        self.end_headers()
        self.wfile.write(line(POD, "", 1).encode())

    def endless(self):
        self.send_header("Transfer-Encoding", "chunked")
        self.end_headers()
        block = line(POD, "", 1).encode() * 400
        chunk = f"{len(block):x}\r\n".encode() + block + b"\r\n"
        while True:
            self.wfile.write(chunk)

    def log_message(self, *args):
        pass


ThreadingHTTPServer(("", 3001), Handler).serve_forever()
