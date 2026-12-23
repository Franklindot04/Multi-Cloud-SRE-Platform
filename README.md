# Multi-Cloud SRE Platform

A reference platform for running a small microservice workload on Kubernetes across AWS and GCP, with GitOps delivery, full-stack observability and reliability managed through service level objectives.

The goal is to demonstrate, end to end, how a platform team provisions, operates and improves a multi-cloud environment: infrastructure as code, declarative delivery, measurable reliability and rehearsed failure response.

## Goals

- Provision repeatable infrastructure on AWS (EKS) and GCP (GKE) with Terraform.
- Deliver all cluster and application configuration through GitOps with Argo CD.
- Instrument services and clusters for metrics, logs and traces.
- Define SLOs per service and alert on error budget burn rather than raw symptoms.
- Practise incident response through planned failure scenarios, runbooks and blameless postmortems.
- Keep decisions documented as ADRs so the reasoning stays reviewable.

## Architecture

Two Kubernetes clusters, one per cloud, run the same set of sample services (`gateway`, `orders`, `payments`, `notifier`). Terraform provisions networking, clusters and identity on each side. A central Argo CD instance reconciles platform add-ons and applications from this repository onto both clusters. An observability stack collects telemetry from each cluster and evaluates SLOs and burn-rate alerts. Traffic is distributed across clouds through DNS-based routing with health checks.

See [docs/architecture/overview.md](docs/architecture/overview.md) for the full description and diagram.

## Repository layout

| Path | Purpose |
| --- | --- |
| [`infra/terraform`](infra/terraform) | Terraform bootstrap, modules and per-cloud environments |
| [`platform`](platform) | Argo CD, cluster add-ons, observability and security configuration |
| [`apps`](apps) | Sample microservices |
| [`deploy/helm`](deploy/helm) | Helm charts and values for the services |
| [`docs`](docs) | Architecture, ADRs, runbooks, postmortems and SLOs |
| [`scripts`](scripts) | Helper scripts |
| [`.github`](.github) | CI workflows and issue/PR templates |

## Roadmap

| Phase | Scope |
| --- | --- |
| 0. Foundation | Repository structure, conventions, ADRs, linting and CI, Terraform bootstrap and state backends |
| 1. Cloud infrastructure | AWS and GCP networking, EKS and GKE clusters, DNS and global traffic management |
| 2. Platform layer | Cluster baseline add-ons (ingress, external-dns, cert-manager, metrics-server), Argo CD bootstrap with app-of-apps |
| 3. Application | Sample microservices, data layer, Helm charts, CI pipeline, supply chain (SBOM, scanning, signing) |
| 4. Observability | OpenTelemetry, metrics, logs, traces, SLIs/SLOs, burn-rate alerting, notifications |
| 5. Security | Secrets management and KMS (external secrets defined, not applied to a cluster), admission policies (defined, in Audit, not applied to a cluster), RBAC, network policies, mTLS |
| 6. Reliability | Resilience patterns and autoscaling (defined, not applied to a cluster), progressive delivery (canary of the gateway with an analysis, defined, not applied to a cluster) and automated rollback, chaos testing (a framework and eleven experiments that use native Kubernetes operations, with a load helper and a runbook; tested against fakes, none run on a cluster yet), automated remediation (a catalogue of every alert, in which none qualifies for an automatic action, and a read-only service that records a snapshot for the assist alerts; defined, not applied to a cluster), DR and cross-cloud failover |
| 7. Operations and close-out | Runbooks, postmortems, incident simulation, cost controls, production-readiness review |

## Status

Phase 0 (foundation) is in progress, and Phases 1 to 3 have started. The repository structure, conventions, linting and CI are in place; the Terraform bootstrap stacks, the network and cluster modules for both clouds, the optional DNS modules, the cluster baseline add-ons and the Argo CD hub are defined, tested and validated. The sample order-processing application runs with in-memory storage by default and can be switched, by environment variables, to the data layer defined in `platform/data` (PostgreSQL, a Valkey cache and RabbitMQ, with their operators and in-cluster credential generation): orders and payments store their data in PostgreSQL with forward-only migrations, orders publishes events through a transactional outbox to RabbitMQ, and the notifier consumes them. This is exercised locally with `make integration-test`; the data layer is off by default on clusters, and a shared Helm chart and Argo CD ApplicationSets that deploy the four services to Kubernetes (migrations as PreSync Jobs, RabbitMQ credentials copied into the `shop` namespace) are now defined and validated, and were tested on a throwaway local cluster; they are off by default on clusters. CI now lints, tests and integration-tests the services and builds their images for `linux/amd64`, and publishes them to GitHub Container Registry on merges to `main` (tagged with the commit SHA; the chart's image tag stays a placeholder until a pull request updates it with `scripts/update-image-values.sh`). The first run of the data layer and the services on a real EKS cluster found that the credential charts never synced (they held only hooks), that PostgreSQL was applied before its role Secrets existed, and that teardown needed a different order; these are fixed in the charts (ordinary resources next to the hook Jobs, a PreSync gate for PostgreSQL), checked by new contract checks, and the teardown is automated by `scripts/teardown-prep.sh` (tested against fakes and run on a real EKS cluster, followed by `scripts/teardown-argocd.sh` and `terraform destroy`, after which the AWS checks came back empty; [ADR-0018](docs/adr/0018-secret-generation-and-ordering.md)). The fixes have been tested on throwaway local clusters only, not yet on the real one, and the cause of a roughly 17-minute delay in PostgreSQL role reconciliation seen there was not reproduced. The image workflow now also scans every changed image with Trivy on pull requests, and on a merge to `main` signs each published digest keylessly, attaches an SBOM and build provenance and verifies them (`scripts/verify-image.sh`, [ADR-0019](docs/adr/0019-image-supply-chain.md)). The first publish did this for all four images and the digests in `deploy/helm/values/images.yaml` now pass `scripts/verify-image.sh all`; those signed images have not been deployed to a cluster yet, and nothing in a cluster checks signatures. The Kyverno policy engine and six admission policies for the `shop` namespace (images, resources, probes and a label), all in Audit, are defined in `platform/security` ([ADR-0025](docs/adr/0025-admission-policies.md), [runbook](docs/runbooks/kyverno.md)) and tested offline with the Kyverno CLI; they are off by default (`--enable-policy`) and have run on GKE only, in Audit, so nothing is enforced yet. A metrics, logging and tracing stack (the Prometheus Operator, Prometheus, Grafana, an OpenTelemetry Collector, monitors for the services and the data layer, six dashboards, Loki with Alloy collecting the logs of the `shop` and `data` namespaces, and Tempo for traces) is defined in `platform/observability` ([ADR-0020](docs/adr/0020-metrics-stack.md), [ADR-0021](docs/adr/0021-logging-stack.md), [ADR-0022](docs/adr/0022-tracing-stack.md), [runbook](docs/runbooks/observability.md)) and validated offline, and is off by default (`--enable-observability`); it has run on a temporary EKS cluster, with every Application Synced and Healthy, every scrape target up and the dashboards showing data ([screenshots and notes](docs/observability-evidence.md)). A later run on 2026-11-02 also showed one order as one trace across the four services in Tempo, the links between logs and traces, the SLO rules loaded (57), Alertmanager running and the SLOs dashboard with values. No alert has fired on a cluster, Alertmanager has no receivers, and Prometheus keeps two days, so the 30-day windows have not filled. Budgets, topology spread, CPU autoscaling for the gateway and orders, a priority order for the platform and a second PostgreSQL instance with asynchronous replication are defined in the service chart and `platform/data` ([ADR-0026](docs/adr/0026-resilience-and-autoscaling.md), [runbook](docs/runbooks/resilience.md)) and checked offline; none of it has been applied to a cluster, and no failover has been tried. External secrets are defined in `platform/security` and the credential charts ([ADR-0027](docs/adr/0027-external-secrets.md), [runbook](docs/runbooks/secrets.md)) and checked offline: the passwords can come from AWS Parameter Store through the External Secrets Operator on a cluster that opts in (`--enable-external-secrets`), and the in-cluster generator remains the default. The seed script (`scripts/seed-secrets.sh`) was run against real AWS on 2026-11-02 and created the six parameters; the operator and the ExternalSecrets have not been applied to a cluster. Progressive delivery is defined and checked offline in the same way ([ADR-0028](docs/adr/0028-progressive-delivery.md)): the Argo Rollouts controller can be deployed on a cluster that opts in (`--enable-progressive-delivery`), with its network policies, metrics, alerts and dashboard, and the gateway becomes a canary Rollout judged on Prometheus ([runbook](docs/runbooks/progressive-delivery.md)); orders stays a Deployment; the controller has run on GKE, and no canary has been tried on a cluster. A chaos experiment framework ([ADR-0029](docs/adr/0029-chaos-experiments.md), [`chaos`](chaos)) defines how experiments are written and a runner that keeps them safe (dry run by default, a typed cluster name, a blast radius checked in code, a rollback that always runs); it has run against fakes only. Eleven experiments, each a claim from an ADR or a runbook, a load helper, a [runbook](docs/runbooks/chaos.md) and a game day record are in place; none has run on a cluster. Automated remediation is decided and defined ([ADR-0030](docs/adr/0030-automated-remediation.md), [catalogue](docs/remediation/catalogue.md)): no alert qualifies for an automatic action; a read-only service ([`apps/remediation`](apps/remediation), [runbook](docs/runbooks/remediation.md)) records a snapshot of the cluster for the seventeen assist alerts, starts in dry run, and is off by default (`--enable-remediation`); its image is published by the first release after it is merged, and it has run on GKE. Alerts for crash loops, failed or stuck Argo CD Applications and failed Alertmanager deliveries are defined with unit tests; Argo CD's metrics are scraped for them. A first full session on GKE (Kubernetes 1.36, Dataplane V2) covered the apply, the bootstrap, the network policy checks and the teardown: the policies behaved as designed and all 25 Prometheus jobs were up ([ADR-0032](docs/adr/0032-network-policies-on-dataplane-v2.md#verified-on-a-cluster), [notes](docs/runbooks/gcp-gke.md#first-session-notes)). No network, cluster, add-on or data component has been bootstrapped or deployed by this repository's automation.

## Getting started

```bash
make help
make lint
```

Contribution guidelines are in [CONTRIBUTING.md](CONTRIBUTING.md). Install the pre-commit hooks with `pre-commit install`.

## Policies

- [Code of conduct](CODE_OF_CONDUCT.md)
- [Security policy](SECURITY.md), including how to report a vulnerability privately

## License

[MIT](LICENSE)
