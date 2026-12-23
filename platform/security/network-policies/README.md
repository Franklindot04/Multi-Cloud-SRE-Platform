# network-policies

Default-deny network policies for the `kyverno` namespace, with the allow rules the Kyverno controllers need. They are enforced by the VPC CNI on EKS and by Dataplane V2 on GKE; the chart is deployed to both. They have run on GKE and not on EKS yet. Everything here is checked offline by `scripts/network-policies-check.sh`, which evaluates the flows of [the matrix](../../../scripts/tests/fixtures/network-policies/flows.yaml) against the rendered policies. Design: [ADR-0024](../../../docs/adr/0024-network-policies.md); operation: [network policy runbook](../../../docs/runbooks/network-policies.md).

**Order.** Every allow rule has sync wave -2 and the default deny wave -1, so a deny never lands without them. The Application is wave 19, after Kyverno (wave 18).

**The two ranges.** The VPC CNI policy agent matches an egress rule against the address the pod connects to, so the API server and the cluster DNS, which are Services, are reached through the **Service range** (`serviceCidr`, from the annotation `platform.example/service-cidr`). The API server calls the admission webhook from its own network interfaces, which are in the VPC subnets, straight to the pod, so the webhook port accepts the **VPC range** (`vpcCidr`, from `platform.example/vpc-cidr`). Neither is committed, and on EKS the chart refuses to render without them.

**On GKE.** The value `cloud` picks the shape of the rules (`values-aws.yaml`, the default, or `values-gcp.yaml`); Argo CD adds the file of the cluster's cloud. The policies and their names are the same. Dataplane V2 matches the pod behind a Service, and an `ipBlock` matches neither pods nor Services, so with `gcp` the Service range is in no rule, `allow-dns` also names the `node-local-dns` pods, and `allow-kube-api-*` opens TCP 443 to the control plane range (`controlPlaneCidr`, from the annotation `platform.example/control-plane-cidr`), without which the chart refuses to render. The webhook port accepts the `konnectivity-agent` pods in `kube-system`, because the control plane reaches pods through them, and no range. The table shows the rules on EKS. Design: [ADR-0032](../../../docs/adr/0032-network-policies-on-dataplane-v2.md#as-built). It held in [the first session on GKE](../../../docs/adr/0032-network-policies-on-dataplane-v2.md#verified-on-a-cluster).

| Policy | From | To | Port |
| --- | --- | --- | --- |
| `default-deny` | | every pod in `kyverno`, ingress and egress | none |
| `allow-dns` | every pod | `kube-dns` in `kube-system`, and the Service range | UDP and TCP 53 |
| `allow-kube-api-*` | the four controllers and the migration Job | the Service range (the API) | TCP 443 |
| `admission-allow-webhook-from-api-server`, `cleanup-allow-webhook-from-api-server` | the VPC range | the admission and cleanup controllers | TCP 9443 |
| `<controller>-allow-prometheus-scrape` | Prometheus in `observability` | each controller | TCP 8000 |
| `admission-allow-internet-https` | the admission controller | every address except the VPC and Service ranges | TCP 443 |

**The internet rule.** The admission controller will check image signatures and attestations when policies ask for it: it reaches a registry and, for keyless verification, the Sigstore services (Fulcio, Rekor, the TUF root). Those are public addresses that no pod selector can name, so this one policy opens TCP 443 to `0.0.0.0/0` for the admission controller only, leaving out the VPC and Service ranges (which have their own rules). The policy carries an annotation that says why, and `scripts/chart-contract-check.py network-policies` accepts a `/0` range only with that annotation and only on TCP 443. No other pod has egress to the internet.

On GKE the rule cannot be `0.0.0.0/0` with exceptions. A range that holds the address of one node has been reported to open every node, whatever `except` says. So the chart computes the ranges that are left when `internetEgress.notInternet` (the private, link-local, multicast and reserved ranges), the VPC range and the control plane range are cut out of the address space ([`templates/_ranges.tpl`](templates/_ranges.tpl)): 46 ranges with our network, and none of them holds a private address. The chart needs `vpcCidr` for this and refuses to render without it. The rule relies on the nodes having no public address, which the `gcp-gke` module sees to.

**Switching off.** `enabled: false` renders nothing and Argo CD prunes the policies.
