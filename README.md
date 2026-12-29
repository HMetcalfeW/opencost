# Time limit for MCP queries: before and after

`MCP_QUERY_TIMEOUT_SECONDS` should limit how long an MCP query runs. In OpenCost v1.122.0 it does not stop allocation or efficiency queries. This folder shows that on a running OpenCost, and the same steps on the `fix/mcp-query-timeout` branch at commit 0411229b.

## Live test

OpenCost runs in a kind cluster (public Helm chart 2.5.37, which turns the MCP server on) with `MCP_QUERY_TIMEOUT_SECONDS=10`. It reads from Prometheus v3.5.0 through a small proxy that can delay every query. The calls are made with curl over MCP's HTTP transport.

| Call | Delay per Prometheus query | v1.122.0 | This pull request |
|---|---|---|---|
| Allocation, 10 minutes, one step | none | data in about 1 s | data in about 1 s |
| Allocation, 1 hour in 12 steps | 0.5 s | data after 85 s, all 12 steps | error after 14 s, 2 steps |
| Efficiency, 24 hours in 24 steps (the default step) | 0.5 s | data after 170 s, all 24 steps | error after 14 s, 2 steps |
| Allocation, 10 minutes, one step | 2 s | data after 27 s | data after 27 s |
| Allocation, 10 minutes, one step | none | data in about 1 s | data in about 1 s |
| Saved output | | [result.txt](before/result.txt) | [result.txt](after/result.txt) |

The error reads:

> failed to process allocation request: query exceeded the 10s limit set by MCP_QUERY_TIMEOUT_SECONDS: failed to query allocations: allocation query stopped before [...]: context deadline exceeded

The limit is checked between steps, so it is not exact:

- A query with several steps stops at the end of the step that was running when the limit passed: 14 s here, not 10.
- A query with one step, which is what an allocation call without `step` does, runs to the end and returns its data late. The pull request does not change this.

The full replies are saved next to each `result.txt`. Times are whole seconds and vary between runs: in a repeat, the two long queries took 104 s and 178 s on v1.122.0, and 15 s and 14 s with the pull request. The number of steps and the outcomes were the same.

The delaying proxy is a stand-in for a slow Prometheus. It does not change any reply. OpenCost, its MCP server, Prometheus and the cluster are real. OpenCost's query resolution is 1 minute, not the chart's 5 ([values.yaml](values.yaml)). Prometheus had only a few minutes of data, so most of the 1 hour and 24 hour windows are empty.

### Run it yourself

Needs Docker, kind, kubectl, helm, jq and curl, and for `after` also git and Go.

```sh
./reproduce.sh before
./reproduce.sh after
./reproduce.sh clean
```

`before` takes about eight minutes and `after` about four. Both write to `out/`. The `localhost/opencost` image named in the "after" result is a local build of the commit. It also contains the other changes made to `develop` since v1.122.0. `pkg/mcp/server.go` in v1.122.0 differs by one line from the `develop` commit the branch starts from (3535a89e): the value reported as `pvByteHours` in allocation replies. It has no part in the time limit.

### Not tested

- An MCP client other than curl, and the stdio transport.
- Asset cost and cloud cost queries. The pull request does not stop an asset query that runs past the limit, and cloud cost is not set up here.
- A Prometheus that is slow by itself.

## Unit tests

The new tests from the `fix/mcp-query-timeout` branch, run on the original code and on the fix. The cost model is a fake, and the limit is set to 1 second. Where the original code never ends a query, the fake gives up after 10 seconds.

| | Without the fix | With the fix |
|---|---|---|
| An allocation or efficiency query that runs past the limit | not stopped | stopped after 1 second; the error names `MCP_QUERY_TIMEOUT_SECONDS` |
| A cloud cost query that runs past the limit | stopped after 1 second; the error does not name the setting | stopped after 1 second; the error names it |
| A result that arrives after the limit from work that could not be stopped | the limit never applies to allocation and efficiency queries | returned |
| An unrelated error that arrives after the limit | the limit never applies | passed on without naming the setting |
| Queries that finish in time | same data | same data |
| The caller cancels, or its own deadline passes | reported as such | reported as such |
| All 5 tests | 3 fail | all pass |
| Full output | [without-fix.txt](unit-tests/without-fix.txt) | [with-fix.txt](unit-tests/with-fix.txt) |

"Without the fix" means the fix commit with `pkg/mcp/server.go` put back to `develop` at `3535a89e`, plus [stand-in.patch](unit-tests/stand-in.patch). The patch only turns the cost model field into an interface, so that the tests can replace it. The 2 tests that pass on both sides check behavior that must not change.

To run them (needs git and Go; the run without the fix takes about a minute):

```sh
./unit-tests/reproduce.sh without-fix
./unit-tests/reproduce.sh with-fix
```

These tests use a fake cost model. The live test above is the one that uses the real cost model and Prometheus.
