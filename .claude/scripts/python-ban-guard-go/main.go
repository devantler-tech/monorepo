// Command python-ban-guard parses executable shell surfaces without evaluating them.
//
// python-ban-guard: allow-file — the interpreter pattern in this file spells out every Python command form the guard rejects, as source.
package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"go/ast"
	goparser "go/parser"
	"go/token"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"

	"gopkg.in/yaml.v3"
	"mvdan.cc/sh/v3/expand"
	"mvdan.cc/sh/v3/syntax"
)

// pythonInterpreter matches only the Python launcher spellings, so a shebang naming pip or pytest
// is never reported as a Python source file. Command positions use the wider `interpreter`.
var pythonInterpreter = regexp.MustCompile("^(py|python[23]?([.][0-9]+)?)([.]exe)?$")
var interpreter = regexp.MustCompile("^(py|python[23]?([.][0-9]+)?|pip[23]?([.][0-9]+)?|pytest)([.]exe)?$")
var assignment = regexp.MustCompile("^[A-Za-z_][A-Za-z0-9_]*=")

const marker = "python-ban-guard: allow-file"

type scanner struct {
	path string
	hits []string
	seen map[string]bool
}

// main scans one supplied file and reports whether the compatibility route is needed.
func main() {
	if len(os.Args) != 3 {
		fmt.Fprintln(os.Stderr, "python-ban-parser: need display path and input file")
		os.Exit(2)
	}
	info, err := os.Lstat(os.Args[2])
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(2)
	}
	if info.Mode()&os.ModeSymlink != 0 {
		fmt.Fprintf(os.Stderr, "python-ban-parser: %s: symlink inputs are not supported\n", os.Args[1])
		os.Exit(2)
	}
	data, err := os.ReadFile(os.Args[2])
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(2)
	}
	s := scanner{path: os.Args[1], seen: make(map[string]bool)}
	handled, err := s.file(strings.ToValidUTF8(string(data), "\uFFFD"))
	if err != nil {
		fmt.Fprintf(os.Stderr, "python-ban-guard: %s: %v\n", s.path, err)
		os.Exit(2)
	}
	for _, hit := range s.hits {
		fmt.Println(hit)
	}
	if !handled {
		// Preserve parsed directive findings when other source text needs the compatibility route.
		os.Exit(3)
	}
}

// recordDockerEnv keeps literal ENV values and forgets any it cannot resolve.
func recordDockerEnv(env map[string]string, fields []string) {
	for _, field := range fields {
		name, value, found := strings.Cut(field, "=")
		if !found || name == "" {
			continue
		}
		value = strings.Trim(value, "\"'")
		if value == "" || strings.ContainsAny(value, "$\\`") {
			delete(env, name)
			continue
		}
		env[name] = value
	}
}

// dockerEnvPrefix replays resolved ENV values as shell assignments so the shell
// scanner can resolve an interpreter named only by one of them.
func dockerEnvPrefix(env map[string]string) string {
	if len(env) == 0 {
		return ""
	}
	names := make([]string, 0, len(env))
	for name := range env {
		names = append(names, name)
	}
	sort.Strings(names)
	var out strings.Builder
	for _, name := range names {
		// Only a shell identifier can be replayed as an assignment; anything else
		// would become a command word in the replayed source.
		if !assignment.MatchString(name + "=") {
			continue
		}
		// The value is injected into shell source, so single-quote it. An
		// apostrophe in a legitimate value would otherwise leave the source
		// unparseable and fail the whole file.
		out.WriteString(name + "='" + strings.ReplaceAll(env[name], "'", `'\''`) + "'; ")
	}
	return out.String()
}

// dockerSourcePath identifies the Dockerfile spellings this scanner parses.
func dockerSourcePath(path string) bool {
	base := filepath.Base(path)
	return base == "Dockerfile" || strings.HasPrefix(base, "Dockerfile.") || strings.HasSuffix(base, ".Dockerfile")
}

// buildSurfacePath reports files whose expansion this parser models only in
// part. An unresolved command word on one of them must fail closed instead of
// leaving the file reading clean.
func buildSurfacePath(path string) bool {
	return makeSourcePath(path) || dockerSourcePath(path)
}

// addUnresolved records a build-surface command this parser could not resolve.
func (s *scanner) addUnresolved(line int) {
	hit := fmt.Sprintf("%s:%d: unresolved build-surface command; this guard cannot prove it is not Python", s.path, line)
	if !s.seen[hit] {
		s.seen[hit] = true
		s.hits = append(s.hits, hit)
	}
}

// add records a command finding once at its source location.
func (s *scanner) add(line int, command string) {
	q := string(rune(96))
	hit := fmt.Sprintf("%s:%d: Python invocation %s%s%s", s.path, line, q, command, q)
	if !s.seen[hit] {
		s.seen[hit] = true
		s.hits = append(s.hits, hit)
	}
}

// declaration validates exemptions found in comments parsed by the source language.
func (s *scanner) declaration(comments []string) bool {
	for _, comment := range comments {
		start := strings.Index(comment, marker)
		if start < 0 {
			continue
		}
		reason := strings.TrimSpace(strings.TrimPrefix(comment[start+len(marker):], " — "))
		if strings.HasPrefix(comment[start+len(marker):], " — ") && reason != "" {
			return true
		}
		s.hits = append(s.hits, s.path+": bare "+string(rune(96))+marker+string(rune(96))+" marker carries no reason; a marker states WHY the file is about the form, or it is a finding")
		return true
	}
	return false
}

// shellName recognizes interpreters whose command operands use shell syntax.
func shellName(name string) bool {
	switch filepath.Base(name) {
	case "bash", "sh", "zsh", "dash", "ksh":
		return true
	}
	return false
}

// staticWord never expands host variables, runs substitutions or consults the filesystem.
func staticWord(word *syntax.Word, vars []string) (string, bool) {
	resolved := make(map[string]bool, len(vars))
	for _, entry := range vars {
		if name, _, ok := strings.Cut(entry, "="); ok {
			resolved[name] = true
		}
	}
	var safe func([]syntax.WordPart) bool
	safe = func(parts []syntax.WordPart) bool {
		for _, part := range parts {
			switch p := part.(type) {
			case *syntax.Lit:
				// Expansion-sensitive literals are unknown. Quoted literal values are data.
			case *syntax.SglQuoted:
			case *syntax.ParamExp:
				// A name bound to a literal exactly once in this file expands
				// statically. Anything carrying an operator, index, slice or
				// alternate value depends on host state and stays unknown.
				if p.Excl || p.Length || p.Width || p.Index != nil || p.Slice != nil ||
					p.Repl != nil || p.Exp != nil || p.Names != 0 || p.Param == nil ||
					!resolved[p.Param.Value] {
					return false
				}
			case *syntax.DblQuoted:
				if !safe(p.Parts) {
					return false
				}
			default:
				return false
			}
		}
		return true
	}
	if !safe(word.Parts) {
		return "", false
	}
	for _, part := range word.Parts {
		if p, ok := part.(*syntax.Lit); ok {
			if strings.ContainsAny(p.Value, "*?[{") {
				return "", false
			}
		}
	}
	var first *syntax.Lit
	if len(word.Parts) > 0 {
		first, _ = word.Parts[0].(*syntax.Lit)
	}
	if first != nil && strings.HasPrefix(first.Value, "~") {
		// Home expansion changes the directory, not a fully literal basename.
		// Quote only that prefix in a copy so expand never reads host user data.
		slash := strings.IndexByte(first.Value, '/')
		if slash < 0 {
			return "", false
		}
		copyWord, suffix := *word, *first
		suffix.Value = first.Value[slash:]
		copyWord.Parts = []syntax.WordPart{&syntax.SglQuoted{Value: first.Value[:slash]}, &suffix}
		copyWord.Parts = append(copyWord.Parts, word.Parts[1:]...)
		word = &copyWord
	}
	values, err := expand.Fields(&expand.Config{Env: expand.ListEnviron(vars...)}, word)
	if err != nil || len(values) != 1 {
		return "", false
	}
	return values[0], true
}

// singleArgument recognizes unknown values whose quoting still fixes argv
// arity. Unquoted expansions and quoted arrays can disappear or produce many
// arguments, so positions after them cannot be inferred from syntax alone.
func singleArgument(parts []syntax.WordPart, quoted bool) bool {
	for _, part := range parts {
		switch p := part.(type) {
		case *syntax.Lit:
			if !quoted && strings.ContainsAny(p.Value, "*?[{") {
				return false
			}
		case *syntax.SglQuoted:
		case *syntax.DblQuoted:
			if !singleArgument(p.Parts, true) {
				return false
			}
		case *syntax.ParamExp:
			if !quoted || p.Param == nil || p.Param.Value == "@" || p.Index != nil ||
				p.Excl || p.Names != 0 || p.Exp != nil {
				return false
			}
		case *syntax.CmdSubst:
			if !quoted {
				return false
			}
		default:
			return false
		}
	}
	return true
}

// parse builds a shell syntax tree without executing or expanding the source.
func parse(src string) (*syntax.File, error) {
	return syntax.NewParser(syntax.KeepComments(true)).Parse(strings.NewReader(src), "")
}

// source visits executable shell nodes and follows statically known nested programs.
func (s *scanner) source(src string, firstLine, depth int, declarations bool) error {
	return s.sourceWithParams(src, firstLine, depth, declarations, nil, false)
}

// sourceWithParams carries only known shell -c positional operands. It never
// borrows positional parameters from the process running the guard.
func (s *scanner) sourceWithParams(src string, firstLine, depth int, declarations bool, params []string, functionInheritsZero bool) error {
	if depth > 32 {
		return errors.New("nested shell command limit exceeded")
	}
	tree, err := parse(src)
	if err != nil {
		return fmt.Errorf("cannot parse shell commands: %w", err)
	}
	if declarations {
		var comments []string
		syntax.Walk(tree, func(node syntax.Node) bool {
			if c, ok := node.(*syntax.Comment); ok {
				comments = append(comments, c.Text)
			}
			return true
		})
		if s.declaration(comments) {
			return nil
		}
	}
	// A name bound once to a literal and later expanded in command position is
	// fully static, so leaving that expansion unknown lets PYTHON=python3 hide
	// the interpreter. Only names bound exactly once anywhere in the file are
	// resolved, so a rebinding in any branch, loop or scope keeps it unknown.
	binds := make(map[string]int)
	literals := make(map[string]string)
	literalAt := make(map[string]uint)
	paramsChangedAt := []uint{^uint(0)}
	var scopeFrames []bool
	pipelineInputs := make(map[*syntax.Stmt]bool)
	var functions [][2]uint
	syntax.Walk(tree, func(node syntax.Node) bool {
		switch n := node.(type) {
		case *syntax.BinaryCmd:
			if n.Op == syntax.Pipe || n.Op == syntax.PipeAll {
				pipelineInputs[n.X] = true
			}
		case *syntax.FuncDecl:
			functions = append(functions, [2]uint{n.Body.Pos().Offset(), n.Body.End().Offset()})
		case *syntax.Assign:
			if n.Name == nil {
				return true
			}
			binds[n.Name.Value]++
			if n.Append || n.Naked || n.Index != nil || n.Array != nil || n.Value == nil {
				return true
			}
			if value, ok := staticWord(n.Value, nil); ok {
				literals[n.Name.Value] = value
				literalAt[n.Name.Value] = n.Pos().Offset()
			}
		case *syntax.WordIter:
			// A loop variable is rebound on every iteration.
			if n.Name != nil {
				binds[n.Name.Value] += 2
			}
		}
		return true
	})
	syntax.Walk(tree, func(node syntax.Node) bool {
		if err != nil {
			return false
		}
		if node == nil {
			last := len(scopeFrames) - 1
			if scopeFrames[last] {
				paramsChangedAt = paramsChangedAt[:len(paramsChangedAt)-1]
			}
			scopeFrames = scopeFrames[:last]
			return true
		}
		// These execution contexts inherit positional knowledge, but mutations
		// inside them cannot change the enclosing shell's parameters.
		localScope := false
		switch n := node.(type) {
		case *syntax.FuncDecl, *syntax.Subshell, *syntax.CmdSubst, *syntax.ProcSubst:
			localScope = true
		case *syntax.Stmt:
			localScope = n.Background || pipelineInputs[n]
		}
		scopeFrames = append(scopeFrames, localScope)
		if localScope {
			paramsChangedAt = append(paramsChangedAt, paramsChangedAt[len(paramsChangedAt)-1])
		}
		scope := len(paramsChangedAt) - 1
		stmt, ok := node.(*syntax.Stmt)
		if !ok {
			return true
		}
		call, ok := stmt.Cmd.(*syntax.CallExpr)
		if !ok || len(call.Args) == 0 {
			return true
		}
		// A binding applies only where it is already in scope. Applying a
		// whole-file literal to an expansion that precedes its assignment would
		// report a command the shell never runs.
		var vars []string
		insideFunction := false
		for _, span := range functions {
			if stmt.Pos().Offset() >= span[0] && stmt.Pos().Offset() < span[1] {
				insideFunction = true
				break
			}
		}
		for _, param := range params {
			// Functions and set/shift replace $1 onward. Inherit function $0
			// only for the shells whose semantics are established here.
			zero := strings.HasPrefix(param, "0=")
			if (zero && (!insideFunction || functionInheritsZero)) || (!insideFunction && stmt.Pos().Offset() < paramsChangedAt[scope]) {
				vars = append(vars, param)
			}
		}
		for name, value := range literals {
			if binds[name] == 1 && literalAt[name] < stmt.Pos().Offset() {
				vars = append(vars, name+"="+value)
			}
		}
		values := make([]string, len(call.Args))
		known := make([]bool, len(call.Args))
		for i, word := range call.Args {
			values[i], known[i] = staticWord(word, vars)
			if !known[i] && !singleArgument(word.Parts, false) {
				// Keep the unknown word itself: removing it could make a shell
				// appear to select stdin or an option appear to have no operand.
				values, known = values[:i+1], known[:i+1]
				break
			}
		}
		// Mutators use the same resolved argv as command scanning, including
		// literal and positional bindings. Their arguments are evaluated before
		// the mutation, so only subsequent calls lose positional knowledge.
		command := values[0]
		for i := 0; command == "command" || command == "builtin"; {
			i += 1 + wrapperCommand(command, values[i+1:], known[i+1:])
			if i >= len(values) || !known[i] {
				break
			}
			command = values[i]
		}
		switch command {
		case "set", "shift", "eval", ".", "source":
			if at := call.End().Offset(); at < paramsChangedAt[scope] {
				paramsChangedAt[scope] = at
			}
		}
		line := firstLine + int(stmt.Pos().Line()) - 1
		var stdin bool
		stdin, err = s.argv(values, known, line, depth)
		if err == nil && stdin {
			var input *syntax.Redirect
			for _, r := range stmt.Redirs {
				fd := ""
				if r.N != nil {
					fd = r.N.Value
				}
				if fd == "0" || (fd == "" && (r.Op == syntax.Hdoc || r.Op == syntax.DashHdoc || r.Op == syntax.WordHdoc || r.Op == syntax.RdrIn || r.Op == syntax.DplIn || r.Op == syntax.RdrInOut)) {
					input = r
				}
			}
			if input != nil && input.Op == syntax.WordHdoc {
				if program, known := staticWord(input.Word, vars); known {
					err = s.source(program, firstLine+int(input.Word.Pos().Line())-1, depth+1, false)
				}
			} else if input != nil && input.Hdoc != nil {
				// Reparse the source spelling, never an evaluated document. This
				// preserves independent literal commands beside unknown expansions;
				// the outer walk also visits substitutions executed by this shell.
				start, end := int(input.Hdoc.Pos().Offset()), int(input.Hdoc.End().Offset())
				err = s.source(src[start:end], firstLine+int(input.Hdoc.Pos().Line())-1, depth+1, false)
			}
		}
		return true
	})
	return err
}

// argv returns whether the selected shell reads commands from stdin.
func (s *scanner) argv(args []string, known []bool, line, depth int) (bool, error) {
	if depth > 32 {
		return false, errors.New("nested command limit exceeded")
	}
	for i := 0; i < len(args); {
		if !known[i] {
			// Make and Docker expand constructs this parser models only in part,
			// so an unresolved command word on those surfaces can still run Python.
			// Report it rather than leaving the whole file reading clean.
			if buildSurfacePath(s.path) {
				s.addUnresolved(line)
			}
			return false, nil
		}
		name := filepath.Base(args[i])
		if interpreter.MatchString(name) {
			hit := args[i]
			if i+1 < len(args) && known[i+1] && args[i+1] != "" {
				hit += " " + args[i+1]
			}
			s.add(line, hit)
			return false, nil
		}
		if name == "eval" {
			if i+1 < len(args) && args[i+1] == "--" {
				i++
			}
			for j := i + 1; j < len(args); j++ {
				if !known[j] {
					return false, nil
				}
			}
			return false, s.source(strings.Join(args[i+1:], " "), line, depth+1, false)
		}
		if shellName(name) {
			stdin := false
			for j := i + 1; j < len(args); j++ {
				if !known[j] {
					return false, nil
				}
				arg := args[j]
				if arg == "--" {
					return stdin || j+1 == len(args), nil
				}
				if arg == "-o" || arg == "-O" || arg == "+o" || arg == "+O" ||
					(name == "bash" && (arg == "--rcfile" || arg == "--init-file")) {
					j++
					continue
				}
				if strings.HasPrefix(arg, "-") && !strings.HasPrefix(arg, "--") && strings.Contains(arg[1:], "c") {
					if j+1 < len(args) && known[j+1] {
						var params []string
						for index := j + 2; index < len(args); index++ {
							if known[index] {
								params = append(params, strconv.Itoa(index-j-2)+"="+args[index])
							}
						}
						inheritZero := name == "sh" || name == "bash" || name == "dash"
						return false, s.sourceWithParams(args[j+1], line, depth+1, false, params, inheritZero)
					}
					return false, nil
				}
				if strings.HasPrefix(arg, "-") && !strings.HasPrefix(arg, "--") && strings.Contains(arg[1:], "s") {
					stdin = true
				}
				if !strings.HasPrefix(arg, "-") && !strings.HasPrefix(arg, "+") {
					return stdin, nil // A script path unless -s selects stdin.
				}
			}
			return true, nil
		}
		switch name {
		case "watch":
			childArgs, childKnown := args[i+1:], known[i+1:]
			execMode := false
			child := wrapperCommandOptions(name, childArgs, childKnown, func(option byte) {
				if option == 'x' {
					execMode = true
				}
			})
			childArgs, childKnown = childArgs[child:], childKnown[child:]
			if execMode {
				return s.argv(childArgs, childKnown, line, depth+1)
			}
			for _, literal := range childKnown {
				if !literal {
					// The first literal interpreter is still decisive even when a
					// later argument is dynamic; other joined shell text is unknown.
					if len(childArgs) > 0 && childKnown[0] && interpreter.MatchString(filepath.Base(childArgs[0])) {
						return s.argv(childArgs, childKnown, line, depth+1)
					}
					return false, nil
				}
			}
			return false, s.source(strings.Join(childArgs, " "), line, depth+1, false)
		case "trap":
			j := i + 1
			options := true
			if j < len(args) && known[j] && args[j] == "--" {
				j++
				options = false
			}
			if j+1 >= len(args) || !known[j] || args[j] == "-" || (options && strings.HasPrefix(args[j], "-")) {
				return false, nil // Display/list/reset forms do not install a handler.
			}
			return false, s.source(args[j], line, depth+1, false)
		case "timeout", "stdbuf", "setsid", "ionice", "doas", "sudo", "exec", "xargs", "command", "nohup", "time":
			i++
			i += wrapperCommand(name, args[i:], known[i:])
		case "env":
			return s.envArgs(args[i+1:], known[i+1:], line, depth+1, nil)
		case "find":
			return false, s.findCommands(args[i+1:], known[i+1:], line, depth+1)
		case "nice":
			i++
			for i < len(args) && known[i] {
				arg := args[i]
				if arg == "--" {
					i++
					break
				}
				if !strings.HasPrefix(arg, "-") {
					break
				}
				if arg == "--help" || arg == "--version" {
					return false, nil
				}
				needsValue := arg == "-n" || arg == "--adjustment"
				i++
				if needsValue {
					i++
				}
			}
		default:
			return s.unlistedCommand(name, args[i+1:], known[i+1:], line, depth+1)
		}
	}
	return false, nil
}

// dataOperandCommands never run an operand as a program: they print it, look it up, match it,
// move it around or install it. An interpreter name among their operands is data, and so is
// every operand after one of them that an unlisted wrapper runs (monorepo#3271).
var dataOperandCommands = map[string]bool{
	"echo": true, "printf": true, "print": true, "type": true, "which": true, "whence": true,
	"where": true, "whereis": true, "hash": true, "alias": true, "unalias": true, "test": true,
	"read": true, "unset": true, "cd": true, "pushd": true, "popd": true,
	"grep": true, "egrep": true, "fgrep": true, "rg": true,
	"pgrep": true, "pkill": true, "killall": true, "pidof": true,
	"cat": true, "head": true, "tail": true, "wc": true, "ls": true, "cp": true, "mv": true,
	"rm": true, "ln": true, "mkdir": true, "touch": true, "chmod": true, "chown": true,
	"git": true, "kubectl": true,
	"apt": true, "apt-get": true, "apt-cache": true, "dpkg": true, "yum": true, "dnf": true,
	"apk": true, "zypper": true, "pacman": true, "brew": true, "port": true, "pkg": true,
}

// subcommandRunners run their remaining operands only under these subcommands; every other
// subcommand (install, plugin, list ...) treats them as data.
var subcommandRunners = map[string]map[string]bool{
	"mise": {"exec": true, "x": true, "run": true},
	"asdf": {"exec": true},
}

// builtinRunners are the builtins `builtin` can reach that run their operands.
var builtinRunners = map[string]bool{"exec": true, "eval": true, "command": true}

// programName is the shape of a command an operating system can have installed. A literal word
// such as `--`, `-v`, `1` or `${EMPTY}` reached in command position is not a wrapper anyone
// installed (the command `timeout 5 -- python3` names is `--`), and neither is an all-capitals
// word such as a Dockerfile's `RUN` or `CMD` written in another file, so their operands stay data.
var programName = regexp.MustCompile("^[A-Za-z_.][A-Za-z0-9._+-]*$")
var hasLowercase = regexp.MustCompile("[a-z]")

// shellStringSpec describes a wrapper whose option takes a whole shell command line as its value.
// letters are those options, values the other options that take a value, which is never a
// command line. permute marks GNU getopt's reordering, where an option may follow an operand.
type shellStringSpec struct {
	letters, values string
	permute         bool
}

var shellStringWrappers = map[string]shellStringSpec{
	"script":  {letters: "c", values: "BEIOomT", permute: true},
	"su":      {letters: "c", values: "gGsw", permute: true},
	"runuser": {letters: "c", values: "ugGsw", permute: true},
	"flock":   {letters: "c", values: "wE"},
}

// executingWord reports whether an operand starts a command the walker already has rules for.
func executingWord(name string) bool {
	if shellName(name) || name == "eval" || name == "env" || name == "find" || name == "nice" {
		return true
	}
	_, listed := commandWrappers[name]
	return listed
}

// sourceGuess scans a word that this guard only infers is a command line. A word that does not
// parse as shell is not one, so it is skipped rather than failing the whole guard; once it
// parses, every error the scan meets still stops the guard.
func (s *scanner) sourceGuess(command string, line, depth int) error {
	if _, err := parse(command); err != nil {
		return nil
	}
	return s.source(command, line, depth, false)
}

// shellStrings scans the command line a shellStringWrappers command takes as an option value,
// and marks the words it read, or that are option values, as consumed. The scan stops at `--`
// and at the child command, so a child's own options (`flock /tmp/l jq -c '…'`) are never read
// as the wrapper's: flock takes its command after the lock file, and runuser with -u takes it
// after the first operand. entr -s takes its first operand as the command line.
func (s *scanner) shellStrings(name string, args []string, known, consumed []bool, line, depth int) error {
	if name == "entr" {
		shell := false
		for j := 0; j < len(args) && known[j]; j++ {
			if strings.HasPrefix(args[j], "-") && args[j] != "-" && args[j] != "--" {
				shell = shell || strings.Contains(args[j][1:], "s")
				continue
			}
			if args[j] == "--" {
				continue
			}
			if !shell {
				return nil
			}
			consumed[j] = true
			return s.sourceGuess(args[j], line, depth)
		}
		return nil
	}
	spec, ok := shellStringWrappers[name]
	if !ok {
		return nil
	}
	user, operands := false, 0
	take := func(j int, command string) error {
		consumed[j] = true
		return s.sourceGuess(command, line, depth)
	}
	for j := 0; j < len(args); j++ {
		if known[j] && args[j] == "--" {
			return nil
		}
		arg := args[j]
		// A dynamic word is an operand: it is counted, never read as an option or a command line.
		if !known[j] || !strings.HasPrefix(arg, "-") || arg == "-" {
			operands++
			if name == "flock" && operands == 1 && j+1 < len(args) && known[j+1] {
				next := args[j+1]
				if value, inline := strings.CutPrefix(next, "--command="); inline {
					return take(j+1, value)
				}
				if (next == "-c" || next == "--command") && j+2 < len(args) && known[j+2] {
					consumed[j+1] = true
					return take(j+2, args[j+2])
				}
			}
			if !spec.permute || (name == "runuser" && user) {
				return nil
			}
			continue
		}
		if strings.HasPrefix(arg, "--") {
			key, value, inline := strings.Cut(arg[2:], "=")
			switch {
			case key == "command" && inline:
				if err := take(j, value); err != nil {
					return err
				}
			case key == "command" && j+1 < len(args) && known[j+1]:
				consumed[j] = true
				if err := take(j+1, args[j+1]); err != nil {
					return err
				}
				j++
			case key == "user" || key == "group" || key == "supp-group" || key == "shell" ||
				key == "whitelist-environment" || key == "timeout" || key == "wait" || key == "conflict-exit-code":
				user = user || key == "user"
				if !inline && j+1 < len(args) {
					consumed[j+1] = true
					j++
				}
			}
			continue
		}
		for k := 1; k < len(arg); k++ {
			option, rest := arg[k], arg[k+1:]
			if strings.IndexByte(spec.letters, option) >= 0 {
				consumed[j] = true
				if rest != "" {
					if err := s.sourceGuess(rest, line, depth); err != nil {
						return err
					}
				} else if j+1 < len(args) && known[j+1] {
					if err := take(j+1, args[j+1]); err != nil {
						return err
					}
					j++
				}
				break
			}
			if strings.IndexByte(spec.values, option) >= 0 {
				user = user || option == 'u'
				if rest == "" && j+1 < len(args) {
					consumed[j+1] = true
					j++
				}
				break
			}
		}
	}
	return nil
}

// unlistedCommand judges a command the walker has no rule for. Before monorepo#3271 such a
// command made the rest of its line read clean, so every wrapper nobody had listed (flock,
// runuser, parallel, chrt, taskset, unbuffer, script ...) hid the interpreter it runs. Now a
// literal operand that names an interpreter is reported, and an operand that starts a nested
// shell, eval or listed wrapper is walked, unless the command only treats its operands as data.
// A dynamic command word never reaches here: it stays unresolved, the narrowing monorepo#3270
// decided, so this reports nothing without an interpreter token.
func (s *scanner) unlistedCommand(name string, args []string, known []bool, line, depth int) (bool, error) {
	if depth > 32 {
		return false, errors.New("nested command limit exceeded")
	}
	if dataOperandCommands[name] || !programName.MatchString(name) || !hasLowercase.MatchString(name) {
		return false, nil
	}
	if name == "builtin" {
		if len(args) > 0 && known[0] && builtinRunners[args[0]] {
			return s.argv(args, known, line, depth)
		}
		return false, nil
	}
	if runners, ok := subcommandRunners[name]; ok {
		if len(args) == 0 || !known[0] || !runners[args[0]] {
			return false, nil
		}
		args, known = args[1:], known[1:]
	}
	consumed := make([]bool, len(args))
	if err := s.shellStrings(name, args, known, consumed, line, depth); err != nil {
		return false, err
	}
	if name == "parallel" {
		// GNU parallel runs the words before its first `:::` or `::::` as a shell command line.
		for j := 0; j < len(args) && !strings.HasPrefix(args[j], ":::"); j++ {
			if !known[j] || strings.HasPrefix(args[j], "-") {
				continue
			}
			consumed[j] = true
			if err := s.sourceGuess(args[j], line, depth); err != nil {
				return false, err
			}
		}
	}
	for j := 0; j < len(args); j++ {
		if !known[j] || consumed[j] || strings.HasSuffix(args[j], "/") {
			continue
		}
		base := filepath.Base(args[j])
		if interpreter.MatchString(base) {
			hit := args[j]
			if j+1 < len(args) && known[j+1] && args[j+1] != "" {
				hit += " " + args[j+1]
			}
			s.add(line, hit)
			return false, nil
		}
		// Matched exactly: a path such as /var/lock/ls is a lock file here, not ls.
		if dataOperandCommands[args[j]] {
			return false, nil // The rest are that command's data.
		}
		if executingWord(base) {
			before := len(s.hits)
			stdin, err := s.argv(args[j:], known[j:], line, depth)
			if err != nil || stdin || len(s.hits) > before {
				return stdin, err
			}
			// A word such as /tmp/sh can be a file operand; keep reading the rest.
		}
	}
	return false, nil
}

// envArgs preserves argv boundaries: env -S splits one operand, never shell code.
func (s *scanner) envArgs(args []string, known []bool, line, depth int, optional []bool) (bool, error) {
	if depth > 32 {
		return false, errors.New("nested command limit exceeded")
	}
	i := 0
	for i < len(args) {
		if i < len(optional) && optional[i] {
			i++ // An unquoted expansion-only word can disappear before command selection.
			continue
		}
		if !known[i] {
			break
		}
		arg := args[i]
		if arg == "--" || arg == "-" {
			i++
			break
		}
		if !strings.HasPrefix(arg, "-") {
			break // Assignments and the command end option processing.
		}
		if arg == "--help" || arg == "--version" {
			return false, nil
		}
		payload, split, operand := "", false, false
		switch {
		case arg == "--split-string":
			split, operand = true, true
		case strings.HasPrefix(arg, "--split-string="):
			payload, split = strings.TrimPrefix(arg, "--split-string="), true
		case arg == "--unset" || arg == "--chdir" || arg == "--argv0":
			operand = true
		case !strings.HasPrefix(arg, "--"):
			for j := 1; j < len(arg); j++ {
				if strings.ContainsRune("uCaPS", rune(arg[j])) {
					split = arg[j] == 'S'
					payload, operand = arg[j+1:], j+1 == len(arg)
					break // The rest belongs to this option, including any S.
				}
			}
		}
		i++
		if operand {
			if i >= len(args) || (split && !known[i]) || (i < len(optional) && optional[i]) {
				// An env -S expansion-only word can disappear; then the next
				// word becomes this option's operand instead of its command.
				return false, nil
			}
			payload = args[i]
			i++
		}
		if split {
			words, literal, canDisappear, err := splitEnvString(payload)
			if err != nil {
				return false, err
			}
			words = append(words, args[i:]...)
			literal = append(literal, known[i:]...)
			canDisappear = append(canDisappear, make([]bool, len(args)-i)...)
			return s.envArgs(words, literal, line, depth+1, canDisappear)
		}
	}
	for i < len(args) {
		if (i < len(optional) && optional[i]) || (known[i] && strings.Contains(args[i], "=")) {
			i++
			continue
		}
		break
	}
	return s.argv(args[i:], known[i:], line, depth)
}

// splitEnvString implements the literal GNU/FreeBSD env -S grammar. Shell
// punctuation is data. Environment expansions remain unknown; none are evaluated.
func splitEnvString(src string) ([]string, []bool, []bool, error) {
	var words []string
	var known, optional []bool
	var word strings.Builder
	var quote byte
	started, literal, keepEmpty := false, true, false
	finish := func() {
		if started {
			words = append(words, word.String())
			known = append(known, literal)
			optional = append(optional, !literal && !keepEmpty && word.Len() == 0)
		}
		word.Reset()
		started, literal, keepEmpty = false, true, false
	}
	for i := 0; i < len(src); i++ {
		c := src[i]
		if quote == 0 && strings.ContainsRune(" \t\n\r\v\f", rune(c)) {
			finish()
			continue
		}
		if quote == 0 && c == '#' && !started {
			break
		}
		if (c == '\'' || c == '"') && (quote == 0 || quote == c) {
			keepEmpty = true
			if quote == c {
				quote = 0
			} else {
				quote = c
			}
			started = true
			continue
		}
		if c == '\\' && (quote != '\'' || (i+1 < len(src) && strings.ContainsRune("\\'", rune(src[i+1])))) {
			i++
			if i == len(src) {
				return nil, nil, nil, errors.New("env split-string ends with a backslash")
			}
			c = src[i]
			switch c {
			case '_':
				if quote == 0 {
					finish()
					continue
				}
				c = ' '
			case 'c':
				if quote != 0 {
					return nil, nil, nil, errors.New("env split-string stop escape inside quotes")
				}
				finish()
				return words, known, optional, nil
			case 'f':
				c = '\f'
			case 'n':
				c = '\n'
			case 'r':
				c = '\r'
			case 't':
				c = '\t'
			case 'v':
				c = '\v'
			case '"', '#', '$', '\'', '\\':
			default:
				return nil, nil, nil, fmt.Errorf("unsupported env split-string escape: %q", c)
			}
		} else if c == '$' && quote != '\'' {
			end := strings.IndexByte(src[i:], '}')
			if !strings.HasPrefix(src[i:], "${") || end < 3 || !assignment.MatchString(src[i+2:i+end]+"=") {
				return nil, nil, nil, errors.New("invalid env split-string variable")
			}
			i += end
			started, literal = true, false
			continue
		}
		started = true
		word.WriteByte(c)
	}
	if quote != 0 {
		return nil, nil, nil, errors.New("unclosed env split-string quote")
	}
	finish()
	return words, known, optional, nil
}

// literalArgs decodes one simple command whose words are entirely static.
func literalArgs(src string) ([]string, error) {
	tree, err := parse(src)
	if err != nil || len(tree.Stmts) != 1 {
		return nil, errors.New("invalid command words")
	}
	call, ok := tree.Stmts[0].Cmd.(*syntax.CallExpr)
	if !ok {
		return nil, errors.New("not a simple command")
	}
	args := make([]string, len(call.Args))
	for i, word := range call.Args {
		value, known := staticWord(word, nil)
		if !known {
			return nil, errors.New("dynamic command word")
		}
		args[i] = value
	}
	return args, nil
}

// shebang returns the static interpreter, including env option and split-string forms.
func shebang(src string) string {
	first, _, _ := strings.Cut(src, "\n")
	if !strings.HasPrefix(first, "#!") {
		return ""
	}
	command := strings.TrimSpace(strings.TrimPrefix(first, "#!"))
	// env split-string syntax is distinct from ordinary interpreter arguments.
	fields := strings.Fields(command)
	isEnv := len(fields) > 1 && filepath.Base(fields[0]) == "env"
	split := false
	if isEnv {
		rest := strings.TrimSpace(strings.TrimPrefix(command, fields[0]))
		short := regexp.MustCompile("^-[iv]*S").FindString(rest)
		switch {
		case short != "":
			command, split = strings.TrimPrefix(rest, short), true
		case strings.HasPrefix(rest, "--split-string="):
			command, split = strings.TrimPrefix(rest, "--split-string="), true
		default:
			command = rest
		}
	}
	args, err := literalArgs(command)
	known, optional := make([]bool, len(args)), make([]bool, len(args))
	for i := range known {
		known[i] = true
	}
	if split {
		args, known, optional, err = splitEnvString(command)
	}
	i := 0
	if err == nil && isEnv {
		for i < len(args) {
			if !known[i] {
				if optional[i] {
					i++
					continue
				}
				return ""
			}
			arg := args[i]
			if arg == "--" {
				i++
				break
			}
			if assignment.MatchString(arg) {
				i++
				continue
			}
			if arg == "--unset" || arg == "--chdir" {
				if i+1 >= len(args) || !known[i+1] {
					return ""
				}
				i += 2
				continue
			}
			if strings.HasPrefix(arg, "--") {
				i++
				continue
			}
			if strings.HasPrefix(arg, "-") {
				// GNU env short options cluster, and -u/-C take a value. The value
				// is the rest of the cluster when one follows and otherwise the
				// next argument, so skipping the cluster whole would select that
				// operand as the interpreter and report the file clean.
				rest := arg[1:]
				skip := 1
				for at := 0; at < len(rest); at++ {
					if rest[at] != 'u' && rest[at] != 'C' {
						continue
					}
					if at+1 == len(rest) {
						if i+1 >= len(args) || !known[i+1] {
							return ""
						}
						skip = 2
					}
					break
				}
				i += skip
				continue
			}
			break
		}
	}
	for i < len(optional) && optional[i] {
		i++
	}
	if err == nil && i < len(args) && known[i] {
		return args[i]
	}
	return ""
}

// file dispatches known executable formats and preserves the compatibility scan for others.
func (s *scanner) file(src string) (bool, error) {
	entry := shebang(src)
	if pythonInterpreter.MatchString(filepath.Base(entry)) {
		s.hits = append(s.hits, s.path+": Python source file (its shebang names python)")
		return true, nil
	}
	ext := filepath.Ext(s.path)
	declaredShell := shellName(entry) || ext == ".sh" || ext == ".bash"
	if !declaredShell && (ext == ".md" || ext == ".mdx") {
		return true, nil
	}
	if declaredShell {
		return true, s.source(src, 1, 0, true)
	}
	if devcontainerSourcePath(s.path) {
		if handled, err := s.devcontainerCommands(src); handled || err != nil {
			return handled, err
		}
	}

	if filepath.Base(s.path) == "package.json" {
		return true, s.packageScripts(src)
	}
	if (ext == ".yaml" || ext == ".yml") && strings.HasPrefix(filepath.ToSlash(s.path), ".github/workflows/") {
		return true, s.yaml(src)
	}
	if ext == ".yaml" || ext == ".yml" {
		return true, s.yamlCommands(src)
	}
	if dockerSourcePath(s.path) {
		if strings.Contains(src, "<<") {
			// Dockerfile heredocs require Dockerfile-level parsing. Preserve the
			// original scanner here instead of silently omitting their bodies.
			return false, nil
		}
		return true, s.docker(src)
	}
	// Known non-shell source formats retain the legacy invocation scan. A real
	// Go comment can declare an exemption; raw string contents never can.
	if ext == ".go" {
		fset := token.NewFileSet()
		if tree, err := goparser.ParseFile(fset, s.path, src, goparser.ParseComments); err == nil {
			var comments []string
			for _, group := range tree.Comments {
				comments = append(comments, group.Text())
			}
			if s.declaration(comments) {
				return true, nil
			}
			if err := s.goExec(fset, tree); err != nil {
				return false, err
			}
		}
		return false, s.goGenerate(src)
	}
	if makeSourcePath(s.path) {
		return true, s.makeRecipes(src)
	}
	switch ext {
	case ".js", ".jsx", ".mjs", ".cjs", ".ts", ".tsx", ".mts", ".cts", ".json", ".toml":
		return false, nil
	}
	if _, err := parse(src); err == nil {
		return true, s.source(src, 1, 0, true)
	}
	return false, nil
}

// packageScripts scans each JSON scripts value while retaining its original line number.
func (s *scanner) packageScripts(src string) error {
	if !json.Valid([]byte(src)) {
		return errors.New("cannot parse package scripts: invalid JSON")
	}
	decoder := json.NewDecoder(strings.NewReader(src))
	open, err := decoder.Token()
	if err != nil || open != json.Delim('{') {
		return errors.New("package.json must be an object")
	}
	for decoder.More() {
		key, err := decoder.Token()
		if err != nil {
			return err
		}
		if key != "scripts" {
			var ignored json.RawMessage
			if err := decoder.Decode(&ignored); err != nil {
				return err
			}
			continue
		}
		open, err := decoder.Token()
		if err != nil {
			return err
		}
		if open == nil {
			continue
		}
		if open != json.Delim('{') {
			return errors.New("package scripts must be an object")
		}
		for decoder.More() {
			if _, err := decoder.Token(); err != nil {
				return err
			}
			start := int(decoder.InputOffset())
			var program string
			if err := decoder.Decode(&program); err != nil {
				return err
			}
			fragment := src[start:int(decoder.InputOffset())]
			quote := strings.IndexByte(fragment, '"')
			if quote < 0 {
				return errors.New("package script must be a string")
			}
			line := 1 + strings.Count(src[:start+quote], "\n")
			if err := s.source(program, line, 0, false); err != nil {
				return err
			}
		}
		if _, err := decoder.Token(); err != nil {
			return err
		}
	}
	return nil
}

// workflowSchemaContext folds paths with identical future command positions together.
// Job names are interchangeable, and a path outside these schema prefixes can only
// contain data. Keeping arbitrary data paths would make alias memoization exponential.
func workflowSchemaContext(path []string) string {
	for _, command := range [][]string{
		{"jobs", "*", "steps", "*", "run"},
		{"jobs", "*", "steps", "*", "shell"},
		{"jobs", "*", "defaults", "run", "shell"},
		{"defaults", "run", "shell"},
	} {
		if len(path) > len(command) {
			continue
		}
		matches := true
		for i, part := range path {
			if i == 1 && command[0] == "jobs" {
				continue
			}
			if part != command[i] {
				matches = false
				break
			}
		}
		if matches {
			return strings.Join(command[:len(path)], "/")
		}
	}
	return "<data>"
}

// yaml follows workflow command fields and aliases without scanning descriptive values.
func (s *scanner) yaml(src string) error {
	var doc yaml.Node
	if err := yaml.Unmarshal([]byte(src), &doc); err != nil {
		return fmt.Errorf("cannot parse YAML commands: %w", err)
	}
	var comments []string
	var collect func(*yaml.Node)
	collect = func(node *yaml.Node) {
		comments = append(comments, node.HeadComment, node.LineComment, node.FootComment)
		for _, child := range node.Content {
			collect(child)
		}
	}
	collect(&doc)
	if s.declaration(comments) {
		return nil
	}
	active := make(map[*yaml.Node]bool)
	type visitKey struct {
		node    *yaml.Node
		context string
	}
	done := make(map[visitKey]bool)
	var visit func(*yaml.Node, []string) error
	visit = func(node *yaml.Node, path []string) (err error) {
		if active[node] {
			return errors.New("cyclic YAML alias")
		}
		key := visitKey{node: node, context: workflowSchemaContext(path)}
		if done[key] {
			return nil
		}
		active[node] = true
		defer func() {
			delete(active, node)
			if err == nil {
				done[key] = true
			}
		}()
		if node.Kind == yaml.AliasNode {
			return visit(node.Alias, path)
		}
		if node.Kind == yaml.MappingNode {
			for i := 0; i+1 < len(node.Content); i += 2 {
				key, value := node.Content[i], node.Content[i+1]
				// Keys remain data, but their aliases must still be cycle-checked.
				if err := visit(key, []string{"<key>"}); err != nil {
					return err
				}
				for key.Kind == yaml.AliasNode {
					key = key.Alias
				}
				if err := visit(value, append(path, key.Value)); err != nil {
					return err
				}
			}
			return nil
		}
		stepCommand := len(path) == 5 && path[0] == "jobs" && path[2] == "steps" && path[3] == "*" && (path[4] == "run" || path[4] == "shell")
		defaultShell := len(path) == 3 && path[0] == "defaults" && path[1] == "run" && path[2] == "shell"
		jobDefaultShell := len(path) == 5 && path[0] == "jobs" && path[2] == "defaults" && path[3] == "run" && path[4] == "shell"
		if node.Kind == yaml.ScalarNode && (stepCommand || defaultShell || jobDefaultShell) {
			line := node.Line
			if node.Style == yaml.LiteralStyle || node.Style == yaml.FoldedStyle {
				line++
			}
			// Expressions are runtime values, not shell syntax. Leave a
			// non-command placeholder while retaining all surrounding code.
			program := regexp.MustCompile(`(?s)\$\{\{.*?\}\}`).ReplaceAllString(node.Value, "__workflow_expression__")
			return s.source(program, line, 0, false)
		}
		if node.Kind == yaml.SequenceNode {
			path = append(path, "*")
		}
		for _, child := range node.Content {
			if err := visit(child, path); err != nil {
				return err
			}
		}
		return nil
	}
	return visit(&doc, nil)
}

// docker scans shell and JSON operands of Dockerfile execution instructions.
func (s *scanner) docker(src string) error {
	lines := strings.Split(src, "\n")
	env := map[string]string{}
	var comments []string
	for _, line := range lines {
		if strings.HasPrefix(strings.TrimSpace(line), "#") {
			comments = append(comments, strings.TrimSpace(line))
		}
	}
	if s.declaration(comments) {
		return nil
	}
	for i := 0; i < len(lines); i++ {
		line, first := strings.TrimSpace(lines[i]), i+1
		if strings.HasPrefix(line, "#") {
			continue
		}
		for strings.HasSuffix(line, "\\") && i+1 < len(lines) {
			i++
			if strings.HasPrefix(strings.TrimSpace(lines[i]), "#") {
				continue
			}
			line = strings.TrimSuffix(line, "\\") + lines[i]
		}
		fields := strings.Fields(line)
		if len(fields) == 0 {
			continue
		}
		// ONBUILD registers an instruction for the downstream build and
		// HEALTHCHECK runs its command repeatedly; both wrap a real execution
		// instruction whose operand must still be scanned.
		for len(fields) > 1 {
			verb := strings.ToUpper(fields[0])
			if verb != "ONBUILD" && verb != "HEALTHCHECK" {
				break
			}
			line = strings.TrimSpace(strings.TrimPrefix(line, fields[0]))
			for strings.HasPrefix(line, "--") {
				line = strings.TrimSpace(strings.TrimPrefix(line, strings.Fields(line)[0]))
			}
			fields = strings.Fields(line)
		}
		if len(fields) == 0 {
			continue
		}
		switch strings.ToUpper(fields[0]) {
		// SHELL overrides the interpreter used by every later shell-form RUN,
		// CMD and ENTRYPOINT, so an explicitly selected Python there would
		// otherwise run while each shell-form operand parsed as an ordinary
		// command and reported clean.
		// Docker persists literal ENV values for every later instruction, so a
		// shell-form RUN can execute an interpreter named only by an ENV value.
		case "ENV":
			recordDockerEnv(env, fields[1:])
			continue
		case "RUN", "CMD", "ENTRYPOINT", "SHELL":
		default:
			continue
		}
		operand := strings.TrimSpace(strings.TrimPrefix(line, fields[0]))
		for strings.HasPrefix(operand, "--") {
			flag := strings.Fields(operand)[0]
			operand = strings.TrimSpace(strings.TrimPrefix(operand, flag))
		}
		if strings.HasPrefix(operand, "[") {
			var args []string
			if err := json.Unmarshal([]byte(operand), &args); err != nil {
				return fmt.Errorf("cannot parse Dockerfile argv: %w", err)
			}
			known := make([]bool, len(args))
			for j := range known {
				known[j] = true
			}
			if _, err := s.argv(args, known, first, 0); err != nil {
				return err
			}
		} else if err := s.source(dockerEnvPrefix(env)+operand, first, 0, false); err != nil {
			return err
		}
	}
	return nil
}

// goExec reports statically named programs handed to os/exec constructors. The
// compatibility scanner reads Go source as if it were shell, so it splits at the
// call parenthesis and selects the first token -- "ctx," for CommandContext --
// and never examines the program-name argument at all.
func (s *scanner) goExec(fset *token.FileSet, tree *ast.File) error {
	// Only a real os/exec import binds these constructors, and a file may rename
	// it. A dot import or a local shadow is deliberately not resolved.
	packages := make(map[string]bool)
	for _, spec := range tree.Imports {
		path, unquoteErr := strconv.Unquote(spec.Path.Value)
		if unquoteErr != nil || path != "os/exec" {
			continue
		}
		if spec.Name == nil {
			packages["exec"] = true
		} else if spec.Name.Name != "_" && spec.Name.Name != "." {
			packages[spec.Name.Name] = true
		}
	}
	if len(packages) == 0 {
		return nil
	}
	var err error
	ast.Inspect(tree, func(node ast.Node) bool {
		if err != nil {
			return false
		}
		call, ok := node.(*ast.CallExpr)
		if !ok {
			return true
		}
		selector, ok := call.Fun.(*ast.SelectorExpr)
		if !ok {
			return true
		}
		pkg, ok := selector.X.(*ast.Ident)
		if !ok || !packages[pkg.Name] {
			return true
		}
		// CommandContext takes the context first; the program name follows.
		skip := 0
		switch selector.Sel.Name {
		case "Command":
		case "CommandContext":
			skip = 1
		default:
			return true
		}
		if len(call.Args) <= skip {
			return true
		}
		args := call.Args[skip:]
		values, known := make([]string, len(args)), make([]bool, len(args))
		for i, arg := range args {
			literal, isLiteral := arg.(*ast.BasicLit)
			if !isLiteral || literal.Kind != token.STRING {
				continue
			}
			value, unquoteErr := strconv.Unquote(literal.Value)
			if unquoteErr != nil {
				continue
			}
			values[i], known[i] = value, true
		}
		// A program built at run time is unknown, exactly as in shell.
		if !known[0] {
			return true
		}
		_, err = s.argv(values, known, fset.Position(call.Pos()).Line, 0)
		return true
	})
	return err
}
