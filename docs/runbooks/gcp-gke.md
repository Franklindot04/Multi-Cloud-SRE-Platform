# GCP GKE

Creates and destroys the GKE cluster in `infra/terraform/environments/gcp`. The cluster is intended to be applied briefly and destroyed. The [network](gcp-network.md) is part of the same stack.

## Cost

Figures are approximate; check current Google Cloud pricing before applying.

- **Cluster management fee:** about $0.10 per hour per cluster. One zonal cluster per billing account is covered by a monthly free-tier credit (about $74.40), so the default zonal cluster has no management fee in practice. A regional cluster is not covered.
- **Nodes:** two to three Spot `e2-standard-2` nodes cost a few cents per hour each; Spot VMs are typically 60-90% cheaper than On-Demand. A regional cluster runs the node counts in three zones.
- **Cloud NAT:** a few cents per hour plus data processing (see the [network runbook](gcp-network.md)).
- **KMS key:** about $0.06 per month per active key version.
- Boot disks, Cloud Logging and Cloud Monitoring ingestion.

Destroy the stack as soon as you are done.

## Prerequisites

- A GCP project with billing enabled and its project ID
- Terraform 1.11 or later, the Google Cloud CLI, `kubectl` and the GKE auth plugin (below)
- The state bucket from [terraform-bootstrap](terraform-bootstrap.md) and a local `backend.<environment>.hcl`
- The APIs and roles below
- Your public IP address for the control plane allowlist (for example from `curl https://checkip.amazonaws.com`). It goes into `terraform.tfvars`; do not paste it into tickets or chat.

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

Install the auth plugin if needed:

```bash
gcloud components install gke-gcloud-auth-plugin
gke-gcloud-auth-plugin --version
```

## Authenticate

```bash
gcloud auth login
gcloud auth application-default login
gcloud config set project <PROJECT_ID>
gcloud auth application-default set-quota-project <PROJECT_ID>
```

## Apply

The network and cluster are applied together. Terraform creates the network first because the cluster depends on it.

Put the inputs in a local `terraform.tfvars`, so the project ID and your address stay out of shell history. Copy the tracked example and replace the placeholders; it also has the node counts for a full-platform session (start with 3, room for 4) and explains the KMS suffix. `terraform.tfvars` and `backend.dev.hcl` are ignored by Git.

```bash
cd infra/terraform/environments/gcp
cp terraform.tfvars.example terraform.tfvars   # replace the placeholders
terraform init -backend-config=backend.dev.hcl
terraform plan -out=tfplan
```

Review the plan. Expect the network resources plus a node service account with five IAM bindings, a KMS key ring, key and IAM binding, the cluster and one node pool. Then:

```bash
terraform apply tfplan
```

Creation takes roughly 10 to 15 minutes. Do not set `nat_mode=none` while the cluster exists: private nodes need Cloud NAT to pull from non-Google registries.

If a previous cluster with the same name was destroyed, the KMS key ring still exists. Set `gke_kms_name_suffix` in `terraform.tfvars` to an unused suffix (`-2`, then `-3`), or import the existing key ring; see the [module README](../../infra/terraform/modules/gcp-gke/README.md#re-creating-the-cluster).

The node pool starts with `gke_min_node_count` nodes. Changing that number after the first apply replaces the node pool, so set the counts before applying.

## Reading outputs

`project_id` is a sensitive output: `terraform output` shows it as `<sensitive>`. It is only there to confirm the target, and nothing should print it. Read the values you need by name with `-raw`:

```bash
terraform output -raw region; echo
terraform output -raw cluster_name; echo
terraform output -raw cluster_location; echo
terraform output -raw vpc_cidr; echo           # the VPC /16: nodes, pods and Services
terraform output -raw master_ipv4_cidr; echo   # the control plane /28, outside the VPC
```

Never run `terraform output project_id`, `terraform output -raw project_id` or `terraform output -json`: asking for a sensitive output by name, `-raw` and `-json` all print it in clear text. `scripts/gke-credentials.sh` and `scripts/bootstrap-argocd.sh` read it into a variable, to select or compare the project, and never print it; no other script should read it. Several other outputs contain the project ID as part of their value (`get_credentials_command`, `workload_pool`, `node_service_account_email`, `kms_key_id`, `network_id` and the add-on service account emails), so do not paste the full `terraform output` listing into a ticket or chat either. The kubeconfig context name that a plain `get-credentials` writes contains it too, which is why the next step uses a script.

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

## Verify

```bash
kubectl get nodes -o wide                  # all nodes Ready
kubectl get pods -n kube-system            # system pods Running (kube-dns, gke-metrics-agent, anetd, konnectivity-agent)
gcloud container clusters describe "$(terraform output -raw cluster_name)" \
  --location "$(terraform output -raw cluster_location)" \
  --format='yaml(status,workloadIdentityConfig,networkConfig.datapathProvider,databaseEncryption,privateClusterConfig,masterAuthorizedNetworksConfig)'
```

Expect `status: RUNNING`, the workload pool `<PROJECT_ID>.svc.id.goog`, datapath `ADVANCED_DATAPATH`, `databaseEncryption.state: ENCRYPTED`, private nodes and your `/32` under authorized networks.

Confirm that a pod can pull an image through Cloud NAT and run:

```bash
kubectl run smoke-test --image=public.ecr.aws/docker/library/busybox:stable --restart=Never -- sleep 60
kubectl wait --for=condition=Ready pod/smoke-test --timeout=180s
kubectl delete pod smoke-test
```

The image comes from a non-Google registry, so it can only be pulled over Cloud NAT. Check the NAT with `gcloud compute routers nats list --router "$(terraform output -raw network_name)" --region europe-north1`.

## Bootstrap Argo CD

In the GCP stage, Argo CD runs on the GKE cluster itself and manages only that cluster ([ADR-0031](../adr/0031-argocd-hub-on-gke.md)). It needs `kubectl`, `helm`, `jq`, `terraform` and `gcloud`, and not the AWS CLI. The active `gcloud` project must be the project of the stack (`gcloud config set project <PROJECT_ID>`), and the GitOps definitions must be on `main` in GitHub.

From the repository root, with the context name that `scripts/gke-credentials.sh` printed:

```bash
./scripts/bootstrap-argocd.sh --cloud gcp --context <GKE_CONTEXT> --dry-run
./scripts/bootstrap-argocd.sh --cloud gcp --context <GKE_CONTEXT>
```

The script stops before it changes anything unless the context's server is the endpoint of the cluster from Terraform and the active `gcloud` project is the project from Terraform. It prints neither the project nor the endpoint. It refuses a context that still has the long `gke_` name.

It labels the cluster Secret `platform.example/cloud: gcp` and writes these annotations for the charts:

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
| External Secrets Operator, `--enable-external-secrets` and `scripts/seed-secrets.sh` (Parameter Store) | The flag is refused. The passwords are generated in the cluster, which is the default and needs no flag |
| `--hosted-zone-id` (Route 53) | Refused |
| Network policies of the `external-secrets` namespace | Not deployed, like the operator |

`--enable-external-dns` and `--enable-dns01` are not AWS-only, but the script refuses them on GKE for now: both add-ons need the project ID on the cluster Secret, and the script does not write it there.

Then open the UI and rotate the password as in the [Argo CD runbook](argocd.md#apply-order), steps 4 and 5. Without optional layers, expect these Applications to become `Synced` and `Healthy`: `argocd`, `priority-classes-*`, `cert-manager-gcp-*` and `cert-manager-issuers-gcp-*`.

```bash
kubectl --context <GKE_CONTEXT> -n argocd get applications
```

### Check the network policies after the first apply

Every layer comes with a default deny, and the rules are written for Dataplane V2 ([ADR-0032](../adr/0032-network-policies-on-dataplane-v2.md)). They have not run on a cluster yet. Enable one layer at a time, starting with `--enable-apps`, and check it before the next one. The commands are in the [network policy runbook](network-policies.md#on-gke-dataplane-v2):

| Check | Policies it proves | If it fails |
| --- | --- | --- |
| DNS from a pod in each namespace | `<service>-allow-dns` in `shop`, `allow-dns` in the others | Nothing else can be judged; compare the labels of the DNS pods with the two peers |
| The gateway reaches orders | `gateway-allow-to-orders`, `orders-allow-from-gateway` | A Service is not matched by its pods, and every other rule is wrong too |
| The API server through its Service | `allow-kube-api-*` | Compare `platform.example/control-plane-cidr` with the endpoint of the Service `kubernetes` |
| An admission request reaches Kyverno | `admission-allow-webhook-from-api-server` | The call does not come from the `konnectivity-agent` pods. The webhooks fail open, so nothing else shows it |
| The kubelet targets of Prometheus are up | `prometheus-allow-to-kubelets` | The rule without a peer does not reach the nodes |
| The admission controller reaches the internet and no node | `admission-allow-internet-https` | See the ranges in the policy; no node may have a public address |

## Destroy

> **This step does not tear down the platform.** The full platform teardown on GKE (Argo CD, the applications, the data layer and the disks behind its claims) is documented separately and is not covered here. Until it is done, a `terraform destroy` leaves persistent disks behind and may fail on the network. The current reference for the order is the [data layer teardown](data-layer.md#teardown).

1. Remove the load balancers that Kubernetes created outside Terraform: `Ingress` objects and `Service` objects of type `LoadBalancer`. Otherwise their forwarding rules, firewall rules and addresses are left behind and block deletion of the network. The system namespaces (`kube-system`, `kube-public`, `gke-managed-*`) and `argocd` are left alone.

   List them first and read the list. Use the context of this cluster, never the current one by default:

   ```bash
   ctx=<GKE_CONTEXT>
   list="$(mktemp)"
   kubectl --context "$ctx" get ingress --all-namespaces --no-headers \
     -o custom-columns=NS:.metadata.namespace,NAME:.metadata.name \
     | awk '$1 != "kube-system" && $1 != "kube-public" && $1 != "argocd" && $1 !~ /^gke-managed-/ {print $1, "ingress/" $2}' > "$list"
   kubectl --context "$ctx" get service --all-namespaces --no-headers \
     -o custom-columns=NS:.metadata.namespace,NAME:.metadata.name,TYPE:.spec.type \
     | awk '$3 == "LoadBalancer" && $1 != "kube-system" && $1 != "kube-public" && $1 != "argocd" && $1 !~ /^gke-managed-/ {print $1, "service/" $2}' >> "$list"
   cat "$list"
   ```

   Each line is a namespace and an object. If anything in the list is not yours to delete, stop. If Argo CD manages an object in the list, it re-creates it after the deletion: stop and use the full platform teardown instead. Otherwise delete exactly what was listed, wait for each deletion, and remove the list:

   ```bash
   while read -r ns obj; do
     kubectl --context "$ctx" -n "$ns" delete "$obj" --wait=true
   done < "$list"
   rm -f "$list"
   ```

   Then `gcloud compute forwarding-rules list` must show nothing that the cluster created.

2. If `gke_deletion_protection` was enabled, set it to `false` in `terraform.tfvars` and apply first.

3. Destroy the stack, with the same `terraform.tfvars`:

   ```bash
   terraform destroy
   ```

4. Before the next apply in this project, set a new `gke_kms_name_suffix`: the key ring of this cluster remains.

## Destroy checklist

Confirm that each item is gone or scheduled for destruction:

- [ ] GKE cluster (`gcloud container clusters list`)
- [ ] Node pool and its VM instances (`gcloud compute instances list`)
- [ ] KMS key versions scheduled for destruction (`gcloud kms keys versions list --key secrets --keyring "$(terraform output -raw cluster_name)-gke" --location europe-north1`). The key ring itself cannot be deleted and remains, at no cost.
- [ ] Node service account (`gcloud iam service-accounts list`) and its project role bindings
- [ ] Cloud NAT (`gcloud compute routers nats list --router "$(terraform output -raw network_name)" --region europe-north1`)
- [ ] Cloud Router (`gcloud compute routers list`)
- [ ] **Persistent disks created for PersistentVolumeClaims**, such as the data layer's: they are not managed by Terraform and are not removed by `terraform destroy`. Delete the claims first ([data layer teardown](data-layer.md#teardown)), then `gcloud compute disks list --filter='name~^pvc-'` must list nothing
- [ ] Firewall rules, including any left by Kubernetes load balancers (`gcloud compute firewall-rules list`)
- [ ] Subnet (`gcloud compute networks subnets list`)
- [ ] VPC network (`gcloud compute networks list`)
- [ ] Load balancer forwarding rules, reserved addresses and unattached disks (`gcloud compute forwarding-rules list`, `gcloud compute addresses list`, `gcloud compute disks list`)

## Troubleshooting

- **`Unable to connect to the server` or timeout:** your IP is not in `master_authorized_cidrs`, or it changed. Update the variable and apply.
- **`gke-gcloud-auth-plugin not found`:** install it as described above and make sure it is on your `PATH`.
- **API not enabled:** a `container.googleapis.com has not been used` error means the prerequisite step was skipped. Enable the API and wait a minute.
- **KMS key ring already exists:** see the note under Apply.
- **Spot capacity errors or preempted nodes:** set `gke_spot=false` or add capacity in another zone.
- **IP exhaustion errors on node creation:** the pod range allows 64 nodes at the default per-node range; check `kubectl get nodes` and the autoscaler maximum.
