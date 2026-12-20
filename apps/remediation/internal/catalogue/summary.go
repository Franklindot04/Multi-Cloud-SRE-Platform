package catalogue

import (
	"sort"
	"strings"
	"time"
)

// Limits on what one summarised object may contribute.
const (
	maxString   = 512
	maxListItem = 16
	maxEvents   = 50
)

// Keep reports whether an object returned for a read belongs in the snapshot, and why not. It is the code side of
// the blast radius: the namespace and labels of the object as the API returned it are checked, not the ones the
// alert claimed.
func (r Read) Keep(o map[string]any, w Window) (bool, string) {
	meta, _ := o["metadata"].(map[string]any)
	ns, _ := meta["namespace"].(string)
	name, _ := meta["name"].(string)
	if Resources[r.Kind].Namespaced && ns != r.Namespace {
		return false, "namespace " + ns + " is not the one asked for"
	}
	if r.Name != "" && name != r.Name {
		return false, "name " + name + " is not the one asked for"
	}
	labels, _ := meta["labels"].(map[string]any)
	for k, v := range r.Selector {
		if got, _ := labels[k].(string); got != v {
			return false, "labels do not match the selector"
		}
	}
	if want, ok := r.Field["involvedObject.name"]; ok {
		if got, _ := dig(o, "involvedObject", "name").(string); got != want {
			return false, "event is for another object"
		}
	}
	if r.NamePrefix != "" && !strings.HasPrefix(name, r.NamePrefix) {
		return false, ""
	}
	if len(r.Involved) > 0 {
		obj, _ := dig(o, "involvedObject", "name").(string)
		match := false
		for _, n := range r.Involved {
			if obj == n || strings.HasPrefix(obj, n+"-") {
				match = true
				break
			}
		}
		if !match {
			return false, ""
		}
	}
	if r.SinceWindow {
		if t := eventTime(o); !t.IsZero() && t.Before(w.From) {
			return false, ""
		}
	}
	return true, ""
}

// SortAndCap orders events newest first and keeps at most maxEvents; other kinds keep the first maxListItem*4.
func (r Read) SortAndCap(items []map[string]any) ([]map[string]any, int) {
	limit := maxListItem * 4
	if r.Kind == "event" {
		sort.SliceStable(items, func(i, j int) bool { return eventTime(items[i]).After(eventTime(items[j])) })
		limit = maxEvents
	}
	if len(items) > limit {
		return items[:limit], len(items) - limit
	}
	return items, 0
}

func eventTime(o map[string]any) time.Time {
	for _, path := range [][]string{{"lastTimestamp"}, {"series", "lastObservedTime"}, {"eventTime"}, {"firstTimestamp"}, {"metadata", "creationTimestamp"}} {
		if s, ok := dig(o, path...).(string); ok && s != "" {
			if t, err := time.Parse(time.RFC3339Nano, s); err == nil {
				return t
			}
		}
	}
	return time.Time{}
}

// Summarise reduces an object to the fields a person reads first. Only the fields named here are copied: never a
// pod spec's environment, a container's command or arguments, an annotation other than the few named, or data.
func Summarise(kind string, o map[string]any) map[string]any {
	out := map[string]any{}
	put := func(key string, v any) {
		if v = clean(v); v != nil {
			out[key] = v
		}
	}
	put("name", dig(o, "metadata", "name"))
	put("namespace", dig(o, "metadata", "namespace"))
	put("created", dig(o, "metadata", "creationTimestamp"))
	switch kind {
	case "pod":
		put("phase", dig(o, "status", "phase"))
		put("node", dig(o, "spec", "nodeName"))
		put("started", dig(o, "status", "startTime"))
		put("owner", owner(o))
		put("conditions", conditions(dig(o, "status", "conditions")))
		put("containers", containerStatuses(dig(o, "status", "containerStatuses")))
		put("init_containers", containerStatuses(dig(o, "status", "initContainerStatuses")))
		put("requests", requests(dig(o, "spec", "containers")))
		put("message", dig(o, "status", "message"))
		put("reason", dig(o, "status", "reason"))
	case "event":
		put("type", dig(o, "type"))
		put("reason", dig(o, "reason"))
		put("message", dig(o, "message"))
		put("object", strings.TrimSuffix(str(dig(o, "involvedObject", "kind"))+"/"+str(dig(o, "involvedObject", "name")), "/"))
		put("count", dig(o, "count"))
		if t := eventTime(o); !t.IsZero() {
			put("last_seen", t.UTC().Format(time.RFC3339))
		}
		delete(out, "created")
		delete(out, "name")
	case "node":
		put("zone", dig(o, "metadata", "labels", "topology.kubernetes.io/zone"))
		put("capacity_type", firstOf(dig(o, "metadata", "labels", "eks.amazonaws.com/capacityType"), dig(o, "metadata", "labels", "karpenter.sh/capacity-type"), dig(o, "metadata", "labels", "cloud.google.com/gke-spot")))
		put("instance_type", dig(o, "metadata", "labels", "node.kubernetes.io/instance-type"))
		put("unschedulable", dig(o, "spec", "unschedulable"))
		put("allocatable", pick(dig(o, "status", "allocatable"), "cpu", "memory", "pods"))
		put("conditions", conditions(dig(o, "status", "conditions")))
		put("taints", taints(dig(o, "spec", "taints")))
	case "deployment", "statefulset", "replicaset":
		put("revision", dig(o, "metadata", "annotations", "deployment.kubernetes.io/revision"))
		put("owner", owner(o))
		put("replicas", dig(o, "spec", "replicas"))
		put("status", pick(dig(o, "status"), "replicas", "readyReplicas", "availableReplicas", "updatedReplicas", "unavailableReplicas", "currentRevision", "updateRevision"))
		put("conditions", conditions(dig(o, "status", "conditions")))
	case "service":
		put("type", dig(o, "spec", "type"))
		put("selector", dig(o, "spec", "selector"))
		put("ports", listOf(dig(o, "spec", "ports"), "name", "port", "targetPort"))
	case "endpointslice":
		put("service", dig(o, "metadata", "labels", sliceLabel))
		put("ports", listOf(dig(o, "ports"), "name", "port"))
		put("endpoints", endpoints(dig(o, "endpoints")))
	case "pvc":
		put("phase", dig(o, "status", "phase"))
		put("storage_class", dig(o, "spec", "storageClassName"))
		put("volume", dig(o, "spec", "volumeName"))
		put("capacity", dig(o, "status", "capacity", "storage"))
		put("selected_node", dig(o, "metadata", "annotations", "volume.kubernetes.io/selected-node"))
		put("conditions", conditions(dig(o, "status", "conditions")))
	case "hpa":
		put("target", pick(dig(o, "spec", "scaleTargetRef"), "kind", "name"))
		put("min_replicas", dig(o, "spec", "minReplicas"))
		put("max_replicas", dig(o, "spec", "maxReplicas"))
		put("status", pick(dig(o, "status"), "currentReplicas", "desiredReplicas", "lastScaleTime"))
		put("current_metrics", dig(o, "status", "currentMetrics"))
		put("conditions", conditions(dig(o, "status", "conditions")))
	case "pdb":
		put("min_available", dig(o, "spec", "minAvailable"))
		put("max_unavailable", dig(o, "spec", "maxUnavailable"))
		put("selector", dig(o, "spec", "selector", "matchLabels"))
		put("status", pick(dig(o, "status"), "currentHealthy", "desiredHealthy", "disruptionsAllowed", "expectedPods"))
		put("conditions", conditions(dig(o, "status", "conditions")))
	case "rollout":
		put("status", pick(dig(o, "status"), "phase", "message", "abort", "currentStepIndex", "currentPodHash", "stableRS", "replicas", "readyReplicas", "availableReplicas", "updatedReplicas"))
		put("pause_conditions", listOf(dig(o, "status", "pauseConditions"), "reason", "startTime"))
		put("conditions", conditions(dig(o, "status", "conditions")))
	case "analysisrun":
		put("status", pick(dig(o, "status"), "phase", "message", "startedAt"))
		put("metrics", metricResults(dig(o, "status", "metricResults")))
	case "application":
		put("sync", pick(dig(o, "status", "sync"), "status", "revision"))
		put("health", pick(dig(o, "status", "health"), "status", "message"))
		put("operation", pick(dig(o, "status", "operationState"), "phase", "message", "startedAt", "finishedAt"))
		put("reconciled", dig(o, "status", "reconciledAt"))
	case "postgrescluster":
		put("status", pick(dig(o, "status"), "phase", "phaseReason", "instances", "readyInstances", "currentPrimary", "targetPrimary", "currentPrimaryTimestamp"))
		put("conditions", conditions(dig(o, "status", "conditions")))
	case "rabbitmqcluster":
		put("conditions", conditions(dig(o, "status", "conditions")))
	case "externalsecret":
		put("refreshed", dig(o, "status", "refreshTime"))
		put("conditions", conditions(dig(o, "status", "conditions")))
	}
	return out
}

func str(v any) string { s, _ := v.(string); return s }

func firstOf(vs ...any) any {
	for _, v := range vs {
		if s, ok := v.(string); ok && s != "" {
			return s
		}
	}
	return nil
}

// clean caps strings and drops empty values.
func clean(v any) any {
	switch x := v.(type) {
	case nil:
		return nil
	case string:
		if x == "" {
			return nil
		}
		if len(x) > maxString {
			return x[:maxString] + "…"
		}
		return x
	case map[string]any:
		if len(x) == 0 {
			return nil
		}
		out := map[string]any{}
		for k, e := range x {
			if c := clean(e); c != nil {
				out[k] = c
			}
		}
		if len(out) == 0 {
			return nil
		}
		return out
	case []any:
		if len(x) == 0 {
			return nil
		}
		if len(x) > maxListItem {
			x = x[:maxListItem]
		}
		out := make([]any, 0, len(x))
		for _, e := range x {
			if c := clean(e); c != nil {
				out = append(out, c)
			}
		}
		return out
	case []map[string]any:
		if len(x) == 0 {
			return nil
		}
		out := make([]any, len(x))
		for i, e := range x {
			out[i] = e
		}
		return clean(out)
	}
	return v
}

func pick(v any, keys ...string) any {
	m, ok := v.(map[string]any)
	if !ok {
		return nil
	}
	out := map[string]any{}
	for _, k := range keys {
		if x, ok := m[k]; ok {
			out[k] = x
		}
	}
	return out
}

func listOf(v any, keys ...string) any {
	l, ok := v.([]any)
	if !ok {
		return nil
	}
	out := []any{}
	for _, e := range l {
		out = append(out, pick(e, keys...))
	}
	return out
}

func conditions(v any) any {
	return listOf(v, "type", "status", "reason", "message", "lastTransitionTime")
}

func taints(v any) any { return listOf(v, "key", "effect") }

func owner(o map[string]any) any {
	refs, _ := dig(o, "metadata", "ownerReferences").([]any)
	if len(refs) == 0 {
		return nil
	}
	return str(dig(refs[0], "kind")) + "/" + str(dig(refs[0], "name"))
}

func containerStatuses(v any) any {
	l, ok := v.([]any)
	if !ok {
		return nil
	}
	out := []any{}
	for _, c := range l {
		e := map[string]any{
			"name":     dig(c, "name"),
			"ready":    dig(c, "ready"),
			"restarts": dig(c, "restartCount"),
			"image":    dig(c, "image"),
		}
		if w := dig(c, "state", "waiting"); w != nil {
			e["waiting"] = pick(w, "reason", "message")
		}
		if r := dig(c, "state", "running"); r != nil {
			e["running_since"] = dig(r, "startedAt")
		}
		if t := dig(c, "state", "terminated"); t != nil {
			e["terminated"] = pick(t, "reason", "exitCode", "finishedAt", "message")
		}
		if t := dig(c, "lastState", "terminated"); t != nil {
			e["last_terminated"] = pick(t, "reason", "exitCode", "finishedAt", "message")
		}
		out = append(out, e)
	}
	return out
}

func requests(v any) any {
	l, ok := v.([]any)
	if !ok {
		return nil
	}
	out := map[string]any{}
	for _, c := range l {
		if name := str(dig(c, "name")); name != "" {
			out[name] = pick(dig(c, "resources", "requests"), "cpu", "memory")
		}
	}
	return out
}

func endpoints(v any) any {
	l, ok := v.([]any)
	if !ok {
		return nil
	}
	ready, notReady := 0, 0
	pods := []any{}
	for _, e := range l {
		r, _ := dig(e, "conditions", "ready").(bool)
		if r {
			ready++
		} else {
			notReady++
		}
		pods = append(pods, map[string]any{"pod": dig(e, "targetRef", "name"), "ready": r})
	}
	return map[string]any{"ready": ready, "not_ready": notReady, "pods": pods}
}

func metricResults(v any) any {
	l, ok := v.([]any)
	if !ok {
		return nil
	}
	out := []any{}
	for _, m := range l {
		e := pick(m, "name", "phase", "message", "count", "successful", "failed", "error", "inconclusive").(map[string]any)
		if ms, ok := dig(m, "measurements").([]any); ok && len(ms) > 0 {
			e["last_measurement"] = pick(ms[len(ms)-1], "phase", "message", "value", "finishedAt")
		}
		out = append(out, e)
	}
	return out
}
