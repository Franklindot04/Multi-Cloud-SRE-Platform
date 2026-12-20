package audit

import (
	"bytes"
	"encoding/json"
	"errors"
	"strings"
	"testing"
	"time"
)

func lines(t *testing.T, b *bytes.Buffer, max int) []map[string]any {
	t.Helper()
	var out []map[string]any
	for _, l := range strings.Split(strings.TrimSuffix(b.String(), "\n"), "\n") {
		if l == "" {
			continue
		}
		if len(l) >= max {
			t.Errorf("a line of %d bytes, limit %d", len(l), max)
		}
		var m map[string]any
		if err := json.Unmarshal([]byte(l), &m); err != nil {
			t.Fatalf("not JSON: %v: %s", err, l)
		}
		out = append(out, m)
	}
	return out
}

var fixed = func() time.Time { return time.Date(2026, 12, 19, 10, 0, 0, 0, time.UTC) }

func TestDecisionRecordHasTheStableFields(t *testing.T) {
	var b bytes.Buffer
	r := New(&b, "remediation", 8192, fixed, nil)
	r.Decision(Decision{SnapshotID: "0011", Fingerprint: "abc", Alertname: "PodsPending", Mode: "dry-run", Decision: "skipped", Reason: "cooldown"})
	l := lines(t, &b, 8192)
	if len(l) != 1 {
		t.Fatalf("%d lines", len(l))
	}
	for k, want := range map[string]string{"record": "decision", "snapshot_id": "0011", "alert_fingerprint": "abc", "alertname": "PodsPending",
		"decision": "skipped", "reason": "cooldown", "mode": "dry-run", "service": "remediation", "level": "info", "timestamp": "2026-12-19T10:00:00Z"} {
		if l[0][k] != want {
			t.Errorf("%s = %v, want %s", k, l[0][k], want)
		}
	}
}

func TestDecisionStaysUnderTheLineLimit(t *testing.T) {
	var b bytes.Buffer
	r := New(&b, "remediation", 1024, fixed, nil)
	labels := map[string]string{}
	for i := 0; i < 64; i++ {
		labels[strings.Repeat("k", i+1)] = strings.Repeat("v", 1000)
	}
	reads := make([]ReadResult, 50)
	for i := range reads {
		reads[i] = ReadResult{Section: "pods", Call: strings.Repeat("x", 100), Outcome: "ok"}
	}
	r.Decision(Decision{Fingerprint: "abc", Alertname: "PodsPending", Mode: "active", Decision: "done", Labels: labels, Reads: reads, Detail: strings.Repeat("d", 5000)})
	l := lines(t, &b, 1024)
	if len(l) != 1 || l[0]["truncated"] != true || l[0]["alert_fingerprint"] != "abc" || l[0]["decision"] != "done" {
		t.Errorf("record %v", l)
	}
}

func TestSnapshotLimits(t *testing.T) {
	var b bytes.Buffer
	r := New(&b, "remediation", 1024, fixed, nil)
	s := r.NewSnapshot("id1", "abc", "PodsPending", 4096)
	if !s.Part("alert", map[string]any{"labels": map[string]string{"pod": "x"}}) {
		t.Fatal("the first part was refused")
	}
	big := map[string]any{"events": strings.Repeat("e", 10000)}
	s.Part("events", big)
	for i := 0; i < 20 && s.Part("pods", map[string]any{"x": strings.Repeat("p", 500)}); i++ {
	}
	parts, bytesWritten, truncated := s.Done()
	l := lines(t, &b, 1024)
	if !truncated {
		t.Error("an oversized part and a full snapshot were not reported as truncated")
	}
	if bytesWritten > 4096 || b.Len() > 4096 {
		t.Errorf("the snapshot wrote %d bytes (reported %d), limit 4096", b.Len(), bytesWritten)
	}
	if parts != len(l) {
		t.Errorf("parts %d, lines %d", parts, len(l))
	}
	for i, x := range l {
		if x["record"] != "snapshot" || x["snapshot_id"] != "id1" || x["alert_fingerprint"] != "abc" || x["part"] != float64(i) {
			t.Errorf("line %d lacks the stable fields: %v", i, x)
		}
	}
	if l[1]["truncated"] != true || l[1]["section"] != "events" {
		t.Errorf("the oversized part was not cut and marked: %v", l[1])
	}
	if s.Part("late", "x") {
		t.Error("a part was accepted after the limit")
	}
}

type failingWriter struct{}

func (failingWriter) Write([]byte) (int, error) { return 0, errors.New("closed") }

func TestWriteErrorsAreCounted(t *testing.T) {
	n := 0
	r := New(failingWriter{}, "remediation", 1024, fixed, func() { n++ })
	r.Decision(Decision{Decision: "skipped", Mode: "off"})
	if n != 1 {
		t.Errorf("write errors %d", n)
	}
}
