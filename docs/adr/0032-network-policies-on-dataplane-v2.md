# ADR-0032: Network policies on GKE Dataplane V2

- Status: Accepted
- Date: 2026-12-21
- Updated: 2026-12-23, the inferred points were checked on a cluster, see [Verified on a cluster](#verified-on-a-cluster)

Amends [ADR-0024](0024-network-policies.md) for GKE. The default deny, the namespaces and the paths that are allowed do not change; how a rule has to be written for a cluster on GKE does. On EKS nothing changes.

## Context

The policies of [ADR-0024](0024-network-policies.md) are written for the network policy agent of the VPC CNI. It matches egress against the address a pod connects to, so every rule to a Service carries the Service range, and the API server and the kubelets are reached by the VPC range.

GKE Dataplane V2 is built on Cilium and matches identities. A pod is its labels, a node is a node, and only what is left is an address. Several of the rules for EKS therefore do nothing there. Without a rule that works, a default deny would cut off DNS, the Kubernetes API and the webhooks.

None of this had been tried on a cluster when it was decided. The table says what is stated in the documentation and what was inferred from it; the inferred points have since been [checked on a cluster](#verified-on-a-cluster).

## How each kind of flow is matched

| Flow | VPC CNI | Dataplane V2 | Basis for Dataplane V2 |
| --- | --- | --- | --- |
| Pod to a Service | Egress against the ClusterIP, ingress against the pod | Both sides against the backend pod. A pod selector works and the Service range does nothing | Stated: an ipBlock cannot hold a Service address [1]; the address is translated before the rules are evaluated, in the page on FQDN policies [2]. That the same order holds for a NetworkPolicy is inferred |
| Pod to a pod address | Pod selector, or an ipBlock that holds the address | Pod selector only. No ipBlock matches a pod, not even `0.0.0.0/0` | Stated [1] |
| Pod to the API server | The Service range (ClusterIP); the VPC range for the endpoints | An ipBlock for the control plane range, TCP 443 | Stated: allow egress to the internal address of the control plane, which comes from `master_ipv4_cidr` when that is set [1]. Inferred: that the Service `kubernetes` is translated to that address on 443 |
| Pod to a node or a host-network pod (the kubelet, 10250) | An ipBlock for the VPC range | No peer field identifies it. A rule with a port and no peer matches every destination | Stated that neither an ipBlock nor a selector can be used [1]. Field reports differ, see below |
| API server to a webhook pod | From its interfaces in the VPC: an ipBlock for the VPC range | From the `konnectivity-agent` pods in `kube-system`: a pod selector | Stated for clusters with the Konnectivity proxy, with the same rule [3]. That our cluster uses it is inferred |
| Load balancer or health check to a pod | An ipBlock for the VPC range | An ipBlock for Google's published ranges, or for the proxy-only subnet when the load balancer is internal | Stated [1] [4] |
| Kubelet probes | Not subject to policy | Always allowed from the pod's own node | Stated [5] |
| DNS | `kube-dns` pods and the Service range, port 53 | The `kube-dns` pods and the `node-local-dns` pods, UDP and TCP 53 | Stated: NodeLocal DNSCache is on by default from 1.34.1-gke.3720000, and its pods are not on the host network with Dataplane V2 [6]. Inferred, and seen in field reports: the policy sees the cache pod |
| Workload Identity (metadata server) | Not applicable | An ipBlock for `169.254.169.254/32`, TCP 80 and 8080 | Stated [1] |

### The nodes

The documentation and the reports from running clusters do not agree. GKE says that neither an ipBlock nor a selector identifies host-network traffic [1], and Cilium says the same for its default setting [7]. A report from a GKE 1.35 cluster found that an ipBlock which contains one node address lets the pod reach every node, and that `except` does not take the nodes out again [8].

So an ipBlock with the node range may work, but nothing promises it, and a wide ipBlock may open the nodes without anyone meaning to. The rules must not depend on either.

## Decision

The rule shapes on GKE:

- **Services and pods:** pod selectors only. `networkPolicy.matchServiceAddresses` is false in `deploy/helm/values/cloud-gcp.yaml`, and the Service range is in no rule.
- **DNS:** two peers in `kube-system`, `k8s-app: kube-dns` and `k8s-app: node-local-dns`, on UDP and TCP 53.
- **API server:** an ipBlock with `platform.example/control-plane-cidr`, TCP 443, for the pods that call the API. The scrape of the API server uses the same rule. The services in `shop` never call the API and get none.
- **Kubelet:** an egress rule on TCP 10250 without a peer, for the Prometheus pods only. It is the narrowest NetworkPolicy that the documentation supports. It also lets Prometheus open 10250 to pods and to addresses outside the cluster, and the ingress rules of the pods still apply.
- **Webhooks:** an ingress rule from the pods labelled `k8s-app: konnectivity-agent` in `kube-system`, on the container port of the webhook.
- **Load balancer:** `networkPolicy.ingressCidrs` gets the ranges of the load balancer when the ingress is turned on. They are the ones the firewall rule of `infra/terraform/modules/gcp-network` already allows.
- **Metadata server:** the two ports above, only for pods that use Workload Identity.
- **Internet egress:** no `0.0.0.0/0` with exceptions, because the exceptions cannot be relied on to keep a pod away from the nodes. The rule lists the ranges that are left when the private ranges, the VPC and the control plane are cut out of the address space, so that none of them holds a node address ([as built](#as-built)).

The service chart needs the first two. The policy charts for `data`, `observability`, `kyverno` and `argo-rollouts` use the rest; what they became is under [As built](#as-built).

The flow checker gets a mode, `--dataplane gke-dataplane-v2`, that evaluates the same matrix with these rules. For the nodes it takes the unfavourable reading each time. A flow that must be allowed does not count on an ipBlock, and a flow that must be denied fails if an ipBlock contains the node.

## Checks on the first apply

The results of the first session are under [Verified on a cluster](#verified-on-a-cluster). In this order, because each one explains the failures of the next. The commands are in the [network policy runbook](../runbooks/network-policies.md#on-gke-dataplane-v2).

1. Dataplane V2 is on and the policies are present.
2. DNS from a service pod, and which pods answer (**inferred**: `node-local-dns` when the cache is on).
3. A Service by pod selector: the gateway reaches orders (**inferred** order of translation).
4. The denied path next to it, with its positive control.
5. The endpoint of the Service `kubernetes` is inside the control plane range, on 443 (**inferred**).

Then, with the platform policy charts:

1. A pod that is allowed reaches the API server through the Service (**inferred**).
2. `konnectivity-agent` runs, and an admission request reaches the Kyverno webhook (**inferred** for this cluster).
3. Prometheus scrapes the kubelets with the rule without a peer. It follows from the NetworkPolicy API, where no peer means every destination, but it has not been seen here (**inferred**).
4. Whether an ipBlock with the node range reaches a kubelet (**unclear**). Only the result is recorded; the rule does not change because of it.

## Consequences

- The rules on GKE are narrower than on EKS: the egress side names the pods instead of the whole Service range. The kubelet rule is the exception.
- `scripts/chart-contract-check.py` refuses a rule without a peer. The kubelet rule has an exemption there, limited to TCP 10250 and with its reason in an annotation, in the way the internet rule has one.
- An internet rule with `0.0.0.0/0` on TCP 443 may reach the nodes on 443, whatever its exceptions say. The checker reports it, and the Kyverno policies for GKE do not use it.
- With the Konnectivity agents as the source, a webhook does not know the API server from any other user of the tunnel. That includes `kubectl port-forward` and the API server proxy, which need their own permissions.
- If the control plane turned out to call the webhooks directly, the VPC firewall would block 9443 as well, because `gcp-network` allows the node, pod and Service ranges only. Check 2 would show it.

## As built

The four platform policy charts have one switch, the value `cloud`, set by `values-aws.yaml` or `values-gcp.yaml`. The ApplicationSets pick the file by the cluster label `platform.example/cloud`. The policies keep their names in both clouds, and with `aws` the charts render what they rendered before.

One chart with two modes was chosen over a chart for each cloud. Which pods may talk to each other is the same on both, and only the shape of some peers differs. Two copies would drift apart in the part that has to stay the same.

| Rule | On GKE | Policies |
| --- | --- | --- |
| DNS | `kube-dns` and `node-local-dns` pods | `allow-dns` in each namespace |
| API server | The control plane range, TCP 443 | `allow-kube-api-*` |
| Scrape of the API server | The rule above, so its own policy is not rendered | `allow-kube-api-prometheus` instead of `prometheus-allow-to-apiserver-endpoints` |
| Services | The pod selectors, without the Service range | `postgres-allow-between-instances`, `valkey-allow-between-pods`, the `flows` of `observability`, `controller-allow-prometheus-query` |
| Kubelets | TCP 10250 and no peer | `prometheus-allow-to-kubelets` |
| Kyverno webhooks | From the `konnectivity-agent` pods, TCP 9443 | `admission-allow-webhook-from-api-server`, `cleanup-allow-webhook-from-api-server` |
| Internet, for image signatures | A list of ranges, TCP 443 | `admission-allow-internet-https` |

Three points of the decision turned out differently or needed more detail:

- **The internet rule.** The first version of this record kept `0.0.0.0/0` with exceptions and left the question of the nodes open. The report on node addresses [8] closes it: a range that holds a node address opens every node, and `except` does not take them out. Its fix is to use only ranges without a node address, and the Kyverno chart does the same. It computes them from what is to be left out: the RFC 1918 ranges, `100.64.0.0/10`, link-local, multicast and reserved addresses, the VPC range and the control plane range. With our network that gives 46 ranges. This holds as long as every node address is private. It is so today, because `gcp-gke` creates private nodes and `gcp-network` accepts only an RFC 1918 range. Nodes with public addresses would be reachable on TCP 443 again.
- **Webhooks.** CloudNativePG and the RabbitMQ operators also serve webhooks, but in `cnpg-system` and `rabbitmq-system`, which have no default deny on either cloud. They need no rule. A rule on its own would isolate the operators for ingress, so it has to come together with the policies of those namespaces.
- **The kubelet exemption.** `chart-contract-check.py network-policies LABEL gcp` accepts one rule without a peer: egress on TCP 10250 and nothing else, for exactly the Prometheus pods in `observability`, with the reason in the annotation `platform.example/any-destination`. Without `gcp` it accepts none. The contract also treats a range wider than a /8 like a `/0`, so that two halves cannot stand in for the whole.

The External Secrets Operator is refused on GKE, so its policy chart stays as it is. The rule that lets Prometheus scrape it is still rendered and matches no pod.

The flow matrix covers all five namespaces on GKE. It keeps one consequence of the kubelet rule as an allowed flow so that it stays visible: Prometheus may open TCP 10250 to an address outside the cluster.

## Verified on a cluster

The first full session on GKE (Kubernetes 1.36, Dataplane V2, zonal cluster) ran with the policies of all namespaces on. The four inferred points held, and no rule had to change:

| Inferred | Result | How it was seen |
| --- | --- | --- |
| DNS: the policy sees the `node-local-dns` pods next to `kube-dns` | Confirmed | Pods under a default deny resolved names, with NodeLocal DNSCache on |
| The API server is reached through the control plane range on 443 | Confirmed | The API server target of Prometheus was up, and `allow-kube-api-prometheus` is the only rule for it |
| The kubelet rule without a peer | Confirmed | 12 of 12 kubelet targets up on 4 nodes |
| Webhook calls come from the `konnectivity-agent` pods | Confirmed | The count of admission requests in Kyverno rose during a dry run on the server |

The paths between the namespaces behaved as intended. The gateway reached orders, which also shows that a pod selector matches the pod behind a Service. An orders pod reached `platform-pg-rw` on 5432 and a gateway pod was refused.

**A correction on CoreDNS.** The runbooks expected the CoreDNS target of Prometheus to be down on GKE, because the DNS pods there would not serve the metrics port 9153. It was up, 2 of 2. On GKE a CoreDNS target that is down is a fault like any other. All 25 Prometheus jobs were up.

Whether an ipBlock with the node range reaches a kubelet was not part of these results, so it is still open. No rule depends on it.

## Alternatives considered

- **An ipBlock with the node range for the kubelets.** Narrower, and it is reported to work, but the documentation says it does not. A GKE upgrade could stop the metrics without a warning.
- **A CiliumClusterwideNetworkPolicy with the `host` and `remote-node` entities.** It names exactly the nodes, and GKE supports the resource [9]. It has to be enabled on the cluster, its GKE page does not show entities, Google recommends a newer API for new deployments, and the rule would not be a NetworkPolicy that the offline checks understand. It is the first thing to reconsider if the rule without a peer is too wide.
- **ClusterNetworkPolicy.** The Kubernetes-native successor, in preview on GKE from 1.36.0-gke.4447000 [10].
- **Managed collection of kubelet and cAdvisor metrics.** Supported, and it needs no rule for the kubelet, but it stores the metrics in Cloud Monitoring and is billed. It is off ([ADR-0009](0009-gke-cluster-design.md)).
- **Keep the Service range in the GKE rules.** Harmless, but it reads as if it allowed something.

## Sources

Read on 2026-12-21.

1. [Control communication between Pods and Services using network policies](https://docs.cloud.google.com/kubernetes-engine/docs/how-to/network-policy)
2. [Control Pod egress traffic using FQDN network policies](https://docs.cloud.google.com/kubernetes-engine/docs/how-to/fqdn-network-policies)
3. [Troubleshoot the kubectl command-line tool, Konnectivity proxy](https://docs.cloud.google.com/kubernetes-engine/docs/troubleshooting/kubectl)
4. [Automatically created firewall rules](https://docs.cloud.google.com/kubernetes-engine/docs/concepts/firewall-rules)
5. [Using GKE Dataplane V2, known issues](https://docs.cloud.google.com/kubernetes-engine/docs/how-to/dataplane-v2)
6. [Set up NodeLocal DNSCache](https://docs.cloud.google.com/kubernetes-engine/docs/how-to/nodelocal-dns-cache)
7. [Cilium: Kubernetes network policy](https://docs.cilium.io/en/stable/network/kubernetes/policy/) and [layer 3 policies](https://docs.cilium.io/en/stable/security/policy/layer3/)
8. [A field report on node addresses and `except`](https://github.com/k-k1/agent-fleet/issues/1578) and [its analysis](https://github.com/k-k1/agent-fleet/pull/1583). Not official documentation
9. [Cilium cluster-wide network policies on GKE](https://docs.cloud.google.com/kubernetes-engine/docs/how-to/configure-cilium-network-policy)
10. [ClusterNetworkPolicy on GKE](https://docs.cloud.google.com/kubernetes-engine/docs/how-to/configure-cluster-network-policy)
