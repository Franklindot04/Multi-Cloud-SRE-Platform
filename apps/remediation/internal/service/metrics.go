package service

import (
	"github.com/prometheus/client_golang/prometheus"

	"github.com/Franklindot04/Multi-Cloud-SRE-Platform/apps/remediation/internal/platform"
)

// Metrics are the service's own counters, next to the HTTP metrics every service exposes. Only alerts of the
// catalogue appear as an alertname label value, so the label sets stay small and fixed.
type Metrics struct {
	Received   *prometheus.CounterVec
	Snapshots  *prometheus.CounterVec
	Skipped    *prometheus.CounterVec
	Errors     *prometheus.CounterVec
	Duration   *prometheus.HistogramVec
	QueueDepth prometheus.Gauge
	Stopped    prometheus.Gauge
	Mode       *prometheus.GaugeVec
}

// NewMetrics registers the metrics on reg.
func NewMetrics(reg prometheus.Registerer) *Metrics {
	m := &Metrics{
		Received: prometheus.NewCounterVec(prometheus.CounterOpts{
			Name: "remediation_alerts_received_total",
			Help: "Alerts received from Alertmanager, by status (firing, resolved or invalid).",
		}, []string{"status"}),
		Snapshots: prometheus.NewCounterVec(prometheus.CounterOpts{
			Name: "remediation_snapshots_total",
			Help: "Snapshots taken, by alert and outcome (done, partial, failed or dry_run).",
		}, []string{"alertname", "outcome"}),
		Skipped: prometheus.NewCounterVec(prometheus.CounterOpts{
			Name: "remediation_skipped_total",
			Help: "Alerts for which no snapshot was taken, by reason.",
		}, []string{"reason"}),
		Errors: prometheus.NewCounterVec(prometheus.CounterOpts{
			Name: "remediation_errors_total",
			Help: "Errors, by kind: api (a read failed), kill_switch (the kill switch could not be read), payload (a bad webhook body), write (a record could not be written) or panic.",
		}, []string{"kind"}),
		Duration: prometheus.NewHistogramVec(prometheus.HistogramOpts{
			Name:    "remediation_snapshot_duration_seconds",
			Help:    "Time to take a snapshot, from leaving the queue to its last record.",
			Buckets: platform.Buckets,
		}, []string{"alertname"}),
		QueueDepth: prometheus.NewGauge(prometheus.GaugeOpts{
			Name: "remediation_queue_depth",
			Help: "Alerts waiting for a snapshot.",
		}),
		Stopped: prometheus.NewGauge(prometheus.GaugeOpts{
			Name: "remediation_kill_switch_engaged",
			Help: "1 when the last check found the kill-switch ConfigMap or could not read it, 0 otherwise.",
		}),
		Mode: prometheus.NewGaugeVec(prometheus.GaugeOpts{
			Name: "remediation_mode",
			Help: "1 for the mode the service runs in (off, dry-run or active).",
		}, []string{"mode"}),
	}
	reg.MustRegister(m.Received, m.Snapshots, m.Skipped, m.Errors, m.Duration, m.QueueDepth, m.Stopped, m.Mode)
	return m
}
