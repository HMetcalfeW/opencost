# Warnings in Prometheus replies: before and after

Thanos can answer a query with part of the data and say so in the reply's `warnings` field. OpenCost v1.122.0 never logs these warnings, so nothing tells you that an allocation may be incomplete. This folder shows the missing log lines on a running OpenCost, and the same steps on the `fix/prometheus-warnings` branch at commit 8d671cab.

## Live test

OpenCost runs in a kind cluster (public Helm chart 2.5.37) and reads from a real Thanos Query v0.30.2 with two stores, each a Prometheus v3.5.0 with a sidecar. Partial responses are on. A small proxy between OpenCost and Thanos changes nothing and counts the replies that carry warnings.

The test asks for `/allocation/compute?window=10m&aggregate=pod` with both stores up, then three times with one store down, then, with both up again, for a window older than the stores serve.

| | v1.122.0 | This pull request |
|---|---|---|
| Replies from Thanos that carried a warning | 224 | 224 |
| of them, about the store that is down | 168 | 168 |
| of them, `No StoreAPIs matched for this query` | 56 | 56 |
| Lines in OpenCost's log with the text of a warning | 0 | 12 |
| warning lines that quote the reply's warning | 0 | 5, then suppressed |
| `no Thanos store matched` warning lines | 0 | 5, then suppressed |
| Allocation requests | all HTTP 200 | all HTTP 200 |
| OpenCost restarts | 0 | 0 |
| Saved output | [result.txt](before/result.txt), [opencost.log](before/opencost.log) | [result.txt](after/result.txt), [opencost.log](after/opencost.log) |

The 12 lines are 5 of each kind and one line for each saying that further ones are suppressed. Both limits are reached in this test. In the saved runs, Thanos sent no warnings with both stores up and a recent window.

The number of replies with a warning varies by a few between runs. A repeat of the v1.122.0 run counted 232: 1 by the end of the first step, and 7 more than here in the last one. The number of log lines was the same.

The store that goes down holds only its own Prometheus's metrics, so no cost data is lost in this test: the reply lists 14 pods either way. The test shows that the warnings are dropped, not a wrong cost.

The proxy is the only stand-in, and it only counts. Thanos, Prometheus, the warnings and OpenCost are real. Two settings are there for the test: each sidecar has `--min-time=-1d`, so that a 10 day old window matches no store ([thanos.yaml](thanos.yaml)), and OpenCost's query resolution is 1 minute, not the chart's 5 ([values.yaml](values.yaml)).

### Run it yourself

Needs Docker, kind, kubectl, helm, jq and curl, and for `after` also git and Go.

```sh
./reproduce.sh before
./reproduce.sh after
./reproduce.sh clean
```

Each run takes about five minutes and writes to `out/`. The `localhost/opencost` image named in the "after" result is a local build of the commit. It also contains the other changes made to `develop` since v1.122.0. The files this pull request changes are the same in v1.122.0 and in the `develop` commit the branch starts from (3535a89e).

### Not tested

- Starting OpenCost while Thanos is already sending warnings.
- Other endpoints than `/allocation/compute`.
- Debug log level, where there is no line limit.
- Other Thanos versions, and other services that send warnings.

## Unit tests

The new tests from the `fix/prometheus-warnings` branch, run on the original code and on the fix.

| | Without the fix | With the fix |
|---|---|---|
| 19 replies through the instant and range query methods | 11 fail: the warnings are missing | all pass |
| 20 queries whose reply carries a warning | nothing is logged | 5 warning lines, then no more |
| Startup check, when the `up` reply carries Thanos's `No StoreAPIs matched for this query` warning | pass | pass |
| All six top-level tests | 5 fail | all pass |
| Full output | [without-fix.txt](unit-tests/without-fix.txt) | [with-fix.txt](unit-tests/with-fix.txt) |

"Without the fix" means the fix commit with `modules/prometheus-source/pkg/prom/query.go` put back to `develop` at `3535a89e`. The 8 replies that pass on both sides carry no usable warning (no `warnings` key, an empty list, `null`, or not a list).

To run them (needs git and Go):

```sh
./unit-tests/reproduce.sh without-fix
./unit-tests/reproduce.sh with-fix
```

### The real Prometheus reply

Most replies in the tests are written by hand. One, [prometheus-reply.json](prometheus-reply.json), was saved from Prometheus 3.5.0, which warns about the query `quantile(9, up)`. To get it yourself (needs Docker):

```sh
docker run -d --name prometheus-warning -p 127.0.0.1:19090:9090 prom/prometheus:v3.5.0
# wait about 30 seconds, until Prometheus has scraped itself
curl -s -X POST 'http://127.0.0.1:19090/api/v1/query?query=quantile%289%2C%20up%29'
docker rm -f -v prometheus-warning
```

The unit tests use a local test server. The live test above is the one that uses Thanos.
