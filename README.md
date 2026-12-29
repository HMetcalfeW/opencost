# Evidence for opencost/opencost#4602

Two read endpoints returned more than a default install otherwise publishes. `/orphanedPods` served whole cached pod objects (labels, annotations, volumes, pod IP) without a token, and `/costDataModel` returned pod and namespace annotations although the settings that publish annotations are off by default. This folder shows both on a running OpenCost 1.122.0, and the change on the pull request's branch.

## On a running cluster

OpenCost installed with Helm chart 2.5.37 on kind. The demo pod has no controller, so `/orphanedPods` lists it. It and its namespace carry made-up labels and annotations.

`GET /orphanedPods`:

| Request | Before: 1.122.0 | After: commit 2f9d2c53 |
|---|---|---|
| No admin token set on the server (the default) | 200, the pod's cached object | 503 |
| Token set, no credential | 200, the pod's cached object | 401 |
| Token set, `Basic` credential | 200, the pod's cached object | 401 |
| Token set, wrong token | 200, the pod's cached object | 403 |
| Token set, right token | 200, the pod's cached object | 200, the pod's cached object |

`GET /costDataModel`, the `annotations` of the demo pod, asked without a token:

| Settings | Before | After |
|---|---|---|
| Neither (the default) | pod and namespace | none, in any of the 11 entries |
| Both `true` | pod and namespace | pod and namespace |
| Only `EMIT_POD_ANNOTATIONS_METRIC` | pod and namespace | pod |
| Only `EMIT_NAMESPACE_ANNOTATIONS_METRIC` | pod and namespace | namespace |

The pod's labels are in the reply in every case. Where the pod and the namespace use the same annotation key (`contact`), the pod's value wins.

The settings were made with the chart's values: `opencost.exporter.adminToken.enabled` and `.value`, and `emitPodAnnotations` and `emitNamespaceAnnotations` under `opencost.metrics.kubeStateMetrics`. With a setting on, its metric (`kube_pod_annotations` or `kube_namespace_annotations`) also appears on `/metrics`.

| File | What it is |
|---|---|
| `before/result.txt`, `after/result.txt` | What was run and what came back |
| `before/`, `after/` `*-orphanedPods.txt` | Status, headers and reply for each credential, cut down to the demo pod |
| `before/`, `after/` `*-costDataModel.json` | The demo pod's entry in the reply |
| `before/opencost.log`, `after/opencost.log` | OpenCost's log for each of the four configurations. The first scrape errors are the collector asking before OpenCost is listening |
| `reproduce.sh`, `values.yaml`, `demo-pod.yaml` | Runs it again |

### Run it yourself

```sh
./reproduce.sh before
./reproduce.sh after
./reproduce.sh clean
```

The script lists what it needs at the top. It writes to `out/`. It was run on macOS with an arm64 kind cluster. The pod IP, the suffix of the `kube-api-access` volume and the ID of the "after" image differ between runs.

### What is what

- OpenCost and the chart are the real ones. There is no stand-in for either.
- The demo pod, its namespace, their labels and annotations and the token are made up.
- The chart is set to use OpenCost's collector data source instead of a Prometheus.
- "Before" is the released image `ghcr.io/opencost/opencost:1.122.0`. The code this pull request changes is the same there as at its base, `3535a89e`.
- "After" is built from the branch. It also has the other changes on `develop` since 1.122.0, and the branch's `Dockerfile.cross` uses a different base image from the release.

### Not tested on the cluster

- A Prometheus data source, and annotations in `/allocation`.
- A token from `adminToken.existingSecret`.
- The `/costDataModel` entries for containers that only have usage metrics and for unmounted volume claims. The unit tests cover them.

## Unit tests

The new tests from the `fix/orphaned-pods-admin-auth` branch, run on the original code and on the fix. All four fail without the fix and pass with it. Full output: [without-fix.txt](unit-tests/without-fix.txt) and [with-fix.txt](unit-tests/with-fix.txt).

"Without the fix" means the fix commit with `pkg/costmodel/router.go` and `pkg/costmodel/costmodel.go` put back to `develop` at `3535a89e`. One of the four tests, `TestCostDataAnnotations`, calls a function that `develop` does not have. For that run the script adds [stand-in.patch](unit-tests/stand-in.patch), which merges the annotations whatever the settings are, as `develop` does inline. The other three tests run the original code.

To run it yourself (needs git and Go):

```sh
./unit-tests/reproduce.sh without-fix
./unit-tests/reproduce.sh with-fix
```

The tests send requests to OpenCost's own handlers, with a fake cluster cache and data source.
