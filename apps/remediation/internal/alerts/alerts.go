// Package alerts parses and validates the Alertmanager webhook payload (version 4).
package alerts

import (
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"regexp"
	"time"
)

// Limits on what a payload may hold. Alertmanager sends far less; anything beyond is refused, not trimmed.
const (
	MaxAlerts      = 500
	MaxLabels      = 64
	MaxLabelKey    = 128
	MaxLabelValue  = 1024
	MaxAnnotation  = 4096
	MaxURL         = 2048
	MaxFingerprint = 64
)

// Payload is the body Alertmanager posts to a webhook receiver.
type Payload struct {
	Version           string            `json:"version"`
	GroupKey          string            `json:"groupKey"`
	TruncatedAlerts   int               `json:"truncatedAlerts"`
	Status            string            `json:"status"`
	Receiver          string            `json:"receiver"`
	GroupLabels       map[string]string `json:"groupLabels"`
	CommonLabels      map[string]string `json:"commonLabels"`
	CommonAnnotations map[string]string `json:"commonAnnotations"`
	ExternalURL       string            `json:"externalURL"`
	Alerts            []Alert           `json:"alerts"`
}

// Alert is one alert of a notification.
type Alert struct {
	Status       string            `json:"status"`
	Labels       map[string]string `json:"labels"`
	Annotations  map[string]string `json:"annotations"`
	StartsAt     time.Time         `json:"startsAt"`
	EndsAt       time.Time         `json:"endsAt"`
	GeneratorURL string            `json:"generatorURL"`
	Fingerprint  string            `json:"fingerprint"`
}

// Name is the alert's alertname label.
func (a Alert) Name() string { return a.Labels["alertname"] }

// Firing reports whether the alert is firing (the other status is resolved).
func (a Alert) Firing() bool { return a.Status == "firing" }

var (
	fingerprintRE = regexp.MustCompile(`^[0-9a-f]{1,64}$`)
	alertnameRE   = regexp.MustCompile(`^[A-Za-z_][A-Za-z0-9_]{0,127}$`)
	labelKeyRE    = regexp.MustCompile(`^[A-Za-z_][A-Za-z0-9_]*$`)
)

// ErrPayload is wrapped by every error that means the body is not a usable payload.
var ErrPayload = errors.New("invalid payload")

// Parse decodes and validates a payload read from r. The caller limits the size of r. A payload that is not
// version 4, holds no alert or more than MaxAlerts, or is not valid JSON is refused as a whole. Each alert is then
// checked on its own by Validate, so one bad alert does not hide the others.
func Parse(r io.Reader) (*Payload, error) {
	dec := json.NewDecoder(r)
	var p Payload
	if err := dec.Decode(&p); err != nil {
		return nil, fmt.Errorf("%w: %w", ErrPayload, err)
	}
	if dec.More() {
		return nil, fmt.Errorf("%w: more than one JSON value in the body", ErrPayload)
	}
	if p.Version != "4" {
		return nil, fmt.Errorf("%w: version %q, expected \"4\"", ErrPayload, p.Version)
	}
	if len(p.Alerts) == 0 {
		return nil, fmt.Errorf("%w: no alerts", ErrPayload)
	}
	if len(p.Alerts) > MaxAlerts {
		return nil, fmt.Errorf("%w: %d alerts, at most %d", ErrPayload, len(p.Alerts), MaxAlerts)
	}
	return &p, nil
}

// Validate checks one alert. The fingerprint, alertname and every label value end up in records and, for the
// labels a handler uses, in API paths and queries, so they are checked strictly here; the handler checks the values
// it uses again against its own rules.
func Validate(a Alert) error {
	switch a.Status {
	case "firing", "resolved":
	default:
		return fmt.Errorf("status %q is neither firing nor resolved", a.Status)
	}
	if !fingerprintRE.MatchString(a.Fingerprint) {
		return errors.New("the fingerprint is missing or not lower-case hex of at most 64 characters")
	}
	if len(a.Labels) > MaxLabels {
		return fmt.Errorf("%d labels, at most %d", len(a.Labels), MaxLabels)
	}
	if !alertnameRE.MatchString(a.Name()) {
		return errors.New("the alertname label is missing or not a valid name")
	}
	for k, v := range a.Labels {
		if len(k) > MaxLabelKey || !labelKeyRE.MatchString(k) {
			return fmt.Errorf("the label name %.40q is not valid", k)
		}
		if len(v) > MaxLabelValue {
			return fmt.Errorf("the value of label %s is longer than %d bytes", k, MaxLabelValue)
		}
	}
	if len(a.Annotations) > MaxLabels {
		return fmt.Errorf("%d annotations, at most %d", len(a.Annotations), MaxLabels)
	}
	for k, v := range a.Annotations {
		if len(k) > MaxLabelKey || len(v) > MaxAnnotation {
			return fmt.Errorf("the annotation %.40q is too long", k)
		}
	}
	if a.StartsAt.IsZero() {
		return errors.New("startsAt is missing")
	}
	if len(a.GeneratorURL) > MaxURL {
		return fmt.Errorf("generatorURL is longer than %d bytes", MaxURL)
	}
	return nil
}
