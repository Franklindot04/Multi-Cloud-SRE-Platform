package guard

import (
	"fmt"
	"testing"
	"time"
)

type clock struct{ t time.Time }

func (c *clock) now() time.Time          { return c.t }
func (c *clock) advance(d time.Duration) { c.t = c.t.Add(d) }
func newGuard(c *clock, l Limits) *Guard { return New(l, c.now) }
func defaults() Limits {
	return Limits{TargetCooldown: 30 * time.Minute, EpisodeMemory: 25 * time.Hour, AlertPerHour: 6, GlobalPerMinute: 6, GlobalPerHour: 60}
}

var start = time.Date(2026, 12, 19, 10, 0, 0, 0, time.UTC)

func TestOneSnapshotPerEpisode(t *testing.T) {
	c := &clock{start}
	g := newGuard(c, defaults())
	if _, ok, _ := g.Admit("PodsPending", "aa", start, "data/platform-pg-2"); !ok {
		t.Fatal("the first notification was refused")
	}
	c.advance(31 * time.Minute) // past the target cooldown
	if _, ok, why := g.Admit("PodsPending", "aa", start, "data/platform-pg-2"); ok || why != AlreadyDone {
		t.Errorf("a repeat of the same episode: %v %s", ok, why)
	}
	if !g.SeenEpisode("aa", start) {
		t.Error("the episode is not remembered")
	}
	if _, ok, _ := g.Admit("PodsPending", "aa", start.Add(time.Hour), "data/platform-pg-2"); !ok {
		t.Error("the same alert firing again later is a new episode and was refused")
	}
}

func TestCooldownPerTarget(t *testing.T) {
	c := &clock{start}
	g := newGuard(c, defaults())
	g.Admit("PodsPending", "aa", start, "data/platform-pg-2")
	c.advance(10 * time.Minute)
	if _, ok, why := g.Admit("PodsPending", "bb", start, "data/platform-pg-2"); ok || why != Cooldown {
		t.Errorf("another fingerprint on the same target within 30 minutes: %v %s", ok, why)
	}
	if _, ok, _ := g.Admit("PodsPending", "cc", start, "shop/orders-1"); !ok {
		t.Error("another target was held by the cooldown")
	}
	if _, ok, _ := g.Admit("PodDisruptionBudgetBlocked", "dd", start, "data/platform-pg-2"); !ok {
		t.Error("another alert on the same target was held by the cooldown")
	}
	c.advance(21 * time.Minute)
	if _, ok, _ := g.Admit("PodsPending", "ee", start, "data/platform-pg-2"); !ok {
		t.Error("the cooldown did not end")
	}
}

func TestRateLimitPerAlert(t *testing.T) {
	c := &clock{start}
	l := defaults()
	l.AlertPerHour = 2
	g := newGuard(c, l)
	for i := 0; i < 2; i++ {
		if _, ok, _ := g.Admit("PodsPending", fmt.Sprint(i), start, fmt.Sprintf("shop/p%d", i)); !ok {
			t.Fatalf("snapshot %d refused", i)
		}
		c.advance(time.Minute)
	}
	if _, ok, why := g.Admit("PodsPending", "x", start, "shop/px"); ok || why != AlertRateLimited {
		t.Errorf("a third snapshot of the same alert in an hour: %v %s", ok, why)
	}
	if _, ok, _ := g.Admit("OutboxBacklog", "y", start, "shop/orders"); !ok {
		t.Error("another alert was held by the per-alert limit")
	}
	c.advance(time.Hour)
	if _, ok, _ := g.Admit("PodsPending", "z", start, "shop/pz"); !ok {
		t.Error("the per-alert limit did not reset")
	}
}

func TestGlobalRateLimits(t *testing.T) {
	c := &clock{start}
	l := defaults()
	l.GlobalPerMinute, l.GlobalPerHour, l.AlertPerHour = 3, 5, 100
	g := newGuard(c, l)
	n := 0
	admit := func() (bool, string) {
		n++
		_, ok, why := g.Admit(fmt.Sprintf("A%d", n), fmt.Sprint(n), start, fmt.Sprintf("t%d", n))
		return ok, why
	}
	for i := 0; i < 3; i++ {
		if ok, _ := admit(); !ok {
			t.Fatal("refused under the limit")
		}
	}
	if ok, why := admit(); ok || why != RateLimited {
		t.Errorf("a fourth in a minute: %v %s", ok, why)
	}
	c.advance(time.Minute)
	admit()
	admit()
	if ok, why := admit(); ok || why != RateLimited {
		t.Errorf("a sixth in an hour: %v %s", ok, why)
	}
	c.advance(time.Hour)
	if ok, _ := admit(); !ok {
		t.Error("the hourly limit did not reset")
	}
}

func TestReleaseUndoesAnAdmit(t *testing.T) {
	c := &clock{start}
	g := newGuard(c, defaults())
	tk, ok, _ := g.Admit("PodsPending", "aa", start, "data/x")
	if !ok {
		t.Fatal("refused")
	}
	g.Release(tk)
	if _, ok, why := g.Admit("PodsPending", "aa", start, "data/x"); !ok {
		t.Errorf("after a release the same alert was refused: %s", why)
	}
}

func TestMemoryIsBounded(t *testing.T) {
	c := &clock{start}
	l := defaults()
	l.MaxEntries, l.AlertPerHour, l.GlobalPerMinute, l.GlobalPerHour, l.TargetCooldown = 10, 1000, 1000, 1000, 0
	g := newGuard(c, l)
	for i := 0; i < 100; i++ {
		c.advance(time.Millisecond)
		g.Admit("A", fmt.Sprint(i), start, fmt.Sprint(i))
	}
	g.Admit("A", "last", start, "last")
	if len(g.episodes) > 10 || len(g.targets) > 10 {
		t.Errorf("episodes %d targets %d", len(g.episodes), len(g.targets))
	}
	c.advance(26 * time.Hour)
	g.Admit("A", "later", start, "later")
	if len(g.episodes) != 1 {
		t.Errorf("old episodes were not forgotten: %d", len(g.episodes))
	}
}
