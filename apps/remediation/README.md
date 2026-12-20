# remediation

Read-only diagnostics for platform alerts (Go). Alertmanager posts the assist alerts of the [remediation catalogue](../../docs/remediation/catalogue.md) to this service. For each firing alert it reads the state of the objects involved from the Kubernetes API and writes a **snapshot** as JSON lines on standard output. Alloy ships those lines to Loki, where they can be searched in Grafana. **It changes nothing in the cluster.** It has no write verb and cannot read Secrets or logs. It reads neither Prometheus nor Loki: a snapshot holds ready PromQL and LogQL for a person to run. The decision is [ADR-0030](../../docs/adr/0030-automated-remediation.md); operating it is in the [remediation runbook](../../docs/runbooks/remediation.md).

It is not one of the sample services. It is a platform component in the `observability` namespace, deployed by its own chart ([`platform/observability/remediation`](../../platform/observability/remediation)), not by `deploy/helm`. It shares the services' build, test, image, signing and verification path.

## Why Go

- **The static binary.** It runs on `distroless/static` with no shell or interpreter, as the gateway and the notifier do. A tool that holds a cluster-wide read token should be small and have little in it.
- **Plain HTTP for the API.** The standard library talks to the API server as a GET-only client with a fixed timeout per call and a size limit per response, without a Kubernetes client library. Only the reads the code names can be made, and a test can replace the API server with an `httptest` server.
- **Shared code.** The repository already has Go code (gateway, notifier) to copy and keep alike: logging, metrics, drain and graceful shutdown.
- **Python was the alternative.** orders would have been the model. It was not chosen because it would add a runtime and a dependency lock to a pod that needs neither.

## Endpoints

| Port | Method and path | Description |
| --- | --- | --- |
| 8080 (`PORT`) | `POST /v1/alerts` | The Alertmanager webhook (payload version 4). Answers `200` with `{"status": "accepted", "alerts": n, "queued": n}` once every alert is decided, before the snapshots are taken. `400` for a payload that is not valid, `413` for a body over `MAX_BODY_BYTES`, `415` for a content type other than JSON, `503` while shutting down (Alertmanager retries). Every answer is a decision record, never a crash |
| 8081 (`OPS_PORT`) | `GET /healthz`, `GET /readyz`, `GET /metrics` | `/healthz` is the process only. `/readyz` checks that the service account token can be read. Only Prometheus may reach this port, and only Alertmanager may reach 8080 (network policies) |

## What it does with an alert

Every alert in a notification is decided on its own, in this order, and each step that stops it writes a decision record with the reason:

1. **Not valid** (status, fingerprint, name, labels, times or sizes out of bounds): `rejected`, `invalid_alert`.
2. **Resolved:** `ignored`, `resolved`, with how long it lasted.
3. **Not an assist alert:** `ignored`, with `not_assist` for the four `never` alerts and `unknown_alert` for any other.
4. **Kill switch present, or unreadable:** `skipped`, `kill_switch` or `kill_switch_unreadable`. The ConfigMap is read on every request, before any alert is decided.
5. **Mode off:** `skipped`, `mode_off`.
6. **Labels outside the catalogue** (a namespace outside `shop`, `data`, `argo-rollouts` or `observability`, or a name that is not a valid object name): `refused`, `out_of_scope`.
7. **Guardrails:** `skipped` with `already_done` (this firing episode already has a snapshot), `cooldown` (same alert and target within `TARGET_COOLDOWN_SECONDS`), `alert_rate_limited` (`ALERT_SNAPSHOTS_PER_HOUR` for one alert name), `rate_limited` (`SNAPSHOTS_PER_MINUTE` or `SNAPSHOTS_PER_HOUR` overall) or `queue_full`.
8. **Queued.** A worker reads the kill switch again, then writes the snapshot:
   - in `dry-run`, the alert, the queries and the list of reads it would make, with no read;
   - in `active`, the reads themselves.

   The decision is `dry_run`, `done`, `partial` (some reads failed or were cut) or `failed` (every read failed).

The reads are the ones [`internal/catalogue`](internal/catalogue) lists for each alert. Each is a GET or LIST on one of the seventeen kinds of the RBAC. Each is checked before it is made (kind, namespace, a label selector or name). Each is checked again on what comes back: an object outside the namespace, with the wrong name or labels, or an event about another object is dropped and counted as refused. Objects are summarised by a list of fields for their kind, so no container environment, command, annotation or `data` is ever copied.

## Guardrails

| Guardrail | Where | Setting |
| --- | --- | --- |
| Dry run first | The chart starts it in `dry-run`; `off` records the alerts and reads nothing | `REMEDIATION_MODE` |
| Kill switch | The ConfigMap `remediation-stop` in its namespace, read on every webhook request and again before each snapshot. Present means skip; an error or timeout reading it counts as present (fails closed) | `KILL_SWITCH_CONFIGMAP` |
| One snapshot per firing | The episode is the fingerprint and start time, remembered for a day | `EPISODE_MEMORY_SECONDS` |
| Cooldown per alert and target | The target is the object the alert is about (for example `shop/service/orders`) | `TARGET_COOLDOWN_SECONDS` |
| Rate limit per alert and overall | Sliding windows of one minute and one hour | `ALERT_SNAPSHOTS_PER_HOUR`, `SNAPSHOTS_PER_MINUTE`, `SNAPSHOTS_PER_HOUR` |
| Timeout on every API call | Its own deadline for each GET or LIST, inside the snapshot's | `API_CALL_TIMEOUT_MS` |
| Time budget per snapshot | Reads not started when it runs out are recorded as `skipped_budget` | `SNAPSHOT_BUDGET_MS` |
| Reads per snapshot | At most 16, including reads that follow from earlier ones | fixed |
| Size per line and per snapshot | A part over the line limit is cut and marked `truncated`; parts after the snapshot limit are not written (`skipped_size`) | `MAX_LINE_BYTES`, `MAX_SNAPSHOT_BYTES` |
| Size per API response and per request | A response or body over the limit is an error, not read into memory | `MAX_RESPONSE_BYTES`, `MAX_BODY_BYTES` |
| Audit | A decision record for every alert, including every reason for doing nothing | always |

The guardrails are held in memory, so the chart runs one replica with the `Recreate` strategy. A restart forgets them: the next firing of an alert that already has a snapshot takes another one, which the rate limits still bound.

## Output

Every line is a JSON object with `timestamp`, `level`, `message`, `service` (`remediation`) and `record`:

| `record` | Other stable fields | Meaning |
| --- | --- | --- |
| `decision` | `alert_fingerprint`, `alertname`, `alert_status`, `alert_starts_at`, `mode`, `decision`, `reason`, and when there is a snapshot `snapshot_id`, `target`, `reads` (one entry per read: section, call, outcome, items, refused, error, ms), `parts`, `bytes`, `truncated`, `duration_ms` | What was decided about one alert. One per alert, including the ones that were ignored |
| `snapshot` | `snapshot_id`, `alert_fingerprint`, `alertname`, `part`, `section`, `data`, `truncated` | One part of a snapshot. The first sections are `alert` (labels, annotations, times) and `queries` (the PromQL and LogQL for the window around the alert), then one per read, for example `pods/shop` or `events/shop` |

`alert_fingerprint` is the one Alertmanager shows. Ordinary log lines of the service (start, stop, errors) have no `record` field. Examples and the LogQL to find them are in the [runbook](../../docs/runbooks/remediation.md#reading-a-snapshot-in-grafana).

## Configuration

Environment variables only, all validated at start; a bad value exits with status 2 and names every problem.

| Variable | Default | Range | Description |
| --- | --- | --- | --- |
| `REMEDIATION_MODE` | `dry-run` | `off`, `dry-run`, `active` | See above |
| `PORT`, `OPS_PORT` | `8080`, `8081` | different ports | Webhook and operational ports |
| `POD_NAMESPACE` | `observability` | | Where the kill switch is looked up (the chart sets it from the pod) |
| `KILL_SWITCH_CONFIGMAP` | `remediation-stop` | | Name of the kill switch; the Role grants `get` on this name only |
| `KUBERNETES_API_URL` | `https://kubernetes.default.svc` | | API server; the token and CA come from the projected service account files |
| `API_CALL_TIMEOUT_MS` | `3000` | 100 to 30000 | Per call |
| `SNAPSHOT_BUDGET_MS` | `20000` | 500 to 120000, at least the call timeout | Per snapshot |
| `TARGET_COOLDOWN_SECONDS` | `1800` | 0 to 86400 | Per alert and target |
| `EPISODE_MEMORY_SECONDS` | `90000` | 3600 to 604800 | How long a firing episode is remembered |
| `ALERT_SNAPSHOTS_PER_HOUR` | `6` | 1 to 600 | Per alert name |
| `SNAPSHOTS_PER_MINUTE`, `SNAPSHOTS_PER_HOUR` | `6`, `60` | per hour at least per minute | Overall |
| `QUEUE_SIZE`, `WORKERS` | `32`, `2` | 1 to 1000, 1 to 8 | Snapshots waiting and in progress |
| `LIST_LIMIT` | `200` | 10 to 500 | Objects per LIST (one page; the rest is recorded as incomplete) |
| `MAX_LINE_BYTES` | `8192` | 1024 to 16000 | Below the 16 KiB at which the container runtime splits a log line |
| `MAX_SNAPSHOT_BYTES` | `65536` | 8192 to 1048576, at least the line limit | All parts of one snapshot |
| `MAX_BODY_BYTES`, `MAX_RESPONSE_BYTES` | 1 MiB, 8 MiB | | Webhook body, API response |
| `LOG_LEVEL`, `DRAIN_SECONDS`, `SHUTDOWN_TIMEOUT_SECONDS` | `info`, `5`, `10` | | As in the other Go services |

## Metrics

The HTTP series every service has (`http_requests_total`, `http_request_duration_seconds`, `http_requests_in_flight`, with `service="remediation"`), plus:

| Series | Labels | Meaning |
| --- | --- | --- |
| `remediation_alerts_received_total` | `status` (`firing`, `resolved`, `invalid`) | Alerts in the webhook payloads |
| `remediation_snapshots_total` | `alertname`, `outcome` (`done`, `partial`, `failed`, `dry_run`) | Snapshots taken |
| `remediation_skipped_total` | `reason` (the reasons above) | Alerts that led to no snapshot, by reason |
| `remediation_errors_total` | `kind` (`api`, `kill_switch`, `payload`, `write`, `panic`) | Errors |
| `remediation_snapshot_duration_seconds` | `alertname` | Time to take a snapshot |
| `remediation_queue_depth` | | Snapshots waiting |
| `remediation_kill_switch_engaged` | | 1 while the last check found the kill switch (or could not read it) |
| `remediation_mode` | `mode` | 1 for the configured mode |

The chart's ServiceMonitor scrapes `/metrics` on the ops port every 30 seconds. There is no alert on these series yet.

## Image and deployment

CI builds `apps/remediation` like the other services (`scripts/apps.sh`, the `apps` and `images` workflows). It publishes `ghcr.io/<owner>/remediation` tagged with the commit, then signs it, attests it and verifies it with `scripts/verify-image.sh remediation`. `scripts/update-image-values.sh` writes its digest into `deploy/helm/values/images.yaml` with the others.

**Before that digest exists, deploying is safe and does nothing.** This follows what the repository did for the four services before their first release ([ADR-0016](../../docs/adr/0016-service-deployment-model.md)):

- The chart reads the registry, the tag and `digests.remediation` from `images.yaml`.
- It appends the digest only when there is one. Until then the reference is a tag that was never published for this image, so the pod stays in `ImagePullBackOff`. It reads nothing and writes nothing.
- Alertmanager's webhook calls fail and are retried. The page and ticket routes do not depend on them and are not affected.
- `scripts/bootstrap-argocd.sh --enable-remediation` warns when no remediation digest is pinned.
- `scripts/verify-image.sh all` reports the image as "not checked" rather than failing.

The deployment itself needs both cluster labels, `platform.example/observability=true` and `platform.example/remediation=true`.

### Pin the digest after the first release

The first push to `main` that changes `apps/remediation` publishes the image. A change to the `images` workflow file rebuilds every image, so the first publish may list all five. Then, as for the other services ([releasing images](../../docs/runbooks/releasing-images.md#release-end-to-end)):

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

## Working with the code

```bash
cd apps/remediation
go test -race ./...
go vet ./... && gofmt -l .
APPS_SERVICES=remediation make apps-test   # the same through the repository script
```

The tests need no cluster and no network: a fake API server (`httptest`) stands in for the Kubernetes API, including slow, failing, oversized and wrong answers. `internal/catalogue` also tests:

- that its list of assist and never alerts is the catalogue's summary table;
- that the kinds it reads are exactly the ClusterRole of the ADR.

`scripts/chart-contract-check.py remediation-rbac` compares the chart's rendered RBAC with the ADR, and `scripts/observability-check.sh` runs that comparison.
