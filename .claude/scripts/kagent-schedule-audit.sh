#!/usr/bin/env bash
# Audit each deployed kagent schedule separately when role-wide liveness hides
# a missing or failed run (devantler-tech/platform#7977).
set -euo pipefail

HERE="$(cd -- "$(dirname -- "$0")" && pwd -P)"

unknown() {
  printf 'kagent-schedule-audit: %s; coverage is UNKNOWN\n' "$1" >&2
  exit 2
}

if [[ $# -eq 1 && ( $1 == --help || $1 == -h ) ]]; then
  printf '%s\n' 'Usage: kagent-schedule-audit.sh [--pod] [UTC report observation time in RFC3339]'
  exit 0
fi
force_pod=false
if [[ ${1:-} == --pod ]]; then
  force_pod=true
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
    source=pod ;;
  *) unknown 'production context is not scoped' ;;
esac
if "$force_pod"; then source=pod; fi

# Use the same binary and context for the configuration and run reports.
export KUBECTL=kubectl
read_live() {
  kubectl --context "$context" --request-timeout=12s "$@" -o json 2>/dev/null
}

schedule_config='
  [.containers[] | select(.name == "schedule")] |
  select(length == 1) | .[0].env |
  map(select(.name == "TIME_ZONE" or .name == "EXECUTION_TIMEOUT" or .name == "SCHEDULE_ENTRIES")) |
  select(length == 3 and all(.[]; (.value | type) == "string")) |
  map({key:.name,value:.value}) | from_entries |
  select(has("TIME_ZONE") and has("EXECUTION_TIMEOUT") and has("SCHEDULE_ENTRIES"))
'

read_job() {
  read_live -n agentic-engineer get job agent-schedules |
    jq -ce '
      select(.kind == "Job" and .apiVersion == "batch/v1" and .metadata.namespace == "agentic-engineer" and
        .metadata.name == "agent-schedules" and .metadata.deletionTimestamp == null and
        (.metadata.uid | type == "string" and length > 0) and
        .status.succeeded == 1 and (.status.completionTime | type) == "string") |
      .metadata.uid as $uid | .status.completionTime as $confirmed |
      .spec.template.spec | '"$schedule_config"' |
      {uid:$uid, config:(. + {CONFIRMED_FROM:$confirmed})}
    '
}

read_reconciliation() {
  read_live -n flux-system get kustomization infrastructure-services |
    jq -ce '
      .metadata.generation as $gen |
      .status.lastAppliedRevision as $revision |
      .status.history[0] as $last |
      select(.metadata.namespace == "flux-system" and .metadata.name == "infrastructure-services" and
        .metadata.deletionTimestamp == null and (.metadata.uid|type == "string" and length > 0) and
        .status.observedGeneration == $gen and .spec.wait == true and .spec.suspend != true and
        .spec.kubeConfig == null and .spec.path == "providers/hetzner/infrastructure/services" and
        .spec.sourceRef.kind == "OCIRepository" and .spec.sourceRef.name == "flux-system" and
        (.spec.sourceRef.namespace // "flux-system") == "flux-system" and
        any(.status.inventory.entries[]?; .id == "agentic-engineer_agent-schedules_batch_Job" and .v == "v1") and
        any(.status.conditions[]?; .type == "Ready" and .status == "True" and .observedGeneration == $gen) and
        all(.status.conditions[]?; .type != "Reconciling" or .status != "True") and
        ($revision|type == "string" and test("^latest@sha256:[a-f0-9]{64}$")) and
        .status.lastAttemptedRevision == $revision and $last.metadata.revision == $revision and
        $last.lastReconciledStatus == "ReconciliationSucceeded" and
        ($last.firstReconciled|type == "string" and length > 0) and ($last.digest|type == "string" and length > 0)) |
      {uid:.metadata.uid, generation:$gen, revision:$revision, digest:$last.digest, confirmedFrom:$last.firstReconciled}
    '
}

read_schedule_pod() {
  read_live -n agentic-engineer get pods -l batch.kubernetes.io/job-name=agent-schedules |
    jq -ce '
      select((.items|type == "array" and length == 1)) | .items[0] |
      select(.kind == "Pod" and .apiVersion == "v1" and .metadata.namespace == "agentic-engineer" and
        .metadata.deletionTimestamp == null and .status.phase == "Succeeded" and
        (.metadata.uid|type == "string" and length > 0) and
        .metadata.labels["batch.kubernetes.io/job-name"] == "agent-schedules") |
      .metadata.uid as $uid |
      [.metadata.ownerReferences[]? | select(.controller == true)] as $owners |
      select(($owners|length) == 1 and $owners[0].kind == "Job" and $owners[0].apiVersion == "batch/v1" and
        $owners[0].name == "agent-schedules" and ($owners[0].uid|type == "string" and length > 0) and
        .metadata.labels["batch.kubernetes.io/controller-uid"] == $owners[0].uid) |
      [.status.containerStatuses[]? | select(.name == "schedule")] as $runs |
      select(($runs|length) == 1 and $runs[0].state.terminated.exitCode == 0 and
        ($runs[0].state.terminated.finishedAt|type == "string" and length > 0)) |
      $runs[0].state.terminated.finishedAt as $finished |
      .spec | '"$schedule_config"' |
      {uid:$uid, jobUID:$owners[0].uid, finishedAt:$finished, config:.}
    '
}

read_snapshot() {
  if [[ $source == job ]]; then
    read_job
    return
  fi
  local reconciliation job pod
  reconciliation=$(read_reconciliation) || return 1
  job=$(read_job) || return 1
  pod=$(read_schedule_pod) || return 1
  # Flux also reconciles unrelated services. Bind the Pod to the current
  # completed Job and use that Job's completion as the schedule boundary.
  jq -cne --argjson reconciliation "$reconciliation" --argjson job "$job" --argjson pod "$pod" '
    select($pod.jobUID == $job.uid and $pod.config == ($job.config | del(.CONFIRMED_FROM)) and
      ($pod.finishedAt | fromdateiso8601) <= ($job.config.CONFIRMED_FROM | fromdateiso8601)) |
    {reconciliation:$reconciliation, jobUID:$job.uid, podUID:$pod.uid, config:$job.config}
  '
}

before=$(read_snapshot) || unknown "could not read the reconciled schedule $source"
config=$(jq -ce '.config' <<<"$before") || unknown 'invalid schedule configuration'

# shellcheck source=go-helper-build.sh
. "$HERE/go-helper-build.sh" || unknown 'could not load the Go helper launcher'
rc=0
result=$(go_helper_run "$HERE/kagent-schedule-audit-go" . \
  -reader "$HERE/kagent-lane-runs.sh" -context "$context" -as-of "$as_of" -source "$source" <<<"$config") || rc=$?
[[ $rc -le 2 && -n $result ]] || unknown 'could not produce schedule coverage'
after=$(read_snapshot) || unknown "could not recheck the reconciled schedule $source"
[[ $before == "$after" ]] || unknown 'schedule source changed while reading reports'
printf '%s\n' "$result"
exit "$rc"
