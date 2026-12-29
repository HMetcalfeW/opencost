# Pricing CSV that can't be read: test results

The CSV tests from the `fix/csv-pricing-read-errors` branch, run on the original code and on the fix.

| | Without the fix | With the fix |
|---|---|---|
| The S3 connection drops part way through the file | the load does not return within 10 seconds | returns an error at once |
| A read fails once inside a malformed last row, then the source gives EOF or more rows | the error is lost, or the source is read again after it | the load ends with the error |
| A refresh finds the file missing, the S3 request fails, or the S3 URI is invalid | the loaded prices are gone | the loaded prices stay in use, and a warning says so |
| A refresh reads an empty or comments-only file | the GPU charge is lost | it is kept |
| The file after a load | left open | closed |
| The location's query string in the log, at startup and for a file with no prices | shown | redacted |
| Malformed rows | skipped | skipped |
| All 18 CSV tests | 12 fail | all pass |
| Full output | [without-fix.txt](unit-tests/without-fix.txt) | [with-fix.txt](unit-tests/with-fix.txt) |

"Without the fix" means the fix commit with `pkg/cloud/provider/csvprovider.go` and `provider.go` put back to `develop` at `3535a89e`. Two tests call a function that `develop` does not have, so for that run the script adds [stand-in.go.txt](unit-tests/stand-in.go.txt), which sets up the CSV parser as `develop` does. The 6 tests that pass on both sides check behavior that must not change. Without the fix, the endless read loop from the interrupted-read tests keeps running and writes to the log during later tests. The output of `TestCSVStartupLogOmitsQueryString`, including whether its `no_query` case fails, can therefore differ between runs. When the loop doesn't interfere, the `presigned_URL` case shows the query string in the log line. The totals, 12 failed and 6 passed, were the same in every repeat.

To run it yourself (needs git and Go):

```sh
./unit-tests/reproduce.sh without-fix
./unit-tests/reproduce.sh with-fix
```

A local test server stands in for S3, and a stand-in source for a file whose read fails once. The tests were not run against a real bucket or a failing disk or network drive.
