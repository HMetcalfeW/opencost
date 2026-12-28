# Azure price cache: test results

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
