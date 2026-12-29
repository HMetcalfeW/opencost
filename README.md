# Time limit for MCP queries: test results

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

To run it yourself (needs git and Go; the run without the fix takes about a minute):

```sh
./unit-tests/reproduce.sh without-fix
./unit-tests/reproduce.sh with-fix
```

Not tested: a real cost model, Prometheus, or a live MCP client.
