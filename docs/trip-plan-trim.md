# Trimmed journey searches

A journey search reads every train of the hours it covers, though most run
nowhere near the journey. A trimmed one first drops the trains that can't be
part of it, and finds the same journeys sooner. It has two settings, both off
by default, and neither needs the other. How it works and the metrics' details
are in the module docs of ds-api's `trip_plan_trim.rs` and `trim.rs`; this page
is what to set here, and when.

## Values

| Value | Env | Default | What it does |
|---|---|---|---|
| `api.tripPlanTrim.enabled` | `TRIP_PLAN_TRIM_ENABLED` | `false` | Answers `/Trips/plan?results=departures` with trimmed searches |
| `api.tripPlanTrim.checkSample` | `TRIP_PLAN_TRIM_CHECK_SAMPLE` | `0` | Fraction of `/Trips/plan` requests, 0 to 1, planned twice more in the background, in full and trimmed, and compared |

At its default neither variable renders. The chart fails to render a value
outside its range. The pinned api image must read them: an older one ignores
both, and the check then counts nothing.

## Turn the check on

Set `api.tripPlanTrim.checkSample: 0.1`, with `metrics.prometheusRule` on so
that
[DistantSignalTripPlanTrimDifferent](alerts.md#distantsignaltripplantrimdifferent)
comes with it. It changes no answer. Don't set `TRIP_PLAN_TRIM_CHECK_SAMPLE`
through `api.extraEnv`: the check then runs without the alert. A checked request
costs about two more plans, and a running check can keep one more timetable in
memory, so look at the api's memory before raising the sample.

All metrics carry the `distant_signal_` prefix.

- `api_trip_plan_trim_check_total{kind, outcome}`: finished checks (`same`,
  `different`, `error`, `timeout`). `different` includes a trimmed plan that
  failed alone; `error` is a full one that failed.
- `api_trip_plan_trim_check_skipped_total{reason}`: sampled but not checked,
  because another check was running (`busy`) or the planner was in use
  (`load`).
- `api_trip_plan_trim_check_seconds{kind, search}`: how long each plan took,
  `full` and `trimmed`; `api_trip_plan_trim_check_ratio{kind}` is trimmed over
  full.

## Turn the trimmed answers on

**Any `different`, before or after, means `api.tripPlanTrim.enabled` is
`false`** until the bug is found and fixed.

Look at `skipped_total{reason="load"}` first. If it is over about a fifth of the
sampled requests, the checks mostly show quiet times, so the counts below prove
less: keep the check on for longer. Then turn it on when all hold on one api
build:

1. at least 1,000 checks of `kind="departures"` are `same`, over at least 7
   days;
2. none of any `kind` is `different`. Check the count itself for each pod, over
   the whole period, and not only that the alert was quiet. This must have nothing above 0:
   `max by (pod, kind) (max_over_time(distant_signal_api_trip_plan_trim_check_total{outcome="different"}[7d]))`
   (with the period you are judging). A difference in a pod that stops before
   its next scrape is only in the api's log, as
   `a trimmed trip plan differs from the full one`, so look there too;
3. `error` and `timeout` together are under 1% of the departures checks;
4. for departures, the median `ratio` is at most 0.5, and fewer than 5% of the
   checks have one above 1;
5. for departures, the trimmed plans' 95th percentile time is at most three
   quarters of the full ones';
6. the comparison in ds-api #248, run again on that build, has no difference. It
   has to include `acrossMidnight`, late and cancelled trains, and re-plans: the
   check repeats only the first search of a request's first date.

With too few requests for that in 7 days, wait for the counts.

`api.tripPlanTrim.enabled: true` is then a change of its own. Leave the check on
for a week after it. A live page can differ from what it would have been, because
a request has one time budget: quicker searches leave time for a re-plan, and
cut fewer pages short. So `api_trip_plan_departures_replans_total` goes up and
`api_trip_plan_departures_cut_short_total{reason="limit"}` down. That isn't a
fault.

## Rollback

Set `api.tripPlanTrim.enabled: false` (and `checkSample: 0` to stop the check as
well) and let the api restart. It is a rolling update and nothing is stored.
