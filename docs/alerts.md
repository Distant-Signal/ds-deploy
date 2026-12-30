# Alert runbook

One section per `DistantSignal*` alert in the chart's PrometheusRules
(`charts/distant-signal/templates/prometheusrule.yaml` and
`pgbackrest-prometheusrule.yaml`). Each alert's `runbook_url` links to its
section here. The chart README's "Alerts" table lists what each one fires on,
with the default thresholds.

## Why the alerts themselves are terse

On 2026-10-01 ntfy refused notifications for a 3-alert
`DistantSignalPollerFailing` group: Alertmanager's webhook was 5.8 KB of JSON,
and ntfy rejects anything over 4,096 bytes. Most of each alert's ~2 KB was its
`generatorURL` (the URL-encoded PromQL, 953 characters for that rule) and a
multi-sentence description. So every alert now has:

- a one-line `summary` (at most 80 characters) and a `description` (at most
  150), with the explanation here instead;
- an `expr` of at most about 300 characters. A longer expression is a
  recording rule named `distant_signal:<what>:<how>`, placed before the alert
  in the same rule group. Prometheus evaluates a group's rules in order, so
  the alert reads the value recorded in the same evaluation and fires exactly
  as the inline expression did.

`scripts/check-alert-payloads.py` (CI's scripts-lint job) renders the chart
with every alert on and fails when an alert breaks those limits, or when a
3-alert group's estimated webhook JSON is over 4,096 bytes. With
`--download-promtool DIR` it also runs `promtool check rules` and the unit
tests in `scripts/alert-rules-tests/`.

Metric names below omit the `distant_signal_` prefix.

## health

### DistantSignalPostgresDown

The Distant Signal database is down: postgres_exporter's `pg_up` is 0, or the
bundled Postgres StatefulSet (`<release>-postgres`) has no ready replica. On
2026-10-01 it was down for six hours (10:16-16:10 UTC) with only a warning
about the exporter. Every writer stops: the producers' direct writes and the
ingest-writer fail, the consumers keep their batches pending, the aggregator
and notifier cycles fail, and movement-events lag grows.

1. `kubectl -n distant-signal get pod distant-signal-postgres-0` and
   `kubectl logs distant-signal-postgres-0 -c postgres --previous`: crash
   loop, OOM, `could not write` / `No space left on device`, or a failed
   recovery.
2. Disk: `kubectl -n distant-signal exec distant-signal-postgres-0 -c postgres -- df -h /var/lib/postgresql/data`.
   A full volume needs resizing (or WAL that failed to archive cleared, see
   [Postgres PITR](postgres-pitr.md#archiving-is-failing)).
3. Connections: `max_connections` reached shows as `too many clients` in
   api's logs while `pg_up` stays 1 (that is
   [DistantSignalApiDatabaseDown](#distantsignalapidatabasedown) instead).
4. Once it is back, watch movement-events lag drain and the consumers'
   error counters stop rising. Kafka and the Redis stream hold the TRUST
   backlog only up to their retention and MAXLEN.

### DistantSignalStatefulImagePullFailing

A container or init container of the bundled Postgres (`<release>-postgres-0`)
or Redis (`<release>-redis-<hash>-<suffix>`) pod has been waiting in
`ImagePullBackOff`, `ErrImagePull` or `InvalidImageName` for 5m
(kube-state-metrics' `kube_pod_[init_]container_status_waiting_reason`). Both
are single pods replaced without overlap, so nothing is serving: for Postgres
DS is down (see [DistantSignalPostgresDown](#distantsignalpostgresdown)), for
Redis the movement-events stream and live TRUST movements stop. On 2026-10-01
`postgres-0` was recreated on an image from a new private registry and sat in
`ImagePullBackOff` for about six hours. A pull never succeeds on its own.

1. `kubectl -n distant-signal describe pod <pod>`: the Events name the image
   and the registry's answer (`unauthorized`, `not found`, `manifest unknown`,
   a DNS or TLS error).
2. Pull secrets: the pod's `imagePullSecrets` (chart value `imagePullSecrets`)
   must name a Secret that exists in the namespace and holds credentials for
   that registry (`kubectl -n distant-signal get secret <name>`; check which
   registry its `.dockerconfigjson` covers without printing it). Check the
   image reference itself (`postgresql.image`, `postgresql.pgbackrest.image`,
   `redis.image`): repository, tag and digest.
3. Pre-pull to confirm the fix before the pod retries: on the node,
   `crictl pull <image>` (with the same credentials), or run a throwaway pod
   with the same image and pull secret. Once the image is on the node, delete
   the stuck pod (or wait for the back-off) and it starts.
4. Roll back if it cannot be fixed quickly: `helm rollback` (or revert the
   image change in the Flux/Git values) to the last image that ran. Kafka and
   the Redis stream hold the TRUST backlog only up to their retention and
   MAXLEN, so restore service first and debug the new image after.

### DistantSignalApiDatabaseDown

api's own probe has failed for `apiDatabaseDown.for`:
`distant_signal_api_db_up` is 0 on some replica. Every 15s api runs
`SELECT 1` through its request pool, with a 10s limit; each failure also
counts in `distant_signal_api_db_probe_failures_total`, and api logs the
first failure ("api cannot query its database") and the recovery.

While it fires, api answers 5xx on most routes. Ingest does not go
through the api (release B, ingest phase 5), so check
[DistantSignalPostgresDown](#distantsignalpostgresdown) for the producers.

1. If [DistantSignalPostgresDown](#distantsignalpostgresdown) fires too, the
   database itself is down: start there.
2. Otherwise read api's log for the error: `password authentication failed`
   (the database Secret changed without an api restart), `too many clients`
   (`max_connections`; see the chart's Postgres connection budget),
   `pool timed out` (every pooled connection busy: a slow query or a lock),
   or a connection refused/timed out (NetworkPolicy, DNS, an external
   database's firewall).
3. `SELECT state, count(*) FROM pg_stat_activity GROUP BY 1;` shows whether
   connections are piling up.

Severity is critical because api is the only writer for every ingest path:
while it cannot query, nothing lands, and the queues in front of it (Kafka
retention, the Redis stream's MAXLEN) are finite.

### DistantSignalApiDown

The api's Deployment has had no available replica for `apiDown.for` (3m). It
runs as one pod by default, so pages load without data and nobody can log
in. An api that runs but no longer answers counts too, once failed readiness
checks have made its pod NotReady. The frontend's own health check doesn't
call the api, so it stays healthy meanwhile.

1. `kubectl -n distant-signal get pods -l app.kubernetes.io/component=api`
   and `kubectl -n distant-signal describe pod <pod>`. No pod: look at the
   Deployment and the namespace's events. `Pending`: the node is full or
   drained. `ImagePullBackOff`: the pin or the registry. `CrashLoopBackOff`
   or `Running` but not ready: read the log.
2. `kubectl -n distant-signal logs deploy/distant-signal-api`, with
   `--previous` if the container restarted.
3. If [DistantSignalPostgresDown](#distantsignalpostgresdown),
   [DistantSignalApiDatabaseDown](#distantsignalapidatabasedown) or
   [DistantSignalSchemaGateWaiting](#distantsignalschemagatewaiting) fires
   too, that is the cause. Start there.
4. Did it start with a deploy? Read the release's rollback notes, then roll
   back the api's pin.
5. The pod is `Running` and was healthy before: restart it with
   `kubectl -n distant-signal rollout restart deploy/distant-signal-api`.

**Why 3 minutes.** These gaps are normal and stay below it:

| Case | Without an available pod |
|---|---|
| Deploy with `RollingUpdate` | none: the old pod stays until the new one is ready |
| Deploy with `Recreate` | the old pod's grace period (35 s) plus the start |
| One restart after failed liveness checks | up to about 75 s: 10 s between the checks, 35 s grace, 20 s to start and pass a check, 10 s `minReadySeconds` |
| The pod moved off a drained node | the image pull plus the start |

The metric and the rule are each read every 30 s, so a missing pod fires
after 3 to 4 minutes. An api that stops answering first has to fail its
readiness checks, which adds up to a minute. Draining the only node, or an
api that migrates at startup for longer, does fire: the api is down. Silence
it first. It can't fire while the cluster or its monitoring is down.

It resolves 5 minutes (`apiDown.keepFiringFor`) after the api is back, so that
losing the metric in the middle of an outage doesn't look like a recovery.

### DistantSignalFrontendUnstable

The website keeps getting stuck and recovering, too briefly for a probe of
the public URL to report an outage:

- `reason="restarts"`: its container restarted at least `minRestarts` (3)
  times within `restartsWindow` (7d). A deploy is not a restart.
- `reason="failed_checks"`: it failed at least `minFailedChecks` (20) liveness
  checks within `checksWindow` (1d), well above what one restart adds.

1. `kubectl -n distant-signal describe pod -l app.kubernetes.io/component=frontend`:
   the last exit reason. `OOMKilled` is the memory limit; exit 137 with
   `Liveness probe failed` events means it stopped answering.
2. Compare its memory with its heap limit just before the failed checks. The
   `api requests by frontend build` log line has both, from builds that log
   memory.
3. Memory normal: look at the node's CPU at the same times.
4. To buy time, restart it at a quiet hour with
   `kubectl -n distant-signal rollout restart deploy/distant-signal-frontend`.

It stays on until the restarts or failed checks leave the window: up to 7
days for restarts. Silence it while a known cause is being fixed.

### DistantSignalSchemaGateWaiting

A service has been waiting at its schema gate for `schemaGateWaiting.for`:
`distant_signal_db_schema_ready` is 0 on some pod of the component named in
the alert. At startup the aggregator, enricher, notifier and ingest-writer
(and the api, when `api.migrateOnStartup` is false) wait, before their
loops, readiness and listener, until the database has the newest migration
built into their image and their own role holds every grant
`charts/distant-signal/files/db-grants.yaml` gives it (spec §12.2). They
poll every 5s and exit after 15 minutes, so the pod restarts into the gate
again. Liveness stays up while they wait; readiness does not, so a rollout
stalls on the new pods and the old ones keep serving.

The service logs each poll as "schema gate: waiting for the schema" with
`applied_migration`, `required_migration` and `missing` (the grants it
lacks, as `PRIVILEGE on table[.column]`).

1. `applied_migration` below `required_migration`: the migrations have not
   run. With `migrate.job.enabled`, check the migrate hook Job
   (`kubectl -n distant-signal get jobs` and its pod's log); a Helm upgrade that timed out before
   the Job finished needs the HelmRelease `timeout` raised (about 20
   minutes). Without the Job, the api migrates at startup: check the api's
   log.
2. `missing` is not empty: the role lacks grants. The chart's
   postgres-setup Job applies `files/postgres-grants.sql`; check it ran
   for this release, and that `db-grants.yaml` lists the table for this
   service (a new table needs a grant there, `scripts/gen-db-grants.py`).
3. `ds-migrate wait --role <role>` (in the ds-migrate image, and still in the api image), run with that
   service's `DATABASE_URL`, makes the same check from outside the service
   and exits once it passes.

### DistantSignalConsumerDbCallsFailing

A TRUST consumer keeps failing its Postgres reads or writes: at least
`consumerDbErrors.minErrors` failures within `window`, continuously for
`for` (`distant_signal:consumer_db_errors:increase`, one series per
consumer). The consumers' `*_ready` gauges only follow their Redis
connection, so on 2026-10-01 trust-consumer failed
`GET /private/tracked-trains` about 23,600 times, and trust-backlog-consumer
about 2,200 POSTs, without an alert. Until 2026-11 this alert was
`DistantSignalConsumerApiCallsFailing` (values `consumerApiErrors`, record
`distant_signal:consumer_api_errors:increase`), from when those reads and
writes were api calls.

The operations counted (`distant_signal_<consumer>_errors_total{operation}`):

| Consumer | Operations |
| --- | --- |
| trust-consumer | `reload_tracked_trains`, `reload_stanox_crs`, `startup_reference_load`, `db_write` |
| trust-backlog-consumer | `reload_stanox_crs`, `db_write`, `db_write_reasons` |
| full-coverage-consumer | `reload_line_population_fetch`, `reload_stanox_crs` |

Since release B (ingest phase 5) the reads come from Postgres and the
writes go to Postgres or (full-coverage-consumer's stats) a Redis stream;
the HTTP operations (`post_train_events`, `post_batch`,
`post_train_reasons`, `post_line_stats`, `post_station_samples`,
`post_window_stats`) went with `/private`. Data rejections
(`post_rejected`) are not counted: those are poison entries, isolated by
the dead-letter path. full-coverage-consumer's stream writes are watched by
[DistantSignalIngestProducerXaddFailing](#distantsignalingestproducerxaddfailing).

1. Check [DistantSignalApiDatabaseDown](#distantsignalapidatabasedown) and
   [DistantSignalPostgresDown](#distantsignalpostgresdown): a database
   outage is the usual cause.
2. Otherwise `sum by (operation) (increase(distant_signal_<consumer>_errors_total[10m]))`
   shows which read or write fails, and the consumer's error log has the
   error. `db_write*` (ingest plan 3b) are the consumer's own Postgres
   writes: its log has the SQLSTATE; a
   `permission denied` means its role lacks a grant (the schema gate
   should have caught it; check the roles setup Job ran).
3. Failed writes leave their batches pending in movement-events and are
   retried, so nothing is lost until the stream's MAXLEN trims them: watch
   [DistantSignalMovementLagHigh](#distantsignalmovementlaghigh).

### DistantSignalApiPublic5xx

More than `api5xx.public.ratio` (5%) of api's public requests answered 5xx
over `api5xx.window` (5m), with at least `minErrors` (3) of them, for `for`
(10m). Public means every route except `/metrics`, `/public/health`,
`/public/ready` and unmatched paths (`/{unmatched}`, scanner noise, a call
to a `/private/*` route included since release B removed them): what the
frontend, the MCP and anyone else calling the API sees. The recording rules
`distant_signal:api_requests:rate`, `distant_signal:api_5xx:rate` and
`distant_signal:api_5xx:increase` carry a `scope` label (`public`; the
`ingest` scope and DistantSignalApiIngest5xx went with the `/private`
routes in release B, ingest phase 5).

The cluster's own `DistantSignalApi5xx` (Ranma-Config) is one ratio over
every route, so on 2026-10-01 the ingest retry storm (about 27 5xx a second
on `/private/*`) hid what the public saw: about 20% of their few requests a
minute failing for six hours.

A 503 with `{"error":"service_unavailable"}` means a route could not reach
the database (or Redis, or the IdP), see the 2026-10-06 entry in
[the API changelog](https://github.com/Distant-Signal/ds-api/blob/main/docs/api-changelog.md); a 500 is anything else.

1. Check [DistantSignalApiDatabaseDown](#distantsignalapidatabasedown) and
   [DistantSignalPostgresDown](#distantsignalpostgresdown) first.
2. Which routes and codes:
   `sum by (exported_endpoint, status) (increase(distant_signal_http_requests_total{status=~"5.."}[10m]))`.
   Mostly 503: a dependency (api's log says "a dependency is unavailable;
   answering 503"). Mostly 500: a bug or a failing query; api's error log
   names the route's operation.
3. A single route's 503s with "too many trip plans are being computed" in
   the body is `/Trips/plan` shedding load, not an outage.

### Querying api request metrics

- The route is the `exported_endpoint` label, not `endpoint`:
  axum-prometheus names it `endpoint`, and the PodMonitor scrape sets its
  own `endpoint` (`metrics`), so Prometheus renames api's to
  `exported_endpoint`. The value is the route template
  (`/Train/by-uid/{train_uid}/{date}`), never a concrete path.
- api registers some series at 0 when it starts (`api::route_metrics`):
  `http_requests_total` for the key public routes (`/Trips/plan`,
  `/Train/by-uid/...`, line status, stations, trains search and resolve,
  freshness, incidents, session), each with status 200, 500 and 503; `http_requests_duration_seconds` for the key
  public routes' 200s; `api_trip_plan_graph_cache_total` for `hit` and
  `miss`; and `api_trip_plan_graph_builds_total` for every `reason`
  (`absent`, `marker`, `expired`) and `trigger` (`request`, `prewarm`),
  beside `api_trip_plan_graph_build_seconds{phase}` (`read`, `cpu`,
  `total`). A healthy api builds mostly with `trigger="prewarm"`: a steady
  `trigger="request"` rate means plans are paying the build. With the
  timetable snapshot on (`api.tripPlanGraphCache.snapshot`, DS-235),
  `api_trip_plan_snapshot_total{outcome}` (`current`, `loaded`, `built`,
  `busy`, `failed`) is registered too: `failed` should stay flat (graphs
  then come from Postgres), and `built` should move about once per
  publish. Without that, a series appeared at 1 on its first request and
  `increase()`/`rate()` never counted that request, so a rare route like
  `/Trips/plan` read as zero across api's frequent restarts.
- For any other route or status code the first request after a restart is
  still invisible to `increase()`. For a rare route, sum over a window
  longer than the restarts and read the raw counters
  (`max_over_time(distant_signal_http_requests_total{exported_endpoint="/Trips/plan"}[1d])`
  per pod) rather than trusting one `increase()`.

### DistantSignalAggregatorCycleFailing

No aggregation cycle has succeeded for `cycleStalled.maxAgeSeconds`:
`time() - distant_signal_aggregator_last_success_timestamp_seconds{cycle="aggregate"}`.
The gauge holds the last successful cycle's time, or the process start
until one succeeds, so an aggregator that restarts into a failing database
still fires. `distant_signal_aggregator_cycles_total{result}` counts both
outcomes. On 2026-10-01 every cycle failed for six hours with no alert:
`aggregator_cycle_duration_seconds_count` rises whether a cycle succeeds or
not.

While it fires, line statuses, line stats and the full-coverage window
verdicts stop updating (the site shows stale data). Retention runs on its own
task and is not covered.

1. The aggregator's log: "aggregation cycle failed" with the error.
2. Usually the database:
   [DistantSignalPostgresDown](#distantsignalpostgresdown). Otherwise a
   statement timeout on a slow query, or a migration the aggregator's build
   expects but api has not run yet.

### DistantSignalNotifierCycleFailing

One of the notifier's loops (`cycle` label: `line_status`, `forward_queue`
or `skip_check`) has not succeeded for `cycleStalled.maxAgeSeconds`
(`distant_signal_notifier_last_success_timestamp_seconds{cycle}`, the process
start until the first success; `distant_signal_notifier_cycles_total` counts
both outcomes). The hourly `template_sweep` loop is left out.

While it fires, line-status, train and skipped-stop push notifications for
that loop are not decided. Delivery is at-most-once within a grace window, so
some users miss them for good. Read the notifier's log ("notifier ... cycle
failed") and check the database.

### DistantSignalDarwinShadowNotRunning

Rendered only with `aggregator.sampleSource: shadow`. No shadow cycle has
ended `ok` or `stale_feed` within `darwinShadow.window`. `stale_feed` (no
Darwin data from the last 3 minutes) does not fire it: the feed is normally
silent from about 02:08 to 02:48Z, and a feed that stays stale is the
[Darwin Push Port](#darwin-push-port-darwin-relay) alerts' business. Nothing users see depends on it:
LDBWS still decides every status. What is lost is comparison data.

1. `sum by (result) (increase(distant_signal_aggregator_darwin_shadow_cycles_total[15m]))`:
   - no series at all: the running aggregator image has no shadow mode (it
     needs a ds-workers build on ds-core v0.22.8 or later), or metrics are
     not scraped;
   - `error` or `timeout`: the aggregator's log, lines starting
     "darwin shadow". A timeout is a cycle over 45 s;
   - `panic`: the shadow task crashed and was restarted; the log has the
     panic.
2. To stop it, set `aggregator.sampleSource` back to `ldbws`
   ([Darwin shadow sampling](darwin-shadow.md#turning-it-off)).

### DistantSignalDarwinShadowSampleSlow

Rendered only with `aggregator.sampleSource: shadow`. Over the last hour,
more than 5% of the Darwin sample builds took longer than
`darwinShadow.sampleP95Seconds` (2.5 s). At one build a minute, four slow ones
are enough, and they count for an hour. Soon after shadow mode is first
turned on, a single slow build can fire it, until there are about 20 builds in
the window.

`distant_signal_aggregator_darwin_sample_query_seconds` times a whole build,
despite its name: the feed's freshness, the queries for the trains and all
their calls, sending and decoding those rows, and building the boards in
memory. It is not the time of one SQL query: the 500 ms check in
[Darwin shadow sampling](darwin-shadow.md#before-turning-it-on) is separate
and is run by hand. A build that fails or passes the cycle's 45 s limit is
not in this metric; `aggregator_darwin_shadow_cycles_total` counts it as
`error` or `timeout`.

Nothing users see waits for it: the build has its own task. The limit is an
early sign that it is costing the database much more than it did, well
before cycles are lost at 45 s.

1. See whether it is still slow, as a mean:
   `rate(distant_signal_aggregator_darwin_sample_query_seconds_sum[15m]) / rate(distant_signal_aggregator_darwin_sample_query_seconds_count[15m])`.
   If it is back to normal, the alert clears within the hour.
2. Check both `darwin_calls` indexes are valid
   ([Darwin shadow sampling](darwin-shadow.md#before-turning-it-on)).
3. Check whether the database or the node is slow for everything
   ([database](#database)).
4. If neither explains it, time the SQL alone with the query in
   [Darwin shadow sampling](darwin-shadow.md#before-turning-it-on). If that is
   still under 500 ms, the time goes on the rows or the boards.
5. If it stays, set `aggregator.sampleSource` to `ldbws` and record the
   timing on the rollout issue.

## movement-events

### DistantSignalMovementLagHigh

A consumer group's unread entries (`movement_relay_stream_lag`) plus its
delivered-but-unACKed ones (`movement_relay_stream_pending`) are above
`movementLag.warningRatio` of the stream's MAXLEN cap
(`movement_relay_stream_maxlen`, or `movementRelay.streamMaxLen` before a
relay exports it). Recorded as `distant_signal:movement_events_behind:ratio`.

A consumer whose downstream (Postgres, or the ingest stream) is failing keeps reading and leaves each
failed batch pending, so its lag stays near 0 while pending grows; MAXLEN trims
pending entries all the same. Once lag plus pending reaches the cap, entries
are trimmed before the group reads them (a stream gap).

1. Read the consumer's logs: is it failing its writes, or is it slow?
2. Check [DistantSignalDirectWritesFailing](#distantsignaldirectwritesfailing)
   and [DistantSignalPostgresDown](#distantsignalpostgresdown).

Design: [movement-relay design](https://github.com/Distant-Signal/distant-signal/blob/main/docs/superpowers/specs/2026-09-04-movement-relay-design.md).

### DistantSignalMovementLagCritical

As [DistantSignalMovementLagHigh](#distantsignalmovementlaghigh), above
`movementLag.criticalRatio`. A stream gap (data loss) is close. Fix the
consumer, or raise `movementRelay.streamMaxLen` together with Redis
`maxmemory` to buy time.

### DistantSignalMovementLagGrowing

A group's lag has a positive `deriv` over `movementLagGrowing.window` and
grew by more than `minIncrease` entries net (recorded as
`distant_signal:movement_events_lag:deriv` and `:delta`). Lag never reads 0
(the steady-state baseline is a few hundred entries), so this needs both a
rising trend and a real increase. The group consumes slower than
movement-relay publishes; left alone, lag reaches the cap and entries are
trimmed unread. Look for a slow downstream (api latency, DB load) or a
consumer that is CPU-bound.

### DistantSignalStreamGap

trust-consumer, full-coverage-consumer or trust-backlog-consumer found that
movement-events entries were trimmed before it read them
(`<consumer>_stream_gap_detected_total`, recorded per consumer as
`distant_signal:movement_stream_gaps:increase`). Those TRUST events are lost
to that consumer: treat the rail day's derived data as not clean. It is
usually preceded by `DistantSignalMovementLagCritical`.

### DistantSignalDeadLetterGrowing

A consumer group moved records to `movement-events-deadletter`
(`movement_feed_deadlettered_total{group,reason}`). This should stay at 0.
Inspect the records, then re-inject or delete them:
[movement-events-deadletter](https://github.com/Distant-Signal/ds-ingest/blob/main/docs/movement-events-deadletter.md).

### DistantSignalDeadLetterNearFull

The dead-letter stream holds more than `deadLetter.nearFullRatio` of its
10,000-record cap (`movement_relay_deadletter_length`, falling back to the
consumers' `movement_feed_deadletter_length`). It is never trimmed by count;
once full, new poison records stay pending in their group instead. Drain it:
[movement-events-deadletter](https://github.com/Distant-Signal/ds-ingest/blob/main/docs/movement-events-deadletter.md#capacity-never-trimmed-by-count).

### DistantSignalDeadLetterFull

A consumer tried to dead-letter records but the stream is at its cap
(`movement_feed_deadletter_full_total`). Those records stay pending and are
retried forever until the stream is drained:
[movement-events-deadletter](https://github.com/Distant-Signal/ds-ingest/blob/main/docs/movement-events-deadletter.md#deleting).
The counter is per `group`: a group may hold at most half the cap, so one
group's refused writes can start before the stream as a whole is full, and
the other groups keep room. The stalled group's poison entry stays pending
and it reads nothing newer, so treat it as an incident for that group's lag;
[when it is full](https://github.com/Distant-Signal/ds-ingest/blob/main/docs/movement-events-deadletter.md#when-it-is-full-or-a-group-is-stalled-behind-it)
has the steps. Newer consumers also export
`movement_feed_deadletter_cap{stream}` (ds-ingest 5e78a3d), the cap the
writes are refused at (10,000). It is informational: there is no alert on
it, and [DistantSignalDeadLetterNearFull](#distantsignaldeadletternearfull)
still divides by the constant 10,000.

### DistantSignalMovementRelayPublishFailing

movement-relay failed every XADD (`movement_relay_errors_total{operation=~"publish_event|redis_oom"}`)
and published nothing over `relayPublishFailing.window`
(`distant_signal:movement_relay_publish_failing:bool` is 1). TRUST ingestion
has stopped, and no lag alert fires because the stream simply stops growing.
The relay's `/livez` stays 200 (a failed cycle is progress), so nothing
restarts it. Kafka holds the backlog only for as long as the topic retains it.

- OOM: Redis is at `maxmemory`.
- `MISCONF` or an AOF error: see
  [DistantSignalRedisPersistenceFailing](#distantsignalredispersistencefailing).
- `NOAUTH`: the Redis password changed.
- Redis down: check its pod.

Design: [Redis message queue evaluation](https://github.com/Distant-Signal/distant-signal/blob/main/docs/superpowers/specs/2026-09-30-redis-message-queue-evaluation-design.md).

### DistantSignalMovementRelayNotPublishing

movement-relay published no event to `movement-events` over
`relayNotPublishing.window` (15m) during rail hours
(`relayNotPublishing.activeHoursUtc`, 05:00 to 23:00 UTC), and nothing
failed: `distant_signal:movement_relay_published:increase` is 0. The
consumers stay caught up with a stream that has stopped growing, so no lag
alert fires; every minute of it is TRUST data that has not reached DS yet.
Kafka keeps the records for its retention, so a relay that resumes reading
fills the gap; one that stays silent past the retention loses them.

- `kubectl -n distant-signal logs deploy/distant-signal-movement-relay`:
  look for a rebalance with no "partition assignment confirmed" after it,
  Kafka authentication or broker errors.
- During or just after a rollout: check both pods held a partition. With
  maxSurge 1 a stuck surge pod keeps the old one running, so the old pod
  should still be publishing; if neither is, delete the newer pod.
- See [DistantSignalMovementRelayPartitionsUnassigned](#distantsignalmovementrelaypartitionsunassigned)
  and [DistantSignalMovementRelayKafkaLagHigh](#distantsignalmovementrelaykafkalaghigh)
  once the relay exports those gauges.
- Overnight quiet is excluded by the hours; a real overnight outage shows
  at 05:00 UTC.

### DistantSignalTrustMovementsStale

The `trust-movements` `ingest_freshness` row is over
`trustMovementsStale.maxAgeSeconds` (600) old for `for` (5m), between 05:00
and 23:00 UTC (`trustMovementsStale.activeHoursUtc`). trust-consumer writes
the row (best effort, at most every 10 s) with the time the relay published
the movement it just applied, so the row ages when movements stop reaching
the tracked trains. A warning, no page. Off by default
(`trustMovementsStale.enabled: false`): enable it once
`distant_signal_ingest_freshness_timestamp_seconds{source="trust-movements"}`
is present and moving. It reads `distant_signal:ingest_freshness_age:seconds`,
so it renders only with `ingestWriter.enabled` and `ingestSourceStale.enabled`
(and `movementRelay.enabled`, the group it sits in). An absent series is
quiet. Do not add `trust-movements` to `ingestSourceStale.maxAgeSeconds`:
that alert ignores hours and would fire at night and in the Sunday gap.

The marker is the relay's publish time, not the movement's own time: after a
Kafka outage the relay catches up and the row reads fresh while the data is
old. The relay's lag alerts cover that:
[DistantSignalMovementRelayKafkaLagHigh](#distantsignalmovementrelaykafkalaghigh)
and [DistantSignalMovementRelayNotPublishing](#distantsignalmovementrelaynotpublishing).

- The Sunday gap around 02:10 UTC (TRUST is down for a few minutes) is
  outside the window and does not fire.
- `kubectl -n distant-signal logs deploy/distant-signal-trust-consumer`:
  look for errors recording the marker, and check
  `trust_consumer_errors_total{operation="record_freshness"}`. A rising
  count while movements flow is a database grant or a database error, not a
  stalled feed: the marker is best effort and the consumer keeps applying.
- If the counter is flat, the relay is not publishing (see
  [DistantSignalMovementRelayNotPublishing](#distantsignalmovementrelaynotpublishing))
  or the consumers are not reading `movement-events` (see
  [DistantSignalMovementLagHigh](#distantsignalmovementlaghigh)).

### DistantSignalMovementRelayNotReady

No movement-relay pod has reported a confirmed Kafka partition assignment
(`movement_relay_ready`, max over pods) for `relayNotReady.for` (10m), or
its Deployment has no available replica (kube-state-metrics'
`kube_deployment_status_replicas_available`). Nothing is reading the TRUST
topic.

- `kubectl -n distant-signal get pods -l app.kubernetes.io/component=movement-relay`
  and the relay's logs: Kafka credentials, broker reachability (egress
  policy), a crash loop, or an image that will not pull.
- A rollout stuck on a surge pod that never gets a partition keeps the old
  pod running, so this fires only once that one is gone too:
  `kubectl -n distant-signal rollout status deploy/distant-signal-movement-relay`,
  and `scripts/check-kafka-rollout-chart.py` for the strategy.

### DistantSignalMovementRelayKafkaLagHigh

movement-relay's consumer lag on a TRUST partition
(`movement_relay_consumer_lag`) has been over `relayKafkaLag.maxMessages`
(20000 records) for 15m. The relay is reading slower than RDM writes, or
not at all; records older than the topic's retention are lost for good.
Exported since ds-ingest 662fe534; inert on an older image.

- Check [DistantSignalMovementRelayPublishFailing](#distantsignalmovementrelaypublishfailing)
  (Redis refusing writes holds every record back).
- Check the relay's CPU throttling and logs, and Kafka.

### DistantSignalMovementRelayPartitionsUnassigned

The TRUST partitions movement-relay's pods hold
(`movement_relay_assigned_partitions`, summed over pods) have been fewer
than the topic's `relayPartitionsUnassigned.partitions` (2) for 10m. A
partition no pod holds is read by nobody: its movements wait in Kafka.
Exported since ds-ingest 662fe534; inert on an older image.

- Another consumer in the same RDM consumer group (a second deployment, a
  local run with production credentials) may hold it: the group is shared.
- If RDM changed the topic's partition count, update
  `relayPartitionsUnassigned.partitions` and
  `scripts/check-kafka-rollout-chart.py`'s `PARTITIONS` together.

### DistantSignalRedisPersistenceFailing

From movement-relay's `INFO persistence` gauges
(`distant_signal:redis_aof_health:min` is 0): Redis's last AOF write
(`redis_aof_last_write_ok`) or rewrite (`redis_aof_last_bgrewrite_ok`) failed,
or, for the bundled Redis with `redis.persistence.enabled`, AOF is off
(`redis_aof_enabled`).

- A failed AOF write makes Redis refuse every write, so movement-relay stops
  publishing.
- A failed rewrite lets the AOF grow until the disk fills.
- With AOF off, a restart loses movement-events and every consumer group.

Check `INFO persistence`, the Redis logs and the disk behind `/data`.

### DistantSignalMovementGroupRecreated

A consumer found its group missing (`NOGROUP`) and recreated it
(`movement_feed_group_recreated_total{group}`), or movement-relay found the
stream itself missing and recreated it with every group
(`movement_relay_stream_created_total`, shown as `group="(all)"`); recorded
as `distant_signal:movement_group_recreations:increase`. Redis lost its data
(AOF lost or unreadable, volume replaced) or the group was deleted. Its
pending entries, and after an empty restart every entry it had not read, are
gone, and the stream-gap check cannot see this. Treat that rail day as
partial.

### DistantSignalDeadLetterExpiring

The oldest dead letter (`movement_relay_deadletter_oldest_age_seconds`) is
within `deadLetterExpiring.warnBeforeTrimSecs` of
`movementRelay.deadLetterMaxAgeSecs`, after which movement-relay deletes it
(the TRUST 1-day retention safeguard). Re-inject it, or deliberately discard
it, before then:
[movement-events-deadletter](https://github.com/Distant-Signal/ds-ingest/blob/main/docs/movement-events-deadletter.md#retention-deleted-after-24-hours).

### DistantSignalMovementFeedLongPending

A group re-read entries already delivered more than 240 times
(`movement_feed_long_pending_total{group}`). They are retried forever and
never dead-lettered: a long downstream outage, or a failure the consumer
cannot classify as a data rejection. See
[long-pending entries](https://github.com/Distant-Signal/ds-ingest/blob/main/docs/movement-events-deadletter.md#long-pending-entries),
and act before the stream cap trims them.

### DistantSignalTrustEnvelopeParseDrops

A consumer dropped TRUST envelopes whose body did not match the known shape
(`<consumer>_errors_total{operation="parse_envelope",msg_type}`, recorded as
`distant_signal:trust_envelope_parse_drops:increase`). A steady rate for one
`msg_type` means the feed's schema changed, which otherwise looks like trains
no longer moving. See
[envelope parse drops](https://github.com/Distant-Signal/ds-ingest/blob/main/docs/movement-events-deadletter.md#envelope-parse-drops).

### DistantSignalTrustBacklogNoLocationDrops

trust-backlog-consumer drops a movement that carries no STANOX at all
(`trust_backlog_consumer_movement_no_location_dropped_total`): with no
location there is nothing to store. A movement whose STANOX merely has no CRS
is stored (`unmapped_stored_total`), so it does not count here. A few drops
are expected, so this is a signal (warning), not a page: it fires when at
least `trustBacklogNoLocation.minDropped` movements were dropped in the
window and they were over `trustBacklogNoLocation.ratio` of those handled
(drops plus `timestamp_correction_total`, which counts every stored
movement), for 30m. A rising share means the upstream feed changed (a
message type or field layout). Check the consumer's log, compare the share
with `unmapped_stored_total`, and look at the raw TRUST messages for the
missing `loc_stanox`. The counter first appears on its first drop. See
[unmapped locations](https://github.com/Distant-Signal/ds-ingest/blob/main/docs/trust-backlog-consumer.md#unmapped-locations).

### DistantSignalTrustRawBodyCaptureErrors

With `trustConsumer.capturePinnedBodies` on, trust-consumer keeps the
verbatim TRUST body of every event of a pinned train. Two background jobs
support that: reloading the pinned set
(`trust_consumer_errors_total{operation="reload_pinned_trains"}`) and
repairing bodies (`operation="raw_body_repair"`: filling the bodies of pinned
events whose row trust-backlog-consumer wrote first with `{}`). Neither stops
a batch, so
[DistantSignalConsumerDbCallsFailing](#distantsignalconsumerdbcallsfailing)
leaves them out. This warning fires at `trustRawBodyCaptureErrors.minErrors`
failures within `window`, continuously for `for`; the set reloads
periodically, so one blip is tolerated. Persistent failure means a stale
pinned set (new pinned trains are not captured) or bodies that are not
repaired. With the flag off the series do not exist and this never fires.

Two blind spots. Repair errors happen only on batches that hold pinned
events, so a missing grant at a quiet time may stay under the threshold. And
the alerts sit in the `movementRelay.enabled`-gated group (like
`parseEnvelope` and `trustBacklogNoLocation`), so with the capture flag on and
the relay off, reload errors go unalerted (harmless in production, where the
relay is on).

Look at, in Prometheus:

- stored rate: `sum(rate(distant_signal_trust_consumer_raw_body_total{outcome="stored"}[15m]))`
- skipped: `sum(rate(distant_signal_trust_consumer_raw_body_total{outcome="skipped_unpinned"}[15m]))`
- pinned set size: `max(distant_signal_trust_consumer_pinned_trains)`
- repairs: `increase(distant_signal_trust_consumer_raw_body_repaired_total[1h])`

What to do: read trust-consumer's log for `raw_body_repair` and
`reload_pinned_trains` errors. Check Postgres (an outage also fires
DistantSignalConsumerDbCallsFailing). For `reload_pinned_trains`, the usual
cause is a missing migration: ds-core v0.22.6's
`20261217120000_ingest_tracked_trains_pinned`, which adds the `pinned` column
of `ingest_active_tracked_trains`. For `raw_body_repair`, check the
`trust_consumer` role's grants on `train_movement_events`: column-level SELECT
on `trains_id`, `dedup_key` and `raw_body`, and UPDATE on `raw_body` (see
[the Postgres roles](postgres-app-role.md)).

### DistantSignalTrustRawBodyDropped

trust-consumer did not keep the body of a pinned train's event
(`trust_consumer_raw_body_total{outcome="oversized"|"unmapped"}` rose in
`trustRawBodyDropped.window`). That breaks the decision of 2026-11-22 to keep
every pinned train's TRUST bodies for the journey's lifetime, so any one
fires (a warning). The counters count events, not messages: one oversized
message on a train shared by N subscribers adds N. `oversized` means the body
was over `TRUST_RAW_BODY_MAX_BYTES` (`trustConsumer.rawBodyMaxBytes`);
`unmapped` means the payload's envelopes did not line up with the parsed
messages (for example one envelope of an array failed to parse), so the body
was left `{}`. With `trustConsumer.capturePinnedBodies` off the series do not
exist and this never fires. It shares the `movementRelay.enabled`-gated group
noted above. A drop landing before the first scrape after a pod start appears
already at 1, which `increase()` misses.

Look at the same queries as for
[DistantSignalTrustRawBodyCaptureErrors](#distantsignaltrustrawbodycaptureerrors),
and split the drops by outcome:
`sum by (outcome) (increase(distant_signal_trust_consumer_raw_body_total{outcome=~"oversized|unmapped"}[1h]))`.

What to do: there is no per-event log line (the capture only bumps the
counter), so use the split above. For `oversized`, decide whether the cap is
too low for a real message (raise `trustConsumer.rawBodyMaxBytes`) or the feed
changed shape. For `unmapped`, look at the `parse_envelope` error counters and
logs (see
[DistantSignalTrustEnvelopeParseDrops](#distantsignaltrustenvelopeparsedrops))
and for a feed shape change. Confirm the flag is the intended value. A dropped
body is not recoverable from DS; it can only be refetched from the feed's own
history if that is still held.

## enricher

### DistantSignalEnricherErrors

More than `enricherErrors.errorRatio` of an LLM call site's calls failed over
the window, with at least `minErrors` failures
(`distant_signal:enricher_llm_call_failures:ratio` and `:increase`, from
`enricher_llm_call_total{outcome!="success"}`). Incidents are not being
enriched. Check the LLM endpoint (`enricher.llm.baseUrl`), its credentials
and rate limits, and enricher's logs. The `outcome` label narrows it down:
`quota_exhausted` means the provider account is out of credit or at its
billing limit (top it up; no retry helps), and `refused` means the model
declined the text on safety grounds. Failure log lines carry the
provider's `request_id` where it sends one (OpenAI does); see
[enricher-openai.md](https://github.com/Distant-Signal/ds-workers/blob/main/docs/enricher-openai.md). With keyless auth
(`enricher.llm.auth`), `auth_error` means no access token could be minted
(see DistantSignalEnricherTokenExchangeFailing below) and `unauthorized`
means OpenAI answered 401 even to a freshly exchanged token: check that the
OpenAI service account, its project and the mapping still exist and are
enabled.

### DistantSignalEnricherPrimaryErrors

At least `enricherPrimaryErrors.minErrors` (5) primary extractions failed
within `window` (1h) with the fallback outcome
(`enricher_llm_call_total{call="primary", outcome="error"}`). `error` is what
a failure gets when it is none of the typed outcomes
(`timeout`, `rate_limited`, `http_error`, ...): an answer that is not the
expected JSON, a connection lost mid-body, or, since ds-workers eae41b3, a
`resolution_status` outside `ongoing`, `residual` and `resolved` (no stand-in
value is safe, so the extraction fails and the sweep retries it). A few of
these never cross [DistantSignalEnricherErrors](#distantsignalenricherrors)'s
ratio, but those incidents stay unenriched.

1. Enricher's log for the failing extractions: an "unrecognised
   resolution_status" error means the model answered outside its schema
   (a changed model alias or a provider-side change); a serde error means
   an unreadable body.
2. Check `enricher.llm.model` and the provider's status. See
   [enricher-openai.md](https://github.com/Distant-Signal/ds-workers/blob/main/docs/enricher-openai.md#errors-and-what-the-enricher-does-with-them)
   for the errors and what the enricher does with each.
3. The sweep retries on its own once the model answers in schema; the
   alert clears an hour after the last failure.

A model-written `scope_description` that fails validation (a URL, markup,
instruction-shaped text, or over the length cap) has no metric and no alert:
enricher logs one warning ("primary extraction returned a scope description
that failed validation; storing none"), stores no scope and carries on.
Search the log for it if scope text goes missing from an incident.

### DistantSignalEnricherTokenExchangeFailing

Only rendered with keyless auth (`enricher.llm.auth` is `openaiWifAuthentik`,
`openaiWifKubernetes` or `anthropicWifAuthentik`). At least
`enricherTokenExchange.minFailures` token requests to one `stage`
(`authentik`, `openai` or `anthropic`) failed over the window and none
succeeded (`distant_signal:enricher_llm_token_exchange_failures:increase`
and `:successes:increase`, from `enricher_llm_token_exchange_total`). The
enricher keeps using its cached OpenAI or Claude token until it expires (at
most an hour; `enricher_llm_token_remaining_seconds` shows what is left), so
this can fire before extractions fail with `outcome="auth_error"`.

The `outcome` label of `enricher_llm_token_exchange_total` and enricher's
`LLM token request rejected` log lines (`stage`, `status`, `error_code`,
`error_description`; never a token) narrow it down:

- `token_file_error`: the projected token is missing or empty. Check the
  pod's `openai-identity-token` volume and that the pod runs as
  `enricher.serviceAccount`.
- `stage="authentik"`, `invalid_client` or `invalid_grant`: Authentik
  refused the k8s token. The k3s signing key rotated (update the Generic
  OAuth Source's JWKS), the token's audience no longer matches the
  application's expression policy, or the generated service account left
  the `<ds-openai-enricher>` group.
- `stage="openai"`, `invalid_subject_token` or `invalid_grant`: OpenAI
  refused the subject token or found no mapping: an issuer/audience change,
  a signing-key rotation (in `openaiWifKubernetes` mode, upload the new
  JWKS first), or a mapping that no longer matches the `sub` or the group
  attribute.
- `stage="anthropic"`, `authentication_failed`: the Claude API refused the
  exchange. Its 401 is deliberately opaque; the reason (for example
  `match_subject_prefix`, `jti_reused`, `workspace_id_required`, an `iss`
  mismatch) is only on the Claude Console's Workload identity →
  authentication history page. See
  [enricher-anthropic.md](https://github.com/Distant-Signal/ds-workers/blob/main/docs/enricher-anthropic.md#troubleshooting-keyless-auth).
  The projected token for this mode is in the `llm-identity-token` volume.
- `timeout`, `error`, `http_error`: the endpoint is unreachable or failing
  (NetworkPolicy egress, DNS, an Authentik, OpenAI or Claude outage).

The checklist and rotation runbook are in
[enricher-openai.md](https://github.com/Distant-Signal/ds-workers/blob/main/docs/enricher-openai.md#keyless-auth-workload-identity-federation)
(OpenAI) and [enricher-anthropic.md](https://github.com/Distant-Signal/ds-workers/blob/main/docs/enricher-anthropic.md#keyless-auth)
(Claude).
To switch from Authentik to the fallback, follow "Switching to the fallback"
there.

### DistantSignalEnricherBatchFailing

Only rendered in batch mode (`enricher.llm.batch.sweepMode: batch`, or
`enricher.llm.batch.mode` `batch`/`batch-only`;
[enricher-anthropic.md](https://github.com/Distant-Signal/ds-workers/blob/main/docs/enricher-anthropic.md#batch-mode) for Claude,
[enricher-openai.md](https://github.com/Distant-Signal/ds-workers/blob/main/docs/enricher-openai.md#batch-mode) for OpenAI; the
metrics' `provider` label says which). At least
`enricherBatches.minFailures` batches failed to submit or were
abandoned over the window
(`distant_signal:enricher_llm_batch_failures:increase`, from
`enricher_llm_batches_total{event=~"submit_failed|abandoned"}`). The sweep's
re-extractions are not getting done; the incidents stay stale until a later
sweep succeeds.

- `submit_failed`: creating a batch failed (enricher's `could not submit a
  primary batch` / `Message Batches API call failed` log lines carry the
  status and `request-id`), or recording it in `enricher_llm_batches`
  failed (then the batch is canceled). A 401/403 is the credential (with
  keyless Claude auth, a rule scope too narrow for batches: use
  `workspace:developer`; on OpenAI, a key or service account without
  `api.batch.write`); 413 a batch too large (lower
  `enricher.llm.batch.maxItems`); 429/529 the API's limits. OpenAI logs
  `OpenAI Batch API call failed` with `what` (`upload`, `create`, ...).
- `abandoned`: the API no longer knows a batch (404), its results are gone
  (Claude: over 29 days; OpenAI: the output file expired, 2 days after
  the batch), it was submitted under another `model_version`, or to another
  provider. One or two right after a model, prompt or provider change are
  expected (in-flight batches are canceled); more mean batches are lost:
  check the logs.

Poll failures (`event="poll_failed"`) don't count here: a transient one is
retried next poll, and a persistent one shows up as
DistantSignalEnricherBatchStuck.

### DistantSignalEnricherBatchResultsFailing

Only rendered in batch mode. Over the window, more than
`enricherBatches.resultFailureRatio` of the batch requests that ended were
`errored`, `expired`, `canceled` or `auth_expired`, with at least
`minResults` ended
(`distant_signal:enricher_llm_batch_requests_failed:increase` over
`:requests:increase`, from `enricher_llm_batch_requests_total`). None of
these is billed, and each incident goes into a later sweep, so the cost is
delay.

- `expired`: the API didn't get to the request within 24 h (high demand, or
  the workspace's batch queue limits). Smaller batches
  (`enricher.llm.batch.maxItems`) or synchronous sweeps
  (`sweepMode: sync`, or `mode: normal` from `batch`/`batch-only`) for a
  while. In `batch-only` an expired request means that text change waited
  over a day: consider `mode: batch` or `normal`.
- `errored`: an invalid request (enricher logs `batch request errored`
  with the error type or code; a 400 would be a request shape the API
  rejects, e.g. a schema) or a server error.
- `canceled`: someone canceled the batch in the Console, or the enricher
  canceled it after a model change.
- `auth_expired`: OpenAI's `token_expired`; see
  DistantSignalEnricherBatchAuthExpired, which fires on the first one.

### DistantSignalEnricherBatchStuck

Only rendered in batch mode. The oldest row of `enricher_llm_batches` was
submitted more than `enricherBatches.maxAgeSeconds` ago
(`enricher_llm_batch_oldest_age_seconds`, set on every poll). A batch ends
within 24 h, so the enricher isn't finishing it: polling keeps failing
(`poll_failed` and its log lines), the results download fails, or the
adversarial stage can't be submitted. Check the enricher's logs for the
batch id and the Console's Batches page. A row whose batch the API has
forgotten is dropped on the next poll (404 → `abandoned`); to drop one by
hand, `DELETE FROM enricher_llm_batches WHERE batch_id = '<id>'` (its
incidents go into the next sweep).

### DistantSignalEnricherBatchInvalid

Only rendered in batch mode. At least one batch failed input validation
over the window (`enricher_llm_batches_total{event="validation_failed"}`,
per `provider`). Today only OpenAI reports this: the batch's status is
`failed`, so its input file was rejected before anything ran and there are
no results (nothing billed). The enricher drops the row, deletes the input
file and logs `batch failed input validation` with the API's errors (line
number, code, message). The incidents go into the next sweep, which will
fail the same way until the cause is fixed, so this doesn't clear by
itself:

- a model the Batch API doesn't serve, or a request field it rejects (e.g.
  after a profile change): fix the profile, or set `sweepMode: sync`;
- a file over the limits (50,000 requests, 200 MB): lower
  `enricher.llm.batch.maxItems`.

### DistantSignalEnricherBatchAuthExpired

Only rendered in batch mode; today only OpenAI with keyless auth
(`LLM_AUTH=openai-wif-*`) produces it. At least one batch had requests fail
with `token_expired` over the window
(`enricher_llm_batches_total{event="auth_expired"}`, once per batch, per
`provider`; the requests themselves are
`enricher_llm_batch_requests_total{result="auth_expired"}`, and a batch
that failed outright with `token_expired` counts too). The enricher logs
`batch_auth_expired` with the batch id and how many requests.

OpenAI authorises a batch with the token that created it some time after
the create call, when it starts validating or running it. Federated OpenAI
tokens last about 900 s, so a batch that waits in OpenAI's queue longer
than its token's remaining life fails every request, unrun and unbilled
(the 2026-10-13 eval: a 3,996-request batch created with a token issued 11
minutes earlier). The enricher mints a fresh token for every submission
(upload and create) unless the cached one has at least 80% of its life
left, and logs and records the remaining life at creation
(`token_remaining_secs` on `created an OpenAI batch`,
`enricher_llm_batch_submit_token_remaining_seconds`).

The dropped incidents go into the next sweep's batch (with a new token);
they are not backed off, and nothing is resubmitted before that sweep. If
this keeps firing even with a fresh token at submission, OpenAI's queue is
outlasting a whole token lifetime: set `enricher.llm.batch.sweepMode: sync`
(or `mode: normal` from `batch`/`batch-only`) until it clears, or use an API
key (its batches don't depend on a short-lived token). See
[enricher-openai.md](https://github.com/Distant-Signal/ds-workers/blob/main/docs/enricher-openai.md#batch-mode).

### DistantSignalEnricherBatchFileCleanupFailing

Only rendered in batch mode; only OpenAI batches have files. At least
`enricherBatches.minFailures` deletions of batch input, output or error
files failed over the window
(`enricher_llm_batch_files_total{event="delete_failed"}`; the enricher logs
`could not delete a batch file` with the file id). Batch files are not
covered by zero data retention, so the enricher deletes them once it has
processed a batch. A file it couldn't delete still expires 2 days after it
was created (`expires_after`), so nothing is kept for long. Usually the
credential lacks the files permission (`api.batch.write` covers it), or the
API is failing. To delete by hand: `DELETE /v1/files/<id>`.

## full-coverage windows

Design: [windowed full-coverage stats](https://github.com/Distant-Signal/distant-signal/blob/main/docs/superpowers/specs/2026-09-27-full-coverage-windowed-stats-design.md).

### DistantSignalFullCoverageWindowFeedStale

full-coverage-consumer has marked its windows `feed_stale`
(`full_coverage_consumer_window_feed_stale`): too few TRUST Activations in the
last hour, or no movement event recently. No window influences severity and
no train is presumed cancelled meanwhile. Expected during a known TRUST
outage; otherwise check movement-relay and the consumer's lag.

### DistantSignalFullCoverageWindowStatsStalled

No window rows written (`full_coverage_consumer_window_rows_posted_total`;
since release B they are XADDed to `ds:ingest:full-coverage`, not POSTed)
while windowed stats are on. The consumer writes on every stats write
(about a minute) once its startup replay is done, so look for a stuck
replay, a population that never loaded, or failing stream writes
([DistantSignalIngestProducerXaddFailing](#distantsignalingestproducerxaddfailing)).

## resources

### DistantSignalComponentMemoryHigh

A container in this release's pods has a working set (cadvisor) above
`componentMemory.ratio` of its memory limit (kube-state-metrics), recorded as
`distant_signal:container_memory_working_set:limit_ratio`. It is at risk of
an OOMKill: raise its `resources.limits.memory`, or find the growth.

## notifier

### DistantSignalNotifierPushDropped

The notifier dropped decided notifications
(`notifier_push_dropped_total{reason}`). Delivery is at-most-once by decision
(triage DQ9), so these users may never get them.

- `queue_full` / `user_queue_full`: raise the notifier's push queue capacity
  or worker count.
- `send_failed`: push endpoints are failing; check
  `notifier_push_send_total` by `outcome`. Pushes refused with a 401 or 403
  are left out here; see
  [DistantSignalNotifierPushRefused](#distantsignalnotifierpushrefused).
- `error`: the notifier could not load subscriptions; check the database.

Design: [line-status notifications](https://github.com/Distant-Signal/distant-signal/blob/main/docs/superpowers/specs/2026-09-02-line-status-notifications-design.md#delivery-guarantee-at-most-once).

### DistantSignalNotifierPushRefused

A push service keeps answering pushes with a 401 or 403
(`notifier_push_refused_total{service, status}`), and no push has been
accepted anywhere for a day. The counts are refusals, not subscriptions: a
refused push is tried again each time its notification is re-decided. Few
pushes are sent, so this can take a day or more to fire.

1. The notifier logs the service's answer with each refused push. Look there
   first. For a 403 from Apple, check that `notifier.vapid.subject` is a
   `mailto:` address or an `https:` URL.
2. Look at `notifier_push_refused_total` by `service`. Several services at
   once point at us: the VAPID keys, `notifier.vapid.subject` or the node's
   clock. One service alone can be that service, or a subscription made with
   another VAPID key. With few subscriptions, one device can be all of it.
3. If it began with a notifier deploy, see
   [Rolling back the notifier](#rolling-back-the-notifier).
4. If one device is the cause, turn notifications off and on again in that
   browser.

A 403 never deletes a subscription. A 401 deletes one only when the same push
service has accepted a push for another subscription, since the notifier
started and since the last 401 there; `notifier_push_refused_unpruned_total`
counts the refusals that deleted nothing.

### DistantSignalNotifierSubscriptionsPruned

The notifier deleted at least `notifierSubscriptionsPruned.minPruned` (3)
push subscriptions of one push service within an hour. It can't fire until
there are at least 3 subscriptions. One deletion is normal: a browser dropped
its subscription. A deleted one comes back only when its browser subscribes
again, so if the count is climbing, [stop the notifier](#stopping-the-notifier)
first and look for the cause after. By `reason` of `notifier_push_subscription_pruned_total`:

- `expired`: the push service answered 404 or 410 (or 401, before
  ds-workers#81).
- `unauthorized`: a 401 from a push service that had accepted a push for
  another subscription.
- `timeouts`: the endpoint kept timing out.

### Rolling back the notifier

ds-workers#81 and #82 (a 401 no longer deletes a subscription by itself) are
deployed together, by themselves, before ds-workers#80 (`web-push` replaced).

- **After each of the two deploys:** there may be only one subscription, so the
  metrics prove little. The test is that the owner receives one push:
  create a personal API token on the Connected apps page (or connect an
  app), and a push reaches each of their subscribed devices within a minute
  or so. Then revoke it.
- **Refusals after ds-workers#80:** roll back to the image with #81 and #82.
  Never go further back while pushes are answered with a 401: an older image
  deletes the subscription on the first one.
- **Deletions climbing:** [stop the notifier](#stopping-the-notifier) first.

No copy of `push_subscriptions` is needed first while ds-workers#81 or later
is running.

### Stopping the notifier

The chart has no value for this: the notifier's `replicas` is fixed at 1. The
HelmRelease has no drift detection, so Flux leaves a manual scale alone, but
the next upgrade sets it back to 1. So suspend the HelmRelease first, which
also holds every other deploy:

```sh
flux -n distant-signal suspend helmrelease distant-signal
kubectl -n distant-signal scale deploy distant-signal-notifier --replicas=0
```

Pushes due meanwhile may be lost; the subscriptions are not. To start again,
pin the image to run, then:

```sh
flux -n distant-signal resume helmrelease distant-signal
kubectl -n distant-signal get deploy distant-signal-notifier -o wide
```

The upgrade starts the notifier on the pinned image. If nothing was pinned,
the resume runs no upgrade: scale the Deployment back to 1 by hand.

### DistantSignalNotifierForwardQueueRetentionOverdue

The oldest row in `notifier_forward_queue`
(`notifier_forward_queue_oldest_age_seconds`, sampled by the notifier after
every forward-queue cycle) is older than the longer of
`aggregator.trainsRetentionDays` and `untrackedTrainsRetentionDays`, plus
`notifierForwardQueue.retentionGraceDays` (30 + 2 days by default).

Since DS-425 the notifier deletes the forward-queue rows it has consumed
(at or below its `notifier_forward_queue` cursor) once they are a day old,
and both gauges (`notifier_forward_queue_rows`,
`notifier_forward_queue_oldest_age_seconds`) count only the rows above the
cursor. Before that nothing deleted a row once read: it went only when the
aggregator pruned its `trains` row, through `ON DELETE CASCADE`, so the
oldest-row age read about 30 days with every row consumed. The table is not
archived (decision 2026-10-08).

An unconsumed row older than the retention window therefore means the
forward-queue loop has not advanced its cursor past it for that long, or the
trains prune removed nothing for a row of a train that is still running. The
loop itself is covered by
[DistantSignalNotifierCycleFailing](#distantsignalnotifiercyclefailing); look
at its cursor and at the prune:

1. [DistantSignalRetentionStepFailing](#distantsignalretentionstepfailing)
   for `task="trains"`, or
   [DistantSignalAggregatorCycleFailing](#distantsignalaggregatorcyclefailing):
   the prune is failing or the aggregator is not running.
2. With the cold archive on in `retain` mode, a failing upload stops the
   trains prune at that batch
   ([DistantSignalArchiveUploadFailures](#distantsignalarchiveuploadfailures)).
3. Check the cursor (`SELECT * FROM notifier_cursor WHERE name =
   'notifier_forward_queue'`) against the oldest row, and that the notifier
   role may delete from the table (`distant_signal_notifier_forward_queue_pruned_total`
   rising, no "could not prune" warnings in its log: ds-core's grants).
4. Otherwise compare the row's train with the prune's cutoff:

   ```sql
   SELECT q.id, q.created_at, t.service_date,
          EXISTS (SELECT 1 FROM train_subscriptions s WHERE s.trains_id = t.id) AS tracked
     FROM notifier_forward_queue q JOIN trains t ON t.id = q.trains_id
    ORDER BY q.created_at LIMIT 5;
   ```

   A recent `service_date` on an old row means a signal was raised long
   before its train ran; that row is pruned with its train, so raise
   `retentionGraceDays` rather than deleting it.

### DistantSignalNotifierForwardQueueLarge

`notifier_forward_queue` holds more than `notifierForwardQueue.maxRows`
rows (`notifier_forward_queue_rows`; 50000 by default) for `largeFor`.
The gauge counts only rows the notifier has not consumed yet (above its
cursor), so this is a backlog: the forward-queue loop is behind or stopped
([DistantSignalNotifierCycleFailing](#distantsignalnotifiercyclefailing)), or
a producer is writing far more signals than usual (trust-consumer, through
its DB sink: check `GROUP BY trains_id` for one train with thousands of
rows, or many rows with no `dedup_key`). Raise `maxRows` only after ruling
both out.

### DistantSignalNotifierLeaveByUnreachable

Off by default (`notifierLeaveByUnreachable.enabled`, and only with
`notifier.leaveReminders.enabled`). At least one of today's remind-me
regular journeys has a usual (or closest) train suggested by the api plan
sweep, a station buffer and leave-by reminders on, and no train picked, and
the notifier can send it no leave-by reminder
(`notifier_leave_reminder_unreachable_occurrences`, set every leave-by cycle,
for `for`, 3h by default).

Background (DS-425): a remind-me occurrence's train leg stays unmatched
until its owner taps "Track this train", and until then the leave-by had no
time, so `notifier_leave_reminder_total` stayed 0 for every result while the
journeys were evaluated every day. Two reasons now keep a reminder from
being possible:

1. `notifier.leaveReminders.usualTrainEnabled` is off (the default), so the
   notifier skips the suggestion-based leave-by. Turn it on once the notifier
   image has LEAVE_REMINDERS_USUAL_TRAIN_ENABLED and the pick reminder's
   new text has been seen in a real push.
2. It is on and the leave-by is still none: the suggested train is
   cancelled in live data (`train_current_state`), which is right, since the
   plan sweep will replace the suggestion or the break path takes over.
   Check the journey:

   ```sql
   SELECT j.id, j.regular_plan_status, j.regular_plan ->> 'reason' AS reason,
          j.regular_plan -> 'choice' ->> 'departure' AS departure
     FROM journeys j
    WHERE j.source_template_id IS NOT NULL
      AND j.regular_plan_status = 'suggested'
      AND EXISTS (SELECT 1 FROM journey_legs l WHERE l.journey_id = j.id
                  AND l.service_date = CURRENT_DATE AND l.train_subscription_id IS NULL);
   ```

The `best` suggestion (the usual train doesn't run and nothing is near it)
never has a leave-by and is not counted.

## ingest rollouts

### DistantSignalIngestRolloutStuck

An ingest Deployment (`ingestRolloutStuck.deployments`: movement-relay,
darwin-relay, trust-consumer, trust-backlog-consumer,
full-coverage-consumer, ingest-writer and every poller) has not finished
rolling out for `ingestRolloutStuck.for` (10m). `reason` says how, from
kube-state-metrics (`distant_signal:ingest_rollout_stuck:reason`):

- `progress_deadline`: its `Progressing` condition is False
  (`ProgressDeadlineExceeded`, after the Deployment's
  `progressDeadlineSeconds`, 600 by default).
- `unavailable`: fewer available replicas than desired. Under Recreate (the
  consumers, the ingest-writer, darwin-relay, the `recreate` pollers) the
  old pod is already gone, so nothing of that workload is running.
- `extra_pods`: more pods than desired, a surge pod that never became
  Ready (movement-relay, and the `surge` pollers, maxSurge 1). The old pod
  keeps running and reading, so this one is a warning, not an outage,
  until someone deletes the old pod. A surge poller's new pod is Ready
  after its first successful cycle or `workerHealth.pollerReadyFallbackSecs`
  (480 s), so for a poller this means the new pod crash-loops or never
  starts ([ingest-rollout.md](ingest-rollout.md#pollers)).

The data waits rather than being lost: Kafka keeps the TRUST and Push
Port records, the Redis streams keep theirs up to `MAXLEN`, and the
consumers resume from their consumer group. A stuck rollout that lasts
long enough to reach those limits is a gap, so fix it, don't wait it out.

1. `kubectl -n distant-signal rollout status deploy/<deployment>` and
   `kubectl -n distant-signal describe deploy/<deployment>`: the condition
   and its message.
2. `kubectl -n distant-signal get pods -l app.kubernetes.io/component=<component>`,
   then the new pod's events and logs: an image that will not pull, a
   failing readiness probe (the schema gate, Postgres, Redis, Kafka
   assignment), a crash loop, or no room to schedule it.
3. If the new version is broken, roll back the chart (revert its image
   digest in ds-deploy) rather than deleting pods: a deleted Recreate pod
   comes back as the same broken version.

## ingest-writer

### DistantSignalIngestWriterDown

The ingest-writer (`ingestWriter.enabled`) has been down for
`ingestWriterDown.for`: its scrape target's `up` is 0, or its Deployment
(`<release>-ingest-writer`) has no available replica. It owns the
train-domain sweeps once `ingestWriter.loops.enabled` is on (schedule-match,
reconciliation, backlog-match, the CORPUS crosswalk), and from phase 3 it
applies the ingest streams. While it is down, new trains stay unmatched to
their schedules and the TRUST backlog is not matched; nothing is lost, the
sweeps catch up when it is back.

1. `kubectl -n distant-signal get pods -l app.kubernetes.io/component=ingest-writer`
   and `kubectl -n distant-signal logs deploy/distant-signal-ingest-writer --previous`:
   a crash loop, an OOM, or a failed start.
2. Not ready but running: it waits at the schema gate until the migrations
   it was built with are applied (the migrate hook Job's logs), then needs
   Postgres (see [DistantSignalPostgresDown](#distantsignalpostgresdown)).
   A `permission denied` (42501) means its role lacks a grant
   (`files/db-grants.yaml`, the role setup Job).
3. Restarting: `/livez` fails when a loop makes no progress for
   `ingestWriter.progressStallSecs`; the log names the loop.
4. While the api still runs its own loops (`API_BACKGROUND_LOOPS` true, the
   default), they keep sweeping; if the api's are already off and the
   writer cannot be fixed quickly, set `API_BACKGROUND_LOOPS=true` on the
   api (the advisory locks keep the two from sweeping at once).

Design: [ingest architecture](https://github.com/Distant-Signal/distant-signal/blob/main/docs/superpowers/specs/2026-10-06-ingest-architecture-design.md#10-the-ingest-writer).

### DistantSignalTrainEventOutboxRejected

trust-consumer writes directly and cannot write
`train_subscriptions`: a resolution, cancellation or reinstatement (and the
later events of the same subscription) waits in `train_event_outbox` for the
ingest-writer's `train_event_outbox` loop (ingest plan 3b.3). The loop
rejected one within `trainEventOutbox.rejected.window`
(`distant_signal_store_train_event_outbox_total{outcome="rejected"}`,
exported at 0 from the writer's start): a data error (SQLSTATE class
22/23); its `tracked_train_id` column not matching its event's (rejected
unapplied, `rejection` starts `tracked_train_id mismatch`: a forged or
corrupt row, so look at what wrote it); or another error on
`INGEST_WRITER_OUTBOX_MAX_ATTEMPTS` (5) ticks (`rejection` starts `failed N
times`; security review L1). The row stays, with `rejected_at` and
`rejection`, for `INGEST_WRITER_OUTBOX_REJECTED_RETENTION_DAYS` (14), then
the loop deletes it; that subscription's change did not land, and later
events of it go ahead.

1. `SELECT id, tracked_train_id, dedup_key, attempts, rejected_at,
   rejection, event FROM train_event_outbox WHERE rejected_at IS NOT NULL
   ORDER BY id;` and the writer's log (`train-event outbox row refused`,
   `failed on every attempt`, `is not its event's`).
2. Fix the cause (usually a migration or a constraint the event breaks),
   then re-queue the row: `UPDATE train_event_outbox SET rejected_at = NULL,
   rejection = NULL, attempts = 0 WHERE id = ...;` (as the writer or the
   owner) before the retention deletes it. The next tick re-applies it;
   every write is idempotent.
3. A row that can never apply: delete it, and check the subscription by
   hand (`train_subscriptions.resolution_status`, `trains_id`).

### DistantSignalTrainEventOutboxStuck

The oldest pending `train_event_outbox` row is older than
`trainEventOutbox.stuck.maxAgeSeconds` (120 s) for `stuck.for`
(`time() - distant_signal_train_event_outbox_oldest_pending_timestamp_seconds`,
which the writer sets each tick; 0 when empty). The loop runs every 5 s, so
the loop is not applying rows: subscriptions stop resolving, cancelling and
reopening, and the queued trains' movements do not land. Critical.

1. [DistantSignalIngestWriterDown](#distantsignalingestwriterdown): the writer
   must be up with `ingestWriter.loops.enabled`.
2. The writer's log for `train-event outbox apply failed`: a transient error
   (Postgres, a lock timeout) on one row counts an attempt on it and retries
   next tick; at `INGEST_WRITER_OUTBOX_MAX_ATTEMPTS` (5) the row is rejected and
   the rest go ahead. A
   `permission denied` (42501) means the writer role lacks SELECT, UPDATE
   or DELETE on `train_event_outbox` (`files/db-grants.yaml`, the role setup
   Job).
3. There is no `http` sink to fall back to since release B (ingest phase
   5): the rows wait in the outbox and are applied once the loop runs again.

### DistantSignalWriterLoopStale

A background loop's newest successful run
(`distant_signal_loop_last_success_timestamp_seconds{cycle}`, max over the
api and writer replicas) is older than `writerLoopStale.maxAgeSeconds`
(1800 s; `maxAgeSecondsByCycle` for the hourly `ingest_dedup_prune`), for
`for`. The gauge is the process start until the loop's body succeeds, so a
loop that fails every tick ages from the start. The canary is left out
(`excludeCycles`): its failures are the database's. Renders with
`ingestWriter.loops.enabled`.

1. `distant_signal_loop_ticks_total{loop="<cycle>"}` by `outcome`: `failed`
   (the body errors: the writer's log names the loop and the error),
   `skipped` (another process holds the lock: is that process healthy?) or
   `lock_error` (the lock session cannot reach Postgres).
2. No ticks at all: [DistantSignalWriterLoopUnowned](#distantsignalwriterloopunowned)
   or [DistantSignalIngestWriterDown](#distantsignalingestwriterdown).
3. A sweep that fails on a data error keeps failing on the same rows: fix
   the row (the log has its key) rather than restarting.

### DistantSignalWriterLoopUnowned

No process holds a loop's advisory lock
(`sum by (loop) (distant_signal_loop_lock_held) < 1`) for
`writerLoopUnowned.for` (15m; `forByLoop` for the hourly
`ingest_dedup_prune`, which a new replica only takes on its next hourly
tick). The gauge is 1 on the holder and registered at 0 on every process
that runs the loop, so the loop is running nowhere. Renders with
`ingestWriter.loops.enabled`.

1. The writer's lock session: `SELECT pid, application_name, state FROM
   pg_stat_activity WHERE application_name =
   'distant-signal-ingest-writer-locks';` and `SELECT * FROM pg_locks WHERE
   locktype = 'advisory';`. A session another process opened and left
   idle-in-transaction can hold the lock without running the loop.
2. `distant_signal_loop_ticks_total{loop, outcome="lock_error"}` rising:
   the lock session cannot reach Postgres.
3. Every replica is skipping (`outcome="skipped"`) while none holds: a
   stale session outside the writer holds the key; terminate it
   (`pg_terminate_backend(pid)`).

### DistantSignalIngestApplyWritesNothing

Over `ingestApplyWritesNothing.window` (15m) the writer applied entries of a
stream (`ingest_stream_consumed_total{outcome=~"applied|rejected"}`) but its
handlers wrote no row (`ingest_stream_row_writes_total{outcome="written"}`
did not move), for `for`. Every row was unchanged or refused by the ordering
guard as older than the stored one, so the stream is acknowledged but
Postgres is not changing. `ds:ingest:reference` (the daily TOC list, which
usually changes nothing) is excluded (`excludeStreams`). So are the
once-a-day catalogue streams (`dailySnapshotStreams`, default
`ds:ingest:ioi-nir` from poller-nir-stations and `ds:ingest:ioi-gtfs`): they
apply a couple of entries a day whose rows are normally unchanged, so this
alert would fire for 15 to 20 minutes after every post, and a window long
enough to span a post would fire all day. A feed that stops posting or
stops landing is caught by `DistantSignalIngestSourceStale` on
`island_of_ireland_*_nir` and `island_of_ireland_*_gtfs` instead (2 days, see
`ingestSourceStale.maxAgeSeconds`). A stream whose handlers do not record
`row_writes` never fires. To add another once-a-day stream, list it in
`dailySnapshotStreams` and make sure it has a freshness source in
`ingestSourceStale.maxAgeSeconds`.

1. `ingest_stream_row_writes_total{stream, outcome="skipped"}` rising: the
   guard refuses the rows. A producer's clock behind the stored rows' times
   (compare `produced_at` in `XREVRANGE <stream> + - COUNT 1` with the
   rows' `polled_at` / `computed_at`), or a replay of old entries (a
   re-injection, a restored stream).
2. The rows are identical every time: the producer is sending a frozen
   snapshot (its upstream stopped changing); check the poller's log.
3. `INGEST_WRITER_CHANGED_ROWS_ONLY` only affects
   `station-full-coverage-samples`; the stream's other schemas still write.

### DistantSignalIngestSourceStale

An `ingest_freshness` row (`distant_signal_ingest_freshness_timestamp_seconds{source}`,
which the writer reads every 60 s; recorded as
`distant_signal:ingest_freshness_age:seconds`) is older than its
`ingestSourceStale.maxAgeSeconds` entry, for `for`. Whichever path records
it (an api route, a direct writer, a stream handler), the source's data has
not landed for that long. Defaults: `incidents` and `tfl` 15 min (polled
every 5 min), `stations` and `tocs` 2 days (daily), the stream-only sources
(`station-samples`, `full-coverage-stats`, `full-coverage-window-stats`;
written every minute or so) 30 min, `station-full-coverage-samples` 26 h
(full-coverage-consumer sends it once a day, at rail-day close, 02:00 UTC,
so its row is up to a day old by design; at 30 min it fired every night
from about 02:30), the island-of-Ireland catalogues 2 days (daily; one source per table
and network: `island_of_ireland_{stations,lines}_gtfs` from
poller-irish-rail-gtfs, `_nir` from poller-nir-stations),
`island_of_ireland_station_samples_live` 30 min (Iarnród Éireann's live
boards from poller-irish-rail-live, every 5 minutes, while
`ds:ingest:ioi-live` applies; DS-363),
`darwin-pushport` 15 min (the Darwin Push Port, DS-152), and `tfl-stops`
and `tfl-line-routes` 2 days (poller-tfl's daily jobs, while
`ds:ingest:tfl-stops` applies; `tfl-line-routes` is written only while
`pollers.tfl.stops.routes`). The stream-only
ones are checked only while the writer applies their stream
(`whileStreamApplies`): their rows are written only on the stream path.
The unsuffixed `island_of_ireland_stations`/`_lines` sources that writers
recorded before the per-network split are gone: migration
`20261010100100` deletes their rows and the writer may no longer write
them.

1. The source's poller: [DistantSignalPollerFailing](#distantsignalpollerfailing)
   / [DistantSignalPollerStale](#distantsignalpollerstale), its log.
2. Its sink: a direct writer's `db_writes_total`; a stream producer's
   stream alerts
   ([DistantSignalIngestStreamStalled](#distantsignalingeststreamstalled)).
3. A stream source whose stream is `off`: its row stops
   moving for good; drop its `whileStreamApplies` entry only if the stream
   stays in `apply`.
4. `island_of_ireland_station_samples_live`: poller-irish-rail-live's log
   (a failing `getStationDataByCodeXML` cycle, or the station code list
   it samples coming back empty, sends nothing) and
   `ds:ingest:ioi-live`'s stream alerts. The writer records it only for a
   non-empty `ioi-station-samples/1` batch; the hourly
   `ioi-live-stations/1` list on the same stream does not move it.

## database

### DistantSignalDbPoolAcquireTimeouts

A component's Postgres pool timed out handing out a connection within
`dbPoolAcquireTimeouts.window` (10m)
(`distant_signal_db_pool_acquire_timeouts_total`, `ds_store::pool`'s
`acquire`/`begin`; registered at 0 by every service whose pool records
`db_pool_*`). Every connection was in use for the whole `acquire_timeout`
(5 s by default), so that request, write or loop tick failed.

1. `distant_signal_db_pool_connections{state="in_use"}` against
   `distant_signal_db_pool_max_connections` for the component: pinned at the
   maximum means slow queries or a leak; `pg_stat_activity` filtered on its
   `application_name` shows what they run.
2. Long-running statements (a sweep, a publish) holding connections: the
   component's log, `pg_stat_activity.query_start`.
3. Raising the pool (`*.database.maxConnections`) needs its role's
   connection limit and Postgres's `max_connections` to allow it (spec §6.6).

### DistantSignalDirectWritesFailing

A direct writer (`INGEST_SINK=db`) has failed every write of one operation
over `directWritesFailing.window` (15m), for `for` (30m):
`distant_signal_db_writes_total{operation, outcome}` rose for `timeout`,
`transient` or `rejected` and not for `ok`. `busy` (another publisher holds
the work) is not a failure. Recorded as
`distant_signal:db_writes_failing:increase`.

- `timeout`: a statement hit its `statement_timeout`; the batch is too big
  or the database too slow. Check `pg_stat_activity` and the component's
  `db_write_seconds`.
- `transient`: lost connections, pool timeouts, deadlocks. See
  [DistantSignalPostgresDown](#distantsignalpostgresdown) and
  [DistantSignalDbPoolAcquireTimeouts](#distantsignaldbpoolacquiretimeouts).
- `rejected`: the data itself is refused (SQLSTATE 22/23), and retrying
  the same data fails the same way. The log has the constraint; a
  `permission denied` (42501) counts as transient and means a missing grant
  (`files/db-grants.yaml`).

There is no HTTP path to fall back to since release B (ingest phase 5):
fix the write, or roll back to the previous chart release and images
([runbook](https://github.com/Distant-Signal/ds-ingest/blob/main/docs/ingest-phase5-runbook.md)).

## ingest streams

The `ds:ingest:*` Redis streams (ingest spec §7, §14.2; plan 3a.4): the
pollers and full-coverage-consumer XADD snapshots, and the ingest-writer
applies them to Postgres through one consumer group, `ingest-writer`. The
metrics are `crates/ingest-stream`'s (`src/metrics.rs`, labelled `stream`).
These alerts render with `ingestWriter.enabled` and their
`metrics.prometheusRule.ingest*` toggles, and stay silent until a stream is
on: their series do not exist before. Dead letters, inspection and
re-injection: [ingest-streams-deadletter](https://github.com/Distant-Signal/ds-ingest/blob/main/docs/ingest-streams-deadletter.md).

The usual first steps: the writer's log (`kubectl -n distant-signal logs
deploy/distant-signal-ingest-writer`), filtered on the stream; and the
group's view in Redis (`XINFO GROUPS <stream>`, `XPENDING <stream>
ingest-writer`).

### DistantSignalIngestStreamBacklog

A stream's oldest pending entry
(`ingest_stream_oldest_pending_age_seconds`) is older than
`ingestStreamBacklog.oldestPendingAgeSecs` (600), or its unread
(`ingest_stream_lag`) plus delivered-but-unACKed (`ingest_stream_pending`)
entries are over `warningRatio` (0.5) of its `MAXLEN ~` cap (warning) or
over `criticalRatio` (0.8) (critical), for `for`. Recorded as
`distant_signal:ingest_stream_behind:ratio`, with each stream's cap from
`ingestStreamBacklog.maxlen` (keep in step with
`crates/ingest-stream/src/budget.rs`). One alert name, two severities: the
warning (recorded as `distant_signal:ingest_stream_backlog:warning`) is
left out for a stream whose critical is firing (its `ALERTS` series), so a
stream past `criticalRatio` reports as critical only.

At the cap, the oldest entries are trimmed before they are applied
(`ingest_stream_consumed_total{outcome="trimmed"}` counts the pending ones).
For the snapshot streams only the newest snapshot matters for correctness,
so a trim loses history granularity, not current state.

1. A transient failure retries the same entry forever, in order: the log
   says "failed transiently; left pending". Usually the database (see
   [DistantSignalPostgresDown](#distantsignalpostgresdown)); a
   `permission denied` is a missing grant.
2. An entry of an unknown schema version also stays pending: see
   [DistantSignalIngestUnsupportedSchema](#distantsignalingestunsupportedschema).
3. A slow writer (high `ingest_stream_handler_seconds`): look at the
   database's load.
4. No consumer at all: [DistantSignalIngestWriterDown](#distantsignalingestwriterdown),
   or that stream is `off` in the writer while its producer writes.

### DistantSignalIngestStreamStalled

The producers' XADDs to a stream succeeded within
`ingestStreamStalled.stallAfterSecs` (about 3x the stream's cadence), but
the writer last applied an entry of it longer ago than that
(`time() - ingest_stream_last_applied_timestamp_seconds`, recorded as
`distant_signal:ingest_stream_unapplied:seconds` while over), for `for`.
Data is reaching Redis and not Postgres: pages go stale.

A duplicate counts as applying. A
writer that has applied nothing since it started has no last-applied
series and does not fire this; the backlog alert covers it. Work through
[DistantSignalIngestStreamBacklog](#distantsignalingeststreambacklog)'s
steps; the writer's `/livez` also fails once a stream task makes no
progress for `ingestWriter.progressStallSecs`.

### DistantSignalIngestDeadLetters

The writer moved entries to the stream's dead-letter stream
(`ds:dlq:<domain>`; `ingest_stream_dead_lettered_total{stream,reason}`)
within `ingestDeadLetters.window`. Reasons: `poison` (the handler refused
the whole entry: an unknown schema name, or a data error), `undecodable`
(a broken envelope or body), `oversize` (a body over 1 MiB),
`rejected_rows` (the entry was applied, but some rows were refused and only
those were dead-lettered). This should stay at 0. Inspect, fix, re-inject
or delete: [ingest-streams-deadletter](https://github.com/Distant-Signal/ds-ingest/blob/main/docs/ingest-streams-deadletter.md).

### DistantSignalIngestDeadLetterExpiring

A dead-letter stream's oldest entry (`ingest_stream_dlq_oldest_age_seconds`)
is within `ingestDeadLetterExpiring.warnBeforeSecs` (4 h) of
`retentionSecs` (7 days), after which the writer's hourly `MINID` trim
deletes it. Re-inject it or decide it can go, before then:
[ingest-streams-deadletter](https://github.com/Distant-Signal/ds-ingest/blob/main/docs/ingest-streams-deadletter.md#retention).

### DistantSignalIngestUnsupportedSchema

The writer left an entry pending because it does not know its schema
*version* (`ingest_stream_consumed_total{outcome="unsupported_schema"}`): a
producer was rolled out before the writer that understands its new
schema. The stream is blocked behind that entry (entries apply in order),
so this is critical. Roll the ingest-writer forward to a build that has the
schema (spec §13.3: writer first, then producers), or roll the producer
back. Nothing is lost while the entry stays pending, up to the stream's
`MAXLEN`. Do not `XACK` it by hand.

After `ingestWriter.unsupportedDeadlineSecs` (1 h by default; by the
entry's id time or by how long the writer has retried it, whichever is
longer) the writer dead-letters the entry with reason
`unsupported_expired` and moves on (security review L6), and
[DistantSignalIngestDeadLetters](#distantsignalingestdeadletters) fires
instead. A snapshot entry lost that way is replaced by the producer's next
one once the writer understands it; to apply it anyway, roll the writer
forward and re-`XADD` its fields from the dead-letter stream.

### DistantSignalIngestProducerXaddFailing

Every XADD to a stream failed over `ingestProducerXaddFailing.window`
(`ingest_stream_produce_total`: some `outcome!="ok"`, none `ok`). The
outcome label says why: `down` (Redis unreachable or loading), `oom`
(Redis at `maxmemory`), `noauth` or `noperm` (the producer's ACL user or
password, `redis.acl`), `misconf` (a failed RDB/AOF write), `error`. A
snapshot producer keeps only its newest snapshot, retries with backoff,
and reports readiness `stream_unavailable`.

1. The producer's log (the poller named by the failing pod).
2. Redis: `INFO memory`, `INFO persistence`, and `ACL LOG` for a refused
   user.
3. With `oom`, see also
   [DistantSignalIngestStreamMemoryHigh](#distantsignalingeststreammemoryhigh).

### DistantSignalIngestStreamMemoryHigh

The ingest streams and their dead-letter streams together use over
`ingestStreamMemoryHigh.ratio` (0.75) of `budgetBytes` (576 MiB: D5's
512 MiB, raised for the TfL timetable stream) of Redis
(`sum(ingest_stream_bytes)`, the `MEMORY USAGE` of each stream and its
dead-letter stream). Every stream at its cap is about 426 MB worst case, so a breach means a cap or an entry size is larger than budgeted
(`crates/ingest-stream/src/budget.rs`). Look at the per-stream values, then
fix the backlog or drain dead letters
([ingest-streams-deadletter](https://github.com/Distant-Signal/ds-ingest/blob/main/docs/ingest-streams-deadletter.md)). Redis's
`maxmemory` is shared with movement-events: at it, every XADD fails with
OOM.

### DistantSignalIngestClockSkew

The writer clamped an observed time to its own `now() + 2 min`
(`ingest_stream_observed_at_clamped_total{stream,schema}`; D13, spec §7.8)
within `ingestClockSkew.window` (15m, firing on any clamp). A single clamp
is a blip; a clamp in every window for hours is a producer whose clock is
wrong, or one stamping times it should not (the Darwin handler clamps too). A producer stamped `produced_at` (or a row
time) more than 2 minutes in the future: its node's clock is ahead of the
writer's. The clamp keeps the ordering guard working (a row stamped in the
future is overwritten by the next snapshot), so data is not blocked, but
that producer's freshness and history times are off. Compare the clocks
(`date -u` in the producer and writer pods; NTP on the nodes). The cluster
is a single node today, so this should not fire.

## users

### DistantSignalUserSignupSpike

api created more than `userSignupSpike.threshold` user accounts within the
window. Sign-up is open to any account the IdP admits (in production, any
Discord account through Authentik's Discord source), so a burst is real growth
or scripted sign-ups (spam, abuse of `/chat` or the MCP). Look at the newest
rows in `users` and the IdP's enrolment log. To stop it, restrict the IdP's
enrolment (e.g. bind the application to a group), then revoke the unwanted
sessions: [session revocation](https://github.com/Distant-Signal/ds-api/blob/main/docs/session-revocation.md).

### DistantSignalLoginMissingNameClaims

At least `loginMissingNameClaims.threshold` logins within the window carried
an ID token with neither a name (`name`, `given_name`, `family_name`) nor a
username (`preferred_username`, `nickname`). The IdP always sends
`preferred_username` while its profile scope mapping works, so this is that
mapping broken, as on 2026-11-06 when `ds-sso` sent no name claims. The api
keeps each returning user's stored name and username (it logs a WARN with
the user id), but a new user is created with neither and shows as
"A member". Check the IdP's scope mappings for the Distant Signal
application and that the api still requests the `profile` scope. Users
created while it fired get their names at their next login after the fix.

## bank holidays

### DistantSignalBankHolidaysStale

Renders only with `api.bankHolidays.enabled`. The bank holidays sync
(ds-api's `bank_holidays_sync`: the api's loop, one replica at a time, or
with `api.bankHolidays.cronjob.enabled` the `bank-holidays` CronJob)
fetches GOV.UK's bank holidays JSON (`api.bankHolidays.url`) for the whole
service, and regular journeys skip each owner's bank holidays from
`bank_holidays`. The gauges the alert reads
(`distant_signal_api_bank_holidays_*`) come from the api replicas, which
read them from the table whoever fetched. It
fires when there has been no good fetch for `bankHolidaysStale.maxAgeHours`
(or none yet), or when the latest holiday known is under `minDaysAhead`
days away (GOV.UK publishes about two years ahead, so a near end means the
fetches stopped long ago). The stored holidays are kept on any failure, so
nothing breaks until the last known date; after it, regular journeys mint
on bank holidays again.

Check the logs (the api's, or with the CronJob its Jobs':
`kubectl logs -n distant-signal job/<job_name>`) for `bank holidays fetch failed` (transport, status,
size) or `bank holidays response refused` (a division missing, too few
events, a bad date), and `distant_signal_api_bank_holidays_sync_total{result}`.
The one-row `bank_holidays_sync` table has the last attempt, its result and
the last success. A `fetch_failed` run is usually egress (the api's
NetworkPolicy internet rule, DNS) or GOV.UK being down; an `invalid` run
means GOV.UK changed its format, which needs an api fix. A failed fetch is
retried hourly by the loop, or at the CronJob's next run (every six hours
by default). With the CronJob, a failed run also raises
[DistantSignalScheduledJobFailed](#distantsignalscheduledjobfailed) at once,
and [DistantSignalScheduledJobStale](#distantsignalscheduledjobstale) if
runs stay failed past 1.5 schedule intervals; this alert is the slower
one, on the table itself.

## operator names

### DistantSignalOperatorCodeUnnamed

The api's gauge `distant_signal_operator_codes_unnamed{code}` has a series
only while a timetable operator code has no display name, refreshed every 30
minutes; its value is the code's future `schedule_services` rows. Add the
code to ds-api's `crates/api/reference-data/operator-names.csv` and deploy
the api; the series disappears at the next refresh.

## tracked stop boards

### DistantSignalTrackedBoardUnreadable

The api could not decode a stored station board of a tracked stop and left it
out (`distant_signal_api_tracked_board_unreadable_total{kind}`; `departure` is
`tracked_stop_boards`, `arrival` is `tracked_stop_arrival_boards`). The page
still loads, but the stop can lack a platform or a time. The counter goes up at
every read, so one bad board can count many times. A board that no page reads
doesn't count, so the alert keeps firing for 24 hours after the last one
(`keepFiringFor`). That it cleared doesn't mean that the boards can be read.

1. The api's "skipping a departure board that does not decode" or "skipping an
   arrival board that does not decode" warnings name the train, the date, the
   station and the error.
2. The same error on many trains means that the format changed: compare the api
   with the ingest-writer that writes the boards, and which of the two was
   deployed last. Roll that one back, or deploy an api that reads both formats.
   The rows are kept, so they are read again then.
3. One train only: a bad row. It normally goes after 14 days, but can stay for
   up to 300 days while a journey holds its train, and the alert can come back
   until then.

## cold archive

Details: [cold archive](https://github.com/Distant-Signal/ds-workers/blob/main/docs/cold-archive.md).

### DistantSignalArchiveUploadFailures

The aggregator failed cold-archive batch uploads or verifications
(`aggregator_archive_upload_failures_total`). With `failurePolicy: retain` the
`trains` table grows past its retention window while this fires; with
`delete`, rows are pruned without an archive. Check the object store and the
aggregator's "archiving a trains batch failed" logs.

### DistantSignalArchiveStale

No trains archive cycle has succeeded for `maxAgeSeconds` (6h by default):
`aggregator_archive_last_success_timestamp_seconds{cycle="trains"}` has not
moved. The gauge is set at aggregator start and after each cycle that neither
returned an error nor failed an upload. A cycle with nothing due counts as a
success. So this fires when every cycle fails, or when the retention task has
stopped.

1. Check `aggregator_archive_cycles_total{result="failure"}` and
   `aggregator_retention_errors_total{task="trains"}`. A rising
   `retention_errors` means a database error. Look in the aggregator's
   "retention step failed" logs with `task=trains`.
2. Rising upload failures (DistantSignalArchiveUploadFailures) mean the object
   store is the cause. See that entry.
3. If neither counter moves, the retention loop is stuck. Look for a long
   `aggregator_retention_duration_seconds` or a blocked query in
   `pg_stat_activity`. A restart resets the gauge to the start time, so the
   alert clears for 6h even if nothing is fixed.

Under `failurePolicy: retain`, `trains` and its children grow past retention
while this fires.

### DistantSignalArchiveBatchChurn

More than `threshold` (10 by default) archive batches changed between their
export and their delete within `window` (6h)
(`aggregator_archive_batches_changed_total`). Each changed batch is left in
place, and the run stops there. The next run re-exports it and overwrites the
same keys. Occasional churn is normal: someone subscribes to an old train, or
a late TRUST message lands on one. A steady rate means something keeps
writing to `trains` rows, or to their `train_movement_events`,
`train_current_state` or `train_reasons` rows, past their retention. Each
run then re-uploads the same batch without pruning it.

Check the aggregator's "a trains batch changed between its archive export and
its delete" warnings for the `service_date` and `first_id`. Then find what
writes to those rows: a backfill script, or a consumer replaying an old
backlog. If the writes are legitimate and finite, wait for them to finish.

### DistantSignalRetentionStepFailing

One aggregator retention step failed at least `minErrors` times (2 by
default) within `window` (2h): `aggregator_retention_errors_total{task}`.
Retention runs every `aggregator.pollIntervalSecs` (60s), so two consecutive
failed passes are enough to fire. A single transient failure does not. Every
step has its own error scope, so the other steps keep running. The failing
step's table keeps growing past its window until the step succeeds. Some of
those windows are licensing obligations: `trust_event_backlog` (1 day) and the
LDBWS-derived `daily_stats`, `half_hourly_stats` and coverage stats.

1. Find the error in the aggregator's "retention step failed" logs for the
   alert's `task`.
2. A statement timeout usually means a large backlog after an outage. It
   clears as later passes catch up. A lock wait points at a long transaction
   in `pg_stat_activity`. "relation does not exist" means the migrations
   are behind the aggregator image.
3. For `task="trains"` with the cold archive on, also see
   DistantSignalArchiveStale. Upload failures do not count here; only
   database errors do.

### DistantSignalPinnedTrainDataLost

`aggregator_pinned_trains_missing_data{kind}` has been above 0 for 6h
(`metrics.prometheusRule.pinnedTrainsMissingData`), or
`aggregator_bound_legs_without_train{state="unsnapshotted"}` is above 0
(reported as kind `legs_no_train`): a bound journey leg whose
train row is gone and that has no snapshot, so its timetable and outcome
are lost. Find the leg from the aggregator's ERROR log; `state="snapshotted"`
legs are safe and never alert. The first gauge counts bound,
schedule-matched GB trains from 2026-11-22 on whose ordinary retention
(`aggregator.trainsRetentionDays`) has expired but that lack
`schedule_services`, `schedule_destination_departures`, `calling_points` or
`current_state` data, one series per `kind`. Such a train is pinned by its
journey leg, so its data should still be there: some of it was lost. These
kinds only count trains past their ordinary retention, so they cannot rise
before about February 2027.

`kind="train"` also covers a journey's earlier versions: it counts the trains
of every version, from 2027-01-12 on, whose `trains` row is gone, and with it
their movements and outcome. The other kinds cover current legs only.

A train cancelled in the timetable has no schedule rows, without any loss: a
cancelled schedule is never published. The gauge leaves out a train with no
schedule row of any kind, no movement and no Darwin service that still makes a
call, and `current_state` counts only trains with movements, so a bus never
does. Any other train it counts most likely lost something. If all three
schedule kinds are up for the same train, check first whether it was cancelled
in the timetable: a stored cancellation, or a Darwin service that was never
marked cancelled, still counts it. The gauge can miss a train with no movement
that Darwin doesn't have running, so if the alert fires, the loss may be wider
than the count.

Do not delete anything, and do not roll the aggregator back: an image from
before earlier versions were pinned deletes their trains older than 14 days at
its next retention run, for good. Check:

1. The aggregator's ERROR logs for the alert's `kind`: a failing retention
   step or pin check
   ([DistantSignalRetentionStepFailing](#distantsignalretentionstepfailing)).
2. `TRAINS_SNAPSHOT_GUARD_MAX_DAYS` (default 600, no chart value): a train
   older than it is no longer pinned.
3. The ds-workers pin rule that exempts the trains of every version of a
   journey from the prune (ds-core's view `journey_version_trains`), and
   whether the journey still exists.
4. For `kind="train"`, whether an aggregator image from before that rule ran
   in the meantime.

### DistantSignalIrishHistoryForcedPrune

The ingest-writer pruned Irish board history rows (`table` label) that a
tracked journey still held, because they were past the 600-day bound
(`ingest_writer_ioi_history_forced_total{table}` rose within
`irishHistoryForcedPrune.window`, 1d). This is data loss by the bound, not
a fault: the journey was held longer than the history is kept. Read the
ingest-writer's WARN log for the rows, and see
[its "Forced prunes" paragraph](https://github.com/Distant-Signal/ds-ingest/blob/main/docs/irish-board-history.md).

### DistantSignalArchiveExpiryErrors

Cold-archive expiry runs have failed, with no clean run since, for
`failingFor` (3h). `aggregator_archive_expiry_consecutive_failed_runs` counts
them and goes back to 0 at a clean run. A failed run is retried after 5
minutes, then 10, 20, 40 and every 60, so a fault that ends within about two
hours never gets this far. The alert fires 3h after the first failed run, or up
to 7h after the last clean one if that is later, as a clean run in the last 4h
keeps it quiet. A fault is only seen at the next run, up to
`archive.expiry.intervalSecs` after it starts. Expired objects may stay until a
run is clean.

1. `sum by (stage) (increase(distant_signal_aggregator_archive_expiry_errors_total[6h]))`:
   - `list`: the object store is unreachable or refuses the LIST.
   - `delete`: it refuses or fails DELETEs. Check the credentials' rights.
   - `refused`: see
     [DistantSignalArchiveExpiryRefusedKey](#distantsignalarchiveexpiryrefusedkey).
2. The aggregator's "archive expiry" logs name the keys (the first 20 a run)
   and, on "failures not yet cleared by a clean run", the next try
   (`retry_in_secs`).
3. No new errors, and `retry_in_secs` is hours: the retry is waiting for delete
   allowance. A failed run and its retries share
   `archive.expiry.maxDeletesPerRun`, so a run that spent it, or a retry that
   ran out before it got through every expired object, waits for up to
   `archive.expiry.intervalSecs` before a run can settle the failure. The alert
   stays on until then and clears by itself if that run is clean. Nothing needs
   doing unless it fails too. Don't restart the aggregator to skip the wait: it
   forgets what was spent, so it could delete up to twice the cap.
4. `retry_in_secs` was short but no "archive expiry run complete" followed: the
   retry is stuck. See
   [DistantSignalArchiveExpiryStalled](#distantsignalarchiveexpirystalled).

See [object expiry](https://github.com/Distant-Signal/ds-workers/blob/main/docs/cold-archive.md#object-expiry).

### DistantSignalArchiveExpiryStalled

No expiry run has been clean for `archive.expiry.intervalSecs` plus 6h (at
least 30h), or none is on record, and none has reported a failure, for
`stalledFor` (6h). A run is stuck, or is taking many hours. Just after expiry is
first enabled no earlier run is on record, so the alert then means the first
run has taken over 6h.

1. The aggregator's log: "archive expiry run complete" is the end of a run.
   Look for the last one, and for "archive expiry" lines after it.
2. `increase(distant_signal_aggregator_archive_expiry_objects_deleted_total[1h])`:
   above 0 means a slow run that is still deleting. Wait, or lower
   `archive.expiry.maxDeletesPerRun`.
3. Nothing is moving: check the object store, then restart the aggregator, which
   starts a new run at once.

This alert and DistantSignalArchiveExpiryErrors read metrics from the
aggregator, so neither sees a pod that dies before its first scrape. If no pod
lives long enough to be scraped, both go quiet a few hours after the last
sample, and so does
[DistantSignalAggregatorCycleFailing](#distantsignalaggregatorcyclefailing).
Only your cluster's own crash-loop alert, if any, catches that.

### DistantSignalArchiveExpiryRefusedKey

The check right before each DELETE refused a key
(`aggregator_archive_expiry_errors_total{stage="refused"}`). The key was not
deleted. The aggregator lists only keys that pass the same layout and date
checks and refuses to start on a protected prefix, so a refusal is a bug: read
the "refusing to delete a key" log lines and fix it in ds-workers. If in doubt
set `archive.expiry.dryRun: true` meanwhile. The alert lasts until the pod that
refused the key is replaced, plus `archive.expiry.intervalSecs` + 2h.

### DistantSignalArchiveExpiryUnmatchedKeys

Expiry listed keys under an archive table prefix that do not match the archive
layout (`aggregator_archive_expiry_skipped_unmatched_total{table}`) within the
last `archive.expiry.intervalSecs` + 2h. They are never deleted. Something other
than the aggregator writes there, or the prefix is shared; the aggregator logs
the first keys each run. It clears that long after the last run that saw one.

### DistantSignalArchiveExpiryCapReached

An expiry run within the last `archive.expiry.intervalSecs` + 2h found more
expired objects than it could delete: `archive.expiry.maxDeletesPerRun`, or, for
the retry of a failed run, what was left of it (in dry-run: would have).
Expected once after a long outage or a retention cut; otherwise check
`aggregator_archive_expiry_candidates` before raising the cap.

### DistantSignalArchiveExpiryOverdue

The oldest archived `service_date`
(`aggregator_archive_oldest_service_date_seconds{table}`) is older than
`archive.expiry.retentionDays` plus `overdueGraceDays`. Expiry is not running,
is failing, or is still in dry-run (`aggregator_archive_expiry_dry_run` is 1):
switch `archive.expiry.dryRun` off.

## schedule pipeline

### DistantSignalScheduleReferenceNotSeeded

schedule-reference has been waiting to read its last completed publish
(`schedule_reference_publishes`, from Postgres), so it publishes nothing
(`schedule_reference_seeded` is 0). Check Postgres and its role
(`distant_signal_schedule_reference`); the container's warn log names the
error.

As a CronJob (`scheduleFeed.reference.mode: cronjob`): no run has read its
marker for `cronNotSeededAfter` (1h: the schedule's 30-minute interval plus
`notSeededFor`), from the ingest-writer's
`schedule_reference_recorded_signal_timestamp_seconds{kind="seeded"}` (each
run records it in `schedule_reference_signals` once it has read the
marker). Every run fails before it publishes; DistantSignalScheduledJobFailed
fires alongside. Read the newest Job's log
(`kubectl logs -n distant-signal job/<job>`). Quiet while the CronJob is
suspended. If the writer is down its own alerts fire and this one goes
quiet (no series).

### DistantSignalScheduleFeedZipRejected

schedule-ingest refused to extract an uploaded CIF delivery zip: over
`MAX_EXTRACTED_BYTES` or `MAX_ZIP_ENTRIES`, or an entry that inflates past
what it declares (PL-5). The timetable is not refreshed until a new upload
replaces it. The ingest container's error log names the reason.

### DistantSignalScheduleFeedOldExtract

The CIF extract in use was generated more than `oldExtractWarningDays` (3,
warning) or `oldExtractCriticalDays` (14, critical) days ago
(`schedule_feed_accepted_extract_generated_seconds`, which schedule-ingest
reads back from the volume after a restart). Timetable changes made since
then are missing.

The usual cause is a supplier pause, for example over Christmas: the last
extract is delivered again every night, accepted and published as usual, and
`schedule_feed_old_extract_accepted_total` counts it. The alert clears with
the first newer extract.

A silent day or two doesn't fire it. The feed may send nothing at all on
Christmas Day, and after two missed nights the next extract still arrives
within the hour the alert waits. The delivery alerts, at 30 hours, do fire
([DistantSignalScheduleFeedMarkerStale](#distantsignalschedulefeedmarkerstale)).

1. Is it a holiday? Then a warning needs nothing more.
2. Is something still being delivered? If not, the delivery alerts
   ([DistantSignalScheduleFeedMarkerStale](#distantsignalschedulefeedmarkerstale))
   fire too: follow those.
3. Is a newer extract being refused? See
   [DistantSignalScheduleFeedZipRejected](#distantsignalschedulefeedziprejected).
4. Otherwise ask the supplier why nothing newer has come.

### DistantSignalScheduleFeedIngestRejected

schedule-ingest extracted a CIF delivery but its ingest record was refused
as bad data (a SQLSTATE class 22/23 data error), so schedule-reference
never sees it. It is not retried until a new upload replaces it. The ingest
container's error log names the reason.

### DistantSignalCorpusRejected

schedule-ingest refused a CORPUS extract (not gzip, not the TIPLOCDATA JSON,
too few rows, a row without an NLC, or over the decompression cap) and moved
it to `/data/schedule-feed/corpus/rejected/`. `corpus_locations` keeps the
previous delivery. The ingest container's error log names the reason. The
counter carries a `format` label (`json` for `CORPUSExtract.json.gz`, `xml`
for the `NLC*.xml.gz` snapshot); a file of the non-preferred format is
checked too, so this can fire for a format that is not being loaded.

### DistantSignalCorpusFormatDrift

A file named like Network Rail's NLC XML CORPUS feed (`NLC*`) sits in the SFTP
landing folder but is not `.xml.gz`. NWR's delivery format may have changed
(an uncompressed `.xml`, a zip, another serialisation). schedule-ingest never
loads, moves or deletes such a file, so `corpus_locations` keeps the previous
delivery. It counts `schedule_feed_corpus_failures_total{stage="drift"}` on
every poll while the file is there (and sets
`schedule_feed_corpus_format_drift_files` to how many there are), so the alert
fires on the first poll that sees one and clears `corpusFailingWindow` (30m)
after the file is removed.
The ingest container's warning names the file. Inspect it
(`kubectl exec deploy/distant-signal-schedulefeed -c ingest -- ls -l
/data/schedule-feed/incoming`); if the format really changed, the parser
(`crates/schedule-ingest/src/corpus_xml.rs`) needs updating. Then delete the
file from the landing folder.

### DistantSignalCorpusLoadFailing

schedule-ingest keeps failing at one CORPUS `stage`
(`schedule_feed_corpus_failures_total{stage}`, at least
`corpusFailingMin` times within `corpusFailingWindow`, 3 in 30m by
default). It retries every poll (120s), and `corpus_locations` keeps the
previous delivery meanwhile. This is a real failure, not a quiet feed: a
CORPUS file is waiting and cannot be loaded.

- `scan`: `watch_dir` cannot be listed (the volume, or its permissions).
- `read`: a stable file cannot be read. The 2026-10-02 `EACCES` was this:
  SFTPGo wrote the upload `0600` (see the `umask` note in
  `charts/distant-signal/files/schedule-sftp-entrypoint.sh`).
- `load`: the Postgres write failed (connection, grants, or a refused
  load). Check the `schedule_ingest` role and the database.

The ingest container's error log names the file and the cause. The
counter's `drift` stage is not this alert's: see
[DistantSignalCorpusFormatDrift](#distantsignalcorpusformatdrift).

### DistantSignalCorpusStale

The newest loaded Network Rail CORPUS extract was delivered over
`corpusStaleWarningDays` (35, warning) or `corpusStaleCriticalDays` (45,
`corpusStaleCriticalSeverity`) ago (`store_corpus_last_delivered_at_seconds`;
`api_…` before the phase 5 rename). Only one of the two fires at a
time.

CORPUS is not a daily feed. RDM lists it as monthly, and deliveries have
come every few days to couple of weeks, so days or weeks without a new
file are normal and do not alert. 35 days is a full monthly cycle plus
four days' grace; 45 days means at least one delivery was missed.

Either RDM stopped pushing it (check the SFTP corpus folder, the bucket and
the RDM subscription) or schedule-ingest cannot load it (check
[DistantSignalCorpusLoadFailing](#distantsignalcorpusloadfailing),
[DistantSignalCorpusRejected](#distantsignalcorpusrejected) and the ingest
container's error log). The previous extract stays in use.

### DistantSignalScheduleReferencePublishStale

schedule-reference last fully published a delivery timestamped over
`staleAfterHours` ago
(`schedule_reference_last_published_delivery_timestamp_seconds`). Either no
new delivery arrived (check schedule-ingest and the SFTP upload, or the
bucket push with `scheduleFeed.sftp.enabled: false`) or one keeps
failing to publish (check `schedule_reference_publishes_total` by `outcome`,
and the reference container's error log).

As a CronJob it reads the ingest-writer's
`schedule_reference_recorded_published_delivery_timestamp_seconds` (the
newest `schedule_reference_publishes` row's delivery) with the same
threshold. A delivery that keeps failing shows as failed Jobs; one settled
after a rejection waits for the next delivery
([scheduled jobs](scheduled-jobs.md#schedule-reference)).

### DistantSignalSchedulePublishStagedMismatch

A publish finished with a staged key count that did not match the
publisher's total, so the rows that publish left out were not deleted. They
stay until the next complete publish. Counted by schedule-reference
(`store_schedule_publish_staged_mismatch_total{product}`; the api's
`api_` series went with its `/private` publish routes in release B); its
warn log has the `publish_id` and both counts. The publish also records it
in `schedule_reference_signals` (`kind = 'staged_mismatch'`), in the same
transaction: as a CronJob the alert reads that, through the ingest-writer's
`schedule_reference_recorded_signal_timestamp_seconds{kind="staged_mismatch"}`,
for the same `mismatchWindow`.

### DistantSignalScheduleReferencePublishRejected

The database refused one of schedule-reference's products as bad data (a
SQLSTATE class 22/23 data error). It is not retried for this delivery and
the delivery is not recorded as published, so that product keeps its
previous rows (a restart tries the delivery again). Usually a schema skew
between the image and the migrations; the reference container's error log
has the constraint.

As a CronJob the rejection is recorded in `schedule_reference_signals`
(`kind = 'rejected'`, by product) and the alert reads the ingest-writer's
`schedule_reference_recorded_signal_timestamp_seconds{kind="rejected"}` for
the same `rejectedWindow`. The run exits 3 (DistantSignalScheduledJobFailed,
reason `Other`) and settles the delivery: later runs skip it until a newer
delivery lands, rather than republish it every half hour. To try the same
delivery again after a fix, clear the settled row as the owner
(`DELETE FROM schedule_reference_signals WHERE kind = 'settled'`) and start
a run by hand.

### DistantSignalLinePopulationMissing

After 06:00 London, full-coverage-consumer still has no schedule line
population for today's rail day on some lines
(`full_coverage_consumer_population_missing_past_deadline_lines`), so their
full-coverage stats stay Pending. schedule-reference publishes each line's
population for today and tomorrow, so both last night's and the previous
delivery failed to provide it. Check
[DistantSignalScheduleReferencePublishStale](#distantsignalschedulereferencepublishstale)
and the consumer's population reload errors.

### DistantSignalScheduleFeedMarkerStale

The newest CIF delivery whose record (the feed marker,
`schedule_feed_ingests`) schedule-ingest landed is older than
`scheduleFeedMarkerStale.maxAgeSeconds` (30h: one late daily delivery), for
`for` (`time() - distant_signal_schedule_feed_last_ingest_delivered_at_seconds`).
The gauge is set on each recorded delivery and when a restart recognises one
already recorded, so it is absent (and silent) until the first. Unlike
[DistantSignalScheduleReferencePublishStale](#distantsignalschedulereferencepublishstale),
this stops at schedule-ingest: a delivery that arrived but whose marker did
not land fires here, not only there.

1. Did a delivery arrive? [DistantSignalSftpNoUpload](#distantsignalsftpnoupload)
   (SFTP on only),
   [DistantSignalScheduleBucketNoNewObject](#distantsignalschedulebucketnonewobject).
2. schedule-ingest's log: a rejected zip
   ([DistantSignalScheduleFeedZipRejected](#distantsignalschedulefeedziprejected)),
   or a marker write that failed (`http`: api's answer; `db`: its
   `db_writes_total` and grants).
3. `SELECT max(delivered_at) FROM schedule_feed_ingests;`

On Christmas Day the timetable feed may simply go silent. That is expected:
this alert, DistantSignalScheduleReferencePublishStale and the bucket's or
SFTP's own no-delivery alert then fire together, and clear with the next
delivery. Look into it if nothing has come by the evening of 26 December.

## schedule SFTP

These read SFTPGo's own telemetry (`scheduleFeed.sftp.telemetry`), so they
render only with `scheduleFeed.enabled` and telemetry on. Failed logins and
anomalous `dtd-push` logins are Loki rules, not metrics: the counters carry no
username or source IP. The full runbook is
[schedule-feed-sftp.md](schedule-feed-sftp.md).

### DistantSignalSftpNoUpload

SFTPGo received no upload in `noUploadWindow` (30h): DTD's daily push did not
arrive. Quiet until the counter has a full window of history. Uploads are not
per file type, so a CORPUS upload can mask a missing CIF;
DistantSignalScheduleReferencePublishStale stays authoritative for the
timetable. Check the `sftp` container's log for DTD's `login` and `Upload`
lines, and the defender for a ban on DTD's address.

### DistantSignalSftpUploadErrors

An upload failed or was interrupted in the last hour (`sftpgo_upload_errors_total`).
The `Upload` log line's `error` field says why: a size cap, a disconnect, or a
full volume. DTD normally retries; the next delivery replaces a partial file.

### DistantSignalSftpUserStoreDown

SFTPGo's user store is unavailable, so every login fails. The `sftp` container
loads `dtd-push` from its entrypoint at start; restart the pod and read its
startup log (`--loaddata-from` errors, or the password policy refusing a short
password).

## schedule bucket

These read schedule-ingest's bucket source (`scheduleFeed.bucket`, metrics
with `source="bucket"`), so they render only with `scheduleFeed.bucket.enabled`;
`DistantSignalScheduleFeedSourcesDisagree` needs SFTP on as well. With SFTP
off (production since 2026-11-16) the bucket is the only source: the
AccessRevoked, NoNewObject and ReadErrors descriptions say so, and
NoNewObject becomes critical (`scheduleBucket.noNewObjectSeverityBucketOnly`;
AccessRevoked and DownloadBudget are critical either way, the rest warning).
The bucket,
its IAM and the kill switch are `charts/ds-ingest-bucket`'s and Ranma's. The
full runbook is [schedule-feed-bucket.md](schedule-feed-bucket.md).

### DistantSignalScheduleBucketAccessRevoked

Every call to the bucket answered 401/403, or the reader has no usable key,
for 10 minutes. With SFTP on, it is unaffected and carries on. With
`scheduleFeed.sftp.enabled: false` (bucket only) there is no other source:
no new timetable or CORPUS arrives until this clears, and
[DistantSignalScheduleReferencePublishStale](#distantsignalschedulereferencepublishstale)
(30h) is the only other backstop, so treat it as an outage. The likely
causes are the kill-switch trips (see
[schedule-feed-bucket.md](schedule-feed-bucket.md#kill-switch)): the budget
or a usage alert removed the reader's bindings, Ranma paused the
`kill-switch-group: reader` bindings, or the reader's service account was
disabled. DS backs off to `scheduleFeed.bucket.maxBackoffSecs` and logs once
per state change; nothing in DS restarts it and nothing needs to.

1. Check the bucket's audit log for a reader loop (repeated `objects.get` of
   one generation). If there is one, fix it before anything else.
2. Ask Ranma for a deliberate reapply, which removes `crossplane.io/paused`
   from the `kill-switch-group: reader` bindings. The source recovers on its
   next retry.

A missing or rotated key raises this too: check that the Secret named by
`scheduleFeed.bucket.existingSecret` exists (`kubectl get secret <name>`),
without reading it.

### DistantSignalScheduleBucketNoNewObject

No new expected object has reached the bucket for 30 hours, once one has been
seen. With SFTP on, it may still be delivering:
[DistantSignalScheduleReferencePublishStale](#distantsignalschedulereferencepublishstale)
is authoritative for the timetable. With `scheduleFeed.sftp.enabled: false`
(bucket only) nothing else delivers, so the alert is critical
(`scheduleBucket.noNewObjectSeverityBucketOnly`) and a silent bucket is a
silent feed. Causes are on the publisher's side
(a late or failed push, or a publisher kill-switch trip) or a reader that
cannot list (see the other bucket alerts).

### DistantSignalScheduleBucketNoNewObjectByKind

No new object of one `kind` (`cif` or `corpus`, the alert's `kind` label) has
reached the bucket for 30 hours (`scheduleBucket.noNewObjectByKindHours`),
once one of that kind has been seen. It catches one kind going quiet while the
other still arrives, which
[DistantSignalScheduleBucketNoNewObject](#distantsignalschedulebucketnonewobject)
(the newest of either kind) cannot. Check the publisher's push for that kind,
then the other bucket alerts. Metrics are in
[schedule-feed-bucket.md](schedule-feed-bucket.md#per-kind-metrics).

### DistantSignalScheduleBucketCifBacklog

A CIF timetable has waited over 30 minutes in the bucket
(`scheduleBucket.cifBacklogSeconds`, for 10 minutes): the oldest listed CIF
object that schedule-ingest has not yet handled
(`schedule_feed_source_oldest_unhandled_age_seconds{source="bucket",kind="cif"}`).
The reader downloads the timetable zip first, with its own download slot, so
the daily NLC objects cannot starve it; a wait this long means something else
is stopping it. Check, in order:

1. schedule-ingest's logs (`kubectl logs` the schedulefeed pod's `ingest`
   container) for the per-poll cap WARN: the poll stopped at
   `BUCKET_MAX_DOWNLOADS_PER_POLL` (`scheduleFeed.bucket.maxDownloadsPerPoll`)
   with the timetable still unhandled.
2. Bucket reads: list, get, verify or delete errors, see
   [DistantSignalScheduleBucketReadErrors](#distantsignalschedulebucketreaderrors),
   and whether the download cap is hit
   ([DistantSignalScheduleBucketDownloadBudget](#distantsignalschedulebucketdownloadbudget)).
3. The unhandled gauges per kind:
   `schedule_feed_source_unhandled_objects{kind}` (how many objects wait) and
   `schedule_feed_source_oldest_unhandled_age_seconds{kind}` (how long the
   oldest has waited). A high count of another kind with `cif` waiting points
   at the cap; every kind waiting points at reads or the pod.

SFTP may still be delivering the same timetable:
[DistantSignalScheduleReferencePublishStale](#distantsignalschedulereferencepublishstale)
is authoritative for whether the timetable is current.

### DistantSignalScheduleBucketTokenExchangeFailing

The reader's keyless (`workloadIdentity`) Google token exchange keeps failing
for a reason that is not "access revoked", and nothing has succeeded since.
Failures at a `stage` (`sts`, then `impersonation`) with an `outcome` of
`timeout`, `error`, `http_error` or `invalid_request` are counted in
`gcp_token_exchange_total`
(`distant_signal:schedule_bucket_token_exchange_transient_failures:increase`),
but the bucket source files them under
`schedule_feed_source_errors_total{kind="auth"}`, which
[DistantSignalScheduleBucketReadErrors](#distantsignalschedulebucketreaderrors)
excludes. The revoked class (`token_file_error`, `invalid_grant`,
`invalid_target`, `unauthenticated`, `permission_denied`) is left to
[DistantSignalScheduleBucketAccessRevoked](#distantsignalschedulebucketaccessrevoked),
so the two never fire for the same outcome.

It fires when a stage had at least one such failure in
`scheduleBucket.tokenExchangeWindow` (30m) and no successful exchange for that
stage in the same window, for `tokenExchangeFor` (10m). A single failed
exchange that the retry fixes does not page: the success is in the window and
clears it. Tokens are cached and refreshed ahead of expiry, so a stalled
refresh is harmless for a while; the alert is the early warning, before the
cached token expires and reads stop. The metric is not labelled by pod, so
any other Google external-account user in the namespace would count too. Off
with `scheduleBucket.tokenExchangeEnabled`.

1. `timeout`, `error` or `http_error` at `sts` or `impersonation`: Google's
   STS or IAM Credentials endpoint (or egress to it) is slow or failing. Check
   Google Cloud's status page and the `networkPolicy` egress rules. It usually
   recovers alone.
2. `invalid_request`: STS rejected the request as malformed, which a retry
   will not fix. Check `scheduleFeed.bucket.workloadIdentity.audience` and the
   credential ConfigMap against the pool provider.
3. Read schedule-ingest's log for the exchange error, and
   `distant_signal_gcp_token_remaining_seconds` for how long the cached token
   has left.

### DistantSignalScheduleBucketReadErrors

The bucket source keeps failing; `kind` on
`schedule_feed_source_errors_total` says where: `list`, `get` (the download),
`verify` (size or CRC32C mismatch: the object is not used and is retried),
`delete`, or `size`. Revoked access (`auth`) is its own alert. The reader backs
off; with SFTP on it is unaffected, and bucket only there is no other source
meanwhile. Read schedule-ingest's log for the error.

### DistantSignalScheduleBucketUnexpectedObject

An object with a name outside `scheduleFeed.bucket.expectedKeys`, over
`maxObjectBytes`, or not routable to CIF or CORPUS was flagged; it is deleted
unread after `deleteMinAgeSecs` and stays recoverable from soft delete for
7 days. Names in `scheduleFeed.bucket.ignoredKeys` (by default RDM's daily
SMART `CORPUSExtract.csv.gz`) are deleted the same way but never fire this
alert: they count in `schedule_feed_source_ignored_objects_total` instead.
If the flagged name is a new benign file the publisher now sends every day,
add it to `ignoredKeys` in deploy config, keeping the default entry
([schedule-feed-bucket.md](schedule-feed-bucket.md#known-benign-objects)).
Don't add a name you haven't explained: the alert is how a new or renamed
feed is noticed. To inspect it, restore it as in
[schedule-feed-bucket.md](schedule-feed-bucket.md#restoring-a-deleted-object),
and check the audit log for who wrote it. With
`scheduleBucket.objectAbandonedEnabled` on, `reason="failed"` is left out
here and has its own alert below.

### DistantSignalScheduleBucketObjectAbandoned

The reader gave up on an expected object
(`schedule_feed_source_unexpected_objects_total{reason="failed"}`) within
`scheduleBucket.objectAbandonedWindow` (1h): it failed verification
ten times (its size, CRC32C or MD5 did not match its metadata, or it has no
CRC32C). Unlike the other reasons this is a real delivery that did not land,
so the alert is the critical one when SFTP is off and nothing else
delivers. The object is kept (the reader never deletes it; the bucket's
7-day lifecycle rule does), is not downloaded again until the pod restarts
or a new generation is uploaded, and is reported once. Only the object's own
fault counts toward giving up: a transport, HTTP or token error, revoked
access or a full disk never does, so an outage cannot trigger this (see
[schedule-feed-bucket.md](schedule-feed-bucket.md#giving-up-on-an-object)).

1. schedule-ingest's log: the "giving up on a bucket object that keeps
   failing verification" line names the object (escaped, truncated), its
   size and generation.
2. Ask the publisher to re-upload it. A new generation is fetched on the
   next poll; the alert needs no action once the new copy lands.
3. Without a re-upload, a restart of schedule-ingest tries the same
   generation again. If the failure was in our reading, not the object,
   that is the way to recover it.
4. Compare the audit log's `storage.objects.create` for the object with the
   size the publisher sent: a persistent mismatch is the publisher's
   upload, not DS.

Rendered only with `scheduleBucket.objectAbandonedEnabled` (off by default:
the label needs a schedule-ingest image from ds-api a1dd44d).

### DistantSignalScheduleBucketAuditAbandoned

The audit-log shipper gave up on a file in the audit-log bucket
(`schedule_feed_bucket_audit_errors_total{kind="abandoned"}`) within
`scheduleBucket.auditAbandonedWindow` (1h): five failures against that
file, counting a verification failure (CRC32C) or a failure while other
files of the same poll shipped. Its entries are not shipped to Loki, and
the file is recorded as shipped so it is not fetched again. Only the
audit trail is lost: deliveries and the reader are unaffected.

1. schedule-ingest's log at error level: "giving up on an audit-log file
   that keeps failing" names the file and its last error kind.
2. The other `kind` values on the same counter
   (`auth`, `list`, `get`, `verify`, `parse`) say why it failed.
3. To recover the entries, read the file from the audit-log bucket
   directly, or remove its name from
   `/data/schedule-feed/sources/bucket/.audit-shipped` and restart
   schedule-ingest to ship it again (`insert_id` tells copies apart).

Rendered only with `scheduleBucket.auditAbandonedEnabled` and
`scheduleFeed.bucket.auditLogs.ship` (off by default: the kind needs a
schedule-ingest image from ds-api af0c390).

### DistantSignalScheduleBucketDownloadBudget

The reader's hourly or daily download cap stopped it: a download loop or an
attack, stopped by the reader itself. Don't raise the caps before finding the
cause: check the audit log and schedule-ingest's log for repeated downloads
of one object or many new objects.

### DistantSignalScheduleFeedSourcesDisagree

SFTP and the bucket delivered different content of one `kind` (`cif` or
`corpus`) within `scheduleFeed.disagreementWindowMinutes`. The bucket copy won
(decision D5, `scheduleFeed.sourcePrecedence`). Compare the two SHA-256s in
schedule-ingest's audit lines, and ask the publisher which is right.

## pollers

### DistantSignalPollerFailing

`distant_signal:poller_failing:bool` is 1 for a poller: it completed no
successful cycle and at least one failed one over `pollerFailures.window`, or
more than `failureRatio` of its cycles over `ratioWindow` failed
(`poller_cycle_total{result}`), for `for` (10m). Its product is going
stale. With the defaults (15m ratio window, 10m `for`) a poller that fails
every cycle fires after about 18 minutes; the former 1h window with no `for`
took 40-55 minutes on 2026-10-01. Daily pollers
(stations, tocs) run one cycle a day, so one failed daily cycle is enough.
Check the poller's logs: its upstream feed (National Rail, TfL, Irish Rail),
its credentials or an expired key, and its own database or stream writes.

### DistantSignalPollerStale

A poller's last successful cycle
(`poller_last_success_timestamp_seconds{cycle}`, recorded by
`common::poller_loop` for every poller; the process start until a cycle
succeeds) is older than `pollerStale.intervalMultiple` (2) times its own
`pollIntervalSecs`, and at least `minAgeSeconds` (1800), for `for` (10m):
30 minutes for ldbws and incidents, two days for the daily pollers. Unlike
DistantSignalPollerFailing it needs no failed cycle, so it also fires for a
poller that has stopped completing cycles at all (a wedged loop, a schedule
that never comes due). If DistantSignalPollerFailing is firing too, start
there. Otherwise check the poller's log for its last "poll cycle" line and
whether the pod is running. poller-ldbws's samples go to the
`ds:ingest:station-samples` stream (release B removed its api POST and the
pending-sample buffer); check that stream's alerts too.

`cycle="tfl-stops"` is poller-tfl's daily stops job
(`pollers.tfl.stops.enabled`; two days without a published snapshot). A
refused snapshot counts as a failed cycle: check
`tfl_stops_refused_total{reason}` (`empty`, `sharp_drop`) and the log's
"refusing the TfL stops snapshot" line. The stored stops stay as they were.

`cycle="tfl-routes"` is its route-sequences job (DS-151,
`pollers.tfl.stops.routes`), on the same schedule. Neither has a rule
while the daily jobs run as a CronJob (`pollers.tfl.stops.mode: cronjob`,
[scheduled jobs](scheduled-jobs.md)). DistantSignalScheduledJobFailed
and DistantSignalIngestSourceStale (`tfl-stops`, `tfl-line-routes`) cover
them then. A refused snapshot is a
failed cycle too: check `tfl_routes_refused_total{reason}` and the log's
"refusing the TfL route sequences" or "no routes for the ... line" line.
The stored routes stay; Tube access legs keep measuring along them. A
route timetable that fails to fetch (DS-206,
`tfl_route_timetables_failed_total`, log "no running times from this TfL
timetable") does not fail the cycle: the steps it alone would time fall
back to the distance estimate. A 429 is retried after at least the wait
TfL asks for (`Retry-After`, or the body's "Try again in N seconds"),
jittered, up to six attempts for the daily jobs and three for the status
poll (`tfl_fetch_retries_total{what, status}`;
`tfl_fetch_total{outcome="retried_429"}`). So a failed timetable after
that is a sustained rate limit or outage. A 404 is TfL publishing no
timetable for that route (trams: only from Wimbledon). It is not a failure:
it counts `tfl_route_timetables_unpublished_total` and logs once a process
("TfL publishes no timetable for this route"). Such a route takes, for each
step no timetable times, the same two stops' time in the other direction,
counted in `tfl_route_steps_mirrored_total{line}` and logged per route
("timed steps of a route TfL publishes no timetable for from the reverse
direction"). A step TfL does time is never replaced.

### DistantSignalLdbwsStationStale

The least recently sampled LDBWS station
(`ldbws_stalest_station_age_seconds`) is older than `maxAgeSeconds`. The
rotation (SVC-04) has stopped reaching part of the station list, e.g. every
cycle runs out of budget first; compare `ldbws_stations_attempted_per_cycle`
with `ldbws_stations_total`. Stations LDBWS rejects as an invalid CRS are
excluded (see the next alert).

The alert names the stalest station in its summary and a `crs` label, from
`ldbws_stalest_station_info{crs}` (the one series at 1; it needs a
poller-ldbws image that exports it, otherwise the alert fires without a
station). If one or two stations stay stale with upstream 500s, it is the
upstream feed: check `ldbws_station_failures_emitted_total{reason="upstream_error"}`
(the `station_sample_failures` markers) and poller-ldbws's log for that CRS.
It clears when LDBWS recovers; nothing to fix here.

### DistantSignalLdbwsInvalidCrs

LDBWS answers "Invalid crs code supplied" for a sample station
(`ldbws_invalid_crs_station{crs}`), so no line gets LDBWS data from it. It is
almost certainly a typo in a `lines/*.toml` `sample_stations` entry (e.g.
"ANV" for Andover's "ADV"): fix the file, run
`cargo run -p line-catalogue-validator` and redeploy api. poller-ldbws
excludes the station from the stale-station gauge and re-probes it hourly;
the alert clears once api stops listing it or LDBWS accepts it.

### DistantSignalIncidentRemovalStalled

Over the last window (2h, 24 polls), api applied its "Ended (no longer
listed)" inference to no incidents snapshot, and skipped at least one as
`incomplete`, `empty` or a `shrink`
(`store_incident_removal_inference_total{outcome}`; `api_…` before the phase 5 rename; `too_soon` and
`no_baseline` skips are benign and not counted). While this lasts,
an incident that leaves the Knowledgebase feed without RDM clearing it stays
"active" on the archive and in line status, the bug the inference exists to
fix. See
[the design](https://github.com/Distant-Signal/distant-signal/blob/main/docs/superpowers/specs/2026-10-06-incident-source-removal-design.md).

- `incomplete`: poller-incidents skipped malformed `<PtIncident>` elements
  (its "skipping malformed" warnings and
  `poller_incidents_skipped_elements_total`), the feed body was cut short,
  or an older poller image is sending the bare array. Find the bad element
  in the poller's log; an old image needs redeploying.
- `empty`: the feed returned no incidents at all, which looks like an RDM
  outage or a changed URL or key. Check the poller's fetch.
- `shrink`: every snapshot was more than 50% smaller than the one before.
  One poll of that is expected after a large purge; the next becomes the
  baseline. Repeated halving is an upstream problem.

Nothing is lost while it fires: once a snapshot passes the guard, rows that
are still missing are counted again, and two complete polls later they show
as ended.

### DistantSignalIncidentSnapshotsMissing

No incidents snapshot reached the database within
`incidentSnapshotsMissing.window` (2h): the sum of
`store_incident_removal_inference_total` over every outcome did not move, for
`for`. Each snapshot counts once there, whatever the inference decided, in
poller-incidents (the api's `/private/incidents` path went with release
B). It registers the series at 0 at startup, so this is a real 0, not a
missing series. Incidents shown as active may be stale, and none
leaving the feed are marked ended.

1. [DistantSignalPollerFailing](#distantsignalpollerfailing) /
   [DistantSignalPollerStale](#distantsignalpollerstale) for `incidents`:
   the poller's fetch or its delivery is failing (its log).
2. The poller's `db_writes_total` and `permission denied` in its log.
3. `SELECT fetched_at FROM ingest_freshness WHERE source = 'incidents';`
   should be within 5 minutes.

### DistantSignalTransitFeedRefused

poller-transit-schedule (a transit network's producer, docs/superpowers/specs/2026-10-09-transit-networks-design.md)
refused its network's timetable within `transitFeedRefused.window` (26h):
`transit_feed_refused_total{network, reason}`. The previous timetable
stays active and the next daily cycle tries again, so pages keep working;
they show an older timetable. A network whose timetable runs as a CronJob
(`timetableMode: cronjob`) exports no counter: its refused run exits 3 and
fails its Job, which fires DistantSignalScheduledJobFailed (reason
`Other`) instead, and its log says why. By `reason`:

- `sharp_drop`: the line, stop or trip count fell by more than
  `feedMaxDropFraction` (0.3; Metrolink 0.6, as its trips fall by almost
  half once the Christmas timetables have gone) since the last commit. Compare the log's
  "parsed the timetable" counts with the last commit
  (`XREVRANGE ds:ingest:transit-<network> + - COUNT 50` as `ds-admin`,
  the newest `transit-timetable-commit/1`). A real cut (a closed line) is
  accepted by raising the fraction for one cycle.
- `no_service_today`, `empty`: BODS published a broken or empty file;
  wait for the next nightly file.
- `unmapped_route`: a route name the network file
  (`crates/poller-transit-schedule/networks/<network>.toml`) does not
  know, such as a new line. Add it to a line's `gtfs_route_names` (or
  `replacement_bus_route_names`) and release.
- `oversize`, `malformed`, `fetch`: the download or the zip; check the
  log and that BODS still serves the URL without a key.

### DistantSignalTransitUnmappedLineRef

A network's SIRI-SX disruptions named a `LineRef` with no alias in its
network file, within `transitUnmappedLineRef.window` (1h):
`transit_situation_unmapped_line_refs_total{network, ref}`. Those
disruptions are kept but show on no line (only at network level). Add
`ref` to the right line's `siri_line_refs` in
`crates/poller-transit-schedule/networks/<network>.toml` and release.

Both transit alerts: the rollout, rollback and recovery steps are in
[transit-networks.md](https://github.com/Distant-Signal/ds-pollers/blob/main/docs/transit-networks.md).

### DistantSignalTflRoutesMissing

The api planned a TfL stop end (`/Trips/plan` from or to a Tube, DLR or
tram stop) on a line with no routes in `tfl_line_routes`, within
`tflRoutesMissing.window` (1h):
`api_tfl_access_routes_missing_total{line, reason="line"}`. Its rides were
measured on the straight-line fallback (`crates/api/src/data/tfl_access.rs`):
close on most lines, but blind to changes between branches and short where
two branches lie close. The api also logs one warning an hour per pod
("planned with no routes loaded"). Rendered only while
`pollers.tfl.stops.routes` is on.

1. `SELECT line_id, count(*), max(fetched_at) FROM tfl_line_routes GROUP BY 1`:
   no rows at all means the routes job has not run or not applied. Check
   `DistantSignalPollerStale` for `tfl-routes`, poller-tfl's log, and the
   ingest-writer's `tfl-line-routes` freshness row.
2. Rows for other lines but not `line`: TfL returned no route sequence for
   it, or the feed guard refused the run (poller-tfl's log); the next daily
   run tries again.

`reason="stop"` (a stop a line's routes do not pass, such as a new stop)
does not alert.

The next five are off by default: their metrics are newer than the pinned
poller images (`metrics.prometheusRule.<name>.enabled`, turned on in the
pull request that bumps the pins past the ds-pollers commit named in
`values.yaml`).

### DistantSignalUpstreamBodyCapExceeded

A poller refused an upstream response body that grew past its cap, within
`upstreamBodyCapExceeded.window` (1h)
(`upstream_body_cap_exceeded_total{feed}`; `feed` is the poller's feed:
`tocs`, `incidents`, `tfl`, `stations`, `ldbws`, `nir-stations` or
`irish-rail-live`). `poller-http`'s `read_capped` fails the read either on a
declared length over the cap or as the stream passes it, so the cycle
fails and nothing is stored from it. Real feeds sit far under their caps,
so this is an upstream that changed shape (a new, much larger payload, or an
error page), or something hostile.

1. The poller's log: an error-level "upstream response body exceeded its
   cap" with the `feed` and `cap`.
2. `DistantSignalPollerFailing` or `DistantSignalPollerStale` for the same
   poller usually follow; the data goes stale until the cap is met.
3. Fetch the upstream by hand (from a throwaway pod, not the poller's) and
   look at its size and content. If the feed legitimately grew, the cap is
   a ds-pollers change; if it is an error page or an unexpected host, leave
   it capped and tell the provider.

### DistantSignalUpstreamRedirectRefused

An upstream answered a poller with a 3xx and the poller did not follow it
(`upstream_redirect_refused_total{feed}`) within
`upstreamRedirectRefused.window` (1h). The pollers never follow redirects:
a followed one could send an authenticated request, or an in-cluster
fetch, somewhere the operator never chose. The cycle fails with "upstream
answered 3xx, a redirect that was not followed" and the `Location` is
deliberately not logged.

1. The poller's warning "upstream answered with a redirect that was not
   followed" gives the `feed` and the status.
2. Usually the provider moved the endpoint (301/308): update the feed's
   `baseUrl` (or its Secret) to the new address and roll the poller. Check
   the new address first; do not paste one a redirect handed you without
   confirming it with the provider.
3. A redirect from an endpoint that never moved, to a host you don't
   recognise, is worth raising with the provider.

### DistantSignalTflLineStatusSkipped

poller-tfl found malformed line status entries in TfL's answer within
`tflLineStatusSkipped.window` (1h)
(`tfl_line_status_skipped_total{outcome}`). `outcome` says what became of
the affected lines: `carried_forward` (the last good report for the line
stood in, so the line shows slightly old status) or `refused` (the whole
snapshot was not published, so every line's status ages until a clean
cycle). The counter is created at the first skip, so the first one on a
pod is invisible to `increase()`; a repeating entry counts from its second
cycle.

1. poller-tfl's log: "malformed TfL line status entries; their lines keep
   their last status" lists the lines carried forward. A `refused` cycle
   logs its error instead, naming why the snapshot was not published.
2. `refused` for more than a cycle or two also trips
   [DistantSignalPollerStale](#distantsignalpollerstale): check the
   line-status freshness.
3. A TfL schema change shows as every entry skipped: compare a raw answer
   with the parser in `crates/poller-tfl` and release a fix.

### DistantSignalTransitSituationsSkipped

poller-transit-schedule skipped SIRI-SX situations whose time it could not
read within `transitSituationsSkipped.window` (1h)
(`transit_situations_skipped_total{network,owner}`; `owner` is `network` for
the network's own situations, `other` for another operator's in the shared
file). A skipped situation shows on no line. The counter is created at the
first skip, so the first one on a pod is invisible to `increase()`.

1. The poller's warning "skipped the network's situations with an
   unreadable time" lists the network's own situations. Another operator's
   are only counted, not logged.
2. `owner="other"` is another operator's bad data and rarely ours to fix;
   `owner="network"` is the network's feed, so tell the operator.
3. Every situation skipped at once means the feed's time format changed:
   fix the parser in `crates/poller-transit-schedule`. See
   [transit-networks.md](https://github.com/Distant-Signal/ds-pollers/blob/main/docs/transit-networks.md)
   for the rollout and recovery steps.

### DistantSignalStationsEntriesSkipped

poller-stations skipped station entries within
`stationsEntriesSkipped.window` (26h, one daily cycle)
(`poller_stations_skipped_entries_total{reason}`) instead of failing the
batch. `malformed`: not a station object it can read (a missing `crsCode`,
say). `invalid_crs`: a `crsCode` that is not three ASCII letters or digits
once trimmed, which would have failed the whole write (`stations.crs` is
`CHAR(3)`). The other stations load; the skipped ones keep their previous
rows, or have none. The counter is created at the first skip, so the first
one on a pod is invisible to `increase()`; the daily cycle repeats it.

1. poller-stations' log: "skipping station entry" with the station's raw
   JSON.
2. `invalid_crs` for a real station: the upstream list has a typo or a new
   code format; check it against the rail data and, if it is ours to
   handle, change the parser.
3. Many entries at once is an upstream schema change: compare a raw answer
   with `crates/poller-stations/src/schema.rs`.

## Darwin Push Port (darwin-relay)

Rendered only with `darwinRelay.enabled` (DS-152; docs/darwin-pushport.md).

### DistantSignalDarwinPushPortStale

The newest Darwin message darwin-relay relayed
(`distant_signal_darwin_relay_last_message_timestamp_seconds`, Darwin's own
`ts`) is older than `darwinRelay.stale.maxAgeSeconds` (10 min), or the relay
reports nothing at all, for `for`. Darwin sends something every few
seconds, so the Push Port data (platforms, confirmations, associations) is
going stale; the api keeps serving the last rows it has.

1. `kubectl logs deploy/distant-signal-darwin-relay`: a SASL or
   authorisation error means the credentials in
   `distant-signal-darwin-pushport` are wrong or revoked (Ranma); a
   "partitions revoked" loop means another consumer holds the group.
2. `distant_signal_darwin_relay_records_total{outcome}`: records arriving
   but all `malformed` or `xml` means the topic in the Secret is not the
   Push Port JSON topic.
3. Readiness false (`distant_signal_darwin_relay_ready` 0): no partition
   assignment, so the broker is unreachable (egress, `brokerPorts`) or the
   group is wrong.

A feed that stops in the normal overnight gap does not fire this alert:
`darwinRelay.stale.quietHoursUtc` (02:00-03:00 UTC, set `start` and `end`
equal to turn the window off) holds it back, because Darwin delivers
nothing for about 40 minutes from about 02:08Z every night (the age peaks
near 2300 s). Outside service hours the stall is still reported here, at
warning; in service hours
[DistantSignalDarwinFeedSilent](#distantsignaldarwinfeedsilent) pages.

### DistantSignalDarwinFeedSilent

No Darwin message newer than `darwinRelay.silent.seconds` (15 min), or no
relay at all, for 5 min, within `startHourUtc`-`endHourUtc` (05:00-22:00
UTC). It is a warning labelled `ntfy_priority: "4"` (`silent.labels`):
alert-bringer honours a per-rule `ntfy_priority` label (1-5; warnings
default to 3, critical 4), so it arrives above the nightly-noise priority.
It stays a warning so a critical does not inhibit its own alertname's
warning. Louder and still in the routing principle: `ntfy_priority: "5"`.
The alternative is `notify: external` (Alertmanager's `notify="external"`
route to the external ntfy receiver, which pages), but that route is
reserved for conditions that could stop alert-bringer itself delivering, so
using it is an exception that needs the cluster owner's agreement. Either
is one line of `silent.labels`. The hours are UTC: in BST the window is
06:00-23:00 local, and a fixed 5-22 is the safe compromise clear of the
02:00-03:00Z gap. The 5 Dec 2026 stall (02:08Z to about 10:55Z) is what
this catches.

1. `kubectl logs deploy/distant-signal-darwin-relay` and
   `distant_signal_darwin_relay_consumer_lag`: a lag that is flat or zero
   with no messages means the topic is quiet (an upstream outage); a lag
   that keeps growing means the relay is wedged.
2. Check whether the Rail Data Marketplace or its Kafka provider reported
   an incident. A silent topic is theirs to fix.
3. Do not restart the relay unless it is wedged (lag growing, or readiness
   false): a restart of a healthy consumer fixes nothing.
4. The gap cannot be refilled in-system: Darwin's Push Port is a live
   stream, and the messages delivered while the feed was down are not
   replayed. Platforms and associations catch up as new messages arrive
   and the timetable fills the rest.

### DistantSignalDarwinCoverageLow

The services rows the relay published over the last `darwinRelay.coverage.window`
(12h, `distant_signal_darwin_relay_rows_total{kind="services"}`) are under
`ratio` (0.7) of the same window a day earlier, between 12:00 and 22:00 UTC,
for 15 min. A warning, not paged (`coverage.labels` adds labels if wanted). It is a volume proxy for a feed that gapped for hours, and it
is a limitation: the counter counts rows relayed, not distinct service
dates, so a quiet Sunday after a busy Saturday, a bank holiday or a relay
restart can lower it. The smallest better signal is a gauge from the
aggregator or ingest-writer, `distant_signal_darwin_services{ssd}` (the
count of services stored per service date), compared by date; that is a
service change, not a chart one. It has no data until the series is 24 h
old, and then stays silent rather than firing.

1. Compare with
   [DistantSignalDarwinFeedSilent](#distantsignaldarwinfeedsilent): a
   long gap earlier in the window explains it.
2. `rate(distant_signal_darwin_relay_rows_total{kind="services"}[5m])` now
   against the same time yesterday; if the rate is back to normal the
   window will recover on its own.
3. Do not restart the relay unless it is wedged; the gap cannot be refilled
   in-system.

### DistantSignalDarwinConsumerLagHigh

darwin-relay is over `darwinRelay.consumerLag.maxMessages` messages behind
the topic's newest on some partition
(`distant_signal_darwin_relay_consumer_lag{partition}`), for `for`. Each
batch waits for its Redis write, so a slow or failing Redis, or a writer
that cannot keep up (the stream's own alerts, e.g.
[DistantSignalIngestStreamStalled](#distantsignalingeststreamstalled)),
shows up here first. A restart after a long outage replays from the last
commit, which also lags until it catches up: that is expected and clears.
With `darwinRelay.kafka.autoOffsetReset: earliest` (the default) the same
holds after a cold start, which replays the topic's whole retention: see
[DistantSignalDarwinOffsetReset](#distantsignaldarwinoffsetreset).

### DistantSignalDarwinRelayStalled

darwin-relay's stall watchdog (DS-911) has an open stall episode
on every topic (`min by (namespace) (distant_signal_darwin_relay_stalled) == 1`,
one series per topic) for `darwinRelay.stalled.for` (5m): no Push Port record
of any kind, heartbeats included, for
`darwinRelay.stallWatchdog.minutes` (20), or `quietMinutes` (90) inside the
02:00-03:00 UTC nightly gap. The alert is inert while
`darwinRelay.stallWatchdog.mode` is `off` (the gauge stays 0). Lag stays 0
and `/livez` passes in this state, so this is the only signal. Two causes look
alike from the relay: RDM stopped producing, or the librdkafka consumer
wedged. With several topics ([darwin-topics.md](darwin-topics.md)) it fires
only when every topic is stalled, as the relay's rebuild gate does: one
permanently silent topic beside a healthy one is not an incident. A single
silent topic still shows as `distant_signal_darwin_relay_stalled{topic}` 1
and `time() - last_message_timestamp_seconds{topic}` growing.
[DistantSignalDarwinTopicSilent](#distantsignaldarwintopicsilent) is the
alert for one silent topic.

1. Find the relay's `darwin-relay: STALLED` WARN line: the silence, the last
   record's time, and librdkafka's last statistics (group and join state,
   assignment size, per-partition fetch state and offsets).
2. In `observe` mode nothing is changed: check the RDM portal for the feed's
   status ([DistantSignalDarwinFeedSilent](#distantsignaldarwinfeedsilent)
   fires alongside in service hours). When records resume alone,
   `stall_recovered_total{action="observe"}` rises: upstream resumed.
3. To test the client, set `darwinRelay.stallWatchdog.mode: rebuild`: it
   recreates the consumer (at most once per `rebuildMinIntervalMinutes`),
   resuming from the committed offset, never `earliest`. Then
   `stall_recovered_total{action="rebuild"}` rising soon after
   `stalls_total{action="rebuild"}` means the client was wedged;
   `stall_unrecovered_total{action="rebuild"}` rising means the topic is
   silent upstream.

A rebuild cannot recover messages RDM never published: that gap closes as
Darwin re-sends each running train's state. See ds-ingest's
[docs/darwin-pushport.md](https://github.com/Distant-Signal/ds-ingest/blob/main/docs/darwin-pushport.md)
("Stall watchdog").

### DistantSignalDarwinTopicSilent

ONE Push Port topic (the `topic` label) has read no record of any kind
(`increase(distant_signal_darwin_relay_records_total{topic}[900s]) == 0`,
recorded as `distant_signal:darwin_topic_records:increase`; heartbeats count)
for `darwinRelay.topicSilent.for` (10m) while another topic read some, outside
`topicSilent.quietHoursUtc` (02:00-03:00 UTC, the nightly gap; equal `start`
and `end` turn that off). The feed is up, so nothing is stale yet: this is
the early sign that one of the two topics ([darwin-topics.md](darwin-topics.md))
has paused. It is a plain warning with no `ntfy_priority` and no
`notify: external`: the old topic was silent for three days and may be
flaky, so it must not page. It stays quiet when every topic is silent (that
is [DistantSignalDarwinFeedSilent](#distantsignaldarwinfeedsilent) and
[DistantSignalDarwinPushPortStale](#distantsignaldarwinpushportstale)), when
the relay is absent, and for a deployment that reads one topic. A pause
under about 25 minutes does not fire it, except that a topic that was
already silent before a relay restart fires about 10.5 minutes after the
restart rather than after 25 (it really is silent).

The quiet window covers pauses that end by about 02:55 UTC; one running
past that fires at about 03:10. Every one-topic silence outside
02:00-03:00 UTC seen since the second topic was added on 2026-12-14 was a
real long outage (the JSON topic dead from about 19:55 on 12-14 to about
02:05 on 12-15, and again from 02:05 to about 16:10 on 12-16), and both
would have fired as true positives.

It reads the records counter, not the last-message gauge, on purpose: the
relay registers the counter at 0 for every outcome of every topic when it
starts, but `last_message_timestamp_seconds{topic}` and `last_sequence{topic}`
exist only after a topic's first message. A topic that stays dead across a
relay restart or a deploy therefore keeps firing here instead of resolving
for lack of a series.

**Steady state:** a dead old topic beside a healthy new one nags as this
warning until the old topic speaks again (or is removed from
`darwinRelay.kafka.topics`). That is by design and nothing pages. One topic
going quiet is not an outage while the other flows, in either direction: the
two topics deliver the same stream, and the writer's Darwin-timestamp guards
make either enough. It matters because the redundancy is gone until the
topic returns.

1. `increase(distant_signal_darwin_relay_records_total{topic}[15m])` by
   `outcome`, `time() - distant_signal_darwin_relay_last_message_timestamp_seconds{topic}`
   (absent after a restart until the topic speaks) and
   `distant_signal_darwin_relay_consumer_lag{topic}`: lag 0 and no records is
   a quiet topic; lag growing is the relay behind it.
2. `distant_signal_darwin_relay_stalled{topic}` and `stalls_total{topic}`:
   the stall watchdog's view of the same topic
   ([DistantSignalDarwinRelayStalled](#distantsignaldarwinrelaystalled) needs
   every topic stalled).
3. `kubectl logs deploy/distant-signal-darwin-relay`: the topic's `STALLED`
   lines, a decode problem (`records_total{topic,outcome}` all `malformed` or
   `xml` for it counts as records, so check it separately), or an assignment
   loss.
4. The Rail Data Marketplace portal: whether that topic's feed has an
   incident or its subscription changed. A topic that stays silent for days
   while the other flows can be left, or removed from
   `darwinRelay.kafka.topics`.

### DistantSignalDarwinTopicsDiverged

The topics' newest `PushPortSequence` (`last_sequence{topic}`, comparable
across topics: both carry the same source sequence) differ by more than
`darwinRelay.topicsDiverged.maxSequenceGap` (1000; recorded as
`distant_signal:darwin_topics_sequence_gap:range`) for 30m while the OLDEST
topic's newest message is under `topicsDiverged.seconds` (15 min) old. With
both topics flowing the gap was 0-9 on the first full day, so a gap this size
with both current means one topic is lagging behind the other, not pausing: a
pause is
[DistantSignalDarwinTopicSilent](#distantsignaldarwintopicsilent). A topic
that is replaying a backlog (a newly added topic reads its whole retention)
also has old message times, so it does not fire this however long the replay
takes. It has no quiet window: the nightly gap silences every topic, which
ends the freshness condition. The series exist only after each topic's first
message, so right after a relay restart it is quiet until both have spoken.
The gap threshold is untested against a real lagging feed: tune
`maxSequenceGap` once one is seen.

**Severity `info`** is delivered to the `alert-bringer` receiver and repeated
daily (`repeat_interval: 1d`), as the chart's other info alerts are
(`DistantSignalDatabaseLarge`, `DistantSignalLLMSpendEstimateBlind`). The
only inhibit rule that mutes info is a warning with the same alertname and
namespace. To make it a warning instead, set
`darwinRelay.topicsDiverged.severity: warning`.

It sees lag only: a topic that drops some messages still advances to current
sequences, so drops show in `sequence_gaps_total{topic}` and
`sequence_missed_total{topic}`, not here.

1. `distant_signal:darwin_topics_sequence_gap:range` and which `topic` is
   behind (`last_sequence{topic}`); `sequence_gaps_total{topic}` and
   `sequence_missed_total{topic}` rising on the behind topic mean it skips
   messages; `sequence_regressions_total` rising means a replay or a reset
   at the source.
2. `consumer_lag{topic}` and `records_total{topic,outcome}` for it; the
   relay's log for decode WARNs on that topic.

### DistantSignalDarwinOffsetReset

darwin-relay's Kafka consumer reset its offset within
`darwinRelay.offsetReset.window` (30m)
(`distant_signal_darwin_relay_offset_resets_total{reason}`): its group had
no usable committed offset, so it started from
`darwinRelay.kafka.autoOffsetReset`. `reason` is `no_committed_offset` (the
group had none for that partition) or `reset_after_error` (the committed
offset was out of range). Exported since ds-ingest 662fe534; inert on an
older image. A failed lookup of the committed offsets is counted in
`darwin_relay_errors_total{operation="committed_offsets"}` instead.

- The first start of a brand-new consumer group: one
  `no_committed_offset` per partition, expected, once. Silence it.
- Otherwise the committed offset is gone. Either the relay was down, or
  failing to commit, for longer than the topic's retention, or the
  group's offsets expired. With `earliest` (the default) the relay replays
  everything the topic still holds: duplicates, which the writer's
  Darwin-timestamp guards discard, and a lag alert until it catches up.
  Whatever had already aged out of the topic is lost; the snapshot
  product (not built) would be the full resync.
- With `latest` everything between the old offset and now was skipped:
  switch back to `earliest` unless the replay itself is the problem.
- Check the relay's log around the reset for how long it had been down
  or failing to commit, and why.

### DistantSignalDarwinRecordMalformed

darwin-relay skipped a Kafka record it could not decode within
`darwinRelay.malformed.window` (15m)
(`darwin_relay_records_total{outcome="malformed"}`). The record is not
gzip or JSON of the Push Port shape, or it gunzips to more than the relay's
cap (8 MiB from ds-ingest 6379550; the pinned image's cap is larger). The
relay logs it at error level with its partition and offset, commits the
offset and moves on, so that record is lost, not retried. One now and then
is a bad message from the publisher; a steady run is the wrong topic or a
format change, and Push Port data goes stale
([DistantSignalDarwinPushPortStale](#distantsignaldarwinpushportstale)
follows).

1. `kubectl logs deploy/distant-signal-darwin-relay | grep "cannot be decoded"`:
   the `error` says which: a gzip or JSON error, or "decodes to more than N
   bytes".
2. `outcome="xml"` rising too means the topic in the Secret is the XML
   topic, not the JSON one.
3. A real message over the cap is not expected (an update is a few KB, a
   snapshot fragment a few MB): ask the publisher before raising it, which
   is a ds-ingest change.

## pgBackRest

Details and procedures: [Postgres PITR](postgres-pitr.md#alerts). The Job
alerts read kube-state-metrics; the archiver alerts read postgres_exporter's
`pg_stat_archiver_*` series.

### DistantSignalPgBackRestCheckFailed

The daily check Job or the weekly verify Job failed within `recentJobWindow`
(`distant_signal:pgbackrest_job_failed:recent`). Either WAL archiving is
broken (the repository is unreachable, or its credentials or stanza are
wrong), `pgbackrest verify` found a bad file, or WAL is missing from the
repository, so point-in-time recovery can't cross that gap. Read the Job's log
to see which: [archiving is failing](postgres-pitr.md#archiving-is-failing),
[WAL gap](postgres-pitr.md#wal-gap).

### DistantSignalPgBackRestBackupFailed

A full, diff or expire Job failed within `recentJobWindow`. WAL archiving is
separate and may still be working. After a failed full or diff the restore
window keeps growing from the last good backup. After a failed expire the
backups are fine and only the repository keeps more than
`repo.retentionFull` (the next daily expire catches up). Read the Job's log
and re-run it with `kubectl create job --from=cronjob/...`.

The backups run with `--no-expire-auto`, so retention is the expire
CronJob's job and an expire failure can't repeat a backup.

### DistantSignalPgBackRestJobPodFailed

A pod of a pgBackRest Job failed within `recentJobWindow` and the Job retried
(`kube_pod_status_phase{phase="Failed"}` for a pod `kube_pod_owner` ties to a
`<release>-pgbackrest-*` Job). When the Job's own alert
(`DistantSignalPgBackRestBackupFailed` or `CheckFailed`) isn't firing, a retry
succeeded, so nothing is lost, but something failed first: a Thoth outage, a
dropped `kubectl exec` stream, a lock held by another command. Read the failed
pod's log (`kubectl logs <pod>`; failed pods stay until the Job's
`ttlSecondsAfterFinished`). A `kubectl exec` stream that dies mid-backup
(exit 2) makes the retry run a new backup: look at `pgbackrest info` for
extra fulls.

### DistantSignalPgBackRestBackupStale

Neither the full nor the diff CronJob has succeeded for over `backupMaxAge`
(`kube_cronjob_status_last_successful_time`). Check the Jobs' logs and that
the CronJobs aren't suspended.

### DistantSignalPgBackRestFullBackupStale

The weekly full backup hasn't succeeded for over `fullBackupMaxAge`. Diffs
grow until the next full, and time-based retention keeps the old full (and
its WAL) until a newer one exists. Run the full CronJob by hand.

### DistantSignalPgBackRestArchiveFailing

`archive_command` (pgBackRest `archive-push`) has kept failing
(`pg_stat_archiver_failed_count`). WAL piles up in the spool or `pg_wal`; past
`archive.queueMax` pgBackRest drops it, leaving a PITR gap. See
[archiving is failing](postgres-pitr.md#archiving-is-failing).

### DistantSignalPgBackRestArchiveStalled

No WAL segment was archived (`pg_stat_archiver_archived_count`) over
`archiveStallWindow`, although `archive_timeout` switches segments every
minute while anything writes. Check the Postgres log, and
`pg_stat_archiver`'s `last_failed_wal`.

## scheduled jobs

The chart's own CronJobs (`api-maintenance` and any other workload run on a
schedule) and the pods of every Job in the release, from kube-state-metrics.
How these Jobs behave, and what to do when one fails:
[scheduled jobs](scheduled-jobs.md). The pgBackRest CronJobs keep their own
failure and staleness alerts above.

### DistantSignalScheduledJobFailed

A Job of one of the chart's CronJobs failed within `recentJobWindow`
(`distant_signal:scheduled_job_failed:recent`). The `reason` label is
kube-state-metrics': `BackoffLimitExceeded` (every retry failed),
`DeadlineExceeded` (it ran, or sat Pending, past `activeDeadlineSeconds`),
`Evicted`, or `Other`, which includes the pod failure policy failing it at
once on exit 137 (OOM kill) or 3 (the run refused its input). Nothing is
retried until the next scheduled run. A failed Job stays in its CronJob's
failed history (`failedJobsHistoryLimit`) until a later failure replaces it,
so the alert ignores one the CronJob has since got past: once a run of the
same CronJob that started after it has succeeded
(`kube_cronjob_status_last_successful_time` later than the Job's start), it
no longer counts, rather than alerting for the whole `recentJobWindow` after
one transient failure (a container-runtime start failure on 2026-11-30
alerted for 18 hours). A failure with no later success, and two consecutive
failed runs, keep alerting. The history is left alone on purpose: shortening
it would hide failures from `kubectl` as well. Read the pods' logs
(`kubectl logs -n distant-signal job/<job_name>`); if the next run is far
off, run one now with `kubectl create job --from=cronjob/<cronjob> <name>`.

### DistantSignalScheduledJobStale

A CronJob has not succeeded (or, never having succeeded, has existed) for
`intervalMultiple` times its schedule interval, and at least
`minAgeSeconds`, and isn't suspended or running now (a run still going,
like schedule-reference's nightly publish, isn't staleness: it ends by
`activeDeadlineSeconds`, failing if it hits it). Its runs fail (see
DistantSignalScheduledJobFailed), are skipped (`concurrencyPolicy: Forbid`
skips a run while the last one still runs; a start missed by more than
`startingDeadlineSeconds` is skipped), or never get scheduled (see
DistantSignalScheduledJobPending). `kubectl get jobs -n distant-signal
--sort-by=.metadata.creationTimestamp` and the CronJob's events show which.

### DistantSignalScheduledJobOOMKilled

A container of a Job pod of this release was killed at its memory limit
within `recentJobWindow`. With `restartPolicy: Never` nothing restarts, so
the cluster's restart-based OOM alert never sees it. The Job fails at once
(exit 137 is a FailJob in the pod failure policy): a retry on the same input
would only OOM again. Compare the container's limit with its peak in Grafana
and raise the workload's `resources.limits.memory`, or find what grew.

### DistantSignalScheduledJobPending

A Job pod of this release has been Pending for `pendingFor`: the node has no
room for its requests (`kubectl describe pod` shows `FailedScheduling`
"Insufficient memory"), or its image won't pull. The time counts against the
Job's `activeDeadlineSeconds` (its clock starts with the Job, not the pod),
so a run placed late has only what is left of it and may end as
`DeadlineExceeded` mid-run; Kubernetes has no separate scheduling timeout.
A scheduled Job reserves its requests only while it runs, so capacity
freed by moving a worker to a schedule can be taken by other pods in
between: free room, lower another workload's requests, or give the
workload a PriorityClass with `preemptionPolicy: PreemptLowerPriority`
above the pods holding the memory (the chart's README, "Pod priority").
For schedule-reference, whose 1536Mi nightly publish this hit on
2026-11-16, that is `scheduleFeed.reference.cron.priorityClassName` (or
`scheduleFeed.priorityClassName`); see
[scheduled jobs, schedule-reference](scheduled-jobs.md#schedule-reference),
"Capacity". Once the Pending Job has ended (or you delete it) and there is
room, start a run by hand rather than waiting for the next one (the run
lock keeps two schedule-reference runs from publishing at once):
`kubectl create job -n distant-signal
--from=cronjob/<cronjob> <cronjob>-manual-$(date +%s)`.

