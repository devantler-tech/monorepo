// Command small-go-test runs a small `go test` where files and processes share one memory limit
// (monorepo#5394).
//
// In the kagent sandbox the workspace is held in memory. A Go test's downloads, its build cache and its
// processes all count against the worker's limit, and going over it ends the whole run, not only the
// test. One KSail package needs more than a worker has, another needs a fifth of it, and nothing says
// so beforehand. So this program starts the test, adds up what it uses, and stops it at a budget.
//
//	go run -C <checkout>/.claude/scripts/small-go-test-go . <module directory> <arguments of go test>
//
// Its last line is the verdict, because `go run` replaces the exit code: PASS, FAIL, STOPPED (leave the
// test to CI) or UNKNOWN. Only PASS and FAIL say anything about the code.
package main

import (
	"context"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"time"
)

const (
	budgetMiB = 2048
	timeLimit = 10 * time.Minute
)

func main() {
	os.Exit(guard())
}

// guard runs the test until it ends, is interrupted or takes too long, and prints the verdict.
func guard() int {
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM, syscall.SIGHUP)
	defer stop()
	ctx, cancel := context.WithTimeout(ctx, timeLimit)
	defer cancel()
	verdict, code := run(ctx, os.Args[1:], budgetMiB, memoryOf, os.Stdout)
	fmt.Println("small-go-test:", verdict)
	return code
}

// run tests the module in args[0] with the remaining arguments and returns the verdict and exit code.
func run(ctx context.Context, args []string, budget int64, memory func(group int) (int64, error), out io.Writer) (verdict string, code int) {
	if len(args) < 2 {
		return "UNKNOWN: name the module's directory and at least one package", 2
	}
	// Everything the test writes lies in one folder, which goes away with the test.
	work, err := os.MkdirTemp("", "small-go-test-")
	if err != nil {
		return "UNKNOWN: no folder for the caches: " + err.Error(), 2
	}
	defer func() {
		if err := remove(work); err != nil {
			verdict, code = "UNKNOWN: "+work+" is left behind: "+err.Error(), 2
		}
	}()
	temporary := filepath.Join(work, "tmp")
	if err := os.Mkdir(temporary, 0o700); err != nil {
		return "UNKNOWN: " + err.Error(), 2
	}

	test := exec.Command("go", append([]string{"test", "-p", "2"}, args[1:]...)...)
	test.Dir, test.Stdout, test.Stderr = args[0], out, out
	test.Env = append(os.Environ(), "PWD="+args[0], "GOCACHE="+filepath.Join(work, "cache"), "GOMODCACHE="+filepath.Join(work, "mod"),
		"GOTMPDIR="+temporary, "TMPDIR="+temporary, "CGO_ENABLED=0")
	// A process group of its own, so that all of the test can be stopped.
	test.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	test.WaitDelay = 5 * time.Second
	if err := test.Start(); err != nil {
		return "UNKNOWN: go does not start: " + err.Error(), 2
	}
	group := test.Process.Pid
	ended := make(chan error, 1)
	go func() { ended <- test.Wait() }()
	halt := func() {
		_ = syscall.Kill(-group, syscall.SIGKILL)
		<-ended
	}

	var peak int64
	tick := time.NewTicker(time.Second)
	defer tick.Stop()
	for {
		select {
		case err := <-ended:
			// What the test itself started and left running goes too.
			_ = syscall.Kill(-group, syscall.SIGKILL)
			var failed *exec.ExitError
			switch {
			case err == nil:
				return fmt.Sprintf("PASS, about %d MiB at most", peak), 0
			case errors.As(err, &failed):
				return fmt.Sprintf("FAIL, about %d MiB at most", peak), 1
			}
			return "UNKNOWN: " + err.Error(), 2
		case <-ctx.Done():
			halt()
			return "STOPPED before it ended: " + ctx.Err().Error() + ". Leave this test to CI", 3
		case <-tick.C:
			processes, err := memory(group)
			if err != nil {
				halt()
				return "UNKNOWN: the memory in use cannot be read: " + err.Error(), 2
			}
			now := (processes + sizeOf(work)) >> 20
			peak = max(peak, now)
			if now > budget {
				halt()
				return fmt.Sprintf("STOPPED at %d MiB, over the budget of %d MiB. Leave this test to CI", now, budget), 3
			}
		}
	}
}

// memoryOf returns the resident memory of a process group in bytes.
func memoryOf(group int) (int64, error) {
	list, err := exec.Command("ps", "-A", "-o", "pgid=", "-o", "rss=").Output()
	if err != nil {
		return 0, err
	}
	return sumGroup(string(list), group)
}

// sumGroup adds up the second column, in KiB, of the lines whose first column is group.
func sumGroup(list string, group int) (int64, error) {
	var sum int64
	lines := 0
	for line := range strings.Lines(list) {
		columns := strings.Fields(line)
		if len(columns) == 0 {
			continue
		}
		if len(columns) != 2 {
			return 0, fmt.Errorf("ps printed %q", line)
		}
		kib, err := strconv.ParseInt(columns[1], 10, 64)
		if err != nil {
			return 0, err
		}
		lines++
		if columns[0] == strconv.Itoa(group) {
			sum += kib << 10
		}
	}
	if lines == 0 {
		return 0, errors.New("ps printed nothing")
	}
	return sum, nil
}

// sizeOf returns the space the files under dir take. Files come and go while a test runs, so one that
// is gone counts as nothing.
func sizeOf(dir string) int64 {
	var size int64
	_ = filepath.WalkDir(dir, func(_ string, entry fs.DirEntry, err error) error {
		if err != nil {
			return nil
		}
		if info, err := entry.Info(); err == nil && info.Mode().IsRegular() {
			size += info.Size()
		}
		return nil
	})
	return size
}

// remove deletes dir with Go's module cache in it, whose folders are read-only.
func remove(dir string) error {
	_ = filepath.WalkDir(dir, func(path string, entry fs.DirEntry, _ error) error {
		if entry != nil && entry.IsDir() {
			_ = os.Chmod(path, 0o700)
		}
		return nil
	})
	return os.RemoveAll(dir)
}
