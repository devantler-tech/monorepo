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
	write("flux", fakeFlux)
	t.Setenv("PATH", bin+string(os.PathListSeparator)+os.Getenv("PATH"))
	t.Setenv("AUDIT_FIXTURE", bin)

	for _, test := range []struct {
		name, behavior, want string
		exit                 int
		readReports          bool
	}{
		{"stable scope", "stable", "\"context\":\"scoped-prod\"", 1, true},
		{"missing scoped context", "admin", "production context is not scoped", 2, false},
		{"incomplete Job", "incomplete", "could not read the reconciled schedule Job", 2, false},
		{"schedule replaced", "replaced", "schedule source changed while reading reports", 2, true},
		{"scheduled reader", "flux", "\"context\":\"cluster-reader@prod\"", 1, true},
		{"unsigned artifact", "flux-unverified", "could not verify the applied Flux schedule source", 2, false},
		{"unapplied artifact", "flux-unapplied", "could not verify the applied Flux schedule source", 2, false},
		{"needs Flux substitution", "flux-templated", "could not read literal schedule values", 2, false},
		{"source changed", "flux-changed", "schedule source changed while reading reports", 2, true},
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
  if [[ $AUDIT_BEHAVIOR == flux* ]]; then
    user=cluster-reader
    context=cluster-reader@prod
  fi
  printf '{"contexts":[{"name":"%s","context":{"cluster":"prod","user":"%s"}}]}\n' "$context" "$user"
  exit 0
fi
complete=1
uid=first
confirmed=2026-12-19T15:34:56Z
zone=Europe/Copenhagen
if [[ $AUDIT_BEHAVIOR == flux* ]]; then
  revision=latest@sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef
  case "$*" in
    '--context cluster-reader@prod --request-timeout=12s -n flux-system get kustomization infrastructure-services -o json')
      if [[ $AUDIT_BEHAVIOR == flux-changed && -e $AUDIT_FIXTURE/called ]]; then uid=second; fi
      cat <<EOF
{"metadata":{"namespace":"flux-system","name":"infrastructure-services","generation":1,"uid":"$uid"},
"spec":{"wait":true,"path":"providers/hetzner/infrastructure/services","sourceRef":{"kind":"OCIRepository","name":"flux-system"}},
"status":{"observedGeneration":1,"conditions":[{"type":"Ready","status":"True","observedGeneration":1}],
"inventory":{"entries":[{"id":"agentic-engineer_agent-schedules_batch_Job","v":"v1"}]},
"lastAppliedRevision":"$revision","lastAttemptedRevision":"$revision","history":[
{"digest":"fixture","firstReconciled":"2026-12-19T15:34:58Z","lastReconciledStatus":"ReconciliationSucceeded","metadata":{"revision":"$revision"}}]}}
EOF
      exit 0
      ;;
    '--context cluster-reader@prod --request-timeout=12s -n flux-system get ocirepository flux-system -o json')
      verified=True
      if [[ $AUDIT_BEHAVIOR == flux-unverified ]]; then verified=False; fi
      if [[ $AUDIT_BEHAVIOR == flux-unapplied ]]; then revision=latest@sha256:1123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef; fi
      cat <<EOF
{"metadata":{"namespace":"flux-system","name":"flux-system","generation":1,"uid":"source"},
"spec":{"url":"oci://ghcr.io/devantler-tech/platform/manifests","verify":{"provider":"cosign"}},
"status":{"conditions":[{"type":"Ready","status":"True","observedGeneration":1},
{"type":"SourceVerified","status":"$verified","observedGeneration":1}],"artifact":{"revision":"$revision"}}}
EOF
      exit 0
      ;;
    kustomize\ */artifact/providers/hetzner/infrastructure/services)
      [[ -f $2/pull-receipt ]]
      confirmed=2026-12-19T15:34:58Z
      if [[ $AUDIT_BEHAVIOR == flux-templated ]]; then zone='${SUBSTITUTE}'; fi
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
"spec":{"template":{"spec":{"containers":[{"name":"schedule","env":[
  {"name":"EXECUTION_TIMEOUT","value":"14400s"},
  {"name":"SCHEDULE_ENTRIES","value":"agentic-engineer-openai-api|agentic-engineer-openai-api|20 * * * *|false"},
  {"name":"TIME_ZONE","value":"$zone"},
  {"name":"UNRELATED","value":"fixture-must-not-leave-the-Job"}
]}]}}}}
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
if [[ $AUDIT_BEHAVIOR == flux* ]]; then
  context=cluster-reader@prod
  source=flux
  confirmed=2026-12-19T15:34:58Z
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

const fakeFlux = `#!/usr/bin/env bash
set -euo pipefail
[[ $1 == pull && $2 == artifact &&
   $3 == oci://ghcr.io/devantler-tech/platform/manifests@sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef &&
   $4 == --output && $6 == --timeout && $7 == 45s ]]
[[ -d $DOCKER_CONFIG && $DOCKER_CONFIG == */no-registry-credentials && ! -e $DOCKER_CONFIG/config.json ]]
mkdir -p "$5/providers/hetzner/infrastructure/services"
touch "$5/providers/hetzner/infrastructure/services/pull-receipt"
`
