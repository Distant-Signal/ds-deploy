{{/*
api.chatbotAccess and api.chatbotAccessGroup were removed on 2026-10-14:
the embedded chatbot (/chat) is open to every logged-in user, with no
setting. Like the other removed values in this chart, a values file that
still sets either key fails the render rather than being ignored, so the
stale key is deleted instead of lingering as a setting that does nothing.
*/}}
{{- define "distant-signal.removedChatbotAccessGuard" -}}
{{- $set := list -}}
{{- range $key := list "chatbotAccess" "chatbotAccessGroup" -}}
{{- if hasKey $.Values.api $key -}}
{{- $set = append $set (printf "api.%s" $key) -}}
{{- end -}}
{{- end -}}
{{- if $set -}}
{{- fail (printf "%s: removed on 2026-10-14. The embedded chatbot (/chat) is now open to every logged-in user (logged-out visitors still get the sign-in prompt), and nothing reads an SSO group for it any more. Delete these keys from your values." (join ", " $set)) -}}
{{- end -}}
{{- end }}

{{/*
Chart name, overridable.
*/}}
{{- define "distant-signal.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Fully-qualified release name. Every object in this chart derives its name
from this, so overriding it renames the whole install consistently.
*/}}
{{- define "distant-signal.fullname" -}}
{{- if .Values.fullnameOverride }}
{{- .Values.fullnameOverride | trunc 63 | trimSuffix "-" }}
{{- else }}
{{- $name := default .Chart.Name .Values.nameOverride }}
{{- if contains $name .Release.Name }}
{{- .Release.Name | trunc 63 | trimSuffix "-" }}
{{- else }}
{{- printf "%s-%s" .Release.Name $name | trunc 63 | trimSuffix "-" }}
{{- end }}
{{- end }}
{{- end }}

{{/*
Chart name-and-version for the helm.sh/chart label.
*/}}
{{- define "distant-signal.chart" -}}
{{- printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Selector labels. Call as:
  {{- include "distant-signal.selectorLabels" (dict "root" . "component" "api") }}
These land in an immutable `selector.matchLabels`, so nothing that changes
between releases (version, chart version) may appear here.
*/}}
{{- define "distant-signal.selectorLabels" -}}
app.kubernetes.io/name: {{ include "distant-signal.name" .root }}
app.kubernetes.io/instance: {{ .root.Release.Name }}
app.kubernetes.io/component: {{ .component }}
{{- end }}

{{/*
Full common label set. Call as:
  {{- include "distant-signal.labels" (dict "root" . "component" "api") }}

`distant-signal/group` is the component's group from components.yaml
(ingest, schedule-feed, migrate, roles, ...; the chart README's "Component
map"), so a tool can select a group's objects by label, e.g.
`kubectl get all -l distant-signal/group=schedule-feed`. It is on object
metadata only: never in a selector (immutable) nor a pod template (it
would roll pods).
*/}}
{{- define "distant-signal.labels" -}}
helm.sh/chart: {{ include "distant-signal.chart" .root }}
{{ include "distant-signal.selectorLabels" . }}
{{- if .root.Chart.AppVersion }}
app.kubernetes.io/version: {{ .root.Chart.AppVersion | quote }}
{{- end }}
app.kubernetes.io/managed-by: {{ .root.Release.Service }}
app.kubernetes.io/part-of: distant-signal
distant-signal/group: {{ include "distant-signal.componentGroup" . }}
{{- end }}

{{/*
A component's group from components.yaml. Fails the render for a
component the file does not map, so a new workload cannot ship unmapped.
Takes (dict "root" $ "component" <component>).
*/}}
{{- define "distant-signal.componentGroup" -}}
{{- $map := .root.Files.Get "components.yaml" | fromYaml -}}
{{- $group := get ($map.components | default dict) .component -}}
{{- if not $group -}}
{{- fail (printf "component %q is not in charts/distant-signal/components.yaml; add it to a group there (the chart README's \"Component map\")." .component) -}}
{{- end -}}
{{- $group -}}
{{- end }}

{{/*
Pod-template label set: the selector labels plus part-of and managed-by,
and nothing that changes between releases. Call as:
  {{- include "distant-signal.podLabels" (dict "root" . "component" "api") }}
Use it in every Deployment/StatefulSet/Job/CronJob pod template; the
objects' own metadata keeps the full `distant-signal.labels`. Any change to
a pod template rolls its pods, and `helm.sh/chart` (the chart version, which
CI stamps with the run number) and `app.kubernetes.io/version` (appVersion,
`sha-<commit>`) change on every CI build, so with them every release
restarted every workload, Redis (Recreate: an outage window) and
schedulefeed included, even when its image and settings were unchanged.
Without them a pod restarts only when its own spec (image digest, env,
config checksums) changes. scripts/check-pod-labels-chart.py fails CI if a
pod template carries either label again. The bundled Postgres StatefulSet
keeps its older selector-labels-plus-part-of set (no managed-by), so this
helper's introduction doesn't restart Postgres.
*/}}
{{- define "distant-signal.podLabels" -}}
{{ include "distant-signal.selectorLabels" . }}
app.kubernetes.io/managed-by: {{ .root.Release.Service }}
app.kubernetes.io/part-of: distant-signal
{{- end }}

{{/*
ServiceAccount name. Takes root.
*/}}
{{- define "distant-signal.serviceAccountName" -}}
{{- if .Values.serviceAccount.create }}
{{- default (include "distant-signal.fullname" .) .Values.serviceAccount.name }}
{{- else }}
{{- default "default" .Values.serviceAccount.name }}
{{- end }}
{{- end }}

{{/*
The enricher pod's ServiceAccount: its dedicated one (enricher.serviceAccount,
`<fullname>-enricher` unless named) when created or named, else the shared
one above. Takes root.
*/}}
{{- define "distant-signal.enricherServiceAccountName" -}}
{{- $sa := .Values.enricher.serviceAccount | default dict -}}
{{- if $sa.create -}}
{{- default (printf "%s-enricher" (include "distant-signal.fullname" .) | trunc 63 | trimSuffix "-") $sa.name -}}
{{- else if $sa.name -}}
{{- $sa.name -}}
{{- else -}}
{{- include "distant-signal.serviceAccountName" . -}}
{{- end -}}
{{- end }}

{{/*
"true" when enricher.llm.auth is a workload identity federation mode
(openaiWifAuthentik / openaiWifKubernetes / anthropicWifAuthentik), empty
for apiKey; fails on any other value. Takes root.
*/}}
{{- define "distant-signal.enricherWif" -}}
{{- $auth := .Values.enricher.llm.auth | default "apiKey" -}}
{{- if not (has $auth (list "apiKey" "openaiWifAuthentik" "openaiWifKubernetes" "anthropicWifAuthentik")) -}}
{{- fail (printf "enricher.llm.auth=%q is not one of apiKey, openaiWifAuthentik, openaiWifKubernetes, anthropicWifAuthentik." $auth) -}}
{{- end -}}
{{- if ne $auth "apiKey" -}}true{{- end -}}
{{- end }}

{{/*
"true" in an Authentik-backed workload identity mode (openaiWifAuthentik,
anthropicWifAuthentik). Takes root.
*/}}
{{- define "distant-signal.enricherWifAuthentik" -}}
{{- if has (.Values.enricher.llm.auth | default "apiKey") (list "openaiWifAuthentik" "anthropicWifAuthentik") -}}true{{- end -}}
{{- end }}

{{/*
Where the enricher's projected identity token is mounted: the historical
/var/run/secrets/openai in the OpenAI modes (unchanged renders), a
provider-neutral /var/run/secrets/llm-identity in anthropicWifAuthentik.
Takes root.
*/}}
{{- define "distant-signal.enricherIdentityTokenDir" -}}
{{- if eq (.Values.enricher.llm.auth | default "apiKey") "anthropicWifAuthentik" -}}
/var/run/secrets/llm-identity
{{- else -}}
/var/run/secrets/openai
{{- end -}}
{{- end }}

{{/*
The token-exchange URL of the current workload identity mode. Takes root.
*/}}
{{- define "distant-signal.enricherTokenExchangeUrl" -}}
{{- if eq (.Values.enricher.llm.auth | default "apiKey") "anthropicWifAuthentik" -}}
{{- .Values.enricher.llm.workloadIdentity.anthropic.tokenExchangeUrl -}}
{{- else -}}
{{- .Values.enricher.llm.workloadIdentity.tokenExchangeUrl -}}
{{- end -}}
{{- end }}

{{/*
"true" when enricher.llm.provider is anthropic (the Claude API), empty for
openai (the default); fails on any other value. Takes root.
*/}}
{{- define "distant-signal.enricherAnthropic" -}}
{{- $provider := .Values.enricher.llm.provider | default "openai" -}}
{{- if not (has $provider (list "openai" "anthropic")) -}}
{{- fail (printf "enricher.llm.provider=%q is not one of openai, anthropic." $provider) -}}
{{- end -}}
{{- if eq $provider "anthropic" -}}true{{- end -}}
{{- end }}

{{/*
The enricher's LLM base URL: enricher.llm.anthropic.baseUrl with the
anthropic provider, else enricher.llm.baseUrl. Takes root.
*/}}
{{- define "distant-signal.enricherLlmBaseUrl" -}}
{{- if include "distant-signal.enricherAnthropic" . -}}
{{- .Values.enricher.llm.anthropic.baseUrl -}}
{{- else -}}
{{- .Values.enricher.llm.baseUrl -}}
{{- end -}}
{{- end }}

{{/*
Audience of the enricher's projected service-account token:
workloadIdentity.tokenAudience, else (an Authentik mode) the Authentik
client ID. Takes root.
*/}}
{{- define "distant-signal.enricherTokenAudience" -}}
{{- $wi := .Values.enricher.llm.workloadIdentity -}}
{{- if $wi.tokenAudience -}}
{{- $wi.tokenAudience -}}
{{- else if include "distant-signal.enricherWifAuthentik" . -}}
{{- $wi.authentik.clientId -}}
{{- end -}}
{{- end }}

{{/*
Image reference. Call as:
  {{ include "distant-signal.image" (dict "root" . "image" .Values.api.image) }}
An empty `tag` falls back to the chart's appVersion. An explicit
`.image.digest` (e.g. `sha256:...`) takes priority over both: when set, the
rendered reference is `<repo>@<digest>` and `tag`/appVersion are ignored
entirely -- `repo:tag@digest` is valid OCI syntax, but the digest silently
wins on pull anyway, so rendering a tag alongside it would just be
misleading. Only this chart's first-party, CI-built images (api,
aggregator, notifier, enricher, frontend, the pollers, trustConsumer,
fullCoverageConsumer, trustBacklogConsumer, movementRelay,
pollerIrishRailGtfs/Live, pollerNirStations, scheduleFeed.ingest/reference,
migrate)
carry a `digest` field at all -- see each's own `image.digest` values.yaml
comment (canonical copy: `api.image.digest`): values.yaml commits every
one, and Renovate bumps them.

When `.Values.global.imageRegistry` is set, it replaces whatever comes
before the last two `/`-separated segments of `.image.repository` (e.g.
`ghcr.io/distant-signal/images/api` -> keep `images/api`,
prepend the override), so a single
`--set global.imageRegistry=registry.example.com/myfork` re-points every
image this chart renders -- including postgres/redis/devAuthentik/
sftpgo -- at a private mirror without touching each service's own
`image.repository`. A repository with two or fewer segments (e.g. the
bundled `postgres`/`redis` defaults) is kept whole and the registry is
just prepended in front of it. This override logic is shared by both the
digest and tag branches below. NOTE: this chart no longer builds/deploys
the derived MCP service ("distant-signal-mcp") itself, so there is no
railMcp image to re-point here any more -- see railMcp's own values.yaml
comment for how to link this chart's frontend to a separately, externally
deployed instance instead.
*/}}
{{- define "distant-signal.image" -}}
{{- $repo := .image.repository -}}
{{- if .root.Values.global.imageRegistry -}}
{{- $parts := splitList "/" $repo -}}
{{- if gt (len $parts) 2 -}}
{{- $repo = join "/" (slice $parts (sub (len $parts) 2) (len $parts)) -}}
{{- end -}}
{{- $repo = printf "%s/%s" .root.Values.global.imageRegistry $repo -}}
{{- end -}}
{{- if .image.digest -}}
{{- printf "%s@%s" $repo .image.digest }}
{{- else -}}
{{- printf "%s:%s" $repo (default .root.Chart.AppVersion .image.tag) }}
{{- end -}}
{{- end }}

{{/*
Per-component object names. Each takes root.
*/}}
{{- define "distant-signal.postgresFullname" -}}
{{- printf "%s-postgres" (include "distant-signal.fullname" .) | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
One postgresql.config value, rendered as Postgres expects it after
`-c name=`. YAML hands Helm whole numbers as float64 (so a bare 100000000
would print as 1e+08) and YAML 1.1 turns a bare on/off into a bool: whole
floats print as integers and bools as on/off. Everything else, including
unit strings like 512MB, prints as-is. Takes the value.
*/}}
{{- define "distant-signal.postgresConfValue" -}}
{{- if kindIs "bool" . -}}
{{- ternary "on" "off" . -}}
{{- else if and (kindIs "float64" .) (eq (float64 (int64 .)) .) -}}
{{- int64 . -}}
{{- else -}}
{{- toString . -}}
{{- end -}}
{{- end }}

{{- define "distant-signal.apiFullname" -}}
{{- printf "%s-api" (include "distant-signal.fullname" .) | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Delegated access (api.delegated; docs/connected-apps.md). The client list
as the JSON DELEGATED_CLIENTS takes, "[]" when empty.
*/}}
{{- define "distant-signal.delegatedClientsJson" -}}
{{- $clients := dig "delegated" "clients" list .Values.api | default list -}}
{{- toJson $clients -}}
{{- end }}

{{/*
"true" when at least one delegated client is enabled (the api then binds
the delegated listener), else "".
*/}}
{{- define "distant-signal.delegatedEnabled" -}}
{{- $on := false -}}
{{- range (dig "delegated" "clients" list .Values.api | default list) -}}
{{- if not (kindIs "map" .) -}}
{{- fail "api.delegated.clients: every entry must be a map with name, displayName, issuerUrl, audience and maxScopes" -}}
{{- end -}}
{{- if dig "enabled" true . -}}
{{- $on = true -}}
{{- end -}}
{{- end -}}
{{- if $on -}}true{{- end -}}
{{- end }}

{{/*
The delegated listener's port, checked against the api's other ports.
*/}}
{{- define "distant-signal.delegatedPort" -}}
{{- $port := dig "delegated" "port" 8082 .Values.api | int -}}
{{- if eq $port (.Values.api.service.port | int) -}}
{{- fail "api.delegated.port must differ from api.service.port: the delegated listener must never be the port the Ingress and the tunnel reach" -}}
{{- end -}}
{{- if and .Values.metrics.enabled (eq $port (.Values.metrics.port | int)) -}}
{{- fail "api.delegated.port must differ from metrics.port" -}}
{{- end -}}
{{- $port -}}
{{- end }}

{{/*
The personal-token listener's port (api.personalTokens.port), checked
against the api's other ports.
*/}}
{{- define "distant-signal.personalTokensPort" -}}
{{- $port := dig "personalTokens" "port" 8083 .Values.api | int -}}
{{- if eq $port (.Values.api.service.port | int) -}}
{{- fail "api.personalTokens.port must differ from api.service.port: the token listener must have its own Service" -}}
{{- end -}}
{{- if eq $port (dig "delegated" "port" 8082 .Values.api | int) -}}
{{- fail "api.personalTokens.port must differ from api.delegated.port" -}}
{{- end -}}
{{- if and .Values.metrics.enabled (eq $port (.Values.metrics.port | int)) -}}
{{- fail "api.personalTokens.port must differ from metrics.port" -}}
{{- end -}}
{{- $port -}}
{{- end }}

{{/*
"true" while personal API tokens are on, else "". Fails on
api.personalTokens.trustCfConnectingIp without the NetworkPolicy that makes
CF-Connecting-IP trustworthy.
*/}}
{{- define "distant-signal.personalTokensEnabled" -}}
{{- $pt := dig "personalTokens" dict .Values.api -}}
{{- if and (dig "trustCfConnectingIp" false $pt) (not (and .Values.networkPolicy.enabled .Values.networkPolicy.tunnel.enabled (dig "tokenApi" false .Values.networkPolicy.tunnel))) -}}
{{- fail "api.personalTokens.trustCfConnectingIp is true, but networkPolicy.enabled, networkPolicy.tunnel.enabled and networkPolicy.tunnel.tokenApi are not all true. CF-Connecting-IP can be trusted only while nothing but the tunnel connector can reach the token port." -}}
{{- end -}}
{{- if dig "enabled" false $pt -}}true{{- end -}}
{{- end }}

{{/*
"true" when test credentials (api.testAuth, ds-api's docs/test-auth.md) are
on, else empty. Fails the render when they are on without the personal-token
listener (the only one that accepts them) or with any issuer but ds-sso's
distant-signal-test provider; the api refuses to start in both cases too.
*/}}
{{- define "distant-signal.testAuthEnabled" -}}
{{- $ta := dig "testAuth" dict .Values.api -}}
{{- if dig "enabled" false $ta -}}
{{- if not (include "distant-signal.personalTokensEnabled" .) -}}
{{- fail "api.testAuth.enabled needs api.personalTokens.enabled: test credentials are accepted only on the personal-token listener." -}}
{{- end -}}
{{- if ne (dig "issuerUrl" "" $ta) "https://ds-sso.cursed.solutions/application/o/distant-signal-test/" -}}
{{- fail "api.testAuth.issuerUrl must be exactly https://ds-sso.cursed.solutions/application/o/distant-signal-test/ while api.testAuth.enabled is true." -}}
{{- end -}}
{{- if or (not (dig "audience" "" $ta)) (not (dig "requiredGroup" "" $ta)) -}}
{{- fail "api.testAuth.audience and api.testAuth.requiredGroup must not be empty while api.testAuth.enabled is true." -}}
{{- end -}}
true
{{- end -}}
{{- end }}

{{- define "distant-signal.apiTokensFullname" -}}
{{- printf "%s-api-tokens" (include "distant-signal.fullname" .) | trunc 63 | trimSuffix "-" }}
{{- end }}

{{- define "distant-signal.apiDelegatedFullname" -}}
{{- printf "%s-api-delegated" (include "distant-signal.fullname" .) | trunc 63 | trimSuffix "-" }}
{{- end }}

{{- define "distant-signal.frontendFullname" -}}
{{- printf "%s-frontend" (include "distant-signal.fullname" .) | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
The frontend's pinned public origin (NEXT_PUBLIC_SITE_URL). frontend.siteUrl
wins when set; otherwise, when the chart itself publishes the frontend via
ingress, the origin is DERIVED from ingress.frontend.host (https when
ingress.tls is set -- the same expression NOTES.txt uses for the UI URL), so
share/invite links are pinned to an operator-configured value rather than
falling back to each request's Host/X-Forwarded-Proto headers. Empty only
when neither is available (e.g. port-forward-only installs), in which case
NOTES.txt prints a warning.
*/}}
{{- define "distant-signal.frontendSiteUrl" -}}
{{- if .Values.frontend.siteUrl -}}
{{- .Values.frontend.siteUrl -}}
{{- else if and .Values.ingress.enabled .Values.ingress.frontend.enabled .Values.ingress.frontend.host -}}
{{- printf "http%s://%s" (ternary "s" "" (not (empty .Values.ingress.tls))) .Values.ingress.frontend.host -}}
{{- end -}}
{{- end }}

{{- define "distant-signal.redisFullname" -}}
{{- printf "%s-redis" (include "distant-signal.fullname" .) | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Redis URL, consumed by both api (publisher) and enricher (consumer). Takes
root.

Mirrors the `postgresql.enabled` / `externalDatabase` contract below: the
bundled Redis is used when `redis.enabled`, an operator-supplied
`redis.externalUrl` otherwise, and disabling the bundled Redis without
supplying one aborts the render rather than silently pointing both
workloads at a Service that was never created. The URL itself never
carries a credential from this chart: with `redis.auth.enabled` the
password travels separately as REDIS_PASSWORD (distant-signal.redisPasswordEnv
below), and the services combine the two (crates/ds-runtime/src/redis_auth.rs).
An operator can still put inline auth in `redis.externalUrl`, accepting
that it is visible in the rendered Deployment.
*/}}
{{- define "distant-signal.redisUrl" -}}
{{- if .Values.redis.enabled -}}
{{- printf "redis://%s:%d" (include "distant-signal.redisFullname" .) (int .Values.redis.service.port) }}
{{- else if .Values.redis.externalUrl -}}
{{- .Values.redis.externalUrl }}
{{- else -}}
{{- fail "redis.enabled is false but no external Redis is configured. Set redis.externalUrl (e.g. redis://redis.example.com:6379), or re-enable the bundled Redis with redis.enabled=true." -}}
{{- end -}}
{{- end }}

{{/*
Redis AUTH (redis.auth, INF-3): the Secret and key holding the password.
The chart-generated password lives in the chart's main Secret under
`redis-password` (secret.yaml); an operator Secret is used as-is. An
external Redis cannot use a chart-generated password (nothing would set it
on the server), so that combination fails the render. Takes root.
*/}}
{{- define "distant-signal.redisAuthSecretName" -}}
{{- if .Values.redis.auth.existingSecret -}}
{{- .Values.redis.auth.existingSecret -}}
{{- else if .Values.redis.enabled -}}
{{- include "distant-signal.secretName" . -}}
{{- else -}}
{{- fail "redis.auth.enabled is true with an external Redis (redis.enabled=false) but redis.auth.existingSecret is empty. A chart-generated password cannot match a server this chart does not run: set redis.auth.existingSecret (and redis.auth.existingSecretKey) to the Secret holding the external Redis's password." -}}
{{- end -}}
{{- end }}

{{- define "distant-signal.redisAuthSecretKey" -}}
{{- if .Values.redis.auth.existingSecret -}}
{{- required "redis.auth.existingSecretKey must not be empty when redis.auth.existingSecret is set" .Values.redis.auth.existingSecretKey -}}
{{- else -}}
redis-password
{{- end -}}
{{- end }}

{{/*
REDIS_PASSWORD env entry for a Redis client container (and the bundled
Redis itself), from the redis.auth Secret. Renders NOTHING unless
redis.auth.enabled, so callers wrap it in no conditional of their own and
the default render is unchanged. Emits a leading newline and indents to 12
(container env list items), so call it as
`{{- include "distant-signal.redisPasswordEnv" . }}` directly after the
REDIS_URL entry. Takes root.
*/}}
{{- define "distant-signal.redisPasswordEnv" -}}
{{- if .Values.redis.auth.enabled }}
            - name: REDIS_PASSWORD
              valueFrom:
                secretKeyRef:
                  name: {{ include "distant-signal.redisAuthSecretName" . }}
                  key: {{ include "distant-signal.redisAuthSecretKey" . }}
{{- end -}}
{{- end }}

{{/*
redis.acl (docs/redis-acl.md; ingest architecture phase 0c). Every helper
takes root unless it says otherwise.

distant-signal.redisAclEnabled: true (non-empty) when the ACL users are on.
Validates the values.
*/}}
{{- define "distant-signal.redisAclEnabled" -}}
{{- $acl := .Values.redis.acl -}}
{{- if $acl.enabled -}}
{{- if not $acl.existingSecret -}}
{{- fail "redis.acl.enabled needs redis.acl.existingSecret: the Secret with one <user>-password key per user in files/redis-users.acl.tpl (docs/redis-acl.md)." -}}
{{- end -}}
{{- if not (has (toString $acl.stage) (list "open" "narrow")) -}}
{{- fail (printf "redis.acl.stage must be open or narrow, not %q." (toString $acl.stage)) -}}
{{- end -}}
{{- if not (has (toString ($acl.reload | default dict).mode) (list "restart" "inPlace")) -}}
{{- fail (printf "redis.acl.reload.mode must be restart or inPlace, not %q." (toString ($acl.reload | default dict).mode)) -}}
{{- end -}}
{{- if and (include "distant-signal.redisAclDefaultUserOn" .) (not .Values.redis.auth.enabled) -}}
{{- fail "redis.acl.enabled with redis.acl.defaultUser on needs redis.auth.enabled: without it `default` stays passwordless with ~* &* +@all, and any pod that reaches Redis bypasses every ACL user (security review M3). Turn redis.auth on first (its password becomes default's), or set redis.acl.defaultUser: \"on-unshared\" (default gets its own password, docs/redis-acl.md step 4)." -}}
{{- end -}}
{{- if not (include "distant-signal.redisAclDefaultUserOn" .) -}}
{{- $root := . -}}
{{- range $client, $on := $acl.clients -}}
{{- if and (not $on) (include "distant-signal.redisAclClientDeployed" (dict "root" $root "client" $client)) -}}
{{- fail (printf "redis.acl.defaultUser %s locks out redis.acl.clients.%s, which still connects as default: move it to its own user first (rollout step 2)." (include "distant-signal.redisAclDefaultUserMode" $root) $client) -}}
{{- end -}}
{{- end -}}
{{- end -}}
true
{{- end -}}
{{- end }}

{{/*
True (non-empty) when the workload behind a redis.acl.clients key renders,
so `defaultUser: "off"` would lock it out unless it has its own user. A
disabled poller (the island-of-Ireland ones by default, D8), a disabled
movement-relay or ingest-writer has no pod to lock out. An unknown key
counts as deployed. Takes (dict "root" $ "client" <redis.acl.clients key>).
*/}}
{{- define "distant-signal.redisAclClientDeployed" -}}
{{- $v := .root.Values -}}
{{- /* Retired clients (no workload connects as them any more): the api
     lost its Redis client in ingest phase 5, step 5.4. */ -}}
{{- if not (has .client (list "api")) -}}
{{- $pollers := dict "pollerIncidents" "incidents" "pollerLdbws" "ldbws" "pollerTfl" "tfl" "pollerTocs" "tocs" "pollerStations" "stations" -}}
{{- $own := dict "pollerIrishRailGtfs" "pollerIrishRailGtfs" "pollerIrishRailLive" "pollerIrishRailLive" "pollerNirStations" "pollerNirStations" "movementRelay" "movementRelay" "darwinRelay" "darwinRelay" "ingestWriter" "ingestWriter" "enricher" "enricher" -}}
{{- /* poller-transit-schedule, one Deployment per enabled network
     (pollerTransitSchedule.networks.<network>.enabled, transit spec §13.1). */ -}}
{{- $transit := dict "pollerTransitMetrolink" "metrolink" "pollerTransitNet" "net" "pollerTransitTfl" "tfl" -}}
{{- if hasKey $transit .client -}}
{{- $networks := ($v.pollerTransitSchedule | default dict).networks | default dict -}}
{{- if (get $networks (get $transit .client) | default dict).enabled }}true{{ end -}}
{{- else if hasKey $pollers .client -}}
{{- if (get $v.pollers (get $pollers .client) | default dict).enabled }}true{{ end -}}
{{- else if hasKey $own .client -}}
{{- if (get $v (get $own .client) | default dict).enabled }}true{{ end -}}
{{- else -}}
true
{{- end -}}
{{- end -}}
{{- end }}

{{/*
True (non-empty) when any pollerTransitSchedule network is enabled (transit
networks spec §13). Takes root.
*/}}
{{- define "distant-signal.transitNetworksOn" -}}
{{- range $_, $n := (.Values.pollerTransitSchedule | default dict).networks | default dict -}}
{{- if $n.enabled }}true{{ end -}}
{{- end -}}
{{- end }}

{{/*
redis.acl.defaultUser as one of "on", "off" or "on-unshared". Accepts YAML
booleans for on/off.
*/}}
{{- define "distant-signal.redisAclDefaultUserMode" -}}
{{- $v := .Values.redis.acl.defaultUser -}}
{{- if kindIs "bool" $v -}}
{{- ternary "on" "off" $v -}}
{{- else if has (toString $v) (list "on" "off" "on-unshared") -}}
{{- toString $v -}}
{{- else -}}
{{- fail (printf "redis.acl.defaultUser must be \"on\", \"off\" or \"on-unshared\", not %q." (toString $v)) -}}
{{- end -}}
{{- end }}

{{/*
True (non-empty) when the `default` user stays on with the shared
redis.auth password, so a client may still connect as it (`"on"`).
`"on-unshared"` is not this: `default` is on, but with its own password
that no client is given (docs/redis-acl.md step 4).
*/}}
{{- define "distant-signal.redisAclDefaultUserOn" -}}
{{- if eq (include "distant-signal.redisAclDefaultUserMode" .) "on" }}true{{ end -}}
{{- end }}

{{/*
True (non-empty) for `defaultUser: "on-unshared"`: `default` is on with
`~* &* +@all` and the `default-password` key of redis.acl.existingSecret,
which no client gets. Redis replays the AOF's MULTI/EXEC blocks as
`default`, and refuses them while it is off (docs/redis-acl.md, "Why
on-unshared").
*/}}
{{- define "distant-signal.redisAclDefaultUserUnshared" -}}
{{- if eq (include "distant-signal.redisAclDefaultUserMode" .) "on-unshared" }}true{{ end -}}
{{- end }}

{{/*
The ACL users from files/redis-users.acl.tpl, one "<user> <kind> <rules>"
per line (comments and blank lines dropped). An `optional` user is listed
only while its client, redis.acl.clients.<user in camelCase>, is on
(distant-signal.redisAclOptionalClient), so it needs no Secret key and
restarts nothing until then.
*/}}
{{- define "distant-signal.redisAclUserLines" -}}
{{- $root := . -}}
{{- range $line := .Files.Get "files/redis-users.acl.tpl" | splitList "\n" }}
{{- $line = trim $line }}
{{- if and $line (not (hasPrefix "#" $line)) }}
{{- $parts := regexSplit "\\s+" $line 3 }}
{{- if or (lt (len $parts) 2) (ne (index $parts 1) "optional") (get $root.Values.redis.acl.clients (include "distant-signal.redisAclOptionalClient" (index $parts 0))) }}
{{ $line }}
{{- end }}
{{- end }}
{{- end }}
{{- end }}

{{/*
The redis.acl.clients key of an `optional` ACL user: its name in
camelCase (poller-transit-metrolink -> pollerTransitMetrolink). Takes the
user name.
*/}}
{{- define "distant-signal.redisAclOptionalClient" -}}
{{- $words := splitList "-" . -}}
{{- $out := first $words -}}
{{- range $word := rest $words -}}
{{- $out = printf "%s%s" $out (title $word) -}}
{{- end -}}
{{- $out -}}
{{- end }}

{{/*
The env var an ACL user's password is passed in. Takes the user name.
*/}}
{{- define "distant-signal.redisAclPasswordVar" -}}
{{- printf "REDIS_ACL_PASSWORD_%s" (. | upper | replace "-" "_") -}}
{{- end }}

{{/*
users.acl with ${REDIS_ACL_PASSWORD_*} placeholders, for the stage and
default user in values. The Redis initContainer fills in the passwords.
*/}}
{{- define "distant-signal.redisAclFile" -}}
{{- $root := . -}}
{{- $stage := toString .Values.redis.acl.stage -}}
{{- if or (include "distant-signal.redisAclDefaultUserOn" .) (include "distant-signal.redisAclDefaultUserUnshared" .) -}}
{{- /* Never nopass: distant-signal.redisAclEnabled refuses default on
     without redis.auth (security review M3), and on-unshared always has
     its own default-password. */}}
user default reset on >${REDIS_ACL_PASSWORD_DEFAULT} ~* &* +@all
{{- else }}
user default reset off
{{- end }}
{{- range $line := include "distant-signal.redisAclUserLines" . | trim | splitList "\n" }}
{{- $parts := regexSplit "\\s+" $line 3 }}
{{- $user := index $parts 0 }}
{{- $kind := index $parts 1 }}
{{- $rules := "" }}
{{- if eq (len $parts) 3 }}
{{- $rules = index $parts 2 }}
{{- end }}
{{- $var := include "distant-signal.redisAclPasswordVar" $user }}
{{- $rights := $rules }}
{{- if or (eq $kind "admin") (and (eq $kind "client") (eq $stage "open")) }}
{{- $rights = "~* &* +@all" }}
{{- else if not (has $kind (list "client" "final" "optional")) }}
{{- fail (printf "files/redis-users.acl.tpl: user %s has unknown kind %q" $user $kind) }}
{{- end }}
user {{ $user }} reset on >${{ printf "{%s}" $var }} >${{ printf "{%s_PREVIOUS}" $var }} {{ $rights }}
{{- end }}
{{- end }}

{{/*
True (non-empty) with the ACL users on and `redis.acl.reload.mode:
inPlace`: the Redis pod reads the passwords from Secret volumes instead of
env, and its redis-acl-reload sidecar `ACL LOAD`s a changed users file, so
no ACL change restarts Redis (docs/redis-acl.md, "Reloading the users in
place").
*/}}
{{- define "distant-signal.redisAclInPlace" -}}
{{- if and (include "distant-signal.redisAclEnabled" .) (eq (toString .Values.redis.acl.reload.mode) "inPlace") -}}
{{- if lt (int .Values.redis.acl.reload.intervalSeconds) 1 -}}
{{- fail (printf "redis.acl.reload.intervalSeconds must be a whole number of seconds, at least 1, not %v." .Values.redis.acl.reload.intervalSeconds) -}}
{{- end -}}
true
{{- end -}}
{{- end }}

{{/*
redis.acl.reload.mode inPlace: the password map of
files/redis-acl-reload.sh, one "<placeholder variable> <file>" per line:
every ${REDIS_ACL_PASSWORD_*} of distant-signal.redisAclFile and the file
in the Redis pod's Secret volumes that holds it. A missing file is an empty
password (dropped for a *_PREVIOUS, an error otherwise).
*/}}
{{- define "distant-signal.redisAclPasswordFiles" -}}
{{- if include "distant-signal.redisAclDefaultUserUnshared" . }}
REDIS_ACL_PASSWORD_DEFAULT /etc/redis-acl-secret/default-password
{{- else if include "distant-signal.redisAclDefaultUserOn" . }}
REDIS_ACL_PASSWORD_DEFAULT /etc/redis-auth/password
{{- end }}
{{- range $line := include "distant-signal.redisAclUserLines" . | trim | splitList "\n" }}
{{- $user := index (regexSplit "\\s+" $line 2) 0 }}
{{- $var := include "distant-signal.redisAclPasswordVar" $user }}
{{ $var }} /etc/redis-acl-secret/{{ $user }}-password
{{ $var }}_PREVIOUS /etc/redis-acl-secret/{{ $user }}-password-previous
{{- end }}
{{- end }}

{{/*
redis.acl.reload.mode inPlace: the volume mounts of the Redis pod's
redis-acl initContainer and redis-acl-reload sidecar. Takes root.
*/}}
{{- define "distant-signal.redisAclReloadMounts" -}}
- name: acl-template
  mountPath: /etc/redis-acl-template
  readOnly: true
- name: acl
  mountPath: /etc/redis-acl
- name: acl-secret
  mountPath: /etc/redis-acl-secret
  readOnly: true
{{- if include "distant-signal.redisAclDefaultUserOn" . }}
- name: acl-auth
  mountPath: /etc/redis-auth
  readOnly: true
{{- end }}
{{- end }}

{{/*
REDIS_USERNAME and REDIS_PASSWORD for a Redis client. Takes (dict "root" $
"client" <redis.acl.clients key> "user" <ACL user>). With
redis.acl.clients.<client> on, the client's own user and password (from
redis.acl.existingSecret); otherwise exactly distant-signal.redisPasswordEnv
(nothing unless redis.auth.enabled). Same leading newline and indent.
*/}}
{{- define "distant-signal.redisClientAuthEnv" -}}
{{- $root := .root -}}
{{- if get $root.Values.redis.acl.clients .client -}}
{{- if not (include "distant-signal.redisAclEnabled" $root) -}}
{{- fail (printf "redis.acl.clients.%s needs redis.acl.enabled (rollout step 1 first)." .client) -}}
{{- end }}
            - name: REDIS_USERNAME
              value: {{ .user | quote }}
            - name: REDIS_PASSWORD
              valueFrom:
                secretKeyRef:
                  name: {{ $root.Values.redis.acl.existingSecret }}
                  key: {{ printf "%s-password" .user }}
{{- else -}}
{{- include "distant-signal.redisPasswordEnv" $root -}}
{{- end -}}
{{- end }}

{{/*
Security review H3 (2026-10-08): an ingest stream producer or the
ingest-writer must reach Redis as its own, narrow ACL user. As `default`
(`~* &* +@all`), or as a `client` user in stage `open` (the same rights),
it could XADD any schema to any stream, or trim and delete them. Renders
nothing; fails unless redis.acl.enabled, redis.acl.stage: narrow and
redis.acl.clients.<client>. Takes (dict "root" $ "client" <redis.acl.clients
key> "what" <the values that need it, for the message>).
*/}}
{{- define "distant-signal.requireOwnRedisUser" -}}
{{- $acl := .root.Values.redis.acl -}}
{{- if not (and (include "distant-signal.redisAclEnabled" .root) (eq (toString $acl.stage) "narrow") (get $acl.clients .client)) -}}
{{- fail (printf "%s needs its own Redis ACL user: redis.acl.enabled, redis.acl.stage: narrow and redis.acl.clients.%s (security review H3: as the `default` user, or a client user in stage open, it could write any ingest stream). See docs/redis-acl.md for the rollout steps." .what .client) -}}
{{- end -}}
{{- end }}

{{/*
Security review H2 (2026-10-08): a component with a narrow Postgres role
(files/db-grants.yaml) connects as that role or not at all, never as a
shared role (the app role was dropped in release E) or the superuser.
Renders nothing; fails unless postgresql.roles.enabled and
postgresql.roles.perService.enabled are on (the roles' own setup Job
requirement is checked by distant-signal.perServiceEnabled). Reads values
only, so the sink helpers that perServiceConnects itself calls can use it.
Takes (dict "root" $ "service" <perService key> "what" <the values that
need it, for the message>).
*/}}
{{- define "distant-signal.requireNarrowRole" -}}
{{- if not (and .root.Values.postgresql.roles.enabled .root.Values.postgresql.roles.perService.enabled) -}}
{{- fail (printf "%s needs postgresql.roles.enabled, postgresql.roles.setupJob.enabled and postgresql.roles.perService.enabled: every component connects as its own Postgres role, never as a shared role or the superuser (security review H2; the shared app role was dropped in release E)." .what) -}}
{{- end -}}
{{- end }}

{{/*
The components that have a narrow Postgres role and connect only as it
(distant-signal.requireNarrowRole): their perService keys, space-separated.
The writer is not here only because distant-signal.perServiceConnects
handles it with them (it is also always on); it has no sink helper that
needs the check.
*/}}
{{- define "distant-signal.narrowOnlyServices" -}}
stations incidents schedule_ingest schedule_reference trust_backlog trust_consumer full_coverage_ro ldbws_ro
{{- end }}

{{/*
In-cluster base URL of the api Service. Consumed by the frontend
(API_BASE_URL) and by the helm test pod. Takes root.
*/}}
{{- define "distant-signal.apiBaseUrl" -}}
{{- printf "http://%s:%d" (include "distant-signal.apiFullname" .) (int .Values.api.service.port) }}
{{- end }}

{{/*
Pod-level security context. Call as:
  {{- include "distant-signal.podSecurityContext" (dict "override" .Values.api.podSecurityContext) | nindent 8 }}
The chart-wide defaults below are merged with the workload's own
`podSecurityContext` value, which wins on conflict. Postgres deliberately
does NOT use this helper -- it must pin uid/gid 999, see
postgres-statefulset.yaml.
*/}}
{{- define "distant-signal.podSecurityContext" -}}
{{- $defaults := dict "runAsNonRoot" true "seccompProfile" (dict "type" "RuntimeDefault") -}}
{{- toYaml (mergeOverwrite $defaults (default (dict) .override | deepCopy)) }}
{{- end }}

{{/*
Container-level security context. Call as:
  {{- include "distant-signal.containerSecurityContext" (dict "readOnlyRootFilesystem" true) | nindent 12 }}
The frontend passes false: `next start` writes its incremental cache under
.next/cache.
*/}}
{{- define "distant-signal.containerSecurityContext" -}}
allowPrivilegeEscalation: false
readOnlyRootFilesystem: {{ .readOnlyRootFilesystem }}
capabilities:
  drop:
    - ALL
{{- end }}

{{/*
Name of the Secret this chart renders. Takes root.
*/}}
{{- define "distant-signal.secretName" -}}
{{- include "distant-signal.fullname" . }}
{{- end }}

{{/*
Resolved Secret name/key for the postgres password. Takes root.
Used by postgres-statefulset.yaml (POSTGRES_PASSWORD) AND by
api-deployment.yaml / aggregator-deployment.yaml (PGPASSWORD). Because both
sides call these, an `existingSecret` override can never desynchronise them.
*/}}
{{- define "distant-signal.postgresSecretName" -}}
{{- default (include "distant-signal.secretName" .) .Values.postgresql.auth.existingSecret }}
{{- end }}

{{- define "distant-signal.postgresSecretPasswordKey" -}}
{{- if .Values.postgresql.auth.existingSecret }}
{{- .Values.postgresql.auth.existingSecretPasswordKey }}
{{- else }}
{{- print "postgres-password" }}
{{- end }}
{{- end }}

{{/*
The WEBHOOK_SECRET_KEYS env entry (DS-415): the key ring that encrypts and
decrypts webhook destinations' stored secrets, from an operator-provisioned
Secret (never generated by this chart: a random key here would be lost with
the release and every stored secret with it). Renders nothing unless
`existingSecret` is set; the api and the notifier then log an error and keep
webhooks off. Takes the component's `webhooks.secretKeys` dict, as
`(dict "cfg" .Values.api.webhooks.secretKeys)`; the output is a list item
at the indent of the caller's other env entries.
*/}}
{{- define "distant-signal.webhookSecretKeysEnv" -}}
{{- with .cfg }}
{{- if .existingSecret }}
- name: WEBHOOK_SECRET_KEYS
  valueFrom:
    secretKeyRef:
      name: {{ .existingSecret | quote }}
      key: {{ .existingSecretKey | default "webhook-secret-keys" | quote }}
{{- end }}
{{- end }}
{{- end }}

{{/*
Resolved Secret name/key for the VAPID public/private keypair. Takes root.
Used by notifier-deployment.yaml (both keys) and api-deployment.yaml (the
public key only -- api serves it via /public/notifications/vapid-public-key
but never signs a push itself, so it never needs the private key). Same
existingSecret/name/key shape as the trust-consumer/poller-oauth pairs
below, except -- like sso-client-secret and kafka-sasl-* -- never
auto-generated: a random VAPID keypair would not be a genuine matched EC
keypair (see secret.yaml's own comment).
*/}}
{{- define "distant-signal.vapidPublicKeySecretName" -}}
{{- default (include "distant-signal.secretName" .) .Values.notifier.vapid.existingSecret }}
{{- end }}

{{- define "distant-signal.vapidPublicKeySecretKey" -}}
{{- if .Values.notifier.vapid.existingSecret }}
{{- .Values.notifier.vapid.existingSecretPublicKeyKey }}
{{- else }}
{{- print "vapid-public-key" }}
{{- end }}
{{- end }}

{{- define "distant-signal.vapidPrivateKeySecretName" -}}
{{- default (include "distant-signal.secretName" .) .Values.notifier.vapid.existingSecret }}
{{- end }}

{{- define "distant-signal.vapidPrivateKeySecretKey" -}}
{{- if .Values.notifier.vapid.existingSecret }}
{{- .Values.notifier.vapid.existingSecretPrivateKeyKey }}
{{- else }}
{{- print "vapid-private-key" }}
{{- end }}
{{- end }}

{{/*
Resolved Secret name/key for the OIDC client secret. Takes root.
Used by api-deployment.yaml (SSO_CLIENT_SECRET) and, for the name, by
secret.yaml's decision on whether to render the key at all. Same
existingSecret/name/key shape as the poller-oauth pair below, except this
one is never auto-generated -- a random OAuth2 client secret would simply
be rejected by the issuer, so it is closer to the rdm-*-api-key /
llm-api-key / internal-oauth-* entries in that respect.
*/}}
{{- define "distant-signal.ssoClientSecretName" -}}
{{- default (include "distant-signal.secretName" .) .Values.api.sso.existingSecret }}
{{- end }}

{{- define "distant-signal.ssoClientSecretKey" -}}
{{- if .Values.api.sso.existingSecret }}
{{- .Values.api.sso.existingSecretClientSecretKey }}
{{- else }}
{{- print "sso-client-secret" }}
{{- end }}
{{- end }}

{{/*
Resolved Secret name/key for one poller's RDM API key. Call as:
  {{ include "distant-signal.pollerSecretName" (dict "root" $ "poller" $p) }}
  {{ include "distant-signal.pollerSecretKey" (dict "root" $ "name" $name "poller" $p) }}
*/}}
{{- define "distant-signal.pollerSecretName" -}}
{{- default (include "distant-signal.secretName" .root) .poller.existingSecret }}
{{- end }}

{{- define "distant-signal.pollerSecretKey" -}}
{{- if .poller.existingSecret }}
{{- .poller.existingSecretApiKeyKey }}
{{- else }}
{{- printf "rdm-%s-api-key" .name }}
{{- end }}
{{- end }}

{{/*
movement-relay's effective Kafka connection settings. Each
movementRelay.kafka.* field falls back to the matching trustConsumer.kafka.*
field when left empty, so an install configures its one RDM Train Movements
connection once (in either place) and movement-relay, which is on by
default, picks it up. RDM issues one consumer group per account, and
movement-relay is its only member: since Deploy C (PL-15a) no consumer
reads Kafka directly. trustConsumer.kafka.* is kept as the place this
connection is configured, so existing installs keep working unchanged.
*/}}
{{- define "distant-signal.movementRelayKafkaBrokers" -}}
{{- .Values.movementRelay.kafka.brokers | default .Values.trustConsumer.kafka.brokers }}
{{- end }}

{{- define "distant-signal.movementRelayKafkaTopic" -}}
{{- .Values.movementRelay.kafka.topic | default .Values.trustConsumer.kafka.topic }}
{{- end }}

{{- define "distant-signal.movementRelayKafkaConsumerGroup" -}}
{{- .Values.movementRelay.kafka.consumerGroup | default .Values.trustConsumer.kafka.consumerGroup }}
{{- end }}

{{- define "distant-signal.movementRelayKafkaSaslMechanism" -}}
{{- .Values.movementRelay.kafka.saslMechanism | default .Values.trustConsumer.kafka.saslMechanism }}
{{- end }}

{{/*
Non-empty when movement-relay has its OWN SASL credential configured:
movementRelay.kafka.existingSecret, or an inline saslUsername/saslPassword
(rendered into the chart Secret as movement-relay-kafka-sasl-*). Otherwise
movement-relay reads trust-consumer's credential exactly as trust-consumer
itself would (trustConsumer.kafka.existingSecret or the chart Secret, with
trustConsumer.kafka.existingSecret*Key).
*/}}
{{- define "distant-signal.movementRelayOwnKafkaCredential" -}}
{{- if or .Values.movementRelay.kafka.existingSecret .Values.movementRelay.kafka.saslUsername .Values.movementRelay.kafka.saslPassword }}true{{ end }}
{{- end }}

{{- define "distant-signal.movementRelaySecretName" -}}
{{- if include "distant-signal.movementRelayOwnKafkaCredential" . }}
{{- default (include "distant-signal.secretName" .) .Values.movementRelay.kafka.existingSecret }}
{{- else }}
{{- default (include "distant-signal.secretName" .) .Values.trustConsumer.kafka.existingSecret }}
{{- end }}
{{- end }}

{{- define "distant-signal.movementRelaySaslUsernameKey" -}}
{{- if include "distant-signal.movementRelayOwnKafkaCredential" . }}
{{- .Values.movementRelay.kafka.existingSecretUsernameKey }}
{{- else }}
{{- .Values.trustConsumer.kafka.existingSecretUsernameKey }}
{{- end }}
{{- end }}

{{- define "distant-signal.movementRelaySaslPasswordKey" -}}
{{- if include "distant-signal.movementRelayOwnKafkaCredential" . }}
{{- .Values.movementRelay.kafka.existingSecretPasswordKey }}
{{- else }}
{{- .Values.trustConsumer.kafka.existingSecretPasswordKey }}
{{- end }}
{{- end }}

{{/*
Environment entries giving a workload a working DATABASE_URL, plus the pool
session settings from `databasePool` (DATABASE_*_SECS). Takes root. Used
identically by the api, aggregator, notifier and enricher Deployments.

WHY THE $(PGPASSWORD) INDIRECTION: crates/api/src/data/config.rs and
crates/aggregator/src/config.rs both want ONE `DATABASE_URL` string that
contains the password -- there is no host/user/password-parts form. Writing
that string into env[].value would expose the password to anyone with
`get deployments`, a strictly wider audience than `get secrets`. Instead the
password is injected as its own secretKeyRef entry and referenced with
Kubernetes' `$(VAR)` syntax, which the kubelet expands at container start
from EARLIER entries in the SAME container's env list. Order therefore
matters: PGPASSWORD must come before DATABASE_URL. The password never
appears in the rendered Deployment.

CAVEAT (also in values.yaml and README.md): the chart cannot percent-encode
a password it never sees, so a password containing @ : / ? # [ ] % must be
percent-encoded by the operator. Generated passwords use randAlphaNum, so
the default path is never affected.
*/}}
{{/*
The DATABASE_URL (and its PGPASSWORD) of one service: takes (dict "root" $
"service" <perService key>). With the bundled Postgres and
postgresql.roles.enabled the service connects as its own role from
files/db-grants.yaml; there is no shared role to fall back to (the app
role was dropped in release E), so a missing perService.enabled fails the
render. Without roles (a quick-start install) it connects as the bootstrap
superuser, as it always did; an external database takes its own URL.
*/}}
{{- define "distant-signal.databaseEnvFor" -}}
{{- $service := .service -}}
{{- if has $service (include "distant-signal.narrowOnlyServices" .root | splitList " ") -}}
{{- include "distant-signal.requireNarrowRole" (dict "root" .root "service" $service "what" (printf "the %s role's component" $service)) -}}
{{- end -}}
{{- with .root -}}
{{- if .Values.postgresql.enabled -}}
{{- /* Without postgresql.roles.enabled, the bootstrap superuser. */}}
{{- $user := .Values.postgresql.auth.username -}}
{{- $secretName := include "distant-signal.postgresSecretName" . -}}
{{- $secretKey := include "distant-signal.postgresSecretPasswordKey" . -}}
{{- if include "distant-signal.postgresRolesEnabled" . -}}
{{- if not (and $service (include "distant-signal.perServiceConnects" (dict "root" . "service" $service))) -}}
{{- fail (printf "the %q service has no Postgres role to connect as: postgresql.roles.enabled needs postgresql.roles.perService.enabled and a perService role for each service that connects (the shared app role was dropped in release E)." $service) -}}
{{- end -}}
{{- /* The service's own role (files/db-grants.yaml). */}}
{{- $user = include "distant-signal.perServiceRoleName" (dict "root" . "service" $service) -}}
{{- $secretName = include "distant-signal.perServiceSecretName" (dict "root" . "service" $service) -}}
{{- $secretKey = include "distant-signal.perServiceSecretKey" (dict "root" . "service" $service) -}}
{{- end -}}
- name: PGPASSWORD
  valueFrom:
    secretKeyRef:
      name: {{ $secretName }}
      key: {{ $secretKey }}
- name: DATABASE_URL
  value: {{ printf "postgres://%s:$(PGPASSWORD)@%s:%d/%s" $user (include "distant-signal.postgresFullname" .) (int .Values.postgresql.service.port) .Values.postgresql.auth.database | quote }}
{{- else if .Values.externalDatabase.existingSecret -}}
- name: DATABASE_URL
  valueFrom:
    secretKeyRef:
      name: {{ .Values.externalDatabase.existingSecret }}
      key: {{ .Values.externalDatabase.existingSecretUrlKey }}
{{- else if .Values.externalDatabase.url -}}
- name: DATABASE_URL
  value: {{ .Values.externalDatabase.url | quote }}
{{- else -}}
{{- fail "postgresql.enabled is false but no external database is configured. Set externalDatabase.existingSecret (preferred) together with externalDatabase.existingSecretUrlKey, or set externalDatabase.url, or re-enable the bundled database with postgresql.enabled=true." -}}
{{- end }}
{{- /* Pool session settings, read by crates/ds-runtime/src/pg.rs. */}}
- name: DATABASE_STATEMENT_TIMEOUT_SECS
  value: {{ .Values.databasePool.statementTimeoutSecs | int | quote }}
- name: DATABASE_IDLE_IN_TRANSACTION_TIMEOUT_SECS
  value: {{ .Values.databasePool.idleInTransactionTimeoutSecs | int | quote }}
- name: DATABASE_ACQUIRE_TIMEOUT_SECS
  value: {{ .Values.databasePool.acquireTimeoutSecs | int | quote }}
- name: DATABASE_STARTUP_CONNECT_TIMEOUT_SECS
  value: {{ .Values.databasePool.startupConnectTimeoutSecs | int | quote }}
{{- end -}}
{{- end }}

{{/*
postgresql.roles (docs/postgres-app-role.md). Every helper takes root
unless it says otherwise.

distant-signal.postgresRolesEnabled: true (non-empty) when the services
connect as the separate roles. Needs the bundled Postgres.
*/}}
{{- define "distant-signal.postgresRolesEnabled" -}}
{{- if .Values.postgresql.roles.enabled -}}
{{- if not .Values.postgresql.enabled -}}
{{- fail "postgresql.roles.enabled needs the bundled Postgres (postgresql.enabled: true). For an external database, give externalDatabase a non-superuser URL instead." -}}
{{- end -}}
true
{{- end -}}
{{- end }}

{{/*
True (non-empty) when anything needs the role passwords: the services
(roles.enabled) or the setup Job (roles.setupJob.enabled).
*/}}
{{- define "distant-signal.postgresRolesOn" -}}
{{- if or (include "distant-signal.postgresRolesEnabled" .) (include "distant-signal.postgresRolesSetupJob" .) -}}
true
{{- end -}}
{{- end }}

{{- define "distant-signal.postgresRolesSetupJob" -}}
{{- if .Values.postgresql.roles.setupJob.enabled -}}
{{- if not .Values.postgresql.enabled -}}
{{- fail "postgresql.roles.setupJob.enabled needs the bundled Postgres (postgresql.enabled: true)." -}}
{{- end -}}
true
{{- end -}}
{{- end }}

{{/*
The role setup Job's helm.sh/hook (templates/postgres-roles.yaml). Takes
root.

On an upgrade it runs pre-upgrade, after the migrate hook Job (weight -5
< 0) and before any Deployment rolls: a migration's new tables get their
per-service grants before the pods that need them start. As a post-upgrade
hook it ran only after the upgrade's wait, which waited on those pods
(the 2026-10-14 ingest-writer deadlock, docs/postgres-app-role.md "Hook
order"). On an install it stays post-install: Postgres does not exist
before.

It falls back to post-upgrade (the old order) when pre-upgrade cannot work:
  - migrate.job off: the api runs the migrations at startup, so new tables
    exist only once the release's pods run;
  - the chart's Secret exists (an upgrade, seen through `lookup`; empty
    under `helm template`) but lacks a password key the Job reads: this
    release adds it (secret.yaml), and the release's resources, the Secret
    included, are applied only after the pre-upgrade hooks. A pre-upgrade
    Job could not start, and its failure would stop the Secret from ever
    gaining the key.
*/}}
{{- define "distant-signal.postgresRolesSetupJobHook" -}}
{{- $late := not .Values.migrate.job.enabled -}}
{{- $chartSecret := include "distant-signal.secretName" . -}}
{{- $live := lookup "v1" "Secret" .Release.Namespace $chartSecret -}}
{{- if and (not $late) $live -}}
{{- $data := default (dict) (get $live "data") -}}
{{- $refs := list (list (include "distant-signal.postgresSecretName" .) (include "distant-signal.postgresSecretPasswordKey" .)) -}}
{{- range $role := list "owner" "exporter" "dump" "backup" -}}
{{- $refs = append $refs (list (include "distant-signal.postgresRoleSecretName" (dict "root" $ "role" $role)) (include "distant-signal.postgresRoleSecretKey" (dict "root" $ "role" $role))) -}}
{{- end -}}
{{- if include "distant-signal.perServiceEnabled" . -}}
{{- range $service := include "distant-signal.perServiceKeys" . | splitList " " -}}
{{- $refs = append $refs (list (include "distant-signal.perServiceSecretName" (dict "root" $ "service" $service)) (include "distant-signal.perServiceSecretKey" (dict "root" $ "service" $service))) -}}
{{- end -}}
{{- end -}}
{{- range $ref := $refs -}}
{{- if and (eq (index $ref 0) $chartSecret) (not (hasKey $data (index $ref 1))) -}}
{{- $late = true -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- if $late -}}
post-install,post-upgrade
{{- else -}}
pre-upgrade,post-install
{{- end -}}
{{- end }}

{{/*
True (non-empty) when the Postgres pod carries the initdb script.
*/}}
{{- define "distant-signal.postgresRolesInitScript" -}}
{{- if and (include "distant-signal.postgresRolesEnabled" .) .Values.postgresql.roles.initScript -}}
true
{{- end -}}
{{- end }}

{{/*
Secret name / key of one role's password. Takes (dict "root" $ "role"
"owner"|"exporter"|"dump"|"backup"). Same three-way shape as auth.password:
the role's existingSecret, else the chart's Secret.
*/}}
{{- define "distant-signal.postgresRoleSecretName" -}}
{{- $role := get .root.Values.postgresql.roles .role -}}
{{- default (include "distant-signal.secretName" .root) $role.existingSecret -}}
{{- end }}

{{- define "distant-signal.postgresRoleSecretKey" -}}
{{- $role := get .root.Values.postgresql.roles .role -}}
{{- required (printf "postgresql.roles.%s.existingSecretPasswordKey must not be empty" .role) $role.existingSecretPasswordKey -}}
{{- end }}

{{/*
A role's CONNECTION LIMIT. Takes (dict "root" $ "role" ...). An empty
owner value is computed: api.replicaCount + 2.
*/}}
{{- define "distant-signal.postgresRoleConnectionLimit" -}}
{{- $root := .root -}}
{{- $role := get $root.Values.postgresql.roles .role -}}
{{- $limit := toString (default "" $role.connectionLimit) -}}
{{- if ne $limit "" -}}
{{- if not (regexMatch "^[0-9]+$" $limit) -}}
{{- fail (printf "postgresql.roles.%s.connectionLimit must be a whole number, or empty to compute it." .role) -}}
{{- end -}}
{{- $limit -}}
{{- else if eq .role "owner" -}}
{{- add (int $root.Values.api.replicaCount) 2 -}}
{{- else -}}
{{- fail (printf "postgresql.roles.%s.connectionLimit must be set." .role) -}}
{{- end -}}
{{- end }}

{{/*
The DS_PG_<ROLE>_PASSWORD env entries files/postgres-roles.sql reads with
psql's \getenv.
*/}}
{{- define "distant-signal.postgresRolesPasswordEnv" -}}
{{- $root := . -}}
{{- range $role := list "owner" "exporter" "dump" "backup" }}
- name: {{ printf "DS_PG_%s_PASSWORD" (upper $role) }}
  valueFrom:
    secretKeyRef:
      name: {{ include "distant-signal.postgresRoleSecretName" (dict "root" $root "role" $role) }}
      key: {{ include "distant-signal.postgresRoleSecretKey" (dict "root" $root "role" $role) }}
{{- end }}
{{- if include "distant-signal.perServiceEnabled" $root }}
{{- range $service := include "distant-signal.perServiceKeys" $root | splitList " " }}
- name: {{ printf "DS_PG_%s_PASSWORD" (upper $service) }}
  valueFrom:
    secretKeyRef:
      name: {{ include "distant-signal.perServiceSecretName" (dict "root" $root "service" $service) }}
      key: {{ include "distant-signal.perServiceSecretKey" (dict "root" $root "service" $service) }}
{{- end }}
{{- end }}
{{- end }}

{{/*
psql --variable arguments for files/postgres-roles.sql, one per line.
`old_owner` is auth.username: the image's bootstrap superuser, whose
objects move to the owner role.
*/}}
{{- define "distant-signal.postgresRolesPsqlVariables" -}}
{{- $roles := .Values.postgresql.roles -}}
--variable=old_owner={{ .Values.postgresql.auth.username }}
{{- range $role := list "owner" "exporter" "dump" "backup" }}
--variable={{ $role }}={{ (get $roles $role).username }}
--variable={{ $role }}_connection_limit={{ include "distant-signal.postgresRoleConnectionLimit" (dict "root" $ "role" $role) }}
{{- end }}
--variable=backup_database={{ $roles.backup.database }}
{{- end }}

{{/*
Stage 0b, postgresql.roles.perService (docs/postgres-app-role.md). The
roles themselves are defined in files/db-grants.yaml (names, groups);
files/postgres-grants.sql is generated from it by scripts/gen-db-grants.py.
Every helper takes root unless it says otherwise.

distant-signal.perServiceKeys: the services this chart can move to their
own role, space-separated. Each must be a created (not `planned`) role in
db-grants.yaml. `writer` is the ingest-writer's (ingestWriter, plan 1B.9);
`schedule_ingest` is schedule-ingest's (plan 2d.2); `schedule_reference`
is schedule-reference's (plan 2a); `stations` and `incidents` are
poller-stations' and poller-incidents' (plans 2b.3 and 2c.3). All four are
narrow roles.
`trust_backlog` and `trust_consumer` are trust-backlog-consumer's and
trust-consumer's (plan 3b; trust_consumer also for its reads, plan 4.4),
narrow. `full_coverage_ro` and `ldbws_ro` are the phase 4 readers' (plan
4.7), narrow and read-only. Each of these producers and readers connects
only as its role (distant-signal.requireNarrowRole).
*/}}
{{- define "distant-signal.perServiceKeys" -}}
api aggregator enricher notifier writer schedule_ingest schedule_reference stations incidents trust_backlog trust_consumer full_coverage_ro ldbws_ro
{{- end }}

{{- define "distant-signal.perServiceEnabled" -}}
{{- if .Values.postgresql.roles.perService.enabled -}}
{{- if not (include "distant-signal.postgresRolesSetupJob" .) -}}
{{- fail "postgresql.roles.perService.enabled needs postgresql.roles.setupJob.enabled: the setup Job creates the per-service roles (files/postgres-grants.sql)." -}}
{{- end -}}
true
{{- end -}}
{{- end }}

{{/*
The producer roles' `connect` defaults to true (since release A,
2026-10-09), and for them `connect` without a component that uses the role
is a no-op (not connected, nothing fails): a deployer with that producer
disabled needs no `connect: false` as well. True (non-empty) when a
`connect` that is on should take effect: always for the services not listed
here; for writer, schedule_ingest, schedule_reference, stations, incidents,
trust_backlog, trust_consumer, full_coverage_ro and ldbws_ro only while
their component is deployed. Takes (dict "root" $ "service"
...).
*/}}
{{- define "distant-signal.perServiceRoleUsed" -}}
{{- $root := .root -}}
{{- if eq .service "writer" -}}
{{- if $root.Values.ingestWriter.enabled }}true{{ end -}}
{{- else if eq .service "schedule_ingest" -}}
{{- if include "distant-signal.scheduleIngestSinkDb" $root }}true{{ end -}}
{{- else if eq .service "schedule_reference" -}}
{{- if include "distant-signal.scheduleReferenceDbSink" $root }}true{{ end -}}
{{- else if has .service (list "stations" "incidents") -}}
{{- if include "distant-signal.pollerSinkDb" (dict "root" $root "name" .service "poller" (get $root.Values.pollers .service | default dict)) }}true{{ end -}}
{{- else if eq .service "trust_backlog" -}}
{{- if include "distant-signal.trustSinkDb" (dict "root" $root "service" .service) }}true{{ end -}}
{{- else if eq .service "trust_consumer" -}}
{{- if include "distant-signal.trustConsumerPool" $root | int }}true{{ end -}}
{{- else if has .service (list "full_coverage_ro" "ldbws_ro") -}}
{{- if include "distant-signal.internalReadsDb" (dict "root" $root "role" .service) }}true{{ end -}}
{{- else -}}
true
{{- end -}}
{{- end }}

{{/*
True (non-empty) when the service connects as its own role. Takes (dict
"root" $ "service" "api"|...). Always on since release E dropped the shared
app role (there is no `connect` switch): the writer and every component in
distant-signal.narrowOnlyServices need roles.enabled and perService.enabled
whenever the component is deployed (the render fails otherwise, never a
fallback), and api, aggregator, enricher and notifier connect as their own
role whenever roles.enabled is on (without roles, a quick-start install
connects as the bootstrap superuser). A component that is not deployed is
not a connection (distant-signal.perServiceRoleUsed).
*/}}
{{- define "distant-signal.perServiceConnects" -}}
{{- if include "distant-signal.perServiceRoleUsed" . -}}
{{- $must := or (eq .service "writer") (has .service (include "distant-signal.narrowOnlyServices" .root | splitList " ")) -}}
{{- if or $must (include "distant-signal.postgresRolesEnabled" .root) -}}
{{- if not (include "distant-signal.perServiceEnabled" .root) -}}
{{- fail (printf "the %s service needs postgresql.roles.perService.enabled (which creates its role): the shared app role was dropped in release E, so every service connects as its own role." .service) -}}
{{- end -}}
{{- if not (include "distant-signal.postgresRolesEnabled" .root) -}}
{{- fail (printf "the %s service needs postgresql.roles.enabled: every service connects as its own role (the shared app role was dropped in release E)." .service) -}}
{{- end -}}
true
{{- end -}}
{{- end -}}
{{- end }}

{{/*
Release B (ingest phase 5): every producer has exactly one sink, its new
one, and no `/private` path. The helpers below keep their names, but "the
sink is db/stream" now means "the component is enabled"; each still runs
the guards its sink needs.

True (non-empty) when pollers.<name> is enabled and writes Postgres
directly (stations and incidents, plans 2b and 2c). poller-stations also
needs the ingest-writer's loops (plan 2b.2): its CORPUS crosswalk loop is
what gives a new station its fills. Takes (dict "root" $ "name" <pollers
key> "poller" <its values>).
*/}}
{{- define "distant-signal.pollerSinkDb" -}}
{{- if and .poller.enabled (has .name (list "stations" "incidents")) -}}
{{- if and (eq .name "stations") (not (and .root.Values.ingestWriter.enabled .root.Values.ingestWriter.loops.enabled)) -}}
{{- fail "pollers.stations needs ingestWriter.enabled and ingestWriter.loops.enabled: poller-stations writes Postgres directly, and the ingest-writer's CORPUS crosswalk loop rebuilds the crosswalk after a stations refresh (ingest architecture plan 2b.2)." -}}
{{- end -}}
{{- include "distant-signal.requireNarrowRole" (dict "root" .root "service" .name "what" (printf "pollers.%s (a direct writer)" .name)) -}}
true
{{- end -}}
{{- end }}

{{/*
Phase 3b: the values key of a TRUST consumer's per-service role (takes the
role key): trust_backlog -> trustBacklogConsumer, trust_consumer ->
trustConsumer.
*/}}
{{- define "distant-signal.trustSinkValuesKey" -}}
{{- if eq . "trust_backlog" -}}trustBacklogConsumer{{- else if eq . "trust_consumer" -}}trustConsumer{{- else -}}{{- fail (printf "no TRUST consumer for role %q" .) -}}{{- end -}}
{{- end }}

{{/*
The TRUST consumer behind the role writes Postgres directly (trust-backlog-
consumer, plan 3b.1; trust-consumer, plan 3b.3): always true, after the
guards: trust-consumer needs the ingest-writer's loops (its
train_event_outbox loop applies the subscription changes), and each
connects only as its own role. Takes (dict "root" $ "service"
"trust_backlog"|"trust_consumer").
*/}}
{{- define "distant-signal.trustSinkDb" -}}
{{- $key := include "distant-signal.trustSinkValuesKey" .service -}}
{{- if and (eq .service "trust_consumer") (not (and .root.Values.ingestWriter.enabled .root.Values.ingestWriter.loops.enabled)) -}}
{{- fail "trustConsumer needs ingestWriter.enabled and ingestWriter.loops.enabled: trust-consumer writes Postgres directly, and the ingest-writer's train_event_outbox loop applies the events that change a subscription (resolutions, cancellations, reinstatements), which the trust_consumer role may not write (ingest architecture plan 3b.3)." -}}
{{- end -}}
{{- include "distant-signal.requireNarrowRole" (dict "root" .root "service" .service "what" $key) -}}
true
{{- end }}

{{/*
The stream each stream producer XADDs to (plans 3a.7, 3a.8, 3c.2), by its
redis.acl.clients key's component: pollers ldbws, tfl and tocs, and the
full-coverage-consumer.
*/}}
{{- define "distant-signal.producerStream" -}}
{{- get (dict "ldbws" "station-samples" "tfl" "tfl" "tocs" "reference" "fullCoverageConsumer" "full-coverage") . -}}
{{- end }}

{{/*
A stream producer's guards: its own Redis ACL user, and the ingest-writer
applying its stream (with no writer applying it, nothing would reach the
database). Renders nothing. Takes (dict "root" $ "client" <redis.acl.clients
key> "stream" <stream> "what" <values key, for the messages>).
*/}}
{{- define "distant-signal.requireStreamApplied" -}}
{{- include "distant-signal.requireOwnRedisUser" (dict "root" .root "client" .client "what" .what) -}}
{{- if not (and .root.Values.ingestWriter.enabled (eq (toString (get .root.Values.ingestWriter.streams .stream)) "apply")) -}}
{{- fail (printf "%s XADDs to ds:ingest:%s and needs ingestWriter.enabled and ingestWriter.streams.%s: apply: with no writer applying the stream, nothing would reach the database." .what .stream .stream) -}}
{{- end -}}
{{- end }}

{{/*
True (non-empty) when pollers.<name> is enabled and is a stream producer
(ldbws on station-samples, plan 3a.7; tfl on tfl and tocs on reference,
plan 3c.2): it XADDs its snapshots to its ds:ingest:* stream, so it gets
REDIS_URL and its Redis credentials (the `poller-<name>` ACL user under
redis.acl.clients.poller<Name>), and the NetworkPolicy paths to Redis.
Takes (dict "root" $ "name" <pollers key> "poller" <its values>).
*/}}
{{- define "distant-signal.pollerSinkStream" -}}
{{- if and .poller.enabled (has .name (list "ldbws" "tfl" "tocs")) -}}
{{- include "distant-signal.requireStreamApplied" (dict "root" .root "client" (include "distant-signal.pollerRedisClient" .name) "stream" (include "distant-signal.producerStream" .name) "what" (printf "pollers.%s" .name)) -}}
{{- if and (eq .name "tfl") (.poller.stops | default dict).enabled -}}
{{- /* The daily stops job (TfL stop lookup, 2026-10-20) XADDs to its own
     stream, ds:ingest:tfl-stops, as the same poller-tfl ACL user. */ -}}
{{- include "distant-signal.requireStreamApplied" (dict "root" .root "client" (include "distant-signal.pollerRedisClient" .name) "stream" "tfl-stops" "what" "pollers.tfl.stops") -}}
{{- end -}}
true
{{- end -}}
{{- end }}

{{/*
full-coverage-consumer is a stream producer (plan 3a.8: ds:ingest:full-
coverage): its guards. Renders nothing. Takes root.
*/}}
{{- define "distant-signal.fullCoverageConsumerStream" -}}
{{- include "distant-signal.requireStreamApplied" (dict "root" . "client" "fullCoverageConsumer" "stream" "full-coverage" "what" "fullCoverageConsumer") -}}
{{- end }}

{{/*
The redis.acl.clients key of a poller in .Values.pollers: poller<Name>
(pollerLdbws, pollerTfl, pollerTocs). Takes the pollers key.
*/}}
{{- define "distant-signal.pollerRedisClient" -}}
{{- printf "poller%s" (title .) -}}
{{- end }}

{{/*
Every poller that writes Postgres directly (distant-signal.pollerSinkDb),
their pools summed: the max_connections budget in api-deployment.yaml.
Takes root.
*/}}
{{- define "distant-signal.pollerDbPools" -}}
{{- $root := . -}}
{{- $total := 0 -}}
{{- range $name, $poller := .Values.pollers -}}
{{- if include "distant-signal.pollerSinkDb" (dict "root" $root "name" $name "poller" $poller) -}}
{{- $total = add $total (int $poller.ingest.database.maxConnections) -}}
{{- end -}}
{{- end -}}
{{- $total -}}
{{- end }}

{{/*
The TRUST consumer's Postgres pool: trust-backlog-consumer's
ingest.database.maxConnections; trust-consumer's one pool
(distant-signal.trustConsumerPool). Takes (dict "root" $ "service" ...).
*/}}
{{- define "distant-signal.trustSinkPool" -}}
{{- if eq .service "trust_consumer" -}}
{{- include "distant-signal.trustConsumerPool" .root -}}
{{- else if include "distant-signal.trustSinkDb" . -}}
{{- int (get .root.Values (include "distant-signal.trustSinkValuesKey" .service)).ingest.database.maxConnections -}}
{{- end -}}
{{- end }}

{{/*
trust-consumer's one Postgres pool (plans 3b.3 and 4.4: one DATABASE_URL
for the sink and the readers): the larger of
trustConsumer.ingest.database.maxConnections and
trustConsumer.internalReads.database.maxConnections. Takes root.
*/}}
{{- define "distant-signal.trustConsumerPool" -}}
{{- $tc := .Values.trustConsumer -}}
{{- if include "distant-signal.trustSinkDb" (dict "root" . "service" "trust_consumer") -}}
{{- max (int $tc.ingest.database.maxConnections) (int $tc.internalReads.database.maxConnections) -}}
{{- end -}}
{{- end }}

{{/*
Ingest architecture phase 4 (plan 4.7): the internal readers read their
reference data from Postgres directly, each with a pool of
`internalReads.database.maxConnections`, as its read-only role
(postgresql.roles.perService.<role>). The readers, by their
db-grants.yaml role: full_coverage_ro (fullCoverageConsumer), ldbws_ro
(pollers.ldbws), trust_consumer (trustConsumer; the role is plan 3b's, and
its reads share the sink's one pool: distant-signal.trustConsumerPool).

distant-signal.internalReadsValuesKey: the values path of a reader's role.
*/}}
{{- define "distant-signal.internalReadsValuesKey" -}}
{{- if eq . "full_coverage_ro" -}}fullCoverageConsumer
{{- else if eq . "ldbws_ro" -}}pollers.ldbws
{{- else if eq . "trust_consumer" -}}trustConsumer
{{- else -}}{{- fail (printf "no internal reader for role %q" .) -}}
{{- end -}}
{{- end }}

{{/*
True (non-empty) when the reader behind the role runs (pollers.ldbws.enabled;
the two consumers always do), after its role guard. Takes (dict "root" $
"role" "full_coverage_ro"|"ldbws_ro"|"trust_consumer").
*/}}
{{- define "distant-signal.internalReadsDb" -}}
{{- $enabled := true -}}
{{- if eq .role "ldbws_ro" -}}
{{- $enabled = .root.Values.pollers.ldbws.enabled -}}
{{- end -}}
{{- $key := include "distant-signal.internalReadsValuesKey" .role -}}
{{- if $enabled -}}
{{- include "distant-signal.requireNarrowRole" (dict "root" .root "service" .role "what" (printf "%s's direct reads" $key)) -}}
true
{{- end -}}
{{- end }}

{{/*
A reader's Postgres pool (<component>.internalReads.database.maxConnections)
when it runs, else 0. Takes (dict "root" $ "role" ...).
*/}}
{{- define "distant-signal.internalReadsPool" -}}
{{- if include "distant-signal.internalReadsDb" . -}}
{{- $values := .root.Values.fullCoverageConsumer -}}
{{- if eq .role "ldbws_ro" -}}{{- $values = .root.Values.pollers.ldbws -}}{{- end -}}
{{- if eq .role "trust_consumer" -}}{{- $values = .root.Values.trustConsumer -}}{{- end -}}
{{- int $values.internalReads.database.maxConnections -}}
{{- else -}}
0
{{- end -}}
{{- end }}

{{/*
Both TRUST consumers' pools, each times its pods (distant-signal.workerPods),
summed (the api's INF-7 budget check). Takes root.
*/}}
{{- define "distant-signal.trustSinkPools" -}}
{{- $root := . -}}
{{- $total := 0 -}}
{{- range $service := list "trust_backlog" "trust_consumer" -}}
{{- $total = add $total (mul (include "distant-signal.workerPods" (dict "root" $root "service" $service)) (include "distant-signal.trustSinkPool" (dict "root" $root "service" $service) | int)) -}}
{{- end -}}
{{- $total -}}
{{- end }}

{{/*
The phase 4 readers' pools, each times its pods (distant-signal.workerPods),
summed (the api's INF-7 budget check); trust-consumer's is counted once,
with its sink, in distant-signal.trustSinkPools. Takes root.
*/}}
{{- define "distant-signal.internalReadsPools" -}}
{{- $root := . -}}
{{- $total := 0 -}}
{{- range $role := list "full_coverage_ro" "ldbws_ro" -}}
{{- $total = add $total (mul (include "distant-signal.workerPods" (dict "root" $root "service" $role)) (include "distant-signal.internalReadsPool" (dict "root" $root "role" $role))) -}}
{{- end -}}
{{- $total -}}
{{- end }}

{{/*
A reader's container env: DATABASE_URL as the reader's own role, its pool
and, with `corpus` (a reader of STANOX/CRS), the CORPUS fallback, so those
reads return what the api's public STANOX/CRS view does. With `database`
false the caller renders DATABASE_URL itself (trust-consumer: one block for
its sink and its reads). Takes (dict "root" $ "role" ... "corpus" bool
["database" bool]).
*/}}
{{- define "distant-signal.internalReadsEnv" -}}
{{- if include "distant-signal.internalReadsDb" (dict "root" .root "role" .role) }}
{{- $root := .root }}
{{- if not (and (hasKey . "database") (not .database)) }}
# The reference data comes from Postgres directly (ingest architecture
# plan 4.7), as the reader's own role.
{{ include "distant-signal.databaseEnvFor" (dict "root" $root "service" .role) }}
- name: DATABASE_MAX_CONNECTIONS
  value: {{ include "distant-signal.internalReadsPool" (dict "root" $root "role" .role) | quote }}
{{- end }}
{{- if .corpus }}
- name: CORPUS_FALLBACK_ENABLED
  value: {{ include "distant-signal.corpusFallbackEnabled" $root | quote }}
{{- end }}
{{- end }}
{{- end }}

{{/*
The role name from files/db-grants.yaml. Takes (dict "root" $ "service" ...).
*/}}
{{- define "distant-signal.perServiceRoleName" -}}
{{- $grants := .root.Files.Get "files/db-grants.yaml" | fromYaml -}}
{{- $role := get $grants.roles .service -}}
{{- if or (not $role) (eq (toString $role.status) "planned") -}}
{{- fail (printf "files/db-grants.yaml has no created role %q (status observed or narrow)." .service) -}}
{{- end -}}
{{- $role.name -}}
{{- end }}

{{- define "distant-signal.perServiceSecretName" -}}
{{- $cfg := get .root.Values.postgresql.roles.perService .service -}}
{{- default (include "distant-signal.secretName" .root) $cfg.existingSecret -}}
{{- end }}

{{- define "distant-signal.perServiceSecretKey" -}}
{{- $cfg := get .root.Values.postgresql.roles.perService .service -}}
{{- required (printf "postgresql.roles.perService.%s.existingSecretPasswordKey must not be empty" .service) $cfg.existingSecretPasswordKey -}}
{{- end }}

{{/*
A service's Postgres pool as the chart runs it: the api's DATABASE_MAX_CONNECTIONS
times its replicas, the workers' crate defaults (ds_runtime::pg), the
aggregator's archive pool, the ingest-writer's ingestWriter.database.maxConnections
(whether or not it is enabled; see distant-signal.ingestWriterPool). Takes
(dict "root" $ "service" ...).
*/}}
{{- define "distant-signal.servicePool" -}}
{{- $root := .root -}}
{{- /* A worker with an updateStrategy: its pool times its pods (replicas plus
     any RollingUpdate surge; distant-signal.workerPods). 1 at the defaults. */ -}}
{{- $pods := int (include "distant-signal.workerPods" .) -}}
{{- if eq .service "api" -}}
{{- mul (int (include "distant-signal.apiPods" $root)) (int (include "distant-signal.apiMaxConnections" $root)) -}}
{{- else if eq .service "aggregator" -}}
{{- add 10 (ternary 2 0 ($root.Values.archive.enabled | default false)) -}}
{{- else if eq .service "writer" -}}
{{- /* Its pool plus the loop-lock session (crates/ingest-writer). */ -}}
{{- add1 (int $root.Values.ingestWriter.database.maxConnections) -}}
{{- else if eq .service "schedule_ingest" -}}
{{- int $root.Values.scheduleFeed.ingest.database.maxConnections -}}
{{- else if eq .service "schedule_reference" -}}
{{- /* Its pool plus the run-lock session (DS-241), in either mode. */ -}}
{{- add1 (int $root.Values.scheduleFeed.reference.ingest.database.maxConnections) -}}
{{- else if has .service (list "full_coverage_ro" "ldbws_ro") -}}
{{- /* A phase 4 reader: <component>.internalReads.database, times its pods
     (poller-ldbws's surge pod, distant-signal.pollerPods). */ -}}
{{- $values := ternary $root.Values.pollers.ldbws $root.Values.fullCoverageConsumer (eq .service "ldbws_ro") -}}
{{- $readers := ternary (int (include "distant-signal.pollerPods" (dict "root" $root "name" "ldbws"))) $pods (eq .service "ldbws_ro") -}}
{{- mul $readers (int $values.internalReads.database.maxConnections) -}}
{{- else if hasKey $root.Values.pollers .service -}}
{{- /* A poller that writes directly (phase 2): pollers.<name>.ingest.database,
     times its pods (a surge rollout's two, distant-signal.pollerPods). */ -}}
{{- mul (int (include "distant-signal.pollerPods" (dict "root" $root "name" .service))) (int (get $root.Values.pollers .service).ingest.database.maxConnections) -}}
{{- else if eq .service "trust_backlog" -}}
{{- /* Phase 3b: trustBacklogConsumer.ingest.database.maxConnections. */ -}}
{{- mul $pods (int $root.Values.trustBacklogConsumer.ingest.database.maxConnections) -}}
{{- else if eq .service "trust_consumer" -}}
{{- /* Phase 3b and 4.4: its one pool serves the sink and the reads. */ -}}
{{- mul $pods (max (int $root.Values.trustConsumer.ingest.database.maxConnections) (int $root.Values.trustConsumer.internalReads.database.maxConnections)) -}}
{{- else -}}
{{- /* The notifier's and the enricher's crate default. */ -}}
{{- mul $pods 5 -}}
{{- end -}}
{{- end }}

{{- /*
The ingest-writer's INGEST_WRITER_STREAMS from ingestWriter.streams (plan
3a.3): "<stream>:<mode>" joined by commas, in key order. Fails on a mode
other than off or apply (release B removed shadow). Takes root.
*/ -}}
{{- define "distant-signal.ingestWriterStreams" -}}
{{- $items := list -}}
{{- range $name, $mode := .Values.ingestWriter.streams -}}
{{- if eq (toString $mode) "shadow" -}}
{{- fail (printf "ingestWriter.streams.%s: shadow was removed in release B (ingest phase 5), with the producers' HTTP paths it was compared against: use off or apply." $name) -}}
{{- end -}}
{{- if not (has (toString $mode) (list "off" "apply")) -}}
{{- fail (printf "ingestWriter.streams.%s must be off or apply, not %q." $name (toString $mode)) -}}
{{- end -}}
{{- if eq $name "island-of-ireland" -}}
{{- /* Removed (security review H1): one stream per poller now. An old
     values file's "off" is dropped, as the writer no longer knows it. */ -}}
{{- if ne (toString $mode) "off" -}}
{{- fail "ingestWriter.streams.island-of-ireland was split into one stream per poller (security review H1, 2026-10-08): set ingestWriter.streams.ioi-gtfs, ioi-nir and/or ioi-live instead, and leave island-of-ireland \"off\" or remove it." -}}
{{- end -}}
{{- else -}}
{{- $items = append $items (printf "%s:%s" $name (toString $mode)) -}}
{{- end -}}
{{- end -}}
{{- join "," $items -}}
{{- end }}

{{- /*
True (non-empty) when the ingest-writer is enabled and reads any stream
(an ingestWriter.streams entry not "off"): it then gets REDIS_URL, its
Redis credentials and the NetworkPolicy paths to Redis. Takes root.
*/ -}}
{{- define "distant-signal.ingestWriterStreamsOn" -}}
{{- if .Values.ingestWriter.enabled -}}
{{- $on := false -}}
{{- $apply := false -}}
{{- range $name, $mode := .Values.ingestWriter.streams -}}
{{- if ne (toString $mode) "off" }}{{ $on = true }}{{ end -}}
{{- if eq (toString $mode) "apply" }}{{ $apply = true }}{{ end -}}
{{- end -}}
{{- if $on -}}
{{- include "distant-signal.requireOwnRedisUser" (dict "root" . "client" "ingestWriter" "what" "an ingestWriter.streams entry not off") -}}
{{- if and $apply (include "distant-signal.redisAclDefaultUserOn" .) -}}
{{- fail "an ingestWriter.streams entry set to apply needs redis.acl.defaultUser: off or \"on-unshared\" (security review H3): while `default` is on with the shared redis.auth password, anything that can reach Redis with it could XADD entries the writer applies. Move every client to its own user, then take default off the shared password (docs/redis-acl.md step 4), before the first apply." -}}
{{- end -}}
true
{{- end -}}
{{- end -}}
{{- end }}

{{- /*
Release B (ingest phase 5): every ingest producer writes Postgres as its own
role or XADDs to a Redis stream the ingest-writer applies, with no
`/private` path to fall back to, so a values file that has not done the
Postgres per-service roles, the ingest-writer and the Redis ACL rollout
cannot render. Rather than let the individual guards fail one at a time,
this lists every missing prerequisite at once. It also refuses a writer
stream in the removed `shadow` mode. (Release D removed the producers'
`INGEST_SINK` / `*_SOURCE` variables, so the retired `ingest.sink` and
`internalReads.source` keys are no longer checked: a leftover one is
ignored.) The guards stay as the backstop. Renders nothing; fails the
render when anything is wrong. Called first, from
templates/zz-ingest-sink-preflight.yaml. Takes root.
*/ -}}
{{- define "distant-signal.ingestSinkPreflight" -}}
{{- $v := .Values -}}
{{- $root := . -}}
{{- $retired := list -}}
{{- range $name, $mode := $v.ingestWriter.streams -}}
{{- if eq (toString $mode) "shadow" -}}
{{- $retired = append $retired (printf "ingestWriter.streams.%s: shadow (only off and apply are left)" $name) -}}
{{- end -}}
{{- end -}}
{{- if $retired -}}
{{- fail (printf "Release B (ingest phase 5) removed the api's /private routes and every producer's HTTP path, so these values select a path that no longer exists:\n  - %s\nDelete these keys (docs/ingest-phase5-runbook.md, \"Release B\"); to go back to the HTTP paths, roll back to the previous chart release and images." (join "\n  - " $retired)) -}}
{{- end -}}
{{- $missing := list -}}
{{- /* The direct (db) writers: {svc: perService key, key: their values key}. */ -}}
{{- $db := list -}}
{{- range $name := list "stations" "incidents" -}}
{{- $p := get $v.pollers $name | default dict -}}
{{- if $p.enabled -}}
{{- $db = append $db (dict "svc" $name "key" (printf "pollers.%s" $name)) -}}
{{- end -}}
{{- end -}}
{{- $db = append $db (dict "svc" "trust_backlog" "key" "trustBacklogConsumer") -}}
{{- $db = append $db (dict "svc" "trust_consumer" "key" "trustConsumer") -}}
{{- if $v.scheduleFeed.enabled -}}
{{- $db = append $db (dict "svc" "schedule_ingest" "key" "scheduleFeed.ingest") -}}
{{- $db = append $db (dict "svc" "schedule_reference" "key" "scheduleFeed.reference") -}}
{{- end -}}
{{- /* The stream producers: {client: redis.acl.clients key, stream, key}. */ -}}
{{- $streamed := list -}}
{{- range $name := list "ldbws" "tfl" "tocs" -}}
{{- $p := get $v.pollers $name | default dict -}}
{{- if $p.enabled -}}
{{- $streamed = append $streamed (dict "client" (include "distant-signal.pollerRedisClient" $name) "stream" (include "distant-signal.producerStream" $name) "key" (printf "pollers.%s" $name)) -}}
{{- end -}}
{{- end -}}
{{- $streamed = append $streamed (dict "client" "fullCoverageConsumer" "stream" "full-coverage" "key" "fullCoverageConsumer") -}}
{{- /* The island-of-Ireland pollers, each on its own stream (DS-355). */ -}}
{{- range $p := list (list "pollerIrishRailGtfs" "ioi-gtfs") (list "pollerIrishRailLive" "ioi-live") (list "pollerNirStations" "ioi-nir") -}}
{{- if (get $v (index $p 0) | default dict).enabled -}}
{{- $streamed = append $streamed (dict "client" (index $p 0) "stream" (index $p 1) "key" (index $p 0)) -}}
{{- end -}}
{{- end -}}
{{- /* Postgres: every direct writer and reader connects as its own narrow
     role, always (release E: the perService.<role>.connect switches are gone); the roles
     themselves are required below. */ -}}
{{- range $d := $db -}}
{{- if and (has $d.svc (list "stations" "trust_consumer")) (not (and $v.ingestWriter.enabled $v.ingestWriter.loops.enabled)) -}}
{{- $missing = append $missing "ingestWriter.enabled: true and ingestWriter.loops.enabled: true (pollers.stations and trustConsumer need its CORPUS crosswalk and train_event_outbox loops; plans 2b.2 and 3b.3)" -}}
{{- end -}}
{{- end -}}
{{- /* Redis: the writer applies what the stream producers XADD. */ -}}
{{- $narrowFor := list -}}
{{- range $s := $streamed -}}
{{- $narrowFor = append $narrowFor (printf "redis.acl.clients.%s" $s.client) -}}
{{- $missing = append $missing (printf "redis.acl.clients.%s: true (%s XADDs to ds:ingest:%s; docs/redis-acl.md step 2)" $s.client $s.key $s.stream) -}}
{{- if not $v.ingestWriter.enabled -}}
{{- $missing = append $missing "ingestWriter.enabled: true (it applies the stream producers' ds:ingest:* streams)" -}}
{{- end -}}
{{- if ne (toString (get $v.ingestWriter.streams $s.stream)) "apply" -}}
{{- $missing = append $missing (printf "ingestWriter.streams.%s: apply (%s XADDs to it)" $s.stream $s.key) -}}
{{- end -}}
{{- end -}}
{{- if $v.ingestWriter.enabled -}}
{{- $narrowFor = append $narrowFor "redis.acl.clients.ingestWriter" -}}
{{- end -}}
{{- if not $v.postgresql.enabled -}}
{{- $missing = append $missing "the bundled Postgres (postgresql.enabled: true): an external database gets no per-service roles" -}}
{{- end -}}
{{- if not $v.postgresql.roles.enabled -}}
{{- $missing = append $missing "postgresql.roles.enabled: true (docs/postgres-app-role.md)" -}}
{{- end -}}
{{- if not $v.postgresql.roles.setupJob.enabled -}}
{{- $missing = append $missing "postgresql.roles.setupJob.enabled: true (it creates the per-service roles)" -}}
{{- end -}}
{{- if not $v.postgresql.roles.perService.enabled -}}
{{- $missing = append $missing "postgresql.roles.perService.enabled: true" -}}
{{- end -}}
{{- $acl := $v.redis.acl -}}
{{- if not (and $acl.enabled $acl.existingSecret) -}}
{{- $missing = append $missing "redis.acl.enabled: true with redis.acl.existingSecret (one <user>-password key per user; docs/redis-acl.md step 1)" -}}
{{- end -}}
{{- if ne (toString $acl.stage) "narrow" -}}
{{- $missing = append $missing (printf "redis.acl.stage: narrow, so that %s get their own rights, not +@all (docs/redis-acl.md step 3; security review H3)" (join ", " ($narrowFor | uniq))) -}}
{{- end -}}
{{- if $v.ingestWriter.enabled -}}
{{- $missing = append $missing "redis.acl.clients.ingestWriter: true (docs/redis-acl.md step 2)" -}}
{{- end -}}
{{- if include "distant-signal.redisAclDefaultUserOn" $root -}}
{{- $missing = append $missing "redis.acl.defaultUser: off or, recommended, \"on-unshared\", quoted in YAML (docs/redis-acl.md step 4; the writer's apply needs it, security review H3)" -}}
{{- end -}}
{{- range $client, $on := $acl.clients -}}
{{- if include "distant-signal.redisAclClientDeployed" (dict "root" $root "client" $client) -}}
{{- $missing = append $missing (printf "redis.acl.clients.%s: true (defaultUser on-unshared or off would lock it out; docs/redis-acl.md step 2)" $client) -}}
{{- end -}}
{{- end -}}
{{- /* Drop the client lines already met, and all but the first per client. */ -}}
{{- $out := list -}}
{{- $seen := dict -}}
{{- range $m := $missing | uniq -}}
{{- $skip := false -}}
{{- if hasPrefix "redis.acl.clients." $m -}}
{{- $client := trimPrefix "redis.acl.clients." (index (splitList ":" $m) 0) -}}
{{- if or (get $v.redis.acl.clients $client) (hasKey $seen $client) }}{{ $skip = true }}{{ end -}}
{{- $_ := set $seen $client true -}}
{{- end -}}
{{- if not $skip }}{{ $out = append $out $m }}{{ end -}}
{{- end -}}
{{- if $out -}}
{{- fail (printf "Since release B (ingest phase 5) every ingest producer writes Postgres as its own role or XADDs to a Redis stream the ingest-writer applies; the api's /private routes are gone (docs/ingest-phase5-runbook.md). These values miss its prerequisites:\n  - %s" (join "\n  - " $out)) -}}
{{- end -}}
{{- end }}

{{/*
True (non-empty) when the schedulefeed Deployment renders: its ingest
container then writes Postgres directly (plan 2d) as its own role. Takes
root.
*/}}
{{- define "distant-signal.scheduleIngestSinkDb" -}}
{{- if .Values.scheduleFeed.enabled -}}
{{- include "distant-signal.requireNarrowRole" (dict "root" . "service" "schedule_ingest" "what" "scheduleFeed (schedule-ingest writes Postgres directly)") -}}
true
{{- end -}}
{{- end }}

{{/*
schedule-ingest's Postgres pool (scheduleFeed.ingest.database.maxConnections)
when the schedulefeed Deployment renders, else 0. Takes root.
*/}}
{{- define "distant-signal.scheduleIngestPool" -}}
{{- if include "distant-signal.scheduleIngestSinkDb" . -}}
{{- int .Values.scheduleFeed.ingest.database.maxConnections -}}
{{- else -}}
0
{{- end -}}
{{- end }}

{{/*
True (non-empty) when the schedulefeed Deployment renders: schedule-reference
then writes Postgres directly (plan 2a) as its own role. Takes root.
*/}}
{{- define "distant-signal.scheduleReferenceDbSink" -}}
{{- if .Values.scheduleFeed.enabled -}}
{{- include "distant-signal.requireNarrowRole" (dict "root" . "service" "schedule_reference" "what" "scheduleFeed (schedule-reference writes Postgres directly)") -}}
true
{{- end -}}
{{- end }}

{{/*
schedule-reference's connections when scheduleFeed renders it (either
mode), else 0: its pool plus the run-lock session (DS-241). Takes root.
*/}}
{{- define "distant-signal.scheduleReferencePool" -}}
{{- if include "distant-signal.scheduleReferenceDbSink" . -}}
{{- add1 (int .Values.scheduleFeed.reference.ingest.database.maxConnections) -}}
{{- else -}}
0
{{- end -}}
{{- end }}

{{/*
poller-incidents writes Postgres directly (ingest plan 2c.2): true
(non-empty) when pollers.incidents is enabled (distant-signal.pollerSinkDb).
Takes root.
*/}}
{{- define "distant-signal.pollerIncidentsDbSink" -}}
{{- include "distant-signal.pollerSinkDb" (dict "root" . "name" "incidents" "poller" (.Values.pollers.incidents | default dict)) -}}
{{- end }}

{{/*
INCIDENTS_ROW_HEARTBEAT's value for poller-incidents (the api, the other writer, lost
its POST /private/incidents in release B; pollers.incidents.ingest.rowHeartbeat,
plan 2c.6): "false", or empty for
the default (true). Takes root.
*/}}
{{- define "distant-signal.incidentsRowHeartbeatOff" -}}
{{- if eq (toString (dig "ingest" "rowHeartbeat" true (.Values.pollers.incidents | default dict))) "false" -}}
true
{{- end -}}
{{- end }}

{{/*
The ingest-writer's connections when ingestWriter.enabled, else 0: its
pool (ingestWriter.database.maxConnections) plus the one dedicated
loop-lock session (crates/ingest-writer's LockSession). Takes root.
*/}}
{{- define "distant-signal.ingestWriterPool" -}}
{{- if .Values.ingestWriter.enabled -}}
{{- add1 (int .Values.ingestWriter.database.maxConnections) -}}
{{- else -}}
0
{{- end -}}
{{- end }}

{{/*
The api-maintenance CronJob's pool (apiMaintenance.database.maxConnections)
when apiMaintenance.enabled, else 0. Takes root.
*/}}
{{- define "distant-signal.apiMaintenancePool" -}}
{{- if .Values.apiMaintenance.enabled -}}
{{- int .Values.apiMaintenance.database.maxConnections -}}
{{- else -}}
0
{{- end -}}
{{- end }}

{{/*
"true" when the bank holidays fetch runs as the `bank-holidays` CronJob
(api.bankHolidays.cronjob.enabled), which also switches the api's own loop off
(BANK_HOLIDAYS_LOOP_ENABLED=false). Needs api.bankHolidays.enabled: the
CronJob alone would fetch for a feature that is off, so the render refuses.
Takes root.
*/}}
{{- define "distant-signal.bankHolidaysCronJobOn" -}}
{{- $bh := .Values.api.bankHolidays | default dict -}}
{{- if (dig "cronjob" "enabled" false $bh) -}}
{{- if not (dig "enabled" false $bh) -}}
{{- fail "api.bankHolidays.cronjob.enabled needs api.bankHolidays.enabled: the CronJob is the fetch for that feature." -}}
{{- end -}}
true
{{- end -}}
{{- end }}

{{/*
The bank-holidays CronJob's name (its Jobs append "-<minutes>").
*/}}
{{- define "distant-signal.bankHolidaysFullname" -}}
{{- printf "%s-bank-holidays" (include "distant-signal.fullname" .) | trunc 52 | trimSuffix "-" -}}
{{- end }}

{{/*
The bank-holidays CronJob's pool (api.bankHolidays.cronjob.database.maxConnections)
when it renders, else 0. Takes root.
*/}}
{{- define "distant-signal.bankHolidaysPool" -}}
{{- if include "distant-signal.bankHolidaysCronJobOn" . -}}
{{- int (dig "cronjob" "database" "maxConnections" 2 (.Values.api.bankHolidays | default dict)) -}}
{{- else -}}
0
{{- end -}}
{{- end }}

{{/*
The api's DATABASE_MAX_CONNECTIONS: perService.api.maxConnections while the
api connects as its own role, else api.database.maxConnections.
*/}}
{{- define "distant-signal.apiMaxConnections" -}}
{{- if include "distant-signal.perServiceConnects" (dict "root" . "service" "api") -}}
{{- int .Values.postgresql.roles.perService.api.maxConnections -}}
{{- else -}}
{{- int .Values.api.database.maxConnections -}}
{{- end -}}
{{- end }}

{{/*
A per-service role's CONNECTION LIMIT: the explicit value, else computed
from its pool. The pool is every pod's that can hold one at once
(distant-signal.servicePool): the api's replicas plus one surge pod, and a
worker's replicas plus its updateStrategy's surge (distant-signal.workerPods;
none under the default Recreate). A limit sized for one pod while two run
deadlocks a rollout (2026-10-10): the surge pod cannot connect, so it never
becomes Ready and the old pod is never stopped. The +1 covers the startup
probe connection (ds_runtime::startup), whose backend can outlive its close by
a moment. Takes (dict "root" $ "service" ...).
*/}}
{{- define "distant-signal.perServiceConnectionLimit" -}}
{{- $root := .root -}}
{{- $cfg := get $root.Values.postgresql.roles.perService .service -}}
{{- $limit := toString (default "" $cfg.connectionLimit) -}}
{{- if ne $limit "" -}}
{{- if not (regexMatch "^[0-9]+$" $limit) -}}
{{- fail (printf "postgresql.roles.perService.%s.connectionLimit must be a whole number, or empty to compute it." .service) -}}
{{- end -}}
{{- $limit -}}
{{- else if eq .service "api" -}}
{{- $pool := int $cfg.maxConnections -}}
{{- add (mul (add (int $root.Values.api.replicaCount) 1) $pool) 2 (include "distant-signal.apiMaintenancePool" $root) (include "distant-signal.bankHolidaysPool" $root) -}}
{{- else -}}
{{- /* The writer's and schedule-reference's servicePool already count
their lock sessions, so they too get the +1 every role has for a probe or
brief overlap: pool + lock + 1. */ -}}
{{- add (include "distant-signal.servicePool" .) 1 -}}
{{- end -}}
{{- end }}

{{/*
psql --variable arguments for files/postgres-grants.sql, one per line:
each per-service role's CONNECTION LIMIT. (The role names are
db-grants.yaml's own defaults.)
*/}}
{{- define "distant-signal.postgresGrantsPsqlVariables" -}}
{{- range $i, $service := include "distant-signal.perServiceKeys" $ | splitList " " -}}
{{- if $i }}{{ "\n" }}{{ end -}}
{{- $_ := include "distant-signal.perServiceRoleName" (dict "root" $ "service" $service) -}}
--variable={{ $service }}_connection_limit={{ include "distant-signal.perServiceConnectionLimit" (dict "root" $ "service" $service) }}
{{- end -}}
{{- end }}

{{/*
Stage 0b connection budget (spec §6.6; extends INF-7 in
api-deployment.yaml): with postgresql.roles.perService.enabled, the
CONNECTION LIMITs of every role a client can actually use -- owner,
exporter, dump, backup and each per-service role a service connects as --
must fit max_connections minus the 3 superuser_reserved_connections. A
per-service role nothing connects as yet is not counted. Renders nothing;
fails the render instead. Takes root.
*/}}
{{- define "distant-signal.postgresRoleBudgetCheck" -}}
{{- if and .Values.postgresql.enabled (include "distant-signal.perServiceEnabled" .) -}}
{{- $maxConn := 100 -}}
{{- with .Values.postgresql.config -}}
{{- if hasKey . "max_connections" -}}
{{- $maxConn = int (get . "max_connections") -}}
{{- end -}}
{{- end -}}
{{- $total := 0 -}}
{{- $parts := list -}}
{{- range $role := list "owner" "exporter" "dump" "backup" -}}
{{- $limit := int (include "distant-signal.postgresRoleConnectionLimit" (dict "root" $ "role" $role)) -}}
{{- $total = add $total $limit -}}
{{- $parts = append $parts (printf "%s %d" $role $limit) -}}
{{- end -}}
{{- range $service := include "distant-signal.perServiceKeys" $ | splitList " " -}}
{{- if include "distant-signal.perServiceConnects" (dict "root" $ "service" $service) -}}
{{- $limit := int (include "distant-signal.perServiceConnectionLimit" (dict "root" $ "service" $service)) -}}
{{- $total = add $total $limit -}}
{{- $parts = append $parts (printf "%s %d" $service $limit) -}}
{{- end -}}
{{- end -}}
{{- $available := sub $maxConn 3 -}}
{{- if gt $total $available -}}
{{- fail (printf "Postgres role connection limits sum to %d (%s), more than max_connections (%d) minus 3 superuser-reserved = %d. Lower a postgresql.roles.*.connectionLimit or postgresql.roles.perService.*.connectionLimit, or raise postgresql.config.max_connections. Spec §6.6." $total (join ", " $parts) $maxConn $available) -}}
{{- end -}}
{{- end -}}
{{- end }}

{{/*
The SQL files of the roles ConfigMaps (templates/postgres-roles.yaml): the
release one (the initdb script's) and the setup Job's hook copy. Takes
root.
*/}}
{{- define "distant-signal.postgresRolesSqlData" -}}
postgres-roles.sql: |
  {{- .Files.Get "files/postgres-roles.sql" | nindent 2 }}
{{- if include "distant-signal.perServiceEnabled" . }}
postgres-grants.sql: |
  {{- .Files.Get "files/postgres-grants.sql" | nindent 2 }}
{{- end }}
{{- end }}

{{- define "distant-signal.postgresRolesConfigMapName" -}}
{{- printf "%s-roles" (include "distant-signal.postgresFullname" .) | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
api's MIGRATION_DATABASE_URL (the owner role) with postgresql.roles.enabled;
empty otherwise, and then api migrates with DATABASE_URL as before. Same
$(VAR) indirection as distant-signal.databaseEnv.
*/}}
{{- define "distant-signal.migrationDatabaseEnv" -}}
{{- if include "distant-signal.postgresRolesEnabled" . -}}
- name: PG_MIGRATION_PASSWORD
  valueFrom:
    secretKeyRef:
      name: {{ include "distant-signal.postgresRoleSecretName" (dict "root" . "role" "owner") }}
      key: {{ include "distant-signal.postgresRoleSecretKey" (dict "root" . "role" "owner") }}
- name: MIGRATION_DATABASE_URL
  value: {{ printf "postgres://%s:$(PG_MIGRATION_PASSWORD)@%s:%d/%s" .Values.postgresql.roles.owner.username (include "distant-signal.postgresFullname" .) (int .Values.postgresql.service.port) .Values.postgresql.auth.database | quote }}
{{- end -}}
{{- end }}

{{/*
Ingest plan 1B.3/1B.4: true (non-empty) when the api migrates at startup
(api.migrateOnStartup, the default). false needs migrate.job.enabled, or
nothing would migrate. Takes root.
*/}}
{{- define "distant-signal.apiMigratesOnStartup" -}}
{{- if ne (toString .Values.api.migrateOnStartup) "false" -}}
true
{{- else if not .Values.migrate.job.enabled -}}
{{- fail "api.migrateOnStartup is false but migrate.job.enabled is not: nothing would run the migrations. Enable migrate.job (same release), or keep api.migrateOnStartup true." -}}
{{- end -}}
{{- end }}

{{/*
Ingest plan 1B.10: the api Deployment's strategy type, api.strategy.type.
Recreate (the default) or RollingUpdate; RollingUpdate only once the api no
longer migrates at startup (migrate.job.enabled and api.migrateOnStartup
false), or a new pod would migrate under the old one. Takes root.
*/}}
{{- define "distant-signal.apiStrategy" -}}
{{- $type := toString (dig "strategy" "type" "Recreate" .Values.api) -}}
{{- if eq $type "RollingUpdate" -}}
{{- if or (not .Values.migrate.job.enabled) (include "distant-signal.apiMigratesOnStartup" .) -}}
{{- fail "api.strategy.type RollingUpdate needs migrate.job.enabled and api.migrateOnStartup false: a new api pod that migrates at startup would change the schema under the old pod still serving (see api-deployment.yaml's strategy comment)." -}}
{{- end -}}
{{- else if ne $type "Recreate" -}}
{{- fail (printf "api.strategy.type must be Recreate or RollingUpdate, not %q." $type) -}}
{{- end -}}
{{- $type -}}
{{- end }}

{{/*
The most api pods that can run at once: api.replicaCount, plus the
RollingUpdate surge pod (maxSurge 1). Each has its own pool. Takes root.
*/}}
{{- define "distant-signal.apiPods" -}}
{{- add (int .Values.api.replicaCount) (ternary 1 0 (eq (include "distant-signal.apiStrategy" .) "RollingUpdate")) -}}
{{- end }}

{{/*
Rollout deadlock (2026-10-10): the `updateStrategy` of the Postgres
workloads that used to take the Deployment default (RollingUpdate,
maxSurge 25% = 1 pod, maxUnavailable 25% = 0): enricher, trustConsumer,
fullCoverageConsumer and trustBacklogConsumer. All four are now held to Recreate
(distant-signal.singleConsumerGuard), so a surge never applies to them. Under a surge the new pod
connects while the old one still holds its pool, so a per-service role
sized for one pod (pool + 1) refuses the new pod's connections, its
schema gate never passes, it never becomes Ready, and the old pod is never
stopped. `Recreate` (the default) stops the old pod before the new one
starts. Every other Postgres workload with a per-service role is a fixed
`Recreate` already (aggregator, notifier, ingest-writer, schedulefeed, the
pollers), for its own correctness reasons; the api has api.strategy.

The values keys that have one, by their per-service role key.
*/}}
{{- define "distant-signal.workerStrategyKeys" -}}
{{- dict "enricher" "enricher" "trust_backlog" "trustBacklogConsumer" "trust_consumer" "trustConsumer" "full_coverage_ro" "fullCoverageConsumer" | toJson -}}
{{- end }}

{{/*
trust-consumer, full-coverage-consumer, trust-backlog-consumer and enricher
must never run two pods at once. Each reads its stream as one fixed Redis
consumer name ("trust-consumer-1", "full-coverage-consumer-1",
"trust-event-backlog-1", "enricher-1"), and full-coverage-consumer keeps
the day's stats in memory, so a second pod (another replica, or a
RollingUpdate's new pod beside the old one) splits the stream between two
copies of that state and corrupts the stats, and two pods contend for one
consumer's pending entries. The backlog consumer and the enricher also track their consumer
group's delivered position in memory (ds-core's GroupCursor) to restore it
after a Redis reload: a second pod's in-flight entries are invisible to the
first pod's cursor, so it could restore the group past them and lose them.
Only Recreate stops the old pod before the new one starts: a RollingUpdate,
even with maxSurge 0, starts the new pod while the old one is still
terminating. replicaCount 0 (stopped) is allowed (the backlog consumer and
the enricher have no replicaCount: their Deployments are fixed at 1). Takes
(dict "key" <values key> "replicas" <replicaCount> "type"
<updateStrategy.type>); renders nothing.
*/}}
{{- define "distant-signal.singleConsumerGuard" -}}
{{- if has .key (list "trustConsumer" "fullCoverageConsumer" "trustBacklogConsumer" "enricher") -}}
{{- if gt (int (default 1 .replicas)) 1 -}}
{{- fail (printf "%s.replicaCount is %v, but it must be 0 or 1: it reads its stream under one fixed consumer name (full-coverage-consumer keeps its stats in memory; the backlog consumer and enricher keep their group cursor in memory), so a second pod duplicates, corrupts or loses work." .key .replicas) -}}
{{- end -}}
{{- if ne .type "Recreate" -}}
{{- fail (printf "%s.updateStrategy.type is %q, but it must be Recreate: any other strategy runs the new pod beside the old one (fixed consumer name; in-memory stats or group cursor). The few seconds between them lose nothing: the consumer group keeps every entry." .key .type) -}}
{{- end -}}
{{- end -}}
{{- end }}

{{/*
The ingest-writer reads every ds:ingest:* stream as one fixed consumer name
(INGEST_WRITER_STREAM_CONSUMER, default `ingest-writer`, since ds-ingest
662fe534), so a restart picks up its predecessor's pending entries at once.
Its Deployment is fixed at one replica under Recreate (the template has no
value for either); this refuses an ingestWriter.extraEnv that makes the name
per pod (a valueFrom, or a value expanding `$(...)` such as `$(POD_NAME)`),
which would strand each old pod's pending entries until the idle sweep.
Takes root; renders nothing.
*/}}
{{- define "distant-signal.ingestWriterConsumerGuard" -}}
{{- range (.Values.ingestWriter.extraEnv | default list) -}}
{{- if eq (toString .name) "INGEST_WRITER_STREAM_CONSUMER" -}}
{{- if or (hasKey . "valueFrom") (contains "$(" (toString .value)) (not .value) -}}
{{- fail "ingestWriter.extraEnv sets INGEST_WRITER_STREAM_CONSUMER per pod (a valueFrom, a $(...) expansion, or empty): the writer must keep one fixed consumer name across restarts, or each old pod's pending entries wait for the idle sweep. Leave it unset (`ingest-writer`) or give one fixed name." -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end }}

{{/*
A worker's updateStrategy, validated, as JSON: {"type": ..., "maxSurge":
..., "maxUnavailable": ...} (the last two only for RollingUpdate, defaulting
to 0 and 1). Takes (dict "root" $ "key" <values key>).
*/}}
{{- define "distant-signal.workerStrategy" -}}
{{- $values := get .root.Values .key | default dict -}}
{{- $cfg := $values.updateStrategy | default dict -}}
{{- $type := toString (default "Recreate" $cfg.type) -}}
{{- include "distant-signal.singleConsumerGuard" (dict "key" .key "replicas" $values.replicaCount "type" $type) -}}
{{- if eq $type "Recreate" -}}
{{- dict "type" "Recreate" | toJson -}}
{{- else if eq $type "RollingUpdate" -}}
{{- $ru := $cfg.rollingUpdate | default dict -}}
{{- $surge := toString (ternary $ru.maxSurge 0 (hasKey $ru "maxSurge")) -}}
{{- $unavailable := toString (ternary $ru.maxUnavailable 1 (hasKey $ru "maxUnavailable")) -}}
{{- range $name, $v := dict "maxSurge" $surge "maxUnavailable" $unavailable -}}
{{- if not (regexMatch "^[0-9]+%?$" $v) -}}
{{- fail (printf "%s.updateStrategy.rollingUpdate.%s must be a whole number or a percentage, not %q." $.key $name $v) -}}
{{- end -}}
{{- end -}}
{{- if and (eq (trimSuffix "%" $surge) "0") (eq (trimSuffix "%" $unavailable) "0") -}}
{{- fail (printf "%s.updateStrategy.rollingUpdate: maxSurge and maxUnavailable cannot both be 0." .key) -}}
{{- end -}}
{{- dict "type" "RollingUpdate" "maxSurge" $surge "maxUnavailable" $unavailable | toJson -}}
{{- else -}}
{{- fail (printf "%s.updateStrategy.type must be Recreate or RollingUpdate, not %q." .key $type) -}}
{{- end -}}
{{- end }}

{{/*
The Deployment `strategy:` body for a worker (indent it under `strategy:`).
Recreate renders `rollingUpdate: null`: a live Deployment that had the
default RollingUpdate keeps its defaulted `rollingUpdate` block under
server-side apply, and the API server then rejects `type: Recreate`
("rollingUpdate: Forbidden"); see redis-deployment.yaml. Takes (dict
"root" $ "key" <values key>).
*/}}
{{- define "distant-signal.workerStrategyBlock" -}}
{{- $s := include "distant-signal.workerStrategy" . | fromJson -}}
type: {{ $s.type }}
{{- if eq $s.type "Recreate" }}
rollingUpdate: null
{{- else }}
rollingUpdate:
  maxSurge: {{ if hasSuffix "%" $s.maxSurge }}{{ $s.maxSurge | quote }}{{ else }}{{ $s.maxSurge }}{{ end }}
  maxUnavailable: {{ if hasSuffix "%" $s.maxUnavailable }}{{ $s.maxUnavailable | quote }}{{ else }}{{ $s.maxUnavailable }}{{ end }}
{{- end }}
{{- end }}

{{/*
The most pods of a worker that can hold a pool at once: its replicas (at
least 1, so a role sized while scaled to 0 still fits the first pod) plus
its RollingUpdate surge (maxSurge, a percentage rounded up as Kubernetes
does); 0 surge for Recreate. 1 for a per-service role key that has no
updateStrategy (a fixed single-replica Recreate workload). Takes (dict
"root" $ "service" <per-service role key>).
*/}}
{{- define "distant-signal.workerPods" -}}
{{- $keys := include "distant-signal.workerStrategyKeys" . | fromJson -}}
{{- if hasKey $keys .service -}}
{{- $key := get $keys .service -}}
{{- $values := get .root.Values $key | default dict -}}
{{- $replicas := max 1 (int (default 1 $values.replicaCount)) -}}
{{- $s := include "distant-signal.workerStrategy" (dict "root" .root "key" $key) | fromJson -}}
{{- $surge := 0 -}}
{{- if eq $s.type "RollingUpdate" -}}
{{- if hasSuffix "%" $s.maxSurge -}}
{{- $surge = div (add (mul $replicas (int (trimSuffix "%" $s.maxSurge))) 99) 100 -}}
{{- else -}}
{{- $surge = int $s.maxSurge -}}
{{- end -}}
{{- end -}}
{{- add $replicas $surge -}}
{{- else -}}
1
{{- end -}}
{{- end }}

{{/*
The migrate hook Job's MIGRATION_DATABASE_URL (templates/migrate-job.yaml):
the schema owner with postgresql.roles.enabled (as the api's
distant-signal.migrationDatabaseEnv), else the bundled superuser
(auth.username, what the api migrates as today), or the external
database's URL. Same $(VAR) indirection as distant-signal.databaseEnv.
Takes root.
*/}}
{{- define "distant-signal.migrateJobDatabaseEnv" -}}
{{- if include "distant-signal.postgresRolesEnabled" . -}}
{{- include "distant-signal.migrationDatabaseEnv" . -}}
{{- else if .Values.postgresql.enabled -}}
- name: PG_MIGRATION_PASSWORD
  valueFrom:
    secretKeyRef:
      name: {{ include "distant-signal.postgresSecretName" . }}
      key: {{ include "distant-signal.postgresSecretPasswordKey" . }}
- name: MIGRATION_DATABASE_URL
  value: {{ printf "postgres://%s:$(PG_MIGRATION_PASSWORD)@%s:%d/%s" .Values.postgresql.auth.username (include "distant-signal.postgresFullname" .) (int .Values.postgresql.service.port) .Values.postgresql.auth.database | quote }}
{{- else if .Values.externalDatabase.existingSecret -}}
- name: MIGRATION_DATABASE_URL
  valueFrom:
    secretKeyRef:
      name: {{ .Values.externalDatabase.existingSecret }}
      key: {{ .Values.externalDatabase.existingSecretUrlKey }}
{{- else if .Values.externalDatabase.url -}}
- name: MIGRATION_DATABASE_URL
  value: {{ .Values.externalDatabase.url | quote }}
{{- else -}}
{{- fail "migrate.job.enabled: postgresql.enabled is false but no external database is configured (externalDatabase.existingSecret or externalDatabase.url)." -}}
{{- end -}}
{{- end }}

{{/*
An egress-only NetworkPolicy for a Job's pods (the postgres-roles setup
Job, the migrate hook Job, the api-maintenance CronJob): DNS and the
in-cluster services in `deps` (distant-signal.egressRules). Renders nothing
unless distant-signal.egressOn for the component: without egress policies a
Job's egress is not restricted by this chart, and its ingress stays as
before (a Job serves nothing). `hook` (optional) makes it a Helm hook
created before that hook Job (weight -10). `name` (optional) replaces the
default name, <fullname>-<component>. Takes (dict "root" $ "component"
"migrate" "deps" (dict "postgres" true) "hook" "pre-install,pre-upgrade").
`internet` (optional) adds the public internet rule, on the ports of `urls`
(distant-signal.internetPorts), as an api's `internet` and `urls` do.
*/}}
{{- define "distant-signal.jobEgressNetworkPolicy" -}}
{{- $root := .root -}}
{{- if include "distant-signal.egressOn" (dict "root" $root "component" .component) -}}
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: {{ .name | default (printf "%s-%s" (include "distant-signal.fullname" $root) .component) | trunc 63 | trimSuffix "-" }}
  labels:
    {{- include "distant-signal.labels" (dict "root" $root "component" .component) | nindent 4 }}
  {{- with .hook }}
  annotations:
    helm.sh/hook: {{ . }}
    helm.sh/hook-weight: "-10"
    helm.sh/hook-delete-policy: before-hook-creation
  {{- end }}
spec:
  podSelector:
    matchLabels:
      {{- include "distant-signal.selectorLabels" (dict "root" $root "component" .component) | nindent 6 }}
  policyTypes:
    - Egress
  egress:
    {{- include "distant-signal.egressRules" (dict "root" $root "component" .component "deps" .deps "internet" (.internet | default false) "urls" (.urls | default list)) | nindent 4 }}
{{- end -}}
{{- end }}

{{/*
The api-maintenance CronJob's name (its Jobs append "-<minutes>").
*/}}
{{- define "distant-signal.apiMaintenanceFullname" -}}
{{- printf "%s-api-maintenance" (include "distant-signal.fullname" .) | trunc 52 | trimSuffix "-" -}}
{{- end }}

{{/*
The CronJobs running this chart's own binaries, as a PromQL alternation
("a|b"), for the scheduled-job alerts (scheduled-jobs-prometheusrule.yaml).
Empty when none renders. The pgBackRest CronJobs are not in it: they have
their own failure and staleness alerts. Takes root.
*/}}
{{- define "distant-signal.scheduledCronJobNames" -}}
{{- $names := list -}}
{{- if .Values.apiMaintenance.enabled -}}
{{- $names = append $names (include "distant-signal.apiMaintenanceFullname" .) -}}
{{- end -}}
{{- if include "distant-signal.bankHolidaysCronJobOn" . -}}
{{- $names = append $names (include "distant-signal.bankHolidaysFullname" .) -}}
{{- end -}}
{{- $root := . -}}
{{- range $name, $poller := .Values.pollers -}}
{{- if and $poller.enabled (eq ($poller.mode | default "deployment") "cronjob") -}}
{{- $names = append $names (include "distant-signal.cronWorkerFullname" (dict "root" $root "component" (printf "poller-%s" $name))) -}}
{{- end -}}
{{- end -}}
{{- $tfl := .Values.pollers.tfl -}}
{{- if and $tfl.enabled ($tfl.stops).enabled (eq (($tfl.stops).mode | default "deployment") "cronjob") -}}
{{- $names = append $names (include "distant-signal.cronWorkerFullname" (dict "root" $root "component" "poller-tfl-daily")) -}}
{{- end -}}
{{- range $network, $n := .Values.pollerTransitSchedule.networks -}}
{{- if and $n.enabled (eq ($n.timetableMode | default "deployment") "cronjob") -}}
{{- $names = append $names (include "distant-signal.cronWorkerFullname" (dict "root" $root "component" (printf "poller-transit-schedule-%s" $network))) -}}
{{- end -}}
{{- end -}}
{{- if and .Values.scheduleFeed.enabled (eq (.Values.scheduleFeed.reference.mode | default "deployment") "cronjob") -}}
{{- $names = append $names (include "distant-signal.cronWorkerFullname" (dict "root" $root "component" "schedule-reference")) -}}
{{- end -}}
{{- join "|" $names -}}
{{- end }}

{{/*
schedule-reference's mode (scheduleFeed.reference.mode; docs/scheduled-jobs.md):
"deployment" (the `reference` container of the schedulefeed pod) or
"cronjob" (schedule-reference-cronjob.yaml). Fails on anything else, and on
"cronjob" without the ingest-writer, which exports the database rows its
alerts read in that mode. Takes root.
*/}}
{{- define "distant-signal.scheduleReferenceMode" -}}
{{- $mode := include "distant-signal.workloadMode" (dict "what" "scheduleFeed.reference.mode" "mode" .Values.scheduleFeed.reference.mode "cronCapable" true) -}}
{{- if and (eq $mode "cronjob") (not .Values.ingestWriter.enabled) -}}
{{- fail "scheduleFeed.reference.mode: cronjob needs ingestWriter.enabled: the writer exports the database rows its alerts read (docs/scheduled-jobs.md)." -}}
{{- end -}}
{{- $mode -}}
{{- end }}

{{/*
A pod's `priorityClassName: <name>` line (chart README, "Pod priority"),
or nothing. The name is the first non-empty one of "names" (the pod's own
value first, then any value it falls back to, e.g. a CronJob's
cron.priorityClassName, then its workload's), else
global.priorityClassName. All empty (the default) renders nothing: the pod
gets the cluster's default priority, as before these values existed.

The PriorityClass itself is cluster-scoped and is not part of this chart:
the cluster's owner creates it (production: Ranma-Config) before a release
names it, since the API server refuses a pod naming a class that doesn't
exist. Fails on a name that isn't a DNS subdomain, and on the built-in
system-* classes, which are for the cluster's own components and would let
a DS pod preempt them.

Takes dict "root", "what" (the pod's value path, for the error) and
"names" (a list; entries may be empty or nil).
*/}}
{{- define "distant-signal.priorityClassName" -}}
{{- $name := "" -}}
{{- $what := .what -}}
{{- range .names -}}
{{- if and (not $name) . -}}
{{- $name = toString . -}}
{{- end -}}
{{- end -}}
{{- if not $name -}}
{{- $name = toString (.root.Values.global.priorityClassName | default "") -}}
{{- $what = "global.priorityClassName" -}}
{{- end -}}
{{- if $name -}}
{{- if or (gt (len $name) 253) (not (regexMatch "^[a-z0-9]([-a-z0-9]*[a-z0-9])?(\\.[a-z0-9]([-a-z0-9]*[a-z0-9])?)*$" $name)) -}}
{{- fail (printf "%s: %q is not a valid PriorityClass name (a DNS subdomain: lowercase letters, digits, '-' and '.')." $what $name) -}}
{{- end -}}
{{- if hasPrefix "system-" $name -}}
{{- fail (printf "%s: %q is one of the cluster's own system-* classes; name a PriorityClass made for DS instead (chart README, \"Pod priority\")." $what $name) -}}
{{- end -}}
priorityClassName: {{ $name | quote }}
{{- end -}}
{{- end }}

{{/*
A worker run on a schedule instead of as an always-on Deployment
(docs/scheduled-jobs.md): one CronJob with the chart's safe defaults.

  - concurrencyPolicy Forbid, an explicit timeZone, startingDeadlineSeconds;
  - its Job: backoffLimit, activeDeadlineSeconds, ttlSecondsAfterFinished,
    and distant-signal.scheduledJobFailurePolicy;
  - its pod: restartPolicy Never, the component's own pod labels (so the
    component's NetworkPolicies, Redis ACL user and Secrets apply exactly as
    to its Deployment), no probes, ports or scrape annotations (a run is
    gone before Prometheus would scrape it);
  - wait-for-postgres / wait-for-redis init containers when its env has
    DATABASE_URL / REDIS_URL (distant-signal.waitForDependencyContainers).

Takes dict:
  "root"       the chart root;
  "component"  the component label (e.g. "poller-tocs");
  "cron"       the workload's `cron` values (schedule, timeZone, suspend,
               startingDeadlineSeconds, activeDeadlineSeconds, backoffLimit,
               successfulJobsHistoryLimit, failedJobsHistoryLimit,
               ttlSecondsAfterFinished, resources, and optionally
               priorityClassName, which wins over the workload's own and
               then global.priorityClassName: all empty renders none, so
               the pod gets the cluster's default priority; only
               scheduleFeed.reference.cron declares one in values.yaml);
  "image"      the workload's image values;
  "env"        the container's env, a list of {name, value|valueFrom};
  "workload"   the workload's values, for podSecurityContext, nodeSelector,
               tolerations, affinity and priorityClassName;
optionally:
  "name"       the CronJob's name after <fullname>- (default: the
               component), for a component with one CronJob per instance;
  "labels"     extra labels on the CronJob and its pods (e.g. the transit
               network);
  "volumes" and "volumeMounts", the pod's and the container's.
The CronJob is named <fullname>-<name> (52 characters at most, so its
Jobs' names fit).
*/}}
{{- define "distant-signal.cronWorkerSpec" -}}
{{- $root := .root -}}
{{- $cron := .cron -}}
{{- $w := .workload -}}
{{- $component := .component -}}
{{- $what := printf "%s.cron" $component -}}
apiVersion: batch/v1
kind: CronJob
metadata:
  name: {{ include "distant-signal.cronWorkerFullname" (dict "root" $root "component" (.name | default $component)) }}
  labels:
    {{- include "distant-signal.labels" (dict "root" $root "component" $component) | nindent 4 }}
    {{- with .labels }}
    {{- toYaml . | nindent 4 }}
    {{- end }}
spec:
  schedule: {{ required (printf "%s.schedule is required" $what) $cron.schedule | quote }}
  # Explicit, never the node's local zone (chart README, "Scheduled jobs and
  # time zones"; CI checks every CronJob has one).
  timeZone: {{ required (printf "%s.timeZone is required" $what) $cron.timeZone | quote }}
  # One run at a time: a run still going when the next is due skips that
  # one instead of doubling it.
  concurrencyPolicy: Forbid
  suspend: {{ eq (toString $cron.suspend) "true" }}
  startingDeadlineSeconds: {{ int64 (required (printf "%s.startingDeadlineSeconds is required" $what) $cron.startingDeadlineSeconds) }}
  successfulJobsHistoryLimit: {{ int64 $cron.successfulJobsHistoryLimit }}
  failedJobsHistoryLimit: {{ int64 $cron.failedJobsHistoryLimit }}
  jobTemplate:
    metadata:
      labels:
        {{- include "distant-signal.podLabels" (dict "root" $root "component" $component) | nindent 8 }}
        {{- with .labels }}
        {{- toYaml . | nindent 8 }}
        {{- end }}
    spec:
      backoffLimit: {{ int64 $cron.backoffLimit }}
      activeDeadlineSeconds: {{ int64 (required (printf "%s.activeDeadlineSeconds is required" $what) $cron.activeDeadlineSeconds) }}
      ttlSecondsAfterFinished: {{ int64 (required (printf "%s.ttlSecondsAfterFinished is required" $what) $cron.ttlSecondsAfterFinished) }}
      {{- include "distant-signal.scheduledJobFailurePolicy" $component | nindent 6 }}
      template:
        metadata:
          labels:
            {{- include "distant-signal.podLabels" (dict "root" $root "component" $component) | nindent 12 }}
            {{- with .labels }}
            {{- toYaml . | nindent 12 }}
            {{- end }}
        spec:
          serviceAccountName: {{ include "distant-signal.serviceAccountName" $root }}
          automountServiceAccountToken: false
          restartPolicy: Never
          {{- with include "distant-signal.priorityClassName" (dict "root" $root "what" (printf "%s.priorityClassName (or its workload's)" $what) "names" (list $cron.priorityClassName $w.priorityClassName)) }}
          {{- . | nindent 10 }}
          {{- end }}
          {{- with $root.Values.imagePullSecrets }}
          imagePullSecrets:
            {{- toYaml . | nindent 12 }}
          {{- end }}
          securityContext:
            {{- include "distant-signal.podSecurityContext" (dict "override" $w.podSecurityContext) | nindent 12 }}
          {{- with include "distant-signal.waitForDependencyContainers" (dict "root" $root "env" .env) | trim }}
          # A new pod's connects are refused until its NetworkPolicy rules
          # exist; wait here, not in the app (distant-signal.waitForPostgresContainer).
          initContainers:
            {{- . | nindent 12 }}
          {{- end }}
          containers:
            - name: {{ $component }}
              image: {{ include "distant-signal.image" (dict "root" $root "image" .image) | quote }}
              imagePullPolicy: {{ .image.pullPolicy }}
              securityContext:
                {{- include "distant-signal.containerSecurityContext" (dict "readOnlyRootFilesystem" true) | nindent 16 }}
              env:
                {{- toYaml .env | nindent 16 }}
              {{- with .volumeMounts }}
              volumeMounts:
                {{- toYaml . | nindent 16 }}
              {{- end }}
              resources:
                {{- toYaml (required (printf "%s.resources is required" $what) $cron.resources) | nindent 16 }}
          {{- with .volumes }}
          volumes:
            {{- toYaml . | nindent 12 }}
          {{- end }}
          {{- with $w.nodeSelector }}
          nodeSelector:
            {{- toYaml . | nindent 12 }}
          {{- end }}
          {{- with $w.tolerations }}
          tolerations:
            {{- toYaml . | nindent 12 }}
          {{- end }}
          {{- with $w.affinity }}
          affinity:
            {{- toYaml . | nindent 12 }}
          {{- end }}
{{- end }}

{{/*
Init containers that hold a pod's app container back until the network
lets it reach Postgres or Redis. A new pod's first connections are refused
for 2 to 5 seconds while the k3s network-policy controller adds its IP to
the NetworkPolicy rules (docs/specs/postgres-connection-pooling.md §1);
init containers share the pod's IP, so once one of these has connected the
app's first connect goes straight through. redis-cli's PING sends no
credentials (a NOAUTH reply still means the server answered, and exits 0;
a refused or unresolvable connect exits 1). Each loops, bounded by the
Job's activeDeadlineSeconds. Both images run as root with no USER, so
these pin uid/gid 999 (each image's postgres or valkey user) for
runAsNonRoot.

wait-for-postgres waits for a Postgres that can take writes, not just one
that answers: pg_isready first (no login), then, with the app's own URL
and credentials, `SELECT pg_is_in_recovery()` until it is `f`. A Postgres
replaying WAL (after a pgBackRest restore, or a standby) passes pg_isready
and the readiness probe but is read-only, and the migrate hook failed on it
with "cannot execute CREATE TABLE in a read-only transaction" (2 Nov 2026,
docs/postgres-18-upgrade.md "Known traps"). It logs that it is waiting on
recovery every 10 s. pg_is_in_recovery() is EXECUTE for PUBLIC, so any
role that may log in to the database can run it. When the SELECT itself
fails (a wrong password, no CONNECT) 30 times in a row while pg_isready
passes, it gives up waiting and starts the app, which fails with that
error itself instead of hanging until the Job's deadline.

distant-signal.waitForPostgresContainer takes (dict "root" $ "var" <the env
var holding the URL> "env" <the env entries the URL needs, the URL and any
$(VAR) it refers to, as a YAML list string>). The migrate Job and the
CronJobs below use it.
*/}}
{{- define "distant-signal.waitForPostgresContainer" -}}
- name: wait-for-postgres
  image: {{ include "distant-signal.postgresImage" .root | quote }}
  imagePullPolicy: {{ include "distant-signal.postgresImagePullPolicy" .root }}
  command:
    - sh
    - -c
    - |
      {{- printf "url=\"${%s:?}\"" .var | nindent 6 }}
      recovering=0
      failures=0
      while :; do
          if pg_isready --quiet --dbname="${url}"; then
              if said=$(psql --no-psqlrc --no-password --quiet --tuples-only --no-align \
                  --dbname="${url}" --command='SELECT pg_is_in_recovery()' 2>&1); then
                  failures=0
                  if [ "${said}" = f ]; then
                      echo "wait-for-postgres: Postgres is up and out of recovery"
                      exit 0
                  fi
                  if [ $((recovering % 10)) -eq 0 ]; then
                      echo "wait-for-postgres: Postgres is up but still in recovery" \
                          "(read-only WAL replay, e.g. after a restore); waiting"
                  fi
                  recovering=$((recovering + 1))
              else
                  failures=$((failures + 1))
                  echo "wait-for-postgres: Postgres answers but SELECT pg_is_in_recovery()" \
                      "failed (${failures} of 30): ${said}"
                  if [ "${failures}" -ge 30 ]; then
                      echo "wait-for-postgres: starting the app, which reports the error itself"
                      exit 0
                  fi
              fi
          fi
          sleep 1
      done
  env:
    {{- .env | trim | nindent 4 }}
  securityContext:
    # The image's postgres user; its default user is root.
    runAsUser: 999
    runAsGroup: 999
    {{- include "distant-signal.containerSecurityContext" (dict "readOnlyRootFilesystem" true) | nindent 4 }}
  # pg_isready and psql in a shell loop: a 7Mi working set in production
  # with pg_isready alone, and psql exits after each poll.
  resources:
    requests:
      cpu: 10m
      memory: 16Mi
    limits:
      memory: 64Mi
{{- end }}

{{/*
distant-signal.waitForRedisContainer: the same for Redis, with the bundled
Redis's image (redis-cli), whatever redis.enabled says. Takes (dict "root"
$ "env" <the REDIS_URL entry, as a YAML list string>). See distant-signal.waitForPostgresContainer.
*/}}
{{- define "distant-signal.waitForRedisContainer" -}}
- name: wait-for-redis
  image: {{ include "distant-signal.image" (dict "root" .root "image" .root.Values.redis.image) | quote }}
  imagePullPolicy: {{ .root.Values.redis.image.pullPolicy }}
  command:
    - sh
    - -c
    - until redis-cli -u "${REDIS_URL:?}" PING >/dev/null 2>&1; do sleep 1; done
  env:
    {{- .env | trim | nindent 4 }}
  securityContext:
    # The image's valkey user; its default user is root.
    runAsUser: 999
    runAsGroup: 999
    {{- include "distant-signal.containerSecurityContext" (dict "readOnlyRootFilesystem" true) | nindent 4 }}
  resources:
    requests:
      cpu: 10m
      memory: 16Mi
    limits:
      memory: 64Mi
{{- end }}

{{/*
distant-signal.waitForDependencyContainers: the init containers a CronJob
pod needs, from its app container's env (a list of env entries):
wait-for-postgres when it has DATABASE_URL (with PGPASSWORD, which the
bundled database's URL refers to), wait-for-redis when it has REDIS_URL.
Renders nothing for neither. Takes (dict "root" $ "env" <env list>).
*/}}
{{- define "distant-signal.waitForDependencyContainers" -}}
{{- $pg := list -}}
{{- $hasPg := false -}}
{{- $redis := list -}}
{{- range .env -}}
{{- if has .name (list "DATABASE_URL" "PGPASSWORD") -}}
{{- $pg = append $pg . -}}
{{- if eq .name "DATABASE_URL" }}{{ $hasPg = true }}{{ end -}}
{{- else if eq .name "REDIS_URL" -}}
{{- $redis = append $redis . -}}
{{- end -}}
{{- end -}}
{{- if $hasPg }}
{{ include "distant-signal.waitForPostgresContainer" (dict "root" .root "var" "DATABASE_URL" "env" (toYaml $pg)) }}
{{- end }}
{{- if $redis }}
{{ include "distant-signal.waitForRedisContainer" (dict "root" .root "env" (toYaml $redis)) }}
{{- end }}
{{- end }}

{{/*
A scheduled worker's CronJob name. Takes dict "root" and "component".
*/}}
{{- define "distant-signal.cronWorkerFullname" -}}
{{- printf "%s-%s" (include "distant-signal.fullname" .root) .component | trunc 52 | trimSuffix "-" -}}
{{- end }}

{{/*
A workload's `mode`: "deployment" (the default) or "cronjob". Fails on
anything else, and on "cronjob" for a workload whose binary can't yet run
once (its once-mode exit must wait for its writes; docs/scheduled-jobs.md).
Takes dict "what" (the mode value's path, for messages), "mode" and
"cronCapable".
*/}}
{{- define "distant-signal.workloadMode" -}}
{{- $mode := .mode | default "deployment" -}}
{{- if not (has $mode (list "deployment" "cronjob")) -}}
{{- fail (printf "%s must be deployment or cronjob, not %q." .what $mode) -}}
{{- end -}}
{{- if and (eq $mode "cronjob") (not .cronCapable) -}}
{{- fail (printf "%s: cronjob is not supported for this workload yet: its binary must first wait for its writes before a once-mode exit (docs/scheduled-jobs.md). Use mode: deployment." .what) -}}
{{- end -}}
{{- $mode -}}
{{- end }}

{{/*
A long-running poller Deployment's rollout (docs/ingest-rollout.md,
"Pollers"; ds-pollers docs/redeploy-safety.md): "surge" or "recreate".
Fails on anything else. Takes dict "what" (the value's path, for messages)
and "rollout".

  - surge: RollingUpdate, maxSurge 1, maxUnavailable 0, with a readiness
    probe on /healthz. A poller answers that only after its pod's first
    successful cycle (or workerHealth.pollerReadyFallbackSecs after it
    started, ds-pollers' poller-lifecycle), so the old pod keeps polling
    until the new one has delivered data. A new pod that crashes, waits on
    the schema gate or fails every cycle never replaces a working one. The
    overlap costs a duplicate poll, which the writers absorb (the ingest
    streams' observed-time guard and dedup, the incidents upserts and
    their FOR UPDATE inference baseline).
  - recreate: the old pod stops before the new one starts. For the daily
    pollers, whose next cycle may be a day away and whose data heals on the
    next run anyway.
*/}}
{{- define "distant-signal.pollerRollout" -}}
{{- $rollout := toString (.rollout | default "recreate") -}}
{{- if not (has $rollout (list "surge" "recreate")) -}}
{{- fail (printf "%s must be surge or recreate, not %q." .what $rollout) -}}
{{- end -}}
{{- $rollout -}}
{{- end }}

{{/*
A poller Deployment's strategy, at the Deployment spec's indent. Takes the
rollout (distant-signal.pollerRollout).
*/}}
{{- define "distant-signal.pollerStrategy" -}}
strategy:
{{- if eq . "surge" }}
  type: RollingUpdate
  rollingUpdate:
    maxSurge: 1
    maxUnavailable: 0
{{- else }}
  type: Recreate
{{- end }}
{{- end }}

{{/*
The pods a poller in `.Values.pollers` can run at once: 2 while it is a
Deployment with rollout surge (the old pod and the surge pod), else 1. Its
Postgres role's computed CONNECTION LIMIT counts them all
(distant-signal.servicePool). Takes (dict "root" $ "name" <pollers key>).
*/}}
{{- define "distant-signal.pollerPods" -}}
{{- $poller := get .root.Values.pollers .name | default dict -}}
{{- $rollout := include "distant-signal.pollerRollout" (dict "what" (printf "pollers.%s.rollout" .name) "rollout" $poller.rollout) -}}
{{- if and (eq $rollout "surge") (ne (toString ($poller.mode | default "deployment")) "cronjob") -}}
2
{{- else -}}
1
{{- end -}}
{{- end }}

{{/*
workerHealth.pollerReadyFallbackSecs, validated: empty (the binary's own
default, 480 s, poller-lifecycle), or whole seconds from 1 to 540. A surge
rollout whose new pod never succeeds a cycle finishes after this long
instead of waiting for ever (an upstream outage fails the old pod too). It
must stay under the Deployments' progressDeadlineSeconds (600) with room
for the pod's startup, and under DistantSignalIngestRolloutStuck's 10
minutes. Renders the seconds, or nothing when empty. Takes root.
*/}}
{{- define "distant-signal.pollerReadyFallbackSecs" -}}
{{- $raw := .Values.workerHealth.pollerReadyFallbackSecs -}}
{{- $secs := ternary "" (toString $raw) (kindIs "invalid" $raw) -}}
{{- if and $secs (or (not (regexMatch "^[0-9]+$" $secs)) (lt (int $secs) 1) (gt (int $secs) 540)) -}}
{{- fail (printf "workerHealth.pollerReadyFallbackSecs must be whole seconds from 1 to 540 (under the 600 s progressDeadlineSeconds), not %q." $secs) -}}
{{- end -}}
{{- $secs -}}
{{- end }}

{{/*
A surge poller's Postgres role must admit both pods. The computed CONNECTION
LIMIT does (distant-signal.servicePool counts distant-signal.pollerPods); an
explicit postgresql.roles.perService.<role>.connectionLimit below both pods'
pools would refuse the surge pod's connections, so it never becomes Ready
and the rollout waits out the fallback with a failing new pod. Renders
nothing. Takes (dict "root" $ "role" <perService key> "what" <the rollout
value's path>).
*/}}
{{- define "distant-signal.pollerConnectionGuard" -}}
{{- $cfg := get .root.Values.postgresql.roles.perService .role | default dict -}}
{{- $limit := toString (default "" $cfg.connectionLimit) -}}
{{- if and (ne $limit "") (include "distant-signal.perServiceConnects" (dict "root" .root "service" .role)) -}}
{{- $pool := int (include "distant-signal.servicePool" (dict "root" .root "service" .role)) -}}
{{- if lt (int $limit) $pool -}}
{{- fail (printf "postgresql.roles.perService.%s.connectionLimit is %s, but %s is surge: the old and the surge pod together hold up to %d connections. Raise it to at least %d (or leave it empty to compute it), or use rollout: recreate." .role $limit .what $pool (add $pool 1)) -}}
{{- end -}}
{{- end -}}
{{- end }}

{{/*
The failure handling every scheduled Job of this chart's own binaries shares
(docs/scheduled-jobs.md): a Job spec fragment, rendered at the Job spec's
indent. Takes the container's name.

  - podReplacementPolicy Failed: a retry pod starts only once the failed
    one has fully terminated, so two runs of one Job never overlap.
  - Exit 137 (the kernel killed it at its memory limit: OOMKilled) and 3
    (the run refused its input, e.g. a rejected feed) fail the Job at once.
    Neither gets better on a retry; the next scheduled run tries again.
  - A DisruptionTarget pod (evicted, preempted, its node drained) is
    ignored: it doesn't count against backoffLimit.
  - Anything else (1, a transient error; 143, a SIGTERM, which is how the
    host's earlyoom kills) counts against backoffLimit and is retried.
*/}}
{{- define "distant-signal.scheduledJobFailurePolicy" -}}
podReplacementPolicy: Failed
podFailurePolicy:
  rules:
    - action: FailJob
      onExitCodes:
        containerName: {{ . }}
        operator: In
        values: [3, 137]
    - action: Ignore
      onPodConditions:
        - type: DisruptionTarget
{{- end }}

{{/*
Per-component devAuthentik object names. Each takes root. The server
Deployment and the NodePort Service in front of it share ONE name (matching
how api's Deployment and Service already share distant-signal.apiFullname); the
worker Deployment and dedicated Postgres each get their own.
*/}}
{{- define "distant-signal.devAuthentikFullname" -}}
{{- printf "%s-devauthentik" (include "distant-signal.fullname" .) | trunc 63 | trimSuffix "-" }}
{{- end }}

{{- define "distant-signal.devAuthentikWorkerFullname" -}}
{{- printf "%s-devauthentik-worker" (include "distant-signal.fullname" .) | trunc 63 | trimSuffix "-" }}
{{- end }}

{{- define "distant-signal.devAuthentikPostgresFullname" -}}
{{- printf "%s-devauthentik-postgres" (include "distant-signal.fullname" .) | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Resolved Secret name/keys for devAuthentik's own AUTHENTIK_SECRET_KEY and
its dedicated Postgres password. Takes root. Unlike the chart's other
secret pairs there is no existingSecret override -- see values.yaml's
devAuthentik.secretKey comment for why. Always the chart-rendered Secret,
devauthentik-secret.yaml.
*/}}
{{- define "distant-signal.devAuthentikSecretName" -}}
{{- printf "%s-devauthentik" (include "distant-signal.secretName" .) }}
{{- end }}

{{- define "distant-signal.devAuthentikSecretKeySecretKey" -}}
{{- print "authentik-secret-key" }}
{{- end }}

{{- define "distant-signal.devAuthentikPostgresSecretKey" -}}
{{- print "authentik-postgres-password" }}
{{- end }}

{{/*
Fixed, blueprint-provisioned OIDC client id/secret for the local dev IdP --
IDENTICAL literal values to authentik-blueprints/oauth2-client.yaml (the
compose path's blueprint, Task 1) and its byte-for-byte chart copy at
charts/distant-signal/files/devauthentik-blueprints/oauth2-client.yaml (Task 6).
Not secret in any meaningful sense -- known-in-advance, dev-only, committed
to git in both places -- but still routed through secret.yaml's
sso-client-secret entry for clientSecret rather than inlined directly in a
Deployment spec, matching this chart's usual posture for anything named
"secret" even when its value isn't sensitive.
*/}}
{{- define "distant-signal.devAuthentikClientId" -}}
{{- print "distant-signal-dev" }}
{{- end }}

{{- define "distant-signal.devAuthentikClientSecret" -}}
{{- print "distant-signal-dev-local-only-not-a-real-secret" }}
{{- end }}

{{/*
Computed api.sso.* defaults for when devAuthentik.enabled is true and the
corresponding api.sso.* value is left empty. Takes root. Consumed by
api-deployment.yaml's top-of-file local-variable block (Task 11), the only
caller.

redirectUrl/postLoginRedirectUrl assume the developer reaches the frontend
at exactly http://localhost:3000 -- e.g. via
`kubectl port-forward svc/<release>-frontend 3000:3000` -- the SAME fixed
strings docker-compose.authentik.yml's blueprint (Task 1) already commits
the redirect_uris to, since the blueprint's redirect_uris list is a fixed
literal either way. The design doc describes the computed-defaults
MECHANISM for the Helm path but does not spell out these two literal
strings; this plan resolves that gap by reusing the compose path's own
fixed values verbatim, so both deployment paths are interchangeable in a
developer's head -- matching the design's stated intent for the client
id/secret pair.
*/}}
{{- define "distant-signal.devAuthentikIssuerUrl" -}}
{{- printf "http://%s:%d/application/o/distant-signal/" .Values.devAuthentik.hostname (int .Values.devAuthentik.service.port) }}
{{- end }}

{{- define "distant-signal.devAuthentikRedirectUrl" -}}
{{- print "http://localhost:3000/api/auth/callback" }}
{{- end }}

{{- define "distant-signal.devAuthentikPostLoginRedirectUrl" -}}
{{- print "http://localhost:3000/" }}
{{- end }}

{{/*
IP for the api Deployment's hostAliases entry mapping devAuthentik.hostname
straight to devauthentik-service's ClusterIP. Takes root.
devAuthentik.hostAliasIP wins when set; otherwise `lookup`s the live
Service. Returns an empty string (NEVER a wrong value) when neither is
available -- see values.yaml's devAuthentik.hostAliasIP comment for the
from-scratch-install ordering gap this reflects. api-deployment.yaml (Task
11) omits the whole hostAliases entry when this returns empty, rather than
writing an IP of "".
*/}}
{{- define "distant-signal.devAuthentikHostAliasIP" -}}
{{- if .Values.devAuthentik.hostAliasIP -}}
{{- .Values.devAuthentik.hostAliasIP -}}
{{- else -}}
{{- $svc := lookup "v1" "Service" .Release.Namespace (include "distant-signal.devAuthentikFullname" .) -}}
{{- if $svc -}}
{{- $svc.spec.clusterIP -}}
{{- end -}}
{{- end -}}
{{- end }}

{{/*
Per-component scheduleFeed object names. Takes root. scheduleFeed is an
independent, fully opt-in subsystem (like devAuthentik above) that renders
ONE Deployment (an SFTP receiver + this app's own verifier, sharing a PVC --
see schedulefeed-deployment.yaml, Task 8) and its own Secret, so it gets its
own name/secret-name pair following devAuthentikFullname/
devAuthentikSecretName's exact pattern.
*/}}
{{- define "distant-signal.scheduleFeedFullname" -}}
{{- printf "%s-schedulefeed" (include "distant-signal.fullname" .) | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
"true" when SFTPGo runs in its own Deployment
(schedulefeed-sftp-deployment.yaml) rather than as the `sftp` container
of the schedulefeed pod: scheduleFeed.enabled, scheduleFeed.sftp.enabled
and scheduleFeed.sftp.separateDeployment. Empty otherwise. Takes root.
*/}}
{{- define "distant-signal.scheduleFeedSftpSeparate" -}}
{{- $s := .Values.scheduleFeed.sftp -}}
{{- if and .Values.scheduleFeed.enabled $s.enabled $s.separateDeployment -}}
true
{{- end -}}
{{- end }}

{{/*
The SFTP Deployment's name, `<fullname>-schedulefeed-sftp`. Takes root.
*/}}
{{- define "distant-signal.scheduleFeedSftpFullname" -}}
{{- printf "%s-sftp" (include "distant-signal.scheduleFeedFullname" .) | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
The app.kubernetes.io/component of the pod that runs SFTPGo:
`schedulefeed-sftp` with scheduleFeed.sftp.separateDeployment, else
`schedulefeed` (the `sftp` container of the shared pod). The SFTP
Service's selector, its NetworkPolicy and the PodMonitor follow it.
Takes root.
*/}}
{{- define "distant-signal.scheduleFeedSftpComponent" -}}
{{- ternary "schedulefeed-sftp" "schedulefeed" (eq (include "distant-signal.scheduleFeedSftpSeparate" .) "true") -}}
{{- end }}

{{/*
The schedulefeed pod's ServiceAccount: its dedicated one
(scheduleFeed.serviceAccount, `<fullname>-schedulefeed` unless named) when
created or named, else the shared one. Takes root.
*/}}
{{- define "distant-signal.scheduleFeedServiceAccountName" -}}
{{- $sa := .Values.scheduleFeed.serviceAccount | default dict -}}
{{- if $sa.create -}}
{{- default (include "distant-signal.scheduleFeedFullname" .) $sa.name -}}
{{- else if $sa.name -}}
{{- $sa.name -}}
{{- else -}}
{{- include "distant-signal.serviceAccountName" . -}}
{{- end -}}
{{- end }}

{{/*
"true" when the schedulefeed bucket source is on with
scheduleFeed.bucket.auth=workloadIdentity, empty otherwise (key mode, or
the bucket off). Fails on an auth value other than key/workloadIdentity
when the bucket is on. Takes root.
*/}}
{{- define "distant-signal.scheduleFeedBucketWif" -}}
{{- $b := .Values.scheduleFeed.bucket -}}
{{- if $b.enabled -}}
{{- $auth := $b.auth | default "key" | toString -}}
{{- if not (has $auth (list "key" "workloadIdentity")) -}}
{{- fail (printf "scheduleFeed.bucket.auth must be \"key\" or \"workloadIdentity\", got %q" $auth) -}}
{{- end -}}
{{- if eq $auth "workloadIdentity" -}}true{{- end -}}
{{- end -}}
{{- end }}

{{- define "distant-signal.scheduleFeedSecretName" -}}
{{- printf "%s-schedulefeed" (include "distant-signal.secretName" .) }}
{{- end }}

{{/*
Key name for THIS APP's own generated SSH host key within whichever Secret
holds it. Always the chart-rendered scheduleFeedSecretName's Secret UNLESS
an operator overrides the whole Secret by NAME via
scheduleFeed.sftp.existingSecretHostKey (a different Secret object
entirely, not a key-within-this-Secret override like the DTD credential
pair below) -- consuming that override is schedulefeed-deployment.yaml's
job (Task 8), so this helper only names the key, taking no root/dict
argument since the key name itself never varies.
*/}}
{{- define "distant-signal.scheduleFeedHostKeySecretKey" -}}
{{- print "ssh_host_ed25519_key" }}
{{- end }}

{{/*
SFTPGo host-key file paths (comma-separated, for SFTPGO_SFTPD__HOST_KEYS),
one per scheduleFeed.sftp.hostKeys entry under the host-key mount. Takes
root.
*/}}
{{- define "distant-signal.scheduleFeedHostKeyPaths" -}}
{{- $paths := list -}}
{{- range .Values.scheduleFeed.sftp.hostKeys -}}
{{- $paths = append $paths (printf "/srv/sftpgo/host_keys/%s" .) -}}
{{- end -}}
{{- join "," $paths -}}
{{- end }}

{{/*
Resolved Secret name/keys for the DTD account credential (password and/or
public key). Takes root. Same shape as distant-signal.pollerSecretName/
pollerSecretKey above: an operator-supplied scheduleFeed.sftp.existingSecret
wins for BOTH the password and the public key (they always live together in
one Secret, unlike the per-poller map, so no extra "name"/"poller" dict
indirection is needed -- root alone is enough, matching
distant-signal.postgresSecretName's simpler single-value shape instead).
*/}}
{{- define "distant-signal.scheduleFeedDtdPasswordSecretName" -}}
{{- default (include "distant-signal.scheduleFeedSecretName" .) .Values.scheduleFeed.sftp.existingSecret }}
{{- end }}

{{- define "distant-signal.scheduleFeedDtdPasswordSecretKey" -}}
{{- if .Values.scheduleFeed.sftp.existingSecret }}
{{- .Values.scheduleFeed.sftp.existingSecretPasswordKey }}
{{- else }}
{{- print "schedule-sftp-password" }}
{{- end }}
{{- end }}

{{- define "distant-signal.scheduleFeedDtdPublicKeySecretName" -}}
{{- default (include "distant-signal.scheduleFeedSecretName" .) .Values.scheduleFeed.sftp.existingSecret }}
{{- end }}

{{- define "distant-signal.scheduleFeedDtdPublicKeySecretKey" -}}
{{- if .Values.scheduleFeed.sftp.existingSecret }}
{{- .Values.scheduleFeed.sftp.existingSecretPublicKeyKey }}
{{- else }}
{{- print "schedule-sftp-dtd-public-key" }}
{{- end }}
{{- end }}

{{/*
DTD's landing folder, relative to its SFTP account's home directory --
scheduleFeed.sftp.destinationFolder, plus scheduleFeed.sftp.folderPath if
set. Takes root. One single place this path is assembled, consumed by both
schedulefeed-deployment.yaml (the ingest container's WATCH_DIR, which must
resolve to the same absolute path under /data/schedule-feed) and NOTES.txt
(the human-readable connection summary) -- so the two can never drift
apart the way two independently-written printf calls could.
*/}}
{{- define "distant-signal.scheduleFeedDestinationPath" -}}
{{/* toString first: an unquoted numeric-looking value (e.g. folderPath:
2026 for a year-based subfolder) parses as an int in both plain YAML and
`--set`, and Sprig's trimAll requires a real string -- confirmed by
`helm template` erroring on exactly this shape before this guard was
added. */}}
{{- $folder := .Values.scheduleFeed.sftp.destinationFolder | toString | trimAll "/" -}}
{{- $sub := .Values.scheduleFeed.sftp.folderPath | toString | trimAll "/" -}}
{{- if $sub -}}
{{- printf "%s/%s" $folder $sub -}}
{{- else -}}
{{- $folder -}}
{{- end -}}
{{- end }}

{{/*
Cold-archive env for the aggregator (crates/aggregator/src/archive.rs).
Renders NOTHING when archive.enabled is false, so a default install carries
no ARCHIVE_* env and needs no S3 settings. When enabled, fails rendering on
a missing bucket/secret or a table the binary would refuse anyway, and when
nothing would expire archived objects (neither lifecycleConfirmed nor
archive.expiry.enabled). The ARCHIVE_EXPIRY_* env (archive_expiry.rs) is
rendered only with archive.expiry.enabled; the checks here mirror the
binary's (90-day floor, two-segment prefix), which also checks
protectedPrefixes.
*/}}
{{- define "distant-signal.archiveEnv" -}}
{{- if .Values.archive.enabled -}}
{{- $a := .Values.archive -}}
{{- if not $a.s3.bucket -}}
{{- fail "archive.enabled is true but archive.s3.bucket is empty." -}}
{{- end -}}
{{- if not $a.s3.existingSecret -}}
{{- fail "archive.enabled is true but archive.s3.existingSecret is empty. Create a Secret holding the S3 access key pair (keys archive.s3.accessKeyIdKey / archive.s3.secretAccessKeyKey) and name it here." -}}
{{- end -}}
{{- $e := $a.expiry | default dict -}}
{{- if not (or $a.s3.lifecycleConfirmed $e.enabled) -}}
{{- fail "archive.enabled is true but neither archive.s3.lifecycleConfirmed nor archive.expiry.enabled is. The archiver never deletes an object: either configure an S3 lifecycle (expiration) rule on the archive bucket/prefix and set archive.s3.lifecycleConfirmed=true, or enable client-side expiry (archive.expiry.enabled). See docs/cold-archive.md, \"Object expiry\"." -}}
{{- end -}}
{{- if $e.enabled -}}
{{- if lt (int $e.retentionDays) 90 -}}
{{- fail (printf "archive.expiry.retentionDays is %v, below the hard 90-day floor." $e.retentionDays) -}}
{{- end -}}
{{- if lt (int $e.maxDeletesPerRun) 1 -}}
{{- fail "archive.expiry.maxDeletesPerRun must be at least 1 (set archive.expiry.enabled=false instead)." -}}
{{- end -}}
{{- if lt (int $e.intervalSecs) 60 -}}
{{- fail "archive.expiry.intervalSecs must be at least 60." -}}
{{- end -}}
{{- if lt (len (compact (splitList "/" $a.s3.prefix))) 2 -}}
{{- fail (printf "archive.expiry needs archive.s3.prefix to have at least two path segments (e.g. <cluster>/distant-signal-archive), got %q." $a.s3.prefix) -}}
{{- end -}}
{{- end -}}
{{- range $a.tables -}}
{{- if not (has . (list "trains")) -}}
{{- fail (printf "archive.tables entry %q is not archivable. Supported: trains. trust_event_backlog (TRUST licensing safeguard) and LDBWS-derived tables (300-day licence ceiling) are deliberately excluded." .) -}}
{{- end -}}
{{- end -}}
{{- if not (has $a.failurePolicy (list "retain" "delete")) -}}
{{- fail (printf "archive.failurePolicy must be retain or delete, got %q." $a.failurePolicy) -}}
{{- end -}}
- name: ARCHIVE_ENABLED
  value: "true"
- name: ARCHIVE_TABLES
  value: {{ join "," $a.tables | quote }}
- name: ARCHIVE_FAILURE_POLICY
  value: {{ $a.failurePolicy | quote }}
{{- with $a.s3.endpoint }}
- name: ARCHIVE_S3_ENDPOINT
  value: {{ . | quote }}
{{- end }}
- name: ARCHIVE_S3_BUCKET
  value: {{ $a.s3.bucket | quote }}
- name: ARCHIVE_S3_PREFIX
  value: {{ $a.s3.prefix | quote }}
- name: ARCHIVE_S3_REGION
  value: {{ $a.s3.region | quote }}
- name: ARCHIVE_S3_PATH_STYLE
  value: {{ $a.s3.pathStyle | quote }}
- name: ARCHIVE_S3_ALLOW_HTTP
  value: {{ $a.s3.allowHttp | quote }}
- name: ARCHIVE_S3_LIFECYCLE_CONFIRMED
  value: {{ $a.s3.lifecycleConfirmed | toString | quote }}
{{- if $e.enabled }}
- name: ARCHIVE_EXPIRY_ENABLED
  value: "true"
- name: ARCHIVE_EXPIRY_DRY_RUN
  value: {{ $e.dryRun | toString | quote }}
- name: ARCHIVE_EXPIRY_RETENTION_DAYS
  value: {{ int $e.retentionDays | toString | quote }}
- name: ARCHIVE_EXPIRY_INTERVAL_SECS
  value: {{ int $e.intervalSecs | toString | quote }}
- name: ARCHIVE_EXPIRY_MAX_DELETES_PER_RUN
  value: {{ int $e.maxDeletesPerRun | toString | quote }}
{{- with $e.protectedPrefixes }}
- name: ARCHIVE_PROTECTED_PREFIXES
  value: {{ join "," . | quote }}
{{- end }}
{{- end }}
- name: ARCHIVE_S3_ACCESS_KEY_ID
  valueFrom:
    secretKeyRef:
      name: {{ $a.s3.existingSecret }}
      key: {{ $a.s3.accessKeyIdKey }}
- name: ARCHIVE_S3_SECRET_ACCESS_KEY
  valueFrom:
    secretKeyRef:
      name: {{ $a.s3.existingSecret }}
      key: {{ $a.s3.secretAccessKeyKey }}
{{- end -}}
{{- end }}

{{/*
Background-worker health (SVC-08/INF-9, INF-5): the `health` container port,
the HEALTH_BIND_URL/PROGRESS_STALL_SECS env vars are written out literally
in each template (scripts/check-config-defaults-chart.py checks the rendered env),
and the probes come from here. Every worker serves both paths on
`port` (crates/health-http::spawn_worker):
  /livez   -- 503 only once one loop iteration has run longer than
              PROGRESS_STALL_SECS (idle time between iterations never counts);
              200 while the worker is still retrying its initial connection,
              so a liveness restart never adds CrashLoopBackOff delay.
  /healthz -- additionally 503 until the initial Postgres/Redis connection is
              up; used as the readiness probe by the DB-backed workers.
Usage:
  include "distant-signal.workerHealthProbes" (dict "root" $root "port" 8090 "readiness" true)
*/}}
{{- define "distant-signal.workerHealthProbes" -}}
{{- $h := .root.Values.workerHealth -}}
{{- if .readiness }}
readinessProbe:
  httpGet:
    path: /healthz
    port: {{ .port }}
  periodSeconds: {{ $h.readiness.periodSeconds }}
  timeoutSeconds: {{ $h.readiness.timeoutSeconds }}
  failureThreshold: {{ $h.readiness.failureThreshold }}
{{- end }}
livenessProbe:
  httpGet:
    path: /livez
    port: {{ .port }}
  initialDelaySeconds: {{ $h.liveness.initialDelaySeconds }}
  periodSeconds: {{ $h.liveness.periodSeconds }}
  timeoutSeconds: {{ $h.liveness.timeoutSeconds }}
  failureThreshold: {{ $h.liveness.failureThreshold }}
{{- end }}

{{/*
`revisionHistoryLimit` for every Deployment and StatefulSet (values.yaml's
top-level revisionHistoryLimit). Takes the root context. Every
Deployment and StatefulSet template must set it; check-pod-labels-chart.py
fails CI otherwise.
*/}}
{{- define "distant-signal.revisionHistoryLimit" -}}
{{- $n := .Values.revisionHistoryLimit -}}
{{- if or (not (or (kindIs "float64" $n) (kindIs "int64" $n) (kindIs "int" $n))) (lt (float64 $n) 0.0) (ne (float64 $n) (float64 (int64 $n))) -}}
{{- fail (printf "revisionHistoryLimit must be a whole number >= 0, got %v" $n) -}}
{{- end -}}
{{- int64 $n -}}
{{- end }}

{{/*
One probe body for the bundled Postgres or Redis (postgresql.probes.* and
redis.probes.*). `type: tcpSocket` (the default) connects to the named
container `port`; it runs in the kubelet, so no process is forked in the
container. `type: exec` runs `command` (pg_isready, redis-cli ping), which
forks a process through containerd and the shim on every period. `name` is
the values path, for the error message.
Usage:
  include "distant-signal.dataStoreProbe" (dict "name" "postgresql.probes.readiness" "probe" $p "port" "postgres" "command" (list ...))
*/}}
{{- define "distant-signal.dataStoreProbe" -}}
{{- $p := .probe -}}
{{- if eq (toString $p.type) "tcpSocket" }}
tcpSocket:
  port: {{ .port }}
{{- else if eq (toString $p.type) "exec" }}
exec:
  command:
    {{- toYaml .command | nindent 4 }}
{{- else }}
{{- fail (printf "%s.type is %q; it must be tcpSocket or exec." .name (toString $p.type)) }}
{{- end }}
periodSeconds: {{ int64 $p.periodSeconds }}
timeoutSeconds: {{ int64 $p.timeoutSeconds }}
failureThreshold: {{ int64 $p.failureThreshold }}
{{- end }}

{{/*
One NetworkPolicyPeer selecting the tunnel connector pods
(networkPolicy.tunnel: namespace, plus podLabels when non-empty). Takes
root; renders a single `- namespaceSelector: ...` list item.
*/}}
{{- define "distant-signal.tunnelPeer" -}}
{{- $t := .Values.networkPolicy.tunnel -}}
- namespaceSelector:
    matchLabels:
      kubernetes.io/metadata.name: {{ $t.namespace | quote }}
  {{- with $t.podLabels }}
  podSelector:
    matchLabels:
      {{- toYaml . | nindent 6 }}
  {{- end }}
{{- end }}

{{/*
The public-internet NetworkPolicyEgressRule: 0.0.0.0/0 and ::/0, each minus
networkPolicy.egress.privateCidrs(V6) and the matching-family entries of
networkPolicy.egress.extraDeniedCidrs (an entry containing ":" is IPv6).
extraDeniedCidrs is where an operator names the node's own public
address(es): privateCidrs only covers the reserved ranges, so without it a
pod could reach the API server, the kubelet and any host-published port
through the node's public IP. `ports` (TCP) limits the rule; empty allows
every port. Takes (dict "root" $root "ports" (list 443)); renders one
`- to: ...` list item.
*/}}
{{- define "distant-signal.internetEgressRule" -}}
{{- $eg := .root.Values.networkPolicy.egress -}}
{{- $v4 := list -}}
{{- $v6 := list -}}
{{- range ($eg.extraDeniedCidrs | default list) -}}
{{- if not (regexMatch "^[0-9a-fA-F.:]+/[0-9]{1,3}$" .) -}}
{{- fail (printf "networkPolicy.egress.extraDeniedCidrs: %q is not a CIDR. Write a single address as a /32 (IPv4) or /128 (IPv6)." .) -}}
{{- end -}}
{{- if contains ":" . -}}
{{- $v6 = append $v6 . -}}
{{- else -}}
{{- $v4 = append $v4 . -}}
{{- end -}}
{{- end -}}
{{- $except4 := concat ($eg.privateCidrs | default list) $v4 -}}
{{- $except6 := concat ($eg.privateCidrsV6 | default list) $v6 -}}
- to:
    - ipBlock:
        cidr: 0.0.0.0/0
        {{- with $except4 }}
        except:
          {{- toYaml . | nindent 10 }}
        {{- end }}
    - ipBlock:
        cidr: "::/0"
        {{- with $except6 }}
        except:
          {{- toYaml . | nindent 10 }}
        {{- end }}
  {{- with .ports }}
  ports:
    {{- range . }}
    - protocol: TCP
      port: {{ . }}
    {{- end }}
  {{- end }}
{{- end }}

{{/*
The TCP port a URL connects to: its explicit port, else 443 for https, 80
for http and 21 for ftp (whose passive data connections go to ports the
server picks, so an ftp:// upstream needs the component's internetPorts
empty when networkPolicy.egress.internetPorts is set), else nothing. Takes
the URL string.
*/}}
{{- define "distant-signal.urlPort" -}}
{{- if contains "://" . -}}
{{- $u := urlParse . -}}
{{- $m := regexFind ":[0-9]+$" $u.host -}}
{{- if $m -}}
{{- trimPrefix ":" $m -}}
{{- else if eq $u.scheme "https" -}}
443
{{- else if eq $u.scheme "http" -}}
80
{{- else if eq $u.scheme "ftp" -}}
21
{{- end -}}
{{- end -}}
{{- end }}

{{/*
The TCP ports of the public-internet rule for one component, as a JSON list
of ints, or [] for every port: networkPolicy.components.<component>.internetPorts
if set, else networkPolicy.egress.internetPorts. A non-empty list also gets
the ports the component's own upstreams need: `urls` (distant-signal.urlPort),
`brokers` (a Kafka bootstrap list, host:port,...; 9092 when a port is
missing) and `ports`. Takes the egressRules dict.
*/}}
{{- define "distant-signal.internetPorts" -}}
{{- $cs := include "distant-signal.npComponent" . | fromYaml -}}
{{- $base := .root.Values.networkPolicy.egress.internetPorts | default list -}}
{{- if hasKey $cs "internetPorts" -}}
{{- $base = get $cs "internetPorts" | default list -}}
{{- end -}}
{{- $out := list -}}
{{- if $base -}}
{{- range $base -}}
{{- $out = append $out (int .) -}}
{{- end -}}
{{- range (.urls | default list) -}}
{{- with include "distant-signal.urlPort" (toString .) -}}
{{- $out = append $out (int .) -}}
{{- end -}}
{{- end -}}
{{- range (splitList "," (.brokers | default "" | toString)) -}}
{{- $b := trim . -}}
{{- if $b -}}
{{- $m := regexFind ":[0-9]+$" $b -}}
{{- $out = append $out (ternary (int (trimPrefix ":" $m)) 9092 (ne $m "")) -}}
{{- end -}}
{{- end -}}
{{- range (.ports | default list) -}}
{{- $out = append $out (int .) -}}
{{- end -}}
{{- end -}}
{{- $out | uniq | toJson -}}
{{- end }}

{{/*
Per-component NetworkPolicy settings: networkPolicy.components.<component>,
keyed by the app.kubernetes.io/component label (api, postgres,
poller-ldbws, ...), or an empty dict. Fails on a key naming no component
this chart can render, so a typo cannot silently drop a rule. Takes
(dict "root" $root "component" "api"); returns YAML (use fromYaml).
*/}}
{{- define "distant-signal.npComponent" -}}
{{- $root := .root -}}
{{- $all := $root.Values.networkPolicy.components | default dict -}}
{{- $known := list "api" "frontend" "aggregator" "enricher" "notifier" "postgres" "redis" "schedulefeed" "schedulefeed-sftp" "trust-consumer" "trust-backlog-consumer" "full-coverage-consumer" "movement-relay" "darwin-relay" "poller-irish-rail-gtfs" "poller-irish-rail-live" "poller-nir-stations" "poller-transit-schedule" "postgres-roles" "migrate" "api-maintenance" "bank-holidays" "ingest-writer" -}}
{{- range $name, $_ := $root.Values.pollers -}}
{{- $known = append $known (printf "poller-%s" $name) -}}
{{- end -}}
{{- range $name, $_ := $all -}}
{{- if not (has $name $known) -}}
{{- fail (printf "networkPolicy.components.%s: no such component. Keys are app.kubernetes.io/component labels: %s." $name (join ", " $known)) -}}
{{- end -}}
{{- end -}}
{{- get $all .component | default dict | toYaml -}}
{{- end }}

{{/*
"true" when the component gets an egress policy: networkPolicy.egress.enabled
and not networkPolicy.components.<component>.egress: false. Takes
(dict "root" $root "component" "api").
*/}}
{{- define "distant-signal.egressOn" -}}
{{- $cs := include "distant-signal.npComponent" . | fromYaml -}}
{{- if and .root.Values.networkPolicy.egress.enabled (ne (toString (get $cs "egress")) "false") -}}
true
{{- end -}}
{{- end }}

{{/*
The NetworkPolicyPeer list every egress DNS rule (UDP/TCP 53) is limited to,
so no policy allows port 53 to any address (IAC-44). networkPolicy.egress.dnsPeers,
when set, replaces it wholesale (NodeLocal DNSCache: an ipBlock for its link-local
address). Otherwise one peer, namespaceSelector and podSelector in the same
entry so they are ANDed: the pods labelled networkPolicy.egress.dns.podLabels
(k8s-app: kube-dns) in the namespace networkPolicy.egress.dns.namespace
(kube-system). Takes root; renders a YAML list.
*/}}
{{- define "distant-signal.dnsPeers" -}}
{{- $eg := .Values.networkPolicy.egress -}}
{{- if $eg.dnsPeers -}}
{{- toYaml $eg.dnsPeers -}}
{{- else -}}
{{- $ns := required "networkPolicy.egress.dns.namespace must not be empty (or set networkPolicy.egress.dnsPeers)" $eg.dns.namespace -}}
{{- $labels := required "networkPolicy.egress.dns.podLabels must not be empty (or set networkPolicy.egress.dnsPeers)" $eg.dns.podLabels -}}
- namespaceSelector:
    matchLabels:
      kubernetes.io/metadata.name: {{ $ns | quote }}
  podSelector:
    matchLabels:
      {{- toYaml $labels | nindent 6 }}
{{- end -}}
{{- end }}

{{/*
The NetworkPolicyEgressRule list for one component (render under
`egress:`): DNS (port 53, to distant-signal.dnsPeers); the in-cluster services in `deps` (api, redis, postgres;
api and idp also admit the bundled dev IdP when devAuthentik.enabled); the
public internet (distant-signal.internetEgressRule, on the ports from
distant-signal.internetPorts, which reads `urls`, `brokers` and `ports`)
when `internet` is true, unless networkPolicy.components.<component>.internet
overrides it; then
networkPolicy.egress.extraRules and networkPolicy.components.<component>.extraEgress.
Takes (dict "root" $root "component" "api" "deps" (dict "postgres" true)
"internet" true).
*/}}
{{- define "distant-signal.egressRules" -}}
{{- $root := .root -}}
{{- $np := $root.Values.networkPolicy -}}
{{- $deps := .deps | default dict -}}
{{- $cs := include "distant-signal.npComponent" . | fromYaml -}}
{{- $internet := .internet -}}
{{- if hasKey $cs "internet" -}}
{{- $internet = get $cs "internet" -}}
{{- end -}}
- ports:
    - protocol: UDP
      port: 53
    - protocol: TCP
      port: 53
  to:
    {{- include "distant-signal.dnsPeers" $root | nindent 4 }}
{{- if $deps.api }}
- to:
    - podSelector:
        matchLabels:
          {{- include "distant-signal.selectorLabels" (dict "root" $root "component" "api") | nindent 10 }}
  ports:
    - protocol: TCP
      port: {{ $root.Values.api.service.port }}
{{- end }}
{{- if and (or $deps.api $deps.idp) $root.Values.devAuthentik.enabled }}
# The bundled dev IdP serves the OAuth token, discovery and JWKS endpoints.
- to:
    - podSelector:
        matchLabels:
          {{- include "distant-signal.selectorLabels" (dict "root" $root "component" "devauthentik-server") | nindent 10 }}
  ports:
    - protocol: TCP
      port: 9000
{{- end }}
{{- if and $deps.redis $root.Values.redis.enabled }}
- to:
    - podSelector:
        matchLabels:
          {{- include "distant-signal.selectorLabels" (dict "root" $root "component" "redis") | nindent 10 }}
  ports:
    - protocol: TCP
      port: {{ $root.Values.redis.service.port }}
{{- end }}
{{- if and $deps.postgres $root.Values.postgresql.enabled }}
- to:
    - podSelector:
        matchLabels:
          {{- include "distant-signal.selectorLabels" (dict "root" $root "component" "postgres") | nindent 10 }}
  ports:
    - protocol: TCP
      port: {{ $root.Values.postgresql.service.port }}
{{- end }}
{{- if $internet }}
{{ include "distant-signal.internetEgressRule" (dict "root" $root "ports" (include "distant-signal.internetPorts" . | fromJsonArray)) }}
{{- end }}
{{- with $np.egress.extraRules }}
{{ toYaml . }}
{{- end }}
{{- with get $cs "extraEgress" }}
{{ toYaml . }}
{{- end }}
{{- end }}

{{/*
networkPolicy.components.<component>.extraIngress as NetworkPolicyIngressRule
list items, or nothing. Takes (dict "root" $root "component" "postgres").
*/}}
{{- define "distant-signal.extraIngress" -}}
{{- $cs := include "distant-signal.npComponent" . | fromYaml -}}
{{- with get $cs "extraIngress" -}}
{{- toYaml . -}}
{{- end -}}
{{- end }}

{{/*
`egress:` plus distant-signal.egressRules for one of the inline policies in
networkpolicy.yaml (api, frontend, postgres, redis, schedulefeed), or
nothing when distant-signal.egressOn is false. Same arguments as
egressRules.
*/}}
{{- define "distant-signal.egressSection" -}}
{{- if include "distant-signal.egressOn" . -}}
egress:
  {{- include "distant-signal.egressRules" . | nindent 2 }}
{{- end -}}
{{- end }}

{{/*
The ingress rule for a workload's health (kubelet probe) ports, per
networkPolicy.healthIngress: from any source (the default), from
healthIngress.from when set, or nothing at all when healthIngress.enabled
is false. Takes (dict "root" $root "ports" (list 8090)); renders one list
item or nothing.
*/}}
{{- define "distant-signal.healthIngressRule" -}}
{{- $h := .root.Values.networkPolicy.healthIngress | default dict -}}
{{- if ne (toString $h.enabled) "false" -}}
- ports:
    {{- range .ports }}
    - protocol: TCP
      port: {{ . }}
    {{- end }}
  {{- with $h.from }}
  from:
    {{- toYaml . | nindent 4 }}
  {{- end }}
{{- end -}}
{{- end }}

{{/*
NetworkPolicy for one background worker (INF-10). Ingress: the worker's
/metrics port from networkPolicy.monitoringNamespace (when metrics.enabled),
and its health port(s) per networkPolicy.healthIngress (by default from
anywhere, because kubelet probes come from the node, which no pod or
namespace selector can name: INF-9's side note). A
worker serves nothing else, so everything else is denied.

Egress (only when networkPolicy.egress.enabled and `egress` is given): DNS,
the in-cluster services the worker actually calls (flags below), the public
internet minus networkPolicy.egress.privateCidrs(V6) and extraDeniedCidrs
(distant-signal.internetEgressRule; RDM/Irish Rail feeds,
Kafka brokers, the OAuth token endpoint, Web Push services), and
networkPolicy.egress.extraRules.
Usage:
  include "distant-signal.workerNetworkPolicy" (dict
    "root" $root "component" "trust-consumer"
    "metricsPort" 9095 "healthPorts" (list 8081)
    "egress" (dict "api" true "redis" true "postgres" false))
*/}}
{{- define "distant-signal.workerNetworkPolicy" -}}
{{- $root := .root -}}
{{- $np := $root.Values.networkPolicy -}}
{{- $egressOn := and .egress (include "distant-signal.egressOn" (dict "root" $root "component" .component)) -}}
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: {{ printf "%s-%s" (include "distant-signal.fullname" $root) .component | trunc 63 | trimSuffix "-" }}
  labels:
    {{- include "distant-signal.labels" (dict "root" $root "component" .component) | nindent 4 }}
spec:
  podSelector:
    matchLabels:
      {{- include "distant-signal.selectorLabels" (dict "root" $root "component" .component) | nindent 6 }}
  policyTypes:
    - Ingress
    {{- if $egressOn }}
    - Egress
    {{- end }}
  ingress:
    {{- if $root.Values.metrics.enabled }}
    - from:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: {{ $np.monitoringNamespace | quote }}
      ports:
        - protocol: TCP
          port: {{ .metricsPort }}
    {{- end }}
    {{- include "distant-signal.healthIngressRule" (dict "root" $root "ports" .healthPorts) | nindent 4 }}
    {{- with include "distant-signal.extraIngress" (dict "root" $root "component" .component) }}
    {{- . | nindent 4 }}
    {{- end }}
  {{- if $egressOn }}
  egress:
    {{- include "distant-signal.egressRules" (dict "root" $root "component" .component "deps" .egress "internet" (ternary .internet true (hasKey . "internet")) "urls" .urls "brokers" .brokers "ports" .ports) | nindent 4 }}
  {{- end }}
{{- end }}

{{/*
The storage request for the chart-rendered Redis PVC (DQ15). Normally
redis.persistence.size. But a PVC's size can only grow, and only on a
StorageClass with allowVolumeExpansion: an upgrade that changes the request
on any other class (k3s local-path, for one) fails outright. So when the PVC
already exists and its StorageClass cannot expand (or cannot be read), keep
the PVC's current request. NOTES.txt warns when that happens.

`lookup` only sees the cluster during a real install/upgrade (helm CLI or
Flux's helm-controller). `helm template`, `--dry-run` and Argo CD get
nothing back and render redis.persistence.size as-is -- pin the size (or use
existingClaim) there, as values.yaml's upgrade note says.
*/}}
{{- define "distant-signal.redisPvcSize" -}}
{{- $size := .Values.redis.persistence.size | toString -}}
{{- $existing := lookup "v1" "PersistentVolumeClaim" .Release.Namespace (include "distant-signal.redisFullname" .) -}}
{{- if $existing -}}
{{- $current := dig "spec" "resources" "requests" "storage" "" $existing | toString -}}
{{- if and $current (ne $current $size) -}}
{{- $expandable := false -}}
{{- $class := dig "spec" "storageClassName" "" $existing -}}
{{- if $class -}}
{{- $sc := lookup "storage.k8s.io/v1" "StorageClass" "" $class -}}
{{- $expandable = dig "allowVolumeExpansion" false $sc -}}
{{- end -}}
{{- if not $expandable -}}
{{- $size = $current -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- $size -}}
{{- end }}

{{/*
The movement-events consumer groups movement-relay creates at the start of a
fresh stream (MOVEMENT_CONSUMER_GROUPS): every consumer reads the stream
since Deploy C removed the consumers' direct-Kafka backend (PL-15a).
Takes root.
*/}}
{{- define "distant-signal.movementConsumerGroups" -}}
{{- print "trust-consumer,full-coverage-consumer,trust-event-backlog" -}}
{{- end }}

{{/*
trustConsumer.movementFeed / fullCoverageConsumer.movementFeed were removed
in Deploy C (PL-15a, R-101): both consumers only read movement-relay's
movement-events stream. A leftover `redis-stream` is harmless and ignored;
anything else (in practice `kafka`) fails the render rather than being
silently ignored, so an install that still expects a direct Kafka consumer
finds out. Takes (dict "name" <values key> "value" <its value or nil>).
*/}}
{{- define "distant-signal.removedMovementFeedGuard" -}}
{{- $value := toString (default "redis-stream" .value) -}}
{{- if ne $value "redis-stream" -}}
{{- fail (printf "%s.movementFeed=%s is no longer supported: the consumers' direct Kafka backend was removed (Deploy C, PL-15a). movement-relay is the only Kafka client and every consumer reads its movement-events stream. Remove %s.movementFeed from your values." .name $value .name) -}}
{{- end -}}
{{- end }}

{{/*
movementRelay.deadLetterMaxAgeSecs, refused outside 3600..86400: the TRUST
1-day retention safeguard caps it at 24 hours. Takes root.
*/}}
{{- define "distant-signal.deadLetterMaxAgeSecs" -}}
{{- $age := int64 .Values.movementRelay.deadLetterMaxAgeSecs -}}
{{- if gt $age 86400 -}}
{{- fail "movementRelay.deadLetterMaxAgeSecs must be at most 86400 (24h, the TRUST 1-day retention safeguard)" -}}
{{- end -}}
{{- if lt $age 3600 -}}
{{- fail "movementRelay.deadLetterMaxAgeSecs must be at least 3600" -}}
{{- end -}}
{{- $age -}}
{{- end }}

{{/*
distant-signal.mergeEnv: a container's env list, the chart's own entries
merged with the operator's extraEnv by name. An extraEnv entry REPLACES the
chart entry of the same name, in the chart entry's place; extraEnv names
the chart does not set follow, in extraEnv order. Within extraEnv the last
entry of a name wins. Every name is rendered once: env is merged by name,
so server-side apply rejects a list that repeats one.

Args: dict "env" (the chart's entries, as rendered YAML text: an `include`
of the container's own env define) and "extra" (the extraEnv list).

The chart's entries the operator does not replace are copied as text,
comments included, so they render exactly as before. The text is cut into
one piece per list item (the lines at the first item's indent that start
with "- "; comment and blank lines go with the item after them) and paired
with the names parsed from the same text. extraEnv entries render with
toYaml, as they always have.
*/}}
{{- define "distant-signal.mergeEnv" -}}
{{- $extra := .extra | default list -}}
{{- $override := dict -}}
{{- range $entry := $extra -}}
{{- if not (and (kindIs "map" $entry) (get $entry "name")) -}}
{{- fail (printf "every extraEnv entry needs a name, got: %s" (toJson $entry)) -}}
{{- end -}}
{{- $_ := set $override $entry.name $entry -}}
{{- end -}}
{{- $text := default "" .env -}}
{{- $names := list -}}
{{- range $entry := fromYamlArray $text -}}
{{- if not (and (kindIs "map" $entry) (get $entry "name")) -}}
{{- fail (printf "distant-signal.mergeEnv: the chart's env is not a list of named entries: %s" (toJson $entry)) -}}
{{- end -}}
{{- $names = append $names $entry.name -}}
{{- end -}}
{{- $chunks := list -}}
{{- $current := list -}}
{{- $pending := list -}}
{{- $indent := -1 -}}
{{- range $line := splitList "\n" $text -}}
{{- $body := trim $line -}}
{{- $at := len (regexFind "^ *" $line) -}}
{{- if or (eq $body "") (hasPrefix "#" $body) -}}
{{- $pending = append $pending $line -}}
{{- else if and (hasPrefix "- " $body) (or (eq $indent -1) (eq $at $indent)) -}}
{{- if $current -}}
{{- $chunks = append $chunks $current -}}
{{- end -}}
{{- $current = append $pending $line -}}
{{- $pending = list -}}
{{- $indent = $at -}}
{{- else -}}
{{- $current = concat $current $pending (list $line) -}}
{{- $pending = list -}}
{{- end -}}
{{- end -}}
{{- if $current -}}
{{- $chunks = append $chunks $current -}}
{{- end -}}
{{- if ne (len $chunks) (len $names) -}}
{{- fail (printf "distant-signal.mergeEnv: cut the chart's env into %d items but parsed %d" (len $chunks) (len $names)) -}}
{{- end -}}
{{- $margin := repeat (max $indent 0 | int) " " -}}
{{- $out := list -}}
{{- $seen := dict -}}
{{- range $i, $chunk := $chunks -}}
{{- $name := index $names $i -}}
{{- if not (hasKey $seen $name) -}}
{{- if hasKey $override $name -}}
{{- $out = append $out (toYaml (list (get $override $name))) -}}
{{- else -}}
{{- $lines := list -}}
{{- range $line := $chunk -}}
{{- $lines = append $lines (trimPrefix $margin $line) -}}
{{- end -}}
{{- $out = append $out (join "\n" $lines) -}}
{{- end -}}
{{- $_ := set $seen $name true -}}
{{- end -}}
{{- end -}}
{{- range $entry := $extra -}}
{{- if not (hasKey $seen $entry.name) -}}
{{- $out = append $out (toYaml (list (get $override $entry.name))) -}}
{{- $_ := set $seen $entry.name true -}}
{{- end -}}
{{- end -}}
{{- join "\n" $out -}}
{{- end }}

{{/*
distant-signal.scheduleFeedValidateBucket: refuse bad scheduleFeed.bucket
values (and the two source settings) at render time, so a typo can't reach
schedule-ingest. Called from schedulefeed-deployment.yaml only when
scheduleFeed.bucket.enabled. Each message names the key.
*/}}
{{- define "distant-signal.scheduleFeedValidateBucket" -}}
{{- $sf := .Values.scheduleFeed -}}
{{- $b := $sf.bucket -}}
{{- $bucketName := "^[a-z0-9][a-z0-9_-]{1,61}[a-z0-9]$" -}}
{{- if ne ($b.provider | default "" | toString) "gcs" -}}
{{- fail (printf "scheduleFeed.bucket.provider must be \"gcs\" (the only provider implemented), got %q" ($b.provider | default "" | toString)) -}}
{{- end -}}
{{- if not (regexMatch $bucketName ($b.name | default "" | toString)) -}}
{{- fail (printf "scheduleFeed.bucket.name must be a GCS bucket name (3-63 characters of a-z, 0-9, - and _, starting and ending with a letter or digit, no dots), got %q" ($b.name | default "" | toString)) -}}
{{- end -}}
{{- $dnsName := "^[a-z0-9]([-a-z0-9]*[a-z0-9])?(\\.[a-z0-9]([-a-z0-9]*[a-z0-9])?)*$" -}}
{{- $secret := $b.existingSecret | default "" | toString -}}
{{- $wi := $b.workloadIdentity | default dict -}}
{{- $cm := $wi.credentialConfigMap | default "" | toString -}}
{{- if include "distant-signal.scheduleFeedBucketWif" . -}}
{{- /* Keyless: the projected token, the external_account config from a
ConfigMap, a dedicated ServiceAccount, and no key anywhere. */ -}}
{{- if or $secret (ne ($b.serviceAccountKey | default "service-account.json" | toString) "service-account.json") -}}
{{- fail "scheduleFeed.bucket.auth=workloadIdentity is keyless: unset scheduleFeed.bucket.existingSecret and scheduleFeed.bucket.serviceAccountKey (key mode only)" -}}
{{- end -}}
{{- if not (and (regexMatch $dnsName $cm) (le (len $cm) 253)) -}}
{{- fail (printf "scheduleFeed.bucket.auth=workloadIdentity needs scheduleFeed.bucket.workloadIdentity.credentialConfigMap: the pre-existing ConfigMap holding the external_account credential configuration, got %q" $cm) -}}
{{- end -}}
{{- if not (regexMatch "^[-._a-zA-Z0-9]+$" ($wi.credentialConfigKey | default "" | toString)) -}}
{{- fail (printf "scheduleFeed.bucket.workloadIdentity.credentialConfigKey must be a ConfigMap key (letters, digits, -, _ and .), got %q" ($wi.credentialConfigKey | default "" | toString)) -}}
{{- end -}}
{{- if not ($wi.audience | default "" | toString) -}}
{{- fail "scheduleFeed.bucket.auth=workloadIdentity needs scheduleFeed.bucket.workloadIdentity.audience: the audience the Google workload identity pool provider allows" -}}
{{- end -}}
{{- $sa := $sf.serviceAccount | default dict -}}
{{- if or (not (or $sa.create $sa.name)) (eq (include "distant-signal.scheduleFeedServiceAccountName" .) (include "distant-signal.serviceAccountName" .)) -}}
{{- fail (printf "scheduleFeed.bucket.auth=workloadIdentity needs a dedicated ServiceAccount: set scheduleFeed.serviceAccount.create=true (or scheduleFeed.serviceAccount.name to an existing account other than the shared %q). Google trusts the subject system:serviceaccount:<namespace>:<that name>; on the shared account every pod in the release could read the bucket." (include "distant-signal.serviceAccountName" .)) -}}
{{- end -}}
{{- else -}}
{{- if not (and (regexMatch $dnsName $secret) (le (len $secret) 253)) -}}
{{- fail (printf "scheduleFeed.bucket.existingSecret must name the pre-existing Secret holding the reader's service-account key (sealed in deploy config; never put the key in values), got %q" $secret) -}}
{{- end -}}
{{- if not (regexMatch "^[-._a-zA-Z0-9]+$" ($b.serviceAccountKey | default "" | toString)) -}}
{{- fail (printf "scheduleFeed.bucket.serviceAccountKey must be a Secret key (letters, digits, -, _ and .), got %q" ($b.serviceAccountKey | default "" | toString)) -}}
{{- end -}}
{{- if $cm -}}
{{- fail "scheduleFeed.bucket.workloadIdentity.credentialConfigMap is set but scheduleFeed.bucket.auth is key: set auth=workloadIdentity (and unset existingSecret), or unset credentialConfigMap" -}}
{{- end -}}
{{- end -}}
{{- $keys := $b.expectedKeys | default list -}}
{{- if not (and (kindIs "slice" $keys) $keys) -}}
{{- fail "scheduleFeed.bucket.expectedKeys must list at least one object name (glob) to download" -}}
{{- end -}}
{{- range $keys -}}
{{- $k := . | default "" | toString -}}
{{- if or (eq $k "") (contains "/" $k) (contains "," $k) (gt (len $k) 1024) -}}
{{- fail (printf "scheduleFeed.bucket.expectedKeys: %q must be a non-empty name at the bucket root (no / or ,) of at most 1024 bytes" $k) -}}
{{- end -}}
{{- end -}}
{{- $ignored := $b.ignoredKeys | default list -}}
{{- if not (kindIs "slice" $ignored) -}}
{{- fail "scheduleFeed.bucket.ignoredKeys must be a list of object names (globs), or []" -}}
{{- end -}}
{{- range $ignored -}}
{{- $k := . | default "" | toString -}}
{{- if or (eq $k "") (contains "/" $k) (contains "\\" $k) (contains "," $k) (hasPrefix "." $k) (eq (trimAll "*" $k) "") (gt (len $k) 1024) -}}
{{- fail (printf "scheduleFeed.bucket.ignoredKeys: %q must be a name at the bucket root (no /, \\ or , and no leading .), not * alone, of at most 1024 bytes" $k) -}}
{{- end -}}
{{- end -}}
{{- with $b.baseUrl -}}
{{- if not (regexMatch "^https?://[^/]+" (toString .)) -}}
{{- fail (printf "scheduleFeed.bucket.baseUrl must be empty or an http(s):// URL, got %q" (toString .)) -}}
{{- end -}}
{{- end -}}
{{- $poll := $b.pollIntervalSecs | int64 -}}
{{- if lt $poll 60 -}}
{{- fail (printf "scheduleFeed.bucket.pollIntervalSecs must be at least 60, got %d" $poll) -}}
{{- end -}}
{{- if lt ($b.maxBackoffSecs | int64) $poll -}}
{{- fail (printf "scheduleFeed.bucket.maxBackoffSecs (%d) must be at least scheduleFeed.bucket.pollIntervalSecs (%d)" ($b.maxBackoffSecs | int64) $poll) -}}
{{- end -}}
{{- $age := $b.deleteMinAgeSecs | int64 -}}
{{- if or (lt $age 0) (ge $age 518400) -}}
{{- fail (printf "scheduleFeed.bucket.deleteMinAgeSecs must be at least 0 and under 518400 (6 days; the bucket's 7-day lifecycle rule is the backstop), got %d" $age) -}}
{{- end -}}
{{- if lt ($b.archiveKeep | int64) 1 -}}
{{- fail "scheduleFeed.bucket.archiveKeep must be at least 1" -}}
{{- end -}}
{{- if lt ($b.maxDownloadsPerPoll | int64) 1 -}}
{{- fail "scheduleFeed.bucket.maxDownloadsPerPoll must be at least 1" -}}
{{- end -}}
{{- $object := $b.maxObjectBytes | int64 -}}
{{- $hour := $b.maxDownloadBytesPerHour | int64 -}}
{{- $day := $b.maxDownloadBytesPerDay | int64 -}}
{{- if not (and (ge $object 1) (le $object $hour) (le $hour $day)) -}}
{{- fail (printf "scheduleFeed.bucket needs 1 <= maxObjectBytes <= maxDownloadBytesPerHour <= maxDownloadBytesPerDay, got %d, %d and %d" $object $hour $day) -}}
{{- end -}}
{{- $order := $sf.sourcePrecedence | default list -}}
{{- if not (and (kindIs "slice" $order) (eq (len $order) 2) (has "bucket" $order) (has "sftp" $order)) -}}
{{- fail (printf "scheduleFeed.sourcePrecedence must be [bucket, sftp] or [sftp, bucket], got %s" (toJson $order)) -}}
{{- end -}}
{{- if lt ($sf.disagreementWindowMinutes | int64) 0 -}}
{{- fail "scheduleFeed.disagreementWindowMinutes must be at least 0" -}}
{{- end -}}
{{- with $b.auditLogs -}}
{{- if .ship -}}
{{- $audit := .bucket | default "" | toString -}}
{{- if or (not (regexMatch $bucketName $audit)) (eq $audit ($b.name | toString)) -}}
{{- fail (printf "scheduleFeed.bucket.auditLogs.ship needs scheduleFeed.bucket.auditLogs.bucket: the audit-log bucket's name (no dots), not scheduleFeed.bucket.name; got %q" $audit) -}}
{{- end -}}
{{- if lt (.pollIntervalSecs | int64) 60 -}}
{{- fail (printf "scheduleFeed.bucket.auditLogs.pollIntervalSecs must be at least 60, got %d" (.pollIntervalSecs | int64)) -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- with $b.notifications.pubsub -}}
{{- if .enabled -}}
{{- $sub := .subscription | default "" | toString -}}
{{- if not (regexMatch "^projects/[a-z][-a-z0-9]{4,28}[a-z0-9]/subscriptions/[A-Za-z][-A-Za-z0-9_.~+%]{2,254}$" $sub) -}}
{{- fail (printf "scheduleFeed.bucket.notifications.pubsub.enabled needs scheduleFeed.bucket.notifications.pubsub.subscription: the pull subscription's full name, projects/<project>/subscriptions/<name> (Ranma's ds-ingest-bucket release); got %q" $sub) -}}
{{- end -}}
{{- if lt (.reconcileIntervalSecs | int64) $poll -}}
{{- fail (printf "scheduleFeed.bucket.notifications.pubsub.reconcileIntervalSecs (%d) must be at least scheduleFeed.bucket.pollIntervalSecs (%d)" (.reconcileIntervalSecs | int64) $poll) -}}
{{- end -}}
{{- with .baseUrl -}}
{{- if not (regexMatch "^https?://[^/]+" (toString .)) -}}
{{- fail (printf "scheduleFeed.bucket.notifications.pubsub.baseUrl must be empty or an http(s):// URL, got %q" (toString .)) -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end }}

{{/*
The api's `/public/version` list, rendered into the source-images ConfigMap
(api-source-images-configmap.yaml; AGPL-3.0 §13, repo split spec §6): a JSON
array with one `{service, image, source, revision}` per first-party image
this release runs. `image` is the reference the pods pull
(`distant-signal.image`, so the pinned digest when CI set one). `source` is
the image's own `image.source`, the repository that builds it (since the
repo split, one of several; release-order.py checks it against the pinned
digest's `org.opencontainers.image.source` label), else `sourceCode.url`.
`revision` is the commit in the image's own tag when the tag is a build
tag, `build.<run>-<40-hex commit>` (what ds-deploy pins, repo split spec
§5.4), so a service held back at an older build lists its own commit; the
tag itself when it is a release tag, `vX.Y.Z` (ds-migrate, a ds-core
release); otherwise `sourceCode.revision`. A workload whose values carry
`enabled: false` is left out, as is scheduleFeed's pair while
`scheduleFeed.enabled` is off, pollerTransitSchedule with no network on and
ds-migrate while `migrate.job.enabled` is off. The service names are the
images' names. Takes root.
*/}}
{{- define "distant-signal.sourceImagesJson" -}}
{{- $v := .Values -}}
{{- $transitOn := false -}}
{{- range $_, $n := ($v.pollerTransitSchedule.networks | default dict) -}}
{{- if $n.enabled -}}{{- $transitOn = true -}}{{- end -}}
{{- end -}}
{{- $workloads := list
  (list "api" $v.api true)
  (list "aggregator" $v.aggregator true)
  (list "enricher" $v.enricher true)
  (list "notifier" $v.notifier true)
  (list "frontend" $v.frontend true)
  (list "poller-incidents" $v.pollers.incidents true)
  (list "poller-stations" $v.pollers.stations true)
  (list "poller-tocs" $v.pollers.tocs true)
  (list "poller-ldbws" $v.pollers.ldbws true)
  (list "poller-tfl" $v.pollers.tfl true)
  (list "poller-irish-rail-gtfs" $v.pollerIrishRailGtfs true)
  (list "poller-irish-rail-live" $v.pollerIrishRailLive true)
  (list "poller-nir-stations" $v.pollerNirStations true)
  (list "poller-transit-schedule" $v.pollerTransitSchedule $transitOn)
  (list "trust-consumer" $v.trustConsumer true)
  (list "full-coverage-consumer" $v.fullCoverageConsumer true)
  (list "trust-backlog-consumer" $v.trustBacklogConsumer true)
  (list "movement-relay" $v.movementRelay true)
  (list "darwin-relay" $v.darwinRelay true)
  (list "ingest-writer" $v.ingestWriter true)
  (list "schedule-ingest" $v.scheduleFeed.ingest $v.scheduleFeed.enabled)
  (list "schedule-reference" $v.scheduleFeed.reference $v.scheduleFeed.enabled)
  (list "ds-migrate" $v.migrate $v.migrate.job.enabled)
-}}
{{- $images := list -}}
{{- range $workloads -}}
{{- $values := index . 1 -}}
{{- $on := and (index . 2) (or (not (hasKey $values "enabled")) $values.enabled) -}}
{{- if $on -}}
{{- $image := include "distant-signal.image" (dict "root" $ "image" $values.image) -}}
{{- $revision := $v.sourceCode.revision -}}
{{- $tag := $values.image.tag | default "" | toString -}}
{{- if regexMatch "^build\\.[0-9]+-[0-9a-f]{40}$" $tag -}}
{{- $revision = regexFind "[0-9a-f]{40}$" $tag -}}
{{- else if regexMatch "^v[0-9]+\\.[0-9]+\\.[0-9]+$" $tag -}}
{{- $revision = $tag -}}
{{- end -}}
{{- $source := $values.image.source | default $v.sourceCode.url -}}
{{- $images = append $images (dict "service" (index . 0) "image" $image "source" $source "revision" $revision) -}}
{{- end -}}
{{- end -}}
{{- toJson $images -}}
{{- end }}

{{/*
An ingest workload's terminationGracePeriodSeconds, validated: a whole
number of seconds, at least 30 (Kubernetes' default; a shorter one only
cuts the shutdown drain short). Takes (dict "key" <values key> "value"
<value>).
*/}}
{{- define "distant-signal.terminationGrace" -}}
{{- $v := toString .value -}}
{{- if not (regexMatch "^[0-9]+$" $v) -}}
{{- fail (printf "%s.terminationGracePeriodSeconds must be a whole number of seconds, not %q." .key $v) -}}
{{- end -}}
{{- if lt (int $v) 30 -}}
{{- fail (printf "%s.terminationGracePeriodSeconds is %s, but it must be at least 30: a shorter grace kills the process mid-drain (duplicates on the next start) and buys nothing." .key $v) -}}
{{- end -}}
{{- int $v -}}
{{- end }}

{{/*
Values that left `api` (DS-403). Each was an `api.*` key that other
components read too, so editing it rolled them: the ingest-writer's loops
(the ingest group), schedulefeed and schedule-reference (schedule-feed, so
the dtd-sftp deploy window), the TRUST consumers, the notifier and the
migrate hook Job. Each now lives with what reads it:

  api.corpusFallback.enabled           -> shared.corpusFallback.enabled
  api.journeyBreaks.enabled            -> shared.journeyBreaks.enabled
  api.reconciliationSweepIntervalSecs  -> ingestWriter.loops.reconciliationSweepIntervalSecs
  api.scheduleEnrichmentGraceMinutes   -> ingestWriter.loops.scheduleEnrichmentGraceMinutes
  api.backlogMatchSweepIntervalSecs    -> ingestWriter.loops.backlogMatchSweepIntervalSecs
  api.migrations.lockTimeoutSecs       -> migrate.lockTimeoutSecs
  api.migrations.statementTimeoutSecs  -> migrate.statementTimeoutSecs

The old keys still work for one release, as deprecated aliases: values.yaml
no longer sets them, so one that is set is the deployer's own, and it wins
over the new key (so production's values render as before until they move).
NOTES.txt lists any that are set. The release after, setting one fails the
render.

`distant-signal.movedValue` returns one value: the old key's, read with
`dig` under `api`, when it is set, else NEW. Takes (dict "root" $ "old"
(list "key" ...) "new" value), OLD one or two keys long (`dig` takes its
keys as arguments, not a list, so each length is spelled out).
*/}}
{{- define "distant-signal.movedValue" -}}
{{- $api := .root.Values.api | default dict -}}
{{- $old := "" -}}
{{- if eq (len .old) 1 -}}
{{- $old = dig (index .old 0) nil $api -}}
{{- else if eq (len .old) 2 -}}
{{- $old = dig (index .old 0) (index .old 1) nil $api -}}
{{- else -}}
{{- fail (printf "distant-signal.movedValue: an old key path of %d segments" (len .old)) -}}
{{- end -}}
{{- if kindIs "invalid" $old -}}
{{- .new -}}
{{- else -}}
{{- $old -}}
{{- end -}}
{{- end }}

{{/*
The deprecated `api.*` aliases above that are set, as a list of their
paths (NOTES.txt warns about each). Takes the root context.
*/}}
{{- define "distant-signal.movedApiValuesSet" -}}
{{- $api := .Values.api | default dict -}}
{{- $set := list -}}
{{- range $path := list (list "corpusFallback" "enabled") (list "journeyBreaks" "enabled") (list "reconciliationSweepIntervalSecs") (list "scheduleEnrichmentGraceMinutes") (list "backlogMatchSweepIntervalSecs") (list "migrations" "lockTimeoutSecs") (list "migrations" "statementTimeoutSecs") -}}
{{- $v := "" -}}
{{- if eq (len $path) 1 -}}
{{- $v = dig (index $path 0) nil $api -}}
{{- else -}}
{{- $v = dig (index $path 0) (index $path 1) nil $api -}}
{{- end -}}
{{- if not (kindIs "invalid" $v) -}}
{{- $set = append $set (printf "api.%s" (join "." $path)) -}}
{{- end -}}
{{- end -}}
{{- toJson $set -}}
{{- end }}

{{/* shared.corpusFallback.enabled, or its deprecated api.* alias. */}}
{{- define "distant-signal.corpusFallbackEnabled" -}}
{{- include "distant-signal.movedValue" (dict "root" . "old" (list "corpusFallback" "enabled") "new" .Values.shared.corpusFallback.enabled) -}}
{{- end }}

{{/* shared.journeyBreaks.enabled, or its deprecated api.* alias. */}}
{{- define "distant-signal.journeyBreaksEnabled" -}}
{{- include "distant-signal.movedValue" (dict "root" . "old" (list "journeyBreaks" "enabled") "new" .Values.shared.journeyBreaks.enabled) -}}
{{- end }}

{{/*
One of ingestWriter.loops' sweep settings, or its deprecated api.* alias.
Takes (dict "root" $ "key" "reconciliationSweepIntervalSecs") (or
scheduleEnrichmentGraceMinutes, backlogMatchSweepIntervalSecs).
*/}}
{{- define "distant-signal.trainLoopSetting" -}}
{{- include "distant-signal.movedValue" (dict "root" .root "old" (list .key) "new" (index .root.Values.ingestWriter.loops .key)) -}}
{{- end }}

{{/*
migrate.lockTimeoutSecs or migrate.statementTimeoutSecs, or its deprecated
api.migrations alias. Takes (dict "root" $ "key" "lockTimeoutSecs").
*/}}
{{- define "distant-signal.migrationSetting" -}}
{{- include "distant-signal.movedValue" (dict "root" .root "old" (list "migrations" .key) "new" (index .root.Values.migrate .key)) -}}
{{- end }}

{{/*
The recently deleted journeys retention in days (RECENTLY_DELETED_RETENTION_DAYS,
ds-api#45). The api stops at startup on a value outside 7 to 31, enabled or
not, so the chart refuses to render one. Used by the api Deployment and the
api-maintenance CronJob.
*/}}
{{- define "distant-signal.recentlyDeletedRetentionDays" -}}
{{- $raw := dig "recentlyDeleted" "retentionDays" 7 .Values.api -}}
{{- $days := int $raw -}}
{{- if or (lt $days 7) (gt $days 31) (ne (toString $days) (toString (int64 $raw))) -}}
{{- fail (printf "api.recentlyDeleted.retentionDays must be a whole number of days from 7 to 31, got %v." $raw) -}}
{{- end -}}
{{- $days -}}
{{- end -}}

{{/*
global.production: the isolation controls that default to off must all be on.
Renders nothing; fails with every gap at once. Called from
templates/zz-security-guards.yaml. Off by default, so existing values render
unchanged (chart README, "Production guards").
*/}}
{{- define "distant-signal.productionGuards" -}}
{{- if .Values.global.production -}}
{{- $v := .Values -}}
{{- $gaps := list -}}
{{- if not $v.networkPolicy.enabled -}}
{{- $gaps = append $gaps "networkPolicy.enabled is false: every pod can reach every other pod and the cluster network" -}}
{{- end -}}
{{- if not $v.networkPolicy.egress.enabled -}}
{{- $gaps = append $gaps "networkPolicy.egress.enabled is false: a compromised pod can reach any address, including the cluster's internal ranges" -}}
{{- end -}}
{{- if $v.redis.enabled -}}
{{- if not $v.redis.acl.enabled -}}
{{- $gaps = append $gaps "redis.acl.enabled is false: every service shares one Redis user (docs/redis-acl.md)" -}}
{{- else if ne (toString $v.redis.acl.stage) "narrow" -}}
{{- $gaps = append $gaps (printf "redis.acl.stage is %q: only \"narrow\" limits each service's Redis user to its own rights" (toString $v.redis.acl.stage)) -}}
{{- end -}}
{{- /* The default user's password: redis.auth, or its own (on-unshared) or none (off). */ -}}
{{- if and (not $v.redis.auth.enabled) (not (and $v.redis.acl.enabled (ne (include "distant-signal.redisAclDefaultUserMode" .) "on"))) -}}
{{- $gaps = append $gaps "Redis has no password: set redis.auth.enabled, or redis.acl.defaultUser to \"on-unshared\" (or \"off\")" -}}
{{- end -}}
{{- else if and (not $v.redis.auth.enabled) (not (regexMatch "^[a-z]+://[^/@]*@" (toString $v.redis.externalUrl))) -}}
{{- /* An external Redis: a password in redis.auth, or inline in redis.externalUrl (redisUrl above allows it). */ -}}
{{- $gaps = append $gaps "redis.auth.enabled is false and redis.externalUrl carries no credentials: the external Redis is reached without a password" -}}
{{- end -}}
{{- if $v.postgresql.enabled -}}
{{- if not $v.postgresql.roles.enabled -}}
{{- $gaps = append $gaps "postgresql.roles.enabled is false: the api and every worker connect as the Postgres superuser (docs/postgres-app-role.md)" -}}
{{- end -}}
{{- if not $v.postgresql.roles.perService.enabled -}}
{{- $gaps = append $gaps "postgresql.roles.perService.enabled is false: the services do not each get their own Postgres role" -}}
{{- end -}}
{{- end -}}
{{- if and (include "distant-signal.sftpOpenToAnySource" .) (not $v.scheduleFeed.sftp.allowAnySource) -}}
{{- $gaps = append $gaps "scheduleFeed.sftp.allowedCidrs is empty on a LoadBalancer SFTP Service: any address can reach the port. List the sender's ranges (needs scheduleFeed.service.externalTrafficPolicy: Local), turn scheduleFeed.sftp.enabled off for bucket-only delivery, or set scheduleFeed.sftp.allowAnySource=true" -}}
{{- end -}}
{{- if $gaps -}}
{{- fail (printf "global.production is true, but the isolation controls are not all on:\n  - %s\nTurn each on (values-production-example.yaml shows them, docs/first-install.md the order), or leave global.production false." (join "\n  - " $gaps)) -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{/*
Client-address trust: the guards that need no global.production. Renders
nothing; fails on the first unacknowledged risk. Called from
templates/zz-security-guards.yaml (chart README, "Production guards").
*/}}
{{- define "distant-signal.clientTrustGuards" -}}
{{- $v := .Values -}}
{{- if and $v.ingress.enabled $v.ingress.api.enabled $v.api.rateLimit.enabled $v.api.rateLimit.trustXRealIp (not $v.api.rateLimit.trustXRealIpIngressAcknowledged) -}}
{{- fail "ingress.api.enabled is true while api.rateLimit.trustXRealIp is true. A request arriving through the Ingress carries whatever X-Real-IP its client sent, so it could choose its own rate-limit key. Set api.rateLimit.trustXRealIp=false (every request the frontend proxies then shares the frontend pod's bucket), or turn ingress.api.enabled off and route the public hostname to the frontend. If the ingress controller overwrites X-Real-IP itself, set api.rateLimit.trustXRealIpIngressAcknowledged=true; that routes the public hostname to the api's main port and, with networkPolicy.enabled, admits every pod in networkPolicy.ingressControllerNamespace to it." -}}
{{- end -}}
{{- if and (include "distant-signal.delegatedEnabled" .) (not $v.networkPolicy.enabled) (not $v.api.delegated.allowWithoutNetworkPolicy) -}}
{{- fail "api.delegated.clients has an enabled client while networkPolicy.enabled is false. Nothing then limits who can reach the delegated listener, so any pod in the cluster could present a bearer and pick its own rate-limit key. Set networkPolicy.enabled=true (admit the caller with networkPolicy.apiExtraIngressNamespaces), or set api.delegated.allowWithoutNetworkPolicy=true if another control restricts the listener's port." -}}
{{- end -}}
{{- /* The api main port trusts X-Real-IP (api.rateLimit.trustXRealIp). */ -}}
{{- $xRealIp := and $v.api.rateLimit.enabled $v.api.rateLimit.trustXRealIp -}}
{{- if and $xRealIp (not $v.networkPolicy.enabled) (not $v.api.rateLimit.trustXRealIpWithoutNetworkPolicyAcknowledged) -}}
{{- fail "api.rateLimit.trustXRealIp is true while networkPolicy.enabled is false. Nothing then limits who can reach the api's port, so any pod in the cluster could send its own X-Real-IP and pick its own rate-limit key. Set networkPolicy.enabled=true (the policy admits only the frontend and the callers in networkPolicy.apiExtraIngressNamespaces), set api.rateLimit.trustXRealIp=false (every request the frontend proxies then shares the frontend pod's bucket), or set api.rateLimit.trustXRealIpWithoutNetworkPolicyAcknowledged=true if another control restricts who can reach the api's port." -}}
{{- end -}}
{{- if and $xRealIp (has (toString $v.api.service.type) (list "NodePort" "LoadBalancer")) (not $v.api.service.exposedTypeAcknowledged) -}}
{{- fail (printf "api.service.type is %s while api.rateLimit.trustXRealIp is true. The Service publishes the api's port outside the cluster, where a client reaches it without the frontend and sends its own X-Real-IP to pick its rate-limit key; a NetworkPolicy does not reliably limit node or load-balancer traffic. Use ClusterIP, set api.rateLimit.trustXRealIp=false, or set api.service.exposedTypeAcknowledged=true if the Service is reachable only from addresses you trust." $v.api.service.type) -}}
{{- end -}}
{{- if and $xRealIp $v.networkPolicy.enabled $v.networkPolicy.apiExtraIngressNamespaces (not $v.networkPolicy.apiExtraIngressWholeNamespaceAcknowledged) -}}
{{- $podLabels := $v.networkPolicy.apiExtraIngressPodLabels | default dict -}}
{{- range $v.networkPolicy.apiExtraIngressNamespaces -}}
{{- if not (get $podLabels .) -}}
{{- fail (printf "networkPolicy.apiExtraIngressNamespaces lists %q with no pod labels in networkPolicy.apiExtraIngressPodLabels (an entry set to null or {} counts as none), so every pod in that namespace can reach the api's port while api.rateLimit.trustXRealIp is true, and each can pick its own rate-limit key. Add the calling pods' labels under networkPolicy.apiExtraIngressPodLabels.%s, or set networkPolicy.apiExtraIngressWholeNamespaceAcknowledged=true to admit the whole namespace." . .) -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- $np := $v.networkPolicy.components | default dict -}}
{{- if and $xRealIp $v.networkPolicy.enabled (dig "api" "extraIngress" list $np) (not $v.networkPolicy.trustedExtraIngressAcknowledged) -}}
{{- fail "networkPolicy.components.api.extraIngress has rules while api.rateLimit.trustXRealIp is true. Each rule admits callers to the api that the chart did not choose (a podSelector with no namespaceSelector, an ipBlock such as 0.0.0.0/0 or a rule with no ports reaches the whole cluster or the internet), and each can pick its own rate-limit key. Use networkPolicy.apiExtraIngressNamespaces with apiExtraIngressPodLabels for a caller, or set networkPolicy.trustedExtraIngressAcknowledged=true once every rule is as narrow as it can be." -}}
{{- end -}}
{{- /* The frontend's proxy always turns CF-Connecting-IP into X-Real-IP. */ -}}
{{- if and $v.networkPolicy.enabled (dig "frontend" "extraIngress" list $np) (not $v.networkPolicy.trustedExtraIngressAcknowledged) -}}
{{- fail "networkPolicy.components.frontend.extraIngress has rules. The frontend's proxy always trusts CF-Connecting-IP and sets X-Real-IP from it, so each rule admits callers that can choose the rate-limit key for the api (a podSelector with no namespaceSelector, an ipBlock such as 0.0.0.0/0 or a rule with no ports reaches the whole cluster or the internet). Set networkPolicy.trustedExtraIngressAcknowledged=true once every rule is as narrow as it can be." -}}
{{- end -}}
{{- if and (has (toString $v.frontend.service.type) (list "NodePort" "LoadBalancer")) (not $v.frontend.service.exposedTypeAcknowledged) -}}
{{- fail (printf "frontend.service.type is %s. The frontend's proxy always trusts CF-Connecting-IP and sets X-Real-IP from it, so a client that reaches the Service directly, around the tunnel or the ingress controller, picks its own rate-limit key. Use ClusterIP, or set frontend.service.exposedTypeAcknowledged=true if the Service is reachable only from addresses you trust." $v.frontend.service.type) -}}
{{- end -}}
{{- if and $v.networkPolicy.enabled $v.networkPolicy.tunnel.enabled (not $v.networkPolicy.tunnel.podLabels) (not $v.networkPolicy.tunnel.wholeNamespaceAcknowledged) -}}
{{- fail (printf "networkPolicy.tunnel.podLabels is empty (or null), so every pod in namespace %q can reach the frontend and, with api.personalTokens.trustCfConnectingIp, the token port: each can send its own CF-Connecting-IP. Set networkPolicy.tunnel.podLabels to the connector's pod labels, or set networkPolicy.tunnel.wholeNamespaceAcknowledged=true to admit the whole namespace." $v.networkPolicy.tunnel.namespace) -}}
{{- end -}}
{{- end -}}

{{/*
"true" when the SFTP receiver is published on a LoadBalancer with no source
CIDR list, so any address can reach its port (authentication is then the
only control). Used by NOTES.txt and, with global.production, the guards.
*/}}
{{- define "distant-signal.sftpOpenToAnySource" -}}
{{- $s := .Values.scheduleFeed -}}
{{- if and $s.enabled $s.sftp.enabled (eq (toString $s.service.type) "LoadBalancer") (not $s.sftp.allowedCidrs) -}}true{{- end -}}
{{- end -}}

{{/*
The fraction of trip plans the api checks trimmed searches on
(api.tripPlanTrim.checkSample), or empty when it checks none. The api would
read a value outside 0 to 1 as none, so it fails the render instead.
*/}}
{{- define "distant-signal.tripPlanTrimSample" -}}
{{- $sample := toString (.Values.api.tripPlanTrim | default dict).checkSample -}}
{{- if not (regexMatch "^(0(\\.[0-9]+)?|1(\\.0+)?)$" $sample) -}}
{{- fail (printf "api.tripPlanTrim.checkSample is %q: it must be a number from 0 to 1." $sample) -}}
{{- end -}}
{{- if gt (float64 $sample) 0.0 }}{{ $sample }}{{ end -}}
{{- end }}
