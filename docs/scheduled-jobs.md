# Scheduled jobs

How the chart's CronJobs behave, what alerts on them, and what to do when
one goes wrong. Alerts: [scheduled jobs](alerts.md#scheduled-jobs).

| CronJob | What it runs | Values |
|---|---|---|
| `<fullname>-api-maintenance` | The api image's `maintenance` binary: one pass of the session, dead-link, retention and delegated-access sweeps. | `apiMaintenance` |
| `<fullname>-bank-holidays` (only with `api.bankHolidays.cronjob.enabled`) | The api image's `bank_holidays_sync` binary: one GOV.UK bank holidays fetch when the last good one is a day old, applied to `bank_holidays`. Every six hours. Replaces the api's in-process loop. | `api.bankHolidays.cronjob` ([below](#bank-holidays)) |
| `<fullname>-pgbackrest-{full,diff,check,verify}` | `kubectl exec` of pgBackRest in the Postgres pod. | `postgresql.pgbackrest.backup` ([Postgres PITR](postgres-pitr.md)) |
| `<fullname>-poller-tocs` (only with `pollers.tocs.mode: cronjob`) | poller-tocs, once: one fetch of the TOC list onto `ds:ingest:reference`. 04:40 UTC. | `pollers.tocs.cron` |
| `<fullname>-poller-stations` (only with `pollers.stations.mode: cronjob`) | poller-stations, once: one fetch of the stations feed, written to Postgres in one transaction. 04:20 UTC. | `pollers.stations.cron` |
| `<fullname>-poller-transit-schedule-tfl` (only with `pollerTransitSchedule.networks.tfl.timetableMode: cronjob`) | poller-transit-schedule for TfL, once: one timetable download, parse and publish onto `ds:ingest:transit-tfl`. 04:00 UTC. | `pollerTransitSchedule.networks.tfl.timetableCron` |
| `<fullname>-poller-transit-schedule-metrolink` (only with `pollerTransitSchedule.networks.metrolink.timetableMode: cronjob`) | poller-transit-schedule for Metrolink's timetable, once, onto `ds:ingest:transit-metrolink`. 03:30 UTC. Its situations loop stays in the always-on Deployment of the same name. | `pollerTransitSchedule.networks.metrolink.timetableCron` |
| `<fullname>-poller-tfl-daily` (only with `pollers.tfl.stops.mode: cronjob`) | poller-tfl's daily stops and route-sequences jobs, once each, onto `ds:ingest:tfl-stops`. 05:40 UTC. The status poll stays in the poller-tfl Deployment. | `pollers.tfl.stops.cron` |
| `<fullname>-schedule-reference` (only with `scheduleFeed.reference.mode: cronjob`) | schedule-reference, once: publishes the newest CIF delivery if it is new. Every 30 minutes, Europe/London. | `scheduleFeed.reference.cron` ([below](#schedule-reference)) |

## How a run behaves

Every CronJob sets:

- **`timeZone`**, always explicit (CI fails a CronJob without one). Without
  it the schedule follows the node's local zone. Maintenance and backups use
  `Etc/UTC`; anything tied to the GB rail day uses `Europe/London` and stays
  out of 01:00-02:59 local, where DST skips or repeats a run.
- **`concurrencyPolicy: Forbid`.** A run still going when the next is due
  makes the controller skip that one; it is not queued and not doubled.
- **`startingDeadlineSeconds`.** A start missed by more than this (the
  control plane was down, the node rebooted) is skipped instead of run late.
  It also keeps a long outage from hitting the controller's "more than 100
  missed starts" refusal, which would otherwise stop the CronJob for good.
- **`activeDeadlineSeconds`** on the Job: a run that hangs, or that waits
  Pending for room on the node, is killed and the Job fails with
  `DeadlineExceeded`. This replaces a Deployment's liveness probe. The
  clock starts with the Job, not the pod's start, so time spent Pending
  is taken from the run's own (Kubernetes has no separate scheduling
  timeout for a Job; [schedule-reference's Capacity](#schedule-reference)
  has the details).
- **No PriorityClass by default.** A run gets the cluster's default
  priority unless its values name a class (chart README, "Pod
  priority"); schedule-reference is the one that needs it.
- **History and TTL.** `successfulJobsHistoryLimit`/`failedJobsHistoryLimit`
  keep the last runs to read logs from, and `ttlSecondsAfterFinished`
  deletes each finished Job and its pod after a day (pgBackRest: three days,
  longer than its alerts' window).

The Jobs of this chart's own binaries also set (`distant-signal.scheduledJobFailurePolicy`):

- **`restartPolicy: Never`** and **`podReplacementPolicy: Failed`**: a retry
  is a new pod, started only once the failed one has fully stopped, so two
  pods of one run never overlap and each attempt keeps its own log.
- **A pod failure policy**:

  | The pod ended with | What the Job does |
  |---|---|
  | exit 137 (OOMKilled at its memory limit) | fails at once: the same input would OOM again |
  | exit 3 (the run refused its input) | fails at once |
  | a `DisruptionTarget` condition (evicted, preempted, node drained) | retries, without counting it |
  | anything else: 1 (a transient error), 143 (SIGTERM, as the host's earlyoom kills) | retries, up to `backoffLimit` |

  A failed Job is not retried until the next scheduled run.
- **Resources**, requests and limits, ephemeral storage included. A pod with
  none is BestEffort: the first the kubelet evicts and earlyoom kills.
- **`wait-for-postgres` / `wait-for-redis` init containers** when the
  container's env has `DATABASE_URL` / `REDIS_URL`. A new pod's connects
  are refused for 2 to 5 seconds while its NetworkPolicy rules are added;
  the wait takes that instead of the app's 5 s pool acquire
  (`PoolTimedOut`, or a slow-acquire warning). Chart README, "Waiting for
  Postgres and Redis".

**Runs must be idempotent.** Kubernetes creates a CronJob's Job "about once"
per schedule: rarely twice, rarely not at all. `api-maintenance`'s steps are
all idempotent, pgBackRest's own lock refuses a second backup, and a poller's
once mode skips a run whose data is still fresh (below).

**Running alongside deploys.** A Helm upgrade changes only the Jobs created
after it; a run already going finishes on its old image. Nothing needs to be
suspended for an ordinary deploy.

## Workers on a schedule

A worker with a `mode` value runs either as its always-on Deployment
(`deployment`, the default) or as a CronJob (`cronjob`); the chart renders
exactly one of them per loop, and CI checks it. Five pollers have one,
each a daily job that spends the rest of the day idle: `pollers.tocs.mode`,
`pollers.stations.mode`, poller-tfl's daily jobs (`pollers.tfl.stops.mode`)
and, for poller-transit-schedule's TfL and Metrolink networks,
`pollerTransitSchedule.networks.<network>.timetableMode`.
schedule-reference has `scheduleFeed.reference.mode`
([below](#schedule-reference)). The CronJob comes from
`distant-signal.cronWorkerSpec` with the defaults above, and its pods keep
the component's labels, so its NetworkPolicies, Redis ACL user, database
role and Secrets apply exactly as they did to the Deployment.

Each run sets `RUN_ONCE=true`, which every poller's loop
(`common::poller_loop`) understands:

1. It reads the same last-fetch cursor the Deployment does (for tocs, the
   newest `tocs/1` entry on its stream; for stations, its `ingest_freshness`
   row; for a transit timetable, the newest commit on its stream, unless a
   `timetableRefresh` token is unanswered). If the data landed less than
   `cron.skipIfFresherThanSecs` ago (half a day for tocs), it logs "data
   still fresh; skipping this run" and exits 0 without calling upstream. A
   doubled Job, a manual run or a retry soon after a success therefore
   costs no RDM request.
2. Otherwise it runs one cycle. A stream producer then waits (up to two
   minutes) for its snapshot to be written to Redis before it exits; the
   writer applies it as before. poller-stations writes Postgres itself, in
   one awaited transaction inside the cycle (retrying a transient failure
   for up to 15 minutes), so its data is committed before the exit. If the write doesn't finish in time, the run
   exits 1 and the Job retries.
3. Exit codes: 0 for success or a skip; 1 for a transient failure (the
   upstream, Redis or the database), which the Job retries up to
   `cron.backoffLimit`; 3 for refused data, which fails the Job at once.

A run serves no `/metrics` (`METRICS_ENABLED=false`): it would be gone
before Prometheus scraped it. So DistantSignalPollerStale has no rule for a
poller on a schedule, and DistantSignalPollerFailing can't see it. It is
covered instead by:

- the scheduled-job alerts below, which add its CronJob to their
  failure and staleness rules;
- `DistantSignalIngestSourceStale` for its `ingest_freshness` source
  (`tocs` and `stations` older than 48 hours, `transit-tfl-timetable`
  older than 36 hours), which the always-on ingest-writer exports.

A poller only gets a `cronjob` mode once its binary waits for its writes
before a once-mode exit (`common::poller_loop::finish_once`, or a write
awaited inside the cycle); until then the chart refuses it.

### The transit timetable

poller-transit-schedule runs two loops in one process, the daily timetable
and the five-minute situations (SIRI-SX). `TRANSIT_LOOPS` picks them:
`both` (the default, one Deployment), `timetable` or `situations`. Once mode
needs `timetable` alone, or whichever loop returned first would end the
run. TfL has no situations loop, so its timetable CronJob is all of it.

Metrolink's situations loop runs every five minutes, so with
`timetableMode: cronjob` and `situationsEnabled` the network is two
workloads:

| Workload | Runs | Resources |
|---|---|---|
| CronJob `<fullname>-poller-transit-schedule-metrolink` | the timetable, once a day at 03:30 UTC (`TRANSIT_LOOPS=timetable`, `RUN_ONCE`) | `timetableCron.resources`: requests `128Mi`, limit `512Mi`, while it runs |
| Deployment `<fullname>-poller-transit-schedule-metrolink` (the same Deployment, changed in place) | the situations loop alone (`TRANSIT_LOOPS=situations`), always on | `situationsResources`: requests `32Mi`, limit `256Mi` |

Each loop runs in exactly one of them, and CI checks that for every render.
So two pods never XADD the same schema: the CronJob's `Forbid` and
`podReplacementPolicy: Failed` keep its timetable runs apart, and the
situations pod produces no timetable. They share the network's stream and
Redis user, as the two loops did in one pod. The situations Deployment
keeps its `/metrics`, its DistantSignalPollerStale rule
(`transit-situations`) and the `transit-metrolink-situations` freshness
source (30 minutes). The timetable is covered by the scheduled-job alerts
and the `transit-metrolink-timetable` source (36 hours).

A Metrolink run downloads the BODS North West GTFS (about 159 MB) into its
`/work` emptyDir, streams the parse (a 48 MiB peak) and publishes. It runs
at 03:30 UTC, after the 03:00 UTC dump and before TfL (04:00), stations
(04:20), tocs (04:40) and the 05:00 UTC backups.

The chart refuses `timetableMode: cronjob` for `net`. It also refuses it for
a network with `situationsEnabled` but no `situationsResources` (only
Metrolink has them).

A TfL run downloads the Journey Planner export (141 MB on 2026-10-26) into
its `/work` emptyDir, parses it (12 s, a 332 MiB peak), and publishes 61
parts. It requests the Deployment's 448Mi, but only for the run's 20
seconds or so, not all day. It runs at 04:00 UTC, after the 03:00 UTC dump,
before the 05:00 UTC pgBackRest backups, and apart from the other scheduled
pollers, so its peak meets no other. A refused timetable (the feed guard:
a sharp drop, no service today, ...) exits 3: the previous timetable stays
active, the Job fails without downloading again, and
DistantSignalScheduledJobFailed fires (DistantSignalTransitFeedRefused
can't see a run that exports no metrics). A refusal now waits for the next
interval in the always-on loop too, instead of re-downloading the export
on the failed-cycle backoff.

**Capacity.** A Job's requests are only reserved while it runs, so the
448Mi the TfL Deployment held all day (and the 160Mi Metrolink's gives
back) is free between runs, and other pods can take it. If the node has no
room for a run's requests at its time (448Mi at 04:00, 128Mi at 03:30),
the pod waits Pending:
DistantSignalScheduledJobPending fires after 15 minutes, and the run fails
at `activeDeadlineSeconds` (30 minutes). The next day's run, or a manual
one, catches up within the 36-hour freshness allowance.

### poller-tfl's daily jobs

poller-tfl runs a five-minute line-status poll and, while
`pollers.tfl.stops.enabled`, two daily jobs: the stops job and (with
`stops.routes`) the route-sequences job, about 110 TfL calls in all.
`TFL_JOBS` picks them: `all` (the default, one Deployment), `status` or
`daily`. With `pollers.tfl.stops.mode: cronjob` the Deployment runs
`status` and a CronJob `<fullname>-poller-tfl-daily` runs `daily` once a day
at 05:40 UTC. Each daily job skips if its own snapshot on the stream is
fresher than half a day, then waits for its snapshot to reach the stream.
Both jobs run even if one fails. A transient failure of either exits 1, so
the Job retries and the job that succeeded skips. A refused snapshot (the
feed guard) exits 3.

Why 05:40 UTC, when the Deployment ran them in the evening: it is clear of
the 03:00 dump, the 03:30–04:40 scheduled pollers and the 05:00 backups (a
diff takes about 3 minutes). The routes are also fresh before the morning
peak. TfL's rate limit is per key per minute, not per time of day; the
status poll shares the key but makes one call per 5 minutes. A 429 waits
what TfL asks (`Retry-After`), up to six attempts a call, which the
45-minute `activeDeadlineSeconds` covers.

The status poll keeps its `/metrics` and DistantSignalPollerStale
(`tfl`). The daily jobs' `tfl-stops` and `tfl-routes` stale rules drop. They
are covered by the scheduled-job alerts and by DistantSignalIngestSourceStale
for the `tfl-stops` and `tfl-line-routes` sources (2 days). That alert is
on in both modes.

### schedule-reference

schedule-reference publishes the CIF timetable's derived tables once a
night, after the delivery lands (22:00-01:30 London), and sits idle the
rest of the day: about 5Mi between publishes, a 1429Mi peak during one,
against the 1792Mi the `reference` container requested all day in
production. With `scheduleFeed.reference.mode: cronjob` it runs as
`<fullname>-schedule-reference` instead of in the schedulefeed pod.

**The pod.** Its own CronJob (component label `schedule-reference`:
Postgres admits it, and its egress policy allows Postgres and DNS only),
mounting the schedulefeed PVC **read-only** at `/data/schedule-feed`, as
the container did. The PVC is ReadWriteOnce, which binds it to one node,
not one pod: the schedulefeed-sftp pod already shares it that way. In
production it is `local-path` on the single node, its PV
pinned there by node affinity (checked 2026-11-01), so the CronJob's pods
land beside the others. On a multi-node cluster pin them together
(`scheduleFeed.nodeSelector`/`affinity` apply to the CronJob too).

**The schedule.** `*/30 * * * *` in Europe/London, the Deployment's
1800-second poll, so a delivery is picked up as quickly as before (from
extraction to a completed publish took 18-38 minutes, 2026-10-20 to
10-31). The 01:00-02:59 rule above is about heavy runs that DST skips or
repeats; here every run is the same cheap check, and only the one that
finds a new delivery is heavy. On the spring night the 01:00 and 01:30
runs don't exist, so a delivery landing then waits up to an hour more; on
the autumn night a repeated run finds the delivery published (or the lock
held) and exits.

**A run** (`RUN_ONCE=true`, `crates/schedule-reference`'s `run_once`):

1. Takes the run lock, `pg_try_advisory_lock` on a fixed key
   (`ds_runtime::advisory_locks::SCHEDULE_REFERENCE_RUN_KEY`, ASCII
   `dsschref`), on a connection of its own, held for the whole run. If
   another run holds it (a doubled Job, a manual run) it exits 0. The
   Deployment takes the same lock for each cycle, so while the mode
   switches the two never publish at once.
2. Reads its completion marker (`schedule_reference_publishes`), up to 7
   times over about a minute (the Deployment waits forever), and records
   `seeded` in `schedule_reference_signals`. Unreadable: exit 1.
3. Finds the newest complete delivery on the PVC. None, the one the marker
   names, or one an earlier run settled (below): exit 0. That is all most
   runs do, a few seconds.
4. Otherwise publishes every product, with the same in-run retries as the
   Deployment's cycle, and writes the marker: exit 0.

Exits:

| Exit | When | The Job |
|---|---|---|
| 0 | nothing new, lock held, or a complete publish | succeeds |
| 1 | the marker unreadable, or a product failed in a way a retry could fix | retries up to `backoffLimit` (2), each attempt a **full republish**; then the next scheduled run tries again |
| 3 | a product refused as bad data (SQLSTATE class 22/23), or input it can't publish (an ALF with no links, a window with no trains) | fails at once; the delivery is **settled** (`kind = 'settled'`), so later runs skip it until a newer delivery lands |

**No resume.** The Deployment remembered, in memory, which products of a
failed delivery had gone through and redid only the rest. A run keeps
nothing: the next one republishes the whole delivery. That is safe because
every product's publish is idempotent: the crosswalks upsert and prune,
`tiploc_locations` and `fixed_links` replace the table, the line
populations and network departures upsert, the per-date products are diff
publishes under a new publish id (whose first chunk discards whatever an
abandoned attempt staged), and the marker is an upsert. A DB test
(`a_full_republish_leaves_the_tables_as_one_publish_does`) publishes the
same delivery twice and finds the tables as one publish leaves them. The
cost is a heavier retry: the full publish again, 20-odd minutes and the
1.4GiB peak.

**Settled deliveries.** As a Deployment, a delivery with a permanent
failure advanced the in-memory marker (not the durable one), so it was
not attempted again until a restart. A run has no memory, so it records
the delivery as settled instead; otherwise every run would republish it
every 30 minutes until the next delivery. To try it again after a fix:
`DELETE FROM schedule_reference_signals WHERE kind = 'settled'` (as the
owner), then start a run by hand.

**Metrics and alerts.** A run serves no `/metrics`. Its four alerts read
the always-on ingest-writer's gauges of its database rows instead, with
the same windows (docs/alerts.md):

| Alert | As a Deployment | As a CronJob |
|---|---|---|
| DistantSignalScheduleReferenceNotSeeded | `schedule_reference_seeded` 0 for 30m | no `seeded` signal for 1h (`cronNotSeededAfter`: a 30-minute interval plus 30m), not while suspended |
| DistantSignalScheduleReferencePublishStale | `schedule_reference_last_published_delivery_timestamp_seconds` older than 30h | `schedule_reference_recorded_published_delivery_timestamp_seconds` (the newest `schedule_reference_publishes` row) older than 30h |
| DistantSignalSchedulePublishStagedMismatch | `increase(store_schedule_publish_staged_mismatch_total[6h]) > 0` | a `staged_mismatch` signal within 6h |
| DistantSignalScheduleReferencePublishRejected | `increase(schedule_reference_publishes_total{outcome="rejected"}[6h]) > 0` | a `rejected` signal within 6h |

The ingest-writer reads `schedule_reference_signals` and
`schedule_reference_publishes` every minute
(`distant_signal_schedule_reference_recorded_signal_timestamp_seconds{kind, product}`
and `..._recorded_published_delivery_timestamp_seconds`). schedule-reference
records the signals in either mode; only the rules change with the mode.
The scheduled-job alerts cover its runs as for the pollers.

**Capacity.** The Job requests 1536Mi (the 1429Mi peak) and 250m CPU, with
a 4Gi memory limit and 64Mi/512Mi ephemeral storage, only while a run is
going: seconds every half hour, 20-40 minutes once a night. Requests are
fixed when a pod is created, so a run that finds nothing new still needs
the full 1536Mi of room before the scheduler places it, for its 8-16
seconds (production Job durations, 2026-11-16).

*The 1.8GiB budget.* As a Deployment the container held 1792Mi of requests
all day. The CronJob gives that back between runs, and the budget is to
**leave about 1.8GiB of memory requests unclaimed** on the node so each run
finds room. Without a PriorityClass nothing reserves it: any pod, of this
release or another namespace, can take it in between, and only whoever
sizes the node's other workloads keeps it (Ranma-Config,
`docs/specs/resource-tuning-2026-10.md`).

*2026-11-16.* The budget was spent: the node's 41.3GiB allocatable memory
(after k3s's 20Gi system-reserved) was 97% requested. The 20:30 run sat
Pending on "Insufficient memory" for about 75 minutes. A Job's
`activeDeadlineSeconds` counts from the Job's start, Pending time
included, so when room finally appeared the run had about 14 minutes left
before the 90-minute deadline killed it (`DeadlineExceeded`), mid-publish.
The next run then waited Pending in turn, DistantSignalScheduledJobFailed,
DistantSignalScheduledJobPending and Ranma-Config's CronJobNotSucceeding
fired, and that day's derived tables were not republished. This section
predicted it, and the chart had no way to prevent it.

*Priority (the fix).* `scheduleFeed.reference.cron.priorityClassName` (or
`scheduleFeed.priorityClassName`, which also covers the schedulefeed and
SFTP pods) names a PriorityClass for the runs (chart README, "Pod
priority"). With a class above the node's other pods and
`preemptionPolicy: PreemptLowerPriority`, a run that finds no room preempts
lower-priority pods within seconds instead of waiting Pending into its
deadline. Ranma-Config creates the class, outside this chart, before the
value is set; production's is `prod-critical`:

```yaml
apiVersion: scheduling.k8s.io/v1
kind: PriorityClass
metadata:
  name: prod-critical
value: 10000          # above the default 0 and ci-runner's 1000
preemptionPolicy: PreemptLowerPriority
globalDefault: false
description: Distant Signal pods that must be placed, preempting lower ones.
```

The run can only preempt pods below 10000, so what it can free is
everything at the default 0 or below (`background`, -10, goes first) and
`ci-runner`'s pods, not other `prod-critical` ones. The class ranks the
run against every pod on the node, not only this release's: **its victims
can be any namespace's default-priority pods, Coder workspaces included,
and `ci-runner`'s CI jobs, killed mid-run** (a workspace loses its
unsaved state, a CI job fails and must be re-run). Give anything that
must not be preempted a class of its own at or above 10000 before setting
the value. Its cost: every
half-hourly run requests 1536Mi, so while the budget is spent even a no-op
check preempts pods, up to 48 times a day, and the victims' replacements
wait Pending for the seconds the check takes. The budget therefore still
matters; the pre-check below removes the cost.

*The deadline.* Kubernetes has no Job field for a scheduling timeout
separate from the run's (checked against the batch/v1 Job API of the
production cluster's v1.36, k3s v1.36.4+k3s1, 2026-11-16).
`startingDeadlineSeconds` only bounds how late the controller may create
the Job, not how long its pod waits. A pod's own
`spec.activeDeadlineSeconds` counts from the pod's `startTime`, which the
kubelet sets once the pod is bound to a node, so it would exclude Pending;
the chart does not use it, because a pod killed at its own deadline is
SIGTERMed then SIGKILLed, and the failure policy reads exit 137 as an OOM
kill (fail at once) and 143 as transient (a full republish, up to
`backoffLimit`), so the run's real failure would be misreported.
`concurrencyPolicy: Forbid` stays: a Pending run blocks the next ones
(skipped, not queued), and it publishes the moment it is placed. Raising
`activeDeadlineSeconds` would give a Pending run longer to be placed, at
the cost of a hung run living as long; with a priority class it is not
needed. The requests stay at the 1429Mi peak plus 7%: lower would let the
nightly publish run past its request, where node memory pressure evicts it
first.

*The pre-check (not built yet).* The heavy request is only needed when
there is a delivery to publish, about once a night. A small pod can't hand
over to a bigger one (requests are per pod), so the check has to be a pod
of its own that then starts the heavy Job, and nothing in this chart or
the binary can do that today:

- The check needs the binary's own rules: the newest directory under
  `/data/schedule-feed` with schedule-ingest's completion marker and both
  `RJTTF*MCA.txt` and `RJTTF*MSN.txt` (`crates/schedule-reference`'s
  `discovery::latest_complete_delivery`), against the marker
  (`schedule_reference_publishes`) and the `settled` signal. Copying them
  into a shell script would drift from the binary's.
- Starting the heavy Job needs the Kubernetes API: a ServiceAccount with
  its token mounted, a Role allowing `create` on `jobs` and `get` on the
  heavy `cronjobs` (pgBackRest's `pods/exec` Role is the precedent), an
  egress rule to the API server, and an image with both a shell and
  kubectl (the pinned `registry.k8s.io/kubectl` has no shell).
- DistantSignalScheduleReferenceNotSeeded expects a `seeded` signal within
  every hour; if the heavy run only ran nightly, the check would have to
  record it.

The follow-up, in order:

1. **ds-api**: a check-only once mode for schedule-reference (for example
   `RUN_ONCE_MODE=check`): take the run lock (held: exit 0), read the
   marker, record `seeded`, run discovery and read `settled`, and exit 0
   when there is nothing new or a distinct code (say 10) when a delivery
   is waiting. It must not build the index, so it stays in tens of MiB.
   No ds-core change: it reads and writes only rows the
   `schedule_reference` role already does.
2. **ds-deploy**: a `<fullname>-schedule-reference-check` CronJob (every 30
   minutes, requests about 32Mi, the same image, role and read-only PVC)
   whose init container runs the check and writes its result to an
   emptyDir, and whose kubectl container runs
   `kubectl create job --from=cronjob/<fullname>-schedule-reference` when
   it says a delivery is waiting. The heavy CronJob becomes a template
   only (`suspend: true`, the priority class, the same failure policy).
   The Role, ServiceAccount and egress rule above go with it, and the
   scheduled-job alerts watch the check CronJob, while the heavy Jobs keep
   their CronJob owner, so DistantSignalScheduledJobFailed still sees
   them. A check running beside a publish adds its own pool and lock
   session to the role's connections, so the chart's computed limit for
   `schedule_reference` has to count both.

**Connections.** The run lock's session is one connection beside the pool
(3), so the role's computed limit is now pool + 2 (5), in either mode.

**Skipping unchanged dates.** Each delivery republishes every date of the
window. With `scheduleFeed.reference.skipUnchangedDates: true` (off by
default, in either mode) a date of `schedule_destination_departures` or
`schedule_calling_points_full` is left alone when its rows have the digest
its last complete publish stored (`schedule_publish_digests`) and Postgres's
own hash of the table's rows agrees. Everything else, the completion marker
included, is written as before, so the freshness alerts and the readers see
an ordinary publish.

- `store_schedule_publish_dates_total{product,outcome}` counts the dates
  `skipped`, `changed` and `unchanged` (published, with no row changed), and
  each publish logs one line for each of the two tables with `skipped`,
  `changed`, `unchanged` and `mismatched`. A CronJob run has no `/metrics`,
  so there only the log says it.
- `schedule_reference_digest_table_mismatches_total{product}` counts dates
  whose table no longer held what the digest was taken from. They were
  published in full, and each logs a warning that "the table no longer
  holds what was published". A few after a rollback or a spell with the
  switch off are expected. Nothing alerts on it yet.
- To make a publish write everything, set
  `scheduleFeed.reference.forceFullPublish: true` until one has run. It does
  not start a publish: a delivery already published is still not republished.
- Turning it off, rolling the image back and running two versions during a
  deploy are all safe, with nothing to clear: a digest left behind is only
  believed when the table agrees.

To turn it on, with a schedule-reference image that reads it pinned:

1. Set `scheduleFeed.reference.skipUnchangedDates: true` and wait for the
   next new delivery to be published. It writes every date (`skipped=0` in
   both log lines) and stores the digests. `schedule_publish_digests` then
   holds one row for each date of the window for each of the two tables:

   ```sql
   SELECT product, count(*), min(service_date), max(service_date)
   FROM schedule_publish_digests GROUP BY product;
   ```

   Both products should show `forwardPublishDays` + 1 dates, from today.
2. After the delivery after that, `skipped` should be above 0 for both
   tables. 0 is right only if that delivery changed every date.
3. In both runs' logs, look for the "no longer holds what was published"
   warning and for `mismatched` above 0. There should be none. If one
   appears with no rollback, second publisher or hand edit to explain it,
   turn the switch off and find out what wrote the table: the dates it
   names were republished in full, so the tables are right meanwhile.

**Switching.** Set `scheduleFeed.reference.mode: cronjob`; the release
recreates the schedulefeed pod without `reference` (schedule-ingest
restarts with it; SFTP is in its own pod) and creates the CronJob, which
first runs at the next :00 or :30. A manual run
(`kubectl create job --from=cronjob/<fullname>-schedule-reference ...`)
should log "no new delivery to publish" and exit 0 within seconds.
`scheduleFeed.reference.resources` no longer applies; the run uses
`scheduleFeed.reference.cron.resources`. **Rollback:** set it back to
`deployment` (or remove it). The container returns, seeds from the same
marker and does not republish a published delivery. The tables, the
marker and the signals are the same either way; a delivery settled by a
run is attempted again by the Deployment (it doesn't read `settled`).

### Switching a worker over, and back

The same for each (shown for tocs; stations uses `pollers.stations.mode`,
a transit timetable `pollerTransitSchedule.networks.<network>.timetableMode`;
for Metrolink the release changes the Deployment to situations only rather
than deleting it). To
switch, set `pollers.tocs.mode: cronjob` in the deploy values. The
release deletes the Deployment and creates the CronJob, which first runs at
`cron.schedule` (04:40 UTC). To check it before then, start a run by hand
(`kubectl create job --from=cronjob/<fullname>-poller-tocs ...`). Within
half a day of the Deployment's last fetch, that run logs the skip and
exits 0.

To roll back, set `pollers.tocs.mode: deployment` (or remove the value). The
Deployment returns and waits out what is left of its day from the same
cursor, so it doesn't re-fetch. Nothing else changes: the stream, the
writer, the Redis user and the database are the same either way.

## bank-holidays

`api.bankHolidays.cronjob.enabled` moves the bank holidays fetch (ds-api's
`bank_holidays_sync`) out of the api and into a CronJob.

**Why.** The api's loop takes an advisory lock (`dslpbhol`) on a pool
connection and wakes hourly. At a rollout the old pod still holds the lock
at the new pod's first tick, so nobody runs the loop until the next tick, an
hour later, and `DistantSignalWriterLoopUnowned` and `DistantSignalWriterLoopStale`
(which cover every loop with a lock session) fire. The CronJob has no lock.

**What runs.** The api image's `/usr/local/bin/bank_holidays_sync`: it
reads `bank_holidays_sync`, and fetches `api.bankHolidays.url` only if the
last success is `intervalHours` old and the last attempt is over 50
minutes old (the loop's rule), so a run every six hours fetches about daily
and retries a failure at the next run. It applies a plausible response in
one transaction, records the attempt, and exits non-zero if the fetch failed
or the response was implausible (the stored holidays are unchanged). Run
one by hand with `kubectl create job --from=cronjob/<fullname>-bank-holidays
<name>`, and add `--force` to `args` to fetch regardless of the last success.

**Role and network.** The api's database role (`postgresql.roles.perService.api.connect`,
else the app role): ds-core's `db-grants.yaml` gives the api `SIU` on
`bank_holidays_sync` and `SIUD` on `bank_holidays`, which is everything the
sync touches, and no other service writes them, so no new role or grant
is needed. A `narrow` role of its own would only drop the api's other
grants (sessions, user data) from a pod that has internet egress; it would
cost a role, a secret and a grants change in ds-core, and `api-maintenance`
already runs as the api role. Its NetworkPolicy (`<fullname>-bank-holidays`)
allows DNS, Postgres and the public internet on the port of
`api.bankHolidays.url` (443); Postgres admits its `bank-holidays` component
label. With the CronJob on, the api's own internet rule for the URL is not
rendered.

**Switching over.** The same value turns the api's loop off
(`BANK_HOLIDAYS_LOOP_ENABLED=false`). The api then runs no fetch loop and
takes no lock; each replica only refreshes the two gauges from the table
every hour, so `DistantSignalBankHolidaysStale` keeps measuring the table.
The loop alerts need no change: they are plain comparisons on
`distant_signal_loop_*` series, and the loop's series disappear with the
last old pod. Order:

1. ds-api release with the binary and the switch (the switch defaults to
   `true`: nothing changes), pinned by ds-deploy's api image.
2. Set `api.bankHolidays.cronjob.enabled: true` in the Ranma-Config values
   (needs `api.bankHolidays.enabled`) and release. The CronJob and the api's
   `BANK_HOLIDAYS_LOOP_ENABLED=false` arrive together. During the rollout an
   old pod's loop and the CronJob may both fetch: harmless, the apply is one
   transaction and idempotent.
3. Check `kubectl get cronjob`, a first Job's log (`bank holidays are fresh`
   or `bank holidays synced`) and that `distant_signal_api_bank_holidays_last_success_seconds`
   is still advancing after the next fetch is due.

**Rollback.** Set `api.bankHolidays.cronjob.enabled: false`: the CronJob
goes and the api's loop is back (`BANK_HOLIDAYS_LOOP_ENABLED=true`) on the
rolling release. Nothing is lost in between: the holidays are about
two years ahead, and the table keeps what was stored.

**Alerts.** The generic [scheduled jobs](alerts.md#scheduled-jobs) alerts
cover it (`DistantSignalScheduledJobFailed`, `DistantSignalScheduledJobStale`,
`OOMKilled`, `Pending`); `DistantSignalBankHolidaysStale` covers the data.

## Alerts

From kube-state-metrics, in the `<fullname>-scheduled-jobs` PrometheusRule
(`metrics.prometheusRule.scheduledJobs`):

- `DistantSignalScheduledJobFailed`: a run failed, with the reason.
- `DistantSignalScheduledJobStale`: no success for 1.5 times the schedule
  interval (and at least 30 minutes), while no run is going (a long run
  ends by `activeDeadlineSeconds`; if it hits that, it fails).
- `DistantSignalScheduledJobOOMKilled`: a Job pod was killed at its memory
  limit. The cluster's restart-based OOM alert can't see this: nothing
  restarts under `restartPolicy: Never`.
- `DistantSignalScheduledJobPending`: a Job pod can't be scheduled, or its
  image won't pull.

A short-lived pod is gone before Prometheus scrapes it, so these alerts read
the Job and pod objects, not the run's own `/metrics`; a run's details are in
its log.

## When one fails

1. `kubectl get jobs -n distant-signal --sort-by=.metadata.creationTimestamp`
   and `kubectl describe job <job>`: the Failed condition's reason, and for
   a pod failure policy, which rule matched.
2. `kubectl logs -n distant-signal job/<job>` (kept until the TTL).
3. Run it again now, if the next run is far off:
   `kubectl create job -n distant-signal --from=cronjob/<cronjob> <cronjob>-manual-$(date +%s)`.
4. To stop it for a while, set the CronJob's `suspend` value (or
   `kubectl patch cronjob <cronjob> -p '{"spec":{"suspend":true}}'`, which the
   next Helm upgrade reverts). A run already going is not stopped.

**OOMKilled:** raise the workload's `resources.limits.memory` (the run's peak
plus half again) and release.

**Pending:** a scheduled pod reserves its requests only while it runs, so the
room it needs at its time can have gone to other pods. `kubectl describe pod`
says why it can't be placed. The Pending time counts against the Job's
`activeDeadlineSeconds`, so a run placed late may be killed mid-run. Free
room (lower another workload's requests), or give the workload a PriorityClass that preempts lower
ones (chart README, "Pod priority"; for schedule-reference,
`scheduleFeed.reference.cron.priorityClassName`, [Capacity](#schedule-reference)).
A pod that names a class the cluster doesn't have is never created at all:
the Job shows `FailedCreate` events instead of a Pending pod.

## Rollback

Each CronJob has its own switch (`apiMaintenance.enabled`,
`postgresql.pgbackrest.backup.suspend`, `pollers.tocs.mode`,
`pollers.stations.mode`, `pollers.tfl.stops.mode`,
`pollerTransitSchedule.networks.<network>.timetableMode`,
`scheduleFeed.reference.mode`, `api.bankHolidays.cronjob.enabled`).
Setting a transit network back to `deployment` returns its Deployment to
both loops; the timetable waits out its day from the stream cursor. The
failure policy, the replacement policy and the TTLs need no rollback of
their own: removing them only makes a Job retry an OOM kill, count
evictions, and keep its pods until the history limits.
