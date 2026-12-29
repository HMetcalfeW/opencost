"""load.py API SECONDS: several requests at a time until OpenCost stops answering or the time is up.

Eight workers read /costDataModel, /pricingSourceSummary and /allNodePricing. Every 3 seconds one
POST /refreshPricing empties the price cache, so that nodes are priced and cached again.
"""
import collections
import sys
import threading
import time
import urllib.error
import urllib.request

api, limit = sys.argv[1], float(sys.argv[2])
paths = ["/costDataModel?timeWindow=1m", "/pricingSourceSummary", "/allNodePricing"]
sent, ok, other = collections.Counter(), collections.Counter(), collections.Counter()
lock = threading.Lock()
stop = threading.Event()
start = time.monotonic()
first_failure = None


def call(path, method="GET"):
    global first_failure
    name = f"{method} {path.split('?')[0]}"
    with lock:
        sent[name] += 1
    request = urllib.request.Request(api + path, method=method,
                                     headers={"Authorization": "Bearer fake-admin-token"})
    try:
        with urllib.request.urlopen(request, timeout=30) as response:
            response.read()
        with lock:
            ok[name] += 1
    except urllib.error.HTTPError as error:
        with lock:
            other[f"HTTP {error.code}"] += 1
    except TimeoutError:
        with lock:
            other["no reply within 30 s"] += 1
    except Exception as error:  # the connection broke or was refused
        with lock:
            other["connection failed"] += 1
            if first_failure is None:
                first_failure = f"{name} after {time.monotonic() - start:.1f} s: {error}"
        stop.set()


def reader(number):
    while not stop.is_set():
        call(paths[number % len(paths)])
        number += 1


def refresher():
    while not stop.wait(3):
        call("/refreshPricing", "POST")


threads = [threading.Thread(target=reader, args=(n,), daemon=True) for n in range(8)]
threads.append(threading.Thread(target=refresher, daemon=True))
for thread in threads:
    thread.start()
stop.wait(limit)
stop.set()
for thread in threads:
    thread.join(35)

print(f"ran for {time.monotonic() - start:.0f} s (limit {limit:.0f} s)")
print(f"requests sent: {sum(sent.values())}, answered with HTTP 200: {sum(ok.values())}")
for name in sorted(sent):
    print(f"  {name}: {ok[name]} of {sent[name]}")
print("other outcomes:", ", ".join(f"{k}: {v}" for k, v in sorted(other.items())) or "none")
print("first failed connection:", first_failure or "none")
