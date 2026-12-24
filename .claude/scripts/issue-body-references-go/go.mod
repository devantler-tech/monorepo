module github.com/devantler-tech/monorepo/issue-body-references

go 1.26.12

require (
	github.com/yuin/goldmark v1.8.8
	github.com/yuin/goldmark/v2 v2.2.1
	golang.org/x/net v0.65.0
)

// test-inputs: .claude/scripts/delivered-open-candidates.sh
// test-inputs: .claude/scripts/delivered-open-candidates.test.sh .claude/scripts/go-helper-build.sh
// test-inputs: .github/workflows/ci.yaml
