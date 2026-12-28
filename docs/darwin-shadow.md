# Darwin shadow sampling

`aggregator.sampleSource: shadow` makes the aggregator build each sampled
station's departures from Darwin as well as reading the departure boards
(LDBWS), and compare the two into metrics and logs. LDBWS decides every
status in both modes, so nothing users see changes. The design and the
metrics are documented in ds-workers.

None of the steps below needs a query of user or journey data, and none
should use one, totals included.

## Before turning it on

1. The migrate Job has run ds-core v0.22.8 or later, and both indexes are
   valid (two rows, both `t`):

   ```sql
   SELECT indexrelid::regclass, indisvalid
   FROM pg_index
   WHERE indexrelid::regclass::text LIKE 'darwin_calls_tiploc%';
   ```

2. The aggregator image is a ds-workers build on ds-core v0.22.8 or later.
3. The aggregator's memory limit (`aggregator.resources.limits.memory`) is at
   least `512Mi`, the chart's default. A release whose values set a lower one
   has to raise it. Shadow mode holds a second set of samples in the same
   process, so a memory kill would take the live aggregator down with it. The
   estimated peak is 200 to 250Mi, not yet measured.
4. The sample query is fast enough: under 500 ms of `EXPLAIN ANALYZE`
   execution time. No alert checks this figure. This approximates the
   reads of one cycle, from the Darwin feed and the station reference tables
   only, for the line catalogue's sample stations. List them from a ds-core
   checkout at the aggregator's release:

   ```sh
   python3 -c 'import glob, tomllib; print("{" + ",".join(sorted({s for f in glob.glob("lines/*.toml") for s in tomllib.load(open(f, "rb")).get("sample_stations", [])})) + "}")'
   ```

   Do not take the list from the database: `station_samples` also holds
   stations polled only for users' own lines. In `psql`, set the list, then
   run the query between 06:00 and 21:00 London time, a few times, and take
   the slower figures. Pick a day with a normal service: around Christmas few
   trains run, and the query looks faster than it is.

   ```sql
   \set stations '{AAA,BBB}'
   BEGIN READ ONLY;
   SET LOCAL statement_timeout = '20s';
   EXPLAIN (ANALYZE, BUFFERS)
   WITH here AS (
       SELECT now() AT TIME ZONE 'Europe/London' AS at
   ), board AS (
       SELECT DISTINCT c.rid
       FROM here
       CROSS JOIN tiploc_crs t
       JOIN darwin_calls c ON c.tiploc = t.tiploc
       WHERE t.crs = ANY(:'stations'::text[])
         AND c.ssd IN (here.at::date, here.at::date - 1)
         AND c.ptd >= to_char(here.at - interval '3 hours', 'HH24:MI')
         AND c.ptd <= to_char(here.at + interval '2 hours', 'HH24:MI')
         AND c.ptd IS NOT NULL
         AND c.departure_at IS NULL
   )
   SELECT c.* FROM board b JOIN darwin_calls c ON c.rid = b.rid;
   ROLLBACK;
   ```

   The plan must use `darwin_calls_tiploc_ssd_ptd`. The aggregator's own
   timing is higher and is not held to 500 ms: see [Sample time](#sample-time).

## Turning it on

Set `aggregator.sampleSource: shadow` in the release's own values
(production: Ranma-Config), with the memory limit, not in this chart's
defaults. The aggregator restarts. Then, within 15 minutes:

- `distant_signal_aggregator_sample_source{mode="shadow"}` is 1;
- `distant_signal_aggregator_darwin_shadow_cycles_total{result="ok"}` rises;
- neither `DistantSignalDarwinShadow*` alert fires
  ([alerts.md](alerts.md#distantsignaldarwinshadownotrunning)).

## Sample time

`distant_signal_aggregator_darwin_sample_query_seconds` times one whole sample
build, once a minute: several queries, sending and decoding their rows, and
building the boards.

`DistantSignalDarwinShadowSampleSlow` fires when more than 5% of an hour's
builds take over 2.5 s. A build harms nothing users see at that length: it
has its own task, and 2.5 s a minute keeps one database connection busy 4% of
the time. Cycles are only lost at 45 s. The limit is well above a normal
build, with room for a busy weekday, and is one of the histogram's bucket
edges (1, 2.5, 5, 10), where the p95 is exact.

Review it after a full working week in shadow mode. Read the share of builds
over each edge, not only the p95:

```promql
sum by (le) (increase(distant_signal_aggregator_darwin_sample_query_seconds_bucket[1h]))
```

If normal builds come close to 2.5 s, the next edge is 5 s.

## Memory

After a day in shadow mode, including a weekday peak, read:

```promql
max_over_time(container_memory_working_set_bytes{namespace="distant-signal", container="aggregator"}[1d])
```

and set the limit to leave headroom above it. Watch for `OOMKilled` restarts
in the first hours; if there are any, turn shadow mode off or raise the limit.

## Turning it off

Set `aggregator.sampleSource: ldbws`. The aggregator restarts without the
shadow task. The indexes can stay.
