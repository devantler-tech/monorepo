// Command pipefail-grep-guard interprets shell words when classifying command arguments.
package main

import (
	"strings"

	"mvdan.cc/sh/v3/syntax"
)

// unknown stands for the part of a word only the running shell could know (an expansion). It is
// a character no option name, digit or command name contains, so a test against a partial word
// decides only on the literal text bash would also have seen.
const unknown = "\x00"

// word is one argv word after quote removal, decided statically.
type word struct {
	val  string // the value bash would pass; in a partial word each expansion is one unknown
	lit  bool   // the whole word is literal, so val is exactly what the command receives
	show string // the spelling a finding prints
}

// argvWords converts parsed words without expanding anything: no variable is read, no
// substitution runs and no pathname is globbed, so a pattern like `*.log` stays a literal and the
// verdict never depends on the caller's working directory.
func argvWords(src string, ws []*syntax.Word) []word {
	out := make([]word, 0, len(ws))
	for _, w := range ws {
		out = append(out, toWord(src, w))
	}
	return out
}

// toWord converts one parsed word. Every literal piece is kept, quoted or not, and each expansion
// becomes one unknown character in its place: `"-q$extra"` still hands grep an argument starting
// with -q, and `-F$x-q` still carries the letter q, exactly as the Bash guard read them.
func toWord(src string, w *syntax.Word) word {
	var b strings.Builder
	lit := true
	for _, part := range w.Parts {
		if v, ok := literalPart(part); ok {
			b.WriteString(v)
			continue
		}
		lit = false
		dq, isDQ := part.(*syntax.DblQuoted)
		if !isDQ {
			b.WriteString(unknown)
			continue
		}
		for _, inner := range dq.Parts {
			if l, isLit := inner.(*syntax.Lit); isLit {
				b.WriteString(unescapeDouble(l.Value))
			} else {
				b.WriteString(unknown)
			}
		}
	}
	if lit {
		return word{val: b.String(), lit: true, show: b.String()}
	}
	return word{val: b.String(), show: src[w.Pos().Offset():w.End().Offset()]}
}

// literalPart returns the quote-removed value of a word part that needs no expansion.
func literalPart(part syntax.WordPart) (string, bool) {
	switch p := part.(type) {
	case *syntax.Lit:
		return unescapeBare(p.Value), true
	case *syntax.SglQuoted:
		if p.Dollar {
			return unescapeANSIC(p.Value), true
		}
		return p.Value, true
	case *syntax.DblQuoted:
		var b strings.Builder
		for _, inner := range p.Parts {
			l, ok := inner.(*syntax.Lit)
			if !ok {
				return "", false
			}
			b.WriteString(unescapeDouble(l.Value))
		}
		return b.String(), true
	}
	return "", false
}

// unescapeBare removes an unquoted backslash and keeps the character it escapes; a backslash
// before a newline is a line continuation and disappears with it.
func unescapeBare(s string) string {
	if !strings.Contains(s, `\`) {
		return s
	}
	var b strings.Builder
	for i := 0; i < len(s); i++ {
		if s[i] == '\\' && i+1 < len(s) {
			i++
			if s[i] != '\n' {
				b.WriteByte(s[i])
			}
			continue
		}
		b.WriteByte(s[i])
	}
	return b.String()
}

// unescapeDouble applies the escapes double quotes honour: a backslash is removed only before
// `$`, a backtick, `"`, `\` or a newline, and is literal before anything else.
func unescapeDouble(s string) string {
	if !strings.Contains(s, `\`) {
		return s
	}
	var b strings.Builder
	for i := 0; i < len(s); i++ {
		if s[i] == '\\' && i+1 < len(s) && strings.IndexByte("$`\"\\\n", s[i+1]) >= 0 {
			i++
			if s[i] != '\n' {
				b.WriteByte(s[i])
			}
			continue
		}
		b.WriteByte(s[i])
	}
	return b.String()
}

// unescapeANSIC decodes `$'…'` as bash does: the single-character escapes, octal `\NNN`, hex
// `\xHH`, Unicode `\uHHHH`/`\UHHHHHHHH` and control `\cX`, so `$'\x2d'q` is the option `-q`. An
// escape bash leaves alone keeps its backslash.
func unescapeANSIC(s string) string {
	if !strings.Contains(s, `\`) {
		return s
	}
	simple := map[byte]byte{'a': 7, 'b': 8, 'e': 27, 'E': 27, 'f': 12, 'n': 10, 'r': 13, 't': 9, 'v': 11, '\\': '\\', '\'': '\'', '"': '"', '?': '?'}
	var b strings.Builder
	for i := 0; i < len(s); i++ {
		if s[i] != '\\' || i+1 >= len(s) {
			b.WriteByte(s[i])
			continue
		}
		c := s[i+1]
		if r, ok := simple[c]; ok {
			b.WriteByte(r)
			i++
			continue
		}
		switch {
		case c >= '0' && c <= '7':
			v, n := digits(s[i+1:], 8, 3)
			b.WriteByte(byte(v))
			i += n
			continue
		case c == 'x' || c == 'u' || c == 'U':
			width := map[byte]int{'x': 2, 'u': 4, 'U': 8}[c]
			if v, n := digits(s[i+2:], 16, width); n > 0 {
				if c == 'x' {
					b.WriteByte(byte(v))
				} else {
					b.WriteRune(rune(v))
				}
				i += 1 + n
				continue
			}
		case c == 'c' && i+2 < len(s):
			b.WriteByte(s[i+2] & 0x1f)
			i += 2
			continue
		}
		b.WriteByte(s[i])
	}
	return b.String()
}

// digits reads up to limit digits of the given base from the front of s, returning the value and
// how many characters it consumed.
func digits(s string, base, limit int) (int, int) {
	v, n := 0, 0
	for n < limit && n < len(s) {
		d := strings.IndexByte("0123456789abcdef", lower(s[n]))
		if d < 0 || d >= base {
			break
		}
		v = v*base + d
		n++
	}
	return v, n
}

// lower folds an ASCII letter to lower case.
func lower(c byte) byte {
	if c >= 'A' && c <= 'Z' {
		return c + 32
	}
	return c
}

// isAssignmentWord matches a NAME=value word on its literal prefix; the value may be anything.
func isAssignmentWord(v string) bool {
	eq := strings.IndexByte(v, '=')
	if eq <= 0 {
		return false
	}
	for i := 0; i < eq; i++ {
		c := v[i]
		if c != '_' && (c < 'A' || c > 'Z') && (c < 'a' || c > 'z') && (i == 0 || c < '0' || c > '9') {
			return false
		}
	}
	return true
}
