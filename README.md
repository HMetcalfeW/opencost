# Limits on replies from DCGM and network-costs targets: test results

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

The replies come from the tests themselves and from a local test server. The tests were not run against a real DCGM exporter or network-costs pod.
