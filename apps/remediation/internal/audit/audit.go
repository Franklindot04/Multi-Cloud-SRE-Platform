// Package audit writes the service's records: one decision record for every alert it is sent, and the snapshot as
// further lines. Each is one JSON line on standard output, which Alloy ships to Loki. Every line carries record,
// alert_fingerprint and alertname, and the lines of one snapshot share a snapshot_id, so one LogQL query finds
// everything about an alert. No line is longer than the line limit, and no snapshot is larger than the snapshot limit.
package audit

import (
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"io"
	"sort"
	"sync"
	"time"
)

// The record kinds, the value of the record field.
const (
	RecordDecision = "decision"
	RecordSnapshot = "snapshot"
)

// Decision is what the service decided for one alert, including deciding to do nothing.
type Decision struct {
	SnapshotID  string            `json:"snapshot_id,omitempty"`
	Fingerprint string            `json:"alert_fingerprint,omitempty"`
	Alertname   string            `json:"alertname,omitempty"`
	AlertStatus string            `json:"alert_status,omitempty"`
	StartsAt    string            `json:"alert_starts_at,omitempty"`
	Mode        string            `json:"mode"`
	Decision    string            `json:"decision"`
	Reason      string            `json:"reason,omitempty"`
	Detail      string            `json:"detail,omitempty"`
	Target      string            `json:"target,omitempty"`
	Labels      map[string]string `json:"labels,omitempty"`
	Reads       []ReadResult      `json:"reads,omitempty"`
	Parts       int               `json:"parts,omitempty"`
	Bytes       int               `json:"bytes,omitempty"`
	Truncated   bool              `json:"truncated,omitempty"`
	DurationMs  int64             `json:"duration_ms,omitempty"`
	LastedS     int64             `json:"lasted_seconds,omitempty"`
}

// ReadResult is one API read of a snapshot, as the decision record lists it.
type ReadResult struct {
	Section string `json:"section"`
	Call    string `json:"call"`
	Outcome string `json:"outcome"`
	Items   int    `json:"items,omitempty"`
	Dropped int    `json:"dropped,omitempty"`
	Refused int    `json:"refused,omitempty"`
	Error   string `json:"error,omitempty"`
	Ms      int64  `json:"ms,omitempty"`
}

// Recorder writes lines. It is safe for concurrent use; each line is written whole.
type Recorder struct {
	mu       sync.Mutex
	w        io.Writer
	service  string
	maxLine  int
	now      func() time.Time
	failures func()
}

// New returns a Recorder. onWriteError, if set, is called when a line cannot be written.
func New(w io.Writer, service string, maxLine int, now func() time.Time, onWriteError func()) *Recorder {
	if now == nil {
		now = time.Now
	}
	return &Recorder{w: w, service: service, maxLine: maxLine, now: now, failures: onWriteError}
}

// MaxLine is the line limit.
func (r *Recorder) MaxLine() int { return r.maxLine }

// NewID returns a random snapshot id.
func NewID() string {
	b := make([]byte, 8)
	_, _ = rand.Read(b)
	return hex.EncodeToString(b)
}

func (r *Recorder) envelope(record, level, message string) map[string]any {
	return map[string]any{
		"timestamp": r.now().UTC().Format(time.RFC3339Nano),
		"level":     level,
		"message":   message,
		"service":   r.service,
		"record":    record,
	}
}

// Decision writes a decision record. A record that would be longer than the line limit loses its labels, then its
// reads, then its detail, in that order, and says so with truncated.
func (r *Recorder) Decision(d Decision) int {
	level := "info"
	if d.Decision == "failed" || d.Decision == "partial" || d.Decision == "rejected" {
		level = "warn"
	}
	msg := "remediation decision: " + d.Decision
	if d.Reason != "" {
		msg += " (" + d.Reason + ")"
	}
	d.Labels = capLabels(d.Labels, 256)
	for attempt := 0; ; attempt++ {
		line := r.envelope(RecordDecision, level, msg)
		b, _ := json.Marshal(d)
		var fields map[string]any
		_ = json.Unmarshal(b, &fields)
		for k, v := range fields {
			line[k] = v
		}
		out, _ := json.Marshal(line)
		if len(out) < r.maxLine || attempt > 3 {
			if len(out) >= r.maxLine {
				out = r.minimal(d, level, msg)
			}
			return r.write(out)
		}
		d.Truncated = true
		switch attempt {
		case 0:
			d.Labels = map[string]string{"alertname": d.Alertname}
		case 1:
			d.Reads = nil
		case 2:
			d.Detail = ""
		default:
			d.Target = ""
		}
	}
}

func (r *Recorder) minimal(d Decision, level, msg string) []byte {
	line := r.envelope(RecordDecision, level, msg)
	line["decision"], line["mode"], line["truncated"] = d.Decision, d.Mode, true
	if len(d.Fingerprint) <= 64 {
		line["alert_fingerprint"] = d.Fingerprint
	}
	if len(d.Alertname) <= 128 {
		line["alertname"] = d.Alertname
	}
	out, _ := json.Marshal(line)
	return out
}

// Snapshot writes the lines of one snapshot, in order, and stops at the snapshot limit. Each part is one line; a
// part whose data does not fit the line limit has its data replaced by the start of its JSON text, marked truncated.
type Snapshot struct {
	r           *Recorder
	id          string
	fingerprint string
	alertname   string
	maxBytes    int
	written     int
	parts       int
	truncated   bool
}

// NewSnapshot starts the lines of one snapshot.
func (r *Recorder) NewSnapshot(id, fingerprint, alertname string, maxBytes int) *Snapshot {
	return &Snapshot{r: r, id: id, fingerprint: fingerprint, alertname: alertname, maxBytes: maxBytes}
}

// Part writes one section. It returns false once the snapshot limit is reached; the caller stops then.
func (s *Snapshot) Part(section string, data any) bool {
	if s.written >= s.maxBytes {
		s.truncated = true
		return false
	}
	line := s.r.envelope(RecordSnapshot, "info", "remediation snapshot: "+section)
	line["snapshot_id"], line["alert_fingerprint"], line["alertname"] = s.id, s.fingerprint, s.alertname
	line["part"], line["section"] = s.parts, section
	line["data"] = data
	out, err := json.Marshal(line)
	if err != nil {
		line["data"], line["truncated"] = "the section could not be encoded", true
		out, _ = json.Marshal(line)
	}
	if len(out) >= s.r.maxLine {
		raw, _ := json.Marshal(data)
		line["truncated"] = true
		line["data"] = ""
		base, _ := json.Marshal(line)
		room := s.r.maxLine - len(base) - 64
		if room < 0 {
			room = 0
		}
		if room > len(raw) {
			room = len(raw)
		}
		line["data"] = string(raw[:room])
		out, _ = json.Marshal(line)
		for len(out) >= s.r.maxLine && room > 0 {
			room = room * 3 / 4
			line["data"] = string(raw[:room])
			out, _ = json.Marshal(line)
		}
		s.truncated = true
	}
	if s.written+len(out)+1 > s.maxBytes {
		s.truncated = true
		s.written = s.maxBytes
		return false
	}
	s.written += s.r.write(out)
	s.parts++
	return true
}

// Done returns the lines written, the bytes, and whether anything was cut.
func (s *Snapshot) Done() (parts, bytes int, truncated bool) {
	b := s.written
	if b > s.maxBytes {
		b = s.maxBytes
	}
	return s.parts, b, s.truncated
}

func (r *Recorder) write(line []byte) int {
	r.mu.Lock()
	defer r.mu.Unlock()
	n, err := r.w.Write(append(line, '\n'))
	if err != nil && r.failures != nil {
		r.failures()
	}
	return n
}

func capLabels(l map[string]string, maxValue int) map[string]string {
	if len(l) == 0 {
		return nil
	}
	keys := make([]string, 0, len(l))
	for k := range l {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	out := map[string]string{}
	for i, k := range keys {
		if i >= 32 {
			break
		}
		v := l[k]
		if len(v) > maxValue {
			v = v[:maxValue] + "…"
		}
		out[k] = v
	}
	return out
}
