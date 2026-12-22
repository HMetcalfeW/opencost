# Evidence for opencost/opencost#4517

OpenCost charges a load balancer twice when no running pod is behind it. This folder shows the bug on v1.122.0 and the fix on the pull request's branch.

The test has two load balancers at the same price, $60 an hour. `web` has a running pod. `old-web` has been scaled to zero. Each should cost $1 a minute.

| File | What it is |
|---|---|
| `before/`, `after/` | v1.122.0, and the pull request at commit 72799a7b. `result.txt` is the short answer, `allocation.json` the full API response, `ui.png` the OpenCost UI at that moment |
| `unit-tests/` | The new tests without the fix (they fail) and with it (they pass) |
| `reproduce.sh` | Runs the same test again |
| `values.yaml`, `workload.yaml` | The Helm values and the test workload it uses |

The `localhost/opencost` image named in the "after" results is a local build of that commit.

## Run it yourself

```sh
./reproduce.sh before
./reproduce.sh after
./reproduce.sh clean
```

Each run takes about three minutes and writes to `out/`. The script lists what it needs at the top. It was tested on macOS with an arm64 kind cluster and chart 2.5.37.

To see the UI after a run:

```sh
kubectl --context kind-opencost-demo -n opencost-demo port-forward svc/demo-opencost 9090
```

Open http://localhost:9090 and create a report: OpenCost Allocation, Today, Whole window, Total Cost, grouped by Service. OpenCost puts the cost of `old-web` in the `__unmounted__` row, because no pod uses it.
