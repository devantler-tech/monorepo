package main

import (
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

func TestLauncherScopesReadsAndRefusesAnUnstableSchedule(t *testing.T) {
	bin := t.TempDir()
	write := func(name, contents string) {
		t.Helper()
		if err := os.WriteFile(filepath.Join(bin, name), []byte(contents), 0700); err != nil {
			t.Fatal(err)
		}
	}
	write("kubectl", fakeKubectl)
	write("go", fakeGo)
	t.Setenv("PATH", bin+string(os.PathListSeparator)+os.Getenv("PATH"))
	t.Setenv("AUDIT_FIXTURE", bin)

	for _, test := range []struct {
		name, behavior, want string
		exit                 int
		readReports          bool
	}{
		{"stable scope", "stable", "\"context\":\"scoped-prod\"", 1, true},
		{"missing scoped context", "admin", "production context is not scoped", 2, false},
		{"incomplete Job", "incomplete", "could not read the reconciled schedule job", 2, false},
		{"schedule replaced", "replaced", "schedule source changed while reading reports", 2, true},
		{"scheduled reader preserves the Job completion across later reconciliation", "pod", "\"context\":\"cluster-reader@prod\"", 1, true},
		{"pending reconciliation", "pod-reconciling", "could not read the reconciled schedule pod", 2, false},
		{"Job access refused", "pod-job-denied", "could not read the reconciled schedule pod", 2, false},
		{"wrong Pod owner", "pod-wrong-owner", "could not read the reconciled schedule pod", 2, false},
		{"Pod belongs to a previous Job", "pod-stale-owner", "could not read the reconciled schedule pod", 2, false},
		{"Pod configuration differs from the Job", "pod-wrong-config", "could not read the reconciled schedule pod", 2, false},
		{"Pod finished after the Job", "pod-late", "could not read the reconciled schedule pod", 2, false},
		{"missing Pod", "pod-absent", "could not read the reconciled schedule pod", 2, false},
		{"Pod replaced", "pod-changed", "schedule source changed while reading reports", 2, true},
		{"Job replaced", "pod-job-changed", "could not recheck the reconciled schedule pod", 2, true},
	} {
		t.Run(test.name, func(t *testing.T) {
			t.Setenv("AUDIT_BEHAVIOR", test.behavior)
			called := filepath.Join(bin, "called")
			_ = os.Remove(called)
			cmd := exec.Command("bash", "../kagent-schedule-audit.sh", "2026-12-20T15:40:00Z")
			output, err := cmd.CombinedOutput()
			exit, ok := err.(*exec.ExitError)
			if !ok || exit.ExitCode() != test.exit || !strings.Contains(string(output), test.want) {
				t.Fatalf("launcher result = %v, %s", err, output)
			}
			if test.exit == 2 && strings.Contains(string(output), "\"context\"") {
				t.Fatal("launcher emitted a verdict from an unverified snapshot")
			}
			_, err = os.Stat(called)
			if test.readReports != (err == nil) {
				t.Fatalf("called = %t, want %t", err == nil, test.readReports)
			}
		})
	}
}

const fakeKubectl = `#!/usr/bin/env bash
set -euo pipefail
if [[ $* == 'config view -o json' ]]; then
  user=oidc-user
  context=scoped-prod
  if [[ $AUDIT_BEHAVIOR == admin ]]; then user=admin; fi
  if [[ $AUDIT_BEHAVIOR == pod* ]]; then
    user=cluster-reader
    context=cluster-reader@prod
  fi
  printf '{"contexts":[{"name":"%s","context":{"cluster":"prod","user":"%s"}}]}\n' "$context" "$user"
  exit 0
fi
complete=1
uid=first
confirmed=2026-12-19T15:34:56Z
schedule='{"containers":[{"name":"schedule","env":[
  {"name":"EXECUTION_TIMEOUT","value":"14400s"},
  {"name":"SCHEDULE_ENTRIES","value":"agentic-engineer-openai-api|agentic-engineer-openai-api|20 * * * *|false"},
  {"name":"TIME_ZONE","value":"Europe/Copenhagen"},
  {"name":"UNRELATED","value":"fixture-must-not-leave-the-source"}
]}]}'
if [[ $AUDIT_BEHAVIOR == pod* ]]; then
  revision=latest@sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef
  case "$*" in
    '--context cluster-reader@prod --request-timeout=12s -n flux-system get kustomization infrastructure-services -o json')
      reconciling=False
      if [[ $AUDIT_BEHAVIOR == pod-reconciling ]]; then reconciling=True; fi
      cat <<EOF
{"metadata":{"namespace":"flux-system","name":"infrastructure-services","generation":1,"uid":"$uid"},
"spec":{"wait":true,"path":"providers/hetzner/infrastructure/services","sourceRef":{"kind":"OCIRepository","name":"flux-system"}},
"status":{"observedGeneration":1,"conditions":[{"type":"Ready","status":"True","observedGeneration":1},
{"type":"Reconciling","status":"$reconciling","observedGeneration":1}],
"inventory":{"entries":[{"id":"agentic-engineer_agent-schedules_batch_Job","v":"v1"}]},
"lastAppliedRevision":"$revision","lastAttemptedRevision":"$revision","history":[
{"digest":"fixture","firstReconciled":"2026-12-20T14:30:00Z","lastReconciledStatus":"ReconciliationSucceeded","metadata":{"revision":"$revision"}}]}}
EOF
      exit 0
      ;;
    '--context cluster-reader@prod --request-timeout=12s -n agentic-engineer get job agent-schedules -o json')
      if [[ $AUDIT_BEHAVIOR == pod-job-denied ]]; then exit 1; fi
      uid=job
      if [[ $AUDIT_BEHAVIOR == pod-job-changed && -e $AUDIT_FIXTURE/called ]]; then uid=second; fi
      ;;
    '--context cluster-reader@prod --request-timeout=12s -n agentic-engineer get pods -l batch.kubernetes.io/job-name=agent-schedules -o json')
      if [[ $AUDIT_BEHAVIOR == pod-absent ]]; then printf '%s\n' '{"items":[]}'; exit 0; fi
      if [[ $AUDIT_BEHAVIOR == pod-changed && -e $AUDIT_FIXTURE/called ]]; then uid=second; fi
      owner=job
      label_owner=job
      finished=2026-12-19T15:34:54Z
      if [[ $AUDIT_BEHAVIOR == pod-wrong-owner ]]; then owner=unrelated; fi
      if [[ $AUDIT_BEHAVIOR == pod-stale-owner ]]; then owner=previous; label_owner=previous; fi
      if [[ $AUDIT_BEHAVIOR == pod-wrong-config ]]; then schedule=${schedule/14400s/18000s}; fi
      if [[ $AUDIT_BEHAVIOR == pod-late ]]; then finished=2026-12-19T15:35:00Z; fi
      cat <<EOF
{"items":[{"kind":"Pod","apiVersion":"v1","metadata":{"namespace":"agentic-engineer","uid":"$uid",
"ownerReferences":[{"kind":"Job","apiVersion":"batch/v1","name":"agent-schedules","controller":true,"uid":"$owner"}],
"labels":{"batch.kubernetes.io/job-name":"agent-schedules","batch.kubernetes.io/controller-uid":"$label_owner"}},
"spec":$schedule,"status":{"phase":"Succeeded","containerStatuses":[{"name":"schedule",
"state":{"terminated":{"exitCode":0,"finishedAt":"$finished"}}}]}}]}
EOF
      exit 0
      ;;
    *) exit 99 ;;
  esac
else
  [[ $* == '--context scoped-prod --request-timeout=12s -n agentic-engineer get job agent-schedules -o json' ]]
fi
if [[ $AUDIT_BEHAVIOR == incomplete ]]; then complete=0; fi
if [[ $AUDIT_BEHAVIOR == replaced && -e $AUDIT_FIXTURE/called ]]; then uid=second; fi
cat <<EOF
{"apiVersion":"batch/v1","kind":"Job","metadata":{"namespace":"agentic-engineer","name":"agent-schedules","uid":"$uid"},
"status":{"succeeded":$complete,"completionTime":"$confirmed"},
"spec":{"template":{"spec":$schedule}}}
EOF
`

const fakeGo = `#!/usr/bin/env bash
set -euo pipefail
[[ $1 == -C && $2 == */kagent-schedule-audit-go && $3 == build && $4 == -o && $6 == . ]]
cat >"$5" <<'BIN'
#!/usr/bin/env bash
set -euo pipefail
context=scoped-prod
source=job
confirmed=2026-12-19T15:34:56Z
if [[ $AUDIT_BEHAVIOR == pod* ]]; then
  context=cluster-reader@prod
  source=pod
fi
[[ $1 == -reader && $2 == */kagent-lane-runs.sh && $3 == -context && $4 == "$context" &&
   $5 == -as-of && $6 == 2026-12-20T15:40:00Z && $KUBECTL == kubectl &&
   $7 == -source && $8 == "$source" ]]
jq -e --arg confirmed "$confirmed" 'keys == ["CONFIRMED_FROM","EXECUTION_TIMEOUT","SCHEDULE_ENTRIES","TIME_ZONE"] and
       .CONFIRMED_FROM == $confirmed and .TIME_ZONE == "Europe/Copenhagen"' >/dev/null
touch "$AUDIT_FIXTURE/called"
printf '{"context":"%s"}\n' "$context"
exit 1
BIN
chmod +x "$5"
`
