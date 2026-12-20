#!/usr/bin/env bash
# Audit each deployed kagent schedule separately when role-wide liveness hides
# a missing or failed run (devantler-tech/platform#7977).
set -euo pipefail

HERE="$(cd -- "$(dirname -- "$0")" && pwd -P)"
work=
finished=0

# shellcheck disable=SC2329 # Invoked by the EXIT trap.
cleanup() {
  local rc=$?
  if [ -n "$work" ]; then rm -rf -- "$work" || rc=2; fi
  if [ "$finished" -ne 1 ] && [ "$rc" -eq 0 ]; then
    echo 'kagent-schedule-audit: aborted before grouping evidence; coverage is UNKNOWN' >&2
    rc=2
  fi
  exit "$rc"
}
trap cleanup EXIT

unknown() {
  printf 'kagent-schedule-audit: %s; coverage is UNKNOWN\n' "$1" >&2
  exit 2
}

if [[ $# -eq 1 && ( $1 == --help || $1 == -h ) ]]; then
  printf '%s\n' 'Usage: kagent-schedule-audit.sh [--flux] [UTC report observation time in RFC3339]'
  finished=1
  exit 0
fi
force_flux=false
if [[ ${1:-} == --flux ]]; then
  force_flux=true
  shift
fi
[[ $# -le 1 ]] || unknown 'expected at most one observation time'
as_of=$(date -u +%Y-%m-%dT%H:%M:%SZ) || unknown 'could not read the clock'
if [[ $# -eq 1 ]]; then
  as_of=$1
fi
[[ $as_of =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]] ||
  unknown 'expected a UTC RFC3339 observation time'

context=$(bash "$HERE/prod-kube-context.sh") || unknown 'could not resolve production context'
[[ -n $context ]] || unknown 'production context is empty'
user=$(kubectl config view -o json 2>/dev/null | jq -er --arg context "$context" '
  [.contexts[] | select(.name == $context and .context.cluster == "prod")] |
  select(length == 1) | .[0].context.user | select(type == "string" and length > 0)
') || unknown 'could not verify the production context'
case "$user" in
  oidc*|OIDC*) source=job ;;
  cluster-reader)
    [[ $context == cluster-reader@prod ]] || unknown 'unexpected kagent reader context'
    source=flux ;;
  *) unknown 'production context is not scoped' ;;
esac
if "$force_flux"; then source=flux; fi

# Use the same binary and context for the configuration and run reports.
export KUBECTL=kubectl
oci=oci://ghcr.io/devantler-tech/platform/manifests
services_path=providers/hetzner/infrastructure/services
job_identity='select(.kind == "Job" and .apiVersion == "batch/v1" and .metadata.namespace == "agentic-engineer" and .metadata.name == "agent-schedules")'
schedule_config='
  [.spec.template.spec.containers[] | select(.name == "schedule")] |
  select(length == 1) | .[0].env |
  map(select(.name == "TIME_ZONE" or .name == "EXECUTION_TIMEOUT" or .name == "SCHEDULE_ENTRIES")) |
  select(length == 3 and all(.[]; (.value | type) == "string")) |
  map({key:.name,value:.value}) | from_entries |
  select(has("TIME_ZONE") and has("EXECUTION_TIMEOUT") and has("SCHEDULE_ENTRIES"))
'

read_job() {
  kubectl --context "$context" --request-timeout=12s -n agentic-engineer get job agent-schedules -o json 2>/dev/null |
    jq -ce "$job_identity"' |
      select((.metadata.uid | type == "string" and length > 0) and
        .status.succeeded == 1 and (.status.completionTime | type) == "string") |
      .metadata.uid as $uid | .status.completionTime as $confirmed |
      '"$schedule_config"' |
      {uid:$uid, config:(. + {CONFIRMED_FROM:$confirmed})}
    '
}

read_flux_state() {
  local kustomization repository
  kustomization=$(kubectl --context "$context" --request-timeout=12s -n flux-system get kustomization infrastructure-services -o json 2>/dev/null) || return 1
  repository=$(kubectl --context "$context" --request-timeout=12s -n flux-system get ocirepository flux-system -o json 2>/dev/null) || return 1
  printf '%s\n%s\n' "$kustomization" "$repository" | jq -cse --arg url "$oci" --arg path "$services_path" '
    def ready($type): .metadata.generation as $gen |
      any(.status.conditions[]?; .type == $type and .status == "True" and .observedGeneration == $gen);
    select(length == 2) | .[0] as $k | .[1] as $o |
    ($k | select(.metadata.namespace == "flux-system" and .metadata.name == "infrastructure-services" and
      .metadata.deletionTimestamp == null and (.metadata.uid|type == "string" and length > 0) and
      .status.observedGeneration == .metadata.generation and .spec.wait == true and .spec.suspend != true and
      .spec.path == $path and .spec.kubeConfig == null and (.spec.targetNamespace // "") == "" and
      (.spec.namePrefix // "") == "" and (.spec.nameSuffix // "") == "" and
      ((.spec.components // [])|length) == 0 and ((.spec.patches // [])|length) == 0 and
      ((.spec.images // [])|length) == 0 and
      .spec.sourceRef.kind == "OCIRepository" and .spec.sourceRef.name == "flux-system" and
      (.spec.sourceRef.namespace // "flux-system") == "flux-system" and
      any(.status.inventory.entries[]?; .id == "agentic-engineer_agent-schedules_batch_Job" and .v == "v1"))
      | select(ready("Ready"))) as $k |
    ($o | select(.metadata.namespace == "flux-system" and .metadata.name == "flux-system" and
      .metadata.deletionTimestamp == null and (.metadata.uid|type == "string" and length > 0) and
      .spec.suspend != true and .spec.url == $url and .spec.verify.provider == "cosign" and
      .spec.secretRef == null and .spec.layerSelector == null)
      | select(ready("Ready") and ready("SourceVerified"))) as $o |
    $o.status.artifact.revision as $revision |
    select(($revision|type == "string" and test("^latest@sha256:[a-f0-9]{64}$")) and
      $k.status.lastAppliedRevision == $revision and $k.status.lastAttemptedRevision == $revision) |
    $k.status.history[0] as $head |
    select($head.metadata.revision == $revision and $head.lastReconciledStatus == "ReconciliationSucceeded" and
      ($head.firstReconciled|type == "string" and length > 0) and ($head.digest|type == "string" and length > 0)) |
    {kustomization:$k.metadata.uid, repository:$o.metadata.uid, revision:$revision,
      digest:$head.digest, confirmedFrom:$head.firstReconciled}
  '
}

read_artifact_config() {
  local reference=$1 confirmed=$2
  mkdir -m 0700 "$work/artifact" "$work/no-registry-credentials" || return 1
  # The source controller verified the exact digest. Fetch only that public
  # artifact, without any workstation registry credential.
  DOCKER_CONFIG="$work/no-registry-credentials" flux pull artifact "$reference" \
    --output "$work/artifact" --timeout 45s >/dev/null 2>&1 || return 1
  kubectl kustomize "$work/artifact/$services_path" 2>/dev/null |
    yq -N -o=json -I=0 '.' |
    jq -cse --arg confirmed "$confirmed" '
      map('"$job_identity"') | select(length == 1) | .[0] |
      '"$schedule_config"' |
      # Post-build substitution cannot change these literal scheduler values.
      select(all(.[]; contains("$")|not)) | . + {CONFIRMED_FROM:$confirmed}
    '
}

if [[ $source == job ]]; then
  before=$(read_job) || unknown 'could not read the reconciled schedule Job'
  config=$(jq -ce '.config' <<<"$before") || unknown 'invalid schedule Job'
else
  before=$(read_flux_state) || unknown 'could not verify the applied Flux schedule source'
  reference=$(jq -er --arg url "$oci" '$url + "@" + (.revision | split("@")[1])' <<<"$before") ||
    unknown 'invalid Flux artifact reference'
  confirmed=$(jq -er '.confirmedFrom' <<<"$before") || unknown 'missing Flux confirmation time'
  work=$(mktemp -d "${TMPDIR:-/tmp}/kagent-schedule-audit.XXXXXXXX") || unknown 'could not allocate a private artifact directory'
  config=$(read_artifact_config "$reference" "$confirmed") || unknown 'could not read literal schedule values from the verified artifact'
fi

# shellcheck source=go-helper-build.sh
. "$HERE/go-helper-build.sh" || unknown 'could not load the Go helper launcher'
rc=0
result=$(go_helper_run "$HERE/kagent-schedule-audit-go" . \
  -reader "$HERE/kagent-lane-runs.sh" -context "$context" -as-of "$as_of" -source "$source" <<<"$config") || rc=$?
[[ $rc -le 2 && -n $result ]] || unknown 'could not produce schedule coverage'
if [[ $source == job ]]; then
  after=$(read_job) || unknown 'could not recheck the reconciled schedule Job'
else
  after=$(read_flux_state) || unknown 'could not recheck the applied Flux schedule source'
fi
[[ $before == "$after" ]] || unknown 'schedule source changed while reading reports'
printf '%s\n' "$result"
finished=1
exit "$rc"
