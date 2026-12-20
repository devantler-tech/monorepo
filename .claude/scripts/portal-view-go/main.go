// Command portal-view loads production portal pages as the read-only agent
// viewer, so an agent can check that a change looks right without the
// maintainer's passkey or any human login (monorepo#5487, design on #5486).
//
// It mints the viewer's short-lived token with the client credentials grant
// inside this process, sends it only to the portal's own origin, lets only GET
// and HEAD requests leave the capture tab, and writes a screenshot and an
// accessibility snapshot per route to a private folder outside every
// checkout. That browser policy covers the capture tab, the only place the
// token is ever attached; popups are blocked, and any other browser target
// would hold no token. The enforced boundary is the portal's own: the viewer
// grant answers GET and HEAD only and redacts customer data server-side.
// Chrome always runs with its sandbox, so the helper refuses to run as root.
// The credential and the token never reach stdout, stderr, files, URLs or
// process arguments. The portal redacts customer data for this
// viewer, but screenshots still show internal work: never attach them to a
// public issue, pull request or comment.
//
// Exit codes: 0 every route loaded with a 2xx status on the portal; 1 a
// route returned another status or left the portal (each is printed); 2
// UNKNOWN: a usage error, an unreadable credential, a refused token or a
// browser failure.
package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"io"
	"net/http"
	"os"
	"time"
)

const (
	defaultPortal   = "https://portal.devantler.tech"
	defaultIssuer   = "https://login.devantler.tech"
	defaultClientID = "business-portal-viewer"
)

func main() {
	os.Exit(run(context.Background(), os.Args[1:], os.Getenv, os.Stdout, os.Stderr))
}

func usage(w io.Writer) {
	fmt.Fprint(w, `usage: portal-view.sh [flags] ROUTE...

Loads each ROUTE (a path such as /portal/operator) on the portal as the
read-only agent viewer and writes a screenshot and an accessibility snapshot
for it to a private folder. Prints one line per route with its status and
files. Never attach the files to a public artifact.

flags:
  --credential-file PATH  the viewer client's secret (env PORTAL_VIEW_CREDENTIAL_FILE)
  --client-id ID          the viewer client (env PORTAL_VIEW_CLIENT_ID, default business-portal-viewer)
  --portal URL            the portal's origin (env PORTAL_VIEW_PORTAL, default https://portal.devantler.tech)
  --issuer URL            the token issuer (env PORTAL_VIEW_ISSUER, default https://login.devantler.tech)
  --out DIR               a new private folder outside every checkout, created for this run (default: the user cache)
  --chrome PATH           the Chrome or Chromium executable (env PORTAL_VIEW_CHROME)
  --timeout DURATION      the limit for each route (default 60s)
`)
}

func envOr(getenv func(string) string, key, fallback string) string {
	if v := getenv(key); v != "" {
		return v
	}
	return fallback
}

func parseArgs(args []string, getenv func(string) string, stderr io.Writer) (config, error) {
	fs := flag.NewFlagSet("portal-view", flag.ContinueOnError)
	fs.SetOutput(io.Discard)
	credential := fs.String("credential-file", getenv("PORTAL_VIEW_CREDENTIAL_FILE"), "")
	clientID := fs.String("client-id", envOr(getenv, "PORTAL_VIEW_CLIENT_ID", defaultClientID), "")
	portal := fs.String("portal", envOr(getenv, "PORTAL_VIEW_PORTAL", defaultPortal), "")
	issuer := fs.String("issuer", envOr(getenv, "PORTAL_VIEW_ISSUER", defaultIssuer), "")
	out := fs.String("out", "", "")
	chrome := fs.String("chrome", getenv("PORTAL_VIEW_CHROME"), "")
	timeout := fs.Duration("timeout", 60*time.Second, "")
	if err := fs.Parse(args); err != nil {
		usage(stderr)
		return config{}, errors.New("invalid flags")
	}
	cfg := config{clientID: *clientID, credentialFile: *credential, chrome: *chrome, timeout: *timeout}
	var err error
	if cfg.portal, err = parseBaseURL("--portal", *portal); err != nil {
		return config{}, err
	}
	if cfg.issuer, err = parseBaseURL("--issuer", *issuer); err != nil {
		return config{}, err
	}
	if cfg.clientID == "" {
		return config{}, errors.New("--client-id must not be empty")
	}
	if cfg.timeout <= 0 || cfg.timeout > 10*time.Minute {
		return config{}, errors.New("--timeout must be between 0 and 10m")
	}
	cfg.routes = fs.Args()
	if len(cfg.routes) == 0 {
		usage(stderr)
		return config{}, errors.New("no route given")
	}
	if len(cfg.routes) > maxRoutes {
		return config{}, fmt.Errorf("at most %d routes per run", maxRoutes)
	}
	for _, r := range cfg.routes {
		if _, err := resolveRoute(cfg.portal, r); err != nil {
			return config{}, fmt.Errorf("route %q: %w", r, err)
		}
	}
	cfg.outDir = *out
	if cfg.outDir == "" {
		if cfg.outDir, err = defaultOutDir(time.Now()); err != nil {
			return config{}, err
		}
	}
	return cfg, nil
}

func run(ctx context.Context, args []string, getenv func(string) string, stdout, stderr io.Writer) int {
	cfg, err := parseArgs(args, getenv, stderr)
	if err != nil {
		fmt.Fprintf(stderr, "portal-view: %v\n", err)
		return 2
	}
	// Chrome refuses its sandbox as root, and chromedp then drops it silently.
	// Production pages are never rendered without the sandbox.
	if os.Geteuid() == 0 {
		fmt.Fprintln(stderr, "portal-view: refusing to run as root, where Chrome runs without its sandbox; run as an ordinary user")
		return 2
	}
	secret, err := readCredential(cfg.credentialFile)
	if err != nil {
		fmt.Fprintf(stderr, "portal-view: %v\n", err)
		return 2
	}
	tokens := newTokenSource(cfg.issuer, cfg.clientID, secret, &http.Client{
		Timeout: 30 * time.Second,
		// Redirects could carry the secret's request elsewhere: refuse them.
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
	})
	// Mint before starting a browser, so a refused credential fails fast.
	if _, err := tokens.Token(ctx); err != nil {
		fmt.Fprintf(stderr, "portal-view: %v\n", err)
		return 2
	}
	out, outDir, err := prepareOutDir(cfg.outDir)
	if err != nil {
		fmt.Fprintf(stderr, "portal-view: %v\n", err)
		return 2
	}
	defer out.Close()
	cfg.outDir = outDir
	session, err := startBrowser(ctx, cfg, tokens)
	if err != nil {
		fmt.Fprintf(stderr, "portal-view: %v\n", err)
		return 2
	}
	defer session.close()
	fmt.Fprintf(stdout, "output %s (private: keep it out of public artifacts)\n", cfg.outDir)
	code := 0
	for i, route := range cfg.routes {
		target, _ := resolveRoute(cfg.portal, route)
		res, err := session.visit(cfg, out, i, route, target)
		if err != nil {
			fmt.Fprintf(stderr, "portal-view: %v\n", err)
			return 2
		}
		verdict := "ok"
		switch {
		case res.leftOrigin:
			verdict, code = "left-portal", 1
		case res.status < 200 || res.status > 299:
			verdict, code = "not-ok", 1
		}
		fmt.Fprintf(stdout, "%s\t%s\tstatus=%d\tscreenshot=%s\tsnapshot=%s\n", verdict, route, res.status, res.screenshot, res.snapshot)
	}
	if n := session.blocked.Load(); n > 0 {
		fmt.Fprintf(stdout, "blocked %d request(s) that were not GET or HEAD, or carried a bearer off the portal\n", n)
	}
	return code
}
