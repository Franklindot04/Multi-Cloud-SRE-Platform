# GCP GKE

Runs a full session on the GKE cluster in `infra/terraform/environments/gcp`: prepare, apply, bootstrap, verify, tear down. The cluster is applied briefly and destroyed at the end of the session. The [network](gcp-network.md) is part of the same stack.

One full session has run (Kubernetes 1.36, Dataplane V2, zonal): the apply, the bootstrap, the network checks and the whole teardown. What it taught is in the [first session notes](#first-session-notes). The checks after the network policies have not all been run on GKE: write down what differs.

The session in order:

1. [Before the session](#before-the-session): APIs and roles, the state bucket, the CPU and disk quotas, the local `terraform.tfvars`.
2. [Apply](#apply), then [the credentials helper](#kubeconfig) and [a look at the cluster](#verify-the-cluster).
3. [Bootstrap Argo CD](#bootstrap-argo-cd) with every flag of a full session.
4. [The verification plan](#verification-plan): the network policies first, then the platform.
5. [Teardown](#teardown) in order, and the [destroy checklist](#destroy-checklist).

Read the [first session notes](#first-session-notes) before the apply.

## Cost

What the stack costs follows from its size and from how long it is up. Check current Google Cloud pricing before applying.

- **Nodes** are the largest part: three to four `e2-standard-2` for a full session. They are Spot VMs by default, which are cheaper and can be taken away at any time.
- **A regional cluster** runs the node counts in each of three zones, so three times the nodes. The default is zonal.
- **Fixed parts** while the stack is up: the cluster itself, Cloud NAT, the KMS key and the boot disks. Logs and metrics are charged by volume.
- **Disks of claims** are not in the Terraform state and stay after `terraform destroy` unless the [teardown](#teardown) removed them.

Destroy the stack as soon as you are done.

## Before the session

- A GCP project you may create resources in, and its project ID
- Terraform 1.11 or later, the Google Cloud CLI, `kubectl`, `helm`, `jq` and the GKE auth plugin (below)
- Everything the session tests merged to `main`: Argo CD reads `main`
- Your public IP address for the control plane allowlist (for example from `curl https://checkip.amazonaws.com`). It goes into `terraform.tfvars` and nowhere else.

### APIs

Enable them once for each project:

```bash
gcloud services enable \
  serviceusage.googleapis.com \
  compute.googleapis.com \
  container.googleapis.com \
  cloudkms.googleapis.com \
  iam.googleapis.com \
  iamcredentials.googleapis.com \
  cloudresourcemanager.googleapis.com \
  storage.googleapis.com \
  --project <PROJECT_ID>
```

Add `dns.googleapis.com` only if `dns_name` is set.

| API | Why |
| --- | --- |
| `serviceusage.googleapis.com` | Enabling the other APIs goes through it, and it checks the quota project that `gcloud auth application-default set-quota-project` sets. It is on by default in new projects |
| `compute.googleapis.com` | The VPC, subnet, Cloud Router, Cloud NAT and firewall rules, and the node VMs |
| `container.googleapis.com` | The GKE cluster and its node pool |
| `cloudkms.googleapis.com` | The key ring and key that encrypt Kubernetes secrets, and the binding for the GKE service agent |
| `iam.googleapis.com` | The node service account, the add-on service accounts and their Workload Identity bindings |
| `iamcredentials.googleapis.com` | Workload Identity Federation for GKE: a Kubernetes service account that impersonates a Google service account (external-dns, cert-manager) gets its tokens through this API |
| `cloudresourcemanager.googleapis.com` | The project IAM bindings for the node service account (and `roles/dns.reader` for the add-ons), and reading the project number for the GKE service agent |
| `storage.googleapis.com` | The Terraform state in the bucket from [terraform-bootstrap](terraform-bootstrap.md) |
| `dns.googleapis.com` (only with `dns_name`) | The Cloud DNS zone and the zone-level bindings for the add-ons |

### IAM roles for the person running Terraform

For a personal sandbox project, `roles/owner` is the simplest. Otherwise grant these, at project level unless noted:

| Role | Why |
| --- | --- |
| `roles/container.admin` | Create, update and delete the cluster and node pool |
| `roles/compute.networkAdmin` | The VPC, subnet, Cloud Router and Cloud NAT. It cannot create or change firewall rules |
| `roles/compute.securityAdmin` | The four firewall rules of the network module (internal, IAP SSH, health checks, deny all) |
| `roles/iam.serviceAccountAdmin` | Create the node and add-on service accounts, and set the Workload Identity binding on the add-on accounts |
| `roles/iam.serviceAccountUser` | Attach the dedicated node service account to the cluster and node pool (`iam.serviceAccounts.actAs`); without it GKE refuses to use that account |
| `roles/resourcemanager.projectIamAdmin` | Grant the node service account its five project roles, and `roles/dns.reader` to the add-on accounts |
| `roles/cloudkms.admin` | Create the key ring and key, and grant the GKE service agent access to the key |
| `roles/serviceusage.serviceUsageAdmin` | Enable the APIs above (`serviceusage.services.enable`) and use the project as the quota project of your application default credentials (`serviceusage.services.use`) |
| `roles/storage.objectAdmin`, **on the state bucket only** | Read and write the state and its lock file. Grant it on the bucket, not the project |
| `roles/dns.admin` (only with `dns_name`) | Create the Cloud DNS zone and grant the add-on accounts `roles/dns.admin` on that zone |

To grant the state bucket role on the bucket only:

```bash
gcloud storage buckets add-iam-policy-binding gs://<STATE_BUCKET_NAME> \
  --member=user:<YOUR_ACCOUNT> --role=roles/storage.objectAdmin
```

### The auth plugin and signing in

```bash
gcloud components install gke-gcloud-auth-plugin
gke-gcloud-auth-plugin --version
gcloud auth login
gcloud auth application-default login
gcloud config set project <PROJECT_ID>
gcloud auth application-default set-quota-project <PROJECT_ID>
```

Apart from the one that enables the APIs, the `gcloud` commands on this page have no `--project`: they use the active project, which has to be the one of the stack.

### The state bucket

Once for each project: create the bucket with the [GCP steps of the bootstrap runbook](terraform-bootstrap.md#gcp), then write the local backend file. It is ignored by Git.

```bash
cd infra/terraform/environments/gcp
cp backend.hcl.example backend.dev.hcl   # replace the placeholders
```

### The CPU and disk quotas

The region has to have room for every node the pool may reach. An `e2-standard-2` has 2 vCPUs:

| Session | `gke_min_node_count`, `gke_max_node_count` | vCPUs at the maximum | With one surge node during a node upgrade |
| --- | --- | --- | --- |
| Verification without the node drain | 3, 4 | 8 | 10 |
| With the whole chaos game day (the drain needs four ready nodes) | 4, 5 | 10 | 12 |

A regional cluster needs three times as much.

The boot disks count too. `pd-balanced`, the default, is an SSD type for the quota: it counts against `SSD_TOTAL_GB` in the region, with the claims of the data layer on top. At the default 50 GB, five nodes (four and one surge node) take 250 GB before any claim.

```bash
gcloud compute regions describe europe-north1 --flatten='quotas[]' \
  --format='value(quotas.metric,quotas.limit,quotas.usage)' \
  | grep -E '^(CPUS|PREEMPTIBLE_CPUS|SSD_TOTAL_GB)[[:space:]]'
gcloud compute project-info describe --flatten='quotas[]' \
  --format='value(quotas.metric,quotas.limit,quotas.usage)' \
  | grep -E '^CPUS_ALL_REGIONS[[:space:]]'
```

Each line is a metric, its limit and what is in use. Expected: the limit less the use is at least the number in the table, for `CPUS` in the region, for `CPUS_ALL_REGIONS`, and for `PREEMPTIBLE_CPUS` when its limit is not zero (Spot nodes count there, and against `CPUS` when it is zero). `SSD_TOTAL_GB` must have room for the number of nodes, surge node included, times `gke_disk_size_gb`, plus the claims. If it does not, set `gke_disk_size_gb = 30`, or `gke_disk_type = "pd-standard"`, which is slower and does not count there. If another limit is too low, ask for a higher one on the Quotas page before the session, or plan a smaller one.

### The local tfvars

Put the inputs in a local `terraform.tfvars`, so the project ID and your address stay out of the shell history. `terraform.tfvars` is ignored by Git; the example explains each value.

```bash
cd infra/terraform/environments/gcp
cp terraform.tfvars.example terraform.tfvars   # replace the placeholders
```

- **The node counts** from the table above. Set them before the first apply: the pool starts with `gke_min_node_count` nodes, and changing that number later replaces the pool.
- **The boot disks,** `gke_disk_size_gb` and `gke_disk_type`, from the quota check above.
- **`gke_kms_name_suffix`.** A KMS key ring cannot be deleted, so the one of an earlier cluster of the same name still exists. Use an unused suffix (`-2`, then `-3`), or import the ring; see the [module README](../../infra/terraform/modules/gcp-gke/README.md#re-creating-the-cluster). Leave it empty for the first apply in a project.

## Apply

The network and the cluster are applied together. Terraform creates the network first because the cluster depends on it.

```bash
cd infra/terraform/environments/gcp
terraform init -backend-config=backend.dev.hcl
terraform plan -out=tfplan
```

Review the plan. Expect the network resources plus a node service account with five IAM bindings, a KMS key ring, key and IAM binding, the cluster and one node pool. The plan names the project in many places: do not paste it. Then:

```bash
terraform apply tfplan
rm tfplan
```

Creation takes roughly 10 to 15 minutes. Do not set `nat_mode=none` while the cluster exists: private nodes need Cloud NAT to pull from non-Google registries.

## Reading outputs

`project_id` is a sensitive output: `terraform output` shows it as `<sensitive>`. It is only there to confirm the target, and nothing should print it. Read the values you need by name with `-raw`:

```bash
terraform output -raw region; echo
terraform output -raw cluster_name; echo
terraform output -raw cluster_location; echo
terraform output -raw vpc_cidr; echo           # the VPC /16: nodes, pods and Services
terraform output -raw master_ipv4_cidr; echo   # the control plane /28, outside the VPC
```

Never run `terraform output project_id`, `terraform output -raw project_id` or `terraform output -json`: asking for a sensitive output by name, `-raw` and `-json` all print it in clear text. `scripts/gke-credentials.sh`, `scripts/bootstrap-argocd.sh` and `scripts/teardown-prep.sh` read it into a variable, to select or compare the project, and never print it; no other script should read it. Several other outputs contain the project ID as part of their value (`get_credentials_command`, `workload_pool`, `node_service_account_email`, `kms_key_id`, `network_id` and the add-on service account emails), so do not paste the full `terraform output` listing into a ticket or chat either. The kubeconfig context name that a plain `get-credentials` writes contains it too, which is why the next step uses a script.

## Kubeconfig

From the repository root:

```bash
scripts/gke-credentials.sh
```

It reads the cluster name, its location and the project ID from the Terraform outputs, gets the credentials, and names the context after the cluster. It prints that name and nothing else, for example `multi-cloud-sre-dev`; use it as `<GKE_CONTEXT>` below. The cluster also becomes the current context.

- Running it again replaces the context, for example after the cluster was re-created with a new address. If a context of that name belongs to another cluster, such as an EKS context renamed to the same default cluster name, it changes nothing and says so: rename or delete that context first.
- When a step fails, it says which one, without the message of `terraform`, `gcloud` or `kubectl`, because those name the project or the account. Run the failing command yourself for the details, and do not paste its output anywhere.
- Only the context is renamed. The cluster and user entries in the kubeconfig keep the names `gcloud` gave them, which contain the project ID: list contexts with `kubectl config get-contexts -o name`, and do not paste the output of `kubectl config get-contexts` or `kubectl config view`.

This needs `gke-gcloud-auth-plugin` on your path, and your IP in `master_authorized_cidrs`. If the IP changes, update the variable and apply.

## Verify the cluster

From `infra/terraform/environments/gcp`:

```bash
kubectl --context <GKE_CONTEXT> get nodes
kubectl --context <GKE_CONTEXT> get pods -n kube-system
gcloud container clusters describe "$(terraform output -raw cluster_name)" \
  --location "$(terraform output -raw cluster_location)" \
  --format='yaml(status,networkConfig.datapathProvider,databaseEncryption.state,privateClusterConfig.enablePrivateNodes)'
gcloud container clusters describe "$(terraform output -raw cluster_name)" \
  --location "$(terraform output -raw cluster_location)" \
  --format='value(masterAuthorizedNetworksConfig.cidrBlocks.len())'
```

Expected: every node `Ready`, as many as `gke_min_node_count`; the system pods Running (`kube-dns`, `anetd`, `konnectivity-agent`, `gke-metrics-agent`); `status: RUNNING`, `ADVANCED_DATAPATH`, `ENCRYPTED` and `enablePrivateNodes: true`; and as many authorized networks as you put in `master_authorized_cidrs`.

Confirm that a pod can pull an image through Cloud NAT and run. The registry is not Google's, so the image can only come over the NAT:

```bash
kubectl --context <GKE_CONTEXT> run smoke-test --image=public.ecr.aws/docker/library/busybox:stable --restart=Never -- sleep 60
kubectl --context <GKE_CONTEXT> wait --for=condition=Ready pod/smoke-test --timeout=180s
kubectl --context <GKE_CONTEXT> delete pod smoke-test
```

## Bootstrap Argo CD

In the GCP stage, Argo CD runs on the GKE cluster itself and manages only that cluster ([ADR-0031](../adr/0031-argocd-hub-on-gke.md)). The bootstrap needs `kubectl`, `helm`, `jq`, `terraform` and `gcloud`, and not the AWS CLI.

From the repository root, with the context name that `scripts/gke-credentials.sh` printed. These are the flags of a full session; read the dry run first:

```bash
./scripts/bootstrap-argocd.sh --cloud gcp --context <GKE_CONTEXT> --dry-run \
  --enable-policy --enable-progressive-delivery --enable-data --enable-observability --enable-remediation \
  --enable-apps --apps-profile data
```

Expected: the printed cluster Secret has `"platform.example/cloud": "gcp"`, `"true"` for the labels `policy`, `progressive-delivery`, `data`, `observability`, `remediation` and `apps`, the three address ranges below (as placeholders, because a dry run reads nothing), and no warning about a missing remediation digest. Then run it again without `--dry-run`.

**Secrets** are in the generated mode: the passwords are made in the cluster. That is the default and needs no flag and nothing to seed. `--enable-external-secrets` reads AWS Parameter Store and is refused on GKE.

The script writes every label on each run, so repeat all the flags when you run it again. To bring the platform up one layer at a time instead, for example after a network policy check failed, start with `--enable-apps` alone (the memory profile) and add the flags one by one.

The script stops before it changes anything unless the context's server is the endpoint of the cluster from Terraform and the active `gcloud` project is the project from Terraform. It prints neither, and it refuses a context that still has the long `gke_` name.

It writes these annotations for the charts:

| Annotation | Terraform output |
| --- | --- |
| `platform.example/cluster-name`, `platform.example/region` | `cluster_name`, `region` |
| `platform.example/vpc-cidr` | `vpc_cidr` |
| `platform.example/service-cidr` | `services_cidr` |
| `platform.example/control-plane-cidr` | `master_ipv4_cidr`: the control plane is outside the VPC, so `vpc-cidr` does not cover it. The network policies use it for the rules to the API server, and their charts refuse to render without it |

The opt-in flags are the same as on EKS ([Argo CD runbook](argocd.md)), except for what is AWS-only:

| AWS-only | On GKE |
| --- | --- |
| AWS Load Balancer Controller and its IAM role | Not deployed. GKE has its own ingress controller, and the ingress of the gateway stays off by default |
| metrics-server | Not deployed. GKE has it built in |
| External Secrets Operator, `--enable-external-secrets` and `scripts/seed-secrets.sh` (Parameter Store) | The flag is refused; the passwords are generated in the cluster |
| `--hosted-zone-id` (Route 53) | Refused |
| Network policies of the `external-secrets` namespace | Not deployed, like the operator |

`--enable-external-dns` and `--enable-dns01` are not AWS-only, but the script refuses them on GKE for now: both add-ons need the project ID on the cluster Secret, and the script does not write it there.

Then open the UI and rotate the password as in the [Argo CD runbook](argocd.md#apply-order), steps 4 and 5.

## Verification plan

In this order. **Stop at the first check that fails:** a later one cannot be trusted while an earlier one is wrong. The network policies come first because every layer has a default deny and the rules for Dataplane V2 rest on points that were inferred and then [confirmed in one session](../adr/0032-network-policies-on-dataplane-v2.md#verified-on-a-cluster). The steps in brackets are those of the [EKS plan](progressive-delivery.md#checks-for-the-next-apply-session), which has more detail on some of them.

| Checks | What | Steps of the EKS plan |
| --- | --- | --- |
| 1 to 7 | Applications and network policies | 6 to 8 |
| 8 | Kyverno and the policy reports | 9 |
| 9 | Resilience | 10 |
| 10 to 12 | The Argo Rollouts controller, its metrics, the canary | 12 to 14 |
| 13 to 16 | Remediation | 20 to 25 |
| 17 | A restart survives Argo CD | 26 |
| 18 to 21 | The chaos game day | 16 to 19 |

Steps 1 and 2 are done before the apply (`main`, the node count), steps 4 and 5 are the apply and the bootstrap above, and step 15 is the [teardown](#teardown).

### Skipped on GKE

| Skipped | Why |
| --- | --- |
| Step 3, `scripts/seed-secrets.sh --check` | AWS-only: the parameters are in AWS Parameter Store. The generated mode has nothing to seed |
| Step 11, external secrets | AWS-only: the store reads Parameter Store with an IAM role, so the operator is not deployed on GKE |
| The chaos experiment `eso-down` in step 19 | It scales down the External Secrets Operator, which is not there. Its probe refuses the run in the generated mode |
| The `aws-node` and `vpc-cni` checks of the EKS and network policy runbooks | AWS-only: they check the policy agent of the VPC CNI. Dataplane V2 always enforces |
| The Application `metrics-server-*` in the resilience checks | AWS-only add-on. The metrics API itself is checked below |

One question of ADR-0032 is left open on purpose: whether an ipBlock with the node range reaches a kubelet. No rule depends on it.

### Set up the shell

From the repository root. `kubectl debug` needs the file `/tmp/debug-container.json` from the [network policy runbook](network-policies.md#check-after-an-apply), which also explains the options:

```bash
CTX=<GKE_CONTEXT>
kubectl config use-context "$CTX"   # the chaos scripts use the current context
export DEBUG_IMAGE='docker.io/library/busybox:1.37@sha256:a7dbc319b1438115a207e11930dc4bb3e643dcb3ec0bdd694bb36cd8fad289ec'
probe() {
  local ns="$1" selector="$2" pod
  shift 2
  pod="$(kubectl --context "$CTX" -n "$ns" get pod -l "$selector" -o jsonpath='{.items[0].metadata.name}')"
  kubectl --context "$CTX" -n "$ns" debug -it "$pod" --image="$DEBUG_IMAGE" --profile=restricted --custom=/tmp/debug-container.json -q -- "$@"
}
```

In a second terminal, for every check that reads Prometheus:

```bash
kubectl --context <GKE_CONTEXT> -n observability port-forward svc/kube-prometheus-stack-prometheus 9090:9090
```

### Network policies

**Check 1. The Applications and the policies are there** (step 6). Give the waves ten minutes.

```bash
kubectl --context "$CTX" -n argocd get applications
kubectl --context "$CTX" -n kube-system get daemonset anetd
kubectl --context "$CTX" get networkpolicy -A
```

Expected: every Application `Synced` and `Healthy`, with no `eso-*`, `metrics-server-*` or `aws-load-balancer-controller-*` among them; `anetd` ready on every node; a `default-deny` in `data`, `observability`, `kyverno` and `argo-rollouts`, and the policies of each service in `shop`. An Application that says `controlPlaneCidr must be set` needs the bootstrap run again. If Applications hang because DNS or the API server is cut off, checks 2 and 3 say so; go on to them.

**Check 2. DNS** (step 7). Which pods answer, then a lookup from each namespace:

```bash
kubectl --context "$CTX" -n kube-system get pods -l 'k8s-app in (kube-dns, node-local-dns)' --show-labels
probe shop app.kubernetes.io/name=orders nslookup kubernetes.default.svc.cluster.local
probe data cnpg.io/cluster=platform-pg nslookup kubernetes.default.svc.cluster.local
probe observability app.kubernetes.io/name=grafana nslookup kubernetes.default.svc.cluster.local
```

Expected: `kube-dns` pods, and one `node-local-dns` pod for each node when the DNS cache is on; each lookup prints an address. On a timeout, compare the labels with the two peers of `orders-allow-dns` (`allow-dns` in the other namespaces), and read the `nameserver` in `/etc/resolv.conf` of the pod ([details](network-policies.md#on-gke-dataplane-v2)).

**Check 3. The API server** (step 8). First whether its address is in the range of the policies, without showing the address. Then the path from a pod that is allowed and from one that is not:

```bash
python3 - "$(kubectl --context "$CTX" -n argocd get secret cluster-in-cluster -o jsonpath='{.metadata.annotations.platform\.example/control-plane-cidr}')" \
  "$(kubectl --context "$CTX" get endpointslices -l kubernetes.io/service-name=kubernetes -o jsonpath='{.items[0].endpoints[0].addresses[0]} {.items[0].ports[0].port}')" << 'PY'
import ipaddress, sys
address, port = sys.argv[2].split()
print("in range:", ipaddress.ip_address(address) in ipaddress.ip_network(sys.argv[1]), "port:", port)
PY
probe observability app.kubernetes.io/name=prometheus sh -c 'nc -w 3 kubernetes.default.svc 443 </dev/null && echo OPEN || echo closed'
probe observability app.kubernetes.io/name=loki sh -c 'nc -w 3 kubernetes.default.svc 443 </dev/null && echo OPEN || echo closed'
```

Expected: `in range: True port: 443`, then `OPEN`, then `closed`. If the first is `False`, `platform.example/control-plane-cidr` is not the range the API server answers from, and every `allow-kube-api-*` policy is wrong.

**Check 4. The webhooks.** The control plane reaches a webhook through the `konnectivity-agent` pods, which the policies name:

```bash
kubectl --context "$CTX" -n kube-system get pods -l k8s-app=konnectivity-agent
time kubectl --context "$CTX" -n shop rollout restart deployment/payments --dry-run=server
kubectl --context "$CTX" -n kyverno logs deploy/kyverno-admission-controller --since=2m
```

Expected: the agents are Running; the dry run returns at once; the log has no timeouts. The webhooks fail open, so the request is accepted either way: a pause of about ten seconds means the call was dropped. If the source in the [policy log](network-policies.md#on-gke-dataplane-v2) is the control plane and not an agent, the assumption in ADR-0032 is wrong: turn the Kyverno policies off ([roll back](network-policies.md#roll-back)) and record it.

**Check 5. The kubelet scrape.** With the port-forward running:

```bash
curl -s http://localhost:9090/api/v1/targets | jq -r '.data.activeTargets[] | select(.scrapePool | test("kubelet")) | "\(.scrapePool) \(.health)"' | sort | uniq -c
curl -s http://localhost:9090/api/v1/targets | jq -r '.data.activeTargets[] | select(.health != "up") | .scrapePool' | sort | uniq -c
```

Expected: every kubelet pool `up`, with one target for each node (`prometheus-allow-to-kubelets`, the rule without a peer). The second command prints nothing: the CoreDNS pool is up on GKE as well, and in the first session all 25 jobs were. A pool that is listed is usually a scrape that a policy drops.

**Check 6. The request path and the denied paths** (step 8). The first two are the positive control for the last two:

```bash
probe shop app.kubernetes.io/name=gateway wget -q -O- -T 3 http://orders:8081/readyz
probe shop app.kubernetes.io/name=orders sh -c 'nc -w 3 platform-pg-rw.data.svc 5432 </dev/null && echo OPEN || echo closed'
probe shop app.kubernetes.io/name=payments sh -c 'wget -q -O- -T 3 http://orders:8081/readyz > /dev/null && echo "open (should be closed)" || echo closed'
probe shop app.kubernetes.io/name=gateway sh -c 'nc -w 3 platform-pg-rw.data.svc 5432 </dev/null && echo OPEN || echo closed'
```

Expected: a small JSON document, `OPEN`, `closed`, `closed`. If the gateway cannot reach orders through the Service but can reach the address of its pod, the policy does not see the pod behind the Service. That is the central assumption of ADR-0032: stop, and enable nothing else. The remaining paths are in the [network policy runbook](network-policies.md#3-the-services-and-the-data-layer).

**Check 7. Logs, and the nodes stay closed.** Alloy reads through the API server and pushes to Loki; the Kyverno admission controller may reach the internet on 443 and no node:

```bash
kubectl --context "$CTX" -n observability logs deploy/alloy -c alloy --tail=50
probe kyverno app.kubernetes.io/component=admission-controller sh -c 'nc -w 3 ghcr.io 443 </dev/null && echo OPEN || echo closed'
probe kyverno app.kubernetes.io/component=admission-controller sh -c 'nc -w 3 <NODE_INTERNAL_IP> 443 </dev/null && echo OPEN || echo closed'
```

Expected: no error about the API server or about pushing; `OPEN`; `closed`. Nothing listens on 443 on a node, so only the denied entry in the policy log proves the last one.

### Kyverno

**Check 8. The engine, the policies and a report** (step 9), with the details in the [Kyverno runbook](kyverno.md#check-after-an-apply):

```bash
kubectl --context "$CTX" -n kyverno get deployments
kubectl --context "$CTX" get validatingpolicies.policies.kyverno.io,imagevalidatingpolicies.policies.kyverno.io
kubectl --context "$CTX" get validatingwebhookconfigurations,mutatingwebhookconfigurations -o json \
  | jq -r '.items[] | select(.metadata.name | startswith("kyverno")) | .webhooks[]?.failurePolicy' | sort | uniq -c
kubectl --context "$CTX" -n shop get policyreports.wgpolicyk8s.io
```

Expected: four Deployments with one ready pod each; six policies, each in `Audit`; only `Ignore` as the failure policy; a report for `shop` that lists the services. A report that stays empty after a few minutes is a matter for the log of the background controller. Nothing is blocked.

### Resilience

**Check 9. Autoscalers, budgets, priority classes and the second PostgreSQL instance** (step 10), with the details in the [resilience runbook](resilience.md#check-after-an-apply):

```bash
kubectl --context "$CTX" get apiservice v1beta1.metrics.k8s.io
kubectl --context "$CTX" top nodes
kubectl --context "$CTX" -n shop get hpa,pdb
kubectl --context "$CTX" get priorityclass
kubectl --context "$CTX" -n data get cluster.postgresql.cnpg.io platform-pg
kubectl --context "$CTX" -n data get pods -l cnpg.io/cluster=platform-pg -o wide
kubectl --context "$CTX" get nodes -L topology.kubernetes.io/zone,cloud.google.com/gke-spot
```

Expected: the metrics API is available, served by GKE; an autoscaler for the gateway and for orders (minimum 2, maximum 4) with a CPU value that is not `<unknown>`; a budget for the gateway, orders and payments and none for the notifier; the classes `platform-addons-critical`, `platform-apps` and `platform-observability` next to those of GKE; PostgreSQL healthy, with two instances on two nodes. With the default zonal cluster every node is in one zone, so the spread is over nodes only. Unlike on EKS, the node pool scales by itself between its two counts: a Pending pod may bring a node. The [drain test](resilience.md#drain-test) is optional here, because the game day drains a node.

### The controller and the canary

**Check 10. The controller** (step 12):

```bash
kubectl --context "$CTX" -n argo-rollouts get deployments,pods,networkpolicy
kubectl --context "$CTX" get crd | grep argoproj.io
kubectl --context "$CTX" -n argo-rollouts logs deploy/argo-rollouts --tail=50
```

Expected: `argo-rollouts` 1/1; the CRDs `rollouts`, `analysisruns`, `analysistemplates`, `clusteranalysistemplates` and `experiments`; five policies; no error about the API server in the log.

**Check 11. The metrics that the alerts and the analysis need** (step 13). In Prometheus:

```text
up{job="argo-rollouts"}
rollout_info{namespace="shop"}
count by (pod) (http_requests_total{service="gateway"})
```

Expected: `1`; one series with `phase="Completed"`; one series for each gateway pod, named `gateway-<hash>-<suffix>`. The dashboard **Progressive delivery** loads in Grafana.

**Check 12. The canary** (step 14). The tests of [a controlled test release](progressive-delivery.md#a-controlled-test-release), with `<GKE_CONTEXT>` for the context, in this order: the starting point, the load pod, a good release, a bad one (errors, then slow), an idle one. Each is a pull request to `main`. Watch with:

```bash
kubectl --context "$CTX" -n shop get rollout gateway
kubectl --context "$CTX" -n shop get analysisrun
```

Expected: the good release ends `Healthy` after about ten minutes, with a `Successful` run; the bad ones end `Degraded`, with a `Failed` run and the stable pods serving; the idle one stays `Suspended`, with an `Inconclusive` run. A run that ends in `Error` could not reach Prometheus: `controller-allow-prometheus-query` in `argo-rollouts` and `prometheus-allow-from-argo-rollouts` in `observability`. Delete the load pod and its policy afterwards:

```bash
kubectl --context "$CTX" -n shop delete pod loadgen
kubectl --context "$CTX" -n shop delete networkpolicy loadgen-to-gateway
```

### Remediation

The flag is in the bootstrap command above, so step 20 is done. The details are in the [remediation runbook](remediation.md).

**Check 13. The Application and the pod** (step 21):

```bash
kubectl --context "$CTX" -n argocd get application observability-remediation-in-cluster
kubectl --context "$CTX" -n observability get deploy,pods -l app.kubernetes.io/name=remediation
kubectl --context "$CTX" -n observability logs deploy/remediation --tail=20
```

Expected: `Synced` and `Healthy`, one pod 1/1, and a log that says it started in mode `dry-run`.

**Check 14. Its rights are only reads** (step 22). GKE combines Kubernetes RBAC with IAM; a Kubernetes service account has no IAM role here, so the answers are those of RBAC:

```bash
SA=system:serviceaccount:observability:remediation
kubectl --context "$CTX" auth can-i list pods -n shop --as "$SA"
kubectl --context "$CTX" auth can-i get configmap/remediation-stop -n observability --as "$SA"
kubectl --context "$CTX" auth can-i get secrets -n shop --as "$SA"
kubectl --context "$CTX" auth can-i get pods --subresource=log -n shop --as "$SA"
kubectl --context "$CTX" auth can-i delete pods -n shop --as "$SA"
kubectl --context "$CTX" auth can-i get configmap/other -n observability --as "$SA"
```

Expected: `yes` twice, then `no` four times.

**Check 15. The routing and a dry-run snapshot** (steps 23 and 24). In Prometheus, `up{job="remediation"}`. Then fire the test alert of [Test it](remediation.md#test-it) at Alertmanager, through:

```bash
kubectl --context "$CTX" -n observability port-forward svc/kube-prometheus-stack-alertmanager 9093:9093
```

Expected: `1`; the receiver `remediation` under **Status** in Alertmanager; in Grafana a decision record `dry_run` and the snapshot parts `alert`, `queries` and `plan` for the fingerprint of the alert.

**Check 16. The kill switch** (step 25). Create the ConfigMap, fire the alert again with a new label value, then delete the ConfigMap:

```bash
kubectl --context "$CTX" -n observability create configmap remediation-stop
kubectl --context "$CTX" -n observability delete configmap remediation-stop
```

Expected: the decision `skipped` with the reason `kill_switch`, and nothing else.

### A restart survives Argo CD

**Check 17** (step 26):

```bash
kubectl --context "$CTX" -n shop rollout restart deployment/payments
kubectl --context "$CTX" -n shop rollout status deployment/payments
sleep 300
kubectl --context "$CTX" -n shop get deployment payments -o jsonpath='{.spec.template.metadata.annotations}{"\n"}'
kubectl --context "$CTX" -n argocd get application apps-payments-in-cluster
```

Expected: five minutes later the annotation `kubectl.kubernetes.io/restartedAt` is still there and the Application is `Synced` and `Healthy`.

### Chaos game day

Only when everything above passed, the cluster is healthy and no page alert is firing. The prerequisites, what to watch and what to do when a hypothesis fails are in the [chaos runbook](chaos.md). The scripts use the current context and take the cluster name from it.

**Check 18. The load helper** (step 16):

```bash
scripts/chaos-load.sh start
scripts/chaos-load.sh status
```

Expected: the pod `chaos-load` is Running, and in Prometheus `sum(rate(http_requests_total{service="gateway", route!~"/healthz|/readyz|/metrics|/version"}[1m]))` is near 2. It ends by itself after half an hour; start it again when it does.

**Check 19. Validate and dry-run every experiment** (step 17):

```bash
scripts/chaos-run.sh --validate chaos/experiments/*.yaml
for f in chaos/experiments/*.yaml; do scripts/chaos-run.sh "$f"; done
```

Expected: `ok` for each file; each dry run prints a plan, names the cluster and nothing else of the context, and says that nothing was changed.

**Check 20. The first two for real** (step 18), one at a time, typing the cluster name to confirm:

```bash
scripts/chaos-run.sh chaos/experiments/gateway-pod-kill.yaml --execute
scripts/chaos-run.sh chaos/experiments/payments-pod-kill.yaml --execute
```

Expected: `Hypothesis HELD`, status 0, a result file, the pods back and no alert.

**Check 21. The others, in the order of the [first game day](chaos.md#the-first-game-day)** (step 19), without `eso-down`:

| Order | Experiment | Before it, and undone after it |
| --- | --- | --- |
| 3 | `rollouts-controller-down` | Pause `delivery-argo-rollouts-in-cluster` |
| 4 | `eso-down` | **Skipped on GKE** |
| 5 | `kyverno-admission-down` | Pause `policy-kyverno-in-cluster` |
| 6 | `valkey-down` | Pause `data-valkey-in-cluster` |
| 7 | `isolated-gateway-pod` | |
| 8 | `orders-pod-kill-under-load` | |
| 9 | `rabbitmq-pod-kill` | |
| 10 | `postgres-primary-failover` | |
| 11 | `node-drain` | Four ready nodes. With fewer it is refused |

Pause an Application, run the experiment, resume the Application and look for leftovers:

```bash
kubectl --context "$CTX" -n argocd annotate application <APPLICATION> argocd.argoproj.io/skip-reconcile=true
scripts/chaos-run.sh chaos/experiments/<EXPERIMENT>.yaml --execute
kubectl --context "$CTX" -n argocd annotate application <APPLICATION> argocd.argoproj.io/skip-reconcile-
scripts/chaos-run.sh --cleanup
```

Expected: each ends in 0, or in a finding in its result file; a status 5 means the pause did not hold. `--cleanup` lists only the load helper. On Spot nodes a node can also go away by itself during a run: check `kubectl get nodes` before you call a failure a finding.

## Teardown

In this order. Each step needs the one before it.

1. **Stop the load, and clean up after the chaos runs.** The other namespaces are the ones the experiments touch:

   ```bash
   kubectl config use-context <GKE_CONTEXT>
   scripts/chaos-load.sh stop
   scripts/chaos-run.sh --cleanup --namespace shop --namespace data --namespace kyverno --namespace argo-rollouts
   ```

   Expected: `No leftover of a chaos run.` Otherwise run the second command again with `--execute`. Resume every Application that is still paused (check 21).

2. **Prepare the cluster.** Read the dry run, which calls neither `gcloud` nor Terraform:

   ```bash
   scripts/teardown-prep.sh --cloud gcp --context <GKE_CONTEXT> --dry-run
   scripts/teardown-prep.sh --cloud gcp --context <GKE_CONTEXT>
   ```

   It has 21 steps. Steps 1 to 13 are [the same as on EKS](data-layer.md#with-the-script): they remove the cluster Secret labels, wait for the Applications, and delete the policies, the databases, the claims and what holds them. Steps 14 to 21 then look for what GKE created and Terraform does not know:

   | Step | Must be gone | Listed with |
   | --- | --- | --- |
   | 14 | Persistent disks named `pvc-*` | `gcloud compute disks list` |
   | 15 | Forwarding rules | `gcloud compute forwarding-rules list` |
   | 16 | Target proxies | `gcloud compute target-http-proxies list`, `gcloud compute target-https-proxies list` |
   | 17 | URL maps | `gcloud compute url-maps list` |
   | 18 | Backend services | `gcloud compute backend-services list` |
   | 19 | Health checks | `gcloud compute health-checks list`, `gcloud compute http-health-checks list` |
   | 20 | Network endpoint groups | `gcloud compute network-endpoint-groups list` |
   | 21 | Firewall rules named `k8s-*` | `gcloud compute firewall-rules list` |

   Steps 15 to 20 count only the names GKE gives such objects: `k8s-*`, `k8s1-*`, `k8s2-*`, and `a` with 31 hexadecimal digits for a `LoadBalancer` Service. The ingress of the gateway is off by default, so normally there are none. The script reads the project and the location from Terraform, prints names and counts only, and stops at the first step that finds something after the timeout: see [leftovers](#leftovers). Expected at the end: `Teardown preparation finished.`

3. **Remove Argo CD.** The script is the same on both clouds and has 11 steps:

   ```bash
   scripts/teardown-argocd.sh --context <GKE_CONTEXT> --dry-run
   scripts/teardown-argocd.sh --context <GKE_CONTEXT>
   ```

   Expected at the end: `Argo CD is removed.`

4. **Destroy the stack.** The outputs are gone afterwards, so keep the names for the checklist first, in the same shell. If `gke_deletion_protection` was enabled, set it to `false` in `terraform.tfvars` and apply before this.

   ```bash
   cd infra/terraform/environments/gcp
   CLUSTER="$(terraform output -raw cluster_name)"
   NETWORK="$(terraform output -raw network_name)"
   REGION="$(terraform output -raw region)"
   terraform destroy
   ```

   Expected: `Destroy complete!` It takes the node pool and the cluster first, then the network.

5. **Remove the context,** which points at nothing now: `kubectl config delete-context <GKE_CONTEXT>`.

6. **Before the next apply in this project,** set a new `gke_kms_name_suffix`: the key ring of this cluster remains.

### Leftovers

When `scripts/teardown-prep.sh` stops at step 14 or later, it prints the names it found. GKE removes its load balancers and disks by itself while the cluster runs, but it can take a few minutes: run the script again first. If a name stays:

- **Is it yours?** The name of a load balancer part does not say which cluster made it. With a second cluster in the same project and region, look before you delete.
- **A disk:** its claim is gone, so nothing in the cluster uses it. `gcloud compute disks delete <NAME> --zone <ZONE>`.
- **Load balancer parts:** delete the `Ingress` or the `Service` of type `LoadBalancer` if it still exists (`kubectl --context <GKE_CONTEXT> get ingress,service -A`). If it does not, delete the parts in the order of the steps, from the forwarding rule to the firewall rule, because each one is used by the one before it: `gcloud compute forwarding-rules delete <NAME> --global`, or `--region <REGION>`, and so on. A network endpoint group takes `--zone`.

Then run the script again: the steps that are done pass at once. `gcloud` answers a deletion with the full path of the object, project included.

## Destroy checklist

In the shell of step 4 of the teardown. The commands print names or counts only. Each one must print nothing, or `0`, unless it says otherwise:

- [ ] GKE cluster: `gcloud container clusters list --filter="name=$CLUSTER" --format='value(name)'`
- [ ] Node VMs: `gcloud compute instances list --filter='name~^gke-' --format='value(name)'`
- [ ] **Persistent disks of claims,** which Terraform does not manage, and node boot disks: `gcloud compute disks list --format='value(name)' | grep -c -E '^(pvc|gke)-'`
- [ ] Forwarding rules: `gcloud compute forwarding-rules list --format='value(name)'`
- [ ] Target proxies: `gcloud compute target-http-proxies list --format='value(name)'` and `gcloud compute target-https-proxies list --format='value(name)'`
- [ ] Target pools of older `LoadBalancer` Services: `gcloud compute target-pools list --format='value(name)'`
- [ ] URL maps: `gcloud compute url-maps list --format='value(name)'`
- [ ] Backend services: `gcloud compute backend-services list --format='value(name)'`
- [ ] Health checks: `gcloud compute health-checks list --format='value(name)'` and `gcloud compute http-health-checks list --format='value(name)'`
- [ ] Network endpoint groups: `gcloud compute network-endpoint-groups list --format='value(name)'`
- [ ] Reserved addresses: `gcloud compute addresses list --format='value(name)'`
- [ ] Firewall rules of the VPC: `gcloud compute firewall-rules list --filter="network~/$NETWORK\$" --format='value(name)'`
- [ ] Cloud Router, and Cloud NAT with it: `gcloud compute routers list --filter="name=$NETWORK" --format='value(name)'`
- [ ] Subnet: `gcloud compute networks subnets list --filter="name=$NETWORK-nodes" --format='value(name)'`
- [ ] VPC: `gcloud compute networks list --filter="name=$NETWORK" --format='value(name)'`
- [ ] Node service account: `gcloud iam service-accounts list --format='value(email)' | grep -c "^$CLUSTER-nodes@"`
- [ ] Its role bindings: `gcloud projects get-iam-policy "$(gcloud config get-value project 2> /dev/null)" --flatten='bindings[].members' --filter="bindings.members:$CLUSTER-nodes" --format='value(bindings.role)'`
- [ ] KMS key versions scheduled for destruction. The key ring stays, since it cannot be deleted. List the rings, then count the versions by state; expect only `DESTROY_SCHEDULED` or `DESTROYED`:

  ```bash
  gcloud kms keyrings list --location "$REGION" --format='value(name.basename())'
  gcloud kms keys versions list --key secrets --keyring <KEY_RING> --location "$REGION" --format='value(state)' | sort | uniq -c
  ```

- [ ] The state bucket is still there on purpose, for the next session ([terraform-bootstrap](terraform-bootstrap.md#teardown))

A project that holds other things lists those too; compare with what was there before the session. If the destroy fails on the subnet or the VPC, something in the list still uses it, usually a firewall rule, a forwarding rule or a network endpoint group.

## First session notes

**No capacity in the zone.** The first apply failed in `europe-north1-a` with `GCE_STOCKOUT`: the zone had no room for the Spot nodes. Set another zone of the region in `terraform.tfvars`, for example `gke_location = "europe-north1-b"`, and plan again. If the cluster already exists in the old zone, the plan replaces it.

**The disk quota.** The [quota check](#the-cpu-and-disk-quotas) has to cover `SSD_TOTAL_GB`, not only the CPUs. The session used `gke_disk_size_gb = 30`, because five nodes at 50 GB would have used a quota of 250 GB before any volume claim. `gke_disk_type = "pd-standard"` takes the boot disks off that quota.

**After a destroy** the KMS key ring stays. Set an unused `gke_kms_name_suffix` before the next apply ([the local tfvars](#the-local-tfvars)).

**Argo CD ran out of memory.** The repo server (512Mi) and the application controller (1Gi) were OOMKilled. Their limits are 1Gi and 2Gi now. The crash of the controller left operations stuck in `Retrying`. The commands to recover, with the explanation in the [Argo CD runbook](argocd.md#recover-a-stuck-operation):

1. List the operations in progress. One is stuck when its message does not change and the time of its next attempt has passed:

   ```bash
   CTX=<GKE_CONTEXT>
   kubectl --context "$CTX" -n argocd get applications -o json \
     | jq -r '.items[] | select(.operation != null) | [.metadata.name, .status.operationState.phase, .status.operationState.startedAt, .status.operationState.message] | @tsv'
   ```

2. Remove it, both the request and its recorded state, once the controller is ready again:

   ```bash
   APP=<APPLICATION>     # for example policy-kyverno-in-cluster
   kubectl --context "$CTX" -n argocd patch application "$APP" --type merge \
     -p '{"operation":null,"status":{"operationState":null}}'
   ```

3. If the first command shows no new operation for it after a minute and the Application is still `OutOfSync`, start a sync with the Application's own options:

   ```bash
   OPERATION="$(kubectl --context "$CTX" -n argocd get application "$APP" -o json | jq -c '{operation: {
     initiatedBy: {username: "kubectl"},
     sync: {prune: (.spec.syncPolicy.automated.prune // false), syncOptions: (.spec.syncPolicy.syncOptions // [])},
     retry: (.spec.syncPolicy.retry // {})}}')"
   echo "$OPERATION"
   kubectl --context "$CTX" -n argocd patch application "$APP" --type merge -p "$OPERATION"
   ```

   Never write an operation with an empty `syncOptions`: it does not fall back to those of the Application. Kyverno's CRDs were applied that way without `ServerSideApply=true` and failed on the annotation limit of 262144 bytes.

**Kyverno stayed `OutOfSync`** after a good sync, on its `policies.kyverno.io` CRDs. The Applications with server-side apply now have `ServerSideDiff=true` ([why](../../platform/argocd/README.md#server-side-apply-and-diff)). That it clears the status has not been seen on a cluster yet: look at it in the next session.

## Troubleshooting

- **`Unable to connect to the server` or timeout:** your IP is not in `master_authorized_cidrs`, or it changed. Update the variable and apply.
- **`gke-gcloud-auth-plugin not found`:** install it as described above and make sure it is on your `PATH`.
- **API not enabled:** a `container.googleapis.com has not been used` error means the prerequisite step was skipped. Enable the API and wait a minute.
- **KMS key ring already exists:** set an unused `gke_kms_name_suffix` ([the local tfvars](#the-local-tfvars)).
- **`GCE_STOCKOUT`, other Spot capacity errors or preempted nodes:** set another zone in `gke_location` ([notes](#first-session-notes)), or `gke_spot=false`.
- **`Quota 'SSD_TOTAL_GB' exceeded`:** smaller boot disks or `gke_disk_type = "pd-standard"` ([quotas](#the-cpu-and-disk-quotas)).
- **Applications stuck in `Retrying`:** see the [first session notes](#first-session-notes).
- **IP exhaustion errors on node creation:** the pod range allows 64 nodes at the default per-node range; check `kubectl get nodes` and the autoscaler maximum.
- **`teardown-prep.sh` stops at step 14 or later:** see [leftovers](#leftovers). If it says that a step could not be checked, the `gcloud` command in the message failed: run it yourself to read why.
