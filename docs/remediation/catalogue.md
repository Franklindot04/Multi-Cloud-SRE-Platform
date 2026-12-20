# Remediation catalogue

One entry for each alert of the platform: what it means, what usually causes it, what a person does first today, whether a safe automatic action exists, and the verdict. The decision that follows from it, and the design, are in [ADR-0030](../adr/0030-automated-remediation.md).

**What each snapshot holds is built in [`apps/remediation`](../../apps/remediation) and kept in step with this page.** The rules are in [`platform/observability/monitors`](../../platform/observability/monitors), the runbooks in [`docs/runbooks/alerts.md`](../runbooks/alerts.md) and [`docs/runbooks/progressive-delivery.md`](../runbooks/progressive-delivery.md#alerts). Where the catalogue says what a person does first, it is quoting those runbooks, not adding to them.

## The verdicts

- **automate**: the action is safe, narrow, reversible, and right for every likely cause of the alert. All four, not most of them.
- **assist**: no automatic action. The alert is routed to the remediation service, which collects a snapshot of what a person would look at first and records it. A snapshot holds what the Kubernetes API says at that moment (object state and events) and ready-to-use queries: the PromQL a person would run and the LogQL for the pods involved and the time window around the alert. The service reads neither Prometheus nor Loki and copies no log line; the logs stay in Loki, which keeps them for 48 hours (`retention_period` in [`platform/observability/loki/values.yaml`](../../platform/observability/loki/values.yaml)). A person reads the snapshot and decides.
- **never**: no automatic action, and the alert is not routed to the remediation service at all. Either something else already owns the recovery and the only automatic actions would fight it or hide the signal, or the evidence is kept by the cluster anyway, so a snapshot adds nothing. Keeping these out of the route also means a future action cannot be pointed at them by a matcher mistake.

The test for **automate** was applied strictly. A page-severity alert says users are failing now, for a reason that is not yet known; an automatic action on it is a guess made at the worst moment. A ticket alert has time for a person. In both cases the question was whether one action is right for every cause the runbook lists, and for no alert is it.

## What already remediates

The platform recovers from most of what the alerts describe without anyone, and without a new tool. The catalogue does not duplicate any of this.

| Mechanism | What it does | Where it is defined |
| --- | --- | --- |
| Kubelet restarts | Restarts a container whose liveness probe fails or that exits; backs off on a crash loop | the service chart (`livenessProbe` on `/healthz`, never on dependencies), [ADR-0016](../adr/0016-service-deployment-model.md) |
| Readiness | Takes a pod whose dependency is down out of its Service, so the others serve | `/readyz` in every service, [ADR-0016](../adr/0016-service-deployment-model.md) |
| ReplicaSet and StatefulSet controllers | Replace a deleted or evicted pod | Kubernetes |
| HorizontalPodAutoscaler | Adds gateway and orders pods up to 4 under CPU load, removes them after five minutes | [ADR-0026](../adr/0026-resilience-and-autoscaling.md) |
| PodDisruptionBudget | Refuses a voluntary eviction that would take a service below its budget | [ADR-0026](../adr/0026-resilience-and-autoscaling.md) |
| Priority classes | A Pending service pod can preempt observability pods, never the database | [ADR-0026](../adr/0026-resilience-and-autoscaling.md) |
| CloudNativePG | Rebuilds a lost replica, promotes the replica when the primary is lost, switches over for updates | [ADR-0026](../adr/0026-resilience-and-autoscaling.md), [ADR-0014](../adr/0014-data-layer.md) |
| The RabbitMQ Cluster Operator | Keeps the broker StatefulSet and its volume | [ADR-0014](../adr/0014-data-layer.md) |
| The notifier's reconnect loop | Reconnects to the broker with backoff (1 s doubling to 30 s, with jitter) | `apps/notifier/internal/events/consumer.go` |
| The outbox relay | Retries a failed publish with backoff; nothing is lost and it catches up by itself | `apps/orders/src/orders/outbox.py`, [ADR-0015](../adr/0015-service-data-integration.md) |
| The canary analysis | Aborts a gateway canary that fails its thresholds or cannot be measured, and scales it down | [ADR-0028](../adr/0028-progressive-delivery.md) |
| Argo CD self-heal | Puts back any change to a managed object within seconds; every Application self-heals | `platform/argocd/apps`, [ADR-0012](../adr/0012-argocd-hub-and-gitops-structure.md) |
| The migration PreSync hook | Stops a sync before any workload changes when a migration fails; the old pods keep serving | [ADR-0016](../adr/0016-service-deployment-model.md) |

The last two rows cut both ways. Self-heal is a remediation in its own right, and it also undoes most of what a remediation tool would change (see [what survives self-heal](../adr/0030-automated-remediation.md#what-survives-argo-cd-self-heal) in the ADR).

## Summary

| Alert | Severity | Verdict | Reason |
| --- | --- | --- | --- |
| `SLOBurnRatePageFast` | page | assist | Users are failing now for a reason not yet known; every candidate action fits one cause and is wrong for the others |
| `SLOBurnRatePageSlow` | page | assist | "Delete the bad pod" needs a person to know which pod is bad; the SLI is not per pod |
| `SLOBurnRateTicketFast` | ticket | assist | A day of partial failure has many causes; a snapshot helps, an action would be a guess |
| `SLOBurnRateTicketSlow` | ticket | assist | The usual cause is an objective that is too tight, which is a decision, not a fault |
| `ServiceTargetDown` | page | assist | The kubelet already restarts crash loops; the other causes (Pending, image, endpoints) are not fixed by a restart |
| `NotifierBrokerDisconnected` | ticket | assist | The nearest to automatable, but a notifier restart drops its in-memory state and does not fix a wrong credential or a policy |
| `OutboxBacklog` | ticket | assist | A restart only fixes a stuck relay, which cannot be told apart from the other causes from the alert |
| `HpaAtMaxReplicas` | ticket | assist | Raising the maximum would feed a retry storm, and Argo CD reverts it anyway |
| `PodDisruptionBudgetBlocked` | ticket | assist | The budget is doing its job; the fix is the pod that is not ready, which needs a person |
| `PodsPending` | ticket | assist | Capacity, a volume in another zone or an image: none is fixed by touching the pod |
| `PostgresInstancesNotReady` | ticket | never | The operator owns recovery; deleting a pod or a claim can lose data or fight a failover |
| `RolloutAborted` | ticket | never | The abort is the remediation; an automatic retry re-releases a bad canary |
| `RolloutDegraded` | ticket | assist | Usually pods that do not start; the pod events expire, so a snapshot is worth having |
| `RolloutPausedTooLong` | ticket | never | Promote or abort is a release decision, and the Rollout keeps its own state |
| `AnalysisRunFailed` | ticket | never | The canary was already aborted; deleting the run would hide the evidence and clear the alert |
| `AnalysisRunError` | ticket | assist | The cause (Prometheus unreachable) is often transient; a snapshot at the time shows it, a retry is a release decision |
| `RolloutsControllerDown` | ticket | assist | Kubernetes already recreates the pod; what is left (Pending, image, probe) needs a person |
| `RolloutsControllerNotReconciling` | ticket | assist | API access or an invalid spec; a restart fixes neither |
| `PodCrashLooping` | ticket | assist | The kubelet is already restarting it; the last state, the events and the previous log go first |
| `ArgoCDSyncFailed` | ticket | assist | The fix is in Git; the operation message is replaced by the next sync |
| `ArgoCDApplicationUnhealthy` | ticket | assist | Sync is already automatic; the status moves while the cause is worked on |
| `AlertmanagerNotificationsFailing` | ticket | never | The webhook to the service is the likeliest failing path; the counters and the log keep the evidence |

No alert is **automate**. Seventeen are **assist** and five are **never**. Why that is the honest result, and what would change it, is in [ADR-0030](../adr/0030-automated-remediation.md#the-closest-candidate).

## SLO burn-rate alerts

Each of the four exists for the three objectives `gateway-availability`, `gateway-latency` and `notifier-delivery` (label `slo`). The verdict does not depend on the objective; where the causes differ it is said.

### SLOBurnRatePageFast

- **Severity:** page. **Runbook:** [slo-burn-rate-page-fast](../runbooks/alerts.md#slo-burn-rate-page-fast).
- **Means:** the error budget is burning at 14.4 times the allowed rate over the last hour and the last 5 minutes (for gateway availability, 7.2% of requests failing). Real and current user impact.
- **Usual causes:** a Spot node replaced and PostgreSQL down until it is back or the replica is promoted; orders or payments pods restarting or Pending after a node loss; a bad release; RabbitMQ unreachable (notifier); a fault setting left on.
- **First step today:** find which service is failing, then make it work: wait for the node and the database, restart a stuck pod, or roll back the last release. "Do not scale or tune anything before you know the cause."
- **Already remediates:** CloudNativePG failover, ReplicaSets, the scheduler and priority classes, the canary abort for a gateway release.
- **Safe automatic action:** none. A pod restart is wrong for a database outage (it adds restarts to an outage), a rollback is wrong for a node loss and needs Git anyway, and scaling is explicitly ruled out by the runbook.
- **Verdict: assist.** The snapshot reads the pods in `shop` and `data` (ready or not, restart counts, last termination reasons), the events of the last 15 minutes in both namespaces, the PostgreSQL Cluster's phase and ready instances, the RabbitMQ cluster's conditions, the nodes with their age and conditions, and the sync revision, health and last operation of the `apps-*` Applications. It records the PromQL for the error ratio by status and by route over 5 minutes, and the LogQL for the error lines of the service in the window.

### SLOBurnRatePageSlow

- **Severity:** page. **Runbook:** [slo-burn-rate-page-slow](../runbooks/alerts.md#slo-burn-rate-page-slow).
- **Means:** the budget is burning at 6 times the allowed rate over 6 hours and 30 minutes (3% of gateway requests failing). A steady, smaller problem.
- **Usual causes:** one route or one dependency failing part of the time; an intermittent database connection problem; one replica that is unhealthy; a slow node; for the notifier, a producer bug dead-lettering one kind of event.
- **First step today:** find the failing route or pod. "If one pod is bad, delete it and watch the burn fall. If it follows a release, roll back."
- **Already remediates:** readiness takes a pod with a failing dependency out of the Service; the kubelet restarts a stuck process.
- **Safe automatic action:** none that can be chosen without a person. Deleting a pod is safe in itself (a ReplicaSet replaces it, the budget is respected through eviction, and Argo CD does not track pods), but the SLI is the sum over all pods, so the alert does not say which pod is bad. Picking one by its own error ratio needs the per-pod series to have enough requests to judge, which is exactly what the canary analysis found it could not count on (fewer than 20 requests in a window is inconclusive there). A wrong pick removes a healthy pod while the bad one keeps failing.
- **Verdict: assist.** The same reads as the fast alert. The recorded PromQL adds the error ratio and the p95 latency by pod (`sum by (pod)`) over 30 minutes, so the person can see whether one pod stands out, and for `notifier-delivery` the dead-letter count by result over the last hour.

### SLOBurnRateTicketFast

- **Severity:** ticket. **Runbook:** [slo-burn-rate-ticket-fast](../runbooks/alerts.md#slo-burn-rate-ticket-fast).
- **Means:** 3 times the allowed rate over a day and 2 hours. A small share of requests affected for a day.
- **Usual causes:** a flaky dependency, a recurring job, a restart loop, one bad route, a misconfigured timeout, a Spot replacement during the day.
- **First step today:** the same investigation as for the page alerts, without the hurry; write down the cause.
- **Already remediates:** as above.
- **Safe automatic action:** none. The causes are many and slow; a day is time for a person.
- **Verdict: assist.** The same snapshot as the slow page alert, and the PromQL for restart counts over the last day (`increase(kube_pod_container_status_restarts_total[1d])` in `shop`).

### SLOBurnRateTicketSlow

- **Severity:** ticket. **Runbook:** [slo-burn-rate-ticket-slow](../runbooks/alerts.md#slo-burn-rate-ticket-slow).
- **Means:** the budget is burning at the allowed rate or faster over 3 days (about two here, since Prometheus keeps two days) and 6 hours: the budget would be used up by the end of the month.
- **Usual causes:** the objective is too tight for a platform with one primary on Spot nodes (a few minutes of failures after each replacement); a low-grade bug; a dependency timing out now and then.
- **First step today:** look at the SLI over time: a few spikes (decide whether the cost is acceptable and change the objective in a reviewed change) or a constant trickle (find it in the logs).
- **Already remediates:** nothing, and nothing should: the decision is about the objective.
- **Safe automatic action:** none. An automatic action would treat a policy question as a fault.
- **Verdict: assist.** The snapshot is short: the nodes with their age (a replacement shows as a young node) and the `apps-*` Applications with their last sync, and the PromQL for the 1-hour error ratio over the whole window, to show spikes against a trickle. It is cheap, and it saves the person the first ten minutes.

## Alerts for what the SLOs cannot see

### ServiceTargetDown

- **Severity:** page. **Runbook:** [service-target-down](../runbooks/alerts.md#service-target-down).
- **Means:** Prometheus has not been able to scrape one of the four services for 5 minutes. If it is the gateway, nothing can reach the order API.
- **Usual causes:** the pod is down or not ready after a Spot replacement (Pending, or still starting); a crash loop; the image cannot be pulled; the Service lost its endpoints; only the metrics path is broken.
- **First step today:** get the pod running: Pending with `Insufficient cpu` means the nodes are full; `CrashLoopBackOff` means read the previous log; `ImagePullBackOff` see the troubleshooting section. Then check that requests succeed.
- **Already remediates:** the kubelet restarts a crashing container (with backoff); the ReplicaSet replaces a lost pod; the scheduler places it when there is room, with preemption of the observability stack.
- **Safe automatic action:** none. A restart is what the kubelet is already doing for a crash loop, and it fixes none of the other causes. Deleting a Pending pod recreates the same Pending pod.
- **Verdict: assist.** This is the alert where the snapshot matters most, because the state goes first: events expire after an hour by default and a replaced pod takes its status with it. The logs do not go: Alloy has already sent every line, the crashed container's included, to Loki, which keeps them for 48 hours, so the snapshot records the LogQL for the pod and the window instead of copying them. The snapshot reads the pods of the service (phase, conditions, container states with the last termination reason and exit code, the scheduler's message for a Pending pod), the events in `shop` for those pods and their ReplicaSets, and the EndpointSlices of the Service. It records the PromQL for `up` of the target; the last scrape error is on the Prometheus targets page, which the service does not read.

### NotifierBrokerDisconnected

- **Severity:** ticket. **Runbook:** [notifier-broker-disconnected](../runbooks/alerts.md#notifier-broker-disconnected).
- **Means:** the notifier has had no connection to RabbitMQ for 10 minutes. Notifications are late, not lost.
- **Usual causes:** the broker pod was rescheduled and is starting; the broker refuses the credentials (`rabbitmq-auth` missing or out of date); a network policy; the notifier in the memory profile has no broker, and then the series does not exist.
- **First step today:** if `platform-mq` is not ready, wait for it. "If the broker is fine, restart the notifier pod and read why it failed to connect."
- **Already remediates:** the notifier reconnects by itself with backoff, every 30 seconds at most; the operator restores the broker.
- **Safe automatic action:** this is the closest candidate in the catalogue, and it still fails the test. The action would be: delete the notifier pod, once, only when the broker has been healthy for a while and the notifier is still disconnected. The notifier reads its broker password once at start (`AMQP_PASSWORD_FILE` is read into the configuration), so after a credential change in the broker the reconnect loop keeps failing with the old password, and a restart is the fix. But:
  - **It is not reversible.** The notifier keeps its duplicate detection and its store of notifications in memory, per pod ([ADR-0026](../adr/0026-resilience-and-autoscaling.md)). A restart empties both: the list of notifications is gone, and an event that orders publishes a second time (the outbox publishes at least once) is recorded twice. A person who restarts it accepts that knowingly; a tool should not.
  - **It is not right for every cause.** With the broker healthy, the remaining causes are a stale password (fixed by a restart), a wrong password in the Secret and a network policy (neither fixed). The tool cannot tell them apart without reading the notifier's log for the authentication error, which is more inference than a remediation should rest on.
  - **The notifier is a single replica.** A restart is a full stop of the consumer, short as it is.
- **Verdict: assist.** The snapshot reads the RabbitMQ cluster's conditions, the notifier pod's state, start time and restarts, and whether the ExternalSecret `rabbitmq-auth` in `shop` reports `SecretSynced` and when it last refreshed (external mode only; a refresh after the pod started points at a stale password). It records the PromQL for `amqp_connected`, the queue depth (`consumer_queue_messages`) and whether the broker's metrics endpoint is up, and the LogQL for `rabbitmq session ended` in the notifier's lines. The ADR says what would make this one automatable.

### OutboxBacklog

- **Severity:** ticket. **Runbook:** [outbox-backlog](../runbooks/alerts.md#outbox-backlog).
- **Means:** the oldest unpublished order event is more than 5 minutes old, for 10 minutes. Orders work; notifications are late.
- **Usual causes:** RabbitMQ down or unreachable (then `NotifierBrokerDisconnected` fires too); no queue bound for the routing key (the notifier declares them, so a notifier that never started leaves none); the orders pod stuck or restarting; PostgreSQL slow.
- **First step today:** fix the broker first. If the broker is fine, read the orders log, restart the orders pod if the relay loop is stuck, and make sure the notifier has started once. Nothing is done to the table.
- **Already remediates:** the relay retries with backoff and catches up by itself.
- **Safe automatic action:** none. Deleting an orders pod is safe in itself (state is in PostgreSQL, there are two to four replicas and a budget), but it only fixes one cause, a stuck relay, and the alert cannot tell that cause from the others. With several replicas the relays share the work (`FOR UPDATE SKIP LOCKED`), so which pod is stuck, if any, is not in the alert either.
- **Verdict: assist.** The snapshot reads the orders pods and their restarts and the RabbitMQ cluster's conditions. It records the PromQL for `outbox_unpublished_events` and `outbox_oldest_unpublished_age_seconds` by pod, `messages_published_total` by result and by pod over 15 minutes (a pod that attempts nothing stands out from one that fails) and the notifier's `amqp_connected`, and the LogQL for `outbox publish failed` in the orders lines.

## Alerts for scaling and capacity

### HpaAtMaxReplicas

- **Severity:** ticket. **Runbook:** [hpa-at-max-replicas](../runbooks/alerts.md#hpa-at-max-replicas).
- **Means:** the gateway or orders autoscaler has wanted its maximum (4) for 15 minutes.
- **Usual causes:** a real increase in traffic; a retry storm or a loop upstream; a slow dependency that holds requests open; a CPU request too low for the work.
- **First step today:** decide whether the load is real. If it is and the cluster has room, raise `autoscaling.maxReplicas` through a pull request. If it is a fault upstream, fix that.
- **Already remediates:** the autoscaler, within its bounds.
- **Safe automatic action:** none. Raising the maximum is the obvious one and is wrong twice: it feeds a retry storm or a loop with more pods, and the maximum is in Git, so Argo CD puts it back within seconds. Through a pull request it would survive, but a person decides on it anyway, and on a cluster of three or four small Spot nodes more pods means Pending pods.
- **Verdict: assist.** The snapshot reads the autoscaler (its conditions `AbleToScale`, `ScalingActive`, `ScalingLimited`, current utilisation and replicas), the Deployment it scales, the pods of the service, and the nodes with their allocatable CPU and memory. It records the PromQL for the request rate of the service, its p95 latency, and CPU by pod against the request.

### PodDisruptionBudgetBlocked

- **Severity:** ticket. **Runbook:** [pod-disruption-budget-blocked](../runbooks/alerts.md#pod-disruption-budget-blocked).
- **Means:** a budget in `shop` has allowed no disruption for 30 minutes: a pod is already unavailable.
- **Usual causes:** a pod not ready (a failing readiness probe, a crash loop, a dependency down: orders is not ready without PostgreSQL); a pod Pending; a scale event in progress.
- **First step today:** find the pod that is not ready and fix that. "Do not delete the budget to make a drain pass: it is the budget doing its job."
- **Already remediates:** the kubelet and the ReplicaSet for the pod; the budget itself is the protection.
- **Safe automatic action:** none. Deleting or loosening the budget defeats it (and Argo CD puts it back). Deleting the pod that is not ready bypasses the budget (a delete is not an eviction) and does not fix a dependency that is down, which is the usual cause.
- **Verdict: assist.** The snapshot reads the budget and the pods its selector matches, which names the pod that is not ready and why (its readiness condition), the events in the namespace, which hold the probe failures, and, for orders, the PostgreSQL Cluster's phase and ready instances.

### PodsPending

- **Severity:** ticket. **Runbook:** [pods-pending](../runbooks/alerts.md#pods-pending).
- **Means:** a pod in `shop` or `data` has been Pending for 10 minutes.
- **Usual causes:** the cluster is full; a Spot node was reclaimed; a PostgreSQL volume is in a zone with no node; the image cannot be pulled.
- **First step today:** for capacity, wait for the replacement node or lower what is requested; for a volume, a node must exist in its zone; for an image, check the tag and digest against the registry.
- **Already remediates:** the scheduler places the pod when room appears; priority classes preempt the observability stack for a service pod.
- **Safe automatic action:** none. Deleting a Pending pod recreates it Pending. Lowering requests or a maximum is a change in Git. Adding a node is a Terraform change and out of reach by design.
- **Verdict: assist.** The snapshot reads the pod (its requests, the scheduler's condition message and the pull error if there is one), its events (`FailedScheduling` and its reason), the claims it mounts, and the nodes with their zone, allocatable CPU and memory and conditions. Requested CPU per node needs every pod of the cluster, which the service may not list, so it records that as PromQL (`kube_pod_container_resource_requests` by node).

### PostgresInstancesNotReady

- **Severity:** ticket. **Runbook:** [postgres-instances-not-ready](../runbooks/alerts.md#postgres-instances-not-ready).
- **Means:** fewer PostgreSQL pods are ready than the cluster has volumes for, for 10 minutes.
- **Usual causes:** a Spot node reclaimed and the pod or its volume waits for a node; a slow rolling update or switchover; a replica rebuilding after a failover; both instances on one node.
- **First step today:** "Let the operator work." Watch the Cluster status; fix a Pending cause; "Do not delete volume claims to make a pod start."
- **Already remediates:** CloudNativePG rebuilds the replica and promotes it when the primary is gone.
- **Safe automatic action:** none, and several dangerous ones. Deleting an instance pod during a failover or a rebuild fights the operator; deleting a claim destroys the instance's data; a forced promotion with asynchronous replication can lose the last transactions.
- **Verdict: never.** The operator owns recovery, and the Cluster status keeps the phase and the reason for as long as the alert lasts, so a snapshot adds little. Keeping the alert out of the remediation route means no future matcher can point an action at the database.

## Alerts for progressive delivery

All seven are tickets for the gateway canary and the Argo Rollouts controller. In every case the stable pods keep serving.

### RolloutAborted

- **Severity:** ticket. **Runbook:** [rollout-aborted](../runbooks/progressive-delivery.md#rollout-aborted).
- **Means:** the gateway Rollout has been in the phase `Abort` for 5 minutes. The canary is scaled down; the new revision is not live.
- **Usual causes:** the analysis failed (a bad canary); the analysis erred (Prometheus unreachable); the progress deadline passed; a person aborted it.
- **First step today:** read the Rollout's message and the newest analysis run; if the canary was bad, fix or revert in Git; if the analysis erred for another reason, fix that and retry.
- **Already remediates:** the abort is itself the remediation.
- **Safe automatic action:** none. A retry re-releases a canary that was judged bad, or one that was never judged.
- **Verdict: never.** The Rollout and its analysis runs keep the reason in the cluster until the next release, so there is nothing to capture in a hurry, and retry is a release decision.

### RolloutDegraded

- **Severity:** ticket. **Runbook:** [rollout-degraded](../runbooks/progressive-delivery.md#rollout-degraded).
- **Means:** the Rollout has been in `Timeout`, `Error` or `InvalidSpec` for 10 minutes.
- **Usual causes:** pods that do not become ready (Pending, crashing); an object the controller cannot act on.
- **First step today:** the Rollout's conditions, the gateway pods, the controller log.
- **Already remediates:** the progress deadline aborts the rollout (`RolloutAborted` follows a timeout).
- **Safe automatic action:** none.
- **Verdict: assist.** The pods' events and termination reasons expire, the Rollout's do not. The snapshot reads the Rollout (phase, message, conditions), the pods its selector matches and the events in `shop`. It records the PromQL for the controller's reconcile errors. The controller's own log is not in Loki (Alloy collects `shop`, `data` and this service only), so it is the one log a person still reads with `kubectl logs`.

### RolloutPausedTooLong

- **Severity:** ticket. **Runbook:** [rollout-paused-too-long](../runbooks/progressive-delivery.md#rollout-paused-too-long).
- **Means:** the Rollout has been paused for 30 minutes, waiting for a person. Usually an inconclusive analysis: too little traffic to judge.
- **First step today:** decide: send traffic and retry, promote unjudged, or abort. On a dev cluster with no traffic it is expected.
- **Already remediates:** nothing, by design: an idle cluster neither promotes nor aborts a canary it has not seen ([ADR-0028](../adr/0028-progressive-delivery.md)).
- **Safe automatic action:** none. Promote and abort are the release decisions the canary design leaves to a person on purpose.
- **Verdict: never.** The state is kept by the Rollout, and an automatic promote would undo the point of the analysis.

### AnalysisRunFailed

- **Severity:** ticket. **Runbook:** [analysis-run-failed](../runbooks/progressive-delivery.md#analysis-run-failed).
- **Means:** an analysis run failed: the canary was worse than the thresholds. The Rollout was aborted. The alert stays until the run is removed.
- **First step today:** read the run (which metric, which values), the canary's logs and the change.
- **Already remediates:** the canary abort.
- **Safe automatic action:** none. The tempting one, deleting the run to clear the alert, would delete the evidence and hide the bad release. Nothing in Git tracks the run, so Argo CD would not put it back.
- **Verdict: never.** The run is the evidence and it stays in the cluster.

### AnalysisRunError

- **Severity:** ticket. **Runbook:** [analysis-run-error](../runbooks/progressive-delivery.md#analysis-run-error).
- **Means:** a metric of an analysis run could not be measured, usually because the controller could not query Prometheus. After three errors the rollout is aborted for a reason unrelated to the canary.
- **First step today:** read the measurement's message; check that Prometheus is up at the address; check the two network policies on the path.
- **Already remediates:** the analysis fails closed, which is the safe direction.
- **Safe automatic action:** none. A retry once Prometheus answers is a release decision, and the canary was never judged.
- **Verdict: assist.** The cause is often over by the time someone looks. The snapshot catches it: the analysis run with the measurement's message, whether the Prometheus pod was ready and its restarts, whether its Service had ready endpoints, and the controller's pod. It records the PromQL for the metric's phase and the controller's reconcile errors.

### RolloutsControllerDown

- **Severity:** ticket. **Runbook:** [rollouts-controller-down](../runbooks/progressive-delivery.md#rollouts-controller-down).
- **Means:** for 10 minutes the controller's target was down or its Deployment had no available pod. Rollouts in progress stop; existing pods serve.
- **Usual causes:** a node loss with one replica; Pending for capacity; an image pull failure; a failed probe; the Pod Security level.
- **First step today:** the Deployment and pods, their events, the previous log.
- **Already remediates:** the Deployment recreates the pod; the kubelet restarts it.
- **Safe automatic action:** none. A restart is what Kubernetes is already doing; scaling to two replicas is a change in Git (`values-ha.yaml`).
- **Verdict: assist.** The snapshot reads the controller's Deployment, its pod (state, last termination reason, scheduler message) and the events in `argo-rollouts`, and records the PromQL of the alert's two conditions.

### RolloutsControllerNotReconciling

- **Severity:** ticket. **Runbook:** [rollouts-controller-not-reconciling](../runbooks/progressive-delivery.md#rollouts-controller-not-reconciling).
- **Means:** the controller's reconcile error counters rose for 15 minutes. It runs but cannot act.
- **Usual causes:** it cannot reach the API server (the network policy, the Service range); an object it cannot process (`InvalidSpec`).
- **First step today:** the controller log, the network policy, the Rollout.
- **Already remediates:** nothing.
- **Safe automatic action:** none. A restart fixes neither cause.
- **Verdict: assist.** The snapshot reads the Rollouts in `shop` with their conditions and the controller's pod, and records the PromQL for the reconcile error counts by Rollout and analysis run. The controller's log is not in Loki (see RolloutDegraded).

## Alerts for the platform's machinery

All four are tickets, defined in [`platform-rules.yaml`](../../platform/observability/monitors/templates/platform-rules.yaml).

### PodCrashLooping

- **Severity:** ticket. **Runbook:** [pod-crash-looping](../runbooks/alerts.md#pod-crash-looping).
- **Means:** a container in a namespace the platform deploys into has been in `CrashLoopBackOff` for 15 minutes.
- **Usual causes:** a release with a bug or a missing setting; a Secret not there yet or with the wrong key; a memory limit too small (`OOMKilled`); a dependency it checks at start; a read-only root filesystem the image writes to.
- **First step today:** read the previous log and the last state of the container; roll back a bad release, fix the Secret, or raise the limit in Git.
- **Already remediates:** the kubelet restarts the container with backoff, which is what a crash loop is.
- **Safe automatic action:** none. A restart is what the kubelet is already doing. Deleting the pod recreates it with the same template, crashing the same way, and takes the previous log and the last state with it. Rolling back and raising a limit are changes in Git.
- **Verdict: assist.** The evidence goes first: the last termination reason and the events expire, and the previous log is only on the node until the next restart. The snapshot reads the pod (its containers' state, last termination reason and exit code, restart count) and its events, in the namespaces the service reads (`shop`, `data`, `observability`, `argo-rollouts`); a crash loop elsewhere (`kyverno`, `external-secrets`, the operators, `argocd`) is recorded as out of scope: the service's blast radius ([ADR-0030](../adr/0030-automated-remediation.md#the-guardrails)) is not widened for one alert. For `shop` and `data`, whose logs Alloy sends to Loki, it records the LogQL for the pod's lines in the window, the crashed container's included; for the others it says the log is on the node only (`kubectl logs --previous`). It records the PromQL for the restart count of the pod over the last hour.

### ArgoCDSyncFailed

- **Severity:** ticket. **Runbook:** [argo-cd-sync-failed](../runbooks/alerts.md#argo-cd-sync-failed).
- **Means:** a sync of an Argo CD Application ended `Failed` or `Error` in the last 30 minutes. Part of Git was not applied.
- **Usual causes:** a manifest the API server rejects (unknown field, immutable field); a Kyverno policy in Enforce; a CRD not installed yet; the AppProject does not allow the kind or namespace; a hook Job that failed.
- **First step today:** read the operation message of the Application, then fix the manifest in Git or revert the commit.
- **Already remediates:** automated sync tries again on the next change in Git; with self-heal, on the next drift.
- **Safe automatic action:** none. A forced sync repeats what failed; `Replace=true` or deleting the rejected resource is destructive and a decision; a revert is a change in Git that a person must choose.
- **Verdict: assist.** The operation state of the Application holds the message and the result of each resource only until the next sync replaces it, which with automated sync can be soon. The snapshot reads the named Application (sync status and revision, health and its message, the last operation's phase, message and times), which the RBAC already allows in `argocd`, and records the PromQL for the sync results of that Application over the last hour.

### ArgoCDApplicationUnhealthy

- **Severity:** ticket. **Runbook:** [argo-cd-application-unhealthy](../runbooks/alerts.md#argo-cd-application-unhealthy).
- **Means:** an Application has been `OutOfSync` or `Degraded` for 30 minutes, although it syncs automatically.
- **Usual causes:** a sync that keeps failing; a field the cluster sets that Git does not have, so the diff never closes; a workload past its progress deadline; an aborted canary; a claim that does not bind.
- **First step today:** for `OutOfSync`, read the diff and add the field the cluster owns to `ignoreDifferences` in Git; for `Degraded`, go to the resource that is not healthy.
- **Already remediates:** self-heal puts drift back; the workload controllers keep trying.
- **Safe automatic action:** none. A sync is already being attempted automatically; a hard refresh changes nothing that matters; anything else (`ignoreDifferences`, a fix to the resource) is a change in Git.
- **Verdict: assist.** The status of the Application moves while the cause is worked on. The snapshot reads the named Application, as for `ArgoCDSyncFailed`, and records the PromQL for its sync and health status over the last hour, so the person sees which of the two it was and when it changed.

### AlertmanagerNotificationsFailing

- **Severity:** ticket. **Runbook:** [alertmanager-notifications-failing](../runbooks/alerts.md#alertmanager-notifications-failing).
- **Means:** Alertmanager has failed deliveries to an integration for 15 minutes.
- **Usual causes:** today, the remediation service's webhook is down or blocked; later, a wrong or expired credential or an outage of an outside receiver.
- **First step today:** read Alertmanager's log for the receiver and the error, and fix the receiver.
- **Already remediates:** Alertmanager retries each notification.
- **Safe automatic action:** none. The fix is the receiver, and restarting Alertmanager drops its silences (its storage is an `emptyDir`) without fixing it.
- **Verdict: never.** Routing it to the remediation service would send it down the path that is most likely the one failing: the only integration with a target today is that service's webhook, so a snapshot of its own failure would not arrive. The evidence is kept anyway, in the failure counters of Prometheus and in Alertmanager's log. Alertmanager cannot reliably report on itself; a dead man's switch with an outside receiver is the answer, and it comes with the people-routing decision ([alert runbook](../runbooks/alerts.md#alertmanager-notifications-failing)).

## Keeping this up to date

A new alert gets an entry here before it is added to the remediation route, and the route lists alerts by name, so an alert without an entry is never routed. A change of verdict to **automate** is a new ADR, with the evidence the [ADR](../adr/0030-automated-remediation.md#the-closest-candidate) asks for.

The snapshot an entry describes is written in [`apps/remediation/internal/catalogue`](../../apps/remediation/internal/catalogue/catalogue.go), one handler per assist alert. A change to an entry's snapshot changes that handler in the same pull request; the handler can only use the kinds the [RBAC in the ADR](../adr/0030-automated-remediation.md#the-rbac) grants, which a check compares with the chart. Where a snapshot is read from, where it is written and how to find it is in the [remediation runbook](../runbooks/remediation.md).
