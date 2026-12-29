# `/metrics` when a pod lists the same owner twice

This shows on a kind cluster what OpenCost's `GET /metrics` answers while one pod has two `ownerReferences` to the same owner, first with the released image and then with an image built from the fix, the branch `fix/metrics-duplicate-series` of `https://github.com/HMetcalfeW/opencost.git`.

## Results

| `GET /metrics` | Released v1.122.0 | Fix |
|---|---|---|
| Control: only a pod with one owner reference | 200 | 200 |
| With the pod that lists its owner twice | **500** and no metrics; the error names `kube_pod_owner` | 200, with one `kube_pod_owner` series for each of the two pods |
| 60 seconds later | **500** and no metrics | 200, the same |
| After deleting that pod | 200 | 200 |

The API server stored both references, so OpenCost does get to see such a pod. The container did not restart in either run.

The unit tests are recorded separately, [at the end](#unit-tests).

Each run:

1. installs OpenCost from the public Helm chart;
2. creates a pod with one owner reference and scrapes `/metrics` (the control);
3. creates a pod with two references to the same ConfigMap. They have the same UID and differ only in `blockOwnerDeletion`. The run records what the API server stored, scrapes `/metrics`, and scrapes it again after 60 seconds. Each scrape is recorded as its status, its number of lines and the `kube_pod_owner` series of both pods;
4. deletes that pod and scrapes once more.

Full results: [before/result.txt](before/result.txt) and [after/result.txt](after/result.txt). The OpenCost log is next to each in `opencost.log`, and the chart values are in `values.yaml`.

## Versions

| | |
|---|---|
| Chart | `opencost` 2.5.37 from `https://opencost.github.io/opencost-helm-chart` |
| Released image | `ghcr.io/opencost/opencost:1.122.0`, commit `96c67b0` (digest in `before/result.txt`) |
| Fix | the commit at the top of `after/result.txt` |
| Kubernetes | v1.37.0, one kind node, arm64 (`kindest/node` digest in `result.txt`) |
| Tools | kind v0.33.0, Helm v4.3.2, kubectl v1.32.2, Docker 28.3.2, Go 1.27.4, on macOS |

The chart's values are changed in two places: OpenCost collects its own metrics, so there is no Prometheus to install, and the UI is left out.

## Run it yourself

Needs bash, curl, Docker, kind, kubectl, Helm and jq. `after` also needs git and Go. In this folder:

```sh
./reproduce.sh before
./reproduce.sh after
./reproduce.sh clean
```

`after` fetches the fix's commit and builds it. To build something else:

```sh
FIX_REF=<branch, tag or full commit SHA> FIX_REPO=<repository URL> ./reproduce.sh after
FIX_SRC=<directory with the OpenCost source> ./reproduce.sh after
```

`before` and `after` replace the files in their folder. Each takes a few minutes, longer the first time.

The script creates a kind cluster called `opencost-metrics-evidence` (set `CLUSTER` for another name) and writes its kubeconfig next to this folder. It does not use or change `~/.kube/config`. The recorded files call the cluster `kind`. `clean` deletes that cluster, the kubeconfig and the image the script built.

## What this does not show

- The fix also limits `/metrics` to 5 requests at a time and gives each reply 60 seconds to be written. Neither was tried on the cluster. The unit tests cover them.
- No memory was measured.
- `/metrics` was read with `curl`. No Prometheus server scraped it.
- Only the collector data source, without Prometheus or the UI, on one arm64 kind node with one Kubernetes version.
- The fix is built locally from a `develop` source, not by the release pipeline. It is therefore newer than v1.122.0 in more than the fix.

## Unit tests

The fix's new tests, run on the original code and on the fix. Needs git and Go.

| Command | Result | Output |
|---|---|---|
| `./unit-tests/reproduce.sh without-fix` | 14 of 16 tests fail | [without-fix.txt](unit-tests/without-fix.txt) |
| `./unit-tests/reproduce.sh with-fix` | all 17 pass | [with-fix.txt](unit-tests/with-fix.txt) |

"Without the fix" means the fix commit with `podmetrics.go`, `podlabelmetrics.go` and `httpmetricmiddleware.go` in `pkg/metrics` put back to `develop` at `3535a89e`. `develop` has no `handler.go`, so for that run the script puts [stand-in.go.txt](unit-tests/stand-in.go.txt) in its place, which gives the names the tests call and serves `/metrics` with `promhttp.Handler()`, as `develop` does. The two tests that pass there check behavior that must not change. The 17th test covers the new error log's hourly limit. `develop` has no such log, so the test is left out there.
