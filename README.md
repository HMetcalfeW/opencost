# Evidence for opencost/opencost#4597

OpenCost can price nodes from a CSV file in S3. On v1.122.0, if the connection drops part way through the file, the read never ends: one CPU-bound loop logs `unexpected EOF` for as long as the process runs, and no new prices can be loaded. If S3 refuses the request, every custom price is dropped. This folder shows both on a running OpenCost, and the same steps with the pull request.

## Running OpenCost, before and after

OpenCost from chart 2.5.37 in a kind cluster, reading its prices from a stand-in S3. A refresh is asked for with `POST /refreshPricing`, so nobody waits for the 60-minute timer. The test node costs 0.50 an hour in the first file and 0.70 in the new one.

| Step | v1.122.0 | With the pull request (e1991fd8) |
|---|---|---|
| Startup | price 0.50 | price 0.50 |
| S3 answers 404, then a refresh | reports `HTTP 200`; the price list is empty and the node gets default rates | reports `HTTP 500` with `NoSuchKey`; the price stays 0.50 |
| The same file is readable again | price 0.50 | price 0.50 |
| The connection drops part way through the new file | no reply to the refresh; 70 s later, 499m CPU (limit 500m) and the error is still being logged; `/costDataModel` does not answer | reports `HTTP 500` with `unexpected EOF`; the price stays 0.50; 2m CPU; `/costDataModel` answers |
| The new file can be read whole | no reply; the price is still 0.50 and CPU is still close to the limit | price 0.70 |
| Pod restarts | 0: the health check passes, so Kubernetes does not restart it | 0 |

The "price list" is `GET /pricingSourceSummary`. The node price is read from `GET /costDataModel`, which works it out during the request, and from `node_total_hourly_cost` on `GET /metrics`, which OpenCost updates once a minute.

In [before/](before/) and [after/](after/), `result.txt` is what the script printed, `opencost.log` is OpenCost's log and `s3-stub.log` shows what the stand-in sent. The log on v1.122.0 grows by many thousands of lines a second, so `before/opencost.log` is put together from three parts, with runs of the same line counted instead of repeated. The `localhost/opencost` image in the "after" results is a local build of that commit. The files the pull request changes are the same in v1.122.0 and in its base commit, 3535a89e.

## Run it yourself

```sh
./reproduce.sh before
./reproduce.sh after
./reproduce.sh clean
```

Each run takes about five minutes, after the first build, and writes to `out/`. CPU figures and log-line counts vary between runs. The script lists what it needs at the top. It was run on macOS with an arm64 kind cluster.

## What is a stand-in

- S3 is [s3-stub.py](s3-stub.py), a small HTTP server. For the dropped connection it announces the whole file, sends about half of it and closes. OpenCost reaches it over plain HTTP through `CSV_ENDPOINT`.
- The AWS credentials and the admin token are made up. The prices and the two `example-node` rows are test data.
- OpenCost, the chart, the cluster and the AWS SDK that reads the file are real.

The test limits OpenCost to 500m CPU and 384Mi of memory; see [values.yaml](values.yaml).

## Not tested

A real S3 bucket, HTTPS to S3, the 60-minute timer, a local CSV file, a restart while the file can't be read, a connection that stalls without closing, and query strings in the CSV location.

## Unit tests

The CSV tests from the branch, run on the original code and on the fix.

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
