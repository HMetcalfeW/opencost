"""Stand-in scrape target. MODE decides how it answers GET, and every request is logged."""
import os
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

MODE = os.environ["MODE"]  # metrics, error or redirect
POD = os.environ.get("REPORT_POD", "")  # the workload pod the metrics are about
NAMESPACE = os.environ["NAMESPACE"]
START = time.time()


def metrics():
    sent = int((time.time() - START) * 100 * 1024 * 1024)  # a counter that grows by 100 MiB a second
    return (
        f'kubecost_pod_network_egress_bytes_total{{pod_name="{POD}",namespace="{NAMESPACE}",'
        f'internet="true",same_region="false",same_zone="false",service=""}} {sent}\n'
    )


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        stamp = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
        agent = self.headers.get("User-Agent", "")
        print(f"{stamp} from {self.client_address[0]} GET {self.path} ({agent})", flush=True)
        body = b"" if MODE == "redirect" else metrics().encode()
        self.send_response({"metrics": 200, "error": 503, "redirect": 302}[MODE])
        if MODE == "redirect":
            self.send_header("Location", os.environ["LOCATION"])
        self.send_header("Content-Type", "text/plain; version=0.0.4")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass


ThreadingHTTPServer(("", int(os.environ.get("PORT", "3001"))), Handler).serve_forever()
