// Package kube is a small read-only client for the Kubernetes API: GET of one object or one page of a list, with a
// timeout on every call and a limit on every response. It has no method that sends a body, so it cannot write.
package kube

import (
	"context"
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"regexp"
	"strings"
	"time"
)

// Object is a decoded API object.
type Object = map[string]any

// StatusError is an answer other than 200 from the API server.
type StatusError struct {
	Code int
	Path string
}

func (e *StatusError) Error() string {
	return fmt.Sprintf("GET %s: %d %s", e.Path, e.Code, http.StatusText(e.Code))
}

// IsNotFound reports whether err is a 404 from the API server.
func IsNotFound(err error) bool {
	var se *StatusError
	return errors.As(err, &se) && se.Code == http.StatusNotFound
}

// ErrTooLarge is returned when a response is larger than the client's limit.
var ErrTooLarge = errors.New("the response is larger than the limit")

// Client reads from the API server with the pod's service account token.
type Client struct {
	Base     string
	Token    func() (string, error)
	HTTP     *http.Client
	Timeout  time.Duration
	MaxBytes int64
}

// NewInCluster returns a client that trusts the cluster CA and reads the projected token from tokenFile on every
// call, so a token the kubelet has rotated is picked up.
func NewInCluster(base, tokenFile, caFile string, timeout time.Duration, maxBytes int64) (*Client, error) {
	pool := x509.NewCertPool()
	ca, err := os.ReadFile(caFile)
	if err != nil {
		return nil, fmt.Errorf("read the cluster CA: %w", err)
	}
	if !pool.AppendCertsFromPEM(ca) {
		return nil, errors.New("the cluster CA file holds no certificate")
	}
	transport := &http.Transport{
		TLSClientConfig:       &tls.Config{RootCAs: pool, MinVersion: tls.VersionTLS12},
		MaxIdleConns:          4,
		IdleConnTimeout:       90 * time.Second,
		TLSHandshakeTimeout:   timeout,
		ResponseHeaderTimeout: timeout,
	}
	return &Client{
		Base:     strings.TrimRight(base, "/"),
		Token:    FileToken(tokenFile),
		HTTP:     &http.Client{Transport: transport, CheckRedirect: noRedirect},
		Timeout:  timeout,
		MaxBytes: maxBytes,
	}, nil
}

// FileToken reads a token file on every call.
func FileToken(path string) func() (string, error) {
	return func() (string, error) {
		b, err := os.ReadFile(path)
		if err != nil {
			return "", fmt.Errorf("read the service account token: %w", err)
		}
		t := strings.TrimSpace(string(b))
		if t == "" {
			return "", errors.New("the service account token file is empty")
		}
		return t, nil
	}
}

func noRedirect(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }

// do performs one GET with the client's timeout (or the context's, if it ends first) and returns the body.
func (c *Client) do(ctx context.Context, path string, q url.Values) ([]byte, error) {
	ctx, cancel := context.WithTimeout(ctx, c.Timeout)
	defer cancel()
	u := c.Base + path
	if len(q) > 0 {
		u += "?" + q.Encode()
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, u, nil)
	if err != nil {
		return nil, err
	}
	req.Header.Set("Accept", "application/json")
	if c.Token != nil {
		tok, err := c.Token()
		if err != nil {
			return nil, err
		}
		req.Header.Set("Authorization", "Bearer "+tok)
	}
	resp, err := c.HTTP.Do(req)
	if err != nil {
		return nil, err
	}
	defer func() { _ = resp.Body.Close() }()
	if resp.StatusCode != http.StatusOK {
		_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, 64<<10))
		return nil, &StatusError{Code: resp.StatusCode, Path: path}
	}
	limit := c.MaxBytes
	if limit <= 0 {
		limit = 8 << 20
	}
	body, err := io.ReadAll(io.LimitReader(resp.Body, limit+1))
	if err != nil {
		return nil, err
	}
	if int64(len(body)) > limit {
		return nil, ErrTooLarge
	}
	return body, nil
}

// Exists reports whether the object at path exists, without decoding it. 404 is false; any other failure is an
// error, which the caller treats as "cannot tell".
func (c *Client) Exists(ctx context.Context, path string) (bool, error) {
	_, err := c.do(ctx, path, nil)
	if err == nil {
		return true, nil
	}
	if IsNotFound(err) {
		return false, nil
	}
	return false, err
}

// Get returns one object.
func (c *Client) Get(ctx context.Context, path string) (Object, error) {
	body, err := c.do(ctx, path, nil)
	if err != nil {
		return nil, err
	}
	var o Object
	if err := json.Unmarshal(body, &o); err != nil {
		return nil, fmt.Errorf("decode %s: %w", path, err)
	}
	return o, nil
}

// List returns the first page of a list, of at most limit items, and whether more were left out.
func (c *Client) List(ctx context.Context, path string, q url.Values, limit int) ([]Object, bool, error) {
	qq := url.Values{}
	for k, v := range q {
		qq[k] = v
	}
	qq.Set("limit", fmt.Sprint(limit))
	body, err := c.do(ctx, path, qq)
	if err != nil {
		return nil, false, err
	}
	var l struct {
		Metadata struct {
			Continue string `json:"continue"`
		} `json:"metadata"`
		Items []Object `json:"items"`
	}
	if err := json.Unmarshal(body, &l); err != nil {
		return nil, false, fmt.Errorf("decode %s: %w", path, err)
	}
	return l.Items, l.Metadata.Continue != "", nil
}

var nameRE = regexp.MustCompile(`^[a-z0-9]([-a-z0-9.]{0,251}[a-z0-9])?$`)

// ValidName reports whether s is a valid Kubernetes object or namespace name (a DNS-1123 subdomain). Every name
// that goes into a path or a query passes this first, so a label value cannot change the path or the query.
func ValidName(s string) bool { return nameRE.MatchString(s) && !strings.Contains(s, "..") }
