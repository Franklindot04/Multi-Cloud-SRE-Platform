# Alerts

What to do when an alert of the platform fires. One section for each alert; the alerts link here by their anchor. The rules are in [`platform/observability/monitors`](../../platform/observability/monitors), the reasoning in [ADR-0023](../adr/0023-slos-and-alerting.md), the objectives in [`docs/slo`](../slo/README.md), and the setup of Alertmanager in the [observability runbook](observability.md#alerts).

**Nothing pages anyone yet.** There is no real notification channel: Alertmanager records alerts and sends them nowhere. Someone has to look at it. Open the **SLOs** dashboard in Grafana (uid `sre-slos`) or the Alertmanager UI (below) to see what is firing.

## Read this first

- **Page** means the error budget is burning fast, or a service cannot be reached. Act now. Stop rollouts until you know why.
- **Ticket** means a slow burn or a part that is broken but not yet hurting users. Look at it in working hours. Put the fix ahead of feature work.
- A page alert for an SLO hides the ticket alerts of the same SLO and service. `ServiceTargetDown` hides the burn-rate alerts of the same service. If a ticket alert is missing, look for a page alert first.
- The alerts are only as good as the traffic. With a few requests an hour the burn-rate alerts stay quiet on purpose (the minimum-traffic guard, see the ADR). An outage at very low traffic shows up as `ServiceTargetDown`, not as a burn.
- Prometheus keeps two days of data here. The 3-day alert (`slo-burn-rate-ticket-slow`) and the 30-day numbers on the dashboard cover at most two days.

### Open Alertmanager

```bash
kubectl --context <CTX> -n observability port-forward svc/kube-prometheus-stack-alertmanager 9093:9093
```

Open <http://localhost:9093>. The Alerts tab lists what is firing and the receiver it was routed to (`page`, `ticket` or `default`). Tick `Inhibited` to see the alerts that were hidden. The Prometheus page <http://localhost:9090/alerts> (port-forward `svc/kube-prometheus-stack-prometheus 9090:9090`) shows the same alerts with the expression and how long they have been pending.

### Silence an alert

In the Alertmanager UI: `Silence` next to the alert, set a short time (hours, not days), put your name and the reason in the comment. From the command line:

```bash
amtool --alertmanager.url=http://localhost:9093 silence add alertname=OutboxBacklog --duration=2h --author=<you> --comment="<why>"
```

A silence hides the alert in the UI and stops it reaching a receiver. It does not fix anything and it does not stop the rule: the alert is still firing in Prometheus. Limits:

- Silences live in the Alertmanager pod's memory and disk, which is an `emptyDir`. A restart or a reschedule of the pod, for example when a Spot node is replaced, removes every silence.
- A silence matches labels. A silence on `alertname` and `service` also hides the same alert for the next incident until it ends.
- Do not silence a page alert to get some sleep unless you have looked at the cause. If the budget is burning, silencing it only hides that.

### Look at the objectives

The **SLOs** dashboard shows, for each objective, the target, the SLI, the error budget left and the burn rate over 1 hour and 6 hours. The **Sample services** dashboard shows the request rate, the 5xx share and the latency by service and by route. The **Data layer** dashboard shows PostgreSQL, RabbitMQ, the outbox and the dead-letter counts. The **Logs** dashboard shows the log lines; a request ID or trace ID from a log line finds every line of that request.

The error budget policy is in [`docs/slo/gateway.md`](../slo/gateway.md#error-budget-policy) and [`docs/slo/notifier.md`](../slo/notifier.md#error-budget-policy).

## SLO burn-rate alerts

The four burn-rate alerts exist for each of the three objectives: `gateway-availability`, `gateway-latency` and `notifier-delivery`. The label `slo` says which. They differ in how fast the error budget is burning. The steps are the same for each, so read the part that matches the `slo`.

**First, for every burn-rate alert:**

1. Open the SLOs dashboard. Find the row of the `slo` in the alert. Is the burn rate still high, or has it already come down?
2. Find what is failing. Which route, which service, since when? The Sample services dashboard, panels `5xx responses per second by route` and `Latency p95 by route`.
3. Check what changed: a rollout (`kubectl --context <CTX> -n argocd get applications | grep apps-`), a Spot node replaced (`kubectl --context <CTX> get nodes`; a node younger than the incident), a restart of PostgreSQL or RabbitMQ.

### What to check for each SLO

**`gateway-availability` (requests that fail with a 5xx).** The gateway returns 502 when it cannot reach orders or payments, 504 when they are too slow, and 5xx of its own when it is broken.

```bash
kubectl --context <CTX> -n shop get pods
kubectl --context <CTX> -n shop logs -l app.kubernetes.io/name=gateway --prefix --tail=50
```

The label selector works whether the gateway is a Deployment or, in the data profile with progressive delivery, a Rollout ([progressive delivery runbook](progressive-delivery.md)); `deployment/gateway` exists only in the first case.

Which status? In Prometheus: `sum by (status) (rate(http_requests_total{service="gateway", status=~"5.."}[5m]))`. 502 and 504 point at orders or payments: `kubectl --context <CTX> -n shop port-forward svc/orders 8081:8081`, then `curl -s localhost:8081/readyz` names the failing check (`postgres`, `payments`). A 500 from orders with a ready PostgreSQL is a bug: read the orders log.

**`gateway-latency` (requests slower than 0.5 seconds).** Which route is slow: `histogram_quantile(0.95, sum by (le, route) (rate(http_request_duration_seconds_bucket{service="gateway"}[5m])))`. Then walk down the chain: orders, payments, the database. The Data layer dashboard panels `Query latency p95 by operation` and `Connection pool` show a slow or exhausted database. A node under CPU pressure slows every pod on it: the Cluster capacity dashboard.

**`notifier-delivery` (events dead-lettered).** Events that end in the dead-letter queue are either unreadable (orders published something the notifier cannot use) or failed on every attempt. Count them: `sum by (result) (increase(messages_consumed_total[1h]))`. Read why: [Dead-letter queue: inspect and replay](data-layer.md#dead-letter-queue-inspect-and-replay); the reason is in the message headers (`x-failure-reason`). Notifier log: `kubectl --context <CTX> -n shop logs deployment/notifier --tail=100`, lines with `giving up on event` or `poison message`.

### slo-burn-rate-page-fast

**What it means.** The error budget is burning at 14.4 times the allowed rate or faster, over the last hour and the last 5 minutes. At that speed the whole 30-day budget would be gone in about 2 days. For `gateway-availability` that is 7.2% of requests failing; for `gateway-latency`, 72% of requests slow; for `notifier-delivery`, 14.4% of events dead-lettered.

**User impact.** Real and current. For the gateway, a large part of the requests of customers fail or are slow right now. For the notifier, notifications are not being recorded.

**Confirm it.** The SLOs dashboard, row of the `slo`: burn rate 1h above 14.4. In Prometheus: `slo:sli_error:ratio_rate5m{slo="<slo>"}` and `slo:sli_error:ratio_rate1h{slo="<slo>"}` are both above 14.4 times `slo:error_budget:ratio{slo="<slo>"}`.

**Likely causes on this platform.**

- A Spot node was replaced and PostgreSQL is down until its pod runs somewhere else (with the second instance, until the replica is promoted; not yet seen on a cluster). Orders is not ready; the gateway returns 502. Check `kubectl --context <CTX> -n data get cluster.postgresql.cnpg.io platform-pg` and `kubectl --context <CTX> -n data get pods`.
- The orders or payments pods were restarted or are `Pending` after a node loss: `kubectl --context <CTX> -n shop get pods`.
- A bad rollout. `kubectl --context <CTX> -n argocd get applications | grep apps-` and the revision of the last sync.
- RabbitMQ unreachable (notifier): see [notifier-broker-disconnected](#notifier-broker-disconnected).
- A fault injection left on (`FAULT_INJECTION_ENABLED`) in a service: `kubectl --context <CTX> -n shop get pods -l app.kubernetes.io/name=gateway -o yaml | grep -A1 FAULT` (the pods, so it works for the gateway Rollout too; put the service's name in the label).

**Do first.** Find which service is failing (steps above) and make it work again: wait for the node and the database if it is a replacement, restart a stuck pod, or roll back the last release ([Roll back](service-deployment.md#roll-back)). Do not scale or tune anything before you know the cause.

**Escalate** if it is not clearly recovering within 30 minutes, if the cause is the data layer and PostgreSQL does not come back (see the [data layer runbook](data-layer.md#troubleshooting)), or if you cannot find the cause.

**Recovered when.** The burn rate over 5 minutes is below 14.4 (the alert clears first, within minutes), and the 1h burn rate falls below 1 within about an hour. The ticket alerts can stay for hours after: they cover longer windows.

### slo-burn-rate-page-slow

**What it means.** The budget is burning at 6 times the allowed rate or faster, over the last 6 hours and the last 30 minutes. At that speed the whole budget is gone in about 5 days. For `gateway-availability` that is 3% of requests failing; for `gateway-latency`, 30% slow; for `notifier-delivery`, 6% dead-lettered.

**User impact.** A steady, smaller problem: some requests fail or are slow, for hours already. Less sharp than the fast page alert, but it will exhaust the budget within days.

**Confirm it.** As for the fast alert, with `ratio_rate6h` and `ratio_rate30m` above 6 times the budget. The graph `SLI over time and the target` on the SLOs dashboard shows whether it is flat or getting worse.

**Likely causes on this platform.** One route or one dependency that fails part of the time: an intermittent database connection problem (Data layer dashboard, `Connection pool`), a payments decline-or-timeout pattern, a replica that is unhealthy (two gateway replicas: one pod failing readiness), a slow node. For the notifier: a producer bug dead-lettering one kind of event.

**Do first.** Find the failing route or pod with the steps above. If one pod is bad, delete it (`kubectl --context <CTX> -n shop delete pod <name>`) and watch the burn fall. If it follows a release, roll back.

**Escalate** if the burn is not falling after a fix, or if you cannot name the route or the dependency within an hour.

**Recovered when.** The 30 minute window drops below 6 times the budget (the alert clears within minutes of the fix), and the dashboard burn rate 6h trends down.

### slo-burn-rate-ticket-fast

**What it means.** The budget is burning at 3 times the allowed rate or faster, over the last day and the last 2 hours. At that speed the budget is gone in about 10 days. For `gateway-availability` that is 1.5% of requests failing; for `gateway-latency`, 15% slow; for `notifier-delivery`, 3% dead-lettered.

**User impact.** A small share of requests is affected, for a day. Users may notice some failures; nothing is down.

**Confirm it.** `slo:sli_error:ratio_rate1d{slo="<slo>"}` and `ratio_rate2h` above 3 times the budget. If the page alert for the same `slo` is also firing, this one is hidden: handle the page alert.

**Likely causes on this platform.** A flaky dependency, a recurring job or a restart loop (`kubectl --context <CTX> -n shop get pods`: a high `RESTARTS` count), one bad route, a misconfigured timeout (`UPSTREAM_TIMEOUT_MS`, `PAYMENTS_TIMEOUT_MS`), or a Spot node that was replaced during the day.

**Do first.** The same investigation as for the page alerts, without the hurry. Write down the cause. If it is a known, accepted pattern (for example a node replacement that used part of the budget), say so on the ticket and decide whether the target or the platform should change.

**Escalate** if the cause is unknown after the working day, or the burn rate is rising.

**Recovered when.** The 2 hour window falls below 3 times the budget (the alert clears), and the SLO row on the dashboard shows the burn rate near or below 1.

### slo-burn-rate-ticket-slow

**What it means.** The budget is burning at exactly the allowed rate or faster, over the last 3 days and the last 6 hours: at this speed the budget is used up by the end of the 30 days. For `gateway-availability` that is 0.5% of requests failing; for `gateway-latency`, 5% slow; for `notifier-delivery`, 1% dead-lettered. **Prometheus keeps two days here, so this alert looks at about two days, not three.**

**User impact.** Small and long: a background level of errors or slowness that is acceptable day to day but, kept up, uses the whole budget.

**Confirm it.** `slo:sli_error:ratio_rate3d{slo="<slo>"}` and `ratio_rate6h` above the error budget `slo:error_budget:ratio{slo="<slo>"}`. On the dashboard, `Error budget remaining` is dropping.

**Likely causes on this platform.** The target may be too tight for what the platform does: PostgreSQL with one primary and Spot nodes mean a few minutes of failures after a node replacement (the replica is meant to shorten that; not yet seen on a cluster). Otherwise a low-grade bug or a dependency timing out now and then.

**Do first.** Look at the SLI over time: are there a few clear spikes (node replacements, rollouts) or a constant trickle? Spikes: decide if the cost is acceptable and, if so, change the objective in a reviewed change rather than silencing the alert. Trickle: find it in the logs by route and status.

**Escalate** if the budget would be exhausted this month and no fix is planned: that is a decision for whoever owns the objective.

**Recovered when.** The 6 hour window drops below the budget rate (the alert clears); the 3 day window clears over the next days.

## Alerts for what the SLOs cannot see

### service-target-down

**What it means.** Prometheus has not been able to scrape one of `gateway`, `orders`, `payments` or `notifier` in the `shop` namespace for 5 minutes. The label `job` (and `service`) says which, `instance` the pod address.

**User impact.** Depends on the service. If it is `gateway`, nothing can reach the order API and the burn-rate alerts cannot fire (no requests, no failures). For the others the gateway returns errors, and the burn-rate alerts of the other services are hidden while this one fires for the same service.

**Confirm it.**

```bash
kubectl --context <CTX> -n shop get pods -o wide
kubectl --context <CTX> -n shop describe pod <pod>
```

In Prometheus, Status, Targets: the error on the target (`connection refused`, timeout, 404 on `/metrics`). The query `up{namespace="shop"}` shows which are 0.

**Likely causes on this platform.** The pod is down or not ready after a Spot node replacement (`Pending` because the nodes are full, or still starting); a crash loop (`kubectl logs --previous`); the image cannot be pulled; the Service lost its endpoints (`kubectl -n shop get endpoints <service>`); or only the metrics path is broken while the service works (a `curl` through a port-forward to `/healthz` answers).

**Do first.** Get the pod running: `Pending` with `Insufficient cpu` means the nodes are full (see the capacity paragraph in [ADR-0020](../adr/0020-metrics-stack.md)); `CrashLoopBackOff` means read the previous log; `ImagePullBackOff` see [Troubleshooting](service-deployment.md#troubleshooting). Then check that requests succeed: port-forward to the gateway and create a test order ([Verify](service-deployment.md#verify)).

**Escalate** if the pod cannot start within 15 minutes, or the node group cannot add a node.

**Recovered when.** `up` is 1 for the target and the alert clears after the next evaluation. The burn-rate alerts that were hidden come back by themselves if the problem is still there.

### notifier-broker-disconnected

**What it means.** The notifier has had no connection to RabbitMQ for 10 minutes (`amqp_connected` is 0). It consumes nothing. Events wait in the queue; the notification objective sees none of them, so it does not burn.

**User impact.** Order notifications are late. They are not lost: the queue keeps them, and the notifier consumes them when it reconnects. If the broker itself lost data, events could be lost.

**Confirm it.**

```bash
kubectl --context <CTX> -n data get rabbitmqcluster platform-mq
kubectl --context <CTX> -n data get pods
kubectl --context <CTX> -n shop logs deployment/notifier --tail=50
```

The notifier log says `rabbitmq session ended, reconnecting` and the error. The Data layer dashboard, panel `Notifier connected to the broker` and `Broker metrics endpoint up`.

**Likely causes on this platform.** The RabbitMQ pod was rescheduled (a Spot node was replaced) and is starting; the broker is unreachable or refusing the credentials (the Secret `rabbitmq-auth` in `shop` is missing or out of date: `kubectl -n shop get secret rabbitmq-auth`; the generator Jobs are described in the [data layer runbook](data-layer.md#troubleshooting)); the notifier runs in the memory profile (`MESSAGING=http`) and has no broker at all, in which case this alert has no series and cannot fire.

**Do first.** If `platform-mq` is not ready, wait for the pod and the volume; if it stays down, follow the data layer runbook. If the broker is fine, restart the notifier pod (`kubectl --context <CTX> -n shop delete pod <notifier pod>`) and read why it failed to connect.

**Escalate** if the broker does not come back in 30 minutes or reports data loss.

**Recovered when.** `amqp_connected` is 1, `consumer_queue_messages{queue="main"}` falls to 0, and the alert clears. Then check the dead-letter count did not rise.

### outbox-backlog

**What it means.** The oldest order event in the orders outbox table has waited more than 5 minutes to be published (`outbox_oldest_unpublished_age_seconds`), for 10 minutes. Every orders replica reports the same table-wide value, so the alert takes the largest and fires once, with the labels `namespace` and `job` and no pod. Orders writes an event with the order change and a relay publishes it to RabbitMQ; the relay is not keeping up or cannot publish. The notifier receives nothing, so the notification objective shows no failures.

**User impact.** Orders are created and paid as normal. The notifications for them are late. Events are not lost: they stay in the table and are published in order when the relay works again.

**Confirm it.** The Data layer dashboard: `Outbox backlog`, `Outbox lag`, and `Messages published by result` (a rising `error`).

```bash
kubectl --context <CTX> -n shop logs deployment/orders --tail=100
```

Lines `outbox publish failed, will retry` with `retry_in_s` say the relay is backing off; the `error` names the failure type.

**Likely causes on this platform.** RabbitMQ is down or unreachable (then `notifier-broker-disconnected` is also firing); orders cannot publish because a queue does not exist for the routing key (the broker rejects an unroutable message: the notifier declares the queues, so a notifier that never started leaves none); the orders pod is stuck or restarting; PostgreSQL is slow.

**Do first.** Fix the broker first (see above). If the broker is fine, read the orders log for the error, restart the orders pod if the relay loop is stuck, and make sure the notifier has started once (it declares the exchange bindings). Nothing has to be done to the table: the relay catches up by itself. See [Stuck or growing outbox](data-layer.md#stuck-or-growing-outbox).

**Escalate** if the lag keeps growing after the broker is healthy.

**Recovered when.** `outbox_oldest_unpublished_age_seconds` drops to 0, `outbox_unpublished_events` falls, and the alert clears after the next evaluation.

## Alerts for scaling and capacity

These four are tickets: nothing is failing for users yet, but the platform is closer to a limit, or less able to survive a node loss, than it should be. They are defined in [`scaling-rules.yaml`](../../platform/observability/monitors/templates/scaling-rules.yaml) and tested in [`scaling-rules.test.yaml`](../../platform/observability/monitors/tests/scaling-rules.test.yaml). The numbers in the service chart are in the [chart README](../../deploy/helm/README.md#replicas-budgets-and-autoscaling).

### hpa-at-max-replicas

**What it means.** An autoscaler in `shop` (the gateway or orders) has wanted its maximum number of replicas for 15 minutes (`kube_horizontalpodautoscaler_status_desired_replicas` is at `kube_horizontalpodautoscaler_spec_max_replicas`). The label `horizontalpodautoscaler` says which. The maximum is 4 in the data profile.

**User impact.** None yet if latency is fine. The service cannot add pods, so more load means slower or failing requests, and the SLO alerts will follow.

**Confirm it.**

```bash
kubectl --context <CTX> -n shop get hpa
kubectl --context <CTX> -n shop describe hpa <name>
kubectl --context <CTX> -n shop top pods
```

`describe` shows the current and target CPU utilisation, the events and whether the autoscaler is able to scale (`AbleToScale`, `ScalingActive`). The **Sample services** dashboard shows the request rate. The utilisation is measured against the CPU request (20m for the gateway, 50m for orders), so a small absolute load already counts.

**Likely causes on this platform.** A real increase in traffic; a retry storm or a loop upstream (look at the request rate of the caller); a slow dependency that keeps requests open longer (PostgreSQL, payments); a request that is too low for the work the pod does, which makes the utilisation high at a low load.

**Do first.** Decide whether the load is real. If it is and the cluster has room (the **Cluster capacity** dashboard), raise `autoscaling.maxReplicas` in `deploy/helm/values/<service>-data.yaml` through a pull request. If it is a fault upstream, fix that. If pods are Pending, see [pods-pending](#pods-pending): the autoscaler may want more than it gets.

**Escalate** if the SLO alerts for the service are also firing.

**Recovered when.** The desired replicas fall below the maximum. The autoscaler waits five minutes before it scales down.

### pod-disruption-budget-blocked

**What it means.** A disruption budget in `shop` has allowed no disruption for 30 minutes (`kube_poddisruptionbudget_status_pod_disruptions_allowed` is 0). A service has a budget only when it runs more than one replica, and with all its pods healthy the budget allows one (`maxUnavailable: 1`). Zero means a pod is already unavailable.

**User impact.** The service runs on fewer pods than it should. The next voluntary disruption (a node drain, a Spot replacement, a rolling update of the nodes) is refused or, if it is not, takes the service down.

**Confirm it.**

```bash
kubectl --context <CTX> -n shop get pdb
kubectl --context <CTX> -n shop get pods -o wide
kubectl --context <CTX> -n shop describe pod <pod that is not ready>
```

**Likely causes on this platform.** A pod is not ready (a failing readiness probe, a crash loop, a dependency that is down: the orders pod is not ready without PostgreSQL); a pod is Pending (see [pods-pending](#pods-pending)); the autoscaler is scaling down or up and the new pods have not started.

**Do first.** Find the pod that is not ready and fix that. Do not delete the budget to make a drain pass: it is the budget doing its job. It is not rendered for a service on a single replica (the notifier, and the others in the memory profile), so an alert for one of those is a sign that the chart has been changed.

**Escalate** if a node drain is waiting on it.

**Recovered when.** All pods of the service are ready and the budget allows one disruption again.

### pods-pending

**What it means.** A pod in `shop` or `data` has been in the phase `Pending` for 10 minutes (`kube_pod_status_phase`). The label `pod` says which. The scheduler has not placed it, or its image has not been pulled.

**User impact.** Depends on the pod. A scale-out that does not happen, a PostgreSQL replica that is missing (then also [postgres-instances-not-ready](#postgres-instances-not-ready)), a Job that blocks a sync.

**Confirm it.**

```bash
kubectl --context <CTX> -n <namespace> describe pod <pod>
kubectl --context <CTX> get nodes
kubectl --context <CTX> describe nodes | grep -A8 'Allocated resources'
```

The events at the end of `describe pod` say why: `Insufficient cpu` or `Insufficient memory`, `node(s) had volume node affinity conflict` (the volume of a PostgreSQL instance is in another zone), `didn't match pod anti-affinity rules` (only with the required type used by the high availability profile), `ImagePullBackOff` or `ErrImagePull` (the image or its pull secret).

**Likely causes on this platform.** The cluster is full: three small Spot nodes hold the data layer, the observability stack, Kyverno and the services. A Spot node was reclaimed and its pods wait for room. The pod has a higher priority than others and cannot preempt them, or it can: pods in `shop` rank below the data layer and above the observability stack, so a Pending service pod can push out observability pods but never the database.

**Do first.** For a capacity cause, look at the **Cluster capacity** dashboard and either wait for the replacement node or lower what is requested (a smaller maximum for an autoscaler). For a volume in another zone, the instance has to start in the zone of its volume; if that zone has no node, add one there. For an image, check the tag and digest in `deploy/helm/values/images.yaml` against the registry.

**Escalate** if a database pod is Pending for more than 30 minutes.

**Recovered when.** The pod is Running.

### postgres-instances-not-ready

**What it means.** Fewer PostgreSQL pods are ready than the cluster has volumes for, for 10 minutes. The standard profile runs two instances (`platform-pg-1` and `platform-pg-2`: a primary and an asynchronous replica); a cluster of one instance is down when its pod is not ready. CloudNativePG exports no metric for the number of instances the Cluster asks for, so the rule counts ready pods (`kube_pod_status_ready`) against the volume claims named like the pods (`kube_persistentvolumeclaim_info`): a claim stays when its pod is gone.

**User impact.** With one of two instances down there is no replica to fail over to. If the primary is the one that is down, writes stop until it or the replica is back: orders cannot be created, and the gateway returns errors (see [service-target-down](#service-target-down) and the SLO alerts). With both down the database is down.

**Confirm it.**

```bash
kubectl --context <CTX> -n data get cluster.postgresql.cnpg.io platform-pg
kubectl --context <CTX> -n data get pods -l cnpg.io/cluster=platform-pg -o wide
kubectl --context <CTX> -n data describe pod <pod that is not ready>
kubectl --context <CTX> -n data logs <pod> -c postgres --tail=50
```

The Cluster status shows the primary, the ready instances and the phase (for example `Failing over`, `Switchover in progress`, `Waiting for the instances to become active`). The **Data layer** dashboard shows the PostgreSQL metrics.

**Likely causes on this platform.** A Spot node was reclaimed and the pod, or its volume, waits for another node (see [pods-pending](#pods-pending)); a rolling update or a switchover that is slow; the replica is rebuilding after a failover (the operator clones it from the primary, which takes longer with more data); the two instances were on the same node and both went with it (the dev profile prefers separate nodes and does not require them).

**Do first.** Let the operator work: it restores the replica by itself and promotes it if the primary is gone. Watch the Cluster status. If a pod is Pending, fix the cause there. Do not delete volume claims to make a pod start: a claim is the instance's data. Replication is asynchronous, so after a failover the new primary can be missing the last transactions of the old one; if that matters, tell the owners of the services before they write again.

**Escalate** if the database has no primary for 15 minutes, or if the status says the cluster cannot recover a replica.

**Recovered when.** `kubectl -n data get cluster.postgresql.cnpg.io platform-pg` shows `Cluster in healthy state` with all instances ready.

## Alerts for the platform's machinery

These four are tickets: a container that keeps crashing, Argo CD not applying what is in Git, and Alertmanager not delivering. None of them means that users are failing now; when they are, the SLO alerts and `ServiceTargetDown` page as well. They are defined in [`platform-rules.yaml`](../../platform/observability/monitors/templates/platform-rules.yaml) and tested in [`platform-rules.test.yaml`](../../platform/observability/monitors/tests/platform-rules.test.yaml). The Argo CD alerts read the metrics of the application controller, which the monitors chart scrapes with a PodMonitor (`gitops.argocd` in its values).

### pod-crash-looping

**What it means.** A container in one of the namespaces the platform deploys into (`shop`, `data`, `observability`, `argocd`, `argo-rollouts`, `kyverno`, `external-secrets`, `cnpg-system`, `rabbitmq-system`, `cert-manager`, `external-dns`) has been in `CrashLoopBackOff` for 15 minutes (`kube_pod_container_status_waiting_reason`). The labels `namespace`, `pod` and `container` say which. It starts, exits, and the kubelet waits longer before each restart, up to five minutes.

**User impact.** Usually none yet: the services have two replicas, and the controllers tolerate a restart. A crash loop of the only ready pod of a service also fires `ServiceTargetDown`, which pages.

**Confirm it.**

```bash
kubectl --context <CTX> -n <namespace> get pod <pod>
kubectl --context <CTX> -n <namespace> logs <pod> -c <container> --previous --tail=100
kubectl --context <CTX> -n <namespace> describe pod <pod>
```

`--previous` is the log of the container that crashed; the current one has only just started. `describe` shows the last state (`Exit Code`, `Reason: OOMKilled` or `Error`) and the events. The Logs dashboard has the earlier lines, which outlive the pod.

**Likely causes on this platform.** A release with a bug or a missing setting (the first restart is right after a sync); a Secret that is not there yet or has the wrong key (a service started before its ExternalSecret or copy Job made it); a memory limit too small (`OOMKilled`); a dependency it checks at start and exits on (PostgreSQL, RabbitMQ); a read-only root filesystem the image writes to.

**Do first.** Read the previous log and the last state. A bad release: roll it back ([Roll back](service-deployment.md#roll-back)). A missing Secret: see the [secrets runbook](secrets.md#read-an-externalsecret-error). `OOMKilled`: raise the limit in the values in Git, not by hand (Argo CD puts a hand edit back). Do not delete the pod to "fix" it: the new one crashes the same way, and the previous log is gone with it.

**Escalate** if a controller of the platform (Argo CD, the Prometheus Operator, CloudNativePG, Kyverno) is the one crashing: what it manages is not reconciled while it is down.

**Recovered when.** The container stays `Running` with the restart count no longer going up, and the alert clears about five minutes later (the expression looks back five minutes).

### argo-cd-sync-failed

**What it means.** A sync of an Argo CD Application ended `Failed` or `Error` in the last 30 minutes (`argocd_app_sync_total` with `phase` `Failed` or `Error`, not counting dry runs). The label `name` is the Application. Part of what is in Git was not applied. The alert stays for the 30 minutes after the failure even if a later sync succeeded, because the counter cannot say that; check the Application before working on it.

**User impact.** None by itself: what ran before the sync keeps running. A release, a fix or a policy in that revision is not in the cluster.

**Confirm it.**

```bash
kubectl --context <CTX> -n argocd get application <name>
kubectl --context <CTX> -n argocd get application <name> -o jsonpath='{.status.operationState.phase}{"\n"}{.status.operationState.message}{"\n"}'
```

The message names the resource that failed and why. In the UI, the Application's **Sync status** panel shows the same, with the result of each resource. The operation state is replaced by the next sync, so read it before you retry.

**Likely causes on this platform.** A manifest the API server rejects (a field the CRD of the installed version does not know, an immutable field changed, such as a selector); a Kyverno policy in Enforce that denies it (Audit only warns); a CRD not installed yet because its Application has a later sync wave or did not sync; the AppProject does not allow the kind or the namespace; a hook Job that failed.

**Do first.** Read the message. Fix the manifest in Git: a revert of the commit is the quickest. A resource rejected for an immutable field must be deleted and recreated, which Argo CD does only with `Replace=true`; decide that on purpose, not as a retry. To retry by hand, use the steps in the [Argo CD runbook](argocd.md#recover-a-stuck-operation), which keep the sync options of the Application.

**Escalate** if the Application is one of the platform's own (observability, data, security) and the failure keeps a dependency from being applied.

**Recovered when.** The next sync is `Succeeded`, the Application is `Synced`, and the alert clears 30 minutes after the last failure.

### argo-cd-application-unhealthy

**What it means.** An Argo CD Application has been `OutOfSync` or `Degraded` for 30 minutes (`argocd_app_info`). Every Application here syncs automatically, so `OutOfSync` that long means Git is not being applied, and `Degraded` means a resource it manages reports a failure. The label `name` says which; the alert does not say which of the two, because a move from one to the other should not reset it.

**User impact.** Depends on the Application. `Degraded` for the gateway Rollout is an aborted canary (`RolloutAborted` fires too), with the stable version still serving. `Degraded` for a database or the broker affects the services that use it.

**Confirm it.**

```bash
kubectl --context <CTX> -n argocd get application <name> -o jsonpath='{.status.sync.status} {.status.health.status}{"\n"}{.status.health.message}{"\n"}'
kubectl --context <CTX> -n argocd get application <name> -o jsonpath='{range .status.resources[?(@.health.status!="Healthy")]}{.kind}/{.name} {.health.status} {.status}{"\n"}{end}'
```

The second command lists the resources that are not healthy or not in sync.

**Likely causes on this platform.** A sync that keeps failing (`argo-cd-sync-failed` fires as well); a field the cluster changes after the apply that Git does not have, so the diff never closes (an operator default, a mutating webhook); a pod that does not become ready (a Deployment past its progress deadline is `Degraded`); an aborted canary; a PersistentVolumeClaim that does not bind.

**Do first.** For `OutOfSync`, first look for an operation that hangs in `Retrying` ([recover a stuck operation](argocd.md#recover-a-stuck-operation)). Then open the diff in the UI (**App diff**) and see which field differs; a field the cluster sets belongs in `ignoreDifferences` of the ApplicationSet, in Git. For `Degraded`, go to the resource that is not healthy and its own runbook section (`pods-pending`, `pod-crash-looping`, the [progressive delivery](progressive-delivery.md#alerts) sections).

**Escalate** if a platform Application stays `Degraded` and the cause is in a chart you do not own.

**Recovered when.** The Application is `Synced` and not `Degraded`, and the alert clears after the next evaluation.

### alertmanager-notifications-failing

**What it means.** Alertmanager has failed to deliver notifications to an integration for 15 minutes (`alertmanager_notifications_failed_total`). The label `integration` says which kind (`webhook`, `email`, and so on). Today the only integration with a target is the webhook of the remediation service, where that runs ([remediation runbook](remediation.md)); the `page` and `ticket` receivers are empty, so they cannot fail.

**User impact.** None directly. Alerts routed to that integration are not arriving: with the remediation webhook, no snapshots are recorded.

**Confirm it.**

```bash
kubectl --context <CTX> -n observability logs alertmanager-kube-prometheus-stack-alertmanager-0 -c alertmanager --tail=100 | grep -i notify
```

The log names the receiver, the integration and the error. In Prometheus: `sum by (integration, reason) (rate(alertmanager_notifications_failed_total[15m]))`.

**Likely causes on this platform.** The remediation service is down or not ready (`pod-crash-looping` or its pod `Pending`); a network policy change that blocks Alertmanager from the receiver; later, with a real receiver, a wrong or expired credential or an outage of the outside service.

**Do first.** Fix the receiver, not Alertmanager. For the remediation webhook: check its pod and the policy `alertmanager → remediation:8080` ([network policy runbook](network-policies.md)). Alertmanager retries each notification on its own, so nothing has to be resent.

**Escalate** when a people receiver exists and this alert concerns it.

**Recovered when.** The failure rate is 0 for a few minutes and the alert clears.

**Known limit: Alertmanager cannot reliably alert about itself.** This alert is delivered by the same Alertmanager. It reaches someone only when the failing integration is not the one that carries it, and not at all when Alertmanager is down, its pod is `Pending`, or its configuration is broken. With no people receiver yet ([ADR-0023](../adr/0023-slos-and-alerting.md)), it is visible only in the Prometheus and Alertmanager UIs. The standard answer is a dead man's switch: an alert that always fires (`Watchdog`, `expr: vector(1)`), routed with a short `repeat_interval` to a heartbeat service outside the cluster that expects it every few minutes and pages a person, by its own path, when it stops. That needs an outside service and its credential in Parameter Store, both of which come with the decision on routing alerts to people, and it is not in place.

## Alerts for progressive delivery

Seven tickets for the canary rollout of the gateway and the Argo Rollouts controller: `RolloutAborted`, `RolloutDegraded`, `RolloutPausedTooLong`, `AnalysisRunFailed`, `AnalysisRunError`, `RolloutsControllerDown` and `RolloutsControllerNotReconciling`. They are defined in [`delivery-rules.yaml`](../../platform/observability/monitors/templates/delivery-rules.yaml) and tested in [`delivery-rules.test.yaml`](../../platform/observability/monitors/tests/delivery-rules.test.yaml). They have their own sections, with the first three things to check, in the [progressive delivery runbook](progressive-delivery.md#alerts). They exist only on a cluster with the controller.

## After an incident

- Write down what happened, the time, the cause and what you did, in `docs/postmortems` if it used a good part of the budget.
- Check the error budget on the SLOs dashboard. If it is below zero, the policy in `docs/slo` applies.
- If an alert was noisy, or silent when it should have fired, change the rule or the target in a reviewed change. The rules are tested ([ADR-0023](../adr/0023-slos-and-alerting.md)): add a case to `platform/observability/monitors/tests/slo-rules.test.yaml`.
