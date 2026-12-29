# Evidence for opencost/opencost#4594

On v1.122.0, OpenCost's Azure provider writes to its price cache while holding only a read lock. When requests overlap, OpenCost can stop with a Go `fatal error` about concurrent map access. It also writes a node's GPU count into the cached price, so another node of the same size reports it. The provider counts GPUs only on nodes with the GPU label, so one node's label changes another node's result. This folder shows both on a running OpenCost, and the same steps with the pull request.

## Running OpenCost, before and after

**Azure here is a stand-in.** The prices, the three Azure addresses, the certificates, the credentials and all nodes but one are made up, and no Azure subscription or AKS cluster was used. [What is a stand-in](#what-is-a-stand-in) has the details.

OpenCost from chart 2.5.37 runs in a kind cluster with `CLOUD_PROVIDER=Azure`. The script adds 202 Node objects: 200 of different VM sizes (`Standard_D<n>_v3` costs n/1000 an hour) and two `Standard_NC6s_v3` at 3.06, one labelled `accelerator=nvidia` and one not. Neither reports a GPU to Kubernetes. After a check of prices and GPU counts, eight requests at a time read `/costDataModel`, `/pricingSourceSummary` and `/allNodePricing`, and `POST /refreshPricing` empties the price cache every 3 s. Then the check is repeated.

| | v1.122.0 | With the pull request (7176c2bd) |
|---|---|---|
| Node prices, before and after the load | 202 of 202 right | 202 of 202 right |
| `node_gpu_count` of the node with the GPU label | 1 | 1 |
| `node_gpu_count` of the node without it | **1** | 0 |
| `gpu` on the cached price (`GET /allNodePricing`) | `"1"` | `""` |
| Eight requests at a time, with price refreshes, for up to 120 s | **crashed in 3 of 3 runs**, 3.4 to 3.6 s into the load | ran for 123 s: 2,232 of 2,232 requests answered 200 |
| Pod restarts | 1 | 0 |

The GPU rows do not need requests to overlap, and they came out the same in every run. The crash is a matter of timing.

### Every run

The load is the same for both versions. It stops at the first request whose connection fails, or after 120 s.

| Run | Load stopped | Requests sent | Answered 200 | Outcome |
|---|---|---|---|---|
| v1.122.0, run 1 | connection failed at 3.4 s | 1,439 | 1,431 | `concurrent map writes`, container restarted |
| v1.122.0, run 2 | connection failed at 3.4 s | 1,226 | 1,218 | `concurrent map writes`, container restarted |
| v1.122.0, run 3 | connection failed at 3.6 s | 1,502 | 1,494 | `concurrent map writes`, container restarted |
| With the pull request | time limit, 123 s | 2,232 | 2,232 | no restart |

All three crashes were `fatal error: concurrent map writes`, raised in `addPricing`: two requests adding prices at once. Three more runs, made later to check these, all crashed too, 3.4 to 3.8 s into the load: two with the same message, and one with `concurrent map read and map write`, raised in `NodePricing`. In run 3 a log line landed in the middle of the message, so `result-run3.txt` shows that log line after `fatal error:`; the rest of the message is on the next line of `opencost-run3.log`.

Until the first refresh the cache is warm and requests are quick, and each v1.122.0 run crashed just after that refresh. With the pull request the load went through 38 refreshes. After each one every size had to be looked up again, more than 21,000 price lookups in all (see `after/azure-stub.log`), so requests were slower.

In [before/](before/) and [after/](after/), `result.txt` is what the script printed, `opencost.log` is parts of OpenCost's log and `azure-stub.log` shows the first requests of each kind that the stand-in received, then every thousandth. `before/result.txt`, `opencost.log` and `azure-stub.log` are from run 1; the files ending in `-run2` and `-run3` are from the other two runs. The `localhost/opencost` image in the "after" results is a local build of that commit. The files the pull request changes are the same in v1.122.0 and in its base commit, 3535a89e.

## Run it yourself

```sh
./reproduce.sh before
./reproduce.sh after
./reproduce.sh clean
```

It needs Docker, kind, kubectl, helm, jq and openssl, and for "after" also git and Go. After the first build, "before" takes about 3 to 4 minutes and "after" about 6, mostly the load and the wait for metrics that OpenCost updates once a minute. Output goes to `out/`. Use a cluster that is only for this: the script adds Node objects to it. It was run on macOS with an arm64 kind cluster.

## Would a real cluster get there?

This is from reading the code, not from a test.

- On AKS, node provider IDs start with `azure://`, which selects the same Azure provider.
- `NodePricing` runs for every node in the once-a-minute metrics update and in `GET /costDataModel`.
- It writes to the cache only when a size is not in it: every size if no rate card has been downloaded yet, otherwise the sizes the rate card does not list.
- The crash needs such a write to overlap another request that uses the cache. The load here makes that happen on purpose: the stand-in rate card is empty, so every size is written, and a refresh every 3 s empties the cache so it is written again. A real cluster would hit it far less often.
- The GPU count needs no overlap. It needs two nodes with the same region, VM size, operating system and pricing type, one with the GPU label and one without.

## What is a stand-in

- Azure is [azure-stub.py](azure-stub.py), a small HTTPS server. It answers as `login.microsoftonline.com` (a made-up token), `management.azure.com` (an empty rate card and one region) and `prices.azure.com` (a made-up price for each VM size).
- OpenCost reaches it because the script adds `hostAliases` to its pod, which point those three names at the stand-in.
- The script makes a throwaway certificate authority and server certificate on each run and deletes the keys when it ends. `SSL_CERT_FILE` makes OpenCost trust that authority.
- The tenant ID, client ID, client secret and admin token are made up.
- `CLOUD_PROVIDER=Azure` selects the Azure provider, since the kind node has no Azure provider ID.
- The 202 extra nodes are Node objects with Azure-style labels and no machine behind them. They carry the taints `opencost-demo/fake:NoSchedule` and `opencost-demo/fake:NoExecute` so that no pod is placed on them. The one real node is the kind control plane.
- OpenCost, the chart, the cluster and the Azure provider code are real.

The test gives OpenCost a CPU limit of 2 and 384Mi of memory; see [values.yaml](values.yaml).

## Not tested

A real Azure subscription or AKS cluster, a rate card with prices in it, spot and Windows nodes, the price sheet download for a billing account, nodes that report GPUs to Kubernetes, and the RAM and GPU cost annotations.

## Unit tests

The new tests from the `fix/azure-pricing-lock` branch, run on the original code and on the fix.

| | Without the fix | With the fix |
|---|---|---|
| Lock, GPU count, snapshot and shared config tests | fail | pass |
| Concurrent requests, race detector on | data race reported | pass |
| Concurrent requests, 20 runs, race detector off | crash: `fatal error: concurrent map read and map write` | pass |
| Full output | [without-fix.txt](unit-tests/without-fix.txt) | [with-fix.txt](unit-tests/with-fix.txt) |

"Without the fix" means the fix commit with `pkg/cloud/azure/provider.go` put back to `develop` at `3535a89e`. A few cases pass on both sides. They check that prices, JSON output and empty results stay the same.

To run it yourself (needs git, Go and a C compiler):

```sh
./unit-tests/reproduce.sh without-fix
./unit-tests/reproduce.sh with-fix
```

The crash depends on timing, so a run can fail with a slightly different `concurrent map` message. The script leaves out OpenCost's own log lines.

These are unit tests with a fake Azure price API. They were not run against a real Azure subscription.
