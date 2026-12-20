package alerts

import (
	"errors"
	"os"
	"strings"
	"testing"
	"time"
)

func load(t *testing.T) *Payload {
	t.Helper()
	f, err := os.Open("testdata/firing.json")
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = f.Close() }()
	p, err := Parse(f)
	if err != nil {
		t.Fatal(err)
	}
	return p
}

func TestParsesTheDocumentedPayload(t *testing.T) {
	p := load(t)
	if len(p.Alerts) != 1 || p.Receiver != "remediation" {
		t.Fatalf("got %+v", p)
	}
	a := p.Alerts[0]
	if a.Name() != "ServiceTargetDown" || !a.Firing() || a.Fingerprint != "8f3c1a2b4d5e6f70" {
		t.Errorf("alert %+v", a)
	}
	if !a.StartsAt.Equal(time.Date(2026, 12, 19, 10, 0, 0, 0, time.UTC)) {
		t.Errorf("startsAt %s", a.StartsAt)
	}
	if err := Validate(a); err != nil {
		t.Errorf("a valid alert was refused: %v", err)
	}
}

func TestRefusesBadPayloads(t *testing.T) {
	cases := map[string]string{
		"empty body":     ``,
		"not JSON":       `{"version": "4", "alerts": [`,
		"an array":       `[]`,
		"wrong version":  `{"version": "3", "alerts": [{}]}`,
		"no version":     `{"alerts": [{}]}`,
		"no alerts":      `{"version": "4", "alerts": []}`,
		"alerts is null": `{"version": "4", "alerts": null}`,
		"wrong type":     `{"version": "4", "alerts": "many"}`,
		"two values":     `{"version": "4", "alerts": [{}]} {"version": "4"}`,
		"too many":       `{"version": "4", "alerts": [` + strings.Repeat(`{},`, MaxAlerts) + `{}]}`,
		"binary":         "\x00\x01\x02",
		"deep nesting":   `{"version": "4", "alerts": [{"labels": ` + strings.Repeat(`{"a":`, 5000) + `1` + strings.Repeat(`}`, 5000) + `}]}`,
	}
	for name, body := range cases {
		_, err := Parse(strings.NewReader(body))
		if err == nil {
			t.Errorf("%s: accepted", name)
			continue
		}
		if !errors.Is(err, ErrPayload) {
			t.Errorf("%s: error does not wrap ErrPayload: %v", name, err)
		}
	}
}

func TestValidateEachAlert(t *testing.T) {
	good := load(t).Alerts[0]
	mutate := func(f func(a *Alert)) Alert {
		a := good
		a.Labels = map[string]string{}
		for k, v := range good.Labels {
			a.Labels[k] = v
		}
		f(&a)
		return a
	}
	cases := map[string]Alert{
		"unknown status":        mutate(func(a *Alert) { a.Status = "pending" }),
		"no fingerprint":        mutate(func(a *Alert) { a.Fingerprint = "" }),
		"fingerprint not hex":   mutate(func(a *Alert) { a.Fingerprint = "../../etc" }),
		"fingerprint too long":  mutate(func(a *Alert) { a.Fingerprint = strings.Repeat("a", 65) }),
		"no alertname":          mutate(func(a *Alert) { delete(a.Labels, "alertname") }),
		"alertname with spaces": mutate(func(a *Alert) { a.Labels["alertname"] = "Service Target Down" }),
		"bad label name":        mutate(func(a *Alert) { a.Labels["bad-name"] = "x" }),
		"huge label value":      mutate(func(a *Alert) { a.Labels["pod"] = strings.Repeat("x", MaxLabelValue+1) }),
		"no startsAt":           mutate(func(a *Alert) { a.StartsAt = time.Time{} }),
		"huge generator URL":    mutate(func(a *Alert) { a.GeneratorURL = strings.Repeat("x", MaxURL+1) }),
		"too many labels": mutate(func(a *Alert) {
			for i := 0; i <= MaxLabels; i++ {
				a.Labels["l"+strings.Repeat("x", i)] = "v"
			}
		}),
	}
	for name, a := range cases {
		if err := Validate(a); err == nil {
			t.Errorf("%s: accepted", name)
		}
	}
	resolved := mutate(func(a *Alert) { a.Status = "resolved"; a.EndsAt = a.StartsAt.Add(time.Hour) })
	if err := Validate(resolved); err != nil {
		t.Errorf("a resolved alert was refused: %v", err)
	}
}
