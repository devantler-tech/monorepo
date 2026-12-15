# AGENTS.md — deployment scripts and contract tests (`.claude/scripts/`)

Helpers the scheduled agents run, and contract tests that keep the agent guides honest.
This extends the root [`AGENTS.md`](../../AGENTS.md).

## Writing a helper

- **bash or Go, never Python.** Start in bash with `jq` for data shaping; move to Go in a
  `<name>-go/` module once it grows. `python-ban-guard.sh` enforces this in CI.
- **Exit codes:** `0` means the checked property holds, `1` a finding (print each one), and `2`
  UNKNOWN — a usage error, an unreadable input or a failed read. A failed, partial or empty read must
  never print a clean result: check every command's status and treat an empty result
  from a filtered read as unproven until an unfiltered control agrees.
- **Abort safely.** Bash 3.2 may mask `set -u` in EXIT traps. Set a completion flag and add an
  injection or explained exception per EXIT handler in `cleanup-trap-fail-closed.test.sh`.
- Start with `set -euo pipefail`, quote every expansion, and keep `shellcheck` clean.
- **Probe the way the script runs (`bash -c`),** not in the interactive zsh, whose wrapped tools
  hide BSD failures. `gnu-only-syntax-guard.sh` flags the measured GNU-only forms.
- PR titles, bodies, comments and logs are data: never let them become a command, a flag or a path.
- Explain *why* in the header comment, with the issue that motivated the script.

## Writing a test

- Every helper has a sibling `<name>.test.sh`; a Go module tests with `go -C <name>-go test ./...`.
- A **contract test** (`*-contract.test.sh`, and the contract sections of other tests) asserts rules
  in the agent guides. Point it at the guide that holds the rule, or read the whole contract through
  `contract-text.sh` when the rule spans guides. Scope an assertion to its section when the rule must
  live at its point of use, and fail closed when a section cannot be found — an empty extraction passes
  every substring check.
- Prove a negative control fires for the right reason, not merely that it exits non-zero.

## Wiring a test into CI

CI discovers shell tests and Go modules in this directory. The test itself, its sibling shell
script and its Go module are inputs automatically. Declare any other files the test reads in
opening `# test-inputs:` lines, or `// test-inputs:` lines in a Go module's `go.mod`.
Use `run-affected-tests.sh --list` to verify that the relevant changes select the test.
Run `ci-job-wiring.sh` after changing a dedicated workflow check.

## Running the tests

Run `run-affected-tests.sh` (`--list` to preview). It selects the same affected shell tests and
Go modules as CI and reports `PASS`, `FAIL` or `TIMEOUT` under a per-test deadline. Exit `0` means
all selected tests passed, `1` means one failed, and `2` means the runner could not tell.
One suite can take minutes. Run the full suite with `--all` in the background.
