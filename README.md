# Evidence for opencost/opencost#4601: limits on replies from DCGM and network-costs targets

With the collector data source on, OpenCost picks DCGM exporter and network-costs targets by pod label and reads whatever those pods send. On v1.122.0, a reply that never ends or breaks off part way gets OpenCost OOMKilled, and one negative value in a network counter inflates the cost it reports. This folder shows that on a running OpenCost, and the same steps with the pull request's branch.

## On a running OpenCost

Stand-in pods carry the network-costs labels. OpenCost scrapes every 10 seconds and is limited to 384 MiB of memory and half a CPU. The chart's default is 1 GiB and no CPU limit. In both versions, OpenCost used 61 to 102 MiB before a broken target was added. Each broken reply is left in place for 60 seconds, starting from a new OpenCost pod.

| What a target sends | v1.122.0 | With the fix |
|---|---|---|
| A normal reply of 311 KB | accepted | accepted |
| -1 for one counter in every third reply | the pod's cost is about twice what it should be | those replies are discarded and logged; the cost is close to right, and can read low (see below) |
| A reply that breaks off part way | OOMKilled, restarted again and again | refused and logged; no restarts, 86 MiB at most in this run |
| A reply that never ends | OOMKilled, restarted again and again | refused and logged; no restarts, 107 MiB at most in this run |

On v1.122.0 nothing in the log says why OpenCost was killed. Once memory started to rise, it reached the limit in under 15 seconds. During those 60 seconds the normal target was scraped 3 or 4 times instead of 6, and at the end OpenCost was restarting and `/allocation` did not answer.

With the fix, memory still rises above where it started. With the endless reply, up to 4 MiB of it is parsed each time, and memory levelled off after about 40 seconds. With the cut-off reply it was still rising slowly after 60 seconds, so that case was also measured for five minutes, next to an OpenCost with only the normal target. Both rose the same way and levelled off: 84 MiB at most with 27 cut-off replies, and 86 MiB with none. Longer runs were not measured.

In the first test both pods had the same traffic, so their costs should match. How far off v1.122.0 is depends on the made-up numbers in the stand-in.

With the fix, a reply with a negative value is discarded whole, including its good counters, and the next good reply catches up. So the cost of that pod can read up to about two 10-second steps low: one if the latest reply was discarded, and one if the first was, because counting then starts later. A target that sends a negative value every time is never collected.

Restart counts, memory and dollar amounts vary between runs. A repeat gave 2 and 3 restarts on v1.122.0, and at most 81 and 112 MiB with the fix.

| File | What it is |
|---|---|
| `before/`, `after/` | v1.122.0, and the pull request's branch at commit 07734039. `result.txt` is the summary. `opencost-*.log` are the OpenCost logs for the three parts; the last two follow the container that was running when the broken stand-in was added. `memory-*.txt` is the OpenCost container's memory, read from its cgroup on the node twice a second, so the last reading before a kill can be below the limit. `memory-5min-*.txt` are the five-minute runs, which `reproduce.sh` does not do. `allocation*.json` is what `/allocation` returned for the two workload pods, or `null` where it did not answer |
| `reproduce.sh` | Runs the same test again |
| `values.yaml` | The Helm values |
| `stand-ins.yaml`, `cut-off.yaml`, `endless.yaml`, `server.py` | The stand-in pods |

Run it yourself (needs Docker, kind, kubectl, helm, jq, git and Go):

```sh
./reproduce.sh before
./reproduce.sh after
./reproduce.sh clean
```

Each run writes to `out/` and takes about five minutes. It was tested on macOS with an arm64 kind cluster and chart 2.5.37.

**Real:** OpenCost, the Helm chart, the Kubernetes pod discovery and the `/allocation` API. **Stand-ins:** the network-costs pods are one small Python script with a 64 MiB memory limit, and the traffic numbers are made up. The two workload pods do nothing. The broken stand-ins are removed at the end of each run.

The log line about `localhost:9003` is OpenCost scraping itself before its own API is up.

**Not tested here:** a real network-costs pod or DCGM exporter, or how large their replies are; targets with the DCGM labels, including dropping single samples; NaN and infinite values; a large reply just under 4 MiB; several broken targets at once; an amd64 cluster.

## Unit tests

The new tests from the `fix/collector-reply-limits` branch, run on the original code and on the fix. Most tests set a small limit so that they run quickly; the limit in use is 4 MiB.

| The target sends | Without the fix | With the fix |
|---|---|---|
| A reply over the limit | its samples are kept, with no error | the whole reply is discarded, with an error |
| A reply that never ends | read until the test stops it, after 1,228,800 bytes | reading stops at 1,025 bytes, one more than the test's limit |
| A reply that breaks off part way | read again until the test stops it, at 301 reads, collecting an error each time | discarded after fewer than 10 reads, with the read error |
| A network-costs reply with a negative, NaN or infinite value | all its samples are kept, with no error | that target's whole reply is discarded, with an error |
| A DCGM reply with such values | they are kept | only those samples are dropped |
| One NaN in the second of three network-costs scrapes, where the pod's true increase is 6 | the increase comes out as 0 | the increase is 6 |
| Replies within the limit, invalid values in other metrics, and a scraper without limits | accepted | accepted |
| All 12 tests | 9 fail | all pass |
| Full output | [without-fix.txt](unit-tests/without-fix.txt) | [with-fix.txt](unit-tests/with-fix.txt) |

"Without the fix" means the fix commit with `targetscraper.go`, `network.go` and `dcgm.go` in `modules/collector-source/pkg/scrape` put back to `develop` at `3535a89e`. The tests refer to names that don't exist there, so the script then applies [names-only.patch](unit-tests/names-only.patch). It adds two fields and their constants and sets the fields, but nothing reads them, so scraping works as it does on `develop`.

To run it yourself (needs git and Go):

```sh
./unit-tests/reproduce.sh without-fix
./unit-tests/reproduce.sh with-fix
```

In these tests the replies come from the tests themselves and from a local test server.
