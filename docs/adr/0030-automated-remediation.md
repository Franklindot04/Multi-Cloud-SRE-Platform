# ADR-0030: Automated remediation

- Status: Accepted
- Date: 2026-12-19

## Context

The platform has 22 alert rules (four burn-rate alerts for each of three objectives, three for what the objectives cannot see, four for scaling and capacity, seven for progressive delivery, four for the platform's machinery: crash loops, Argo CD and Alertmanager), each with a severity and a runbook section ([ADR-0023](0023-slos-and-alerting.md), [ADR-0026](0026-resilience-and-autoscaling.md), [ADR-0028](0028-progressive-delivery.md)). Alertmanager routes them to three receivers, `page`, `ticket` and `default`, which are empty: nothing leaves the cluster and nobody is told. The question here is whether some of those alerts should be acted on automatically, and if so how, with what rights and what limits.

The [remediation catalogue](../remediation/catalogue.md) goes through every alert and gives a verdict; this ADR draws the conclusion and records the design. The service it decides on is built in [`apps/remediation`](../../apps/remediation) and deployed by [`platform/observability/remediation`](../../platform/observability/remediation); [as built](#as-built) at the end says how.

What the platform already is decides a lot:

- **Most of the recovery is already automatic.** Kubelet restarts, readiness, ReplicaSets, the autoscaler, the disruption budgets, priority classes, CloudNativePG failover, the notifier's reconnect loop, the outbox relay's retries and the canary abort. The catalogue lists them, and lists them first.
- **Argo CD self-heals every Application.** A change to a managed object is put back within seconds. The chaos framework found this the hard way ([ADR-0029](0029-chaos-experiments.md)): a scale-to-zero is undone before it proves anything, and the only way around it, the `argocd.argoproj.io/skip-reconcile` annotation, stops all processing of the Application, including the deletion finalizer, which is why the teardown scripts now remove it. A remediation that changes a managed object has the same problem, and pausing Argo CD to make it stick is worse than the problem.
- **The security model is restrictive on purpose.** `restricted` Pod Security in the platform namespaces, Kyverno in Audit on `shop`, default-deny network policies with an allow rule per flow, AppProjects with short allowlists of kinds and destinations. Anything that acts on the cluster needs rights, and rights are the thing being protected.
- **The cluster is a small Spot-backed dev cluster** created per session, tight on CPU when a node is lost ([resilience runbook](../runbooks/resilience.md#capacity)).
- **Nobody is paged.** An alert sits in Alertmanager until someone looks. Part of the evidence a person needs is often gone by then: the events, which expire after an hour by default, and the state of a pod that has since been replaced. The logs are not: Alloy sends the lines of the `shop` and `data` pods to Loki as they are written, a crashed container's included, and Loki keeps them for 48 hours (`retention_period` in [`platform/observability/loki/values.yaml`](../../platform/observability/loki/values.yaml)).

## Decision

### The result of the catalogue

**No alert qualifies for an automatic action today.** Seventeen alerts are **assist** (collect a snapshot, a person decides) and five are **never** (`PostgresInstancesNotReady`, `RolloutAborted`, `RolloutPausedTooLong`, `AnalysisRunFailed`, `AlertmanagerNotificationsFailing`: the recovery is owned by something else, the state is kept in the cluster anyway, and the obvious actions would fight the owner or hide the evidence). The catalogue gives the reason for each.

The test for an automatic action was that it is safe, narrow, reversible and right for every likely cause of its alert. Several actions are safe and narrow in themselves (deleting an orders pod, deleting the notifier pod), and every one of them is right for one cause of its alert and pointless or harmful for the others, and the alert does not say which cause it is. On the page alerts the cause is by definition not yet known. That is the honest outcome and this ADR does not invent an action to have one.

### What is built

A small remediation service in the `observability` namespace that receives the assist alerts from Alertmanager by webhook and, for each, collects a read-only snapshot of what the runbook tells a person to look at first, and records it with every decision it makes. It has **no write rights of any kind**. It is the frame that an automatic action would need, with its guardrails, built and run first with nothing dangerous in it.

- **Why collect anything.** Because nobody is paged, the time between an alert and a person looking at it is hours, and the cluster's own record of the moment is lost in that time: events expire, a Pending pod is replaced, a transient Prometheus outage that aborted a canary is over. A snapshot at the moment the alert fires keeps it. The logs need no keeping by this service; they are in Loki already.
- **What a snapshot holds.** What the Kubernetes API says at that moment (a summary of each object's status and the events), and ready-to-use queries: the PromQL a person would run, and the LogQL for the pods involved with the time window around the alert. The service reads neither Prometheus nor Loki, does not get `pods/log` and copies no log line. Never a Secret, never a ConfigMap's content, never a pod spec's environment. The catalogue lists what each alert's snapshot holds.
- **Where it goes.** Structured JSON lines on the service's standard output: one decision record for every alert it is sent, and the snapshot itself as further lines. Every line carries the same stable fields, `record` (`decision` or `snapshot`), `snapshot_id` and `alert_fingerprint`, so one alert's records are found with one LogQL query in Grafana. Alloy ships them to Loki like any other pod's lines (its configuration gains this one pod, by label, in `observability`), so the service needs no write right and no sink of its own. Loki keeps them for 48 hours. **Size limits** keep one alert from flooding Loki: a line is at most 8 KiB (below the 16 KiB at which the container runtime splits a line) and a snapshot at most 64 KiB; what does not fit is cut, and the cut is recorded. The service also exposes counters of its decisions for Prometheus. There is no other sink: where pages and tickets go is not decided here (see [alert routing](#alert-routing)).
- **Why a service of our own and not a tool.** See [the comparison](#how-remediation-could-run) and [alternatives](#alternatives-considered). In short: it needs only read rights on a short list of kinds, no CRDs, no controller, no external sink, and it fits the restricted level and the existing network policy pattern without an exemption.

### The closest candidate

`NotifierBrokerDisconnected` is the one alert where an automatic action nearly qualifies: delete the notifier pod once, when the broker has been healthy for some minutes and the notifier is still disconnected. The notifier reads its broker password once at start, so after a credential change it keeps failing until it is restarted. It fails the test on two counts. The notifier keeps its duplicate detection and its list of notifications in memory, so a restart is not reversible: the list is lost and a redelivered event is recorded twice. And with the broker healthy, a wrong password in the Secret and a network policy are causes a restart does not fix.

It would become an **automate** candidate, in a new ADR, when all of these are true:

1. The notifier's state is outside the pod (the future work of [ADR-0026](0026-resilience-and-autoscaling.md)), or it rereads its password file on each reconnect, which removes the reason to restart at all.
2. A game day has shown, with the chaos runner, that the alert fires, the snapshot is right, and the restart clears it.
3. The service has run with the guardrails below for at least one apply session, and its records of what it would have done (in dry-run) match what a person did.

The same three conditions, with the alert's own facts, apply to any other alert that is proposed for **automate**.

### Scope

| Alert | In the route | What the service does |
| --- | --- | --- |
| The four `SLOBurnRate*` alerts (all three objectives) | yes | snapshot |
| `ServiceTargetDown`, `NotifierBrokerDisconnected`, `OutboxBacklog` | yes | snapshot |
| `HpaAtMaxReplicas`, `PodDisruptionBudgetBlocked`, `PodsPending` | yes | snapshot |
| `RolloutDegraded`, `AnalysisRunError`, `RolloutsControllerDown`, `RolloutsControllerNotReconciling` | yes | snapshot |
| `PodCrashLooping`, `ArgoCDSyncFailed`, `ArgoCDApplicationUnhealthy` | yes | snapshot |
| `PostgresInstancesNotReady`, `RolloutAborted`, `RolloutPausedTooLong`, `AnalysisRunFailed`, `AlertmanagerNotificationsFailing` | no | nothing |
| Any alert not listed above | no | nothing; if one reaches the service anyway, it records "not in the catalogue" and does nothing |

### The guardrails

Every one of these applies to the snapshots now and is a precondition for any action later. A future action that cannot meet one of them is not added.

- **A dry-run mode, which is the default.** The mode is a value in Git: `off`, `dry-run` or `active`. In `dry-run` the service decides and records what it would do (for a snapshot, which reads it would make; for an action, the exact API call) and does nothing else. The first deployment is `dry-run`, so the route and the records can be checked before the service reads anything.
- **A rate limit and a cooldown, per alert and per target.** One snapshot per alert fingerprint per firing episode; Alertmanager's repeats of the same alert are recorded as "already done". At most one snapshot per alert name and target (namespace and workload) in 30 minutes, whatever the fingerprint. A global limit on snapshots per minute and per hour, so an alert storm cannot turn into an API storm. Every read uses a page size and its own timeout, and a snapshot as a whole has a time budget: a read that would start after the budget is spent is skipped and recorded as such. A dropped or skipped alert is recorded with the reason.
- **A global kill switch that does not depend on Argo CD.** The service stops doing anything but recording when a ConfigMap named `remediation-stop` exists in `observability`:

  ```bash
  kubectl --context <CTX> -n observability create configmap remediation-stop
  ```

  It is read on every webhook request, and again before each snapshot starts. If it cannot be read (an error other than "not found"), the service stops too: it fails closed. When it stops, it records the skip for each alert and does nothing else. The ConfigMap is not in Git, so Argo CD does not remove it; the `platform-observability` AppProject warns about orphaned resources, which makes a stopped service visible in the Argo CD UI. Scaling the Deployment to zero is not a kill switch: self-heal puts the replicas back within seconds. The slow, reviewed way is the mode `off` in Git.
- **A blast radius, as in the chaos experiments.** The service reads only the kinds its role lists and only in `shop`, `data`, `argo-rollouts`, `observability` and (Applications only) `argocd`. That is enforced twice: by RBAC, and in code against the namespace and labels of every object the API returns, not the ones the alert claimed. An alert whose labels point outside it is recorded as refused.
- **An audit record of every decision,** including the decisions not to act: received, done, skipped by cooldown, skipped by rate limit, stopped by the kill switch, dry-run, refused as out of scope, not in the catalogue, failed. Each record has the time, the mode, the alert name, fingerprint and labels, the decision and its reason, what was read and how long it took. A resolved notification is recorded too, with how long the alert lasted.
- **Stop when the alert does not clear.** For a snapshot this means one per episode and no more. For an action it means one attempt per episode, a verification window after it, and, if the alert is still firing at the end of the window, a record that it did not clear and no second attempt: the alert stays with its person. Three such records in a day put the service into `dry-run` by itself until a person changes the mode in Git.
- **Every action survives self-heal or is not added.** An action may only change what Argo CD does not manage (see [the table below](#what-survives-argo-cd-self-heal)). An action on a workload that a budget protects uses the eviction API, not a delete.
- **Durable cooldown for actions.** The snapshots keep their cooldown in memory, which is acceptable because a lost cooldown costs one duplicate snapshot (Alertmanager has no volume here, so it resends what is firing after a restart, and so does a restarted service). An action needs its last-acted time somewhere that survives a restart of either, before it is added.

### The RBAC

The service account, written out exactly. Read only, `get` and `list` only, no `watch`.

```yaml
apiVersion: v1
kind: ServiceAccount
metadata:
  name: remediation
  namespace: observability
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: remediation-read
rules:
  - apiGroups: [""]
    resources: ["pods", "events", "services", "persistentvolumeclaims", "nodes"]
    verbs: ["get", "list"]
  - apiGroups: ["discovery.k8s.io"]
    resources: ["endpointslices"]
    verbs: ["get", "list"]
  - apiGroups: ["apps"]
    resources: ["deployments", "replicasets", "statefulsets"]
    verbs: ["get", "list"]
  - apiGroups: ["autoscaling"]
    resources: ["horizontalpodautoscalers"]
    verbs: ["get", "list"]
  - apiGroups: ["policy"]
    resources: ["poddisruptionbudgets"]
    verbs: ["get", "list"]
  - apiGroups: ["argoproj.io"]
    resources: ["rollouts", "analysisruns", "applications"]
    verbs: ["get", "list"]
  - apiGroups: ["postgresql.cnpg.io"]
    resources: ["clusters"]
    verbs: ["get", "list"]
  - apiGroups: ["rabbitmq.com"]
    resources: ["rabbitmqclusters"]
    verbs: ["get", "list"]
  - apiGroups: ["external-secrets.io"]
    resources: ["externalsecrets"]
    verbs: ["get", "list"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: remediation-read
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: remediation-read
subjects:
  - kind: ServiceAccount
    name: remediation
    namespace: observability
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: remediation-kill-switch
  namespace: observability
rules:
  - apiGroups: [""]
    resources: ["configmaps"]
    resourceNames: ["remediation-stop"]
    verbs: ["get"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: remediation-kill-switch
  namespace: observability
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: Role
  name: remediation-kill-switch
subjects:
  - kind: ServiceAccount
    name: remediation
    namespace: observability
```

- **Not granted, on purpose:** `secrets` (a `get` on a Secret returns its data, so even its age is not read), any other `configmaps`, `pods/log` (the logs are in Loki; a snapshot records the LogQL for them instead), `pods/exec`, `pods/portforward`, `pods/eviction`, every write verb, and `watch`.
- **A ClusterRole with a ClusterRoleBinding, not Roles in each namespace.** Nodes are cluster-scoped and need a ClusterRole anyway. Roles in `shop`, `data`, `argo-rollouts` and `argocd` would need those namespaces as destinations of the `platform-observability` AppProject, which would let that project deploy any of its kinds, Secrets and Deployments included, into them. Cluster-wide `get` and `list` on these kinds is the smaller widening, and it is what Prometheus, kube-state-metrics and Alloy already hold for pods. The namespace limit is enforced in code (the blast radius above). The cost is that the service could read pod specs in any namespace; the platform's charts keep credentials out of environment values (they use files and `secretKeyRef`), and charts from elsewhere were not all checked.
- **The AppProject needs no change.** `platform-observability` already allows ClusterRole, ClusterRoleBinding, Role, RoleBinding, ServiceAccount, Deployment, Service, ConfigMap and NetworkPolicy in `observability`.
- **The token.** The service calls the API, so its pod mounts the projected service account token, which the kubelet rotates. It is the second workload in `observability` after Prometheus and its stack to do so, and it is listed in `apiAccess` of the network policies for the API flow.

### Pod Security, Kyverno and the network policies

- **Pod Security.** `observability` enforces `restricted`. The service runs as a non-root numeric user, with a read-only root filesystem, no privilege escalation, all capabilities dropped and `RuntimeDefault` seccomp, like everything else there. Nothing about it needs more.
- **Kyverno.** The policies select `shop` only, so they do not apply. The image still comes from the platform's registry, pinned by digest and signed by the images workflow ([ADR-0019](0019-image-supply-chain.md)), so it would pass them if they did.
- **Network policies,** as flows in `platform/observability/network-policies`. Ingress: from Alertmanager on the webhook port 8080 only (through the Service, so with the Service range, `service: true`), and from Prometheus on the metrics port 8081 only. Egress: DNS from the baseline, and the API server (`apiAccess`, TCP 443 to the Service range). **Nothing else**: not Prometheus, not Loki, nothing out of the cluster. Each flow has an allowed case in the flow matrix, and the flows that must stay closed have denied cases.

### What survives Argo CD self-heal

Every Application of the platform self-heals. The default self-heal timeout is 5 seconds, and the reconciliation interval is 120 seconds with up to 60 seconds of jitter (Argo CD's automated sync documentation). The default diff strategy is the legacy three-way diff of live state, desired state and the last-applied annotation; server-side diff is stable since v3.1.0 and opt-in, and this platform does not turn it on.

| Action | Survives | Why |
| --- | --- | --- |
| Delete or evict a pod owned by a ReplicaSet or StatefulSet | yes | Pods are not in Git; the controller makes a new one from the template |
| Delete a ReplicaSet or an AnalysisRun | yes, but | Not in Git. The ReplicaSet is recreated by its owner; deleting an AnalysisRun hides a failed canary (`never` in the catalogue) |
| Create an object that is not in Git (the kill-switch ConfigMap) | yes | Argo CD does not delete what it does not track; the AppProject shows it as an orphan warning |
| Change `replicas` where Git sets it (payments, the notifier, the controllers) | no | Reverted within the self-heal timeout, as the chaos framework found for scale-to-zero |
| Change `replicas` of the gateway or orders in the data profile | no | Git sets no `replicas` there, but the autoscaler sets it back |
| Change an autoscaler's limits, a budget, resources, an environment variable or the image | no | All are in Git and reverted |
| Add an annotation to a pod template (`kubectl rollout restart`) | not used | It restarts every pod of the workload, and for the gateway it starts a canary with an analysis. Whether the legacy diff then reports the workload out of sync, for a field that is in neither Git nor the last-applied annotation, the documentation does not say, and the Applications that sync server-side have no last-applied annotation at all. Treated as not surviving |
| Promote, abort or retry a Rollout | not used | Release decisions; the canary design leaves them to a person |
| Annotate an Application with `skip-reconcile` | not used, ever | It stops self-heal and the processing of the deletion finalizer; the teardown has to remove it |
| Anything on the PostgreSQL Cluster | not used, ever | The operator owns it; its spec is in Git |

So the only actions that would survive are the ones on objects Argo CD does not manage, which in practice means deleting or evicting a pod. That is also the only action the runbooks ever ask a person to take by hand, and the catalogue shows why even that is not automatic yet.

### Alert routing

The service needs Alertmanager to send it the assist alerts. The minimum change, and nothing more. It is in its own values file of the stack (`values-remediation-true.yaml`), chosen by the same cluster label that deploys the service, so a cluster without the service has no route to it:

```yaml
route:
  routes:
    # First, so that it sees every alert; continue: true sends each alert on to the routes below, which are unchanged.
    - matchers:
        - alertname =~ "SLOBurnRate(PageFast|PageSlow|TicketFast|TicketSlow)|ServiceTargetDown|NotifierBrokerDisconnected|OutboxBacklog|HpaAtMaxReplicas|PodDisruptionBudgetBlocked|PodsPending|RolloutDegraded|AnalysisRunError|RolloutsControllerDown|RolloutsControllerNotReconciling|PodCrashLooping|ArgoCDSyncFailed|ArgoCDApplicationUnhealthy"
      receiver: remediation
      group_by: ["..."]
      group_wait: 30s
      group_interval: 5m
      repeat_interval: 24h
      continue: true
    # the existing page and ticket routes follow, as they are
receivers:
  - name: remediation
    webhook_configs:
      - url: http://remediation.observability.svc.cluster.local:8080/v1/alerts
        send_resolved: true
        max_alerts: 0
        timeout: 10s
```

- **The alerts are listed by name.** Alertmanager anchors a regular expression matcher at both ends, so `ServiceTargetDown` matches that alert only. A new alert does not reach the service until it has a catalogue entry and is added here.
- **`continue: true`** sends each alert on to the next matching sibling, so the `page` and `ticket` routes see exactly what they see today. `group_by: ["..."]` gives every alert its own notification, so the per-target cooldown sees one target at a time. `send_resolved` lets the service record how long the alert lasted. The `timeout` has no effect above `group_interval`, which it is well below.
- **Inhibited alerts are not sent,** to this receiver or any other. A burn-rate alert hidden by `ServiceTargetDown` gets no snapshot; the `ServiceTargetDown` snapshot covers it.
- **The address is not a secret.** It is a cluster-internal Service name with no token in it, so it can be in Git, unlike the external receivers ADR-0023 describes. The service is reached only from the Alertmanager pod (the network policy) and accepts nothing but the webhook payload (version 4). The `alertmanager` contract check, which failed on any receiver that is not empty, allows exactly one receiver named `remediation` with exactly one webhook whose URL is that Service in `observability`, with no `http_config` credentials, and still fails on everything else. The routing tests (`amtool config routes test`) have a case for each routed alert, showing it reaches `remediation` and its old receiver, and a case for each `never` alert, showing it does not reach `remediation`.

**What this does not decide.** Where pages and tickets go to people: the `page`, `ticket` and `default` receivers stay empty, and a chat channel, an on-call tool and a dead man's switch remain the separate decision that ADR-0023 lists under what it does not cover. The remediation receiver is not a notification channel and must not become the way people are told.

### Deliberately manual

- **Every action on the release.** Promote, abort, retry and roll back are decisions about a change in Git. The canary already stops a bad release by itself; deciding to ship it again is a person's call.
- **Every action on the data layer.** CloudNativePG and the RabbitMQ operator own their clusters. A wrong delete there loses data.
- **Every change in Git.** A bigger autoscaler maximum, a lower request, a changed objective. These are decisions with a cost, reviewed in a pull request, and a tool that opens the pull request would hold write access to the repository that Argo CD deploys from.
- **Restarting a pod.** The one action that would survive self-heal, and the one the runbooks ask for, is left to a person until an alert meets the conditions in [the closest candidate](#the-closest-candidate).
- **Silencing.** A tool that silences alerts it has handled would hide the signal it exists to help with.

## How remediation could run

Versions read on 2026-12-19: Alertmanager 0.35.1 (released 2026-11-24; the platform runs v0.34.2 from its pinned chart), Argo Events v1.9.14 (released 2026-12-14), Argo Workflows v4.1.8 (released 2026-12-18), Robusta 0.56.0 (marked latest; released 30 November). Argo CD's documentation was read at its stable version for the self-heal and diff behaviour; the platform runs v3.5.6.

### An Alertmanager webhook to a small service of our own (chosen, read-only)

- **Privileges:** exactly what is written above: read on a short list of kinds, one named ConfigMap. An action later adds one verb on one resource, in its own ADR.
- **Restricted, Kyverno, network policies:** fits all three without an exemption (above).
- **Self-heal:** reads change nothing. A future action is limited to what survives (the table).
- **Audit trail:** one record per decision, including not acting, into Loki through the existing log pipeline, plus counters.
- **Dry-run:** the default mode.
- **Rate limiting:** in the service: per fingerprint, per target, global.
- **Failure modes:** if the service is down, Alertmanager's webhook fails and is retried until the next group interval, and Alertmanager counts it in `alertmanager_notifications_failed_total` by integration. The other routes are unaffected (`continue: true`). Nothing alerts on that counter today, because Alertmanager's own alerts are default rules and those are off ([ADR-0023](0023-slos-and-alerting.md)); the next part adds one ticket rule for it. If the service is slow, it answers the webhook at once and works from a bounded queue, recording what it drops. A loop is not possible with reads; the guardrails exist for when it would be.
- **Cost:** one small pod, sized like Alertmanager's (10m CPU and 32Mi requested there), to be measured; one more image through the existing build, scan and signing pipeline ([ADR-0017](0017-ci-pipeline-and-image-publishing.md), [ADR-0019](0019-image-supply-chain.md)); code of our own to maintain.
- **Testing offline:** unit tests against a fake API server, in the way of `scripts/chaos-tests.sh`: the kill switch present, absent and unreadable; each cooldown and limit; an alert outside the blast radius; an object returned with labels that do not match; an unknown alert; dry-run reading nothing; a resolved notification; Alertmanager's resend after a restart. The chart through the existing checks (render, `restricted`, kubeconform, the AppProject fit, the network policy contract and flow matrix). The routing through `amtool check-config` and `amtool config routes test`. Payloads posted to an Alertmanager started from the image the stack deploys, as ADR-0023 did for the inhibitions.
- **Testing on a cluster, later, with the chaos runner:** `rollouts-controller-down` fires `RolloutsControllerDown`, so its result should show one snapshot record for it, with the pod's state, and nothing changed; `gateway-pod-kill` must fire nothing, so the service must record nothing; `postgres-primary-failover` may fire `PostgresInstancesNotReady`, which must not reach the service. And the kill switch, created during a run, must stop the next decision.

### Argo Events with Argo Workflows

- **Privileges:** two controllers with cluster-wide rights over their own CRDs and the pods they make; an EventBus (a NATS JetStream StatefulSet; the default image moved to NATS 2.14.4 in v1.9.12); an EventSource pod that receives the webhook; a Sensor pod whose account may create Workflows; and a Workflow pod per step whose account holds whatever the action needs (the v4.1.8 install gives workflow pods no permissions, so each would be granted explicitly).
- **Restricted, Kyverno, network policies:** each of the five kinds of pod needs its settings checked against `restricted` and its own flows (Alertmanager to the EventSource, the EventSource and the Sensor to the bus, the Sensor to the API, the controllers to the API, the workflow pods to the API). New CRDs and a new namespace widen an AppProject. Not checked against the charts here.
- **Self-heal:** the same limits as any other actor; nothing about it helps.
- **Audit trail:** the Workflow objects and their logs, which are good, and which are garbage-collected.
- **Dry-run:** not built in; it would be a parameter of each workflow.
- **Rate limiting:** Sensor rate limits and workflow concurrency limits exist; cooldown per target would still be our own logic.
- **Failure modes:** more parts to fail (bus, sensor, controller), and a single-replica JetStream without persistence loses events on a restart, which the v1.9.12 release notes name as a known issue to handle.
- **Cost:** the largest in this comparison, on a cluster that is short of CPU.
- **Testing:** the workflows can be linted offline; the event path needs a cluster.

Not chosen: a workflow engine is for many multi-step actions. The catalogue has none.

### Robusta (runner-up)

- **Privileges:** since 0.56.0 the runner is read-only by default: its ClusterRole grants `get`, `list` and `watch`, cluster-wide. Write rights (pod delete, pod eviction, node patch, job delete) are opt-in flags that its documentation calls deprecated and recommends not enabling. Narrowing the reads to our kinds means `runner.overrideClusterRoles`, which replaces the built-in rules wholesale and so has to be re-checked at every upgrade.
- **Restricted, Kyverno, network policies:** its pods need their settings checked against `restricted` (not done here) and flows of their own; it reaches out to its sinks.
- **Self-heal:** same limits; its remediation playbooks would meet the same reverts.
- **Audit trail and dry-run:** its enrichments are what this ADR wants, out of the box, and they are delivered to a sink: a chat tool or its own hosted UI, which means a credential in the cluster and egress out of it.
- **Rate limiting:** its own, per playbook.
- **Failure modes:** a larger runtime with many playbooks, most of which we would not use.
- **Cost:** heavier than a small service; not measured here.
- **Testing:** its playbooks can be configured in Git; checking what a snapshot holds needs it running.

### Kubernetes-native means only

Probes, restarts, the autoscaler, the budgets, priority classes and the operators. **This is already most of the remediation**, and the catalogue's verdicts lean on it. It needs no new rights, fits every policy because it is the platform, survives self-heal because it is in Git, and its audit trail is the events, which expire. It collects nothing for a person, which is the gap that matters here. Nothing new is needed from it; the next tuning (a crash-loop rule, two controller replicas) is ordinary work, not remediation.

### Remediation through Git

A tool that opens a pull request, which Argo CD applies once merged. **Everything it does survives self-heal by construction,** has a perfect audit trail (the pull request and its review), and a dry-run is a draft. But it needs a credential in the cluster that can push to the repository Argo CD deploys from, which is cluster-wide write access by another name, and egress to the forge; and a person reviews every change, so it is an assist with more machinery and more risk. The one alert it would fit, `HpaAtMaxReplicas`, is better served by a snapshot that shows whether the load is real. Not chosen.

### Doing nothing automatic beyond diagnostics

**This is the scope chosen,** delivered by the first mechanism. The alternative way to do it, a script on the engineer's machine like the chaos runner, has no standing presence and no rights of its own, and it misses the point: it runs when someone looks, which is when the evidence is gone.

### Summary

| | Own service (chosen) | Argo Events and Workflows | Robusta | Native only | Through Git | Diagnostics on demand |
| --- | --- | --- | --- | --- | --- | --- |
| Rights in the cluster | read, short list | controllers, bus, per-step accounts | read cluster-wide by default | none new | none, but write to the repository | the engineer's own |
| New CRDs or namespaces | no | yes | no CRDs | no | no | no |
| Exemptions needed | none | to be checked | to be checked | none | external egress | none |
| Survives self-heal | reads only | same limits | same limits | yes | yes | reads only |
| Audit | Loki records, every decision | Workflow objects | its sink | events | pull requests | local files |
| Dry-run | default | per workflow | partly | n/a | draft | n/a |
| Captures evidence at alert time | yes | yes | yes | no | no | no |
| Cost on a small cluster | one small pod | large | medium | none | small, plus a token | none |

## Consequences

- **Nothing changes by itself in the cluster because of an alert.** The recovery that exists stays where it is; the new service only reads and records.
- **The state of the cluster when an alert fired is kept for two days** in Loki, found by the alert's fingerprint, whether or not anyone looked in time.
- **Alertmanager gets its first receiver that sends somewhere,** and it is inside the cluster. The contract check is relaxed by exactly that one receiver.
- **A new workload in `observability` holds a service account token and cluster-wide read on seventeen kinds.** That is a real, if small, widening, written out above.
- **There is code of our own to keep,** with its tests, and an image in the pipeline.
- **Automate stays empty until an alert earns it,** with the evidence the closest-candidate section asks for and a new ADR.
- **One more component can fail silently** until the rule on Alertmanager's failed notifications exists.

## Alternatives considered

- **An automatic restart for `NotifierBrokerDisconnected` now.** See [the closest candidate](#the-closest-candidate): not reversible while the notifier keeps state in memory, and not right for every cause.
- **Restarting the bad pod on `SLOBurnRatePageSlow`.** The runbook's own advice, and the SLI is not per pod; the per-pod numbers are often too few to judge, as the canary analysis found.
- **Robusta.** The runner-up. It does the enrichment out of the box and is read-only by default since 0.56.0. It lost on two points: its reads are cluster-wide on its own list, which we would replace wholesale and keep in step with every upgrade; and its output wants a sink outside the cluster, a credential and egress, which is the people-routing decision this ADR does not make.
- **Argo Events with Argo Workflows.** Built for many multi-step actions; we have none, and it is the most expensive option on a small cluster.
- **Remediation through Git.** Survives self-heal, but a write credential to the deploying repository in the cluster is too much to hold for a pull request a person reviews anyway.
- **Kubernetes-native means only.** Already the remediation; it keeps no evidence.
- **Diagnostics on demand from the engineer's machine.** No standing presence, but it runs after the evidence is gone.
- **Pausing Argo CD so that changes stick.** Self-heal is a safety net, and `skip-reconcile` also blocks the deletion of the Application. Never for remediation.

## What cannot be verified offline

- That Alertmanager v0.34.2 sends the payload as documented for the current version, with `continue: true` and `group_by: ["..."]` behaving as read. The routing test and a local Alertmanager from the stack's image can show most of it; delivery to a Service inside a cluster cannot be shown without one.
- That the network policies let Alertmanager reach the service through its Service address, Prometheus scrape it, and the service reach the API on the VPC CNI. The pattern is the one ADR-0024 found necessary; the new flows have not run.
- That the RBAC is enough and no more on a real API server (`kubectl auth can-i --list` as the service account), and that the CRD resource names (`rabbitmqclusters`, `clusters` of `postgresql.cnpg.io`, `externalsecrets`, `rollouts`, `analysisruns`, `applications`) match the installed versions.
- What the legacy diff of Argo CD v3.5.6 does with a pod template annotation that is in neither Git nor the last-applied annotation. Not needed for this design, which never sets one.
- That events, pod states and the scheduler's messages are still there 30 seconds after an alert fires (the group wait), and that a snapshot of each alert holds what the catalogue says, on real failures. The chaos experiments are the way to see it.
- That Alloy picks up the service's pod with the added discovery block, that Loki keeps the records, and that the fingerprint search works under real volume.
- The cost of the service and its effect on the API server under an alert storm.
- The versions, behaviour and rights of the alternatives, read from their pages on 2026-12-19; the Pod Security fit of their pods was not checked against their charts.

## As built

What was built, and where it settles what the sections above left open.

- **Language: Go**, like the gateway and the notifier, for a static binary on `distroless/static` with no shell, and a GET-only API client written on the standard library, with a timeout per call and a size limit per response. A Kubernetes client library would make any read possible; this client can only make the reads the catalogue code names. The [README](../../apps/remediation/README.md#why-go) has the longer reason.
- **Ports:** the webhook on 8080 (`POST /v1/alerts`), and `/healthz`, `/readyz` and `/metrics` on 8081. Only Alertmanager may reach the first, and only Prometheus the second.
- **The image** goes through the services' pipeline: `scripts/apps.sh`, the `apps` and `images` workflows, signing, attestations, `scripts/verify-image.sh` and `scripts/update-image-values.sh`. The chart takes its reference from `deploy/helm/values/images.yaml` and appends the digest only when there is one, as ADR-0016 did for the services before their first release. Until a release pins it, the pod cannot pull and does nothing. Alertmanager retries the webhook, and its other routes do not depend on it. `bootstrap-argocd.sh --enable-remediation` warns, and `verify-image.sh all` reports the image as not checked.
- **Deployment:** the ApplicationSet `observability-remediation` (wave 18, after the namespace's network policies), project `platform-observability`. It selects clusters labelled both `platform.example/observability=true` and `platform.example/remediation=true`; `scripts/bootstrap-argocd.sh --enable-remediation` sets the second and needs `--enable-observability`. The AppProject needed no change: it already allows every kind the chart renders, in `observability`. `scripts/teardown-prep.sh` removes the label with the others.
- **Routing:** the observability-stack ApplicationSet adds `values-remediation-<label>.yaml` after `values.yaml`. The `true` file holds the route and receiver above and repeats the page and ticket routes and the three empty receivers, because Helm replaces lists; the `false` file is empty. The `alertmanager-remediation` contract check compares the render with the `true` file against the render without it. With the remediation route and receiver taken out they must be the same. The route's matcher must list exactly the assist alerts of the catalogue's table.
- **The sink:** JSON lines on standard output, `record` = `decision` or `snapshot`, with `snapshot_id` and `alert_fingerprint` on every line of a snapshot. Alloy has a second discovery block that reads the `observability` namespace for the pod labelled `app.kubernetes.io/name=remediation` only. The `alloy` contract check allows `observability` only in a block with that selector. The [runbook](../runbooks/remediation.md#reading-a-snapshot-in-grafana) has the LogQL.
- **Guardrails** as decided above, each tested in `internal/service`, `internal/guard`, `internal/audit` and `internal/kube`:
  - dry run (the chart's default) and `off`;
  - the kill switch, read on every request and before every snapshot, failing closed;
  - one snapshot per firing episode;
  - a cooldown per alert and target, and rate limits per alert name and overall;
  - a timeout per API call and a time budget per snapshot;
  - at most 16 reads;
  - line and snapshot size limits;
  - a decision record for every alert.

  One replica with the `Recreate` strategy, because the guardrails are in memory.
- **Checks:**
  - `remediation-rbac` compares the chart's rendered RBAC with the block in [the RBAC](#the-rbac) and names any extra or missing verb or resource;
  - a Go test compares the catalogue code with the catalogue's table and with the same block;
  - the observability network policies have the two ingress flows and the API egress, and the flow matrix has the allowed and denied rows;
  - `scripts/observability-check.sh` renders the chart and the stack with the routing file and runs these checks, plus the restricted level, the AppProject fit, the priority class and the `amtool` route tests;
  - `scripts/test-scripts.sh` has mutation tests for the new checks on committed fixtures.
