# Malformed Prometheus replies: before and after

A Prometheus reply can be valid JSON and still have the wrong shape. OpenCost v1.122.0 does not check for this and panics. This folder shows that on a running OpenCost, and the same steps on the `fix/prometheus-malformed-response` branch at commit 8e0d1df5.

## Live test

OpenCost runs in a kind cluster (public Helm chart 2.5.37) and reads from Prometheus v3.5.0 through a small proxy. The proxy passes every reply through, except that it changes the reply to one chosen query. The test then asks for `/allocation/compute?window=10m&aggregate=pod`, once with the change and once without.

| Change to one Prometheus reply | v1.122.0 | This pull request |
|---|---|---|
| Sample value sent as a number, not a string | no HTTP response, the process panics and is restarted | HTTP 500 with a parse error, no restart |
| JSON array instead of an object | no HTTP response, the process panics and is restarted | HTTP 500 with a parse error, no restart |
| Sample time sent as a string, not a number | no HTTP response, the process panics and is restarted | HTTP 500 with a parse error, no restart |
| Range series with `"values":[]` | no HTTP response, panic in the request handler, the process keeps running | HTTP 200, a warning that the series was skipped |
| Restarts in the whole run | 3 | 0 |
| Saved output | [result.txt](before/result.txt), [opencost.log](before/opencost.log) | [result.txt](after/result.txt), [opencost.log](after/opencost.log) |

The same request succeeds with the change turned off, in both runs.

The counts in `result.txt` are the entries in the reply. They vary between 12 and 13 (1 and 2 with PersistentVolume use). One entry OpenCost can add is a placeholder for unmounted PersistentVolume claims, not a pod.

The proxy is a stand-in: a real Prometheus does not send these replies. OpenCost, Prometheus, the cluster and the PersistentVolume claim are real. The values differ from the chart's defaults in that the query resolution is 1 minute, not 5, so that a short window has several samples ([values.yaml](values.yaml)).

### Run it yourself

Needs Docker, kind, kubectl, helm, jq and curl, and for `after` also git and Go.

```sh
./reproduce.sh before
./reproduce.sh after
./reproduce.sh clean
```

Each run takes about four minutes and writes to `out/`. The `localhost/opencost` image named in the "after" result is a local build of the commit. It also contains the other changes made to `develop` since v1.122.0. The one source file this pull request changes, `result.go`, is the same in v1.122.0 and in the `develop` commit the branch starts from (3535a89e).

### Not tested

- Endpoints other than `/allocation/compute`, and replies to other queries than the four above.
- The limit on repeated warnings.
- A reply like these from a real Prometheus or a compatible service.

## Unit tests

The new tests from the branch, run on the original code and on the fix.

| | Without the fix | With the fix |
|---|---|---|
| 32 reply shapes, valid and malformed | 14 fail, 11 of them with a panic | all pass |
| Range series with no samples, read as uptime | panic | pass |
| One malformed reply to a real query, in its own process | the process exits: `panic: interface conversion: interface {} is float64, not string` | the query returns an error and the process carries on |
| Full output | [without-fix.txt](unit-tests/without-fix.txt) | [with-fix.txt](unit-tests/with-fix.txt) |

"Without the fix" means the fix commit with `modules/prometheus-source/pkg/prom/result.go` put back to `develop` at `3535a89e`. The 18 cases that pass on both sides check replies that were already handled correctly.

To run them (needs git and Go):

```sh
./unit-tests/reproduce.sh without-fix
./unit-tests/reproduce.sh with-fix
```

In these tests the replies come from a local test server, not from Prometheus.
