package main

import (
	"errors"
	"fmt"
	"net"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"time"
)

const maxRoutes = 50

// config is the validated input of one run.
type config struct {
	portal         *url.URL
	issuer         *url.URL
	clientID       string
	credentialFile string
	outDir         string
	chrome         string
	routes         []string
	timeout        time.Duration
}

// parseBaseURL accepts an origin with no path, query, fragment or user info.
// It must be https, or http on a loopback host, which only the fixtures use.
func parseBaseURL(name, raw string) (*url.URL, error) {
	u, err := url.Parse(raw)
	if err != nil || u.Host == "" || u.Opaque != "" {
		return nil, fmt.Errorf("%s must be an absolute URL", name)
	}
	if u.User != nil || u.RawQuery != "" || u.Fragment != "" || (u.Path != "" && u.Path != "/") {
		return nil, fmt.Errorf("%s must be an origin, with no path, query, fragment or user info", name)
	}
	switch {
	case u.Scheme == "https":
	case u.Scheme == "http" && isLoopback(u.Hostname()):
	default:
		return nil, fmt.Errorf("%s must use https", name)
	}
	u.Path = ""
	return u, nil
}

func isLoopback(host string) bool {
	if host == "localhost" {
		return true
	}
	ip := net.ParseIP(host)
	return ip != nil && ip.IsLoopback()
}

// sameOrigin compares scheme, host and effective port.
func sameOrigin(a, b *url.URL) bool {
	return strings.EqualFold(a.Scheme, b.Scheme) &&
		strings.EqualFold(a.Hostname(), b.Hostname()) &&
		effectivePort(a) == effectivePort(b)
}

func effectivePort(u *url.URL) string {
	if p := u.Port(); p != "" {
		return p
	}
	switch strings.ToLower(u.Scheme) {
	case "https":
		return "443"
	case "http":
		return "80"
	}
	return ""
}

// resolveRoute turns one route argument into an absolute URL on the portal.
// A route is a path on the portal, never another origin.
func resolveRoute(portal *url.URL, route string) (*url.URL, error) {
	if !strings.HasPrefix(route, "/") || strings.HasPrefix(route, "//") {
		return nil, errors.New("a route must be a path that starts with a single /")
	}
	for _, r := range route {
		if r < 0x20 || r == 0x7f || r == '\\' {
			return nil, errors.New("a route must not contain control characters or backslashes")
		}
	}
	ref, err := url.Parse(route)
	if err != nil || ref.Scheme != "" || ref.Host != "" || ref.User != nil {
		return nil, errors.New("a route must be a path on the portal")
	}
	ref.Fragment = ""
	target := portal.ResolveReference(ref)
	if !sameOrigin(target, portal) {
		return nil, errors.New("a route must stay on the portal's origin")
	}
	return target, nil
}

// defaultOutDir is a new folder in the user's cache, outside every checkout.
func defaultOutDir(now time.Time) (string, error) {
	cache, err := os.UserCacheDir()
	if err != nil {
		return "", errors.New("no user cache folder for the output; pass --out")
	}
	return filepath.Join(cache, "portal-view", fmt.Sprintf("%s-%d", now.UTC().Format("20060102T150405Z"), os.Getpid())), nil
}

// prepareOutDir creates the private output folder. Screenshots show internal
// work, so the folder is owner-only and never inside a Git working tree.
func prepareOutDir(dir string) (string, error) {
	abs, err := filepath.Abs(dir)
	if err != nil {
		return "", errors.New("cannot resolve the output folder")
	}
	if insideGitWorkTree(abs) {
		return "", errors.New("the output folder is inside a Git working tree; screenshots must stay out of every checkout")
	}
	if err := os.MkdirAll(abs, 0o700); err != nil {
		return "", errors.New("cannot create the output folder")
	}
	if err := os.Chmod(abs, 0o700); err != nil {
		return "", errors.New("cannot make the output folder private")
	}
	info, err := os.Lstat(abs)
	if err != nil || !info.IsDir() || info.Mode().Perm() != 0o700 {
		return "", errors.New("the output folder is not a private directory")
	}
	entries, err := os.ReadDir(abs)
	if err != nil {
		return "", errors.New("cannot read the output folder")
	}
	if len(entries) != 0 {
		return "", errors.New("the output folder is not empty")
	}
	// Resolve links only after the checks above, so a linked parent that
	// points into a checkout is refused too.
	real, err := filepath.EvalSymlinks(abs)
	if err != nil || insideGitWorkTree(real) {
		return "", errors.New("the output folder resolves inside a Git working tree")
	}
	return real, nil
}

// insideGitWorkTree reports whether dir or any parent holds a .git entry.
func insideGitWorkTree(dir string) bool {
	for d := filepath.Clean(dir); ; {
		if _, err := os.Lstat(filepath.Join(d, ".git")); err == nil {
			return true
		}
		parent := filepath.Dir(d)
		if parent == d {
			return false
		}
		d = parent
	}
}
