"""client.py GET|POST URL: prints the status line and the body, or "no reply" after 10 seconds."""
import sys
import urllib.error
import urllib.request

method, url = sys.argv[1:3]
request = urllib.request.Request(url, method=method, headers={"Authorization": "Bearer fake-admin-token"})
try:
    with urllib.request.urlopen(request, timeout=10) as response:
        print(f"HTTP {response.status}")
        print(response.read().decode())
except urllib.error.HTTPError as error:
    print(f"HTTP {error.code}")
    print(error.read().decode())
except TimeoutError:
    print("no reply within 10 s")
except OSError as error:
    print(f"request failed: {error}")
