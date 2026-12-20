# Remediation service

How to run, read, stop and remove the read-only remediation service. The decision and its limits are in [ADR-0030](../adr/0030-automated-remediation.md), what each alert's snapshot holds in the [catalogue](../remediation/catalogue.md), and the code in [`apps/remediation`](../../apps/remediation).

**None of this has run on a cluster.** The service has been tested against a fake API server, the chart has been rendered, its RBAC compared with the ADR, the network policies evaluated as a flow matrix and the Alertmanager routing tested with `amtool`, all offline. The first apply is a first-time check; the steps are 20 to 25 of the [apply session](progressive-delivery.md#remediation-checks-first-time-after-the-checks-above-and-before-the-teardown-of-step-15). In every command `<EKS_CONTEXT>` is the context of the cluster.

## What it does and does not do

It does:

- receive the 17 **assist** alerts of the catalogue from Alertmanager, on top of their usual page or ticket receiver (the routing is the same as before for every alert);
- for each firing alert, read the objects involved from the Kubernetes API (get and list only) and write a **snapshot**: the alert, ready PromQL and LogQL for the 15 minutes either side of it, and a short summary of each object and of the recent events;
- write a **decision record** for every alert it is sent, including each reason for doing nothing.

It does not:

- change anything. It has no write verb, so there is no restart, scale, delete, rollback or retry;
- read Secrets, ConfigMaps (other than its kill switch), logs, Prometheus or Loki. A snapshot holds the queries, so a person runs them;
- page anyone or send anything out of the cluster. Its records are log lines on its own standard output, and its only network egress is DNS and the Kubernetes API;
- act on the four **never** alerts or on any alert outside the catalogue. Those are recorded as `ignored` and nothing else;
- keep anything. Loki keeps the records for 48 hours (its `retention_period`), in an `emptyDir` unless Loki's persistent values are on.

It starts in **dry-run**: the snapshot lists what it would read and reads nothing. `active` is a deliberate change in Git (see [Modes](#modes-and-the-kill-switch)).

## Reading a snapshot in Grafana

Open **Explore**, pick the Loki data source and use these queries. Every record has the labels `namespace="observability"`, `container="remediation"` (and `app`, `service`, `service_name` = `remediation`), and its JSON fields become labels with `| json`.

Find the snapshot of an alert from its fingerprint. Alertmanager shows the fingerprint on the alert; it is also in the decision records.

```logql
{namespace="observability", container="remediation"} | json | alert_fingerprint="4f2c1a9e0b7d3c55"
```

Every decision in the last hours, one line each:

```logql
{namespace="observability", container="remediation"} | json | record="decision" | line_format "{{.alertname}} {{.decision}} {{.reason}} {{.target}} {{.snapshot_id}}"
```

The parts of one snapshot, in order (the `part` field counts them from 1):

```logql
{namespace="observability", container="remediation"} | json | record="snapshot" | snapshot_id="9c0e5b7a12f4d6e8"
```

Why nothing was taken, counted by reason over a day (switch Explore to a metric query):

```logql
sum by (reason) (count_over_time({namespace="observability", container="remediation"} | json | record="decision" | decision=~"skipped|ignored|refused|rejected" [24h]))
```

Snapshots that are incomplete (a read failed, timed out, was refused or was cut):

```logql
{namespace="observability", container="remediation"} | json | record="decision" | decision=~"partial|failed" or truncated="true"
```

How to read a snapshot:

1. **`alert`:** the labels, annotations, start time and generator URL, as Alertmanager sent them.
2. **`queries`:** the PromQL and LogQL for the window, ready to paste into Explore, plus notes. The PromQL is, for example, the SLI of the service over the window, or the CPU requested per node for a Pending pod. The LogQL is the error lines of the pods involved, and goes back up to the 48 hours that Loki keeps (a crash loop's previous container included). A note says when a log is not in Loki, which is the case for the Argo Rollouts controller.
3. **`plan`** (dry-run only): each read it would have made, as `GET` or `LIST` with the API path.
4. **one part per read** (active only), named after what it holds, for example `pods/shop`, `events/shop`, `rollout`, `autoscaler` or `claim/<name>`. Each holds a summary of the object: phase and conditions, ready and restart counts, container waiting and terminated reasons, image references, replicas, the selector, the node, and so on. Never environment, arguments, annotations or data. Events are the newest 50 in the window about the objects involved.

The decision record lists every read under `reads`, with its outcome:

| Outcome | Meaning |
| --- | --- |
| `ok`, `absent` | read; `absent` is an optional object that does not exist |
| `error` | the API answered with an error or did not answer in time |
| `refused` | checked before the call, or on what came back, and not kept (outside the namespace, wrong name or labels) |
| `skipped_budget`, `skipped_size`, `skipped_limit` | not made: the time budget ran out, the snapshot reached its size limit, or the snapshot reached 16 reads |

`dropped` counts objects left out by the window or the involved-object filter. `incomplete` on a list part means there were more objects than one page (`LIST_LIMIT`).

The metrics are in Prometheus: `remediation_snapshots_total`, `remediation_skipped_total`, `remediation_errors_total`, `remediation_snapshot_duration_seconds`, `remediation_kill_switch_engaged`, `remediation_mode` (the [README](../../apps/remediation/README.md#metrics) lists their labels).

## Modes and the kill switch

The mode is `mode` in [`platform/observability/remediation/values.yaml`](../../platform/observability/remediation/values.yaml): `off` (record each alert, read nothing), `dry-run` (the default) or `active`. Change it in Git like any other value; Argo CD rolls the pod. Go from `dry-run` to `active` only after the dry-run records have been read for a while and the plans look right.

### Switch to active for a session, and back

The default stays `dry-run`. There is no in-cluster setting for the mode that Argo CD leaves alone: `kubectl set env` or an edit of the Deployment is put back by self-heal within seconds, and a Helm parameter on the Application is put back by the ApplicationSet. The ApplicationSet tracks `main`, so the switch is a pull request to `main`, and so is the way back.

1. **To active.** In a branch, change `mode: dry-run` to `mode: active` in [`platform/observability/remediation/values.yaml`](../../platform/observability/remediation/values.yaml) and nothing else. Open a pull request; the observability checks render the chart with it. Merge it.
2. **Let Argo CD pick it up.** It polls the repository every three minutes; to not wait:

    ```bash
    kubectl --context <EKS_CONTEXT> -n argocd annotate application observability-remediation-in-cluster argocd.argoproj.io/refresh=normal --overwrite
    ```

3. **Check it took.** The Deployment is `Recreate`, so the old pod stops first. Expected: the new pod's first log line is `starting` with `mode=active`, and `remediation_mode{mode="active"}` is 1 in Prometheus.

    ```bash
    kubectl --context <EKS_CONTEXT> -n observability rollout status deploy/remediation
    kubectl --context <EKS_CONTEXT> -n observability logs deploy/remediation | grep -m1 starting
    ```

4. **Back to dry-run, before the session ends.** Revert the pull request of step 1, merge the revert, refresh as in step 2, and check for `mode=dry-run` as in step 3. Do this before the teardown: `main` is what the next cluster starts from, and it must start in `dry-run`.

The kill switch stays available the whole time and needs no Git change.

**The kill switch** stops everything except the records, at once, with no change in Git:

```bash
kubectl --context <EKS_CONTEXT> -n observability create configmap remediation-stop
```

Its contents do not matter. The service reads it on every webhook request and again just before each snapshot. While it exists every assist alert is recorded as `skipped` with reason `kill_switch`, `remediation_kill_switch_engaged` is 1, and no read is made. Argo CD does not remove it, because it is not in Git. To resume:

```bash
kubectl --context <EKS_CONTEXT> -n observability delete configmap remediation-stop
```

If the service cannot read the ConfigMap (the API is down or slow, or its Role is missing) it acts as if it were there: the reason is `kill_switch_unreadable` and `remediation_errors_total{kind="kill_switch"}` goes up. A steady stream of those means the API or the RBAC is broken, not that someone stopped it.

## Pin the digest after the first release

The first push to `main` that changes `apps/remediation` publishes the image. A change to the `images` workflow file rebuilds every image, so the first publish may list all five. Then, as for the other services ([releasing images](releasing-images.md#release-end-to-end)):

1. Read the `Publish summary` job of the `images` run on `main`. It gives the tag (the full commit SHA) and the digest of each image that passed the scan, the signature, the SBOM, the provenance and their verification. A service with no digest there failed one of those steps and must not be pinned.
2. Write the digest with the helper, diff first. To release only this service, give only its digest: the four services keep theirs, and they are pulled by digest, so the new tag does not move them.

    ```bash
    ./scripts/update-image-values.sh --dry-run --tag <full commit SHA> --digest remediation=sha256:<digest>
    ./scripts/update-image-values.sh --tag <full commit SHA> --digest remediation=sha256:<digest>
    ```

    The diff changes the `tag:` line and adds `remediation: sha256:...` under `digests:`, nothing else.
3. Check before the pull request:

    ```bash
    ./scripts/verify-image.sh remediation
    ./scripts/verify-image.sh all
    helm template remediation platform/observability/remediation -f deploy/helm/values/images.yaml | grep 'image:'
    ```

    Expected: the three cosign checks pass for the pinned digest (signature, SBOM, provenance, all from the `images` workflow on `main`); `all` now checks remediation instead of reporting it as not pinned; the rendered image is `ghcr.io/<owner>/remediation:<full commit SHA>@sha256:<digest>`.
4. Open a pull request with the change to `images.yaml`; the `deploy` and observability workflows render it. After the merge, on a cluster with the remediation label:

    ```bash
    ./scripts/bootstrap-argocd.sh <the flags you use> --enable-remediation --dry-run
    kubectl --context <EKS_CONTEXT> -n observability get pods -l app.kubernetes.io/name=remediation
    kubectl --context <EKS_CONTEXT> -n observability get pods -l app.kubernetes.io/name=remediation \
      -o jsonpath='{.items[0].status.containerStatuses[0].imageID}{"\n"}'
    ```

    Expected: no warning about a missing remediation digest; the pod `Running` and 1/1 instead of `ImagePullBackOff`; the image ID ending in the pinned digest; and the first log line `starting` with `mode=dry-run`.

## Test it

A test alert sent straight to Alertmanager follows the real path: Alertmanager to the webhook through the network policy, the service, the records to Loki through Alloy. It uses a pod name that does not exist, so even in `active` mode the reads find nothing.

```bash
kubectl --context <EKS_CONTEXT> -n observability port-forward svc/kube-prometheus-stack-alertmanager 9093:9093
```

In another terminal (the alert ends by itself after five minutes):

```bash
ENDS="$(date -u -v+5M +%Y-%m-%dT%H:%M:%SZ 2> /dev/null || date -u -d '+5 min' +%Y-%m-%dT%H:%M:%SZ)"
curl -s -X POST -H 'Content-Type: application/json' http://localhost:9093/api/v2/alerts \
  -d '[{"labels": {"alertname": "PodsPending", "severity": "ticket", "namespace": "shop", "pod": "remediation-test-1"},
        "annotations": {"summary": "remediation test"}, "endsAt": "'"$ENDS"'"}]'
```

After the route's 30-second wait, the second query above shows `PodsPending dry_run`, and the snapshot has the parts `alert`, `queries` and `plan`. Sending it again with the same labels gives `skipped` (`already_done`); change `pod` to test again. The alert also reaches the `ticket` receiver, which sends nowhere.

## When it misbehaves

- **No record at all for an alert that fired.** Look in order:
  - Alertmanager's notifications: `alertmanager_notifications_failed_total{integration="webhook"}` in Prometheus, or the Alertmanager log.
  - The pod and its log: `kubectl -n observability get pods -l app.kubernetes.io/name=remediation` and `logs deploy/remediation`.
  - Alloy: `kubectl -n observability logs deploy/alloy -c alloy`.

  A pod in `ImagePullBackOff` means the digest is not pinned yet (see [Pin the digest after the first release](#pin-the-digest-after-the-first-release)). This is harmless, and the other routes are unaffected.
- **Too many snapshots, or load on the API server.** Engage the kill switch first. Each snapshot makes at most 16 reads of at most 200 objects. They are limited to 6 a minute and 60 an hour overall, 6 an hour per alert name, and one per alert and target every 30 minutes. If that is still too much, lower `SNAPSHOTS_PER_MINUTE` or `LIST_LIMIT` in `settings` of the values, or set `mode: off`.
- **Snapshots `partial` or `failed`.** The `reads` of the decision record name the calls and the errors. `error` with a 403 means the RBAC differs from the ADR, which the offline check should have caught. A timeout means the API was slow: `API_CALL_TIMEOUT_MS` and `SNAPSHOT_BUDGET_MS` bound it, and the rest of the snapshot is `skipped_budget`.
- **`truncated` records.** A part was longer than `MAX_LINE_BYTES` or the snapshot reached `MAX_SNAPSHOT_BYTES`. The decision says which, and the queries part is always first, so the PromQL and LogQL survive.
- **The pod restarts.** Its guardrails are in memory, so a restart forgets which episodes it has seen; the rate limits still hold. The startup log names any bad setting (exit status 2).
- **Something it should not do.** It cannot write. If a record shows a read it should not make, or an object it should have refused, engage the kill switch, keep the records (Loki drops them after 48 hours) and treat it as a bug in `internal/catalogue`.

## Turning it off and teardown

- **For a while:** the kill switch, or `mode: off` in Git.
- **For good on a cluster:** run `scripts/bootstrap-argocd.sh` again without `--enable-remediation`. The label becomes `false`, the ApplicationSet deletes the Application, and its finalizer removes the Deployment, the Service, the ServiceMonitor, the ServiceAccount and the ClusterRole and Role with their bindings. The stack switches back to `values-remediation-false.yaml`, so Alertmanager loses the route and the receiver. Delete the `remediation-stop` ConfigMap if you created it. The records stay in Loki until they age out.
- **Cluster teardown:** `scripts/teardown-prep.sh` removes the label `platform.example/remediation` with the others in its first step, and waits for the `observability-*` Applications, this one included, to be deleted. Nothing of it is outside the cluster: no volume, no load balancer, no cloud resource.
