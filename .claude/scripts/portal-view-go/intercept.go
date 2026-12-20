// Command portal-view applies the capture tab's read-only request policy.
package main

import (
	"net/url"
	"sort"
	"strings"

	"github.com/chromedp/cdproto/fetch"
	"github.com/chromedp/cdproto/network"
)

type verdict int

const (
	// block fails the request in the browser. It never reaches the network.
	block verdict = iota
	// withBearer sends the request with the viewer's token added.
	withBearer
	// unchanged sends the request exactly as the browser built it.
	unchanged
)

// decide is the whole request policy. Every request the page makes passes
// through it before it leaves the browser:
//   - only GET and HEAD leave; a form submission, fetch POST or CORS preflight
//     is blocked on every origin, so nothing in production changes;
//   - only the portal's own origin gets the bearer;
//   - a request to any other origin that somehow already carries an
//     Authorization header is blocked rather than sent.
func decide(portal *url.URL, method, rawURL string, headers network.Headers) verdict {
	if method != "GET" && method != "HEAD" {
		return block
	}
	u, err := url.Parse(rawURL)
	if err != nil {
		return block
	}
	if sameOrigin(u, portal) {
		return withBearer
	}
	for name := range headers {
		if strings.EqualFold(name, "Authorization") {
			return block
		}
	}
	return unchanged
}

// bearerHeaders copies the browser's headers, drops any Authorization header
// the page set and adds the viewer's token. Overrides apply to this request
// only: Chrome does not carry them over to a redirect, and the redirected
// request passes through decide again.
func bearerHeaders(headers network.Headers, token string) []*fetch.HeaderEntry {
	names := make([]string, 0, len(headers))
	for name := range headers {
		if !strings.EqualFold(name, "Authorization") {
			names = append(names, name)
		}
	}
	sort.Strings(names)
	out := make([]*fetch.HeaderEntry, 0, len(names)+1)
	for _, name := range names {
		if value, ok := headers[name].(string); ok {
			out = append(out, &fetch.HeaderEntry{Name: name, Value: value})
		}
	}
	return append(out, &fetch.HeaderEntry{Name: "Authorization", Value: "Bearer " + token})
}
