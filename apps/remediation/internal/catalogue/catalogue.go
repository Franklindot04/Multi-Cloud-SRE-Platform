// Package catalogue holds what the service does for each alert, as docs/remediation/catalogue.md decides: a handler
// for each assist alert, which turns the alert into a plan of API reads and ready-to-use queries, and the list of
// never alerts, which get nothing. An alert in neither is unknown and gets nothing either.
package catalogue

import (
	"errors"
	"fmt"
	"regexp"
	"strings"
	"time"

	"github.com/Franklindot04/Multi-Cloud-SRE-Platform/apps/remediation/internal/alerts"
	"github.com/Franklindot04/Multi-Cloud-SRE-Platform/apps/remediation/internal/kube"
)

// Window is the time around the alert that the queries and the event filter use: from 15 minutes before the alert
// started to 15 minutes after the snapshot.
type Window struct {
	From time.Time `json:"from"`
	To   time.Time `json:"to"`
}

// WindowMargin is how far the window reaches before the alert and after the snapshot.
const WindowMargin = 15 * time.Minute

// NewWindow returns the window for an alert that started at startsAt, snapshotted at now.
func NewWindow(startsAt, now time.Time) Window {
	from := startsAt.Add(-WindowMargin)
	if startsAt.After(now) {
		now = startsAt
	}
	return Window{From: from.UTC().Truncate(time.Second), To: now.Add(WindowMargin).UTC().Truncate(time.Second)}
}

// Query is a ready-to-use query a person runs in Grafana. The service never runs it.
type Query struct {
	Name     string `json:"name"`
	Language string `json:"language"`
	Expr     string `json:"expr"`
}

// Plan is what a snapshot of one alert consists of.
type Plan struct {
	Alert   string   `json:"alert"`
	Target  string   `json:"target"`
	Reads   []Read   `json:"-"`
	Queries []Query  `json:"queries"`
	Notes   []string `json:"notes,omitempty"`
}

// ErrOutOfScope is wrapped when an alert's labels point outside the blast radius or are not usable.
var ErrOutOfScope = errors.New("out of scope")

// Handler builds the plan for one alert.
type Handler func(a alerts.Alert) (Plan, error)

// Assist maps each assist alert to its handler.
var Assist = map[string]Handler{
	"SLOBurnRatePageFast":              sloHandler(burnPageFast),
	"SLOBurnRatePageSlow":              sloHandler(burnPageSlow),
	"SLOBurnRateTicketFast":            sloHandler(burnTicketFast),
	"SLOBurnRateTicketSlow":            sloHandler(burnTicketSlow),
	"ServiceTargetDown":                serviceTargetDown,
	"NotifierBrokerDisconnected":       notifierBrokerDisconnected,
	"OutboxBacklog":                    outboxBacklog,
	"HpaAtMaxReplicas":                 hpaAtMaxReplicas,
	"PodDisruptionBudgetBlocked":       podDisruptionBudgetBlocked,
	"PodsPending":                      podsPending,
	"RolloutDegraded":                  rolloutDegraded,
	"AnalysisRunError":                 analysisRunError,
	"RolloutsControllerDown":           rolloutsControllerDown,
	"RolloutsControllerNotReconciling": rolloutsControllerNotReconciling,
	"PodCrashLooping":                  podCrashLooping,
	"ArgoCDSyncFailed":                 argoApplication(syncResults),
	"ArgoCDApplicationUnhealthy":       argoApplication(appStatus),
}

// Never lists the alerts the catalogue keeps out of the route. If one arrives anyway it is recorded and ignored.
var Never = map[string]bool{
	"PostgresInstancesNotReady": true,
	"RolloutAborted":            true,
	"RolloutPausedTooLong":      true,
	"AnalysisRunFailed":         true,
	// The remediation webhook is the likeliest failing integration, so a snapshot of the failure would not arrive.
	"AlertmanagerNotificationsFailing": true,
}

// The platform's names, as the charts render them.
const (
	shop          = "shop"
	data          = "data"
	observability = "observability"
	rollouts      = "argo-rollouts"
	argocd        = "argocd"
	appLabel      = "app.kubernetes.io/name"
	sliceLabel    = "kubernetes.io/service-name"
	prometheusSvc = "kube-prometheus-stack-prometheus"
)

// The services whose names may appear in an alert's service label.
var services = map[string]bool{"gateway": true, "orders": true, "payments": true, "notifier": true}

var (
	labelKeyRE   = regexp.MustCompile(`^([a-z0-9]([-a-z0-9.]{0,251}[a-z0-9])?/)?[A-Za-z0-9]([-A-Za-z0-9_.]{0,61}[A-Za-z0-9])?$`)
	labelValueRE = regexp.MustCompile(`^[A-Za-z0-9]([-A-Za-z0-9_.]{0,61}[A-Za-z0-9])?$`)
	sloNameRE    = regexp.MustCompile(`^[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?$`)
)

func validName(s string) bool       { return kube.ValidName(s) }
func validLabelKey(s string) bool   { return labelKeyRE.MatchString(s) }
func validLabelValue(s string) bool { return labelValueRE.MatchString(s) }

// label returns the alert's label, which must be a valid object name.
func label(a alerts.Alert, key string) (string, error) {
	v := a.Labels[key]
	if v == "" {
		return "", fmt.Errorf("%w: the alert has no %s label", ErrOutOfScope, key)
	}
	if !validName(v) {
		return "", fmt.Errorf("%w: the %s label %.60q is not a valid name", ErrOutOfScope, key, v)
	}
	return v, nil
}

// namespaceOf returns the alert's namespace label, which must be one of allowed.
func namespaceOf(a alerts.Alert, allowed ...string) (string, error) {
	ns, err := label(a, "namespace")
	if err != nil {
		return "", err
	}
	for _, x := range allowed {
		if ns == x {
			return ns, nil
		}
	}
	return "", fmt.Errorf("%w: the namespace %s is not one this alert is handled in (%s)", ErrOutOfScope, ns, strings.Join(allowed, ", "))
}

// serviceOf returns the alert's service label, which must be one of the four services.
func serviceOf(a alerts.Alert) (string, error) {
	svc := a.Labels["service"]
	if svc == "" {
		svc = a.Labels["job"]
	}
	if !services[svc] {
		return "", fmt.Errorf("%w: the service %.60q is not one of the platform's services", ErrOutOfScope, svc)
	}
	return svc, nil
}

// --- reads used by several handlers ---

func pods(ns string, sel map[string]string) Read {
	return Read{Section: "pods/" + ns, Kind: "pod", Namespace: ns, Selector: sel}
}

func events(ns string, involved ...string) Read {
	return Read{Section: "events/" + ns, Kind: "event", Namespace: ns, SinceWindow: true, Involved: involved}
}

func nodes() Read { return Read{Section: "nodes", Kind: "node"} }

func postgres() Read {
	return Read{Section: "postgres", Kind: "postgrescluster", Namespace: data}
}

func rabbitmq() Read {
	return Read{Section: "rabbitmq", Kind: "rabbitmqcluster", Namespace: data}
}

func appsApplications() Read {
	return Read{Section: "applications", Kind: "application", Namespace: argocd, NamePrefix: "apps-"}
}

func controllerPods() Read {
	return pods(rollouts, map[string]string{appLabel: "argo-rollouts"})
}

func app(svc string) map[string]string { return map[string]string{appLabel: svc} }

func logql(name, expr string) Query  { return Query{Name: name, Language: "logql", Expr: expr} }
func promql(name, expr string) Query { return Query{Name: name, Language: "promql", Expr: expr} }

// Routes left out of the SLOs, as in the monitors chart.
const opRoutes = `route!~"/healthz|/readyz|/metrics|/version"`

const controllerLogNote = "the Argo Rollouts controller's log is not collected into Loki (Alloy reads shop, data and this service only); read it with kubectl logs -n argo-rollouts deploy/argo-rollouts"

// --- the SLO burn-rate alerts ---

type burn int

const (
	burnPageFast burn = iota
	burnPageSlow
	burnTicketFast
	burnTicketSlow
)

func sloHandler(kind burn) Handler {
	return func(a alerts.Alert) (Plan, error) {
		svc, err := serviceOf(a)
		if err != nil {
			return Plan{}, err
		}
		slo := a.Labels["slo"]
		if !sloNameRE.MatchString(slo) {
			return Plan{}, fmt.Errorf("%w: the slo label %.60q is not a valid name", ErrOutOfScope, slo)
		}
		p := Plan{Alert: a.Name(), Target: shop + "/" + svc}
		ratio := func(w string) Query {
			return promql("error ratio over "+w, fmt.Sprintf(`slo:sli_error:ratio_rate%s{slo=%q}`, w, slo))
		}
		errorsLog := logql("error lines of "+svc, fmt.Sprintf(`{namespace=%q, service_name=%q} | level=~"error|fatal|critical"`, shop, svc))

		if kind == burnTicketSlow {
			p.Reads = []Read{nodes(), appsApplications()}
			p.Queries = []Query{
				promql("error ratio over 1h, as a range over the last 3 days (step 1h) to tell spikes from a trickle", fmt.Sprintf(`slo:sli_error:ratio_rate1h{slo=%q}`, slo)),
				errorsLog,
			}
			p.Notes = []string{"a young node in the snapshot is a replacement; compare its creation time with the spikes"}
			return p, nil
		}

		p.Reads = []Read{
			pods(shop, nil), pods(data, nil), events(shop), events(data),
			postgres(), rabbitmq(), nodes(), appsApplications(),
		}
		p.Queries = []Query{ratio("5m"), ratio("1h")}
		if svc == "notifier" {
			p.Queries = append(p.Queries, promql("events consumed by result over 5m", `sum by (result) (rate(messages_consumed_total{job="notifier"}[5m]))`))
		} else {
			p.Queries = append(p.Queries, promql("requests by status and route over 5m",
				fmt.Sprintf(`sum by (status, route) (rate(http_requests_total{service=%q, %s}[5m]))`, svc, opRoutes)))
		}
		p.Queries = append(p.Queries, errorsLog)
		if kind == burnPageFast {
			return p, nil
		}
		if svc == "notifier" {
			p.Queries = append(p.Queries, promql("dead-lettered events by result over the last hour", `sum by (result) (increase(messages_consumed_total{job="notifier", result="dead_letter"}[1h]))`))
		} else {
			p.Queries = append(p.Queries,
				promql("server error ratio by pod over 30m", fmt.Sprintf(
					`sum by (pod) (rate(http_requests_total{service=%q, %s, status=~"5.."}[30m])) / sum by (pod) (rate(http_requests_total{service=%q, %s}[30m]))`,
					svc, opRoutes, svc, opRoutes)),
				promql("p95 latency by pod over 30m", fmt.Sprintf(
					`histogram_quantile(0.95, sum by (pod, le) (rate(http_request_duration_seconds_bucket{service=%q, %s}[30m])))`, svc, opRoutes)),
			)
		}
		if kind == burnTicketFast {
			p.Queries = append(p.Queries, promql("container restarts in shop over the last day", `sum by (pod) (increase(kube_pod_container_status_restarts_total{namespace="shop"}[1d]))`))
		}
		return p, nil
	}
}

// --- what the SLOs cannot see ---

func serviceTargetDown(a alerts.Alert) (Plan, error) {
	svc, err := serviceOf(a)
	if err != nil {
		return Plan{}, err
	}
	p := Plan{Alert: a.Name(), Target: shop + "/" + svc}
	p.Reads = []Read{
		pods(shop, app(svc)),
		{Section: "replicasets", Kind: "replicaset", Namespace: shop, Selector: app(svc)},
		{Section: "service", Kind: "service", Namespace: shop, Name: svc},
		{Section: "endpointslices", Kind: "endpointslice", Namespace: shop, Selector: map[string]string{sliceLabel: svc}},
		events(shop, svc),
	}
	p.Queries = []Query{
		promql("scrape status of the target", fmt.Sprintf(`up{namespace="shop", job=%q}`, svc)),
		logql("lines of the service, the crashed containers' included", fmt.Sprintf(`{namespace=%q, service_name=%q}`, shop, svc)),
	}
	if pod := a.Labels["pod"]; pod != "" && validName(pod) {
		p.Queries = append(p.Queries, logql("lines of the pod Prometheus could not scrape", fmt.Sprintf(`{namespace=%q, pod=%q}`, shop, pod)))
	}
	p.Notes = []string{"the target's last scrape error is on the Prometheus targets page, which the service does not read"}
	return p, nil
}

func notifierBrokerDisconnected(a alerts.Alert) (Plan, error) {
	p := Plan{Alert: a.Name(), Target: shop + "/notifier"}
	p.Reads = []Read{
		pods(shop, app("notifier")),
		rabbitmq(),
		{Section: "externalsecret", Kind: "externalsecret", Namespace: shop, Name: "rabbitmq-auth", Optional: true},
		events(shop, "notifier"),
	}
	p.Queries = []Query{
		promql("broker connection of the notifier", `amqp_connected{job="notifier"}`),
		promql("messages waiting in the notifier's queue", `consumer_queue_messages{job="notifier"}`),
		promql("scrape status of the data namespace (the broker's metrics endpoint among them)", `up{namespace="data"}`),
		logql("broker sessions that ended", `{namespace="shop", service_name="notifier"} |= "rabbitmq session ended"`),
	}
	p.Notes = []string{"the ExternalSecret exists in external mode only; when it is absent the copy Job made rabbitmq-auth"}
	return p, nil
}

func outboxBacklog(a alerts.Alert) (Plan, error) {
	p := Plan{Alert: a.Name(), Target: shop + "/orders"}
	p.Reads = []Read{pods(shop, app("orders")), rabbitmq(), events(shop, "orders")}
	p.Queries = []Query{
		promql("unpublished events by pod", `outbox_unpublished_events{job="orders"}`),
		promql("age of the oldest unpublished event by pod", `outbox_oldest_unpublished_age_seconds{job="orders"}`),
		promql("publish attempts by result and pod over 15m", `sum by (result, pod) (increase(messages_published_total{job="orders"}[15m]))`),
		promql("broker connection of the notifier", `amqp_connected{job="notifier"}`),
		logql("failed publishes", `{namespace="shop", service_name="orders"} |= "outbox publish failed"`),
	}
	return p, nil
}

// --- scaling and capacity ---

func hpaAtMaxReplicas(a alerts.Alert) (Plan, error) {
	ns, err := namespaceOf(a, shop)
	if err != nil {
		return Plan{}, err
	}
	name, err := label(a, "horizontalpodautoscaler")
	if err != nil {
		return Plan{}, err
	}
	p := Plan{Alert: a.Name(), Target: ns + "/" + name}
	p.Reads = []Read{
		{Section: "autoscaler", Kind: "hpa", Namespace: ns, Name: name, Follow: func(o map[string]any) []Read {
			ref, _ := dig(o, "spec", "scaleTargetRef").(map[string]any)
			target, _ := ref["name"].(string)
			if kind, _ := ref["kind"].(string); kind != "Deployment" || !validName(target) {
				return nil
			}
			return []Read{
				{Section: "deployment", Kind: "deployment", Namespace: ns, Name: target},
				pods(ns, app(target)),
			}
		}},
		nodes(),
	}
	p.Queries = []Query{
		promql("request rate of the service", fmt.Sprintf(`sum(rate(http_requests_total{service=%q, %s}[5m]))`, name, opRoutes)),
		promql("p95 latency of the service", fmt.Sprintf(`histogram_quantile(0.95, sum by (le) (rate(http_request_duration_seconds_bucket{service=%q, %s}[5m])))`, name, opRoutes)),
		promql("CPU used by pod", fmt.Sprintf(`sum by (pod) (rate(container_cpu_usage_seconds_total{namespace=%q, pod=~"%s-.*", container!=""}[5m]))`, ns, name)),
		promql("CPU requested by pod", fmt.Sprintf(`sum by (pod) (kube_pod_container_resource_requests{namespace=%q, pod=~"%s-.*", resource="cpu"})`, ns, name)),
	}
	return p, nil
}

func podDisruptionBudgetBlocked(a alerts.Alert) (Plan, error) {
	ns, err := namespaceOf(a, shop)
	if err != nil {
		return Plan{}, err
	}
	name, err := label(a, "poddisruptionbudget")
	if err != nil {
		return Plan{}, err
	}
	p := Plan{Alert: a.Name(), Target: ns + "/" + name}
	p.Reads = []Read{
		{Section: "budget", Kind: "pdb", Namespace: ns, Name: name, Follow: func(o map[string]any) []Read {
			sel := matchLabels(dig(o, "spec", "selector", "matchLabels"))
			if len(sel) == 0 {
				return nil
			}
			reads := []Read{pods(ns, sel)}
			if sel[appLabel] == "orders" {
				reads = append(reads, postgres())
			}
			return reads
		}},
		events(ns),
	}
	p.Queries = []Query{
		promql("disruptions the budget allows", fmt.Sprintf(`kube_poddisruptionbudget_status_pod_disruptions_allowed{namespace=%q, poddisruptionbudget=%q}`, ns, name)),
		promql("pods that are not ready", fmt.Sprintf(`kube_pod_status_ready{namespace=%q, condition="false"} == 1`, ns)),
	}
	return p, nil
}

func podsPending(a alerts.Alert) (Plan, error) {
	ns, err := namespaceOf(a, shop, data)
	if err != nil {
		return Plan{}, err
	}
	pod, err := label(a, "pod")
	if err != nil {
		return Plan{}, err
	}
	p := Plan{Alert: a.Name(), Target: ns + "/" + pod}
	p.Reads = []Read{
		{Section: "pod", Kind: "pod", Namespace: ns, Name: pod, Follow: func(o map[string]any) []Read {
			var reads []Read
			vols, _ := dig(o, "spec", "volumes").([]any)
			for _, v := range vols {
				claim, _ := dig(v, "persistentVolumeClaim", "claimName").(string)
				if validName(claim) && len(reads) < 4 {
					reads = append(reads, Read{Section: "claim/" + claim, Kind: "pvc", Namespace: ns, Name: claim})
				}
			}
			return reads
		}},
		{Section: "events", Kind: "event", Namespace: ns, Field: map[string]string{"involvedObject.name": pod}},
		nodes(),
	}
	p.Queries = []Query{
		promql("CPU requested per node", `sum by (node) (kube_pod_container_resource_requests{resource="cpu"})`),
		promql("memory requested per node", `sum by (node) (kube_pod_container_resource_requests{resource="memory"})`),
		promql("pods pending in the namespace", fmt.Sprintf(`kube_pod_status_phase{namespace=%q, phase="Pending"} == 1`, ns)),
	}
	p.Notes = []string{"a Pending pod has written no log; requested CPU per node needs every pod in the cluster, which the service may not list, hence the query"}
	return p, nil
}

// --- progressive delivery ---

func rolloutDegraded(a alerts.Alert) (Plan, error) {
	ns, err := namespaceOf(a, shop)
	if err != nil {
		return Plan{}, err
	}
	name, err := label(a, "name")
	if err != nil {
		return Plan{}, err
	}
	p := Plan{Alert: a.Name(), Target: ns + "/" + name}
	p.Reads = []Read{
		{Section: "rollout", Kind: "rollout", Namespace: ns, Name: name, Follow: func(o map[string]any) []Read {
			sel := matchLabels(dig(o, "spec", "selector", "matchLabels"))
			if len(sel) == 0 {
				return nil
			}
			return []Read{pods(ns, sel)}
		}},
		events(ns, name),
	}
	p.Queries = []Query{
		promql("phase of the rollout", fmt.Sprintf(`rollout_info{namespace=%q, name=%q}`, ns, name)),
		promql("reconcile errors of the controller over 10m", fmt.Sprintf(`sum by (name) (increase(rollout_reconcile_error{namespace=%q}[10m]))`, ns)),
		logql("lines of the canary and stable pods", fmt.Sprintf(`{namespace=%q, service_name=%q}`, ns, name)),
	}
	p.Notes = []string{controllerLogNote}
	return p, nil
}

func analysisRunError(a alerts.Alert) (Plan, error) {
	ns, err := namespaceOf(a, shop)
	if err != nil {
		return Plan{}, err
	}
	name, err := label(a, "name")
	if err != nil {
		return Plan{}, err
	}
	p := Plan{Alert: a.Name(), Target: ns + "/" + name}
	p.Reads = []Read{
		{Section: "analysisrun", Kind: "analysisrun", Namespace: ns, Name: name},
		pods(observability, map[string]string{appLabel: "prometheus"}),
		{Section: "prometheus-endpoints", Kind: "endpointslice", Namespace: observability, Selector: map[string]string{sliceLabel: prometheusSvc}},
		controllerPods(),
	}
	p.Queries = []Query{
		promql("phase of each metric of the run", fmt.Sprintf(`analysis_run_metric_phase{namespace=%q, name=%q}`, ns, name)),
		promql("scrape status of Prometheus", fmt.Sprintf(`up{namespace="observability", service=%q}`, prometheusSvc)),
		promql("analysis run reconcile errors over 10m", fmt.Sprintf(`sum by (name) (increase(analysis_run_reconcile_error{namespace=%q}[10m]))`, ns)),
	}
	p.Notes = []string{controllerLogNote}
	return p, nil
}

func rolloutsControllerDown(a alerts.Alert) (Plan, error) {
	p := Plan{Alert: a.Name(), Target: rollouts + "/argo-rollouts"}
	p.Reads = []Read{
		{Section: "deployment", Kind: "deployment", Namespace: rollouts, Name: "argo-rollouts"},
		controllerPods(),
		events(rollouts),
	}
	p.Queries = []Query{
		promql("scrape status of the controller", `up{job="argo-rollouts", namespace="argo-rollouts"}`),
		promql("available pods of the controller", `kube_deployment_status_replicas_available{namespace="argo-rollouts", deployment="argo-rollouts"}`),
	}
	p.Notes = []string{controllerLogNote}
	return p, nil
}

func rolloutsControllerNotReconciling(a alerts.Alert) (Plan, error) {
	p := Plan{Alert: a.Name(), Target: rollouts + "/argo-rollouts"}
	p.Reads = []Read{
		{Section: "rollouts", Kind: "rollout", Namespace: shop},
		controllerPods(),
	}
	p.Queries = []Query{
		promql("rollout reconcile errors by rollout over 10m", `sum by (name) (increase(rollout_reconcile_error{namespace="shop"}[10m]))`),
		promql("analysis run reconcile errors by run over 10m", `sum by (name) (increase(analysis_run_reconcile_error{namespace="shop"}[10m]))`),
	}
	p.Notes = []string{controllerLogNote}
	return p, nil
}

// --- the platform's machinery ---

// The namespaces whose logs Alloy sends to Loki (platform/observability/alloy).
var logged = map[string]bool{shop: true, data: true}

func podCrashLooping(a alerts.Alert) (Plan, error) {
	ns, err := namespaceOf(a, shop, data, observability, rollouts)
	if err != nil {
		return Plan{}, err
	}
	pod, err := label(a, "pod")
	if err != nil {
		return Plan{}, err
	}
	p := Plan{Alert: a.Name(), Target: ns + "/" + pod}
	p.Reads = []Read{
		{Section: "pod", Kind: "pod", Namespace: ns, Name: pod},
		{Section: "events", Kind: "event", Namespace: ns, Field: map[string]string{"involvedObject.name": pod}},
	}
	p.Queries = []Query{
		promql("restarts of the pod over 1h", fmt.Sprintf(`increase(kube_pod_container_status_restarts_total{namespace=%q, pod=%q}[1h])`, ns, pod)),
	}
	if logged[ns] {
		p.Queries = append(p.Queries, logql("lines of the pod, the crashed containers' included", fmt.Sprintf(`{namespace=%q, pod=%q}`, ns, pod)))
	} else {
		p.Notes = []string{"the logs of " + ns + " are not collected into Loki; the crashed container's log is on the node until its next restart: kubectl logs --previous -n " + ns + " " + pod}
	}
	return p, nil
}

// The Argo CD alerts read the named Application. Its operation state is replaced by the next sync, which is why it is worth a snapshot.
type appQuery func(name string) Query

func syncResults(name string) Query {
	return promql("sync results of the Application over 1h", fmt.Sprintf(`sum by (phase) (increase(argocd_app_sync_total{namespace="argocd", name=%q}[1h]))`, name))
}

func appStatus(name string) Query {
	return promql("sync and health status of the Application", fmt.Sprintf(`argocd_app_info{namespace="argocd", name=%q}`, name))
}

func argoApplication(q appQuery) Handler {
	return func(a alerts.Alert) (Plan, error) {
		if _, err := namespaceOf(a, argocd); err != nil {
			return Plan{}, err
		}
		name, err := label(a, "name")
		if err != nil {
			return Plan{}, err
		}
		p := Plan{Alert: a.Name(), Target: argocd + "/" + name}
		p.Reads = []Read{{Section: "application", Kind: "application", Namespace: argocd, Name: name}}
		p.Queries = []Query{q(name)}
		p.Notes = []string{"the result of each resource of the last sync is in the Argo CD UI; the snapshot keeps the operation's phase and message"}
		return p, nil
	}
}

// --- helpers on decoded objects ---

// dig walks nested maps and returns what is at the path, or nil.
func dig(o any, path ...string) any {
	cur := o
	for _, k := range path {
		m, ok := cur.(map[string]any)
		if !ok {
			return nil
		}
		cur = m[k]
	}
	return cur
}

// matchLabels turns a decoded matchLabels into a selector, keeping only valid pairs.
func matchLabels(v any) map[string]string {
	m, ok := v.(map[string]any)
	if !ok {
		return nil
	}
	out := map[string]string{}
	for k, x := range m {
		s, ok := x.(string)
		if ok && validLabelKey(k) && validLabelValue(s) && len(out) < 8 {
			out[k] = s
		}
	}
	return out
}
