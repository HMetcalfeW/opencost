# OpenCost with one permission missing from its ClusterRole

This shows what happens on a kind cluster when OpenCost's ClusterRole does not grant `resourcequotas`, first with the released image and then with an image built from the fix.

Each run:

1. installs OpenCost with the chart's full ClusterRole and checks that the pod becomes Ready and the API answers (the control);
2. removes `resourcequotas` from the ClusterRole and replaces the pod;
3. watches the new pod: 270 seconds for the released image, 420 seconds for the fix, to see more than one restart.

[unit-tests/](unit-tests/) is separate: it runs the pull request's new Go tests with and without the fix, and needs only git and Go.

## Results

Start with `result.txt` in [before/](before/) and [after/](after/). It holds the versions, the control, the change to the role, the pod status over time, each container termination with its exit code, reason and what ended it, the log lines and the pod events. The full logs and `kubectl describe pod` output are next to it.

- **Released v1.122.0:** the pod never becomes Ready and the API never answers. OpenCost does not say what it is waiting for and does not exit; the errors in its log come from client-go. The chart's startup probe fails, so the kubelet ends the container and starts it again. OpenCost does not stop when asked to here, so it is killed when the grace period ends (exit code 137).
- **Fix:** OpenCost logs a warning that names `resourcequotas` 30 seconds after each start. When it is not cut short, it exits by itself after 2 minutes with a message naming the missing access. The pod still never becomes Ready, because the permission is still missing.

| Container | Ran for | Warnings | Ended by | Exit message |
|---|---|---|---|---|
| Released v1.122.0, 1 | 190 s | none | startup probe, exit code 137 | none |
| Fix, 1 | 121 s | at 30, 60 and 90 s | OpenCost, exit code 1 | names `resourcequotas` |
| Fix, 2 | 78 s | at 30 and 60 s | startup probe, exit code 137 | none |
| Fix, 3 | 121 s | at 30, 60 and 90 s | OpenCost, exit code 1 | names `resourcequotas` |
| Fix, 4 | 74 s | at 30 and 60 s | startup probe, exit code 137 | none |

The fix does not change how OpenCost reacts to being asked to stop: containers 2 and 4 were also killed at the end of the grace period.

### Reading the terminations

Look at what ended each container, not only the first one. The kubelet keeps a startup probe's failure count when a container exits by itself, and resets it only after the probe has restarted the container ([`worker.go`](https://github.com/kubernetes/kubernetes/blob/v1.37.0/pkg/kubelet/prober/worker.go)). So a container that follows one which exited on its own gets less than the full time before the probe ends it. That is why only every second container of the fix reached the exit message here.

## Versions

| | |
|---|---|
| Chart | `opencost` 2.5.37 from `https://opencost.github.io/opencost-helm-chart` |
| Released image | `ghcr.io/opencost/opencost:1.122.0`, commit `96c67b0` (digest in `before/result.txt`) |
| Fix | commit `ca71879d41dcc4b17cd96d07c35632f4d00c1273`, on `develop` at `3535a89e` |
| Kubernetes | v1.37.0, one kind node, arm64 (`kindest/node` digest in `result.txt`) |
| Tools | kind v0.33.0, Helm v4.3.2, kubectl v1.32.2, Docker 28.3.2, Go 1.27.4, on macOS |

The chart's values are changed in two places: OpenCost collects its own metrics, so there is no Prometheus to install, and the UI is left out. Probes and resource limits are the chart's defaults. The values are in `values.yaml`.

## Run it yourself

Needs bash, Docker, kind, kubectl, Helm and jq. `after` also needs git and Go.

```sh
./reproduce.sh before
OBSERVE=420 ./reproduce.sh after
./reproduce.sh clean
```

`after` fetches the fix commit from `https://github.com/HMetcalfeW/opencost.git` and builds it. To build something else:

```sh
FIX_REF=<branch, tag or full commit SHA> FIX_REPO=<repository URL> ./reproduce.sh after
FIX_SRC=<directory with the OpenCost source> ./reproduce.sh after
```

`before` and `after` replace the files in their folder. Each takes several minutes, longer the first time.

The script creates a kind cluster called `opencost-rbac-evidence` (set `CLUSTER` for another name) and writes its kubeconfig next to this folder. It does not use or change `~/.kube/config`. The recorded files call the cluster `kind`. `clean` deletes that cluster, the kubeconfig and the image the script built.

## What this does not show

- Only `resourcequotas` was removed. Other resources, a role that grants `list` but not `watch`, and rejected credentials were not tried.
- The permission is never given back, so recovery while the pod is running is not shown.
- Only the collector data source, without Prometheus or the UI, on one arm64 kind node with one Kubernetes version.
- The fix is built locally from a `develop` source, not by the release pipeline. It is therefore newer than v1.122.0 in more than the fix, including the base image in `Dockerfile.cross`. At `develop` commit `3535a89e`, `pkg/clustercache` and `go.mod` were the same as in v1.122.0.
- A few minutes of restarts only, not the longer back-off that follows.
- The API check for the pod with the missing permission is `/healthz`. No cost values are checked.
