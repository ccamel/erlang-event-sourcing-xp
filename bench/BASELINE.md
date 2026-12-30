# Event Store baseline · 2026-12-30

## Scope and reproduction

[Runbook and metric definitions](./README.md) · [Raw JSON reports](baseline/)

Commit `12c0e031cd4359ec1557f9c5e2f95fef9e22bd23`, OTP 29.0.1 / ERTS
17.0.1 JIT, Darwin 27.0.0 arm64, 8 logical processors, 8 online schedulers,
16 GiB RAM. All six reports record a clean checkout of this commit.
PostgreSQL 17.10 from the pinned Nix packages ran on loopback in its own
`initdb` cluster, UTF-8, C locale, port 56847, with `fsync`, `full_page_writes`
and `synchronous_commit` on. The server shared the machine but its resource
use is not in the BEAM counters. Docker was unavailable; no backend was missing.

Commands in archive order (supply the disposable PostgreSQL test settings as in
the runbook). `gzip -dc bench/baseline/standard.json.gz | jq '.environment'`
reads the metadata without unpacking the other reports.

```sh
just bench-store-all smoke
just bench-store-all standard
BENCH_HISTORY=250 just bench-store all membership
BENCH_REPETITIONS=2 BENCH_OPERATIONS=500 just bench-store ets membership extended
BENCH_REPETITIONS=2 BENCH_OPERATIONS=10 just bench-store mnesia concurrent_append extended
BENCH_REPETITIONS=2 BENCH_OPERATIONS=10 just bench-store ets append extended
```

`smoke` passed 96 cases. `standard` completed 369 verified repetitions of
123 cases. File at eight independent writers was explicitly skipped (limit
four). The remaining files are `history`, `large`, `scale` and `payload`,
respectively. They are separate experiments, not extra standard repetitions.
Unless noted, entries below are rounded medians of the three standard trials.

## Observations

### Sequential publication

Single-stream, 100-byte payload, initially empty. The first latency column is
per successful **call** with one event; rates count **events**, not calls.

| Store | p50 µs, batch 1 | Events/s, 1 | Events/s, 10 | Events/s, 100 | p50 µs, batch 100 |
| --- | ---: | ---: | ---: | ---: | ---: |
| ETS | 7.29 | 119,361 | 425,358 | 488,080 | 205 |
| File | 1,769 | 568 | 2,730 | 3,288 | 22,544 |
| Mnesia | 40.96 | 24,171 | 142,552 | 251,685 | 393 |
| PostgreSQL | 401 | 2,368 | 14,468 | 23,856 | 3,604 |

Every store published more events/s with larger batches, at the cost of
longer calls. For ETS and file most of the measured gain came by ten events.
The number of calls was fixed, **not** the final journal size: 200 batches
per trial, only five on file. File batch 100 thus ends at 500 events versus
five at batch 1. These are not estimates at constant history size.

### Independent writers and tail behavior

Successful one-event publications/s. These are the separate scaling controls,
not the sequential experiment above. No independent writer saw a conflict.

| Store | 1 writer | 2 | 4 | 8 | Speedup at last point | Efficiency at last point | p99 µs, 1 → last |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| ETS | 130,180 | 5,161 | 5,544 | 6,481 | 0.050 | 0.006 | 12 → 156 |
| File | 761 | 657 | 564 | skipped | 0.742 | 0.185 | 1,397 → 10,540 |
| Mnesia | 25,235 | 21,714 | 19,162 | 18,926 | 0.750 | 0.094 | 56 → 8,258 |
| PostgreSQL | 1,619 | 1,818 | 2,339 | 2,319 | 1.432 | 0.179 | 1,769 → 7,602 |

- ETS fell sharply at two writers. At eight, throughput varied from 3,588
  to 7,318/s. The median trial maximum was **234 ms**, despite a p99 of
  156 µs. A few slow calls can dominate a short run without entering p99.
- Mnesia's median call stayed near 39–40 µs while the tail widened. In the
  separate short `scale` probe, all counts through 64 completed. At 64 the
  rate was 5,557/s versus 21,107/s at one, with only ten calls per writer.
  Do not splice these into the 200-call series.
- PostgreSQL's highest median was at four writers, approximately 44% above
  one. Single-writer throughput ranged from 1,240 to 1,632/s; eight writers
  ranged from 2,075 to 2,517/s. Its p99 rose roughly fourfold at eight.
  The other stores peaked at one writer in the standard sweep.

### Same-stream conflicts

Totals across all three trials. One new intent per attempt, no retries.
Conflict latency is separate from publication latency.

| Store | Attempts | Published | Conflicts | Conflict p50 µs |
| --- | ---: | ---: | ---: | ---: |
| ETS | 1,200 | 1,197 | 3 | 91,942 |
| File | 30 | 15 | 15 | 1,376 |
| Mnesia | 1,200 | 1,194 | 6 | 6,291 |
| PostgreSQL | 1,200 | 603 | 597 | 606 |

ETS had one loser per repetition; the conflict median here is the middle of
three calls. Few conflicts did not imply high independent-writer throughput.
Scheduling and the choice to advance to the returned revision instead of
retrying affect these ratios.

### Command membership and history

Median µs per operation, including the separate combined path. Standard
history is 1,000 events (40 commands), except file at 100 (four commands).
The 250-event probe used ten commands for each store.

| Store | First | Last | Uniform | Unknown | Other stream | Negative + append | Uniform at 250 events |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| ETS | 0.54 | 0.46 | 0.42 | 0.46 | 0.38 | 8.06 | 0.34 |
| File | 60.41 | 57.34 | 56.32 | 56.32 | 56.32 | 8,258 | 83.97 |
| Mnesia | 14.08 | 14.34 | 14.34 | 14.59 | 14.59 | 57.34 | 14.34 |
| PostgreSQL | 108.54 | 112.64 | 122.88 | 120.83 | 112.64 | 557 | 102.40 |

At the small standard histories first and last were close compared with the
cost of lookup plus append. The latter grows its journal, so subtracting a
fresh-journal append does not isolate lookup overhead. The separate ETS
`large` probe showed uniform lookup p50 increasing from 0.42 µs at 1,000
events to 1.79 µs at 100,000 and 7.42 µs at 1,000,000. The two middle-size
trials gave 2.43 and 1.15 µs; this is not enough to fit a complexity curve.

### Reconstruction horizons and bounded replay

Idle `head` / `global_head` p50 in µs was 4.74 / 5.89 (ETS), 86.02 / 135.17
(file), 17.41 / 14.08 (Mnesia) and 258 / 121 (PostgreSQL). PostgreSQL stream
head rose to 524 µs with a same-stream writer and 852 µs with two independent
writers; global head was 184 and 139 µs. On ETS each same-stream `head` trial
completed only **one** observation (median 131 ms). One Mnesia same-stream
`head` trial also completed only one observation. These describe stalls, not
well-sampled percentiles. The independent condition changes writer count too.

Full bounded replay in events/s, including consumer work and termination:

| Store | Stream page 10 | Stream 100 | Stream 1,000 | Global 10 | Global 100 | Global 1,000 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| ETS | 756,748 | 1,174,590 | 1,147,483 | 418,289 | 798,563 | 762,179 |
| File | 121,682 | 470,865 | 377,596 | 119,540 | 304,144 | 339,847 |
| Mnesia | 237,653 | 403,857 | 596,604 | 141,957 | 229,482 | 236,745 |
| PostgreSQL | 49,926 | 124,784 | 156,009 | 33,465 | 108,988 | 144,150 |

Going from 10 to 100 helped all measured prefixes. Larger pages did not
uniformly help; file has only 100 events, so both larger limits returned
one data page and one empty page. Page p50 can include the empty call.

With two independent publishers on the same prefilled four-stream fixture,
adding one bounded global reader changed publication as follows:

| Store | Control writes/s | With reader | Control p99 µs | With reader p99 µs |
| --- | ---: | ---: | ---: | ---: |
| ETS | 2,052 | 5,480 | 125 | 63 |
| File | 123 | 122 | 17,216 | 16,729 |
| Mnesia | 15,345 | 15,258 | 188 | 193 |
| PostgreSQL | 2,589 | 944 | 1,343 | 4,063 |

The reader overlapped at least 99% of each writer span. ETS throughput was
higher with the reader in this run, while the median maximum fell from 185 to
65 ms. These short trials do not isolate a causal reader effect. The file case
has only ten attempted writes per repetition.

## Interpretation and open questions

The evidence supports batching for **event throughput** in these bursts and
shows contention even without shared stream revisions. It does not price the
ordering guarantee alone. The stores serialize publication differently; lock
waits, scheduling, validation, persistence, connection borrowing and fixture
growth were not isolated. ETS and Mnesia are volatile, file replaces a text
journal without a power-loss guarantee, and PostgreSQL includes a database
round trip and commit. These numbers are not a durability-adjusted ranking.

No full extended profile was run. Beyond the three targeted probes, large
histories, larger payloads, 16–64 writers and larger replay ranges remain
unmeasured. The short ETS `payload` run exercised all payload sizes but does
not establish a payload trend. No cold-cache controls, remote server, server
resource tracing, failure injection or sustained open-loop load were measured.

Next experiments: repeat with longer matched writer windows and randomized
case order; record wait locations independently of the timing run; vary
initial command density at fixed event count; compare equal final journal
sizes as well as equal call counts. Measure server-side waits and I/O before
attributing PostgreSQL's plateau to a mechanism. Examine per-worker progress
alongside p99 to distinguish occasional stalls from consistently slower calls.
