package service

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"math/rand"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/prometheus/client_golang/prometheus"
	"github.com/prometheus/client_golang/prometheus/testutil"

	"github.com/Franklindot04/Multi-Cloud-SRE-Platform/apps/remediation/internal/audit"
	"github.com/Franklindot04/Multi-Cloud-SRE-Platform/apps/remediation/internal/config"
	"github.com/Franklindot04/Multi-Cloud-SRE-Platform/apps/remediation/internal/kube"
	"github.com/Franklindot04/Multi-Cloud-SRE-Platform/apps/remediation/internal/platform"
)

const killSwitchPath = "/api/v1/namespaces/observability/configmaps/remediation-stop"

// fakeAPI answers like an API server from functions the test sets, and records every call.
type fakeAPI struct {
	mu     sync.Mutex
	calls  []string
	exists func(ctx context.Context, path string) (bool, error)
	get    func(ctx context.Context, path string) (kube.Object, error)
	list   func(ctx context.Context, path string, q url.Values) ([]kube.Object, bool, error)
}

func (f *fakeAPI) record(verb, path string) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.calls = append(f.calls, verb+" "+path)
}

func (f *fakeAPI) Exists(ctx context.Context, path string) (bool, error) {
	f.record("EXISTS", path)
	if f.exists != nil {
		return f.exists(ctx, path)
	}
	return false, nil
}

func (f *fakeAPI) Get(ctx context.Context, path string) (kube.Object, error) {
	f.record("GET", path)
	if f.get != nil {
		return f.get(ctx, path)
	}
	return nil, &kube.StatusError{Code: http.StatusNotFound, Path: path}
}

func (f *fakeAPI) List(ctx context.Context, path string, q url.Values, _ int) ([]kube.Object, bool, error) {
	f.record("LIST", path)
	if f.list != nil {
		return f.list(ctx, path, q)
	}
	return nil, false, nil
}

func (f *fakeAPI) reads() []string {
	f.mu.Lock()
	defer f.mu.Unlock()
	var out []string
	for _, c := range f.calls {
		if !strings.HasPrefix(c, "EXISTS ") {
			out = append(out, c)
		}
	}
	return out
}

func (f *fakeAPI) count(prefix string) int {
	f.mu.Lock()
	defer f.mu.Unlock()
	n := 0
	for _, c := range f.calls {
		if strings.HasPrefix(c, prefix) {
			n++
		}
	}
	return n
}

type harness struct {
	t       *testing.T
	svc     *Service
	api     *fakeAPI
	out     *bytes.Buffer
	metrics *Metrics
	handler http.Handler
	clock   *clock
	cfg     config.Config
}

type clock struct {
	mu sync.Mutex
	t  time.Time
}

func (c *clock) now() time.Time {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.t
}

func (c *clock) advance(d time.Duration) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.t = c.t.Add(d)
}

var t0 = time.Date(2026, 12, 19, 10, 5, 0, 0, time.UTC)

func newHarness(t *testing.T, env map[string]string) *harness {
	t.Helper()
	cfg, err := config.Load(platform.NewEnvFrom(env))
	if err != nil {
		t.Fatal(err)
	}
	reg := prometheus.NewRegistry()
	m := NewMetrics(reg)
	out := &bytes.Buffer{}
	c := &clock{t: t0}
	rec := audit.New(&syncWriter{w: out}, "remediation", cfg.MaxLineBytes, c.now, nil)
	api := &fakeAPI{}
	log := slog.New(slog.NewJSONHandler(io.Discard, nil))
	svc := New(cfg, api, rec, m, log, &platform.Drain{}, c.now)
	mux := http.NewServeMux()
	svc.Register(mux)
	h := platform.Wrap(mux, "remediation", log, platform.NewMetrics("remediation", reg), cfg.MaxBodyBytes, nil)
	return &harness{t: t, svc: svc, api: api, out: out, metrics: m, handler: h, clock: c, cfg: cfg}
}

type syncWriter struct {
	mu sync.Mutex
	w  io.Writer
}

func (s *syncWriter) Write(p []byte) (int, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.w.Write(p)
}

// post sends a payload to the webhook and returns the status.
func (h *harness) post(body string) int {
	h.t.Helper()
	req := httptest.NewRequest(http.MethodPost, "/v1/alerts", strings.NewReader(body))
	req.Header.Set("Content-Type", "application/json")
	rr := httptest.NewRecorder()
	h.handler.ServeHTTP(rr, req)
	return rr.Code
}

// drain processes everything queued, as the workers would.
func (h *harness) drain() {
	for {
		select {
		case j := <-h.svc.queue:
			h.svc.process(context.Background(), j)
		default:
			return
		}
	}
}

func (h *harness) records(kind string) []map[string]any {
	h.t.Helper()
	var out []map[string]any
	for _, l := range strings.Split(strings.TrimSpace(h.out.String()), "\n") {
		if l == "" {
			continue
		}
		if len(l) >= h.cfg.MaxLineBytes {
			h.t.Errorf("a line of %d bytes, limit %d", len(l), h.cfg.MaxLineBytes)
		}
		var m map[string]any
		if err := json.Unmarshal([]byte(l), &m); err != nil {
			h.t.Fatalf("a line that is not JSON: %s", l)
		}
		if m["record"] == kind {
			out = append(out, m)
		}
	}
	return out
}

func (h *harness) lastDecision() map[string]any {
	h.t.Helper()
	d := h.records(audit.RecordDecision)
	if len(d) == 0 {
		h.t.Fatal("no decision record")
	}
	return d[len(d)-1]
}

type alertSpec struct {
	name, status, fingerprint string
	labels                    map[string]string
	startsAt                  time.Time
}

func payload(specs ...alertSpec) string {
	var as []map[string]any
	for _, s := range specs {
		labels := map[string]string{"alertname": s.name}
		for k, v := range s.labels {
			labels[k] = v
		}
		status := s.status
		if status == "" {
			status = "firing"
		}
		starts := s.startsAt
		if starts.IsZero() {
			starts = time.Date(2026, 12, 19, 10, 0, 0, 0, time.UTC)
		}
		a := map[string]any{"status": status, "labels": labels, "annotations": map[string]string{"summary": "test"},
			"startsAt": starts, "endsAt": "0001-01-01T00:00:00Z", "fingerprint": s.fingerprint, "generatorURL": "http://prometheus.example/graph"}
		if status == "resolved" {
			a["endsAt"] = starts.Add(42 * time.Minute)
		}
		as = append(as, a)
	}
	b, _ := json.Marshal(map[string]any{"version": "4", "status": "firing", "receiver": "remediation", "groupKey": "{}", "alerts": as})
	return string(b)
}

var targetDown = alertSpec{name: "ServiceTargetDown", fingerprint: "a1", labels: map[string]string{"job": "orders", "service": "orders", "namespace": "shop", "pod": "orders-1"}}

func TestBadInputNeverCrashes(t *testing.T) {
	h := newHarness(t, map[string]string{"MAX_BODY_BYTES": "4096"})
	req := httptest.NewRequest(http.MethodPost, "/v1/alerts", strings.NewReader(payload(targetDown)))
	req.Header.Set("Content-Type", "text/plain")
	rr := httptest.NewRecorder()
	h.handler.ServeHTTP(rr, req)
	if rr.Code != http.StatusUnsupportedMediaType {
		t.Errorf("a text body: %d", rr.Code)
	}
	if code := h.post(`{"version": "4", "alerts": [` + strings.Repeat(" ", 5000) + `]}`); code != http.StatusRequestEntityTooLarge {
		t.Errorf("a body over the limit: %d", code)
	}
	rnd := rand.New(rand.NewSource(1))
	for i := 0; i < 300; i++ {
		b := make([]byte, rnd.Intn(300))
		rnd.Read(b)
		if code := h.post(string(b)); code != http.StatusBadRequest {
			t.Fatalf("random bytes %d: %d", i, code)
		}
	}
	for _, body := range []string{`{"version":"4","alerts":[null]}`, `{"version":"4","alerts":[{"labels":null}]}`, `{"version":"4","alerts":[{"status":"firing","labels":{"alertname":"PodsPending"},"fingerprint":"ab"}]}`} {
		if code := h.post(body); code != http.StatusOK {
			t.Errorf("%s: %d", body, code)
		}
	}
	for _, d := range h.records(audit.RecordDecision) {
		if d["decision"] != DecisionRejected {
			t.Errorf("bad input led to %v", d)
		}
	}
	if len(h.api.reads()) != 0 {
		t.Errorf("bad input led to reads: %v", h.api.reads())
	}
	if got := testutil.ToFloat64(h.metrics.Errors.WithLabelValues("payload")); got < 300 {
		t.Errorf("payload errors counted: %v", got)
	}
}

func TestEveryDecisionIsRecorded(t *testing.T) {
	h := newHarness(t, nil)
	code := h.post(payload(
		targetDown,
		alertSpec{name: "SomethingNew", fingerprint: "b1"},
		alertSpec{name: "RolloutAborted", fingerprint: "b2", labels: map[string]string{"namespace": "shop", "name": "gateway"}},
		alertSpec{name: "PodsPending", status: "resolved", fingerprint: "b3", labels: map[string]string{"namespace": "shop", "pod": "x"}},
		alertSpec{name: "HpaAtMaxReplicas", fingerprint: "b4", labels: map[string]string{"namespace": "kube-system", "horizontalpodautoscaler": "coredns"}},
		alertSpec{name: "PodsPending", fingerprint: "not hex!", labels: map[string]string{"namespace": "shop", "pod": "x"}},
	))
	if code != http.StatusOK {
		t.Fatalf("status %d", code)
	}
	h.drain()
	got := map[string]string{}
	for _, d := range h.records(audit.RecordDecision) {
		got[fmt.Sprint(d["alertname"])+"/"+fmt.Sprint(d["alert_status"])] = fmt.Sprint(d["decision"]) + ":" + fmt.Sprint(d["reason"])
	}
	want := map[string]string{
		"ServiceTargetDown/firing": "dry_run:<nil>",
		"SomethingNew/firing":      "ignored:unknown_alert",
		"RolloutAborted/firing":    "ignored:not_assist",
		"PodsPending/resolved":     "ignored:resolved",
		"HpaAtMaxReplicas/firing":  "refused:out_of_scope",
		"PodsPending/firing":       "rejected:invalid_alert",
	}
	for k, v := range want {
		if got[k] != v {
			t.Errorf("%s: %s, want %s", k, got[k], v)
		}
	}
	if len(h.records(audit.RecordDecision)) != 6 {
		t.Errorf("%d decision records for 6 alerts", len(h.records(audit.RecordDecision)))
	}
	for _, d := range h.records(audit.RecordDecision) {
		if d["alertname"] == "PodsPending" && d["alert_status"] == "resolved" && d["lasted_seconds"] != float64(42*60) {
			t.Errorf("the resolved record lacks how long the alert lasted: %v", d)
		}
	}
}

func TestKillSwitchStopsEverything(t *testing.T) {
	h := newHarness(t, map[string]string{"REMEDIATION_MODE": "active"})
	h.api.exists = func(context.Context, string) (bool, error) { return true, nil }
	h.post(payload(targetDown, alertSpec{name: "OutboxBacklog", fingerprint: "c1", labels: map[string]string{"service": "orders"}}))
	h.post(payload(alertSpec{name: "PodsPending", fingerprint: "c2", labels: map[string]string{"namespace": "shop", "pod": "x"}}))
	h.drain()
	if n := h.api.count("EXISTS " + killSwitchPath); n != 2 {
		t.Errorf("the kill switch was read %d times for 2 requests; it must be read on every request", n)
	}
	if len(h.api.reads()) != 0 {
		t.Errorf("reads with the kill switch on: %v", h.api.reads())
	}
	ds := h.records(audit.RecordDecision)
	if len(ds) != 3 {
		t.Fatalf("%d records", len(ds))
	}
	for _, d := range ds {
		if d["decision"] != DecisionSkipped || d["reason"] != ReasonKillSwitch {
			t.Errorf("record %v", d)
		}
	}
	if len(h.records(audit.RecordSnapshot)) != 0 {
		t.Error("a snapshot was written with the kill switch on")
	}
	if testutil.ToFloat64(h.metrics.Stopped) != 1 || testutil.ToFloat64(h.metrics.Skipped.WithLabelValues(ReasonKillSwitch)) != 3 {
		t.Error("the kill switch metrics are wrong")
	}
}

func TestKillSwitchFailsClosed(t *testing.T) {
	for name, exists := range map[string]func(context.Context, string) (bool, error){
		"error":   func(context.Context, string) (bool, error) { return false, errors.New("forbidden") },
		"timeout": func(ctx context.Context, _ string) (bool, error) { <-ctx.Done(); return false, ctx.Err() },
	} {
		t.Run(name, func(t *testing.T) {
			h := newHarness(t, map[string]string{"REMEDIATION_MODE": "active", "API_CALL_TIMEOUT_MS": "100"})
			h.api.exists = exists
			start := time.Now()
			h.post(payload(targetDown))
			h.drain()
			if time.Since(start) > 3*time.Second {
				t.Errorf("an unreadable kill switch held the request for %s", time.Since(start))
			}
			d := h.lastDecision()
			if d["decision"] != DecisionSkipped || d["reason"] != ReasonKillSwitchUnreadable || len(h.api.reads()) != 0 {
				t.Errorf("record %v, reads %v", d, h.api.reads())
			}
		})
	}
}

func TestKillSwitchCheckedAgainBeforeASnapshot(t *testing.T) {
	h := newHarness(t, map[string]string{"REMEDIATION_MODE": "active"})
	h.post(payload(targetDown))
	h.api.exists = func(context.Context, string) (bool, error) { return true, nil }
	h.drain()
	if len(h.api.reads()) != 0 || h.lastDecision()["reason"] != ReasonKillSwitch {
		t.Errorf("a kill switch created after queueing did not stop the snapshot: %v", h.lastDecision())
	}
}

func TestModeOffRecordsOnly(t *testing.T) {
	h := newHarness(t, map[string]string{"REMEDIATION_MODE": "off"})
	h.post(payload(targetDown))
	h.drain()
	if d := h.lastDecision(); d["decision"] != DecisionSkipped || d["reason"] != ReasonModeOff || d["mode"] != "off" {
		t.Errorf("record %v", d)
	}
	if len(h.api.reads()) != 0 || len(h.records(audit.RecordSnapshot)) != 0 {
		t.Error("mode off read or wrote a snapshot")
	}
}

func TestDryRunReadsNothing(t *testing.T) {
	h := newHarness(t, nil)
	h.post(payload(targetDown))
	h.drain()
	if len(h.api.reads()) != 0 {
		t.Errorf("dry-run read: %v", h.api.reads())
	}
	d := h.lastDecision()
	if d["decision"] != DecisionDryRun || d["mode"] != "dry-run" || d["snapshot_id"] == nil || d["target"] != "shop/orders" {
		t.Errorf("record %v", d)
	}
	parts := h.records(audit.RecordSnapshot)
	if len(parts) != 3 || parts[0]["section"] != "alert" || parts[1]["section"] != "queries" || parts[2]["section"] != "plan" {
		t.Fatalf("parts %v", parts)
	}
	plan, _ := json.Marshal(parts[2]["data"])
	if !strings.Contains(string(plan), "LIST /api/v1/namespaces/shop/pods?labelSelector=app.kubernetes.io%2Fname%3Dorders") {
		t.Errorf("the plan does not say what it would read: %s", plan)
	}
	queries, _ := json.Marshal(parts[1]["data"])
	if !strings.Contains(string(queries), `{namespace=\"shop\", pod=\"orders-1\"}`) {
		t.Errorf("the queries lack the LogQL for the pod: %s", queries)
	}
	for _, p := range parts {
		if p["snapshot_id"] != d["snapshot_id"] || p["alert_fingerprint"] != "a1" {
			t.Errorf("a part without the stable fields: %v", p)
		}
	}
}

func pod(ns, name, app string) kube.Object {
	return kube.Object{"metadata": map[string]any{"name": name, "namespace": ns, "labels": map[string]any{"app.kubernetes.io/name": app}},
		"spec":   map[string]any{"containers": []any{map[string]any{"name": app, "env": []any{map[string]any{"name": "TOKEN", "value": "s3cret"}}}}},
		"status": map[string]any{"phase": "Running", "containerStatuses": []any{map[string]any{"name": app, "restartCount": 4.0, "ready": false}}}}
}

func TestActiveSnapshot(t *testing.T) {
	h := newHarness(t, map[string]string{"REMEDIATION_MODE": "active"})
	h.api.list = func(_ context.Context, path string, q url.Values) ([]kube.Object, bool, error) {
		switch path {
		case "/api/v1/namespaces/shop/pods":
			// The second pod is in another namespace and the third has other labels: both must be dropped.
			return []kube.Object{pod("shop", "orders-1", "orders"), pod("kube-system", "orders-2", "orders"), pod("shop", "gateway-1", "gateway")}, false, nil
		case "/api/v1/namespaces/shop/events":
			return []kube.Object{{"metadata": map[string]any{"namespace": "shop"}, "involvedObject": map[string]any{"kind": "Pod", "name": "orders-1"},
				"reason": "BackOff", "message": "Back-off restarting failed container", "lastTimestamp": "2026-12-19T10:01:00Z"}}, true, nil
		}
		return nil, false, nil
	}
	h.api.get = func(_ context.Context, path string) (kube.Object, error) {
		return kube.Object{"metadata": map[string]any{"name": "orders", "namespace": "shop"}, "spec": map[string]any{"type": "ClusterIP"}}, nil
	}
	h.post(payload(targetDown))
	h.drain()
	d := h.lastDecision()
	if d["decision"] != DecisionDone {
		t.Fatalf("record %v", d)
	}
	reads, _ := d["reads"].([]any)
	if len(reads) != 5 {
		t.Fatalf("reads %v", reads)
	}
	first := reads[0].(map[string]any)
	if first["items"] != float64(1) || first["refused"] != float64(2) {
		t.Errorf("the pod read should keep one pod and refuse the one from another namespace and the one with other labels: %v", first)
	}
	text := h.out.String()
	if strings.Contains(text, "s3cret") || strings.Contains(text, "TOKEN") {
		t.Error("a pod's environment reached the records")
	}
	if !strings.Contains(text, "Back-off restarting failed container") || !strings.Contains(text, `"incomplete":true`) {
		t.Error("the events part is missing or does not say the list was incomplete")
	}
	for _, call := range h.api.reads() {
		if strings.Contains(call, "secrets") || strings.Contains(call, "configmaps") || strings.Contains(call, "/log") {
			t.Errorf("a read outside the RBAC: %s", call)
		}
	}
	if testutil.ToFloat64(h.metrics.Snapshots.WithLabelValues("ServiceTargetDown", DecisionDone)) != 1 {
		t.Error("the snapshot was not counted")
	}
}

func TestGuardsAtTheService(t *testing.T) {
	h := newHarness(t, map[string]string{"SNAPSHOTS_PER_MINUTE": "2", "SNAPSHOTS_PER_HOUR": "10"})
	other := targetDown
	other.fingerprint = "a2" // another fingerprint, same alert and target
	for _, a := range []alertSpec{
		targetDown,
		targetDown, // Alertmanager's repeat of the same episode
		other,
		{name: "PodsPending", fingerprint: "d1", labels: map[string]string{"namespace": "shop", "pod": "p1"}},
		{name: "PodsPending", fingerprint: "d2", labels: map[string]string{"namespace": "shop", "pod": "p2"}},
	} {
		h.post(payload(a))
		h.drain()
	}
	var got []string
	for _, d := range h.records(audit.RecordDecision) {
		got = append(got, fmt.Sprint(d["decision"], ":", d["reason"]))
	}
	want := "dry_run:<nil> skipped:already_done skipped:cooldown dry_run:<nil> skipped:rate_limited"
	if strings.Join(got, " ") != want {
		t.Errorf("decisions %s, want %s", strings.Join(got, " "), want)
	}
	h.clock.advance(31 * time.Minute)
	h.post(payload(other))
	h.drain()
	if h.lastDecision()["decision"] != DecisionDryRun {
		t.Errorf("after the cooldown and a minute the same target was refused: %v", h.lastDecision())
	}
}

func TestSlowAPIStaysInItsBudget(t *testing.T) {
	h := newHarness(t, map[string]string{"REMEDIATION_MODE": "active", "API_CALL_TIMEOUT_MS": "100", "SNAPSHOT_BUDGET_MS": "500"})
	block := func(ctx context.Context) { <-ctx.Done() }
	h.api.list = func(ctx context.Context, _ string, _ url.Values) ([]kube.Object, bool, error) {
		block(ctx)
		return nil, false, ctx.Err()
	}
	h.api.get = func(ctx context.Context, _ string) (kube.Object, error) { block(ctx); return nil, ctx.Err() }
	slo := alertSpec{name: "SLOBurnRatePageFast", fingerprint: "e1", labels: map[string]string{"slo": "gateway-availability", "service": "gateway"}}
	h.post(payload(slo))
	start := time.Now()
	h.drain()
	elapsed := time.Since(start)
	if elapsed > 2*time.Second {
		t.Errorf("the snapshot took %s with a 500ms budget", elapsed)
	}
	d := h.lastDecision()
	if d["decision"] != DecisionFailed {
		t.Errorf("record %v", d)
	}
	var timedOut, skipped int
	for _, r := range d["reads"].([]any) {
		switch r.(map[string]any)["outcome"] {
		case "error":
			if r.(map[string]any)["error"] != "timed out" {
				t.Errorf("read %v", r)
			}
			timedOut++
		case "skipped_budget":
			skipped++
		}
	}
	if timedOut == 0 || skipped == 0 || timedOut+skipped != 8 {
		t.Errorf("timed out %d, skipped for the budget %d, of 8 reads", timedOut, skipped)
	}
}

func TestFailingAPI(t *testing.T) {
	h := newHarness(t, map[string]string{"REMEDIATION_MODE": "active"})
	h.api.list = func(context.Context, string, url.Values) ([]kube.Object, bool, error) {
		return nil, false, &kube.StatusError{Code: 500, Path: "x"}
	}
	h.api.get = func(_ context.Context, path string) (kube.Object, error) {
		return nil, &kube.StatusError{Code: http.StatusNotFound, Path: path}
	}
	h.post(payload(alertSpec{name: "NotifierBrokerDisconnected", fingerprint: "f1", labels: map[string]string{"service": "notifier"}}))
	h.drain()
	d := h.lastDecision()
	// Three lists fail; the ExternalSecret is optional, so its 404 counts as absent, not as an error.
	if d["decision"] != DecisionPartial {
		t.Errorf("record %v", d)
	}
	if testutil.ToFloat64(h.metrics.Errors.WithLabelValues("api")) != 3 {
		t.Errorf("api errors %v", testutil.ToFloat64(h.metrics.Errors.WithLabelValues("api")))
	}
}

func TestSizeLimits(t *testing.T) {
	h := newHarness(t, map[string]string{"REMEDIATION_MODE": "active", "MAX_LINE_BYTES": "2048", "MAX_SNAPSHOT_BYTES": "8192"})
	h.api.list = func(_ context.Context, path string, _ url.Values) ([]kube.Object, bool, error) {
		var items []kube.Object
		for i := 0; i < 60; i++ {
			p := pod("shop", fmt.Sprintf("p-%d", i), "gateway")
			p["status"].(map[string]any)["message"] = strings.Repeat("m", 400)
			items = append(items, p)
		}
		ns := ""
		if i := strings.Index(path, "/namespaces/"); i >= 0 {
			ns = strings.SplitN(path[i+len("/namespaces/"):], "/", 2)[0]
		}
		for _, it := range items {
			it["metadata"].(map[string]any)["namespace"] = ns
		}
		return items, false, nil
	}
	h.post(payload(alertSpec{name: "SLOBurnRatePageFast", fingerprint: "c7", labels: map[string]string{"slo": "gateway-availability", "service": "gateway"}}))
	h.drain()
	d := h.lastDecision()
	if d["truncated"] != true {
		t.Errorf("an oversized snapshot was not marked truncated: %v", d)
	}
	total := 0
	for _, p := range h.records(audit.RecordSnapshot) {
		b, _ := json.Marshal(p)
		total += len(b) + 1
	}
	if total > 8192 {
		t.Errorf("the snapshot wrote %d bytes, limit 8192", total)
	}
	skippedSize := 0
	for _, r := range d["reads"].([]any) {
		if r.(map[string]any)["outcome"] == "skipped_size" {
			skippedSize++
		}
	}
	if skippedSize == 0 {
		t.Error("reads went on after the snapshot was full")
	}
}

func TestQueueFullReleasesTheGuard(t *testing.T) {
	h := newHarness(t, map[string]string{"QUEUE_SIZE": "1"})
	h.post(payload(targetDown))
	second := alertSpec{name: "PodsPending", fingerprint: "c8", labels: map[string]string{"namespace": "shop", "pod": "p1"}}
	h.post(payload(second))
	if d := h.lastDecision(); d["reason"] != ReasonQueueFull {
		t.Fatalf("record %v", d)
	}
	h.drain()
	h.post(payload(second))
	h.drain()
	if d := h.lastDecision(); d["decision"] != DecisionDryRun || d["alertname"] != "PodsPending" {
		t.Errorf("an alert dropped for a full queue was refused when sent again: %v", d)
	}
}

func TestShutdownRecordsWhatIsQueued(t *testing.T) {
	h := newHarness(t, map[string]string{"WORKERS": "1"})
	h.post(payload(targetDown))
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	if err := h.svc.Run(ctx); err != nil {
		t.Fatal(err)
	}
	// A cancelled context may still let the worker take the job first; either way exactly one record exists.
	ds := h.records(audit.RecordDecision)
	if len(ds) != 1 || (ds[0]["reason"] != ReasonShuttingDown && ds[0]["decision"] != DecisionDryRun) {
		t.Errorf("records %v", ds)
	}
}

func TestPanicIsRecordedNotFatal(t *testing.T) {
	h := newHarness(t, map[string]string{"REMEDIATION_MODE": "active"})
	h.api.list = func(context.Context, string, url.Values) ([]kube.Object, bool, error) { panic("boom") }
	h.post(payload(targetDown))
	h.drain()
	if d := h.lastDecision(); d["decision"] != DecisionFailed || d["reason"] != ReasonInternal {
		t.Errorf("record %v", d)
	}
	if testutil.ToFloat64(h.metrics.Errors.WithLabelValues("panic")) != 1 {
		t.Error("the panic was not counted")
	}
}

func TestDrainingAsksAlertmanagerToRetry(t *testing.T) {
	h := newHarness(t, nil)
	h.svc.drain.Start()
	if code := h.post(payload(targetDown)); code != http.StatusServiceUnavailable {
		t.Errorf("status %d", code)
	}
}
