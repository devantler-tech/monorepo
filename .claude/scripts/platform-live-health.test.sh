#!/usr/bin/env bash
# test-inputs: .claude/guides/issues-and-board.md .claude/plugin-consumption/agent-instances.json
# test-inputs: .claude/scripts/board-flow-fields.sh .claude/scripts/board-flow-fields.test.sh
# test-inputs: .claude/scripts/finops-snapshot.sh .claude/scripts/flow-scorecard.sh
# test-inputs: .claude/scripts/flow-scorecard.test.sh .claude/scripts/kagent-lane-runs.sh
# test-inputs: .claude/scripts/kagent-lane-runs.test.sh .claude/scripts/prod-kube-context.sh
# test-inputs: .claude/scripts/prod-kube-context.test.sh .claude/scripts/squash-closing-keywords.sh
# test-inputs: .claude/scripts/squash-closing-keywords.test.sh .github/workflows/ci.yaml AGENTS.md
# RED/GREEN coverage for platform-live-health.sh against a stub kubectl serving recorded payloads:
# each verdict, the crash-loop blind spot of a phase filter, and every read failure as UNKNOWN.
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
checker="$root/.claude/scripts/platform-live-health.sh"
tmp="$(mktemp -d)"
completed=0
# bash 3.2 can report a set -u abort as exit 0 once an EXIT trap runs, so require completion.
# shellcheck disable=SC2329 # Invoked indirectly by the EXIT trap.
on_exit() {
  local status=$?
  rm -rf "$tmp"
  if [ "${completed}" != 1 ] && [ "${status}" = 0 ]; then
    echo "platform-live-health.test.sh: aborted before finishing; reporting failure rather than a clean pass" >&2
    exit 1
  fi
}
trap on_exit EXIT
fail() {
  echo "platform-live-health test: $*" >&2
  exit 1
}

# The stub answers `kubectl --context <ctx> --request-timeout=<t> get <resources> -A -o json` from
# $FAKE/<first resource>.json, or fails when $FAKE/<first resource>.fail exists.
cat >"$tmp/kubectl" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = config ]; then
  [ -e "$FAKE/config.fail" ] && exit 1
  printf '{"contexts":[{"name":"admin-ctx","context":{"cluster":"prod","user":"admin"}},{"name":"prod-ctx","context":{"cluster":"prod","user":"oidc-user"}}]}'
  exit 0
fi
[ "$1" = --context ] && [ "$2" = prod-ctx ] || { echo "stub: unexpected context '$2'" >&2; exit 64; }
[ "$4" = get ] || { echo "stub: not a get" >&2; exit 64; }
resource="${5%%,*}"
resource="${resource%%.*}"
[ -e "$FAKE/$resource.fail" ] && { echo "stub: refused" >&2; exit 1; }
cat "$FAKE/$resource.json"
EOF
chmod +x "$tmp/kubectl"

ready() { # <kind> <ns> <name> <status> [reason]
  printf '{"kind":"%s","metadata":{"namespace":"%s","name":"%s"},"status":{"conditions":[{"type":"Ready","status":"%s","reason":"%s","message":"lookup ghcr.io on 10.96.0.10:53: server misbehaving"}]}}' \
    "$1" "$2" "$3" "$4" "${5:-Succeeded}"
}
list() { printf '{"items":[%s]}' "$(
  IFS=,
  echo "$*"
)"; }
healthy_pod='{"metadata":{"namespace":"kube-system","name":"coredns-1"},"status":{"phase":"Running","containerStatuses":[{"name":"coredns","restartCount":0,"state":{"running":{}}}]}}'
crashloop_pod='{"metadata":{"namespace":"kube-system","name":"hubble-relay-1"},"status":{"phase":"Running","containerStatuses":[{"name":"hubble-relay","restartCount":49,"state":{"waiting":{"reason":"CrashLoopBackOff"}}}]}}'
pullback_init='{"metadata":{"namespace":"apps","name":"web-1"},"status":{"phase":"Pending","initContainerStatuses":[{"name":"migrate","restartCount":0,"state":{"waiting":{"reason":"ImagePullBackOff"}}}]}}'
# deployments <name:replicas:available>... — the flux-system controller Deployments
deployments() {
  local items=() d n r a
  for d in "$@"; do
    IFS=: read -r n r a <<<"$d"
    items+=("{\"metadata\":{\"namespace\":\"flux-system\",\"name\":\"$n\"},\"spec\":{\"replicas\":$r},\"status\":{\"availableReplicas\":$a}}")
  done
  list "${items[@]}"
}
oci_helmrepo='{"kind":"HelmRepository","metadata":{"namespace":"flux-system","name":"flux-operator"},"spec":{"type":"oci"}}'
# The fixed clock every run uses: 2026-09-25T18:00:00Z.
readonly now=1790359200
# route <ns> <name> <generation> <mode> <last spec change> [<later metadata-only change>]
# An HTTPRoute with its managed fields and declared parents. Neither the status manager's entry
# nor a metadata-only entry is a spec change, and both are newer than the spec change so that
# counting either would visibly move the clock. <mode> is the generation the one declared parent
# observed, or:
#   none               no parent has a status entry
#   unobserved-parent  a second declared parent's entry carries no observedGeneration
#   missing-parent     a second declared parent has no status entry at all
#   rejected           the parent observed the current generation and reports Accepted=False
#   other-port         a second declared parent differs only by port and has no status entry
#   rejected-and-lag   one parent currently rejects the route while a second has no entry
route() {
  local current="{\"type\":\"Accepted\",\"status\":\"True\",\"observedGeneration\":$3}"
  local declared='[{"name":"platform","namespace":"kube-system"}]' parents='[]'
  local platform="{\"parentRef\":{\"name\":\"platform\",\"namespace\":\"kube-system\"},\"conditions\":[$current]}"
  case "$4" in
  none) ;;
  unobserved-parent)
    declared='[{"name":"platform","namespace":"kube-system"},{"name":"internal","namespace":"kube-system"}]'
    parents="[$platform,{\"parentRef\":{\"name\":\"internal\",\"namespace\":\"kube-system\"},\"conditions\":[{\"type\":\"Accepted\",\"status\":\"Unknown\"}]}]"
    ;;
  missing-parent)
    declared='[{"name":"platform","namespace":"kube-system"},{"name":"internal","namespace":"kube-system"}]'
    parents="[$platform]"
    ;;
  rejected)
    parents="[{\"parentRef\":{\"name\":\"platform\",\"namespace\":\"kube-system\"},\"conditions\":[{\"type\":\"Accepted\",\"status\":\"False\",\"reason\":\"NotAllowedByListeners\",\"observedGeneration\":$3},{\"type\":\"ResolvedRefs\",\"status\":\"True\",\"observedGeneration\":$3}]}]"
    ;;
  other-port)
    declared='[{"name":"platform","namespace":"kube-system","port":443},{"name":"platform","namespace":"kube-system","port":80}]'
    parents="[{\"parentRef\":{\"name\":\"platform\",\"namespace\":\"kube-system\",\"port\":443},\"conditions\":[$current]}]"
    ;;
  unattached) declared='[]' ;;
  rejected-mixed)
    parents="[{\"parentRef\":{\"name\":\"platform\",\"namespace\":\"kube-system\"},\"conditions\":[{\"type\":\"Accepted\",\"status\":\"False\",\"reason\":\"NotAllowedByListeners\",\"observedGeneration\":$3},{\"type\":\"ResolvedRefs\",\"status\":\"True\",\"observedGeneration\":$(($3 - 1))}]}]"
    ;;
  rejected-and-lag)
    declared='[{"name":"platform","namespace":"kube-system"},{"name":"internal","namespace":"kube-system"}]'
    parents="[{\"parentRef\":{\"name\":\"platform\",\"namespace\":\"kube-system\"},\"conditions\":[{\"type\":\"ResolvedRefs\",\"status\":\"False\",\"reason\":\"BackendNotFound\",\"observedGeneration\":$3}]}]"
    ;;
  *) parents="[{\"parentRef\":{\"name\":\"platform\",\"namespace\":\"kube-system\"},\"conditions\":[{\"type\":\"Accepted\",\"status\":\"True\",\"observedGeneration\":$4}]}]" ;;
  esac
  local meta=''
  [ -z "${6:-}" ] || meta=",{\"manager\":\"kubectl-label\",\"operation\":\"Update\",\"time\":\"$6\",\"fieldsV1\":{\"f:metadata\":{\"f:labels\":{}}}}"
  printf '{"kind":"HTTPRoute","metadata":{"namespace":"%s","name":"%s","generation":%s,"creationTimestamp":"2026-06-01T00:00:00Z","managedFields":[{"manager":"kustomize-controller","operation":"Apply","time":"%s","fieldsV1":{"f:metadata":{"f:labels":{}},"f:spec":{"f:rules":{}}}},{"manager":"cilium-operator-generic","operation":"Update","subresource":"status","time":"2026-09-25T17:59:59Z","fieldsV1":{"f:status":{}}}%s]},"spec":{"parentRefs":%s},"status":{"parents":%s}}' \
    "$1" "$2" "$3" "$5" "$meta" "$declared" "$parents"
}

scenario() { # <name> — fresh fixture dir populated with a healthy baseline
  FAKE="$tmp/$1"
  export FAKE
  mkdir -p "$FAKE"
  list "$(ready Kustomization flux-system infrastructure True)" "$(ready Kustomization flux-system apps True)" >"$FAKE/kustomizations.json"
  list "$(ready OCIRepository flux-system flux-system True)" "$oci_helmrepo" >"$FAKE/ocirepositories.json"
  deployments source-controller:1:1 kustomize-controller:2:2 helm-controller:2:2 notification-controller:2:2 >"$FAKE/deployments.json"
  list "$healthy_pod" >"$FAKE/pods.json"
  list "$(route observability coroot 6 6 2026-09-25T12:00:00Z)" >"$FAKE/httproutes.json"
}
run() {
  set +e
  PLATFORM_HEALTH_NOW="$now" KUBECTL="$tmp/kubectl" "$checker" --context prod-ctx >"$tmp/out" 2>"$tmp/err"
  rc=$?
  set -e
}
expect() { # <label> <rc> <line fragment>
  [ "$rc" -eq "$2" ] || {
    cat "$tmp/out" "$tmp/err" >&2
    fail "$1: rc=$rc, want $2"
  }
  grep -qF -- "$3" "$tmp/out" || {
    cat "$tmp/out" "$tmp/err" >&2
    fail "$1: missing '$3'"
  }
}

scenario healthy
run
expect "healthy cluster" 0 "PLATFORM-HEALTH=OK"
grep -qF flux-operator "$tmp/out" && fail "an OCI HelmRepository never reconciles, so it must not be reported"

# The 2026-08-27 shape: the GitOps loop deadlocked on DNS.
scenario outage
list "$(ready Kustomization flux-system infrastructure False BuildFailed)" "$(ready Kustomization flux-system apps True)" >"$FAKE/kustomizations.json"
list "$(ready OCIRepository flux-system flux-system False OCIArtifactPullFailed)" >"$FAKE/ocirepositories.json"
run
expect "failing Kustomization" 1 "FAILING Kustomization flux-system/infrastructure reason=BuildFailed"
expect "failing source" 1 "FAILING OCIRepository flux-system/flux-system reason=OCIArtifactPullFailed"
expect "outage verdict" 1 "PLATFORM-HEALTH=UNHEALTHY failing=2"
grep -qF "server misbehaving" "$tmp/out" && fail "condition messages can carry internal hostnames and must never be printed"

scenario helmrelease
list "$(ready HelmRelease kube-system cilium False UpgradeFailed)" >"$FAKE/ocirepositories.json"
run
expect "failing HelmRelease" 1 "FAILING HelmRelease kube-system/cilium reason=UpgradeFailed"

# 🔴 The crash loop, and the negative control: the phase filter a health check reaches for is blind.
scenario crashloop
list "$healthy_pod" "$crashloop_pod" >"$FAKE/pods.json"
phase_filtered="$(jq '[.items[] | select(.status.phase != "Running")] | length' "$FAKE/pods.json")"
[ "$phase_filtered" -eq 0 ] || fail "negative control: a phase-only filter was expected to see nothing, saw $phase_filtered"
run
expect "crash loop found by container state" 1 "FAILING Pod kube-system/hubble-relay-1 container=hubble-relay reason=CrashLoopBackOff restarts=49"

scenario pullback
list "$pullback_init" >"$FAKE/pods.json"
run
expect "image pull failure in an init container" 1 "FAILING Pod apps/web-1 container=migrate reason=ImagePullBackOff"

# 🔴 monorepo#4124: a crash-looping container is RUNNING or TERMINATED for part of every cycle, so
# a waiting-reason check alone reads the same pod as healthy or failing by the moment of the read.
# The fixed clock is 2026-09-25T18:00:00Z; "recent" is five minutes before it.
loop_pod() { # <state json> <ready> <restarts> <last finishedAt>
  printf '{"metadata":{"namespace":"backstage","name":"db-4"},"status":{"phase":"Running","containerStatuses":[{"name":"postgres","ready":%s,"restartCount":%s,"state":%s,"lastState":{"terminated":{"exitCode":1,"finishedAt":"%s"}}}]}}' \
    "$2" "$3" "$1" "$4"
}
scenario loop-running
list "$healthy_pod" "$(loop_pod '{"running":{"startedAt":"2026-09-25T17:59:30Z"}}' false 21 2026-09-25T17:55:00Z)" >"$FAKE/pods.json"
run
expect "a crash loop caught while the container runs" 1 "FAILING Pod backstage/db-4 container=postgres reason=RestartLoop restarts=21"

recently_terminated_pod='{"metadata":{"namespace":"backstage","name":"db-4"},"status":{"phase":"Running","containerStatuses":[{"name":"postgres","ready":false,"restartCount":21,"state":{"terminated":{"exitCode":1,"finishedAt":"2026-09-25T17:59:50.123456Z"}}}]}}'
scenario loop-terminated
list "$recently_terminated_pod" >"$FAKE/pods.json"
run
expect "a crash loop caught just after a crash" 1 "FAILING Pod backstage/db-4 container=postgres reason=RestartLoop restarts=21"

scenario recently-preempted
list "$(jq -c '.status.phase = "Failed" | .status.reason = "Preempting"' <<<"$recently_terminated_pod")" >"$FAKE/pods.json"
run
expect "a preempted pod cannot restart" 0 "PLATFORM-HEALTH=OK"
grep -qF 'reason=RestartLoop' "$tmp/out" && fail "a preempted pod must not emit a restart-loop finding"

scenario loop-waiting
list "$(loop_pod '{"waiting":{"reason":"CrashLoopBackOff"}}' false 21 2026-09-25T17:55:00Z)" >"$FAKE/pods.json"
run
expect "the waiting reason still names the finding" 1 "FAILING Pod backstage/db-4 container=postgres reason=CrashLoopBackOff restarts=21"
expect "one container is reported once" 1 "PLATFORM-HEALTH=UNHEALTHY failing=1"

scenario restarted-long-ago
list "$(loop_pod '{"running":{"startedAt":"2026-09-20T10:00:05Z"}}' true 7 2026-09-20T10:00:00Z)" "$(loop_pod '{"running":{"startedAt":"2026-09-25T17:00:05Z"}}' false 7 2026-09-25T17:00:00Z)" >"$FAKE/pods.json"
run
expect "old restarts are not a loop" 0 "PLATFORM-HEALTH=OK"

scenario restarted-recently-and-ready
list "$(loop_pod '{"running":{"startedAt":"2026-09-25T17:55:05Z"}}' true 21 2026-09-25T17:55:00Z)" >"$FAKE/pods.json"
run
expect "a ready container is not a loop" 0 "PLATFORM-HEALTH=OK"

scenario few-restarts
list "$(loop_pod '{"running":{"startedAt":"2026-09-25T17:59:30Z"}}' false 2 2026-09-25T17:55:00Z)" >"$FAKE/pods.json"
run
expect "two restarts are below the loop threshold" 0 "PLATFORM-HEALTH=OK"

scenario completed-normally
list '{"metadata":{"namespace":"apps","name":"migrate-1"},"status":{"phase":"Succeeded","initContainerStatuses":[{"name":"init","ready":true,"restartCount":0,"state":{"terminated":{"exitCode":0,"reason":"Completed","finishedAt":"2026-09-25T17:59:00Z"}}}],"containerStatuses":[{"name":"job","ready":false,"restartCount":0,"state":{"terminated":{"exitCode":0,"reason":"Completed","finishedAt":"2026-09-25T17:59:30Z"}}}]}}' >"$FAKE/pods.json"
run
expect "a completed container is not a loop" 0 "PLATFORM-HEALTH=OK"

# A job that failed three times and then succeeded is finished work, however recent.
scenario retried-then-succeeded
list '{"metadata":{"namespace":"apps","name":"job-1"},"status":{"phase":"Succeeded","containerStatuses":[{"name":"job","ready":false,"restartCount":3,"state":{"terminated":{"exitCode":0,"reason":"Completed","finishedAt":"2026-09-25T17:59:30Z"}},"lastState":{"terminated":{"exitCode":1,"finishedAt":"2026-09-25T17:58:00Z"}}}]}}' >"$FAKE/pods.json"
run
expect "a retried job that succeeded is not a loop" 0 "PLATFORM-HEALTH=OK"

# Unknown is what every object reports mid-reconcile; it must never fail a tick during a deploy.
scenario progressing
list "$(ready Kustomization flux-system infrastructure Unknown Progressing)" >"$FAKE/kustomizations.json"
run
expect "reconciling is not failing" 0 "PROGRESSING Kustomization flux-system/infrastructure"

# A deploy updates one layer, and every later one waits for it with Ready=False. That is no fault.
waiting() { # <name> <time since when it waits>
  printf '{"kind":"Kustomization","metadata":{"namespace":"flux-system","name":"%s"},"status":{"conditions":[{"type":"Ready","status":"False","reason":"DependencyNotReady","lastTransitionTime":"%s"}]}}' "$1" "$2"
}
scenario deploying
list "$(ready Kustomization flux-system infrastructure Unknown Progressing)" "$(waiting apps 2026-09-25T17:30:00Z)" >"$FAKE/kustomizations.json"
run
expect "waiting for another layer is not failing" 0 "PROGRESSING Kustomization flux-system/apps reason=DependencyNotReady"

# The layer it waits for is still a finding, and the only one.
list "$(ready Kustomization flux-system infrastructure False BuildFailed)" "$(waiting apps 2026-09-25T17:55:00Z)" >"$FAKE/kustomizations.json"
run
expect "the cause of a wait is found" 1 "FAILING Kustomization flux-system/infrastructure reason=BuildFailed"
expect "a waiting layer is not counted as a second fault" 1 "PLATFORM-HEALTH=UNHEALTHY failing=1"

# A wait that never ends has a cause nothing else reports, such as a layer that is missing.
list "$(waiting apps 2026-09-25T17:29:59Z)" >"$FAKE/kustomizations.json"
run
expect "an endless wait fails" 1 "FAILING Kustomization flux-system/apps reason=DependencyNotReady"

# Without a time nobody can say how long it has waited.
list "$(ready Kustomization flux-system apps False DependencyNotReady)" >"$FAKE/kustomizations.json"
run
expect "a wait without a time fails" 1 "FAILING Kustomization flux-system/apps reason=DependencyNotReady"

scenario suspended
printf '{"items":[{"kind":"Kustomization","metadata":{"namespace":"flux-system","name":"apps"},"spec":{"suspend":true},"status":{"conditions":[{"type":"Ready","status":"True"}]}}]}' >"$FAKE/kustomizations.json"
run
expect "a suspension is reported" 0 "SUSPENDED Kustomization flux-system/apps"
grep -qF deploy-fence "$tmp/out" && fail "a suspension with no owner annotation must not name a deploy fence"

# A deploy fence names the annotation and never its value, which identifies a run.
scenario fenced
list \
  '{"kind":"Kustomization","metadata":{"namespace":"flux-system","name":"flux-system","annotations":{"platform.devantler.tech/ghcr-policy-parent-owner":"holder-value"}},"spec":{"suspend":true},"status":{"conditions":[{"type":"Ready","status":"True"}]}}' \
  '{"kind":"Kustomization","metadata":{"namespace":"flux-system","name":"infrastructure","annotations":{"platform.devantler.tech/ghcr-policy-handoff-owner":"holder-value"}},"spec":{"suspend":true},"status":{"conditions":[{"type":"Ready","status":"True"}]}}' \
  '{"kind":"Kustomization","metadata":{"namespace":"flux-system","name":"apps","annotations":{"example.com/other":"holder-value"}},"spec":{"suspend":true},"status":{"conditions":[{"type":"Ready","status":"True"}]}}' \
  >"$FAKE/kustomizations.json"
run
expect "the parent fence is named" 0 "SUSPENDED Kustomization flux-system/flux-system deploy-fence=ghcr-policy-parent-owner"
expect "the child fence is named" 0 "SUSPENDED Kustomization flux-system/infrastructure deploy-fence=ghcr-policy-handoff-owner (held by a deploy: never resume by hand)"
grep -qxF "SUSPENDED Kustomization flux-system/apps" "$tmp/out" || fail "an unrelated annotation must not read as a deploy fence"
grep -qF holder-value "$tmp/out" && fail "the fence owner value must never be printed"

# Every way a read can fail is UNKNOWN, never healthy.
scenario refused
touch "$FAKE/kustomizations.fail"
run
expect "refused read" 2 "PLATFORM-HEALTH=UNKNOWN unreadable=1"

scenario empty
list >"$FAKE/kustomizations.json"
run
expect "no Kustomization at all" 2 "UNREADABLE kustomizations: the read returned nothing"

scenario nosources
list >"$FAKE/ocirepositories.json"
run
expect "no Flux source at all" 2 "UNREADABLE sources: the read returned nothing"

scenario nopods
list >"$FAKE/pods.json"
run
expect "no pod at all" 2 "UNREADABLE pods: the read returned nothing"

scenario garbage
printf 'error: You must be logged in to the server\n' >"$FAKE/pods.json"
run
expect "a non-JSON response" 2 "UNREADABLE pods: the response is not a list"

scenario notlist
printf '{"kind":"Status","status":"Failure"}' >"$FAKE/ocirepositories.json"
run
expect "a JSON response that is not a list" 2 "UNREADABLE sources: the response is not a list"

# A visibly broken surface is never masked by an unreadable one.
scenario mixed
touch "$FAKE/kustomizations.fail"
list "$crashloop_pod" >"$FAKE/pods.json"
run
expect "known failure beats an unknown" 1 "PLATFORM-HEALTH=UNHEALTHY failing=1"
grep -qF "UNREADABLE kustomizations" "$tmp/out" || fail "the unreadable surface must still be reported beside the failure"

# 🔴 A stored Ready=True outlives its controller: every object above stays green while nothing applies.
scenario controller-down
deployments source-controller:1:1 kustomize-controller:0:0 helm-controller:2:2 notification-controller:2:2 >"$FAKE/deployments.json"
run
expect "a controller scaled to zero" 1 "FAILING Deployment flux-system/kustomize-controller reason=scaled-to-zero"

scenario controller-missing
deployments source-controller:1:1 kustomize-controller:2:2 notification-controller:2:2 >"$FAKE/deployments.json"
run
expect "a deleted controller" 1 "FAILING Deployment flux-system/helm-controller reason=missing"

scenario controller-unavailable
deployments source-controller:1:0 kustomize-controller:2:2 helm-controller:2:2 notification-controller:2:2 >"$FAKE/deployments.json"
run
expect "a controller with no available replica" 1 "FAILING Deployment flux-system/source-controller reason=unavailable"

scenario neverpull
list '{"metadata":{"namespace":"apps","name":"web-2"},"status":{"phase":"Pending","containerStatuses":[{"name":"web","restartCount":0,"state":{"waiting":{"reason":"ErrImageNeverPull"}}}]}}' >"$FAKE/pods.json"
run
expect "an image that may never be pulled" 1 "FAILING Pod apps/web-2 container=web reason=ErrImageNeverPull"

# One malformed object must neither pass as healthy nor hide a failing object after it.
malformed_ks='{"kind":"Kustomization","metadata":{"namespace":"flux-system","name":"odd"},"status":{"conditions":"not-a-list"}}'
scenario malformed
list "$malformed_ks" "$(ready Kustomization flux-system apps True)" >"$FAKE/kustomizations.json"
run
expect "a malformed object is unknown" 2 "MALFORMED kustomizations flux-system/odd"

scenario malformed-then-failing
list "$malformed_ks" "$(ready Kustomization flux-system infrastructure False BuildFailed)" >"$FAKE/kustomizations.json"
run
expect "a failing object after a malformed one is still found" 1 "FAILING Kustomization flux-system/infrastructure reason=BuildFailed"

# 🔴 platform#4198: the gateway controller stopped applying routes. Flux, the pods and every
# stored condition stayed green, so only the route status lagging its spec shows it.
scenario gateway-frozen
list "$(route observability coroot 6 5 2026-09-25T17:12:00Z)" "$(route umami umami-umami 117 116 2026-09-25T17:29:00.123456Z)" >"$FAKE/httproutes.json"
run
expect "a route the gateway stopped applying" 1 "FAILING HTTPRoute observability/coroot reason=gateway-not-applying generation=6 applied=5"
expect "fractional managed-field times parse" 1 "FAILING HTTPRoute umami/umami-umami reason=gateway-not-applying generation=117 applied=116"
expect "frozen gateway verdict" 1 "PLATFORM-HEALTH=UNHEALTHY failing=2"

# The seconds after an edit are progress, not a failure: every deploy passes through them. The
# status manager's newer entry is not a spec change, so it must not reset the clock either way.
scenario gateway-catching-up
list "$(route observability coroot 6 5 2026-09-25T17:55:00Z)" >"$FAKE/httproutes.json"
run
expect "a fresh lag is progress" 0 "PROGRESSING HTTPRoute observability/coroot"

# A metadata-only edit after the stall must not restart the grace period, or repeated label or
# annotation edits would keep a stalled route PROGRESSING forever.
scenario gateway-frozen-relabelled
list "$(route observability coroot 6 5 2026-09-25T17:12:00Z 2026-09-25T17:58:00Z)" >"$FAKE/httproutes.json"
run
expect "a metadata-only edit does not reset the clock" 1 "FAILING HTTPRoute observability/coroot reason=gateway-not-applying generation=6 applied=5"

# One parent that never observed the route must not hide behind one that did.
scenario gateway-unobserved-parent
list "$(route observability coroot 6 unobserved-parent 2026-09-25T17:12:00Z)" >"$FAKE/httproutes.json"
run
expect "an unobserved parent is not applying" 1 "FAILING HTTPRoute observability/coroot reason=gateway-not-applying generation=6 applied=none"

# A declared parent whose controller stopped may write no status entry at all; scanning only the
# entries that exist would read the route as current.
scenario gateway-missing-parent
list "$(route observability coroot 6 missing-parent 2026-09-25T17:12:00Z)" >"$FAKE/httproutes.json"
run
expect "a declared parent with no status entry" 1 "FAILING HTTPRoute observability/coroot reason=gateway-not-applying generation=6 applied=none"

# A current status that rejects the route is live breakage, not lag: the gateway will not serve it.
scenario gateway-rejected
list "$(route observability coroot 6 rejected 2026-09-25T17:59:00Z)" >"$FAKE/httproutes.json"
run
expect "a route the gateway rejected" 1 "FAILING HTTPRoute observability/coroot reason=route-rejected conditions=Accepted/NotAllowedByListeners"

# Two parents that differ only by port are two parents; one current entry must not satisfy both.
scenario gateway-other-port
list "$(route observability coroot 6 other-port 2026-09-25T17:12:00Z)" >"$FAKE/httproutes.json"
run
expect "a parent differing only by port" 1 "FAILING HTTPRoute observability/coroot reason=gateway-not-applying generation=6 applied=none"

# A current rejection is breakage now, even while another parent is still inside the grace period.
scenario gateway-rejected-while-lagging
list "$(route observability coroot 6 rejected-and-lag 2026-09-25T17:59:00Z)" >"$FAKE/httproutes.json"
run
expect "a rejection beside a lagging parent" 1 "FAILING HTTPRoute observability/coroot reason=route-rejected conditions=ResolvedRefs/BackendNotFound"

# A current rejection is live breakage even when another condition on that parent is stale.
scenario gateway-rejected-mixed-generations
list "$(route observability coroot 6 rejected-mixed 2026-09-25T17:59:00Z)" >"$FAKE/httproutes.json"
run
expect "a current rejection beside a stale condition" 1 "FAILING HTTPRoute observability/coroot reason=route-rejected conditions=Accepted/NotAllowedByListeners"

# A route declaring no parent is attached to no gateway, so none is expected to apply it.
scenario unattached-route
list "$(route observability coroot 6 6 2026-09-25T12:00:00Z)" "$(route tenant draft 1 unattached 2026-09-25T17:00:00Z)" >"$FAKE/httproutes.json"
run
expect "an unattached route" 0 "PLATFORM-HEALTH=OK"
grep -qF "tenant/draft" "$tmp/out" && fail "a route with no parentRefs was reported"

scenario gateway-never-applied
list "$(route tenant web 1 none 2026-09-25T17:00:00Z)" >"$FAKE/httproutes.json"
run
expect "a route the gateway never accepted" 1 "FAILING HTTPRoute tenant/web reason=gateway-not-applying generation=1 applied=none"

scenario noroutes
list >"$FAKE/httproutes.json"
run
expect "no HTTPRoute at all" 2 "UNREADABLE httproutes: the read returned nothing"

scenario badclock
set +e
PLATFORM_HEALTH_NOW='1; halt' KUBECTL="$tmp/kubectl" "$checker" --context prod-ctx >"$tmp/out" 2>"$tmp/err"
rc=$?
set -e
if [ "$rc" -ne 2 ] || ! grep -qF "must be a Unix timestamp" "$tmp/err"; then
  cat "$tmp/out" "$tmp/err" >&2
  fail "a non-numeric clock must be refused before it reaches jq, rc=$rc"
fi

# Without --context the context is resolved through the SAME kubectl override, choosing the scoped one.
runresolve() {
  set +e
  PLATFORM_HEALTH_NOW="$now" KUBECTL="$tmp/kubectl" "$checker" >"$tmp/out" 2>"$tmp/err"
  rc=$?
  set -e
}
scenario resolve
runresolve
expect "the context resolves through the kubectl override" 0 "PLATFORM-HEALTH=OK"

scenario resolve-fails
touch "$FAKE/config.fail"
runresolve
expect "an unreadable kubeconfig is unknown" 2 "PLATFORM-HEALTH=UNKNOWN (no prod context resolved)"

completed=1
echo "platform-live-health test: OK"
