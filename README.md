# Evidence for opencost/opencost#4518

`CUSTOM_COST_QUERY_WINDOW_DAYS` is meant for daily custom cost queries, but it also changes the hourly ones. This folder shows the bug on v1.122.0 and the fix on the pull request's branch.

The test sets `CUSTOM_COST_QUERY_WINDOW_DAYS=14` and adds a stand-in custom cost plugin. OpenCost logs the time window of every request before it calls the plugin, so the plugin never has to work. The errors in the log about the plugin are expected.

| File | What it is |
|---|---|
| `before/`, `after/` | v1.122.0, and the pull request at commit e4448cf8. `result.txt` counts the requests by window length, `opencost.log` is the full log they come from |
| `unit-tests/` | The new tests without the fix (they fail) and with it (they pass) |
| `reproduce.sh` | Runs the same test again |
| `values.yaml`, `plugin.yaml` | The Helm values and the stand-in plugin it uses |

The `localhost/opencost` image named in the "after" results is a local build of that commit.

## Run it yourself

```sh
./reproduce.sh before
./reproduce.sh after
./reproduce.sh clean
```

Each run takes about a minute and writes to `out/`. The script lists what it needs at the top. It was tested on macOS with an arm64 kind cluster and chart 2.5.37.

At startup OpenCost also loads older data in blocks of one hour and one day. That is where the other 1-hour and 24-hour windows come from. Their number depends on the time of day.
