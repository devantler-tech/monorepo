// Command portal-view validates capture inputs and the private output directory.
package main

import (
	"errors"
	"fmt"
	"io"
	"io/fs"
	"net"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"syscall"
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
// work, so the folder is owner-only and never inside a Git working tree. The
// folder must not exist yet: creating it reserves it for this run alone, and
// the helper never changes a folder it did not create. It returns a handle on
// the folder, and every output is created through that handle, so replacing
// a parent folder afterwards cannot redirect a file.
func prepareOutDir(dir string) (*os.Root, string, error) {
	abs, err := filepath.Abs(dir)
	if err != nil {
		return nil, "", errors.New("cannot resolve the output folder")
	}
	if insideGitWorkTree(abs) {
		return nil, "", errors.New("the output folder is inside a Git working tree; screenshots must stay out of every checkout")
	}
	if err := os.MkdirAll(filepath.Dir(abs), 0o700); err != nil {
		return nil, "", errors.New("cannot create the output folder")
	}
	if err := os.Mkdir(abs, 0o700); err != nil {
		if errors.Is(err, fs.ErrExist) {
			return nil, "", errors.New("the output folder already exists; name a new one, so each run has its own")
		}
		return nil, "", errors.New("cannot create the output folder")
	}
	// Past here the folder is this run's own and still empty: a refusal
	// removes it again, and Remove cannot delete a folder with content.
	refuse := func(msg string) (*os.Root, string, error) {
		_ = os.Remove(abs)
		return nil, "", errors.New(msg)
	}
	created, err := os.Lstat(abs)
	if err != nil || !created.IsDir() {
		return refuse("the output folder is not a directory")
	}
	// Resolve links before opening, so a linked parent that points into a
	// checkout is refused too.
	resolvedDir, err := filepath.EvalSymlinks(abs)
	if err != nil || insideGitWorkTree(resolvedDir) {
		return refuse("the output folder resolves inside a Git working tree")
	}
	// The checks above read paths. They hold for the folder that is opened
	// only if no other user can change those paths in between.
	if err := safeAncestry(resolvedDir); err != nil {
		return refuse(err.Error())
	}
	root, err := os.OpenRoot(resolvedDir)
	if err != nil {
		return refuse("cannot open the output folder")
	}
	if opened, err := root.Stat("."); err != nil || !os.SameFile(created, opened) {
		_ = root.Close()
		return refuse("the output folder changed while it was prepared")
	}
	if err := checkOutRoot(root); err != nil {
		_ = root.Close()
		return refuse(err.Error())
	}
	return root, resolvedDir, nil
}

// safeAncestry refuses a folder whose path another user could change. Every
// folder above it must belong to this user or root and be writable by no one
// else, unless its sticky bit stops others from moving entries they do not
// own, as on /tmp.
func safeAncestry(dir string) error {
	for d := filepath.Dir(dir); ; d = filepath.Dir(d) {
		info, err := os.Lstat(d)
		if err != nil || !info.IsDir() {
			return errors.New("cannot check the output folder's parents")
		}
		st, ok := info.Sys().(*syscall.Stat_t)
		if !ok || (int(st.Uid) != os.Getuid() && st.Uid != 0) {
			return errors.New("a parent of the output folder belongs to another user")
		}
		if info.Mode().Perm()&0o022 != 0 && info.Mode()&os.ModeSticky == 0 {
			return errors.New("a parent of the output folder is writable by other users")
		}
		if filepath.Dir(d) == d {
			return nil
		}
	}
}

// checkOutRoot requires the opened folder to be empty, then makes it
// owner-only. Both act on the handle, not on the path.
func checkOutRoot(root *os.Root) error {
	d, err := root.Open(".")
	if err != nil {
		return errors.New("cannot read the output folder")
	}
	names, err := d.Readdirnames(1)
	_ = d.Close()
	if len(names) != 0 {
		return errors.New("the output folder is not empty")
	}
	if err != nil && !errors.Is(err, io.EOF) {
		return errors.New("cannot read the output folder")
	}
	if err := root.Chmod(".", 0o700); err != nil {
		return errors.New("cannot make the output folder private")
	}
	if info, err := root.Stat("."); err != nil || !info.IsDir() || info.Mode().Perm() != 0o700 {
		return errors.New("the output folder is not a private directory")
	}
	return nil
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
