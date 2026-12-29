# Memory of OpenCost's MCP server as clients connect

This shows on a kind cluster how much memory OpenCost's MCP server still holds after clients have connected, first with the released image and then with an image built from the fix, the branch `fix/mcp-stateless-sessions` of `https://github.com/HMetcalfeW/opencost.git`.

2,400 clients connect and never end their session. Three minutes after the last request:

| | Released v1.122.0 | Fix |
|---|---|---|
| Heap in use, start and end | 33.5 MiB, 94.3 MiB | 35.4 MiB, 33.3 MiB |
| Container working set, start and end | 61.3 MiB, 130.6 MiB | 62.1 MiB, 65.8 MiB |
| Goroutines, start and end | 119, 2,519 | 118, 118 |

The unit tests are recorded separately, [at the end](#unit-tests).

The released server keeps a session for every `initialize` request and does not drop it unless the client ends it. The client does not have to log in.

Each run:

1. installs OpenCost from the public Helm chart with the MCP server on (`opencost.mcp.enabled`, port 8081);
2. checks that one normal client works: `initialize`, `tools/list` and one `tools/call`;
3. connects 2,000 clients one after another, each sending one `initialize` request with a short client name, and then 400 more whose name makes the request about 60 KiB. No client ends its session;
4. waits 180 seconds without requests, so that Go has collected garbage on its own at least once, and measures again;
5. repeats the check of one normal client.

Both runs send the same requests.

## Results

Start with `result.txt` in [before/](before/) and [after/](after/). It holds the versions, both client checks, the table of measurements, the growth per client and whether the container restarted. The OpenCost log is next to it in `opencost.log`, and the chart values are in `values.yaml`.

- **Released v1.122.0:** each client leaves one goroutine behind, and heap that depends on the size of its request. The 2,000 clients with short names add 8.3 MiB of heap (4.2 KiB each) and the 400 with 60 KiB names add 51.7 MiB (132.4 KiB each). The heap is still held after the wait.
- **Fix:** the heap stays between 31.1 and 35.4 MiB and the number of goroutines does not change.
- In both runs the normal client works before and after, and the container does not restart.

### Reading the table

| Column | What it is |
|---|---|
| `heap MiB` | Go's `HeapAlloc` right after a forced collection, from `/debug/pprof/heap?gc=1&debug=1`. This is what is still in use, and the most exact figure here. |
| `container MiB` | The working set of the `opencost` container, from the kubelet's `stats/summary` through the API server. This is what counts against the memory limit. |
| `RSS MiB` | The resident set size from the same source. |
| `goroutines` | From `/debug/pprof/goroutine?debug=1`. |

The heap also moves by a few MiB from one reading to the next because of OpenCost's own work, so a small change per client, up or down, means nothing by itself. The container figures move more than the heap: they include memory that Go has freed and not yet returned to the system, and everything else OpenCost does in the meantime. Compare the two runs rather than single lines.

## Versions

| | |
|---|---|
| Chart | `opencost` 2.5.37 from `https://opencost.github.io/opencost-helm-chart` |
| Released image | `ghcr.io/opencost/opencost:1.122.0`, commit `96c67b0` (digest in `before/result.txt`) |
| Fix | the source identified at the top of `after/result.txt` |
| Kubernetes | v1.37.0, one kind node, arm64 (`kindest/node` digest in `result.txt`) |
| Tools | kind v0.33.0, Helm v4.3.2, kubectl v1.32.2, Docker 28.3.2 on macOS |

The chart's values are changed in three places: OpenCost collects its own metrics, so there is no Prometheus to install; the UI is left out; and `PPROF_ENABLED=true` turns on Go's profiling endpoints so that the heap can be read. Probes and resource limits are the chart's defaults.

## Run it yourself

Needs bash, curl, Docker, kind, kubectl, Helm and jq. `after` also needs git and Go. In this folder:

```sh
./reproduce.sh before
./reproduce.sh after
./reproduce.sh clean
```

`after` fetches the fix's commit from `https://github.com/HMetcalfeW/opencost.git` and builds it. To build something else:

```sh
FIX_REF=<branch, tag or full commit SHA> FIX_REPO=<repository URL> ./reproduce.sh after
FIX_SRC=<directory with the OpenCost source> ./reproduce.sh after
```

`before` and `after` replace the files in their folder. The recorded runs took 11 minutes (`before`) and 14 minutes (`after`, which builds the image).

The script creates a kind cluster called `opencost-mcp-evidence` (set `CLUSTER` for another name) and writes its kubeconfig next to this folder. It does not use or change `~/.kube/config`, and it refuses to use a cluster that it did not create. The requests go through `kubectl port-forward`. The recorded files call the cluster `kind`, so the image the script builds, `localhost/opencost-mcp-evidence:fix`, appears in them as `localhost/kind:fix`. `clean` deletes that cluster, the kubeconfig and the image tag the script made.

## What this does not show

- The pod is never filled up to its memory limit, so no out-of-memory kill is shown. The number of clients is fixed and moderate.
- The growth per client depends on what the client sends. Only the two request sizes above were measured, and clients that go on to call tools were not.
- Concurrent requests are not limited by the fix, and none are sent here.
- Only the Go server side is measured: the clients are `curl`. No MCP SDK client or application was run against the cluster, and cancellation and the request body limit were not tried.
- Only the collector data source, without Prometheus or the UI, on one arm64 kind node with one Kubernetes version. No cost values are checked.
- The fix is built locally from a `develop` source, not by the release pipeline. It is therefore newer than v1.122.0 in more than the fix, including the base image in `Dockerfile.cross`.

## Unit tests

The fix's new tests, run on the original code and on the fix. Needs git and Go.

| Command | Result | Output |
|---|---|---|
| `./unit-tests/reproduce.sh without-fix` | 5 of 8 tests fail | [without-fix.txt](unit-tests/without-fix.txt) |
| `./unit-tests/reproduce.sh with-fix` | all 8 pass | [with-fix.txt](unit-tests/with-fix.txt) |
| `./unit-tests/reproduce.sh without-cancellation` | all three cancellation cases fail | [without-cancellation.txt](unit-tests/without-cancellation.txt) |

"Without the fix" means the fix commit with `pkg/cmd/costmodel/costmodel.go` put back to `develop` at `3535a89e`. The last command runs only the cancellation test, on the fix without the line that cancels a call when its HTTP request ends.
