package main

import (
	"bytes"
	"context"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"testing"

	"github.com/chromedp/chromedp"
)

// seen records what a fixture server received, without the headers' values
// except for the one property under test.
type seen struct {
	mu       sync.Mutex
	requests []string // "METHOD /path auth=<Authorization value>"
}

func (s *seen) add(r *http.Request) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.requests = append(s.requests, fmt.Sprintf("%s %s auth=%s", r.Method, r.URL.Path, r.Header.Get("Authorization")))
}

func (s *seen) all() []string {
	s.mu.Lock()
	defer s.mu.Unlock()
	return append([]string(nil), s.requests...)
}

const pixel = "\x89PNG\r\n\x1a\n"

// TestBrowserAgainstFixtures drives the real headless Chrome against a fake
// issuer, a fake portal and a second origin. It proves the acceptance of
// monorepo#5487 with a fictional credential: the bearer reaches only the
// portal's origin, also across a redirect to the other origin; no request
// other than GET or HEAD leaves the browser, though the pages try a form
// submission, a fetch POST and a beacon; and neither the credential nor the
// token appears in stdout, stderr or any output file.
func TestBrowserAgainstFixtures(t *testing.T) {
	if runtime.GOOS == "linux" {
		// Hosted Linux runners restrict the user namespaces Chrome's sandbox
		// needs. The fixtures are local, and the sandbox is not under test.
		testAllocatorOptions = []chromedp.ExecAllocatorOption{chromedp.NoSandbox}
		t.Cleanup(func() { testAllocatorOptions = nil })
	}
	issuer := newFakeIssuer(t)
	var portalSeen, otherSeen seen

	other := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		otherSeen.add(r)
		w.Header().Set("Content-Type", "image/png")
		_, _ = w.Write([]byte(pixel))
	}))
	t.Cleanup(other.Close)

	mux := http.NewServeMux()
	page := func(body string) http.HandlerFunc {
		return func(w http.ResponseWriter, _ *http.Request) {
			w.Header().Set("Content-Type", "text/html; charset=utf-8")
			fmt.Fprintf(w, `<!doctype html><html lang="en"><head><title>Fixture</title></head><body>%s</body></html>`, body)
		}
	}
	mux.HandleFunc("GET /portal/company", page(fmt.Sprintf(`
<h1>Company workspace</h1>
<p>Placeholder customer</p>
<img alt="logo" src="%[1]s/logo.png">
<img alt="moved" src="/moved.png">
<form id="f" method="post" action="/portal/requests"><button>Send</button></form>
<script>
  fetch('/portal/api', {method: 'POST', body: 'x'}).catch(() => {});
  fetch('%[1]s/beacon', {method: 'POST', body: 'x', mode: 'no-cors'}).catch(() => {});
  navigator.sendBeacon('%[1]s/beacon2', 'x');
  window.addEventListener('load', () => document.getElementById('f').submit());
</script>`, other.URL)))
	mux.HandleFunc("GET /moved.png", func(w http.ResponseWriter, r *http.Request) {
		http.Redirect(w, r, other.URL+"/landing.png", http.StatusFound)
	})
	mux.HandleFunc("GET /portal/customer", func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusForbidden)
		page(`<h1>Not for agents</h1>`)(w, r)
	})
	// A page that answers 200 on the portal, then navigates away by script.
	mux.HandleFunc("GET /portal/away", page(fmt.Sprintf(`
<h1>Leaving</h1>
<script>location.replace('%s/elsewhere');</script>`, other.URL)))
	mux.HandleFunc("/", func(w http.ResponseWriter, r *http.Request) {
		if r.Method == http.MethodGet && r.URL.Path == "/favicon.ico" {
			w.WriteHeader(http.StatusNoContent)
			return
		}
		w.WriteHeader(http.StatusMethodNotAllowed)
	})
	portal := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		portalSeen.add(r)
		mux.ServeHTTP(w, r)
	}))
	t.Cleanup(portal.Close)

	dir := t.TempDir()
	credential := filepath.Join(dir, "credential")
	writeFile(t, credential, fictionalSecret+"\n", 0o600)
	outDir := filepath.Join(dir, "out")
	env := func(key string) string {
		if key == "PORTAL_VIEW_CHROME" {
			return os.Getenv(key)
		}
		return ""
	}
	var stdout, stderr bytes.Buffer
	code := run(context.Background(), []string{
		"--credential-file", credential, "--portal", portal.URL, "--issuer", issuer.URL,
		"--out", outDir, "/portal/company", "/portal/customer", "/portal/away",
	}, env, &stdout, &stderr)
	t.Logf("stdout:\n%s\nstderr:\n%s", stdout.String(), stderr.String())
	// What the servers received is checked first, so a broken policy is
	// reported as itself rather than as a failed run.
	defer func() {
		if code != 1 {
			t.Errorf("exit code %d, want 1 for the refused customer page", code)
		}
		if !strings.Contains(stdout.String(), "ok\t/portal/company\tstatus=200") ||
			!strings.Contains(stdout.String(), "not-ok\t/portal/customer\tstatus=403") {
			t.Errorf("missing route results in stdout")
		}
		// Its first response was a 200 on the portal; the script took it away.
		if !strings.Contains(stdout.String(), "left-portal\t/portal/away\tstatus=200") {
			t.Errorf("a page that navigated off the portal was not reported as left-portal")
		}
		if !strings.Contains(stdout.String(), "blocked ") {
			t.Errorf("the blocked requests were not reported")
		}
	}()

	token := issuer.token(1)
	if issuer.mints.Load() != 1 {
		t.Fatalf("%d tokens minted, want 1", issuer.mints.Load())
	}
	for _, r := range portalSeen.all() {
		if !strings.HasPrefix(r, "GET ") && !strings.HasPrefix(r, "HEAD ") {
			t.Errorf("the portal received a %s", strings.SplitN(r, " auth=", 2)[0])
		}
		if !strings.HasSuffix(r, "auth=Bearer "+token) {
			t.Errorf("a portal request went without the bearer: %s", strings.SplitN(r, " auth=", 2)[0])
		}
	}
	for _, want := range []string{"GET /portal/company", "GET /moved.png", "GET /portal/customer"} {
		found := false
		for _, r := range portalSeen.all() {
			found = found || strings.HasPrefix(r, want+" ")
		}
		if !found {
			t.Errorf("the portal never received %s", want)
		}
	}
	otherGot := otherSeen.all()
	for _, r := range otherGot {
		if !strings.HasPrefix(r, "GET ") {
			t.Errorf("the other origin received a %s", strings.SplitN(r, " auth=", 2)[0])
		}
		if !strings.HasSuffix(r, "auth=") {
			t.Errorf("the other origin received an Authorization header: %s", strings.SplitN(r, " auth=", 2)[0])
		}
	}
	for _, want := range []string{"GET /logo.png", "GET /landing.png"} {
		found := false
		for _, r := range otherGot {
			found = found || strings.HasPrefix(r, want+" ")
		}
		if !found {
			t.Errorf("the other origin never received %s, so the control did not run", want)
		}
	}

	secrets := []string{fictionalSecret, token}
	for _, s := range secrets {
		if strings.Contains(stdout.String(), s) || strings.Contains(stderr.String(), s) {
			t.Fatalf("a secret reached stdout or stderr")
		}
	}
	resolvedDir, err := filepath.EvalSymlinks(outDir)
	if err != nil {
		t.Fatal(err)
	}
	if info, err := os.Stat(resolvedDir); err != nil || info.Mode().Perm() != 0o700 {
		t.Fatalf("output folder mode %v, %v", info.Mode(), err)
	}
	entries, err := os.ReadDir(resolvedDir)
	if err != nil || len(entries) != 6 {
		t.Fatalf("got %d output files, want 6: %v", len(entries), err)
	}
	for _, e := range entries {
		path := filepath.Join(resolvedDir, e.Name())
		info, err := os.Stat(path)
		if err != nil || info.Mode().Perm() != 0o600 {
			t.Errorf("%s: mode %v, %v", e.Name(), info.Mode(), err)
		}
		data, err := os.ReadFile(path)
		if err != nil {
			t.Fatal(err)
		}
		for _, s := range secrets {
			if bytes.Contains(data, []byte(s)) {
				t.Errorf("%s contains a secret", e.Name())
			}
		}
	}
	snapshot, err := os.ReadFile(filepath.Join(resolvedDir, "01-portal-company.ax.txt"))
	if err != nil || !bytes.Contains(snapshot, []byte(`heading "Company workspace"`)) {
		t.Fatalf("the accessibility snapshot lacks the page heading: %v\n%s", err, snapshot)
	}
	shot, err := os.ReadFile(filepath.Join(resolvedDir, "01-portal-company.png"))
	if err != nil || !bytes.HasPrefix(shot, []byte(pixel)) {
		t.Fatalf("the screenshot is not a PNG: %v", err)
	}
}
