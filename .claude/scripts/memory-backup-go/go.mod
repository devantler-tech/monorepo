module github.com/devantler-tech/monorepo/memory-backup

go 1.26.12

require (
	github.com/yuin/goldmark/v2 v2.2.1
	golang.org/x/sys v0.51.0
)

// test-inputs: .claude/scripts/go-helper-build.sh .claude/scripts/memory-archive.sh
// test-inputs: .claude/scripts/memory-archive.test.sh .claude/scripts/memory-backup.sh
// test-inputs: .claude/scripts/memory-backup.test.sh .claude/scripts/memory-rewrite.sh
// test-inputs: .github/workflows/ci.yaml
