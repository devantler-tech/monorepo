package main

import (
	"context"
	"errors"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"testing"
	"time"
)

// module writes a module without dependencies whose one test has the given body.
func module(t *testing.T, body string) string {
	t.Helper()
	dir := t.TempDir()
	source := "package small\n\nimport (\n\t\"os\"\n\t\"os/exec\"\n\t\"strings\"\n\t\"testing\"\n\t\"time\"\n)\n\n" +
		"var _, _, _, _ = os.Args, exec.Command, strings.Contains, time.Sleep\n\nfunc TestSmall(t *testing.T) {\n" + body + "\n}\n"
	for name, content := range map[string]string{"go.mod": "module small\n\ngo 1.26\n", "small_test.go": source} {
		if err := os.WriteFile(filepath.Join(dir, name), []byte(content), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	return dir
}

func nothing(int) (int64, error) { return 0, nil }

func TestVerdicts(t *testing.T) {
	unreadable := func(int) (int64, error) { return 0, errors.New("no ps") }
	large := func(int) (int64, error) { return 3 << 30, nil }
	for name, c := range map[string]struct {
		body    string
		budget  int64
		memory  func(int) (int64, error)
		limit   time.Duration
		verdict string
		code    int
	}{
		"a passing test":    {`if strings.Contains(os.TempDir(), "//") { t.Fatal(os.TempDir()) }`, 2048, memoryOf, time.Minute, "PASS", 0},
		"a failing test":    {`t.Fatal("no")`, 2048, memoryOf, time.Minute, "FAIL", 1},
		"too much memory":   {`time.Sleep(time.Minute)`, 2048, large, time.Minute, "over the budget of 2048 MiB", 3},
		"too many files":    {`time.Sleep(time.Minute)`, 1, nothing, time.Minute, "over the budget of 1 MiB", 3},
		"too much time":     {`time.Sleep(time.Minute)`, 2048, nothing, 2 * time.Second, "STOPPED before it ended", 3},
		"unreadable memory": {`time.Sleep(time.Minute)`, 2048, unreadable, time.Minute, "UNKNOWN: the memory", 2},
	} {
		t.Run(name, func(t *testing.T) {
			folder := t.TempDir()
			dir := module(t, c.body)
			t.Setenv("TMPDIR", folder+"/")
			ctx, cancel := context.WithTimeout(context.Background(), c.limit)
			defer cancel()
			verdict, code := run(ctx, []string{dir, "./..."}, c.budget, c.memory, io.Discard)
			if !strings.Contains(verdict, c.verdict) || code != c.code {
				t.Errorf("%q, %d", verdict, code)
			}
			if left, err := os.ReadDir(folder); err != nil || len(left) != 0 {
				t.Errorf("left behind: %v %v", left, err)
			}
		})
	}
}

// A program that the test started must not outlive it.
func TestNothingKeepsRunning(t *testing.T) {
	mark := filepath.Join(t.TempDir(), "pid")
	dir := module(t, `c := exec.Command("sh", "-c", "echo $$ > `+mark+`; exec sleep 60"); if err := c.Start(); err != nil { t.Fatal(err) }; time.Sleep(time.Minute)`)
	started := func(int) (int64, error) {
		if pid, err := os.ReadFile(mark); err == nil && len(pid) > 1 {
			return 3 << 30, nil
		}
		return 0, nil
	}
	if verdict, code := run(t.Context(), []string{dir, "."}, 2048, started, io.Discard); code != 3 {
		t.Fatal(verdict)
	}
	pid, err := os.ReadFile(mark)
	if err != nil {
		t.Fatal(err)
	}
	var id int
	for _, digit := range strings.TrimSpace(string(pid)) {
		id = id*10 + int(digit-'0')
	}
	for range 50 {
		// The kagent sandbox leaves an ended process in its table as a zombie.
		state, _ := exec.Command("ps", "-o", "stat=", "-p", strconv.Itoa(id)).Output()
		if errors.Is(syscall.Kill(id, 0), syscall.ESRCH) || strings.HasPrefix(string(state), "Z") {
			return
		}
		time.Sleep(100 * time.Millisecond)
	}
	t.Errorf("process %d still runs", id)
}

func TestUsage(t *testing.T) {
	if verdict, code := run(t.Context(), []string{"."}, 1, nothing, io.Discard); code != 2 {
		t.Error(verdict)
	}
}

func TestSumGroup(t *testing.T) {
	if sum, err := sumGroup("  7 100\n 71 900\n  7  24\n", 7); err != nil || sum != 124<<10 {
		t.Error(sum, err)
	}
	for _, list := range []string{"", "7\n", "7 much\n"} {
		if _, err := sumGroup(list, 7); err == nil {
			t.Errorf("%q is accepted", list)
		}
	}
	if sum, err := memoryOf(syscall.Getpgrp()); err != nil || sum == 0 {
		t.Error(sum, err)
	}
}

func TestTheGuideNamesTheProgram(t *testing.T) {
	guide, err := os.ReadFile("../../guides/kagent-sandbox.md")
	if err != nil || !strings.Contains(string(guide), "small-go-test-go . ") {
		t.Error("the kagent sandbox guide does not name the program", err)
	}
}
