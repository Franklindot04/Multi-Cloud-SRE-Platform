package kube

import (
	"context"
	"errors"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

func client(url string) *Client {
	return &Client{Base: url, Token: func() (string, error) { return "test-token", nil }, HTTP: &http.Client{CheckRedirect: noRedirect}, Timeout: 200 * time.Millisecond, MaxBytes: 1024}
}

func TestGetListAndExists(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodGet {
			t.Errorf("method %s", r.Method)
		}
		if r.Header.Get("Authorization") != "Bearer test-token" {
			t.Errorf("no token")
		}
		switch r.URL.Path {
		case "/api/v1/namespaces/shop/pods/a":
			_, _ = w.Write([]byte(`{"metadata":{"name":"a"}}`))
		case "/api/v1/namespaces/shop/pods":
			if r.URL.Query().Get("limit") != "2" || r.URL.Query().Get("labelSelector") != "app=x" {
				t.Errorf("query %s", r.URL.RawQuery)
			}
			_, _ = w.Write([]byte(`{"metadata":{"continue":"abc"},"items":[{"metadata":{"name":"a"}},{"metadata":{"name":"b"}}]}`))
		default:
			http.NotFound(w, r)
		}
	}))
	defer srv.Close()
	c := client(srv.URL)
	o, err := c.Get(context.Background(), "/api/v1/namespaces/shop/pods/a")
	if err != nil || o["metadata"].(map[string]any)["name"] != "a" {
		t.Fatalf("get: %v %v", o, err)
	}
	items, more, err := c.List(context.Background(), "/api/v1/namespaces/shop/pods", map[string][]string{"labelSelector": {"app=x"}}, 2)
	if err != nil || len(items) != 2 || !more {
		t.Fatalf("list: %v %v %v", items, more, err)
	}
	ok, err := c.Exists(context.Background(), "/api/v1/namespaces/shop/pods/a")
	if !ok || err != nil {
		t.Errorf("exists: %v %v", ok, err)
	}
	ok, err = c.Exists(context.Background(), "/api/v1/namespaces/shop/pods/missing")
	if ok || err != nil {
		t.Errorf("a 404 must be false without an error: %v %v", ok, err)
	}
	if _, err := c.Get(context.Background(), "/missing"); !IsNotFound(err) {
		t.Errorf("not found: %v", err)
	}
}

func TestEveryCallHasATimeout(t *testing.T) {
	release := make(chan struct{})
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		select {
		case <-release:
		case <-r.Context().Done():
		}
	}))
	defer srv.Close()
	defer close(release)
	c := client(srv.URL)
	start := time.Now()
	_, err := c.Get(context.Background(), "/slow")
	if err == nil || !errors.Is(err, context.DeadlineExceeded) {
		t.Errorf("expected a deadline error, got %v", err)
	}
	if time.Since(start) > 2*time.Second {
		t.Errorf("the call took %s", time.Since(start))
	}
	ok, err := c.Exists(context.Background(), "/slow")
	if ok || err == nil {
		t.Errorf("a slow kill-switch read must be an error, not absent: %v %v", ok, err)
	}
}

func TestFailuresAndLimits(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/forbidden":
			http.Error(w, "no", http.StatusForbidden)
		case "/big":
			_, _ = w.Write([]byte(`{"x":"` + strings.Repeat("a", 4096) + `"}`))
		case "/garbage":
			_, _ = w.Write([]byte(`not json`))
		case "/redirect":
			http.Redirect(w, r, "/elsewhere", http.StatusFound)
		}
	}))
	defer srv.Close()
	c := client(srv.URL)
	if _, err := c.Get(context.Background(), "/forbidden"); err == nil || IsNotFound(err) {
		t.Errorf("forbidden: %v", err)
	}
	if ok, err := c.Exists(context.Background(), "/forbidden"); ok || err == nil {
		t.Errorf("a forbidden kill-switch read must be an error: %v %v", ok, err)
	}
	if _, err := c.Get(context.Background(), "/big"); !errors.Is(err, ErrTooLarge) {
		t.Errorf("big: %v", err)
	}
	if _, err := c.Get(context.Background(), "/garbage"); err == nil {
		t.Error("garbage was decoded")
	}
	if _, err := c.Get(context.Background(), "/redirect"); err == nil {
		t.Error("a redirect was followed")
	}
	c.Token = func() (string, error) { return "", errors.New("no token") }
	if _, err := c.Get(context.Background(), "/big"); err == nil {
		t.Error("a call without a token went ahead")
	}
}

func TestValidName(t *testing.T) {
	for _, ok := range []string{"gateway", "orders-7d9c6b5f4-x2x9q", "platform-pg-1", "a", "kube-prometheus-stack-prometheus"} {
		if !ValidName(ok) {
			t.Errorf("%s refused", ok)
		}
	}
	for _, bad := range []string{"", "Gateway", "a/b", "../secrets", "a..b", "-a", "a-", "a b", "a?watch=true", "a%2Fb", strings.Repeat("a", 254)} {
		if ValidName(bad) {
			t.Errorf("%q accepted", bad)
		}
	}
}
