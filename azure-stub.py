"""A stand-in for the three Azure hosts that OpenCost calls, over HTTPS.

login.microsoftonline.com  a token
management.azure.com       an empty rate card, one region
prices.azure.com           the retail price of one VM size: Standard_D<n>_v3 costs n/1000 an hour
"""
import collections
import json
import re
import ssl
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlsplit

counts = collections.Counter()
lock = threading.Lock()


def retail(query):
    match = re.search(r"armSkuName eq '([^']*)'", parse_qs(query).get("$filter", [""])[0])
    sku = match.group(1) if match else ""
    size = re.fullmatch(r"Standard_D(\d+)_v3", sku)
    price = int(size.group(1)) / 1000 if size else 3.06 if sku == "Standard_NC6s_v3" else None
    items = [] if price is None else [{"retailPrice": price, "armSkuName": sku, "skuName": sku,
                                       "productName": "Virtual Machines"}]
    return {"Items": items}


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def reply(self):
        self.rfile.read(int(self.headers.get("Content-Length") or 0))
        url = urlsplit(self.path)
        if url.path.endswith("/oauth2/token"):
            kind, body = "token", {"access_token": "fake-token", "token_type": "Bearer", "expires_in": "3600",
                                   "expires_on": "4102444800"}
        elif url.path.endswith("/RateCard"):
            kind, body = "rate card", {"Meters": []}
        elif url.path.endswith("/locations"):
            kind, body = "locations", {"value": [{"name": "eastus", "displayName": "East US"}]}
        elif url.path.endswith("/providers/Microsoft.Compute"):
            kind, body = "resource types", {"resourceTypes": [
                {"resourceType": "locations/vmSizes", "locations": ["East US"]}]}
        elif url.path == "/api/retail/prices":
            kind, body = "retail price", retail(url.query)
        else:
            kind, body = "unknown", {}
        with lock:
            counts[kind] += 1
            count = counts[kind]
        # The first few of each kind, then every thousandth.
        if count <= 3 or count % 1000 == 0:
            print(f"{kind} request {count}: {self.command} {self.headers['Host']}{self.path}", flush=True)
        data = json.dumps(body).encode()
        self.send_response(404 if kind == "unknown" else 200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    do_GET = do_POST = reply

    def log_message(self, *args):
        pass


class Server(ThreadingHTTPServer):
    request_queue_size = 128
    daemon_threads = True

    def handle_error(self, request, client_address):
        pass  # OpenCost dropping its connections when it crashes


context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
context.load_cert_chain("/tls/tls.crt", "/tls/tls.key")
server = Server(("", 443), Handler)
# The handshake happens on first read, in the request's own thread.
server.socket = context.wrap_socket(server.socket, server_side=True, do_handshake_on_connect=False)
server.serve_forever()
