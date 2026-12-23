# Argo CD

The GitOps hub. One Argo CD instance runs on the EKS cluster, deploys the cluster add-ons from [`platform/addons`](../addons) to every registered cluster, and manages its own upgrades. In the GCP stage the GKE cluster runs its own Argo CD from the same definitions, installed with `scripts/bootstrap-argocd.sh --cloud gcp` ([ADR-0031](../../docs/adr/0031-argocd-hub-on-gke.md)). Design rationale is in [ADR-0012](../../docs/adr/0012-argocd-hub-and-gitops-structure.md); step-by-step instructions are in the [Argo CD runbook](../../docs/runbooks/argocd.md).

## Pinned version

| Component | Version | Source | Checked |
| --- | --- | --- | --- |
| `argo-cd` Helm chart | **10.11.1** (released 2026-10-23) | `https://argoproj.github.io/argo-helm` (argo-helm) | 2026-10-26 |
| Argo CD | **v3.5.6** (the chart's app version) | same chart | 2026-10-26 |

10.11.1 is the newest release in the chart index; it is not marked deprecated and requires Kubernetes 1.25 or later. The exact chart version and its digest are pinned in [`install/Chart.yaml`](install/Chart.yaml) and [`install/Chart.lock`](install/Chart.lock).

### Chart changes that matter here

From the chart's own changelog (read on 2026-10-26):

- **10.0.0:** `global.networkPolicy.create` defaults to `true`, so the chart ships network policies. They are kept enabled here.
- **9.1.0:** upgrading an existing install that uses `redis-ha` complains about an immutable selector on `argocd-redis-ha-haproxy`. This only affects an upgrade of a running HA install; a fresh HA install (`values-ha.yaml`) is unaffected. The chart notes that server-side diffing must be off while fixing it.
- **9.0.0:** the `configs.params` defaults were removed from the chart (the interface is unchanged), and `applicationsetcontroller.policy` now follows upstream, whose default allows the ApplicationSet controller to create, update and delete Applications. This platform relies on that default.
- **8.0.0:** the chart moved to Argo CD 3.x. Read the upstream v2.14 to 3.0 upgrade notes when moving between major versions.
- **CRDs:** the chart annotates its CRDs for server-side apply, which is needed because the ApplicationSet CRD exceeds the client-side apply size limit. The self-managing Application also syncs with `ServerSideApply=true`, and is compared [the same way](#server-side-apply-and-diff).

The changelog has no entries about sync waves or multi-source applications. This platform does not use multi-source applications: each Application has one source (a wrapper chart in this repository), and cluster identifiers are passed as Helm parameters. Sync waves are used as described below.

## Layout

```text
platform/argocd/
  install/        wrapper chart: pinned argo-cd chart, values.yaml, values-ha.yaml
  bootstrap/      applied once by scripts/bootstrap-argocd.sh:
                    appproject-platform-system.yaml   Argo CD itself and the GitOps definitions
                    appproject-platform-addons.yaml   the add-ons
                    appproject-platform-apps.yaml     the sample services (shop namespace only)
                    appproject-platform-observability.yaml  the metrics, alerting, logging and tracing stack (observability namespace)
                    root-application.yaml             app-of-apps, points at apps/
  apps/           synced by the root Application:
                    00-argocd.yaml                    Argo CD manages its own upgrades
                    10-... 61-...                     ApplicationSets for the add-ons
                    70-... 78-...                     the data layer (and the RabbitMQ credential copy)
                    80-... 83-...                     the sample services, one ApplicationSet each
                    84-... 86-...                     the Kyverno policy engine, its network policies and the admission policies
                    87-... 89-...                     the External Secrets Operator, its store and its network policies (platform/security)
                    99, 100                           the Argo Rollouts controller and its network policies (platform/delivery); the numbers follow the observability files
                    90-... 98-...                     the metrics, logging and tracing stack (platform/observability)
```

## How clusters are described

A cluster is a Secret in the `argocd` namespace. Its **labels** choose which add-ons it gets, and its **annotations** carry the identifiers that the ApplicationSets turn into Helm parameters, so account IDs, VPC IDs, role ARNs and project IDs are never committed to Git. `scripts/bootstrap-argocd.sh` creates the secret from Terraform outputs, for the EKS hub by default and for a GKE cluster with `--cloud gcp`.

| Label | Values | Meaning |
| --- | --- | --- |
| `platform.example/managed` | `true` | The cluster receives the baseline add-ons |
| `platform.example/cloud` | `aws`, `gcp` | Selects the cloud overlay (`values-aws.yaml` or `values-gcp.yaml`) and cloud-only add-ons |
| `platform.example/external-dns` | `true`, `false` | Deploy external-dns (default `false`) |
| `platform.example/dns01` | `true`, `false` | Create the Let's Encrypt DNS-01 ClusterIssuer (default `false`) |
| `platform.example/data` | `true`, `false` | Deploy the data layer from `platform/data` (default `false`; volumes it creates outlive `terraform destroy`) |
| `platform.example/data-profile` | `standard`, `ha` | Data layer profile (default `standard`; `ha` needs three nodes) |
| `platform.example/observability` | `true`, `false` | Deploy the metrics and logging stack from `platform/observability` (default `false`; no volumes, no ingress) |
| `platform.example/policy` | `true`, `false` | Deploy the Kyverno policy engine from `platform/security` (default `false`; no policies, no volumes, no ingress) |
| `platform.example/progressive-delivery` | `true`, `false` | Deploy the Argo Rollouts controller from `platform/delivery` (default `false`; the controller, its network policies and its metrics, no dashboard, no volumes, no ingress; the gateway becomes a canary Rollout on the same clusters in the data profile, see [ADR-0028](../../docs/adr/0028-progressive-delivery.md)) |
| `platform.example/remediation` | `true`, `false` | Deploy the read-only remediation service from `platform/observability/remediation` and route the assist alerts to it (default `false`; needs `platform.example/observability=true`; the same label picks `values-remediation-true.yaml` of the stack, which adds the Alertmanager route; see [ADR-0030](../../docs/adr/0030-automated-remediation.md)) |
| `platform.example/external-secrets` | `true`, `false` | Deploy the External Secrets Operator and the ClusterSecretStore `aws-parameter-store` from `platform/security` (default `false`; EKS only; no ExternalSecret, no credential, no volumes, no ingress) |
| `platform.example/apps` | `true`, `false` | Deploy the sample services from `deploy/helm` (default `false`; needs published images) |
| `platform.example/apps-profile` | `memory`, `data` | Service profile (default `memory`; `data` needs the data layer) |

| Annotation (prefix `platform.example/`) | Used for |
| --- | --- |
| `cluster-name` | load balancer controller cluster name, external-dns owner ID |
| `region` | load balancer controller, external-dns, Route 53 issuer region |
| `account-id` | recorded for reference and verified by the bootstrap script |
| `vpc-id` | load balancer controller VPC |
| `vpc-cidr` | address range of the VPC, for the network policies of `observability` (the kubelets and the API server endpoints Prometheus scrapes, on EKS) and `kyverno` (the source of the webhook calls on EKS; what the internet rule leaves out on both clouds) |
| `service-cidr` | address range of the cluster's Services, for the network policies of every namespace on EKS (the VPC CNI matches egress against Service addresses); on GKE it is passed and in no rule |
| `control-plane-cidr` | private address range of the GKE control plane, which is outside the VPC (Terraform output `master_ipv4_cidr`), for the network policy rules to the API server in `data`, `observability`, `kyverno` and `argo-rollouts` (GCP only; the ApplicationSets pass an empty value on EKS, where the charts do not use it) |
| `lbc-role-arn`, `external-dns-role-arn`, `cert-manager-role-arn`, `external-secrets-role-arn` | IRSA role annotations on the service accounts (AWS) |
| `secrets-prefix` | Parameter Store path of the secrets, `/<prefix>/<environment>` (Terraform output `secrets_parameter_prefix`), recorded on the ClusterSecretStore |
| `external-dns-sa-email`, `cert-manager-sa-email` | Workload Identity annotations (GCP); left empty by the bootstrap script |
| `project-id` | external-dns and Cloud DNS issuer project (GCP); left empty by the bootstrap script, which does not write the project ID and refuses the DNS flags with `--cloud gcp` |
| `hosted-zone-id` | Route 53 DNS-01 issuer |
| `dns-domain` | external-dns domain filter |
| `acme-email` | ACME account email for the DNS-01 issuers |

`scripts/test-scripts.sh` checks which cloud each ApplicationSet selects, so a new one has to be added to its table. The ApplicationSets use the cluster generator with a label selector, so a new matching cluster gets its applications automatically.

## Sync order and CRD ordering

The ApplicationSets carry `argocd.argoproj.io/sync-wave` annotations, so the root Application creates them in this order:

| Wave | ApplicationSet |
| --- | --- |
| -1 | `argocd` (the Application for Argo CD itself) |
| 0 | `priority-classes` |
| 1 | `cert-manager` |
| 2 | `cert-manager-issuers` |
| 3 | `metrics-server`, `aws-load-balancer-controller`, `eso-operator` (the External Secrets Operator, no store yet; only on EKS clusters labelled `platform.example/external-secrets=true`) |
| 4 | `external-dns` (only on labelled clusters), `eso-store` (the ClusterSecretStore `aws-parameter-store`), `eso-network-policies` (default deny and the allow rules for the `external-secrets` namespace; EKS clusters only) |
| 5 | `data-namespaces`, `data-storage` (only on clusters labelled `platform.example/data=true`) |
| 6 | `data-secrets`, `data-cnpg-operator`, `data-rabbitmq-operator` |
| 7 | `data-postgres`, `data-valkey`, `data-rabbitmq` |
| 8 | `data-rabbitmq-credentials` (copies the broker credentials into `shop`) |
| 9 | `data-network-policies` (default deny and the allow rules for the `data` namespace; the value file of the cloud picks their shape) |
| 10 | `observability-secrets` (only on clusters labelled `platform.example/observability=true`) |
| 11 | `observability-stack` (Prometheus Operator, Prometheus, Grafana), `observability-tempo` (the trace backend, before the collector exports to it) |
| 12 | `observability-collector` |
| 13 | `observability-monitors` |
| 14 | `observability-dashboards` (Grafana dashboards as ConfigMaps) |
| 15 | `observability-loki` |
| 16 | `observability-alloy` (the log collector) |
| 17 | `observability-network-policies` (default deny and the allow rules for the `observability` namespace, in the shape of the cloud) |
| 18 | `policy-kyverno` (the Kyverno policy engine, no policies yet; only on clusters labelled `platform.example/policy=true`), `delivery-argo-rollouts` (the Argo Rollouts controller; the Rollouts themselves come from the gateway chart; only on clusters labelled `platform.example/progressive-delivery=true`), `observability-remediation` (the read-only remediation service and its Alertmanager route; only on clusters labelled `platform.example/remediation=true`) |
| 19 | `policy-network-policies` (default deny and the allow rules for the `kyverno` namespace, in the shape of the cloud), `delivery-network-policies` (the same for the `argo-rollouts` namespace) |
| 20 | `policy-policies` (the Kyverno admission policies for `shop`, in Audit; only on clusters labelled `platform.example/policy=true`), `apps-notifier`, `apps-payments` (only on clusters labelled `platform.example/apps=true`) |
| 21 | `apps-orders` |
| 22 | `apps-gateway` |

Waves order how the ApplicationSets are created; each generated Application then syncs on its own, and Argo CD does not wait for one Application before starting another. Consumers therefore wait for what they need (the PostgreSQL chart has a PreSync gate for the role Secrets, the credential copy waits for the broker's Secret); see [ADR-0018](../../docs/adr/0018-secret-generation-and-ordering.md). The one hard dependency, the issuers needing cert-manager's CRDs and webhook, is enforced where it matters:

- The issuers chart has a PreSync hook Job that waits for the cert-manager CRDs to exist and be established, and for the webhook Deployment to roll out, before any ClusterIssuer is applied.
- The issuer manifests use `SkipDryRunOnMissingResource=true`, and every Application retries with exponential backoff, so a race self-heals.
- Argo CD's built-in health checks for cert-manager resources mark an issuer Healthy only when it is Ready.
- cert-manager is applied server-side (`ServerSideApply=true`) because of its large CRDs.

### Server-side apply and diff

Ten Applications sync with `ServerSideApply=true`: `argocd`, `cert-manager-aws`, `cert-manager-gcp`, `aws-load-balancer-controller`, `data-cnpg-operator`, `data-rabbitmq-operator`, `policy-kyverno`, `eso-operator`, `observability-stack` and `delivery-argo-rollouts`. Each of them also has the annotation `argocd.argoproj.io/compare-options: ServerSideDiff=true`, for an ApplicationSet in its template.

- **Why.** Without it, Argo CD compares an Application with server-side apply through the structured merge diff. The API server fills in default values in CRDs, and that comparison counts them as differences: on GKE, Kyverno stayed `OutOfSync` after a successful sync. With the option, Argo CD asks the API server for a dry run of the apply and compares its answer with the live object.
- **Why all ten.** They all ship CRDs or webhooks and would all use the same comparison. The [documentation for v3.5.6](https://github.com/argoproj/argo-cd/blob/v3.5.6/docs/user-guide/diff-strategies.md) says that the structured merge diff is discontinued in favour of the server-side diff, names CRDs with default values as its weak point, and lists the server-side diff as stable since v3.1.0.
- **Why not for every Application.** The others use client-side apply and compare cleanly. The controller-wide setting `controller.diff.server.side` would change them too.
- **What it costs.** A dry-run request to the API server for each object when something changed; the results are cached. The dry run passes the admission webhooks, so a request that is refused there shows as a `ComparisonError` before the sync. `ignoreDifferences` still applies.

`make argocd-check` fails if an Application has `ServerSideApply=true` without the option.

`ignoreDifferences` is used only where something else legitimately rewrites a field: the webhook CA bundle written by cainjector, the load balancer controller's per-render webhook certificate, and the Secrets that Argo CD itself maintains.

## Access and security posture

- No ingress: the server runs in insecure (plain HTTP) mode **inside the pod** because it is reached only through `kubectl port-forward`, which is already authenticated and encrypted by the Kubernetes API. Remove that setting when an ingress with TLS is added.
- Default RBAC role is read-only (`policy.default: role:readonly`); Dex and notifications are disabled.
- The built-in `admin` account is kept for bootstrap. Rotate its password after the first login and delete the initial secret (see the runbook).
- A fourth AppProject, `platform-apps`, restricts the sample services to the `shop` namespace and a short allowlist of namespaced kinds (the only cluster-scoped kind is `Namespace`; `Rollout` and `AnalysisTemplate` of `argoproj.io` are on the list for the gateway canary), so it cannot reach the `data` namespace or its volumes. A third AppProject, `platform-data`, restricts the data layer to the namespaces `data`, `shop`, `cnpg-system` and `rabbitmq-system` and an allowlist of cluster-scoped kinds that includes StorageClass.
- A fifth AppProject, `platform-observability`, restricts the metrics and logging stack to the namespaces `observability` and `kube-system` (for the CoreDNS Service the stack creates there), the cluster-scoped kinds a Prometheus Operator install needs (the namespace, CRDs and read-only roles, but no webhook configurations) and a short allowlist of namespaced kinds. The existing projects do not fit: `platform-addons` allows other namespaces and kinds, and `platform-data` and `platform-apps` are scoped to the data and shop namespaces. The monitors for the services and the data layer live in the `observability` namespace and select their targets, so this project cannot touch `shop` or `data`. `make observability-check` verifies that everything the charts render is allowed by it.
- The ApplicationSets of Valkey, Kyverno, the External Secrets Operator and the Argo Rollouts controller list the annotation `argocd.argoproj.io/skip-reconcile` in `preservedFields`. A chaos experiment that scales one of those workloads to zero pauses its Application with that annotation (an ApplicationSet would otherwise remove it), because every Application self-heals ([chaos README](../../chaos/README.md#argo-cd)). It is never set in Git, and it has not been seen to work.
- AppProjects limit sources to this repository, destinations to the namespaces in use, and cluster-scoped kinds to an allowlist, and warn about orphaned resources.

## Checks

```bash
make argocd-check
```

The metrics and logging stack has its own check, `make observability-check` (see [`platform/observability`](../observability)).

Runs `helm lint`, `helm template` and `kubeconform` on the install chart (default and HA values), `kubeconform` on every Application, ApplicationSet and AppProject (with Argo CD CRD schemas from the pinned `datreeio/CRDs-catalog` commit `3eb90d47`), `yamllint`, `shellcheck` (through `scripts/shellcheck.sh`: `-S style`, version 0.11.0, the same as CI), and a render test: every referenced path and values file exists, every project is defined, and every templated Helm parameter changes the rendered output of its chart. It also compares the sync waves with the table above and checks that every Application with `ServerSideApply=true` has `ServerSideDiff=true`. Missing tools are skipped.
