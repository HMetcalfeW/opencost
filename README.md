# Evidence for opencost/opencost#4519

With the collector data source, OpenCost only finds its own prices on port 9003. This folder shows the bug on v1.122.0 and the fix on the pull request's branch, with OpenCost listening on port 9100.

The test has one pod behind one load balancer that costs $60 an hour, so the load balancer should cost $1 a minute.

| File | What it is |
|---|---|
| `before/`, `after/` | v1.122.0, and the pull request at commit 6534c353, with the port set by `API_PORT`. `result.txt` is the short answer, `allocation.json` the full API response, `published-prices.txt` the prices on `/metrics`, `opencost.log` the full log, `ui.png` the OpenCost UI |
| `before-flag/`, `after-flag/` | The same with the port set by `--port` and no `API_PORT` |
| `unit-tests/` | The new tests without the fix (they fail) and with it (they pass) |
| `reproduce.sh` | Runs the same test again |
| `values.yaml`, `workload.yaml` | The Helm values and the test workload it uses |

The `localhost/opencost` image named in the "after" results is a local build of that commit.

## Run it yourself

```sh
./reproduce.sh before
./reproduce.sh after
./reproduce.sh before flag
./reproduce.sh after flag
./reproduce.sh clean
```

Each run takes about three minutes and writes to `out/`. The script lists what it needs at the top. It was tested on macOS with an arm64 kind cluster and chart 2.5.37.

The load balancer cost depends slightly on timing, because prices are collected every 30 seconds. Expect $1.50 to $2.00 with the fix and $0 without it.

Chart 2.5.37 points the UI at port 9003 whatever `apiPort` says, so the chart's UI cannot show this. To see the UI after a run, start the same UI image on its own. With Docker Desktop, run this and leave it running:

```sh
kubectl --context kind-opencost-demo -n opencost-demo port-forward svc/demo-opencost 9100
```

Then, in a second terminal:

```sh
docker run --rm -p 9090:9090 -e API_SERVER=host.docker.internal -e API_PORT=9100 ghcr.io/opencost/opencost-ui:1.122.0
```

Open http://localhost:9090 and create a report: OpenCost Allocation, Today, Whole window, Total Cost, grouped by Namespace.
