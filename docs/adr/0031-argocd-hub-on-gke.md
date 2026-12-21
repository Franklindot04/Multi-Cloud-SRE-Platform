# ADR-0031: Argo CD on GKE as its own hub for the GCP stage

- Status: Accepted
- Date: 2026-12-21

Amends [ADR-0012](0012-argocd-hub-and-gitops-structure.md) in one point, where Argo CD runs. Everything else in it stands.

## Context

[ADR-0012](0012-argocd-hub-and-gitops-structure.md) put one Argo CD on the EKS cluster and planned to register GKE in it as a second cluster. Both clusters are applied for a session and destroyed afterwards, to keep the cost down, and in the GCP stage only GKE is running. There is no EKS hub to register GKE in.

Starting EKS only to host the hub would add a control plane, nodes and NAT gateways to every GCP session. It would also need what ADR-0012 left for later: a credential for GKE stored in the hub, and the hub's egress address on the allowlist of the GKE control plane.

The definitions do not depend on where the hub is. The ApplicationSets select clusters by label, and the cluster Secret of a hub that manages itself points at `https://kubernetes.default.svc` in either cloud.

## Decision

- For the GCP stage, Argo CD runs on the GKE cluster and manages that cluster only. `scripts/bootstrap-argocd.sh --cloud gcp` installs it from the same pinned chart, AppProjects and root Application as on EKS.
- The cluster Secret carries `platform.example/cloud: gcp` and the address ranges of the GCP stack. `platform.example/control-plane-cidr` is new: the GKE control plane has its own range outside the VPC, so `vpc-cidr` does not cover it as it does on EKS.
- The project ID is compared with the active `gcloud` project and is not written to the Secret or printed. The add-ons that need it, external-dns and the Cloud DNS issuer, are therefore refused by the script on GKE for now.
- On AWS nothing changes: `--cloud aws` is the default, and the EKS cluster stays the hub of the AWS stage.

## Consequences

- A GCP session needs only the GCP stack, and no cluster holds a credential for another one.
- There is no single view of both clouds while each cluster has its own hub. Each hub reads the same `main`, so a merge reaches every cluster that is up, and version bumps are still made once.
- **The cross-cloud stage has to choose again before both clusters run together.** Until then a cluster must have exactly one Argo CD managing it: registering GKE in the EKS hub while Argo CD still runs on GKE would leave two controllers syncing, pruning and healing the same objects. There are two ways forward:
  - Back to the single hub of ADR-0012: remove Argo CD from GKE, register GKE in the EKS hub, and solve the stored credential and the control plane allowlist.
  - Keep one hub per cluster: accept two user interfaces, and roll out across clouds by some means other than one Argo CD.

  Nothing in this decision favours either one, because no ApplicationSet or label depends on it.
- The network policy charts for `data`, `observability`, `kyverno` and `argo-rollouts` selected EKS clusters only when this was decided. They support GKE since [ADR-0032](0032-network-policies-on-dataplane-v2.md), and the warning of the bootstrap about them is gone.

## Alternatives considered

- Run EKS during the GCP stage as the hub: keeps ADR-0012 as written, but pays for a second cluster that runs nothing else.
- Run the hub on a workstation or a small separate cluster: one more thing to operate, and it would still need credentials for GKE.
- Replace ADR-0012 as a whole: it describes the GitOps structure, which has not changed, and the single hub is still an option for the cross-cloud stage.
