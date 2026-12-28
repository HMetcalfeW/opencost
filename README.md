# Malformed Prometheus replies: test results

The new tests from the `fix/prometheus-malformed-response` branch, run on the original code and on the fix.

| | Without the fix | With the fix |
|---|---|---|
| 32 reply shapes, valid and malformed | 14 fail, 11 of them with a panic | all pass |
| Range series with no samples, read as uptime | panic | pass |
| One malformed reply to a real query, in its own process | the process exits: `panic: interface conversion: interface {} is float64, not string` | the query returns an error and the process carries on |
| Full output | [without-fix.txt](unit-tests/without-fix.txt) | [with-fix.txt](unit-tests/with-fix.txt) |

"Without the fix" means the fix commit with `modules/prometheus-source/pkg/prom/result.go` put back to `develop` at `3535a89e`. The 18 cases that pass on both sides check replies that were already handled correctly.

To run it yourself (needs git and Go):

```sh
./unit-tests/reproduce.sh without-fix
./unit-tests/reproduce.sh with-fix
```

The replies come from a local test server. The tests were not run against a live Prometheus.
