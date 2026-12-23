# Network policy flows

`flows.yaml` lists the connections the network policies of the `shop`, `data`, `observability`, `kyverno`, `external-secrets` and `argo-rollouts` namespaces must allow and must deny. `scripts/network-policy-flows.py` evaluates every row against the policies the charts render, with the standard Kubernetes NetworkPolicy semantics, and fails when a flow comes out differently. `scripts/network-policies-check.sh` runs it (`make network-policies-check`) and `scripts/test-scripts.sh` tests the evaluator against this file.

## Format

- `vpcCidr`: a neutral example range (the documentation range). The pods get addresses inside it, as they do with the VPC CNI, so a rule that allows the VPC range also matches pods, and the evaluator sees that.
- `serviceCidr`: another neutral example range (a documentation range), the stand-in for the cluster's Service range. The VPC CNI policy agent matches an egress rule against the Service address a pod connects to, before it becomes a pod address (observed on a cluster on 2026-11-02), and the evaluator models that: each pod has a ClusterIP in this range.
- `namespaces`: the namespaces and any labels beyond `kubernetes.io/metadata.name`.
- `enforced`: namespaces in which every pod must be isolated for ingress and egress.
- `endpoints`: addresses that are not pods: the API server as pods reach it (`api-server`, the Service `kubernetes`, in the Service range), the API server's own interfaces (`api-server-eni`, in the VPC range, which Prometheus scrapes directly), a kubelet, another address in the VPC and an address on the internet. All are examples.
  `kind` says what an address belongs to: `service` (a ClusterIP), `node` (a node or a host-network pod) or `address` (the default, anything outside the cluster). Only the GKE mode tells them apart.
- `dataplanes`: what is different for `gke-dataplane-v2`: the namespaces whose policies support it (`enforced`), the namespaces a GKE cluster does not have (`absent`), the address the API server has there, and pods that exist on GKE only. Nothing in it applies to the default, `aws-vpc-cni`.
- `pods`: pods that the charts do not render because an operator creates them (PostgreSQL, RabbitMQ, Prometheus, Alertmanager), pods of namespaces we do not own (CoreDNS), and the `stray` pods that stand for a workload added later with no policy of its own. Each has a `source` that says where its labels come from, so a reviewer can check them. A pod that a chart also renders is declared too, so that the unit tests need no wrapper chart, and the check compares the declared labels with the rendered ones and fails if the chart does not set them. The pods of the four services come from the service chart only.
- `names`: short names for the flows.
- `flows`: rows with `from` and `to` (a name or a list of names), `port` or `ports`, `protocol` (TCP by default), `expect` (`allow` or `deny`), a `note`, and `profiles` (the values profile of the services, `data` by default; `memory` is the profile without the data layer), `dataplanes` (the dataplanes the row applies to, all by default) and `via`. A row expands to one flow for each source, destination and port.
- `via`: `service` when the connection goes to a Service (the egress side is matched against the destination's ClusterIP and the ingress side against the pod), `pod` when it goes straight to a pod address (Prometheus following the endpoints of a Service, the operators, replication, a headless Service), or a list of both. It is required on a flow that is expected to be allowed and goes to a pod. A denied flow without `via` must be denied both ways. Destinations that are not pods need no `via`. A flow counts once for each way it is evaluated.

## The GKE mode

`--dataplane gke-dataplane-v2` evaluates the same rows with the rules of [ADR-0032](../../../../docs/adr/0032-network-policies-on-dataplane-v2.md):

- A flow `via: service` is matched against the backend pod on both sides, like `via: pod`. It is still counted for each way listed.
- An `ipBlock` never matches a pod or a Service address. It matches the control plane, a load balancer and the internet.
- For a node the documentation and the reports from clusters differ, so the evaluator takes the unfavourable reading. A flow that must be allowed cannot rely on an `ipBlock`, and a flow that must be denied fails if an `ipBlock` contains the node, with or without `except`. A rule without a peer reaches a node.
- Only the flows that start or end in a namespace listed under `enforced` of the dataplane are evaluated, and flows with a pod of an `absent` namespace are left out. `external-secrets` is absent, because the operator is refused on GKE.
- Rows that hold on one cloud only carry `dataplanes`. Most of them are about the API server: on EKS its interfaces are in the VPC range and call the webhooks, on GKE its address is in the control plane range and the calls come from the `konnectivity-agent` pods.
- `private-node` is a node outside the VPC range of the fixture. It shows that the internet rule of Kyverno leaves out every private range.

`gke-system-pods.yaml` has the pods that GKE runs in `kube-system` and the policies name. The label check reads it, because no chart renders them.

## What it does and does not prove

It proves that the rendered policies mean what we intend, under the standard semantics and with the agent's behaviour for Services as it was observed on one cluster. It does not prove that the agent behaves that way in every add-on version, and the policies of this version have not been applied to a cluster yet; see the [network policy runbook](../../../../docs/runbooks/network-policies.md) for the checks to run on a cluster. The GKE mode follows the documentation. The first session on GKE agreed with it on the paths that were tried ([ADR-0032](../../../../docs/adr/0032-network-policies-on-dataplane-v2.md#verified-on-a-cluster)); the whole matrix has not been compared with a cluster.

## Changing it

When a policy changes, change the rows with it. A new allow gets an allowed row for the new path and, usually, a denied row for a nearby path that must stay closed. A new service gets rows in both directions and its pods come from the service chart.
