// Command portal-view manages the browser session that captures read-only portal views.
package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"sync/atomic"

	"github.com/chromedp/cdproto/accessibility"
	"github.com/chromedp/cdproto/cdp"
	"github.com/chromedp/cdproto/fetch"
	"github.com/chromedp/cdproto/network"
	"github.com/chromedp/chromedp"
)

// pageResult is what one route produced. It holds no page content.
type pageResult struct {
	route      string
	status     int64
	leftOrigin bool
	screenshot string
	snapshot   string
}

// browserSession is one headless Chrome with a fresh, temporary profile, so
// no cookie or human session of any kind is present.
type browserSession struct {
	ctx       context.Context
	cancel    context.CancelFunc
	portal    *url.URL
	tokens    *tokenSource
	mainFrame cdp.FrameID
	blocked   atomic.Int64
	policyErr atomic.Pointer[error]
	// leftPortal records a main-frame document requested off the portal
	// during the current visit. It is set before that document can load, so
	// a capture of off-portal content can never be reported as ok.
	leftPortal atomic.Bool
}

// quiet swallows chromedp's own log lines. They can quote protocol messages,
// and a message that continues a request carries the bearer header.
func quiet(string, ...any) {}

// testAllocatorOptions lets the fixture tests adapt Chrome to a CI runner.
// Nothing outside the tests sets it.
var testAllocatorOptions []chromedp.ExecAllocatorOption

func startBrowser(parent context.Context, cfg config, tokens *tokenSource) (*browserSession, error) {
	opts := append(chromedp.DefaultExecAllocatorOptions[:],
		chromedp.WindowSize(1280, 900),
		chromedp.CombinedOutput(io.Discard),
		// Popups would open targets this session does not intercept.
		chromedp.Flag("disable-popup-blocking", false),
	)
	if cfg.chrome != "" {
		opts = append(opts, chromedp.ExecPath(cfg.chrome))
	}
	opts = append(opts, testAllocatorOptions...)
	allocCtx, cancelAlloc := chromedp.NewExecAllocator(parent, opts...)
	ctx, cancelTab := chromedp.NewContext(allocCtx,
		chromedp.WithLogf(quiet), chromedp.WithErrorf(quiet), chromedp.WithDebugf(quiet),
		chromedp.WithBrowserOption(
			chromedp.WithBrowserLogf(quiet), chromedp.WithBrowserErrorf(quiet),
			chromedp.WithBrowserDebugf(quiet), chromedp.WithConsolef(quiet),
		),
	)
	s := &browserSession{
		ctx:    ctx,
		cancel: func() { cancelTab(); cancelAlloc() },
		portal: cfg.portal,
		tokens: tokens,
	}
	// The first action starts the browser and binds it to this context, so
	// it runs without a deadline.
	if err := chromedp.Do(ctx); err != nil {
		s.cancel()
		return nil, errors.New("cannot start headless Chrome; install Chrome or pass --chrome")
	}
	// Chrome names a tab's main frame after its target.
	if c := chromedp.FromContext(ctx); c != nil && c.Target != nil {
		s.mainFrame = cdp.FrameID(c.Target.TargetID)
	}
	if s.mainFrame == "" {
		s.cancel()
		return nil, errors.New("cannot identify the tab's main frame")
	}
	events := chromedp.Events(ctx, fetch.RequestPaused)
	go func() {
		for ev, err := range events {
			if err != nil {
				return
			}
			s.handle(ev)
		}
	}()
	// Intercept every request of the tab, on every origin.
	patterns := []*fetch.RequestPattern{{URLPattern: "*", RequestStage: fetch.RequestStageRequest}}
	if _, err := chromedp.Call(ctx, fetch.Enable, fetch.EnableParams{Patterns: patterns}); err != nil {
		s.cancel()
		return nil, errors.New("cannot enable request interception; refusing to load pages without it")
	}
	return s, nil
}

func (s *browserSession) close() { s.cancel() }

// handle answers one paused request. Any failure blocks the request.
func (s *browserSession) handle(ev fetch.EventRequestPaused) {
	if ev.Request == nil {
		return
	}
	if ev.ResourceType == network.ResourceTypeDocument && ev.FrameID == s.mainFrame {
		if u, err := url.Parse(ev.Request.URL); err != nil || !sameOrigin(u, s.portal) {
			s.leftPortal.Store(true)
		}
	}
	switch decide(s.portal, ev.Request.Method, ev.Request.URL, ev.Request.Headers) {
	case withBearer:
		token, err := s.tokens.Token(s.ctx)
		if err != nil {
			s.policyErr.CompareAndSwap(nil, &err)
			s.fail(ev.RequestID)
			return
		}
		if _, err := chromedp.Call(s.ctx, fetch.ContinueRequest, fetch.ContinueRequestParams{
			RequestID: ev.RequestID,
			Headers:   bearerHeaders(ev.Request.Headers, token),
		}); err != nil {
			s.abandon(ev.RequestID)
		}
	case unchanged:
		if _, err := chromedp.Call(s.ctx, fetch.ContinueRequest, fetch.ContinueRequestParams{RequestID: ev.RequestID}); err != nil {
			s.abandon(ev.RequestID)
		}
	default:
		if ev.ResourceType == network.ResourceTypeDocument {
			s.stay(ev.RequestID)
			return
		}
		s.fail(ev.RequestID)
	}
}

// abandon fails a request whose continuation the browser refused, such as
// one left behind when the page navigated. It is not a policy block.
func (s *browserSession) abandon(id fetch.RequestID) {
	_, _ = chromedp.Call(s.ctx, fetch.FailRequest, fetch.FailRequestParams{RequestID: id, ErrorReason: network.ErrorReasonAborted})
}

// stay answers a blocked page navigation, such as a form submission, inside
// the browser with an empty 204. Browsers keep the current page on a 204, so
// the capture still shows the page, and nothing reaches the network.
func (s *browserSession) stay(id fetch.RequestID) {
	s.blocked.Add(1)
	if _, err := chromedp.Call(s.ctx, fetch.FulfillRequest, fetch.FulfillRequestParams{RequestID: id, ResponseCode: http.StatusNoContent}); err != nil {
		_, _ = chromedp.Call(s.ctx, fetch.FailRequest, fetch.FailRequestParams{RequestID: id, ErrorReason: network.ErrorReasonBlockedByClient})
	}
}

func (s *browserSession) fail(id fetch.RequestID) {
	s.blocked.Add(1)
	_, _ = chromedp.Call(s.ctx, fetch.FailRequest, fetch.FailRequestParams{RequestID: id, ErrorReason: network.ErrorReasonBlockedByClient})
}

// visit loads one route, then saves a screenshot and an accessibility
// snapshot in the private output folder.
func (s *browserSession) visit(cfg config, out *os.Root, index int, route string, target *url.URL) (pageResult, error) {
	res := pageResult{route: route}
	ctx, cancel := context.WithTimeout(s.ctx, cfg.timeout)
	defer cancel()
	s.leftPortal.Store(false)
	resp, err := chromedp.Run(ctx, chromedp.NavigateResponse(target.String()))
	if perr := s.policyErr.Load(); perr != nil {
		return res, *perr
	}
	if err != nil || resp == nil {
		return res, fmt.Errorf("route %s did not load", route)
	}
	res.status = resp.Status
	if final, err := url.Parse(resp.URL); err != nil || !sameOrigin(final, s.portal) {
		res.leftOrigin = true
	}
	// Quality 100 makes Chrome encode PNG; anything lower is JPEG.
	shot, err := chromedp.Run(ctx, chromedp.FullScreenshot(100))
	if err != nil {
		return res, fmt.Errorf("route %s: cannot take a screenshot", route)
	}
	tree, err := chromedp.Call(ctx, accessibility.GetFullAXTree, accessibility.GetFullAXTreeParams{})
	if err != nil {
		return res, fmt.Errorf("route %s: cannot read the accessibility tree", route)
	}
	// The verdict covers the whole visit, not only the first response: a page
	// that navigated away before or during the capture left the portal.
	location, err := chromedp.Run(ctx, chromedp.Location())
	if u, perr := url.Parse(location); err != nil || perr != nil || !sameOrigin(u, s.portal) || s.leftPortal.Load() {
		res.leftOrigin = true
	}
	base := fmt.Sprintf("%02d-%s", index+1, slug(route))
	res.screenshot = filepath.Join(cfg.outDir, base+".png")
	res.snapshot = filepath.Join(cfg.outDir, base+".ax.txt")
	if err := writePrivate(out, base+".png", shot); err != nil {
		return res, err
	}
	if err := writePrivate(out, base+".ax.txt", []byte(renderAXTree(tree.Nodes))); err != nil {
		return res, err
	}
	return res, nil
}

var slugUnsafe = regexp.MustCompile(`[^a-z0-9]+`)

func slug(route string) string {
	s := strings.Trim(slugUnsafe.ReplaceAllString(strings.ToLower(route), "-"), "-")
	if s == "" {
		s = "root"
	}
	if len(s) > 60 {
		s = s[:60]
	}
	return s
}

// writePrivate creates name inside the output folder's handle, never through
// a path, so a replaced parent folder cannot redirect it.
func writePrivate(out *os.Root, name string, data []byte) error {
	f, err := out.OpenFile(name, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o600)
	if err != nil {
		return errors.New("cannot create an output file")
	}
	// A failed write or close leaves no partial file behind. The write's own
	// error is the one reported, so a close after it is only cleanup.
	if _, err := f.Write(data); err != nil {
		_ = f.Close()
		_ = out.Remove(name)
		return errors.New("cannot write an output file")
	}
	if err := f.Close(); err != nil {
		_ = out.Remove(name)
		return errors.New("cannot write an output file")
	}
	return nil
}

// renderAXTree prints the accessibility tree as indented "role "name""
// lines, skipping ignored nodes, so an agent can read the page as text.
func renderAXTree(nodes []*accessibility.Node) string {
	byID := make(map[accessibility.NodeID]*accessibility.Node, len(nodes))
	for _, n := range nodes {
		byID[n.NodeID] = n
	}
	var b strings.Builder
	seen := make(map[accessibility.NodeID]bool, len(nodes))
	var walk func(n *accessibility.Node, depth int)
	walk = func(n *accessibility.Node, depth int) {
		if n == nil || seen[n.NodeID] {
			return
		}
		seen[n.NodeID] = true
		next := depth
		if !n.Ignored {
			role, name, value := axText(n.Role), axText(n.Name), axText(n.Value)
			if role != "" && role != "none" && role != "generic" || name != "" {
				b.WriteString(strings.Repeat("  ", depth))
				b.WriteString(role)
				if name != "" {
					fmt.Fprintf(&b, " %q", name)
				}
				if value != "" {
					fmt.Fprintf(&b, " value=%q", value)
				}
				b.WriteByte('\n')
				next = depth + 1
			}
		}
		for _, id := range n.ChildIDs {
			walk(byID[id], next)
		}
	}
	for _, n := range nodes {
		if n.ParentID == "" {
			walk(n, 0)
		}
	}
	return b.String()
}

func axText(v *accessibility.Value) string {
	if v == nil || len(v.Value) == 0 {
		return ""
	}
	var s string
	if json.Unmarshal(v.Value, &s) == nil {
		return strings.TrimSpace(s)
	}
	return strings.TrimSpace(string(v.Value))
}
