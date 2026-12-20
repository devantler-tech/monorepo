package main

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"os/exec"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"time"
)

const startGrace = 10 * time.Minute

type configuration struct {
	ConfirmedFrom time.Time `json:"CONFIRMED_FROM"`
	Zone          string    `json:"TIME_ZONE"`
	Timeout       string    `json:"EXECUTION_TIMEOUT"`
	Entries       string    `json:"SCHEDULE_ENTRIES"`
}

type schedule struct {
	name, role           string
	minutes, hours, days []bool
}

type verdict struct {
	Agent    string    `json:"agent"`
	Slot     time.Time `json:"scheduled_at"`
	State    string    `json:"state"`
	Selector string    `json:"run,omitempty"`
	Outcome  string    `json:"outcome,omitempty"`
	Refusal  string    `json:"refusal,omitempty"`
}

type result struct {
	Source        string    `json:"source"`
	Evidence      string    `json:"evidence"`
	AsOf          time.Time `json:"as_of"`
	ConfirmedFrom time.Time `json:"confirmed_from"`
	Latest        []verdict `json:"latest_slots"`
	Mature        []verdict `json:"mature_slots"`
}

type lookup func(command, selector, role string) (string, error)

type store struct {
	read  lookup
	index map[string][]time.Time
	err   map[string]bool
}

var identity = regexp.MustCompile("^agent(?:ic-engineer|-improver)-[a-z0-9]+(?:-[a-z0-9]+)*$")

func field(text string, min, max int) ([]bool, error) {
	out := make([]bool, max+1)
	switch {
	case text == "*":
		for n := min; n <= max; n++ {
			out[n] = true
		}
	case strings.HasPrefix(text, "*/"):
		step, err := strconv.Atoi(text[2:])
		if err != nil || step < 1 || step > max-min+1 {
			return nil, errors.New("invalid scheduled step")
		}
		for n := min; n <= max; n += step {
			out[n] = true
		}
	default:
		for _, part := range strings.Split(text, ",") {
			n, err := strconv.Atoi(part)
			if err != nil || n < min || n > max || out[n] {
				return nil, errors.New("invalid scheduled value")
			}
			out[n] = true
		}
	}
	return out, nil
}

func parseSchedule(line string) (schedule, bool, error) {
	parts := strings.Split(line, "|")
	if len(parts) != 4 || parts[0] != parts[1] || !identity.MatchString(parts[0]) {
		return schedule{}, false, errors.New("invalid schedule identity")
	}
	switch parts[3] {
	case "false":
	case "true", "absent":
		return schedule{}, false, nil
	default:
		return schedule{}, false, errors.New("invalid scheduling state")
	}
	fields := strings.Fields(parts[2])
	if len(fields) != 5 || fields[2] != "*" || fields[3] != "*" {
		return schedule{}, false, errors.New("unsupported schedule expression")
	}
	minutes, minuteErr := field(fields[0], 0, 59)
	hours, hourErr := field(fields[1], 0, 23)
	days, dayErr := field(fields[4], 0, 6)
	if err := errors.Join(minuteErr, hourErr, dayErr); err != nil {
		return schedule{}, false, err
	}
	role := "agentic-engineer"
	if strings.HasPrefix(parts[0], "agent-improver-") {
		role = "agent-improver"
	}
	return schedule{parts[0], role, minutes, hours, days}, true, nil
}

func latest(s schedule, until time.Time, zone *time.Location) (time.Time, error) {
	for minute := until.UTC().Truncate(time.Minute); !minute.Before(until.Add(-8 * 24 * time.Hour)); minute = minute.Add(-time.Minute) {
		if s.matches(minute.In(zone)) {
			return minute, nil
		}
	}
	return time.Time{}, errors.New("no scheduled slot in observed policy horizon")
}

func (s schedule) matches(local time.Time) bool {
	return s.minutes[local.Minute()] && s.hours[local.Hour()] && s.days[local.Weekday()]
}

func (s schedule) startWindowEnd(slot time.Time, zone *time.Location) time.Time {
	end := slot.Add(startGrace)
	for minute := slot.Add(time.Minute); minute.Before(end); minute = minute.Add(time.Minute) {
		if s.matches(minute.In(zone)) {
			return minute
		}
	}
	return end
}

func parseSelector(value string) (time.Time, error) {
	return time.Parse("2006-01-02/150405", value)
}

func (s *store) slotRuns(role string, at, end, now time.Time) ([]time.Time, bool) {
	var candidates []time.Time
	first := at.UTC().Format(time.DateOnly)
	last := end.Add(-time.Nanosecond)
	if last.After(now) {
		last = now
	}
	lastDay := last.UTC().Format(time.DateOnly)
	days := []string{first}
	if lastDay != first {
		days = append(days, lastDay)
	}
	for _, day := range days {
		key := role + "/" + day
		if _, cached := s.index[key]; !cached {
			text, err := s.read("list", day, role)
			s.index[key] = nil
			s.err[key] = err != nil
			for _, selector := range strings.Fields(text) {
				start, err := parseSelector(selector)
				if err != nil || start.Format(time.DateOnly) != day || slices.Contains(s.index[key], start) {
					s.err[key] = true
					continue
				}
				s.index[key] = append(s.index[key], start)
			}
		}
		if s.err[key] {
			return nil, false
		}
		for _, start := range s.index[key] {
			if !start.Before(at) && start.Before(end) && !start.After(now) {
				candidates = append(candidates, start)
			}
		}
	}
	slices.SortFunc(candidates, time.Time.Compare)
	return candidates, true
}

type reportSummary struct {
	agent            string
	start            time.Time
	outcome, refusal string
}

func summary(report string, now time.Time) (reportSummary, bool) {
	lines := bufio.NewScanner(strings.NewReader(report))
	fields := map[string]string{}
	for line := 0; line < 48 && lines.Scan(); line++ {
		text := lines.Text()
		if strings.HasPrefix(text, "## ") {
			break // The final message and other free text do not carry harness metadata.
		}
		for _, key := range []string{"Agent", "Started", "Ended", "Outcome", "Refusal", "Codex error"} {
			if value, ok := strings.CutPrefix(text, "- "+key+": "); ok {
				if _, exists := fields[key]; exists {
					return reportSummary{}, false
				}
				fields[key] = strings.TrimSpace(value)
			}
		}
	}
	agent, registered := strings.CutPrefix(fields["Agent"], "agentic-engineer/")
	start, startErr := time.Parse(time.RFC3339, fields["Started"])
	end, endErr := time.Parse(time.RFC3339, fields["Ended"])
	if !registered || !identity.MatchString(agent) || startErr != nil || endErr != nil || end.Before(start) || end.After(now) {
		return reportSummary{}, false
	}
	run := reportSummary{agent: agent, start: start.UTC()}
	switch fields["Outcome"] {
	case "completed", "failed", "cancelled":
		run.outcome = fields["Outcome"]
	case "failed: the run lost its role's memory":
		run.outcome = "failed"
		run.refusal = "role-memory-lease-lost"
	default:
		return reportSummary{}, false
	}
	if run.outcome == "failed" && run.refusal == "" {
		switch {
		case fields["Refusal"] == "credit-or-spend-limit":
			run.refusal = "credit-or-spend-limit"
		case fields["Codex error"] == "usage_limit_exceeded":
			run.refusal = "usage-limit-exceeded"
		}
	}
	return run, true
}

func (s *store) evaluate(entry schedule, slot, windowEnd, now time.Time, timeout time.Duration) verdict {
	answer := verdict{Agent: entry.name, Slot: slot, State: "WAITING_FOR_REPORT"}
	mature := !now.Before(slot.Add(timeout + startGrace))
	if mature {
		answer.State = "NO_MATCHING_TERMINAL_REPORT"
	}
	starts, complete := s.slotRuns(entry.role, slot, windowEnd, now)
	if !complete {
		answer.State = "SOURCE_UNVERIFIED"
		return answer
	}
	var maybeMissing bool
	for _, start := range starts {
		selector := start.Format("2006-01-02/150405")
		text, err := s.read("report", selector, entry.role)
		report, valid := summary(text, now)
		if err != nil || !valid || !report.start.Equal(start) {
			maybeMissing = true
			continue
		}
		if report.agent != entry.name {
			continue
		}
		if answer.Selector != "" {
			answer.State, answer.Selector, answer.Outcome, answer.Refusal = "AMBIGUOUS_REPORT", "", "", ""
			return answer
		}
		answer.Selector, answer.Outcome, answer.Refusal = selector, report.outcome, report.refusal
		answer.State = "RECORDED_NON_SUCCESS"
		if report.outcome == "completed" {
			answer.State = "COMPLETED"
		}
	}
	if maybeMissing && mature {
		answer.State, answer.Selector, answer.Outcome, answer.Refusal = "SOURCE_UNVERIFIED", "", "", ""
	}
	return answer
}

func audit(cfg configuration, now time.Time, read lookup) (result, error) {
	zone, err := time.LoadLocation(cfg.Zone)
	if err != nil || cfg.Zone == "" {
		return result{}, errors.New("invalid scheduler time zone")
	}
	timeout, err := time.ParseDuration(cfg.Timeout)
	if err != nil || timeout <= 0 || timeout > 24*time.Hour {
		return result{}, errors.New("unsupported execution deadline")
	}
	if cfg.ConfirmedFrom.IsZero() || cfg.ConfirmedFrom.After(now) {
		return result{}, errors.New("deployed schedule start is unverified")
	}
	all := result{Source: "deployed", AsOf: now.UTC(), ConfirmedFrom: cfg.ConfirmedFrom.UTC()}
	s := store{read: read, index: map[string][]time.Time{}, err: map[string]bool{}}
	seen := map[string]bool{}
	for _, line := range strings.Split(strings.TrimSpace(cfg.Entries), "\n") {
		entry, active, err := parseSchedule(strings.TrimSpace(line))
		if err != nil {
			return result{}, err
		}
		if !active {
			continue
		}
		if seen[entry.name] {
			return result{}, errors.New("duplicate active schedule")
		}
		seen[entry.name] = true
		current, err := latest(entry, now, zone)
		if err != nil {
			return result{}, err
		}
		due, err := latest(entry, now.Add(-timeout-startGrace), zone)
		if err != nil {
			return result{}, err
		}
		assess := func(slot time.Time) verdict {
			if slot.Before(cfg.ConfirmedFrom) {
				return verdict{Agent: entry.name, Slot: slot, State: "PRE_ROLLOUT_WINDOW_UNVERIFIED"}
			}
			return s.evaluate(entry, slot, entry.startWindowEnd(slot, zone), now, timeout)
		}
		last := assess(current)
		mature := last
		if !current.Equal(due) {
			mature = assess(due)
		}
		all.Latest, all.Mature = append(all.Latest, last), append(all.Mature, mature)
	}
	if len(all.Latest) == 0 {
		return result{}, errors.New("no active schedule declared")
	}
	return all, nil
}

// The terminal slots drive the exit status. Slots still inside the declared
// execution window do not make a healthy producer look late.
func signal(mature []verdict) int {
	unknown := false
	for _, row := range mature {
		switch row.State {
		case "COMPLETED":
		case "RECORDED_NON_SUCCESS", "NO_MATCHING_TERMINAL_REPORT":
			return 1
		default:
			unknown = true
		}
	}
	if unknown || len(mature) == 0 {
		return 2
	}
	return 0
}

func main() {
	reader := flag.String("reader", "", "reviewed kagent-lane-runs.sh path")
	contextName := flag.String("context", "", "scoped kubeconfig context used by the schedule snapshot")
	asOf := flag.String("as-of", time.Now().UTC().Format(time.RFC3339), "UTC observation bound")
	source := flag.String("source", "", "schedule input evidence (job or flux)")
	flag.Parse()
	const maxConfigurationBytes = 64 * 1024
	data, readErr := io.ReadAll(io.LimitReader(os.Stdin, maxConfigurationBytes+1))
	decoder := json.NewDecoder(bytes.NewReader(data))
	decoder.DisallowUnknownFields()
	var cfg configuration
	jsonErr := decoder.Decode(&cfg)
	trailingErr := decoder.Decode(new(any))
	now, timeErr := time.Parse(time.RFC3339, *asOf)
	if readErr != nil || len(data) > maxConfigurationBytes || jsonErr != nil || trailingErr != io.EOF || timeErr != nil || now.After(time.Now()) ||
		*reader == "" || *contextName == "" || (*source != "job" && *source != "flux") || flag.NArg() != 0 {
		fmt.Fprintln(os.Stderr, "schedule evidence inputs could not be verified")
		os.Exit(2)
	}
	read := func(command, selector, role string) (string, error) {
		ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
		defer cancel()
		cmd := exec.CommandContext(ctx, "bash", *reader, command, selector, "--store", role, "--context", *contextName)
		b, err := cmd.Output()
		return string(b), err
	}
	observed, err := audit(cfg, now, read)
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(2)
	}
	observed.Evidence = *source
	if err = json.NewEncoder(os.Stdout).Encode(observed); err != nil {
		os.Exit(2)
	}
	os.Exit(signal(observed.Mature))
}
