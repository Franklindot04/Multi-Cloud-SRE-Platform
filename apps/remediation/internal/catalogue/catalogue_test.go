package catalogue

import (
	"encoding/json"
	"errors"
	"os"
	"regexp"
	"sort"
	"strings"
	"testing"
	"time"

	"github.com/Franklindot04/Multi-Cloud-SRE-Platform/apps/remediation/internal/alerts"
)

// Sample labels for each assist alert, as the rules in platform/observability/monitors give them.
var samples = map[string]map[string]string{
	"SLOBurnRatePageFast":              {"slo": "gateway-availability", "service": "gateway", "severity": "page"},
	"SLOBurnRatePageSlow":              {"slo": "gateway-latency", "service": "gateway", "severity": "page"},
	"SLOBurnRateTicketFast":            {"slo": "notifier-delivery", "service": "notifier", "severity": "ticket"},
	"SLOBurnRateTicketSlow":            {"slo": "gateway-availability", "service": "gateway", "severity": "ticket"},
	"ServiceTargetDown":                {"job": "orders", "service": "orders", "namespace": "shop", "pod": "orders-7d9c6b5f4-x2x9q", "severity": "page"},
	"NotifierBrokerDisconnected":       {"job": "notifier", "service": "notifier", "namespace": "shop", "severity": "ticket"},
	"OutboxBacklog":                    {"job": "orders", "service": "orders", "namespace": "shop", "severity": "ticket"},
	"HpaAtMaxReplicas":                 {"namespace": "shop", "horizontalpodautoscaler": "gateway", "severity": "ticket"},
	"PodDisruptionBudgetBlocked":       {"namespace": "shop", "poddisruptionbudget": "orders", "severity": "ticket"},
	"PodsPending":                      {"namespace": "data", "pod": "platform-pg-2", "severity": "ticket"},
	"RolloutDegraded":                  {"namespace": "shop", "name": "gateway", "phase": "Timeout", "severity": "ticket"},
	"AnalysisRunError":                 {"namespace": "shop", "name": "gateway-6d8f9-2-1", "metric": "error-rate", "severity": "ticket"},
	"RolloutsControllerDown":           {"namespace": "argo-rollouts", "severity": "ticket"},
	"RolloutsControllerNotReconciling": {"severity": "ticket"},
	"PodCrashLooping":                  {"namespace": "shop", "pod": "orders-7d9c6b5f4-x2x9q", "container": "orders", "severity": "ticket"},
	"ArgoCDSyncFailed":                 {"namespace": "argocd", "name": "apps-orders-in-cluster", "project": "apps", "severity": "ticket"},
	"ArgoCDApplicationUnhealthy":       {"namespace": "argocd", "name": "observability-stack-in-cluster", "project": "platform-observability", "severity": "ticket"},
}

func alert(name string, labels map[string]string) alerts.Alert {
	l := map[string]string{"alertname": name}
	for k, v := range labels {
		l[k] = v
	}
	return alerts.Alert{Status: "firing", Labels: l, Fingerprint: "abc123", StartsAt: time.Date(2026, 12, 19, 10, 0, 0, 0, time.UTC)}
}

// The catalogue page decides the verdicts; the code must have a handler for exactly the assist alerts and know the
// never alerts, so a verdict changed on the page without the code (or the other way round) fails here.
func TestHandlersMatchTheCataloguePage(t *testing.T) {
	text, err := os.ReadFile("../../../../docs/remediation/catalogue.md")
	if err != nil {
		t.Fatal(err)
	}
	row := regexp.MustCompile("(?m)^\\| `([A-Za-z]+)` \\| [a-z]+ \\| (automate|assist|never) \\|")
	assist, never := map[string]bool{}, map[string]bool{}
	for _, m := range row.FindAllStringSubmatch(string(text), -1) {
		switch m[2] {
		case "assist":
			assist[m[1]] = true
		case "never":
			never[m[1]] = true
		case "automate":
			t.Errorf("%s is automate on the catalogue page; the service has no actions", m[1])
		}
	}
	if len(assist) != 17 || len(never) != 5 {
		t.Fatalf("the summary table should have 17 assist and 5 never alerts, found %d and %d", len(assist), len(never))
	}
	for name := range assist {
		if Assist[name] == nil {
			t.Errorf("%s is assist on the catalogue page but has no handler", name)
		}
	}
	for name := range Assist {
		if !assist[name] {
			t.Errorf("%s has a handler but is not assist on the catalogue page", name)
		}
	}
	for name := range never {
		if !Never[name] {
			t.Errorf("%s is never on the catalogue page but not in Never", name)
		}
	}
	for name := range Never {
		if !never[name] {
			t.Errorf("%s is in Never but not never on the catalogue page", name)
		}
	}
	for name := range samples {
		if Assist[name] == nil {
			t.Errorf("sample for %s, which has no handler", name)
		}
	}
	if len(samples) != len(Assist) {
		t.Errorf("every handler needs a sample here (%d samples, %d handlers)", len(samples), len(Assist))
	}
}

// The kinds the code may read are the kinds the ADR's ClusterRole grants, no more and no fewer.
func TestResourcesMatchTheADR(t *testing.T) {
	text, err := os.ReadFile("../../../../docs/adr/0030-automated-remediation.md")
	if err != nil {
		t.Fatal(err)
	}
	s := string(text)
	start := strings.Index(s, "kind: ClusterRole\n")
	end := strings.Index(s, "kind: ClusterRoleBinding\n")
	if start < 0 || end < start {
		t.Fatal("the ADR has no ClusterRole block")
	}
	block := s[start:end]
	rule := regexp.MustCompile(`apiGroups: \["([^"]*)"\]\n\s+resources: \[([^\]]*)\]\n\s+verbs: \[([^\]]*)\]`)
	var granted []string
	for _, m := range rule.FindAllStringSubmatch(block, -1) {
		if m[3] != `"get", "list"` {
			t.Errorf("the ADR grants %s on %s; the service only gets and lists", m[3], m[2])
		}
		g := m[1]
		if g == "" {
			g = "core"
		}
		for _, r := range regexp.MustCompile(`"([^"]+)"`).FindAllStringSubmatch(m[2], -1) {
			granted = append(granted, g+"/"+r[1])
		}
	}
	sort.Strings(granted)
	if strings.Join(granted, " ") != strings.Join(GroupResources(), " ") {
		t.Errorf("the code reads\n  %v\nthe ADR grants\n  %v", GroupResources(), granted)
	}
}

func TestEveryHandlerBuildsAPlanInsideTheBlastRadius(t *testing.T) {
	for name, labels := range samples {
		p, err := Assist[name](alert(name, labels))
		if err != nil {
			t.Errorf("%s: %v", name, err)
			continue
		}
		if p.Alert != name || p.Target == "" || len(p.Reads) == 0 || len(p.Queries) == 0 {
			t.Errorf("%s: incomplete plan %+v", name, p)
		}
		for _, r := range p.Reads {
			if err := r.Check(); err != nil {
				t.Errorf("%s: %s: %v", name, r.Describe(), err)
			}
		}
		for _, q := range p.Queries {
			if q.Language != "promql" && q.Language != "logql" {
				t.Errorf("%s: query language %s", name, q.Language)
			}
			if q.Language == "logql" && !strings.HasPrefix(q.Expr, "{") {
				t.Errorf("%s: LogQL must start with a stream selector: %s", name, q.Expr)
			}
		}
	}
}

func TestPlansReadWhatTheCatalogueSays(t *testing.T) {
	describe := func(name string) []string {
		p, err := Assist[name](alert(name, samples[name]))
		if err != nil {
			t.Fatal(err)
		}
		var out []string
		for _, r := range p.Reads {
			out = append(out, r.Describe())
		}
		return out
	}
	want := map[string][]string{
		"ServiceTargetDown": {
			"LIST /api/v1/namespaces/shop/pods?labelSelector=app.kubernetes.io%2Fname%3Dorders",
			"LIST /apis/apps/v1/namespaces/shop/replicasets?labelSelector=app.kubernetes.io%2Fname%3Dorders",
			"GET /api/v1/namespaces/shop/services/orders",
			"LIST /apis/discovery.k8s.io/v1/namespaces/shop/endpointslices?labelSelector=kubernetes.io%2Fservice-name%3Dorders",
			"LIST /api/v1/namespaces/shop/events",
		},
		"PodsPending": {
			"GET /api/v1/namespaces/data/pods/platform-pg-2",
			"LIST /api/v1/namespaces/data/events?fieldSelector=involvedObject.name%3Dplatform-pg-2",
			"LIST /api/v1/nodes",
		},
		"RolloutsControllerDown": {
			"GET /apis/apps/v1/namespaces/argo-rollouts/deployments/argo-rollouts",
			"LIST /api/v1/namespaces/argo-rollouts/pods?labelSelector=app.kubernetes.io%2Fname%3Dargo-rollouts",
			"LIST /api/v1/namespaces/argo-rollouts/events",
		},
		"PodCrashLooping": {
			"GET /api/v1/namespaces/shop/pods/orders-7d9c6b5f4-x2x9q",
			"LIST /api/v1/namespaces/shop/events?fieldSelector=involvedObject.name%3Dorders-7d9c6b5f4-x2x9q",
		},
		"ArgoCDSyncFailed": {
			"GET /apis/argoproj.io/v1alpha1/namespaces/argocd/applications/apps-orders-in-cluster",
		},
		"ArgoCDApplicationUnhealthy": {
			"GET /apis/argoproj.io/v1alpha1/namespaces/argocd/applications/observability-stack-in-cluster",
		},
		"NotifierBrokerDisconnected": {
			"LIST /api/v1/namespaces/shop/pods?labelSelector=app.kubernetes.io%2Fname%3Dnotifier",
			"LIST /apis/rabbitmq.com/v1beta1/namespaces/data/rabbitmqclusters",
			"GET /apis/external-secrets.io/v1/namespaces/shop/externalsecrets/rabbitmq-auth",
			"LIST /api/v1/namespaces/shop/events",
		},
	}
	for name, w := range want {
		if got := describe(name); strings.Join(got, "\n") != strings.Join(w, "\n") {
			t.Errorf("%s reads\n  %s\nwant\n  %s", name, strings.Join(got, "\n  "), strings.Join(w, "\n  "))
		}
	}
}

func TestFollowReadsStayInScope(t *testing.T) {
	p, _ := Assist["PodDisruptionBudgetBlocked"](alert("PodDisruptionBudgetBlocked", samples["PodDisruptionBudgetBlocked"]))
	pdb := map[string]any{"spec": map[string]any{"selector": map[string]any{"matchLabels": map[string]any{
		"app.kubernetes.io/name": "orders", "bad key!": "x", "app.kubernetes.io/instance": "orders?watch=1",
	}}}}
	follow := p.Reads[0].Follow(pdb)
	if len(follow) != 2 || follow[0].Selector["app.kubernetes.io/name"] != "orders" || len(follow[0].Selector) != 1 {
		t.Fatalf("follow reads %+v", follow)
	}
	if follow[1].Kind != "postgrescluster" {
		t.Errorf("the orders budget must also read the PostgreSQL Cluster: %+v", follow[1])
	}
	hpa, _ := Assist["HpaAtMaxReplicas"](alert("HpaAtMaxReplicas", samples["HpaAtMaxReplicas"]))
	if r := hpa.Reads[0].Follow(map[string]any{"spec": map[string]any{"scaleTargetRef": map[string]any{"kind": "Deployment", "name": "../../secrets"}}}); r != nil {
		t.Errorf("a target name that is not a valid name was followed: %+v", r)
	}
	pending, _ := Assist["PodsPending"](alert("PodsPending", samples["PodsPending"]))
	pod := map[string]any{"spec": map[string]any{"volumes": []any{
		map[string]any{"persistentVolumeClaim": map[string]any{"claimName": "platform-pg-2"}},
		map[string]any{"secret": map[string]any{"secretName": "platform-pg-app"}},
	}}}
	claims := pending.Reads[0].Follow(pod)
	if len(claims) != 1 || claims[0].Kind != "pvc" || claims[0].Name != "platform-pg-2" {
		t.Errorf("claims %+v", claims)
	}
}

func TestOutOfScopeAlerts(t *testing.T) {
	cases := map[string]map[string]string{
		"SLOBurnRatePageFast":        {"slo": "gateway-availability", "service": "billing"},
		"SLOBurnRatePageSlow":        {"slo": "Gateway Availability\"}", "service": "gateway"},
		"ServiceTargetDown":          {"job": "kube-apiserver", "service": "kube-apiserver"},
		"HpaAtMaxReplicas":           {"namespace": "kube-system", "horizontalpodautoscaler": "coredns"},
		"PodDisruptionBudgetBlocked": {"namespace": "shop", "poddisruptionbudget": "orders/../../secrets"},
		"PodsPending":                {"namespace": "kube-system", "pod": "coredns-1"},
		"RolloutDegraded":            {"namespace": "shop"},
		"AnalysisRunError":           {"namespace": "argocd", "name": "x"},
	}
	for name, labels := range cases {
		_, err := Assist[name](alert(name, labels))
		if !errors.Is(err, ErrOutOfScope) {
			t.Errorf("%s with %v: expected out of scope, got %v", name, labels, err)
		}
	}
}

func TestReadCheck(t *testing.T) {
	bad := map[string]Read{
		"secrets":            {Kind: "secret", Namespace: "shop"},
		"configmaps":         {Kind: "configmap", Namespace: "observability"},
		"outside the radius": {Kind: "pod", Namespace: "kube-system"},
		"argocd pods":        {Kind: "pod", Namespace: "argocd"},
		"namespaced node":    {Kind: "node", Namespace: "shop"},
		"bad name":           {Kind: "pod", Namespace: "shop", Name: "a/b"},
		"bad selector":       {Kind: "pod", Namespace: "shop", Selector: map[string]string{"app": "a,b"}},
		"other field":        {Kind: "event", Namespace: "shop", Field: map[string]string{"type": "Warning"}},
	}
	for name, r := range bad {
		if r.Check() == nil {
			t.Errorf("%s: allowed", name)
		}
	}
	if err := (Read{Kind: "application", Namespace: "argocd"}).Check(); err != nil {
		t.Errorf("Applications in argocd: %v", err)
	}
}

func TestKeepEnforcesWhatWasAsked(t *testing.T) {
	w := NewWindow(time.Date(2026, 12, 19, 10, 0, 0, 0, time.UTC), time.Date(2026, 12, 19, 10, 1, 0, 0, time.UTC))
	r := pods("shop", app("orders"))
	obj := func(ns string, labels map[string]any) map[string]any {
		return map[string]any{"metadata": map[string]any{"name": "x", "namespace": ns, "labels": labels}}
	}
	if ok, _ := r.Keep(obj("shop", map[string]any{"app.kubernetes.io/name": "orders"}), w); !ok {
		t.Error("a matching pod was dropped")
	}
	if ok, why := r.Keep(obj("kube-system", map[string]any{"app.kubernetes.io/name": "orders"}), w); ok || why == "" {
		t.Error("a pod from another namespace was kept")
	}
	if ok, why := r.Keep(obj("shop", map[string]any{"app.kubernetes.io/name": "gateway"}), w); ok || why == "" {
		t.Error("a pod with other labels was kept")
	}
	ev := events("shop", "orders")
	old := map[string]any{"metadata": map[string]any{"namespace": "shop"}, "involvedObject": map[string]any{"name": "orders-abc"}, "lastTimestamp": "2026-12-19T08:00:00Z"}
	recent := map[string]any{"metadata": map[string]any{"namespace": "shop"}, "involvedObject": map[string]any{"name": "orders-abc"}, "lastTimestamp": "2026-12-19T09:55:00Z"}
	other := map[string]any{"metadata": map[string]any{"namespace": "shop"}, "involvedObject": map[string]any{"name": "ordersx"}, "lastTimestamp": "2026-12-19T09:55:00Z"}
	if ok, _ := ev.Keep(old, w); ok {
		t.Error("an event from before the window was kept")
	}
	if ok, _ := ev.Keep(recent, w); !ok {
		t.Error("an event in the window was dropped")
	}
	if ok, _ := ev.Keep(other, w); ok {
		t.Error("an event of another object was kept")
	}
}

func TestSummaryCopiesNoSpecData(t *testing.T) {
	pod := map[string]any{
		"metadata": map[string]any{"name": "orders-1", "namespace": "shop", "annotations": map[string]any{"secret-note": "do-not-copy"}},
		"spec": map[string]any{"nodeName": "node-a", "containers": []any{map[string]any{
			"name": "orders", "env": []any{map[string]any{"name": "DB_PASSWORD", "value": "hunter2"}},
			"args":      []any{"--token=abc"},
			"resources": map[string]any{"requests": map[string]any{"cpu": "100m", "memory": "128Mi"}},
		}}},
		"status": map[string]any{"phase": "Running", "containerStatuses": []any{map[string]any{
			"name": "orders", "ready": false, "restartCount": 3.0,
			"lastState": map[string]any{"terminated": map[string]any{"reason": "OOMKilled", "exitCode": 137.0}},
		}}},
	}
	b, _ := json.Marshal(Summarise("pod", pod))
	s := string(b)
	for _, banned := range []string{"hunter2", "DB_PASSWORD", "--token", "do-not-copy"} {
		if strings.Contains(s, banned) {
			t.Errorf("the summary copied %q: %s", banned, s)
		}
	}
	for _, want := range []string{"OOMKilled", `"restarts":3`, `"cpu":"100m"`, "node-a"} {
		if !strings.Contains(s, want) {
			t.Errorf("the summary lacks %q: %s", want, s)
		}
	}
	long := strings.Repeat("x", 5000)
	ev := Summarise("event", map[string]any{"message": long, "reason": "BackOff"})
	if m := ev["message"].(string); len(m) > maxString+4 {
		t.Errorf("an event message of %d bytes was kept whole", len(m))
	}
}

func TestSortAndCapEvents(t *testing.T) {
	var items []map[string]any
	for i := 0; i < maxEvents+10; i++ {
		items = append(items, map[string]any{"lastTimestamp": time.Date(2026, 12, 19, 9, 0, i, 0, time.UTC).Format(time.RFC3339)})
	}
	kept, dropped := events("shop").SortAndCap(items)
	if len(kept) != maxEvents || dropped != 10 {
		t.Fatalf("kept %d dropped %d", len(kept), dropped)
	}
	if kept[0]["lastTimestamp"] != time.Date(2026, 12, 19, 9, 0, maxEvents+9, 0, time.UTC).Format(time.RFC3339) {
		t.Errorf("events are not newest first: %v", kept[0])
	}
}

func TestWindow(t *testing.T) {
	start := time.Date(2026, 12, 19, 10, 0, 0, 0, time.UTC)
	w := NewWindow(start, start.Add(time.Minute))
	if !w.From.Equal(start.Add(-15*time.Minute)) || !w.To.Equal(start.Add(16*time.Minute)) {
		t.Errorf("window %+v", w)
	}
	future := NewWindow(start.Add(time.Hour), start)
	if future.To.Before(future.From) {
		t.Errorf("a start in the future gave an empty window %+v", future)
	}
}

// A crash loop outside the blast radius, or an Argo CD alert whose labels point elsewhere, is refused, not read.
func TestPlatformAlertsStayInScope(t *testing.T) {
	refused := []alerts.Alert{
		alert("PodCrashLooping", map[string]string{"namespace": "kyverno", "pod": "kyverno-admission-controller-0", "severity": "ticket"}),
		alert("PodCrashLooping", map[string]string{"namespace": "argocd", "pod": "argocd-server-1", "severity": "ticket"}),
		alert("PodCrashLooping", map[string]string{"namespace": "shop", "severity": "ticket"}),
		alert("ArgoCDSyncFailed", map[string]string{"namespace": "shop", "name": "apps-orders-in-cluster", "severity": "ticket"}),
		alert("ArgoCDApplicationUnhealthy", map[string]string{"namespace": "argocd", "name": "../secrets", "severity": "ticket"}),
	}
	for _, a := range refused {
		if _, err := Assist[a.Name()](a); !errors.Is(err, ErrOutOfScope) {
			t.Errorf("%s %v: got %v, want out of scope", a.Name(), a.Labels, err)
		}
	}
	p, err := Assist["PodCrashLooping"](alert("PodCrashLooping", map[string]string{"namespace": "observability", "pod": "loki-0", "severity": "ticket"}))
	if err != nil {
		t.Fatal(err)
	}
	for _, q := range p.Queries {
		if q.Language == "logql" {
			t.Errorf("observability's logs are not in Loki, yet a LogQL query was recorded: %s", q.Expr)
		}
	}
	if len(p.Notes) != 1 || !strings.Contains(p.Notes[0], "kubectl logs --previous -n observability loki-0") {
		t.Errorf("the note should say where the log is: %v", p.Notes)
	}
}
