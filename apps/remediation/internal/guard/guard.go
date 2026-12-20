// Package guard decides whether a snapshot may be taken now: one per alert episode, one per alert and target in the
// cooldown, and no more than the per-alert and global limits. Its state is in memory; a restart forgets it, which
// costs at most one repeated snapshot per alert (see ADR-0030, "Durable cooldown for actions").
package guard

import (
	"sync"
	"time"
)

// The reasons Admit refuses.
const (
	AlreadyDone      = "already_done"
	Cooldown         = "cooldown"
	AlertRateLimited = "alert_rate_limited"
	RateLimited      = "rate_limited"
)

// Limits configures a Guard.
type Limits struct {
	TargetCooldown  time.Duration
	EpisodeMemory   time.Duration
	AlertPerHour    int
	GlobalPerMinute int
	GlobalPerHour   int
	// MaxEntries bounds each map, so a flood of distinct fingerprints cannot grow memory without limit.
	MaxEntries int
}

// Guard is safe for concurrent use.
type Guard struct {
	mu       sync.Mutex
	limits   Limits
	now      func() time.Time
	episodes map[string]time.Time
	targets  map[string]time.Time
	perAlert map[string][]time.Time
	global   []time.Time
}

// Ticket is what Admit recorded, so Release can undo it when the snapshot is not taken after all (the queue is
// full).
type Ticket struct {
	episode, target, alert string
	at                     time.Time
}

// New returns a Guard. now may be nil for the wall clock.
func New(l Limits, now func() time.Time) *Guard {
	if now == nil {
		now = time.Now
	}
	if l.MaxEntries <= 0 {
		l.MaxEntries = 4096
	}
	return &Guard{limits: l, now: now, episodes: map[string]time.Time{}, targets: map[string]time.Time{}, perAlert: map[string][]time.Time{}}
}

// Admit decides for one firing alert. The episode is the fingerprint and the time the alert started: Alertmanager's
// repeats of the same firing alert are the same episode, and the alert firing again later is a new one. target is
// what the alert is about (namespace/workload); every fingerprint of the same alert name and target shares its
// cooldown.
func (g *Guard) Admit(alertname, fingerprint string, startsAt time.Time, target string) (Ticket, bool, string) {
	g.mu.Lock()
	defer g.mu.Unlock()
	now := g.now()
	g.prune(now)

	episode := fingerprint + "@" + startsAt.UTC().Format(time.RFC3339Nano)
	if _, seen := g.episodes[episode]; seen {
		return Ticket{}, false, AlreadyDone
	}
	targetKey := alertname + "|" + target
	if last, ok := g.targets[targetKey]; ok && now.Sub(last) < g.limits.TargetCooldown {
		return Ticket{}, false, Cooldown
	}
	if len(within(g.perAlert[alertname], now, time.Hour)) >= g.limits.AlertPerHour {
		return Ticket{}, false, AlertRateLimited
	}
	if len(within(g.global, now, time.Minute)) >= g.limits.GlobalPerMinute || len(within(g.global, now, time.Hour)) >= g.limits.GlobalPerHour {
		return Ticket{}, false, RateLimited
	}
	g.episodes[episode] = now
	g.targets[targetKey] = now
	g.perAlert[alertname] = append(g.perAlert[alertname], now)
	g.global = append(g.global, now)
	return Ticket{episode: episode, target: targetKey, alert: alertname, at: now}, true, ""
}

// Release undoes an Admit whose snapshot was not taken.
func (g *Guard) Release(t Ticket) {
	g.mu.Lock()
	defer g.mu.Unlock()
	if g.episodes[t.episode].Equal(t.at) {
		delete(g.episodes, t.episode)
	}
	if g.targets[t.target].Equal(t.at) {
		delete(g.targets, t.target)
	}
	g.perAlert[t.alert] = removeOne(g.perAlert[t.alert], t.at)
	g.global = removeOne(g.global, t.at)
}

// SeenEpisode reports whether the episode is remembered, for the record of a resolved notification.
func (g *Guard) SeenEpisode(fingerprint string, startsAt time.Time) bool {
	g.mu.Lock()
	defer g.mu.Unlock()
	_, ok := g.episodes[fingerprint+"@"+startsAt.UTC().Format(time.RFC3339Nano)]
	return ok
}

func (g *Guard) prune(now time.Time) {
	for k, t := range g.episodes {
		if now.Sub(t) > g.limits.EpisodeMemory {
			delete(g.episodes, k)
		}
	}
	for k, t := range g.targets {
		if now.Sub(t) > g.limits.TargetCooldown {
			delete(g.targets, k)
		}
	}
	for k, ts := range g.perAlert {
		if ts = within(ts, now, time.Hour); len(ts) == 0 {
			delete(g.perAlert, k)
		} else {
			g.perAlert[k] = ts
		}
	}
	g.global = within(g.global, now, time.Hour)
	// Room for the entry Admit may add next.
	evictOldest(g.episodes, g.limits.MaxEntries-1)
	evictOldest(g.targets, g.limits.MaxEntries-1)
}

// within returns the times in ts that are less than d before now. ts is in order.
func within(ts []time.Time, now time.Time, d time.Duration) []time.Time {
	i := 0
	for i < len(ts) && now.Sub(ts[i]) >= d {
		i++
	}
	return ts[i:]
}

func removeOne(ts []time.Time, at time.Time) []time.Time {
	for i := len(ts) - 1; i >= 0; i-- {
		if ts[i].Equal(at) {
			return append(ts[:i:i], ts[i+1:]...)
		}
	}
	return ts
}

func evictOldest(m map[string]time.Time, max int) {
	for len(m) > max {
		var oldestKey string
		var oldest time.Time
		for k, t := range m {
			if oldestKey == "" || t.Before(oldest) {
				oldestKey, oldest = k, t
			}
		}
		delete(m, oldestKey)
	}
}
