package catalogue

import (
	"fmt"
	"net/url"
	"sort"
	"strings"
)

// Resource is one kind the service may read. The list below is the service's side of the RBAC in ADR-0030: a kind
// that is not here cannot be read, whatever a handler asks for, and the tests check that this list and the ADR's
// ClusterRole name the same kinds.
type Resource struct {
	Group      string
	Version    string
	Plural     string
	Namespaced bool
}

// Resources by the short kind name the handlers and summaries use.
var Resources = map[string]Resource{
	"pod":             {"", "v1", "pods", true},
	"event":           {"", "v1", "events", true},
	"service":         {"", "v1", "services", true},
	"pvc":             {"", "v1", "persistentvolumeclaims", true},
	"node":            {"", "v1", "nodes", false},
	"endpointslice":   {"discovery.k8s.io", "v1", "endpointslices", true},
	"deployment":      {"apps", "v1", "deployments", true},
	"replicaset":      {"apps", "v1", "replicasets", true},
	"statefulset":     {"apps", "v1", "statefulsets", true},
	"hpa":             {"autoscaling", "v2", "horizontalpodautoscalers", true},
	"pdb":             {"policy", "v1", "poddisruptionbudgets", true},
	"rollout":         {"argoproj.io", "v1alpha1", "rollouts", true},
	"analysisrun":     {"argoproj.io", "v1alpha1", "analysisruns", true},
	"application":     {"argoproj.io", "v1alpha1", "applications", true},
	"postgrescluster": {"postgresql.cnpg.io", "v1", "clusters", true},
	"rabbitmqcluster": {"rabbitmq.com", "v1beta1", "rabbitmqclusters", true},
	"externalsecret":  {"external-secrets.io", "v1", "externalsecrets", true},
}

// The blast radius: the namespaces the service reads in. argocd is read for Applications only.
var (
	BlastRadius = map[string]bool{"shop": true, "data": true, "argo-rollouts": true, "observability": true, "argocd": true}
	argocdKinds = map[string]bool{"application": true}
)

// GroupResources returns "group/plural" for every kind, sorted, with "core" for the core group.
func GroupResources() []string {
	var out []string
	for _, r := range Resources {
		g := r.Group
		if g == "" {
			g = "core"
		}
		out = append(out, g+"/"+r.Plural)
	}
	sort.Strings(out)
	return out
}

// Read is one API call of a snapshot.
type Read struct {
	// Section names the part of the snapshot the result goes into.
	Section string
	Kind    string
	// Namespace is empty for a cluster-scoped kind.
	Namespace string
	// Name is set for a GET of one object; empty means a list.
	Name string
	// Selector is the label selector of a list. The objects returned must carry these labels, or they are dropped.
	Selector map[string]string
	// Field is a field selector, such as involvedObject.name=x for events. Checked again on what is returned.
	Field map[string]string
	// NamePrefix keeps only objects whose name starts with it (the apps-* Applications).
	NamePrefix string
	// SinceWindow keeps only events seen inside the snapshot window, newest first.
	SinceWindow bool
	// Involved keeps only events whose object name is one of these, or starts with one of them followed by "-".
	Involved []string
	// Optional means a 404 is expected in some setups (an object that exists in one mode only) and is not an error.
	Optional bool
	// Follow, for a GET, derives further reads from the object it returned.
	Follow func(o map[string]any) []Read `json:"-"`
}

// Check reports why a read is outside what the service may do, or nil. It is applied to every read, including the
// ones a Follow derives from an object, before anything is sent.
func (r Read) Check() error {
	res, ok := Resources[r.Kind]
	if !ok {
		return fmt.Errorf("the kind %q is not one the service may read", r.Kind)
	}
	if res.Namespaced {
		if !BlastRadius[r.Namespace] {
			return fmt.Errorf("the namespace %q is outside the blast radius", r.Namespace)
		}
		if r.Namespace == "argocd" && !argocdKinds[r.Kind] {
			return fmt.Errorf("only Applications are read in argocd, not %s", r.Kind)
		}
		if !validName(r.Namespace) {
			return fmt.Errorf("the namespace %q is not a valid name", r.Namespace)
		}
	} else if r.Namespace != "" {
		return fmt.Errorf("%s is cluster-scoped", r.Kind)
	}
	if r.Name != "" && !validName(r.Name) {
		return fmt.Errorf("the name %q is not a valid name", r.Name)
	}
	for k, v := range r.Selector {
		if !validLabelKey(k) || !validLabelValue(v) {
			return fmt.Errorf("the selector %s=%s is not valid", k, v)
		}
	}
	for k, v := range r.Field {
		if k != "involvedObject.name" || !validName(v) {
			return fmt.Errorf("the field selector %s=%s is not allowed", k, v)
		}
	}
	return nil
}

// Path is the API path of the read.
func (r Read) Path() string {
	res := Resources[r.Kind]
	var b strings.Builder
	if res.Group == "" {
		b.WriteString("/api/" + res.Version)
	} else {
		b.WriteString("/apis/" + res.Group + "/" + res.Version)
	}
	if res.Namespaced {
		b.WriteString("/namespaces/" + r.Namespace)
	}
	b.WriteString("/" + res.Plural)
	if r.Name != "" {
		b.WriteString("/" + r.Name)
	}
	return b.String()
}

// Query is the query string of a list: the label and field selectors, sorted.
func (r Read) Query() url.Values {
	q := url.Values{}
	if s := joinSelector(r.Selector); s != "" {
		q.Set("labelSelector", s)
	}
	if s := joinSelector(r.Field); s != "" {
		q.Set("fieldSelector", s)
	}
	return q
}

// Describe is how the read appears in a record: "GET /api/v1/... ?labelSelector=...".
func (r Read) Describe() string {
	verb := "LIST"
	if r.Name != "" {
		verb = "GET"
	}
	d := verb + " " + r.Path()
	if q := r.Query(); len(q) > 0 {
		d += "?" + q.Encode()
	}
	return d
}

func joinSelector(m map[string]string) string {
	if len(m) == 0 {
		return ""
	}
	keys := make([]string, 0, len(m))
	for k := range m {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	parts := make([]string, len(keys))
	for i, k := range keys {
		parts[i] = k + "=" + m[k]
	}
	return strings.Join(parts, ",")
}
