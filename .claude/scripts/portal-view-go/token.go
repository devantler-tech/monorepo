// Command portal-view obtains and refreshes the short-lived viewer token.
package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"regexp"
	"strings"
	"sync"
	"time"
)

const (
	maxDiscoveryBytes = 64 << 10
	maxTokenBytes     = 64 << 10
	// refreshMargin re-mints a token this long before it expires, so a page
	// load never starts with a token that runs out halfway.
	refreshMargin = 60 * time.Second
)

var oauthErrorCode = regexp.MustCompile(`^[a-z_]{1,64}$`)

// tokenSource mints the viewer's short-lived tokens with the client
// credentials grant and keeps the current one in memory only.
type tokenSource struct {
	issuer   *url.URL
	clientID string
	secret   []byte
	client   *http.Client
	now      func() time.Time

	mu       sync.Mutex
	endpoint string
	token    string
	expires  time.Time
}

func newTokenSource(issuer *url.URL, clientID string, secret []byte, client *http.Client) *tokenSource {
	return &tokenSource{issuer: issuer, clientID: clientID, secret: secret, client: client, now: time.Now}
}

// Token returns a token that is valid for at least refreshMargin.
func (s *tokenSource) Token(ctx context.Context) (string, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.token != "" && s.now().Add(refreshMargin).Before(s.expires) {
		return s.token, nil
	}
	if s.endpoint == "" {
		endpoint, err := s.discover(ctx)
		if err != nil {
			return "", err
		}
		s.endpoint = endpoint
	}
	// The lifetime counts from when the issuer answered, so count it from
	// before the request: a slow response never overstates what is left.
	requested := s.now()
	token, lifetime, err := s.mint(ctx)
	if err != nil {
		return "", err
	}
	s.token, s.expires = token, requested.Add(lifetime)
	return s.token, nil
}

// discover reads the token endpoint from the issuer's OpenID configuration.
// The configuration must name the same issuer, and the endpoint must keep
// the issuer's scheme rules, so the secret never travels in clear text.
func (s *tokenSource) discover(ctx context.Context) (string, error) {
	u := *s.issuer
	u.Path = "/.well-known/openid-configuration"
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, u.String(), nil)
	if err != nil {
		return "", errors.New("cannot build the discovery request")
	}
	resp, err := s.client.Do(req)
	if err != nil {
		return "", errors.New("the issuer's discovery document is unreachable")
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return "", fmt.Errorf("the issuer's discovery document returned status %d", resp.StatusCode)
	}
	var doc struct {
		Issuer        string `json:"issuer"`
		TokenEndpoint string `json:"token_endpoint"`
	}
	body, err := io.ReadAll(io.LimitReader(resp.Body, maxDiscoveryBytes+1))
	if err != nil || len(body) > maxDiscoveryBytes || json.Unmarshal(body, &doc) != nil {
		return "", errors.New("the issuer's discovery document is unreadable")
	}
	if strings.TrimSuffix(doc.Issuer, "/") != strings.TrimSuffix(s.issuer.String(), "/") {
		return "", errors.New("the discovery document names a different issuer")
	}
	endpoint, err := url.Parse(doc.TokenEndpoint)
	if err != nil || endpoint.User != nil || endpoint.Fragment != "" {
		return "", errors.New("the discovery document has an invalid token endpoint")
	}
	// The secret goes only to the issuer's own origin, whatever the document says.
	if !sameOrigin(endpoint, s.issuer) {
		return "", errors.New("the token endpoint is not on the issuer's origin")
	}
	return endpoint.String(), nil
}

// mint asks for a client credentials token. Errors carry only the status and
// a plain OAuth error code, never a response body, the secret or a token.
func (s *tokenSource) mint(ctx context.Context) (string, time.Duration, error) {
	form := url.Values{"grant_type": {"client_credentials"}, "scope": {"openid"}}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, s.endpoint, strings.NewReader(form.Encode()))
	if err != nil {
		return "", 0, errors.New("cannot build the token request")
	}
	req.Header.Set("Content-Type", "application/x-www-form-urlencoded")
	req.Header.Set("Accept", "application/json")
	req.SetBasicAuth(url.QueryEscape(s.clientID), url.QueryEscape(string(s.secret)))
	resp, err := s.client.Do(req)
	if err != nil {
		return "", 0, errors.New("the token endpoint is unreachable")
	}
	defer resp.Body.Close()
	body, err := io.ReadAll(io.LimitReader(resp.Body, maxTokenBytes+1))
	if err != nil || len(body) > maxTokenBytes {
		return "", 0, errors.New("the token response is unreadable")
	}
	var out struct {
		AccessToken string `json:"access_token"`
		TokenType   string `json:"token_type"`
		ExpiresIn   int64  `json:"expires_in"`
		Error       string `json:"error"`
	}
	_ = json.Unmarshal(body, &out)
	if resp.StatusCode != http.StatusOK {
		if oauthErrorCode.MatchString(out.Error) {
			return "", 0, fmt.Errorf("the token endpoint refused the request: status %d, %s", resp.StatusCode, out.Error)
		}
		return "", 0, fmt.Errorf("the token endpoint refused the request: status %d", resp.StatusCode)
	}
	if out.AccessToken == "" || !strings.EqualFold(out.TokenType, "bearer") {
		return "", 0, errors.New("the token response has no bearer token")
	}
	for _, r := range out.AccessToken {
		if r <= 0x20 || r >= 0x7f {
			return "", 0, errors.New("the token response has a malformed token")
		}
	}
	// A token must outlive the refresh margin, or Token could not keep its promise.
	if out.ExpiresIn <= int64(refreshMargin/time.Second) || out.ExpiresIn > 3600 {
		return "", 0, errors.New("the token response has no usable lifetime")
	}
	return out.AccessToken, time.Duration(out.ExpiresIn) * time.Second, nil
}
