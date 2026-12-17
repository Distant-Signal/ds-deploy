# darwin-relay topics: current, new or both

The Rail Data Marketplace publishes the Darwin Push Port on two topics:

| Topic | Payload |
|---|---|
| `prod-1010-Darwin-Train-Information-Push-Port-IIII2_0-JSON` (current) | a JMS envelope whose `bytes` is the Push Port as JSON text |
| `prod-1010-Darwin-Train-Information-Push-Port-IIII2_0` (new) | `{"type":"json","data":{...}}` around a JMS envelope whose `bytes` is base64 Push Port XML |

darwin-relay (ds-ingest #58 and #59; the format and metric details are in
ds-ingest's
[docs/darwin-pushport.md](https://github.com/Distant-Signal/ds-ingest/blob/main/docs/darwin-pushport.md))
reads one topic by default (the Secret's `kafka-topic`) or the list in
`darwinRelay.kafka.topics`, in one consumer group. Nothing in the chart sets
either by default: with both values empty no env is rendered and the relay
behaves as before.

## Settings

| Value | Env | Rendered |
|---|---|---|
| `darwinRelay.kafka.topics` (list, at most 8) | `DARWIN_TOPICS` (comma-joined) | only when non-empty; replaces the Secret's topic |
| `darwinRelay.kafka.topicFormats` (map topic to `auto`, `json` or `jms-json-xml`) | `DARWIN_TOPIC_FORMATS` (`topic=format,...`) | only when non-empty |

The render fails for an entry that is empty, holds a comma or a space, is
repeated, a ninth entry, a format that is not one of the three, or a
`topicFormats` key that is not in `topics` (when `topics` is set). The relay
itself ignores (logs, and counts in `config_errors_total{kind}`) a bad format
entry rather than stopping. Formats are optional: `auto` reads each record by
its shape. Set them once a topic's format is confirmed.

## Modes

```yaml
# current only: the default, nothing to set
darwinRelay:
  kafka:
    topics: []
    topicFormats: {}
```

```yaml
# new only
darwinRelay:
  kafka:
    topics:
      - prod-1010-Darwin-Train-Information-Push-Port-IIII2_0
    topicFormats:
      prod-1010-Darwin-Train-Information-Push-Port-IIII2_0: jms-json-xml
```

```yaml
# both (production, the first step)
darwinRelay:
  kafka:
    topics:
      - prod-1010-Darwin-Train-Information-Push-Port-IIII2_0-JSON
      - prod-1010-Darwin-Train-Information-Push-Port-IIII2_0
    topicFormats:
      prod-1010-Darwin-Train-Information-Push-Port-IIII2_0-JSON: json
      prod-1010-Darwin-Train-Information-Push-Port-IIII2_0: jms-json-xml
```

Both topics together is safe: batch keys name the topic, every stored row is
guarded by its Darwin timestamp and the freshness marker only moves forward,
so the same update arriving twice, or out of order, changes nothing
backwards.

## What to expect on the first start with a new topic

The group has no committed offset for a topic it has never read, and the
chart default is `darwinRelay.kafka.autoOffsetReset: earliest`, so the relay
replays the new topic's whole retention (the owner accepts this). Expected,
once:

- `distant_signal_darwin_relay_consumer_lag{topic}` spikes for the new topic
  and `DistantSignalDarwinConsumerLagHigh` may fire until it catches up;
- `distant_signal_darwin_relay_offset_resets_total{reason="no_committed_offset", topic=<new>}`
  rises by one and `DistantSignalDarwinOffsetReset` may fire once;
- `scripts/check-ingest-rollout.py verify` reports `darwin offset reset` as
  FAIL once, unless told the topic is new:
  `--allow-new-topic prod-1010-Darwin-Train-Information-Push-Port-IIII2_0`
  (repeatable; excuses only `reason="no_committed_offset"` on that topic, any
  other reset still fails; see [ingest-rollout.md](ingest-rollout.md));
- `distant_signal_darwin_relay_rows_total` (it has no `topic` label) counts
  the rows of both topics, so `DistantSignalDarwinCoverageLow` compares a
  window with both against the day before with one: it cannot fire while both
  run, and may fire for a day after one topic is removed again.

`DistantSignalDarwinRelayStalled` fires only when every topic is stalled
(`min by (namespace)`), as the relay's own rebuild gate does, so a silent old
topic beside a healthy new one does not page. `DistantSignalDarwinPushPortStale`
and `DistantSignalDarwinFeedSilent` use the newest message across topics.

## What to watch

- `DistantSignalDarwinTopicSilent` (warning, not paged): one topic has had no
  record for 15 minutes (10 more to fire) while the other flows, outside the
  02:00-03:00 UTC gap, also after a relay restart. A dead old topic nags as
  this warning until it speaks again, by design. Either topic going quiet is
  not an outage while the other flows, but the redundancy is gone; see its
  [runbook](alerts.md#distantsignaldarwintopicsilent). It stays quiet when
  both are silent (FeedSilent's) and with one topic configured.
- `DistantSignalDarwinTopicsDiverged` (info): both topics flow but their
  newest `last_sequence` differ by over 1000 for 30 minutes (normally 0-9)
  while both are current: one topic lags the other (a pause or a replay does not
  fire it; drops show in `sequence_gaps_total`);
  [runbook](alerts.md#distantsignaldarwintopicsdiverged).
- Per topic, by hand: `time() - last_message_timestamp_seconds{topic}`,
  `silence_seconds{topic}`, `consumer_lag{topic}`, `stalled{topic}`,
  `records_total{topic,outcome}`, `last_sequence{topic}` and
  `sequence_gaps_total{topic}`.

## Checks after applying

- the relay is Ready on the intended image (the Deployment is `Recreate`, one
  replica: a gap of seconds, resuming from the committed offset);
- `distant_signal_darwin_relay_records_total{topic,outcome}`: `document` rises
  on each topic, `malformed` and `xml` stay flat;
- `time() - distant_signal_darwin_relay_last_message_timestamp_seconds{topic}`
  is small for the new topic (the old topic's may be flat if it is silent);
- `distant_signal_darwin_relay_future_timestamps_total` and
  `config_errors_total` stay 0;
- `consumer_lag{topic}` spikes during the replay, then returns to 0;
- `distant_signal_darwin_services` rows for today keep growing and the
  boards say `liveDataAvailable: true`.

## Rollback

Unset both values (`topics: []`, `topicFormats: {}`): the relay reads the
Secret's topic again and resumes from its committed offset. The new topic's
committed offsets stay in the group for as long as the broker keeps them, so
adding it again soon resumes there; after that it replays again.
