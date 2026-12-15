# Planner station groups: shadow rollout

The trip planner can treat the stations of a group (St Pancras `STP` over `SPL`
and `SPX`, Paddington `PAD` over `PDX`, Reading `RDG` over `RDZ`) as one for
interchanges. `shadow` is the way to see what turning it `on` would change:
the served plan is the `off` one, and for a sampled fraction of `/Trips/plan`
requests the api plans again in the background with the groups and only counts
how the two differ. The behaviour, the bounds and the metrics are in ds-api's
[docs/trip-planner-station-groups.md](https://github.com/Distant-Signal/ds-api/blob/main/docs/trip-planner-station-groups.md);
this page is what to set here.

## Values

| Value | Env | Default | Range |
|---|---|---|---|
| `api.tripPlanStationGroups` | `TRIP_PLAN_STATION_GROUPS` | `"off"` (renders `false`) | `off`, `shadow`, `on` (`true`, `false`) |
| `api.tripPlanStationGroupsShadowSample` | `TRIP_PLAN_STATION_GROUPS_SHADOW_SAMPLE` | unset (api: 0, none) | 0 to 1 |
| `api.tripPlanStationGroupsShadowConcurrency` | `TRIP_PLAN_STATION_GROUPS_SHADOW_CONCURRENCY` | unset (api: 1) | 1 or 2 |
| `api.tripPlanStationGroupsShadowTimeoutMs` | `TRIP_PLAN_STATION_GROUPS_SHADOW_TIMEOUT_MS` | unset (api: 3000) | 100 to 10000 |

The chart fails to render a value outside its range. Quote the switch: an
unquoted `off` or `on` is a YAML boolean. The three shadow values render
nothing while unset, and the sample defaults to none, so setting `shadow`
alone compares nothing.

## Enable the shadow

The api image must be the build that reads them (ds-api #177 and later). In
Ranma-Config's values for this chart:

```yaml
api.tripPlanStationGroups: "shadow"
api.tripPlanStationGroupsShadowSample: 0.02
```

(the same keys nested under `api:` in a values file). The api restarts as a
rolling update (`maxSurge: 1`, `maxUnavailable: 0`); no migration, no
schedule-feed roll.

## What to watch

All metrics carry the `distant_signal_` prefix.

- `api_trip_plan_groups_shadow_total{outcome}`: finished comparisons
  (`same`, `better`, `worse`, `different`, `error`, `timeout`).
- `api_trip_plan_groups_shadow_skipped_total{reason}`: sampled but not
  compared (`unsupported`, `no_groups`, `busy`, `load`).
- `api_trip_plan_groups_shadow_seconds{mode}`: each search's time, `off` and
  `on`; `api_trip_plan_groups_shadow_ratio` is on over off.
- `api_trip_plan_groups_shadow_delta_minutes{outcome}`: minutes better or
  worse.
- `api_trip_plan_groups_shadow_member_legs_total`: comparisons whose best (or
  any) itinerary has a leg at a member CRS the `off` plan does not have.

## Decision rule

Leave it a few days, then (ds-api's rule) go to `on` when all hold:

- at least 200 compared requests (`total` over `better`, `worse`, `same` and
  `different`), with some `better` at each group station the groups exist for;
- `skipped_total{reason="no_groups"}` 0 (else the groups table is unread),
  `error` 0 and `timeout` near 0;
- the on-search p95 within 1.5 times off's, and the `ratio` p95 below about 2;
- `worse` is not a blocker by itself (some is correct by design, such as the
  35 minute change at `STPANCI`), but review the logged `worse` lines and the
  `delta_minutes{outcome="worse"}` distribution for a large or common delta, or
  one no group change time explains.

`on` is a separate change to the same value.

## Rollback

Unset the values (or set `api.tripPlanStationGroups: "off"`) and let the api
restart: it is a rolling update, nothing persists, and the served plans were
never changed by the shadow.
