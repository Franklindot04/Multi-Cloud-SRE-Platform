// Package service receives the Alertmanager webhook, decides what to do with each alert, and takes the snapshots.
//
// The order of the decisions for one alert, each recorded:
//
//  1. an alert that fails validation is rejected
//  2. a resolved alert is recorded with how long it lasted, and nothing else
//  3. a never alert, or one the catalogue does not know, is recorded and ignored
//  4. when the kill switch is present, or cannot be read, the alert is recorded as skipped and nothing else happens
//  5. in mode off the alert is recorded as skipped
//  6. an alert whose labels point outside the blast radius is refused
//  7. the guard: one snapshot per episode, the cooldown per target, the rate limits per alert and in total
//  8. the alert is queued; a full queue is recorded as skipped
//
// A worker takes it from the queue, checks the kill switch again, and in dry-run records the plan (what it would
// read) without reading, or in active mode reads within the time budget and records the snapshot.
package service

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"mime"
	"net/http"
	"net/url"
	"regexp"
	"sync"
	"time"

	"github.com/Franklindot04/Multi-Cloud-SRE-Platform/apps/remediation/internal/alerts"
	"github.com/Franklindot04/Multi-Cloud-SRE-Platform/apps/remediation/internal/audit"
	"github.com/Franklindot04/Multi-Cloud-SRE-Platform/apps/remediation/internal/catalogue"
	"github.com/Franklindot04/Multi-Cloud-SRE-Platform/apps/remediation/internal/config"
	"github.com/Franklindot04/Multi-Cloud-SRE-Platform/apps/remediation/internal/guard"
	"github.com/Franklindot04/Multi-Cloud-SRE-Platform/apps/remediation/internal/kube"
	"github.com/Franklindot04/Multi-Cloud-SRE-Platform/apps/remediation/internal/platform"
)

// API is the part of the Kubernetes API client the service uses. Every method reads.
type API interface {
	Exists(ctx context.Context, path string) (bool, error)
	Get(ctx context.Context, path string) (kube.Object, error)
	List(ctx context.Context, path string, q url.Values, limit int) ([]kube.Object, bool, error)
}

// The decisions and the reasons that go with them.
const (
	DecisionDone     = "done"
	DecisionPartial  = "partial"
	DecisionFailed   = "failed"
	DecisionDryRun   = "dry_run"
	DecisionSkipped  = "skipped"
	DecisionIgnored  = "ignored"
	DecisionRefused  = "refused"
	DecisionRejected = "rejected"

	ReasonInvalidPayload       = "invalid_payload"
	ReasonInvalidAlert         = "invalid_alert"
	ReasonResolved             = "resolved"
	ReasonNotAssist            = "not_assist"
	ReasonUnknownAlert         = "unknown_alert"
	ReasonKillSwitch           = "kill_switch"
	ReasonKillSwitchUnreadable = "kill_switch_unreadable"
	ReasonModeOff              = "mode_off"
	ReasonOutOfScope           = "out_of_scope"
	ReasonQueueFull            = "queue_full"
	ReasonShuttingDown         = "shutting_down"
	ReasonInternal             = "internal_error"
)

// MaxReads bounds the API calls of one snapshot, the follow-up reads included.
const MaxReads = 16

// Service is the webhook handler and the snapshot workers.
type Service struct {
	cfg     config.Config
	api     API
	guard   *guard.Guard
	rec     *audit.Recorder
	metrics *Metrics
	log     *slog.Logger
	now     func() time.Time
	drain   *platform.Drain
	queue   chan job
	wg      sync.WaitGroup
}

type job struct {
	alert  alerts.Alert
	plan   catalogue.Plan
	ticket guard.Ticket
	id     string
}

// New returns a Service. now may be nil for the wall clock.
func New(cfg config.Config, api API, rec *audit.Recorder, m *Metrics, log *slog.Logger, drain *platform.Drain, now func() time.Time) *Service {
	if now == nil {
		now = time.Now
	}
	g := guard.New(guard.Limits{
		TargetCooldown: cfg.TargetCooldown, EpisodeMemory: cfg.EpisodeMemory, AlertPerHour: cfg.AlertPerHour,
		GlobalPerMinute: cfg.GlobalPerMinute, GlobalPerHour: cfg.GlobalPerHour,
	}, now)
	for _, mode := range []string{config.ModeOff, config.ModeDryRun, config.ModeActive} {
		v := 0.0
		if mode == cfg.Mode {
			v = 1
		}
		m.Mode.WithLabelValues(mode).Set(v)
	}
	return &Service{cfg: cfg, api: api, guard: g, rec: rec, metrics: m, log: log, now: now, drain: drain, queue: make(chan job, cfg.QueueSize)}
}

// Register adds the webhook route.
func (s *Service) Register(mux *http.ServeMux) {
	mux.HandleFunc("POST /v1/alerts", s.webhook)
}

type accepted struct {
	Status string `json:"status"`
	Alerts int    `json:"alerts"`
	Queued int    `json:"queued"`
}

func (s *Service) webhook(w http.ResponseWriter, r *http.Request) {
	if s.drain != nil && s.drain.Draining() {
		// Alertmanager retries a failed notification, so a restart loses nothing.
		platform.WriteError(w, http.StatusServiceUnavailable, "draining", "the service is stopping")
		return
	}
	if mt, _, err := mime.ParseMediaType(r.Header.Get("Content-Type")); err != nil || mt != "application/json" {
		s.reject(w, http.StatusUnsupportedMediaType, "the body must be application/json")
		return
	}
	p, err := alerts.Parse(r.Body)
	if err != nil {
		var tooBig *http.MaxBytesError
		if errors.As(err, &tooBig) {
			s.reject(w, http.StatusRequestEntityTooLarge, fmt.Sprintf("the body is larger than %d bytes", tooBig.Limit))
			return
		}
		s.reject(w, http.StatusBadRequest, err.Error())
		return
	}

	stopped, why := s.killSwitch(r.Context())
	queued := 0
	for _, a := range p.Alerts {
		if s.decide(a, stopped, why) {
			queued++
		}
	}
	platform.WriteJSON(w, http.StatusOK, accepted{Status: "accepted", Alerts: len(p.Alerts), Queued: queued})
}

func (s *Service) reject(w http.ResponseWriter, code int, message string) {
	s.metrics.Errors.WithLabelValues("payload").Inc()
	s.metrics.Received.WithLabelValues("invalid").Inc()
	s.skip(audit.Decision{Mode: s.cfg.Mode, Decision: DecisionRejected, Reason: ReasonInvalidPayload, Detail: message})
	platform.WriteError(w, code, "invalid_payload", message)
}

// killSwitch reads the kill-switch ConfigMap with the call timeout. Present means stop; not found means go on; any
// other answer, a timeout included, means stop too, because the service cannot tell.
func (s *Service) killSwitch(ctx context.Context) (bool, string) {
	ctx, cancel := context.WithTimeout(ctx, s.cfg.CallTimeout)
	defer cancel()
	path := fmt.Sprintf("/api/v1/namespaces/%s/configmaps/%s", s.cfg.Namespace, s.cfg.KillSwitch)
	present, err := s.api.Exists(ctx, path)
	switch {
	case err != nil:
		s.metrics.Errors.WithLabelValues("kill_switch").Inc()
		s.metrics.Stopped.Set(1)
		s.log.Warn("the kill switch could not be read; doing nothing until it can", "error", err.Error())
		return true, ReasonKillSwitchUnreadable
	case present:
		s.metrics.Stopped.Set(1)
		return true, ReasonKillSwitch
	}
	s.metrics.Stopped.Set(0)
	return false, ""
}

var hexRE = regexp.MustCompile(`^[0-9a-f]{1,64}$`)

func (s *Service) base(a alerts.Alert) audit.Decision {
	d := audit.Decision{Mode: s.cfg.Mode, AlertStatus: a.Status, Labels: a.Labels}
	if hexRE.MatchString(a.Fingerprint) {
		d.Fingerprint = a.Fingerprint
	}
	if catalogue.Assist[a.Name()] != nil || catalogue.Never[a.Name()] || len(a.Name()) <= 128 {
		d.Alertname = a.Name()
	}
	if !a.StartsAt.IsZero() {
		d.StartsAt = a.StartsAt.UTC().Format(time.RFC3339)
	}
	return d
}

func (s *Service) skip(d audit.Decision) {
	s.metrics.Skipped.WithLabelValues(d.Reason).Inc()
	s.rec.Decision(d)
}

// decide records the decision for one alert and queues it when a snapshot is due. It reports whether it queued.
func (s *Service) decide(a alerts.Alert, stopped bool, stopReason string) (queued bool) {
	d := s.base(a)
	defer func() {
		if v := recover(); v != nil {
			s.metrics.Errors.WithLabelValues("panic").Inc()
			s.log.Error("panic while deciding", "panic", fmt.Sprint(v))
			d.Decision, d.Reason, d.Detail = DecisionFailed, ReasonInternal, "the decision panicked"
			s.skip(d)
			queued = false
		}
	}()
	if err := alerts.Validate(a); err != nil {
		s.metrics.Received.WithLabelValues("invalid").Inc()
		d.Decision, d.Reason, d.Detail = DecisionRejected, ReasonInvalidAlert, err.Error()
		s.skip(d)
		return false
	}
	s.metrics.Received.WithLabelValues(a.Status).Inc()
	if !a.Firing() {
		d.Decision, d.Reason = DecisionIgnored, ReasonResolved
		if !a.EndsAt.IsZero() && a.EndsAt.After(a.StartsAt) {
			d.LastedS = int64(a.EndsAt.Sub(a.StartsAt).Seconds())
		}
		if !s.guard.SeenEpisode(a.Fingerprint, a.StartsAt) {
			d.Detail = "no snapshot of this episode is remembered"
		}
		s.skip(d)
		return false
	}
	handler := catalogue.Assist[a.Name()]
	if handler == nil {
		d.Decision, d.Reason = DecisionIgnored, ReasonUnknownAlert
		if catalogue.Never[a.Name()] {
			d.Reason = ReasonNotAssist
		}
		s.skip(d)
		return false
	}
	if stopped {
		d.Decision, d.Reason = DecisionSkipped, stopReason
		s.skip(d)
		return false
	}
	if s.cfg.Mode == config.ModeOff {
		d.Decision, d.Reason = DecisionSkipped, ReasonModeOff
		s.skip(d)
		return false
	}
	plan, err := handler(a)
	if err != nil {
		d.Decision, d.Reason, d.Detail = DecisionRefused, ReasonOutOfScope, err.Error()
		s.skip(d)
		return false
	}
	d.Target = plan.Target
	ticket, ok, why := s.guard.Admit(a.Name(), a.Fingerprint, a.StartsAt, plan.Target)
	if !ok {
		d.Decision, d.Reason = DecisionSkipped, why
		s.skip(d)
		return false
	}
	j := job{alert: a, plan: plan, ticket: ticket, id: audit.NewID()}
	select {
	case s.queue <- j:
		s.metrics.QueueDepth.Set(float64(len(s.queue)))
		return true
	default:
		s.guard.Release(ticket)
		d.Decision, d.Reason = DecisionSkipped, ReasonQueueFull
		s.skip(d)
		return false
	}
}

// Run starts the workers and returns when ctx is cancelled and they have finished. What is still queued then is
// recorded as skipped.
func (s *Service) Run(ctx context.Context) error {
	for i := 0; i < s.cfg.Workers; i++ {
		s.wg.Add(1)
		go func() {
			defer s.wg.Done()
			for {
				select {
				case <-ctx.Done():
					return
				case j := <-s.queue:
					s.metrics.QueueDepth.Set(float64(len(s.queue)))
					s.process(ctx, j)
				}
			}
		}()
	}
	<-ctx.Done()
	s.wg.Wait()
	for {
		select {
		case j := <-s.queue:
			d := s.base(j.alert)
			d.SnapshotID, d.Target, d.Decision, d.Reason = j.id, j.plan.Target, DecisionSkipped, ReasonShuttingDown
			s.skip(d)
		default:
			s.metrics.QueueDepth.Set(0)
			return nil
		}
	}
}

// process takes the snapshot of one queued alert. It never panics out: a panic is recorded as a failure.
func (s *Service) process(ctx context.Context, j job) {
	start := s.now()
	d := s.base(j.alert)
	d.SnapshotID, d.Target = j.id, j.plan.Target
	defer func() {
		if v := recover(); v != nil {
			s.metrics.Errors.WithLabelValues("panic").Inc()
			s.log.Error("panic while taking a snapshot", "panic", fmt.Sprint(v), "alertname", j.alert.Name())
			d.Decision, d.Reason, d.Detail = DecisionFailed, ReasonInternal, "the snapshot panicked"
			s.metrics.Snapshots.WithLabelValues(j.alert.Name(), DecisionFailed).Inc()
			s.rec.Decision(d)
		}
	}()

	if stopped, why := s.killSwitch(ctx); stopped {
		d.Decision, d.Reason = DecisionSkipped, why
		s.skip(d)
		return
	}

	window := catalogue.NewWindow(j.alert.StartsAt, start)
	snap := s.rec.NewSnapshot(j.id, j.alert.Fingerprint, j.alert.Name(), s.cfg.MaxSnapshotBytes)
	snap.Part("alert", map[string]any{
		"labels": j.alert.Labels, "annotations": j.alert.Annotations, "starts_at": j.alert.StartsAt.UTC(),
		"generator_url": j.alert.GeneratorURL, "target": j.plan.Target, "mode": s.cfg.Mode,
	})
	snap.Part("queries", map[string]any{"window": window, "queries": j.plan.Queries, "notes": j.plan.Notes})

	if s.cfg.Mode == config.ModeDryRun {
		var planned []string
		for _, r := range j.plan.Reads {
			desc := r.Describe()
			if r.Follow != nil {
				desc += ", then the reads its result leads to"
			}
			planned = append(planned, desc)
		}
		snap.Part("plan", map[string]any{"would_read": planned, "time_budget_ms": s.cfg.SnapshotBudget.Milliseconds()})
		d.Decision = DecisionDryRun
	} else {
		d.Reads = s.read(ctx, j.plan.Reads, window, snap)
		d.Decision = outcome(d.Reads)
	}
	d.Parts, d.Bytes, d.Truncated = snap.Done()
	elapsed := s.now().Sub(start)
	d.DurationMs = elapsed.Milliseconds()
	s.metrics.Snapshots.WithLabelValues(j.alert.Name(), d.Decision).Inc()
	s.metrics.Duration.WithLabelValues(j.alert.Name()).Observe(elapsed.Seconds())
	s.rec.Decision(d)
}

// read performs the reads within the time budget, writes a part for each, and returns what happened to each.
func (s *Service) read(ctx context.Context, reads []catalogue.Read, w catalogue.Window, snap *audit.Snapshot) []audit.ReadResult {
	budget, cancel := context.WithTimeout(ctx, s.cfg.SnapshotBudget)
	defer cancel()
	var results []audit.ReadResult
	full := false
	for i := 0; i < len(reads); i++ {
		r := reads[i]
		res := audit.ReadResult{Section: r.Section, Call: r.Describe()}
		switch {
		case len(results) >= MaxReads:
			res.Outcome = "skipped_limit"
		case full:
			res.Outcome = "skipped_size"
		case budget.Err() != nil:
			res.Outcome = "skipped_budget"
		}
		if res.Outcome != "" {
			results = append(results, res)
			continue
		}
		if err := r.Check(); err != nil {
			res.Outcome, res.Error = "refused", err.Error()
			results = append(results, res)
			continue
		}
		callStart := s.now()
		data, follow := s.one(budget, r, w, &res)
		res.Ms = s.now().Sub(callStart).Milliseconds()
		if data != nil && !snap.Part(r.Section, data) {
			full = true
		}
		reads = append(reads, follow...)
		results = append(results, res)
	}
	return results
}

// one performs one read with its own timeout and returns the part to write and any follow-up reads.
func (s *Service) one(budget context.Context, r catalogue.Read, w catalogue.Window, res *audit.ReadResult) (any, []catalogue.Read) {
	ctx, cancel := context.WithTimeout(budget, s.cfg.CallTimeout)
	defer cancel()
	if r.Name != "" {
		o, err := s.api.Get(ctx, r.Path())
		if err != nil {
			if r.Optional && kube.IsNotFound(err) {
				res.Outcome = "absent"
				return map[string]any{"absent": true}, nil
			}
			s.metrics.Errors.WithLabelValues("api").Inc()
			res.Outcome, res.Error = "error", shortError(err)
			return nil, nil
		}
		if keep, why := r.Keep(o, w); !keep {
			res.Outcome, res.Refused, res.Error = "refused", 1, why
			return nil, nil
		}
		res.Outcome, res.Items = "ok", 1
		var follow []catalogue.Read
		if r.Follow != nil {
			follow = r.Follow(o)
		}
		return catalogue.Summarise(r.Kind, o), follow
	}
	items, more, err := s.api.List(ctx, r.Path(), r.Query(), s.cfg.ListLimit)
	if err != nil {
		s.metrics.Errors.WithLabelValues("api").Inc()
		res.Outcome, res.Error = "error", shortError(err)
		return nil, nil
	}
	var kept []map[string]any
	for _, o := range items {
		keep, why := r.Keep(o, w)
		if keep {
			kept = append(kept, o)
		} else if why != "" {
			res.Refused++
		}
	}
	kept, dropped := r.SortAndCap(kept)
	summaries := make([]map[string]any, 0, len(kept))
	for _, o := range kept {
		summaries = append(summaries, catalogue.Summarise(r.Kind, o))
	}
	res.Outcome, res.Items, res.Dropped = "ok", len(summaries), dropped
	part := map[string]any{"items": summaries}
	if more {
		part["incomplete"] = true
	}
	if dropped > 0 {
		part["left_out"] = dropped
	}
	return part, nil
}

func shortError(err error) string {
	msg := err.Error()
	if errors.Is(err, context.DeadlineExceeded) {
		msg = "timed out"
	}
	if len(msg) > 200 {
		msg = msg[:200]
	}
	return msg
}

// outcome is done when every read that ran succeeded, failed when none did, and partial otherwise.
func outcome(results []audit.ReadResult) string {
	ok, bad := 0, 0
	for _, r := range results {
		switch r.Outcome {
		case "ok", "absent":
			ok++
		default:
			bad++
		}
	}
	switch {
	case bad == 0:
		return DecisionDone
	case ok == 0:
		return DecisionFailed
	}
	return DecisionPartial
}
