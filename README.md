# Pricing CSV that can't be read: test results

The CSV tests from the `fix/csv-pricing-read-errors` branch, run on the original code and on the fix.

| | Without the fix | With the fix |
|---|---|---|
| The S3 connection drops part way through the file | the load does not return within 10 seconds | returns an error at once |
| A refresh finds the file missing, the S3 request fails, or the S3 URI is invalid | the loaded prices are gone | the loaded prices stay in use, and a warning says so |
| A refresh reads an empty or comments-only file | the GPU charge is lost | it is kept |
| The file after a load | left open | closed |
| Malformed rows | skipped | skipped |
| All 14 CSV tests | 9 fail | all pass |
| Full output | [without-fix.txt](unit-tests/without-fix.txt) | [with-fix.txt](unit-tests/with-fix.txt) |

"Without the fix" means the fix commit with `pkg/cloud/provider/csvprovider.go` put back to `develop` at `3535a89e`. The 5 tests that pass on both sides check behavior that must not change.

To run it yourself (needs git and Go):

```sh
./unit-tests/reproduce.sh without-fix
./unit-tests/reproduce.sh with-fix
```

A local test server stands in for S3. The tests were not run against a real bucket.
