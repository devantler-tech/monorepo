package main

import (
	"bytes"
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"syscall"
	"testing"
	"time"

	"github.com/chromedp/cdproto/network"
)

const fictionalSecret = "fictional-viewer-secret-7c1d"

func mustURL(t *testing.T, raw string) *url.URL {
	t.Helper()
	u, err := url.Parse(raw)
	if err != nil {
		t.Fatal(err)
	}
	return u
}

func TestParseBaseURL(t *testing.T) {
	for _, ok := range []string{"https://portal.devantler.tech", "https://portal.devantler.tech/", "http://127.0.0.1:8080", "http://localhost:1"} {
		if _, err := parseBaseURL("x", ok); err != nil {
			t.Errorf("%s: unexpected refusal: %v", ok, err)
		}
	}
	for _, bad := range []string{"http://portal.devantler.tech", "https://portal.devantler.tech/portal", "https://u:p@portal.devantler.tech", "https://portal.devantler.tech?x=1", "portal.devantler.tech", "ftp://127.0.0.1", "https://portal.devantler.tech#a"} {
		if _, err := parseBaseURL("x", bad); err == nil {
			t.Errorf("%s: accepted, want refusal", bad)
		}
	}
}

func TestResolveRouteStaysOnThePortal(t *testing.T) {
	portal := mustURL(t, "https://portal.devantler.tech")
	got, err := resolveRoute(portal, "/portal/operator?tab=work#top")
	if err != nil || got.String() != "https://portal.devantler.tech/portal/operator?tab=work" {
		t.Fatalf("got %v, %v", got, err)
	}
	for _, bad := range []string{"//evil.example/x", "https://evil.example/", "portal", "", "/a\\b", "/a\nb", "/\x7f"} {
		if _, err := resolveRoute(portal, bad); err == nil {
			t.Errorf("%q: accepted, want refusal", bad)
		}
	}
}

func TestDecide(t *testing.T) {
	portal := mustURL(t, "https://portal.devantler.tech")
	auth := network.Headers{"authorization": "Bearer x"}
	cases := []struct {
		method, url string
		headers     network.Headers
		want        verdict
	}{
		{"GET", "https://portal.devantler.tech/portal", nil, withBearer},
		{"HEAD", "https://portal.devantler.tech:443/x", nil, withBearer},
		{"POST", "https://portal.devantler.tech/portal/requests", nil, block},
		{"PUT", "https://portal.devantler.tech/x", nil, block},
		{"OPTIONS", "https://portal.devantler.tech/x", nil, block},
		{"GET", "https://cdn.example/x.png", nil, unchanged},
		{"POST", "https://cdn.example/beacon", nil, block},
		{"GET", "https://cdn.example/x", auth, block},
		{"GET", "http://portal.devantler.tech/x", nil, unchanged},
		{"GET", "https://portal.devantler.tech:8443/x", nil, unchanged},
		{"GET", "https://login.devantler.tech/x", nil, unchanged},
		{"GET", "://bad", nil, block},
	}
	for _, c := range cases {
		if got := decide(portal, c.method, c.url, c.headers); got != c.want {
			t.Errorf("%s %s: got %d, want %d", c.method, c.url, got, c.want)
		}
	}
}

func TestBearerHeadersReplacesAnyPageAuthorization(t *testing.T) {
	got := bearerHeaders(network.Headers{"Accept": "text/html", "AUTHORIZATION": "Basic page"}, "tok")
	var auth []string
	for _, h := range got {
		if strings.EqualFold(h.Name, "Authorization") {
			auth = append(auth, h.Value)
		}
	}
	if len(auth) != 1 || auth[0] != "Bearer tok" || len(got) != 2 {
		t.Fatalf("got %+v", got)
	}
}

func writeFile(t *testing.T, path string, data string, mode os.FileMode) {
	t.Helper()
	if err := os.WriteFile(path, []byte(data), mode); err != nil {
		t.Fatal(err)
	}
	if err := os.Chmod(path, mode); err != nil {
		t.Fatal(err)
	}
}

func TestReadCredential(t *testing.T) {
	dir := t.TempDir()
	good := filepath.Join(dir, "good")
	writeFile(t, good, fictionalSecret+"\n", 0o600)
	if got, err := readCredential(good); err != nil || string(got) != fictionalSecret {
		t.Fatalf("got %q, %v", got, err)
	}
	link := filepath.Join(dir, "link")
	if err := os.Symlink(good, link); err != nil {
		t.Fatal(err)
	}
	if _, err := readCredential(link); err != nil {
		t.Fatalf("a link to a private file was refused: %v", err)
	}
	groupRead := filepath.Join(dir, "group-read")
	writeFile(t, groupRead, fictionalSecret, 0o640)
	if _, err := readCredential(groupRead); err != nil {
		t.Fatalf("a group-readable file was refused: %v", err)
	}
	refused := map[string]struct {
		data string
		mode os.FileMode
	}{
		"world-readable": {fictionalSecret, 0o644},
		"group-writable": {fictionalSecret, 0o660},
		"empty":          {"\n", 0o600},
		"two-lines":      {fictionalSecret + "\nsecond", 0o600},
		"with-space":     {"fictional secret", 0o600},
		"too-large":      {strings.Repeat("a", maxCredentialBytes+1), 0o600},
	}
	for name, c := range refused {
		path := filepath.Join(dir, name)
		writeFile(t, path, c.data, c.mode)
		_, err := readCredential(path)
		if err == nil {
			t.Errorf("%s: accepted, want refusal", name)
			continue
		}
		if strings.Contains(err.Error(), "fictional") {
			t.Errorf("%s: the error quotes the file content: %v", name, err)
		}
	}
	if _, err := readCredential(dir); err == nil {
		t.Error("a directory was accepted")
	}
	if _, err := readCredential(""); err == nil {
		t.Error("an empty path was accepted")
	}
	// A FIFO with no writer is refused at once, not waited on.
	fifo := filepath.Join(dir, "fifo")
	if err := syscall.Mkfifo(fifo, 0o600); err != nil {
		t.Fatal(err)
	}
	done := make(chan error, 1)
	go func() { _, err := readCredential(fifo); done <- err }()
	select {
	case err := <-done:
		if err == nil {
			t.Error("a FIFO was accepted")
		}
	case <-time.After(5 * time.Second):
		t.Fatal("reading a FIFO credential hung")
	}
}

func TestPrepareOutDir(t *testing.T) {
	base := t.TempDir()
	fresh := filepath.Join(base, "new", "run")
	root, got, err := prepareOutDir(fresh)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = root.Close() })
	if info, err := os.Stat(got); err != nil || info.Mode().Perm() != 0o700 {
		t.Fatalf("mode %v, %v", info.Mode(), err)
	}
	// A parent other users can change is refused, and the run's folder is
	// removed again; a sticky parent, like /tmp, is fine.
	shared := filepath.Join(base, "shared")
	if err := os.Mkdir(shared, 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.Chmod(shared, 0o777); err != nil {
		t.Fatal(err)
	}
	if _, _, err := prepareOutDir(filepath.Join(shared, "run")); err == nil {
		t.Error("a folder under a parent writable by others was accepted")
	}
	if _, err := os.Lstat(filepath.Join(shared, "run")); !os.IsNotExist(err) {
		t.Errorf("a refused run left its folder behind: %v", err)
	}
	if err := os.Chmod(shared, 0o777|os.ModeSticky); err != nil {
		t.Fatal(err)
	}
	if r, _, err := prepareOutDir(filepath.Join(shared, "run")); err != nil {
		t.Errorf("a folder under a sticky parent was refused: %v", err)
	} else {
		_ = r.Close()
	}
	// Creating the folder reserves it: a second run cannot share it.
	if _, _, err := prepareOutDir(fresh); err == nil {
		t.Error("a folder another run holds was accepted")
	}
	// An existing folder is refused, even an empty one, and keeps its mode.
	open := filepath.Join(base, "open")
	if err := os.Mkdir(open, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.Chmod(open, 0o755); err != nil {
		t.Fatal(err)
	}
	if _, _, err := prepareOutDir(open); err == nil {
		t.Error("an existing folder was accepted")
	}
	if info, err := os.Stat(open); err != nil || info.Mode().Perm() != 0o755 {
		t.Errorf("a refused folder changed mode: %v, %v", info.Mode(), err)
	}
	// A refused folder, or a link's target, keeps its mode.
	busy := filepath.Join(base, "busy")
	if err := os.Mkdir(busy, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.Chmod(busy, 0o755); err != nil {
		t.Fatal(err)
	}
	writeFile(t, filepath.Join(busy, "x"), "x", 0o600)
	if _, _, err := prepareOutDir(busy); err == nil {
		t.Error("a non-empty folder was accepted")
	}
	link := filepath.Join(base, "link")
	if err := os.Symlink(busy, link); err != nil {
		t.Fatal(err)
	}
	if _, _, err := prepareOutDir(link); err == nil {
		t.Error("a link in the last place was accepted")
	}
	if info, err := os.Stat(busy); err != nil || info.Mode().Perm() != 0o755 {
		t.Errorf("a refused folder changed mode: %v, %v", info.Mode(), err)
	}
	checkout := filepath.Join(base, "checkout")
	if err := os.MkdirAll(filepath.Join(checkout, ".git"), 0o700); err != nil {
		t.Fatal(err)
	}
	if _, _, err := prepareOutDir(filepath.Join(checkout, "shots")); err == nil {
		t.Error("a folder inside a Git working tree was accepted")
	}
	linked := filepath.Join(base, "linked")
	if err := os.Symlink(checkout, linked); err != nil {
		t.Fatal(err)
	}
	if _, _, err := prepareOutDir(filepath.Join(linked, "shots")); err == nil {
		t.Error("a folder that resolves inside a Git working tree was accepted")
	}
}

// fakeIssuer is a minimal OpenID provider with the client credentials grant.
type fakeIssuer struct {
	*httptest.Server
	mints    atomic.Int64
	lifetime int64
	token    func(n int64) string
	issuer   string // what discovery claims; the server URL when empty
	endpoint string // the token endpoint discovery names; the server's own when empty
	onMint   func() // runs while a token is minted, before the answer is sent
}

func newFakeIssuer(t *testing.T) *fakeIssuer {
	f := &fakeIssuer{lifetime: 300, token: func(n int64) string { return "fictional.token." + string(rune('a'+n)) }}
	mux := http.NewServeMux()
	mux.HandleFunc("GET /.well-known/openid-configuration", func(w http.ResponseWriter, _ *http.Request) {
		iss := f.issuer
		if iss == "" {
			iss = f.URL
		}
		ep := f.endpoint
		if ep == "" {
			ep = f.URL + "/token"
		}
		_ = json.NewEncoder(w).Encode(map[string]string{"issuer": iss, "token_endpoint": ep})
	})
	mux.HandleFunc("POST /token", func(w http.ResponseWriter, r *http.Request) {
		id, secret, ok := r.BasicAuth()
		if err := r.ParseForm(); err != nil || r.Form.Get("grant_type") != "client_credentials" || r.Form.Get("scope") != "openid" {
			w.WriteHeader(http.StatusBadRequest)
			_ = json.NewEncoder(w).Encode(map[string]string{"error": "unsupported_grant_type"})
			return
		}
		if !ok || id != defaultClientID || secret != fictionalSecret {
			w.WriteHeader(http.StatusUnauthorized)
			// A careless provider could echo input; the helper must not print it.
			_ = json.NewEncoder(w).Encode(map[string]string{"error": "invalid_client", "error_description": "bad secret " + secret})
			return
		}
		n := f.mints.Add(1)
		if f.onMint != nil {
			f.onMint()
		}
		_ = json.NewEncoder(w).Encode(map[string]any{"access_token": f.token(n), "token_type": "bearer", "expires_in": f.lifetime})
	})
	f.Server = httptest.NewServer(mux)
	t.Cleanup(f.Close)
	return f
}

func TestTokenSource(t *testing.T) {
	f := newFakeIssuer(t)
	iss := mustURL(t, f.URL)
	src := newTokenSource(iss, defaultClientID, []byte(fictionalSecret), f.Client())
	clock := time.Unix(1_000_000, 0)
	src.now = func() time.Time { return clock }
	first, err := src.Token(context.Background())
	if err != nil || first == "" {
		t.Fatalf("got %q, %v", first, err)
	}
	if again, _ := src.Token(context.Background()); again != first || f.mints.Load() != 1 {
		t.Fatalf("a fresh token was not reused: %d mints", f.mints.Load())
	}
	clock = clock.Add(250 * time.Second)
	if later, _ := src.Token(context.Background()); later == first || f.mints.Load() != 2 {
		t.Fatalf("a token near expiry was not replaced: %d mints", f.mints.Load())
	}

	// A slow answer: the lifetime counts from the request, not the reply.
	slow := newTokenSource(iss, defaultClientID, []byte(fictionalSecret), f.Client())
	var slowSeconds atomic.Int64
	slowSeconds.Store(2_000_000)
	slow.now = func() time.Time { return time.Unix(slowSeconds.Load(), 0) }
	f.onMint = func() { slowSeconds.Add(25) }
	if _, err := slow.Token(context.Background()); err != nil {
		t.Fatal(err)
	}
	f.onMint = nil
	if want := time.Unix(2_000_000, 0).Add(300 * time.Second); !slow.expires.Equal(want) {
		t.Fatalf("expiry %v, want %v", slow.expires, want)
	}

	// A lifetime no longer than the refresh margin is refused.
	for _, lifetime := range []int64{1, 60} {
		f.lifetime = lifetime
		short := newTokenSource(iss, defaultClientID, []byte(fictionalSecret), f.Client())
		if _, err := short.Token(context.Background()); err == nil {
			t.Errorf("a %d-second token was accepted", lifetime)
		}
	}
	f.lifetime = 300
}

func TestTokenErrorsNeverQuoteSecrets(t *testing.T) {
	f := newFakeIssuer(t)
	src := newTokenSource(mustURL(t, f.URL), defaultClientID, []byte("fictional-wrong-secret"), f.Client())
	_, err := src.Token(context.Background())
	if err == nil || !strings.Contains(err.Error(), "invalid_client") {
		t.Fatalf("got %v, want an invalid_client refusal", err)
	}
	if strings.Contains(err.Error(), "fictional") {
		t.Fatalf("the error quotes the secret: %v", err)
	}
	f.issuer = "https://other.example"
	src = newTokenSource(mustURL(t, f.URL), defaultClientID, []byte(fictionalSecret), f.Client())
	if _, err := src.Token(context.Background()); err == nil {
		t.Fatal("a discovery document naming another issuer was accepted")
	}
	// A token endpoint on another origin never receives the secret.
	var stolen atomic.Int64
	elsewhere := httptest.NewServer(http.HandlerFunc(func(http.ResponseWriter, *http.Request) { stolen.Add(1) }))
	t.Cleanup(elsewhere.Close)
	f.issuer, f.endpoint = "", elsewhere.URL+"/token"
	src = newTokenSource(mustURL(t, f.URL), defaultClientID, []byte(fictionalSecret), f.Client())
	if _, err := src.Token(context.Background()); err == nil || stolen.Load() != 0 {
		t.Fatalf("a token endpoint on another origin was used: %v, %d requests", err, stolen.Load())
	}
}

func TestRunRefusesBeforeTouchingTheNetwork(t *testing.T) {
	var out, errOut bytes.Buffer
	env := func(string) string { return "" }
	if code := run(context.Background(), []string{"/portal"}, env, &out, &errOut); code != 2 || !strings.Contains(errOut.String(), "credential") {
		t.Fatalf("no credential: code %d, stderr %q", code, errOut.String())
	}
	errOut.Reset()
	// Routes are checked before the credential, so the route must be the reason.
	if code := run(context.Background(), []string{"https://evil.example/"}, env, &out, &errOut); code != 2 ||
		!strings.Contains(errOut.String(), "a route must be a path") || strings.Contains(errOut.String(), "credential") {
		t.Fatalf("absolute route: code %d, stderr %q", code, errOut.String())
	}
	errOut.Reset()
	if code := run(context.Background(), nil, env, &out, &errOut); code != 2 || !strings.Contains(errOut.String(), "usage") {
		t.Fatalf("no route: code %d, stderr %q", code, errOut.String())
	}
	if out.Len() != 0 {
		t.Fatalf("refusals printed to stdout: %q", out.String())
	}
}
