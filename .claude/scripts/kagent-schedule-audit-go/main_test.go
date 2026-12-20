package main

import (
	"errors"
	"slices"
	"strings"
	"testing"
	"time"
)

func timestamp(value string) time.Time {
	result, err := time.Parse(time.RFC3339, value)
	if err != nil {
		panic(err)
	}
	return result
}

func TestSchedulesUseLocalTimeAndWeeklyCadence(t *testing.T) {
	zone, err := time.LoadLocation("Europe/Copenhagen")
	if err != nil {
		t.Fatal(err)
	}
	for _, test := range []struct{ line, bound, want string }{
		{"agent-improver-claude-api|agent-improver-claude-api|0 12 * * 1|false", "2026-12-20T15:00:00Z", "2026-12-14T11:00:00Z"},
		{"agentic-engineer-openai-api|agentic-engineer-openai-api|20 * * * *|false", "2026-12-20T15:19:00Z", "2026-12-20T14:20:00Z"},
		{"agentic-engineer-claude-subscription|agentic-engineer-claude-subscription|50 */3 * * *|false", "2026-07-20T14:00:00Z", "2026-07-20T13:50:00Z"},
	} {
		entry, active, err := parseSchedule(test.line)
		if err != nil || !active {
			t.Fatalf("schedule not accepted: %v", err)
		}
		got, err := latest(entry, timestamp(test.bound), zone)
		if err != nil || !got.Equal(timestamp(test.want)) {
			t.Fatalf("slot = %s, %v; want %s", got, err, test.want)
		}
	}
}

func TestIncompleteReadAndNonSuccessAreDistinct(t *testing.T) {
	slot := timestamp("2026-12-20T12:20:00Z")
	now := timestamp("2026-12-20T16:31:00Z")
	entry := schedule{name: "agentic-engineer-openai-api", role: "agentic-engineer"}
	selector := "2026-12-20/122005"
	for _, test := range []struct{ name, index, report, want string }{
		{"completed", selector, "completed", "COMPLETED"},
		{"reported failure", selector, "failed", "RECORDED_NON_SUCCESS"},
		{"empty verified index", "", "", "NO_MATCHING_TERMINAL_REPORT"},
		{"unreadable report", selector, "", "SOURCE_UNVERIFIED"},
		{"partially parsed index", selector + "\ninvalid", "completed", "SOURCE_UNVERIFIED"},
		{"another provider reported", selector, "different", "NO_MATCHING_TERMINAL_REPORT"},
		{"wrong report time", selector, "wrong-time", "SOURCE_UNVERIFIED"},
		{"two matching reports", selector + "\n2026-12-20/122006", "completed", "AMBIGUOUS_REPORT"},
	} {
		t.Run(test.name, func(t *testing.T) {
			s := store{
				index: map[string][]time.Time{},
				err:   map[string]bool{},
				read: func(command, selected, role string) (string, error) {
					if role != entry.role {
						t.Fatalf("wrong role: %s", role)
					}
					if command == "list" {
						return test.index, nil
					}
					if test.report == "" {
						return "", errors.New("unavailable")
					}
					start, err := parseSelector(selected)
					if err != nil {
						return "", err
					}
					name, result := entry.name, test.report
					if result == "different" {
						name, result = "agentic-engineer-claude-api", "completed"
					}
					if result == "wrong-time" {
						start, result = start.Add(time.Minute), "completed"
					}
					return "- Agent: agentic-engineer/" + name + "\n- Started: " + start.Format(time.RFC3339) + "\n- Ended: " + start.Add(time.Minute).Format(time.RFC3339) + "\n- Outcome: " + result, nil
				},
			}
			if got := s.evaluate(entry, slot, slot.Add(startGrace), now, 4*time.Hour); got.State != test.want {
				t.Fatalf("state = %s, want %s", got.State, test.want)
			}
		})
	}
}

func TestWaitingAndMidnightWindow(t *testing.T) {
	slot := timestamp("2026-12-20T23:55:00Z")
	entry := schedule{name: "agentic-engineer-openai-api", role: "agentic-engineer"}
	var readDays []string
	s := store{
		index: map[string][]time.Time{},
		err:   map[string]bool{},
		read: func(command, selector, role string) (string, error) {
			if command == "list" {
				readDays = append(readDays, selector)
				return "", nil
			}
			return "", errors.New("unexpected report read")
		},
	}
	if got := s.evaluate(entry, slot, slot.Add(startGrace), timestamp("2026-12-21T00:01:00Z"), 4*time.Hour); got.State != "WAITING_FOR_REPORT" {
		t.Fatalf("state = %s", got.State)
	}
	if !slices.Equal(readDays, []string{"2026-12-20", "2026-12-21"}) {
		t.Fatalf("dates = %s", readDays)
	}
}

func TestNextFiringDoesNotSatisfyPreviousSlot(t *testing.T) {
	entry, _, err := parseSchedule("agentic-engineer-openai-api|agentic-engineer-openai-api|*/5 * * * *|false")
	if err != nil {
		t.Fatal(err)
	}
	slot := timestamp("2026-12-20T23:55:00Z")
	s := store{
		index: map[string][]time.Time{},
		err:   map[string]bool{},
		read: func(command, selector, role string) (string, error) {
			if command != "list" || selector != "2026-12-20" {
				t.Fatalf("read fell beyond the next slot: %s %s", command, selector)
			}
			return "", nil
		},
	}
	got := s.evaluate(entry, slot, entry.startWindowEnd(slot, time.UTC), timestamp("2026-12-21T04:05:00Z"), 4*time.Hour)
	if got.State != "NO_MATCHING_TERMINAL_REPORT" {
		t.Fatalf("state = %s", got.State)
	}
}

func TestUnsupportedAndInactiveSchedules(t *testing.T) {
	for _, line := range []string{
		"agentic-engineer-openai-api|agentic-engineer-openai-api|20 * 10 * *|false",
		"agentic-engineer-openai-api|agentic-engineer-openai-api|20-50 * * * *|false",
		"agentic-engineer-openai-api|agentic-engineer-claude-api|20 * * * *|false",
	} {
		if _, _, err := parseSchedule(line); err == nil {
			t.Fatalf("unverified expression accepted: %s", line)
		}
	}
	for _, state := range []string{"true", "absent"} {
		if _, active, err := parseSchedule("agentic-engineer-openai-api|agentic-engineer-openai-api|20 * * * *|" + state); err != nil || active {
			t.Fatalf("inactive schedule %s did not stay inactive: %v", state, err)
		}
	}
}

func TestRejectDuplicateReportField(t *testing.T) {
	const report = "- Agent: agentic-engineer/agentic-engineer-openai-api\n- Started: 2026-12-20T12:20:00Z\n- Ended: 2026-12-20T12:21:00Z\n- Outcome: completed\n"
	if _, ok := summary(report+"- Outcome: failed\n", timestamp("2026-12-20T12:45:00Z")); ok {
		t.Fatal("duplicate outcome accepted")
	}
	if _, ok := summary(strings.Replace(report, "agentic-engineer/", "unbound/", 1), timestamp("2026-12-20T12:45:00Z")); ok {
		t.Fatal("unexpected namespace accepted")
	}
}

func TestDeployedScheduleDoesNotClaimPreRolloutCoverage(t *testing.T) {
	cfg := configuration{Zone: "Europe/Copenhagen", Timeout: "14400s",
		Entries: "agent-improver-claude-api|agent-improver-claude-api|0 12 * * 1|false", ConfirmedFrom: timestamp("2026-12-19T15:34:56Z")}
	result, err := audit(cfg, timestamp("2026-12-20T16:00:00Z"), func(_, _, _ string) (string, error) {
		t.Fatal("Pre-rollout slot must not be queried as deployed coverage")
		return "", nil
	})
	if err != nil || len(result.Latest) != 1 || result.Latest[0].State != "PRE_ROLLOUT_WINDOW_UNVERIFIED" {
		t.Fatalf("got %+v, %v", result, err)
	}
}

func TestMatureRowsFailClosed(t *testing.T) {
	for _, trial := range []struct {
		states []string
		want   int
	}{
		{[]string{"COMPLETED"}, 0},
		{[]string{"COMPLETED", "SOURCE_UNVERIFIED"}, 2},
		{[]string{"PRE_ROLLOUT_WINDOW_UNVERIFIED", "RECORDED_NON_SUCCESS"}, 1},
		{[]string{"COMPLETED", "NO_MATCHING_TERMINAL_REPORT"}, 1},
		{nil, 2},
	} {
		var rows []verdict
		for _, state := range trial.states {
			rows = append(rows, verdict{State: state})
		}
		if got := signal(rows); got != trial.want {
			t.Fatalf("signal(%v) = %d, want %d", trial.states, got, trial.want)
		}
	}
}

func TestFixedRefusalSurvivesWithoutTranscript(t *testing.T) {
	const prefix = "# kagent run\n\n- Agent: agentic-engineer/agentic-engineer-claude-api\n- Harness: kagent-native\n- Started: 2026-12-19T23:05:34Z\n- Ended: 2026-12-19T23:05:34Z\n- Outcome: failed\n- Transcript: none\n"
	now := timestamp("2026-12-20T15:00:00Z")
	for _, trial := range []struct{ fact, want string }{
		{"- Refusal: credit-or-spend-limit\n", "credit-or-spend-limit"},
		{"- Codex error: usage_limit_exceeded\n", "usage-limit-exceeded"},
		{"- Refusal: unknown-detail\n", ""},
		{"## Final message\n- Refusal: credit-or-spend-limit\n", ""},
	} {
		got, ok := summary(prefix+trial.fact, now)
		if !ok || got.outcome != "failed" || got.refusal != trial.want {
			t.Fatalf("report refusal = %q, want %q (valid = %t)", got.refusal, trial.want, ok)
		}
	}
}

func TestUnavailableSiblingReportDoesNotProduceMatureGreen(t *testing.T) {
	slot := timestamp("2026-12-20T13:20:00Z")
	entry := schedule{name: "agentic-engineer-openai-api", role: "agentic-engineer"}
	s := store{
		index: map[string][]time.Time{},
		err:   map[string]bool{},
		read: func(command, selector, _ string) (string, error) {
			switch {
			case command == "list":
				return "2026-12-20/132001\n2026-12-20/132003\n", nil
			case selector == "2026-12-20/132001":
				return "- Agent: agentic-engineer/agentic-engineer-openai-api\n- Started: 2026-12-20T13:20:01Z\n- Ended: 2026-12-20T13:23:02Z\n- Outcome: completed\n", nil
			default:
				return "", errors.New("report read failed")
			}
		},
	}
	if got := s.evaluate(entry, slot, slot.Add(startGrace), timestamp("2026-12-20T17:35:00Z"), 4*time.Hour); got.State != "SOURCE_UNVERIFIED" {
		t.Fatalf("partial slot was counted as verified: %s", got.State)
	}
}
