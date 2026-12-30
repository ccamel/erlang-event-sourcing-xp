# Event Store benchmarks

[Initial measurements and raw data](BASELINE.md) · [Experiment definitions](bench_plan.erl)

From the repository root, use `nix develop` (OTP 29, rebar3 and just).
Each recipe compiles `rebar3 as bench compile` and starts a standalone VM.
No benchmark tool installation, release, kernel, host configuration or running
aggregate is needed. Only the `bench` profile compiles these modules.

```sh
just bench-list
just bench-store ets                  # all scenarios, standard
just bench-store file
just bench-store mnesia
just bench-store postgres
just bench-store ets append
just bench-store ets concurrent_append
just bench-store ets contended_append
just bench-store ets membership
just bench-store ets horizons
just bench-store ets replay
just bench-store ets global_replay
just bench-store ets all smoke
just bench-store postgres all extended
just bench-store-all                  # standard, sequential backends
just bench-store-all smoke
just bench-store-all extended
```

Syntax: `just bench-store BACKEND [SCENARIO [PROFILE]]`. `all` selects every
backend or scenario. Start with `smoke`. A failed operation or verification
invalidates the case, stops its repetitions and returns nonzero after the
report is written. Unavailable PostgreSQL also returns nonzero; subsequent
PostgreSQL cases are marked skipped. A documented workload limit is a skip,
not a passing measurement or process failure. Invalid selectors or numeric
settings are errors. There are no performance pass/fail thresholds.

## Storage and isolation

- ETS uses fresh application-owned volatile tables. Mnesia uses a fresh
  directory, RAM schema and single-node `ram_copies`. Neither tests disk durability.
- File uses an exclusive directory under `TMPDIR` (default `/tmp`). The owner
  checks the log on reads and verifies a whole replacement on publication.
  Atomic rename here is not a power-loss guarantee. Do not compare a file
  result to a different history size or operation budget as if they matched.
- PostgreSQL needs a **disposable** PostgreSQL 17 service and a login with
  `CREATEDB` and permission to terminate its own sessions. The connection
  settings match the conformance tests: `ES_POSTGRES_TEST_HOST` (`127.0.0.1`),
  `ES_POSTGRES_TEST_PORT` (`5432`), `ES_POSTGRES_TEST_DATABASE` (administrative
  connection), `ES_POSTGRES_TEST_USERNAME` and `ES_POSTGRES_TEST_PASSWORD`
  (last three default to `es_xp`). Supply credentials through the environment,
  not arguments. No `ES_POSTGRES_TEST=true` switch is required for benchmarking.
  Only a successful `CREATE DATABASE es_bench_<random> TEMPLATE template0`
  authorizes opening that database and dropping it afterwards. The adapter
  never opens the administrative database as a journal. Pool limit: four.

For example, with a disposable service on port 55432 and credentials already set:

```sh
ES_POSTGRES_TEST_PORT=55432 ES_POSTGRES_TEST_DATABASE=postgres just bench-store postgres all smoke
```

Run in the dedicated VM only. Normal returns and exceptions stop stores and
remove fixtures. A hard kill or lost admin connection can leave a temporary
`es_bench_` directory or database; check ownership before manual removal.

## Workloads

| Scenario | Calls and controls |
| --- | --- |
| `append` | One writer, one stream. Fresh command per batch. Sizes 1/10/100 (smoke 1/10). Starts empty unless specified. |
| `concurrent_append` | One stream per writer; 1/2 in smoke, 1/2/4/8 standard, through 16/32/64 extended. Any conflict fails. |
| `contended_append` | Two writers start at the same stream revision. **No retries**: a loser uses the returned actual revision for its next fresh command. Every attempt is one logical intent; only accepted batches are productive. Never included in scaling. |
| `membership` | Separate first, last, uniform existing, fresh unknown and uniform known ID on another (absent) stream. `lookup_append` times a negative lookup and successful append together. |
| `horizons` | Separate `head` and `global_head` in idle, same-stream writer and two independent writer conditions. Independent writers avoid the observed stream. No predecessor crash injection. |
| `replay` | Stream prefix, last up to 50 events, middle half and full prefix while a writer continues on that stream. |
| `global_replay` | Interleaved batches across four streams. Full prefix; two independent writers without readers (`control`) and with a replay consumer (`live`). |

Full replay sweeps page limits 10/100/1000 (smoke 10); other replay cases use
100. Each stream scan captures a revision before workers start. Global scans
refresh the head before each pass and intersect with the original prefix, so
repetition cannot grow the workload. Ranges are half-open, with inclusive head
plus one as the upper bound. Resume at the last returned coordinate plus one,
including after gaps. Count the final empty page, not just nonempty pages.

| Profile | Initial events for reads | Attempts/writer | Lookups/reader | Idle passes/reader | Warm-up ms | Repetitions |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| smoke | 60 | 3 | 5 | 1 | 1 | 1 |
| standard | 1,000 | 200 | 500 | 3 | 5 | 3 |
| extended | 1,000 | 500 | 2,000 | 5 | 10 | 5 |
| file standard/extended | 100 | 5 | 50 | 2 | 3 | 3 |

Head trials use the writer budget even when idle. Mixed readers stop after the
last writer or their own writer-sized budget, whichever comes first, finishing
at least one complete operation. This bounds load even if one role starves.
Inspect actual overlap and sample counts: a reader can spend most of its time
waiting for one call. These are finite bursts, not steady-state measurements.

Extended adds one-factor probes: 1 KiB and 10 KiB sequential payloads in
addition to 100 bytes, sequential appends after 1,000 and 100,000 events,
and uniform membership and global replay at 100,000 and 1,000,000 events.
Allow substantial time, disk and RAM. File skips more than four writers,
payloads over 1 KiB or more than 1,000 potential events including all attempted
writes. The JSON contains the exact combination and reason for each skip.

### Overrides

Use integer environment variables. Positive values only, except that `0` is
allowed for warm-up, seed and history (cases needing data skip empty history).
The effective configuration on every JSON case is authoritative.

```sh
BENCH_WRITERS=4 BENCH_OPERATIONS=500 just bench-store ets concurrent_append
BENCH_HISTORY=100000 BENCH_SEED=42 just bench-store mnesia membership
BENCH_PAGE=1000 BENCH_STREAMS=16 BENCH_READERS=2 just bench-store postgres global_replay
BENCH_BATCH=10 BENCH_PAYLOAD=1024 BENCH_WARMUP_MS=20 BENCH_REPETITIONS=5 just bench-store ets append
```

`BENCH_WRITERS` replaces variable writer counts, retaining the one-writer
scaling control. Single-writer and idle definitions stay fixed. `BENCH_READERS`
changes nonzero reader counts; `BENCH_STREAMS` selects global replay cardinality
(at least two, at least one per writer, no more than history). Elsewhere the
scenario determines stream count. `BENCH_OPERATIONS` is per participant and
replaces the applicable count above, including idle replay passes. Batch,
payload, page and history overrides replace their corresponding sweeps.

## Timing and correctness

The harness uses OTP 29's monotonic clock, VM counters, scheduler samples and
JSON encoder. Latencies are recorded in bounded Erlang histograms.

Each repetition warms the selected paths on a separate journal with at most
100 initial events. The warm-up deadline uses monotonic time; in-flight work
finishes, so even a short warm-up can take longer. The measured journal is
then built from scratch. Histories rotate streams every `min(25, max(1,
history div streams))` events, with a final partial batch. Membership is
uniform over **commands**, not events. The default seed is 1729. A seeded
binary is reused as the event payload; this favors binary sharing in memory
and is not a distribution of business data. IDs are deterministic 128-bit
coordinates. No random UUID generator, schema handling or domain call runs
inside a timed store operation.

Workers wait at a ready/go barrier, then issue synchronous calls as fast as
replies permit. This **closed loop** has no scheduled arrivals, artificial
sleeps or retries by the harness. It measures completed work, not queueing for
an independent arrival stream. Stalls suppress subsequent requests, potentially
understating open-loop tail latency. Each worker keeps its own counts, model
and histograms; there is no per-operation message to a collector.

Two monotonic clock reads bracket a call. Individual latencies include call
and scheduling overhead; a combined lookup includes both calls. Elapsed rates
also pay for release skew, envelope construction, ID selection, histogram updates,
reply checks and model bookkeeping. Page latency excludes the consumer;
end-to-end replay includes pagination, global head refresh where applicable,
range/count checks and a rolling 32-bit `phash2` of every item. This checksum
can collide and is not a substitute for the independent exact journal check.
Instrumentation, including scheduler accounting, is not free or subtracted.
The harness is particularly visible for sub-microsecond lookups.

After timing, an independent observer regenerates exact envelopes from fixture
and acknowledged batch descriptions, verifies command uniqueness, membership
(including losers), contiguous sequences, both heads, complete atomic batches,
and global order against the per-stream views. It scans beyond the expected end.
Every measured page must fill its eligible count, be strictly ordered and stay
inside the captured range. Each replay must agree with a fixture fingerprint;
global positions come from a separate preflight read checked against the seed.
This is not a proof of linearizability or crash recovery; retain the shared
conformance and failure-injection tests. Histograms are bounded; fixture and
verification state still grow with commands, attempts and worker count.

## Reading and comparing runs

The terminal prints `JSON: _build/bench/results/<timestamp>.json`. Keep that
file. The report records Git revision and dirty status, UTC start, OS, OTP,
ERTS, VM topology and selected numeric flags, not arbitrary VM arguments,
environment variables, database names or credentials.

- `cases[].config` is the effective workload. `trials[]` contains independent
  raw repetitions. A failed trial is retained, not included in a successful
  summary; later repetitions of that case are not attempted.
- `elapsed_ns` spans release through the last worker. Rates use release to last
  completion for the corresponding role (`write_elapsed_ns`, `read_elapsed_ns`).
  `overlap_ns` intersects role spans; it does not prove simultaneous execution
  inside the backend. `workers` includes individual offsets, reductions and counts.
- `rates` separates attempts, successes, conflicts, duplicates, uncertain
  outcomes and errors by operation. `attempts_s` and `successful_s` count calls
  or logical batches per second. `published_events_s` counts events in successful
  batches. `read_events_s` counts consumed replay events. Do not add nested
  replay and page counts. Zero events/s for a non-event operation is not a
  measured event rate. `B/P` denotes batch size for writes or page limit for reads.
- `latency` separates outcomes. Each histogram has exact count and extrema
  and raw `[upper_ns, count]` bins. Nearest-rank median/p95/p99 use inclusive
  bucket tops capped at the observed maximum. There are 32 bins per doubling
  (less than 3.125% rounding up, exact below 64 ns). Throughput is a whole-run
  sample, **not** the reciprocal of a latency percentile.
- `summary` and the table use medians of repetition statistics, not pooled
  samples. `min_s`/`max_s` describe the successful-rate spread. Terminal
  conflicts sum across repetitions. `scaling` divides median successful
  batches/s by the matching single writer, then by writer count for efficiency.
  `peak_writers` and `fraction_of_peak` describe only the sampled points;
  a peak alone does not establish a saturation threshold.
- `vm` reports whole-BEAM memory endpoints, reduction and collection deltas,
  reclaimed words and normal/dirty CPU scheduler utilization around the phase,
  including some coordinator overhead. These are not peaks or per-query costs.
  `backend_info` includes final file bytes or PostgreSQL relation plus index/TOAST
  bytes and durability settings, not WAL, server CPU, RAM or other external work.

Reproduce with the same SHA, OTP, VM flags, host load, storage medium,
PostgreSQL settings, profile and overrides. Compare identical configurations
and successful repetitions; inspect their spread and tail counts before
interpreting any change. For example, run this on both JSON files:

```sh
jq '.cases[] | select(.config.scenario == "concurrent_append") |
    {config, status, scaling, append: .summary.append}' "$REPORT"
```

## Generating an analysis

`bench-report` drafts `bench/BASELINE.md` from existing reports; it does not
run benchmarks. Install and authenticate the GitHub Copilot CLI separately.
Pass one `.json` or `.json.gz` report, or a directory containing those files:

```sh
just bench-report bench/baseline/
just bench-report _build/bench/results/123456789.json
```

A directory selects **all** its supported reports, in filename order, not the
most recent one. Select only the intended campaign. The command validates the
reports and prints the selection and size of the extracted data before asking
`Proceed? [y/N]`. Only `y` or `Y` starts Copilot; refusal, EOF or any other
answer cancels without contacting it. The call may incur token charges and
sends the selected results to the configured Copilot provider. Inspect the
reports before consenting; do not include sensitive data. The agent receives
the benchmark protocol and a compact extraction, not the histogram bins; tool
use is disabled.

The output identifies each source file, its SHA-256, measured commit and
measurement timestamp. Case statuses and missing coverage are generated from
the selected reports before the AI interpretation. The analysis is not a substitute
for the raw measurements. Review its numbers, comparisons, coverage and causal
claims before committing. A successful response replaces `bench/BASELINE.md`;
failed or invalid responses leave it unchanged. Selected source files are never
moved or rewritten. Reports under `_build/` are temporary: archive them under
version control before generation if the baseline must remain reproducible.
