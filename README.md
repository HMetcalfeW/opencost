# Pod and annotation data in two open endpoints: test results

The new tests from the `fix/orphaned-pods-admin-auth` branch, run on the original code and on the fix.

`GET /orphanedPods`:

| Request | Without the fix | With the fix |
|---|---|---|
| No admin token is set on the server (the default) | 200, with the whole pod object | 503 |
| No credential, or one that is not a bearer token | 200, with the whole pod object | 401 |
| Wrong token | 200, with the whole pod object | 403 |
| Right token | 200, with the whole pod object | 200, with the whole pod object |

`GET /costDataModel`, the `annotations` of a running container:

| Settings | Without the fix | With the fix |
|---|---|---|
| Neither setting on (the default) | pod and namespace annotations | none |
| `EMIT_POD_ANNOTATIONS_METRIC=true` | pod and namespace annotations | pod annotations |
| `EMIT_NAMESPACE_ANNOTATIONS_METRIC=true` | pod and namespace annotations | namespace annotations |
| Both `true` | pod and namespace annotations | pod and namespace annotations |

The test also covers a container that only has usage metrics left and an unmounted volume claim. Those have no pod object, so they only ever show namespace annotations.

All four tests fail without the fix and pass with it. Full output: [without-fix.txt](unit-tests/without-fix.txt) and [with-fix.txt](unit-tests/with-fix.txt).

"Without the fix" means the fix commit with `pkg/costmodel/router.go` and `pkg/costmodel/costmodel.go` put back to `develop` at `3535a89e`. One of the four tests, `TestCostDataAnnotations`, calls a function that `develop` does not have. For that run the script adds [stand-in.patch](unit-tests/stand-in.patch), which merges the annotations whatever the settings are, as `develop` does inline. The other three tests run the original code.

To run it yourself (needs git and Go):

```sh
./unit-tests/reproduce.sh without-fix
./unit-tests/reproduce.sh with-fix
```

The tests send requests to OpenCost's own handlers, with a fake cluster cache and data source. They were not run against a cluster or a real Prometheus.
