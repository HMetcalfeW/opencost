# Redirects and error replies from scrape targets: test results

The new tests from the `fix/collector-scrape-redirects` branch, run on the original code and on the fix.

| The target answers with | Without the fix | With the fix |
|---|---|---|
| A redirect to another server | it is followed | an error, and the other server gets no request |
| A redirect to another path on the same server | it is followed | an error |
| Status 101, 300, 404, 500 or 503 | the body is read as metrics | an error with the status number |
| A 17 KiB `Location` header that can't be parsed | a 35 KB error that quotes it | an error of at most 512 bytes that does not quote it |
| Status 200, 204 or 299, or 8 KiB of headers | accepted | accepted |
| All nine tests | 7 fail | all pass |
| Full output | [without-fix.txt](unit-tests/without-fix.txt) | [with-fix.txt](unit-tests/with-fix.txt) |

"Without the fix" means the fix commit with `modules/collector-source/pkg/scrape/target/urltarget.go` put back to `develop` at `3535a89e`.

To run it yourself (needs git and Go):

```sh
./unit-tests/reproduce.sh without-fix
./unit-tests/reproduce.sh with-fix
```

The replies come from local test servers. The tests were not run against a real DCGM exporter or network-costs pod.
