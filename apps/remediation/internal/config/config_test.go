package config

import (
	"strings"
	"testing"
	"time"

	"github.com/Franklindot04/Multi-Cloud-SRE-Platform/apps/remediation/internal/platform"
)

func TestDefaults(t *testing.T) {
	c, err := Load(platform.NewEnvFrom(nil))
	if err != nil {
		t.Fatal(err)
	}
	if c.Mode != ModeDryRun {
		t.Errorf("the default mode must be dry-run, got %s", c.Mode)
	}
	if c.WebhookPort != 8080 || c.OpsPort != 8081 {
		t.Errorf("ports %d and %d", c.WebhookPort, c.OpsPort)
	}
	if c.TargetCooldown != 30*time.Minute {
		t.Errorf("the target cooldown must default to 30 minutes, got %s", c.TargetCooldown)
	}
	if c.MaxLineBytes != 8192 || c.MaxSnapshotBytes != 65536 {
		t.Errorf("size limits %d and %d", c.MaxLineBytes, c.MaxSnapshotBytes)
	}
	if c.KillSwitch != "remediation-stop" || c.Namespace != "observability" {
		t.Errorf("kill switch %s/%s", c.Namespace, c.KillSwitch)
	}
}

func TestEveryProblemIsReported(t *testing.T) {
	_, err := Load(platform.NewEnvFrom(map[string]string{
		"REMEDIATION_MODE":    "fix-everything",
		"PORT":                "8081",
		"API_CALL_TIMEOUT_MS": "5000",
		"SNAPSHOT_BUDGET_MS":  "1000",
		"MAX_LINE_BYTES":      "999999",
		"KUBERNETES_API_URL":  "kubernetes.default.svc",
	}))
	if err == nil {
		t.Fatal("a bad configuration was accepted")
	}
	for _, want := range []string{
		"REMEDIATION_MODE must be one of off, dry-run, active",
		"PORT and OPS_PORT must differ",
		"SNAPSHOT_BUDGET_MS (1000) must be at least API_CALL_TIMEOUT_MS (5000)",
		"MAX_LINE_BYTES must be an integer between 1024 and 16000",
		"KUBERNETES_API_URL must start with http:// or https://",
	} {
		if !strings.Contains(err.Error(), want) {
			t.Errorf("missing %q in:\n%v", want, err)
		}
	}
}

func TestModes(t *testing.T) {
	for _, m := range []string{ModeOff, ModeDryRun, ModeActive} {
		c, err := Load(platform.NewEnvFrom(map[string]string{"REMEDIATION_MODE": m}))
		if err != nil || c.Mode != m {
			t.Errorf("mode %s: %v", m, err)
		}
	}
}
