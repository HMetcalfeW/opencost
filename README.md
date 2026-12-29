# Evidence for opencost/opencost#4600: redirects and error replies from scrape targets

With the collector data source on, OpenCost picks DCGM exporter and network-costs targets by pod label. On v1.122.0 it follows a target's redirect to any other server and reads the body of an error reply as metrics, and the numbers end up in the costs it reports. This folder shows that on a running OpenCost, and the same steps with the pull request's branch.

## On a running OpenCost

Three pods carry the network-costs labels. One answers with a redirect to a server without those labels, one answers 503 with metrics in the body, and one answers normally. Each reports internet traffic for a different workload pod. The results were read after 12 scrapes of the normal one.

| | v1.122.0 | With the fix |
|---|---|---|
| Requests to the server behind the redirect | 12, from the OpenCost pod | 0 |
| Internet egress cost of the pod reported only behind the redirect | $1.28 | $0 |
| Internet egress cost of the pod reported only in the 503 reply | $1.28 | $0 |
| Internet egress cost of the pod reported by the normal target | $1.28 | $1.25 |
| OpenCost log | nothing about either target | status 302 and status 503, on every scrape |

The dollar amounts depend on how long a run takes, because the stand-ins' counters grow with time.

| File | What it is |
|---|---|
| `before/`, `after/` | v1.122.0, and the pull request's branch at commit 22d6cb71. `result.txt` is the summary, `opencost.log` is the full OpenCost log, `other-server.log` is every request the server behind the redirect got, `allocation.json` is what `/allocation` returned for the three workload pods |
| `reproduce.sh` | Runs the same test again |
| `values.yaml` | The Helm values: collector data source on, 10s scrape interval, 384 MiB memory limit |
| `stand-ins.yaml`, `server.py` | The stand-in pods |

Run it yourself (needs Docker, kind, kubectl, helm, jq, git and Go):

```sh
./reproduce.sh before
./reproduce.sh after
./reproduce.sh clean
```

Each run writes to `out/` and takes a few minutes. It was tested on macOS with an arm64 kind cluster and chart 2.5.37.

**Real:** OpenCost, the Helm chart, the Kubernetes pod discovery and the `/allocation` API. **Stand-ins:** the three scrape targets and the server behind the redirect are one small Python script, and the traffic numbers are made up. The three workload pods do nothing.

The one log line about `localhost:9003`, in both runs, is OpenCost scraping itself before its own API is up.

**Not tested here:** a real DCGM exporter or network-costs pod; a target with the DCGM labels, or OpenCost's scrape of itself, misbehaving (they use the same code); redirect codes other than 302; a redirect to an address outside the cluster; the limit on reply headers; an amd64 cluster.

## Unit tests

The new tests from the `fix/collector-scrape-redirects` branch, run on the original code and on the fix.

| The target answers with | Without the fix | With the fix |
|---|---|---|
| A redirect to another server | it is followed | an error, and the other server gets no request |
| A redirect to another path on the same server | it is followed | an error |
| Status 101, 300, 404, 500 or 503 | the body is read as metrics | an error with the status number |
| A 17 KiB `Location` header that can't be parsed | a 35 KB error that quotes it | an error of at most 512 bytes that does not quote it |
| Status 200, 204 or 299, or 8 KiB of headers | accepted | accepted |
| All nine tests | 7 fail | all pass |
| Full output | [without-fix.txt](unit-tests/without-fix.txt) | [with-fix.txt](unit-tests/with-fix.txt) |

"Without the fix" means the fix commit with `modules/collector-source/pkg/scrape/target/urltarget.go` put back to `develop` at `3535a89e`.

To run it yourself (needs git and Go):

```sh
./unit-tests/reproduce.sh without-fix
./unit-tests/reproduce.sh with-fix
```

These tests use local test servers.
