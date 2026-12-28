# Warnings in Prometheus replies: test results

The new tests from the `fix/prometheus-warnings` branch, run on the original code and on the fix.

| | Without the fix | With the fix |
|---|---|---|
| 19 replies through the instant and range query methods | 11 fail: the warnings are missing | all pass |
| 20 queries whose reply carries a warning | nothing is logged | 5 warning lines, then no more |
| Startup check, when the `up` reply carries Thanos's `No StoreAPIs matched for this query` warning | pass | pass |
| All six top-level tests | 5 fail | all pass |
| Full output | [without-fix.txt](unit-tests/without-fix.txt) | [with-fix.txt](unit-tests/with-fix.txt) |

"Without the fix" means the fix commit with `modules/prometheus-source/pkg/prom/query.go` put back to `develop` at `3535a89e`. The 8 replies that pass on both sides carry no usable warning (no `warnings` key, an empty list, `null`, or not a list).

To run it yourself (needs git and Go):

```sh
./unit-tests/reproduce.sh without-fix
./unit-tests/reproduce.sh with-fix
```

## The real Prometheus reply

Most replies in the tests are written by hand. One, [prometheus-reply.json](prometheus-reply.json), was saved from Prometheus 3.5.0, which warns about the query `quantile(9, up)`. To get it yourself (needs Docker):

```sh
docker run -d --name prometheus-warning -p 127.0.0.1:19090:9090 prom/prometheus:v3.5.0
# wait about 30 seconds, until Prometheus has scraped itself
curl -s -X POST 'http://127.0.0.1:19090/api/v1/query?query=quantile%289%2C%20up%29'
docker rm -f -v prometheus-warning
```

The tests use a local test server. They were not run against a live Thanos.
