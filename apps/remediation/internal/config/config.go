// Package config reads the service's settings from the environment and validates them at start.
package config

import (
	"time"

	"github.com/Franklindot04/Multi-Cloud-SRE-Platform/apps/remediation/internal/platform"
)

// The modes. In off the service records every alert and reads nothing; in dry-run it records what it would read; in
// active it reads and records the snapshot. The default is dry-run.
const (
	ModeOff    = "off"
	ModeDryRun = "dry-run"
	ModeActive = "active"
)

// Config holds every setting. Each has a default that fits the platform, and a range it must be in.
type Config struct {
	WebhookPort int
	OpsPort     int
	LogLevel    string
	Version     string
	Commit      string
	Mode        string

	// Namespace is the service's own namespace, where the kill-switch ConfigMap is looked for.
	Namespace  string
	KillSwitch string

	APIServer string
	TokenFile string
	CAFile    string

	CallTimeout      time.Duration
	SnapshotBudget   time.Duration
	TargetCooldown   time.Duration
	EpisodeMemory    time.Duration
	AlertPerHour     int
	GlobalPerMinute  int
	GlobalPerHour    int
	QueueSize        int
	Workers          int
	ListLimit        int
	MaxBodyBytes     int64
	MaxResponseBytes int64
	MaxLineBytes     int
	MaxSnapshotBytes int

	DrainPeriod     time.Duration
	ShutdownTimeout time.Duration
}

// Load reads the configuration and returns every problem at once.
func Load(env *platform.Env) (Config, error) {
	c := Config{
		WebhookPort: env.Int("PORT", 8080, 1, 65535),
		OpsPort:     env.Int("OPS_PORT", 8081, 1, 65535),
		LogLevel:    env.OneOf("LOG_LEVEL", "info", "debug", "info", "warn", "error"),
		Version:     env.String("APP_VERSION", "dev"),
		Commit:      env.String("APP_COMMIT", "unknown"),
		Mode:        env.OneOf("REMEDIATION_MODE", ModeDryRun, ModeOff, ModeDryRun, ModeActive),

		Namespace:  env.String("POD_NAMESPACE", "observability"),
		KillSwitch: env.String("KILL_SWITCH_CONFIGMAP", "remediation-stop"),

		APIServer: env.URL("KUBERNETES_API_URL", "https://kubernetes.default.svc"),
		TokenFile: env.String("KUBERNETES_TOKEN_FILE", "/var/run/secrets/kubernetes.io/serviceaccount/token"),
		CAFile:    env.String("KUBERNETES_CA_FILE", "/var/run/secrets/kubernetes.io/serviceaccount/ca.crt"),

		CallTimeout:      time.Duration(env.Int("API_CALL_TIMEOUT_MS", 3000, 100, 30000)) * time.Millisecond,
		SnapshotBudget:   time.Duration(env.Int("SNAPSHOT_BUDGET_MS", 20000, 500, 120000)) * time.Millisecond,
		TargetCooldown:   time.Duration(env.Int("TARGET_COOLDOWN_SECONDS", 1800, 0, 86400)) * time.Second,
		EpisodeMemory:    time.Duration(env.Int("EPISODE_MEMORY_SECONDS", 90000, 3600, 604800)) * time.Second,
		AlertPerHour:     env.Int("ALERT_SNAPSHOTS_PER_HOUR", 6, 1, 600),
		GlobalPerMinute:  env.Int("SNAPSHOTS_PER_MINUTE", 6, 1, 600),
		GlobalPerHour:    env.Int("SNAPSHOTS_PER_HOUR", 60, 1, 6000),
		QueueSize:        env.Int("QUEUE_SIZE", 32, 1, 1000),
		Workers:          env.Int("WORKERS", 2, 1, 8),
		ListLimit:        env.Int("LIST_LIMIT", 200, 10, 500),
		MaxBodyBytes:     int64(env.Int("MAX_BODY_BYTES", 1<<20, 1024, 8<<20)),
		MaxResponseBytes: int64(env.Int("MAX_RESPONSE_BYTES", 8<<20, 64<<10, 32<<20)),
		MaxLineBytes:     env.Int("MAX_LINE_BYTES", 8192, 1024, 16000),
		MaxSnapshotBytes: env.Int("MAX_SNAPSHOT_BYTES", 65536, 8192, 1<<20),

		DrainPeriod:     time.Duration(env.Int("DRAIN_SECONDS", 5, 0, 60)) * time.Second,
		ShutdownTimeout: time.Duration(env.Int("SHUTDOWN_TIMEOUT_SECONDS", 10, 1, 120)) * time.Second,
	}
	if c.WebhookPort == c.OpsPort {
		env.Fail("PORT and OPS_PORT must differ (both are %d)", c.WebhookPort)
	}
	if c.SnapshotBudget < c.CallTimeout {
		env.Fail("SNAPSHOT_BUDGET_MS (%d) must be at least API_CALL_TIMEOUT_MS (%d)", c.SnapshotBudget.Milliseconds(), c.CallTimeout.Milliseconds())
	}
	if c.GlobalPerHour < c.GlobalPerMinute {
		env.Fail("SNAPSHOTS_PER_HOUR (%d) must be at least SNAPSHOTS_PER_MINUTE (%d)", c.GlobalPerHour, c.GlobalPerMinute)
	}
	if c.MaxSnapshotBytes < c.MaxLineBytes {
		env.Fail("MAX_SNAPSHOT_BYTES (%d) must be at least MAX_LINE_BYTES (%d)", c.MaxSnapshotBytes, c.MaxLineBytes)
	}
	return c, env.Err()
}
