# GCP environment stack

Root Terraform stack for the GCP side of the platform. It currently provisions the VPC network and the GKE cluster by composing the [`gcp-network`](../../modules/gcp-network) and [`gcp-gke`](../../modules/gcp-gke) modules; other resources arrive in later changes.

## Files

| File | Purpose |
| --- | --- |
| `backend.tf` | GCS backend, partial configuration |
| `backend.hcl.example` | Template for the per-environment backend values |
| `terraform.tfvars.example` | Template for the local `terraform.tfvars`: project ID placeholder, environment, control plane allowlist, node counts, KMS suffix and boot disks |
| `network.tf` | VPC network via the `gcp-network` module |
| `gke.tf` | GKE cluster via the `gcp-gke` module |
| `addons-iam.tf` | Service accounts and Workload Identity bindings for the cluster add-ons |
| `dns.tf` | Optional Cloud DNS zone via the `gcp-dns` module |
| `outputs.tf` | Network, cluster and credentials outputs, including a `get-credentials` command and the ranges for the network policies; see [Outputs](#outputs) |
| `providers.tf` | Google provider with default labels |
| `versions.tf` | Terraform and provider version constraints |
| `variables.tf` | Inputs (`project_id` and `environment` are required; network inputs have defaults) |
| `tests/` | Plan-only tests with a mocked Google provider (`terraform test`, no credentials) |

Default labels applied to every resource: `project`, `environment`, `managed-by`, `owner`.

## Backend placeholders

The bucket and state prefix are supplied at init time:

| Placeholder | Meaning |
| --- | --- |
| `<STATE_BUCKET_NAME>` | Output `state_bucket_name` of [`bootstrap/gcp`](../../bootstrap/gcp) |
| `<ENVIRONMENT>` | `dev`, `staging` or `prod`; used as the state prefix |

The real backend file (`backend.<environment>.hcl`) and `terraform.tfvars` are local only and ignored by Git. Create them by copying the tracked templates, so the project ID never goes on the command line:

```bash
cp backend.hcl.example backend.dev.hcl            # replace the placeholders
cp terraform.tfvars.example terraform.tfvars      # replace the placeholders
terraform init -backend-config=backend.dev.hcl
terraform plan -out=tfplan
```

## Network inputs

| Variable | Default | Notes |
| --- | --- | --- |
| `cluster_name` | `<project>-<environment>` | Names the GKE cluster and its related resources (max 24 characters) |
| `vpc_cidr` | `10.20.0.0/16` | A private `/16`; use a different one for each environment ([ADR-0006](../../../../docs/adr/0006-aws-network-design.md)) |
| `nat_mode` | `enabled` | `enabled` or `none`; Cloud NAT is the main network cost |
| `flow_log_sampling` | `0.5` | 0 to 1; 0 turns subnet flow logs off |

Derived ranges for `10.20.0.0/16`: nodes `10.20.0.0/20`, services `10.20.16.0/20`, pods `10.20.64.0/18`. Prerequisites, apply and destroy steps, and the cost note are in the [GCP network runbook](../../../../docs/runbooks/gcp-network.md).

## Cluster inputs

| Variable | Default | Notes |
| --- | --- | --- |
| `gke_location` | `europe-north1-a` | A zone for a zonal cluster (cheaper) or a region for a regional one; must be in `region`. Pick another zone when this one has no capacity (`GCE_STOCKOUT`) |
| `gke_release_channel` | `REGULAR` | `RAPID`, `REGULAR` or `STABLE` |
| `master_authorized_cidrs` | `[]` | CIDRs allowed to reach the public control plane endpoint; add your own `/32` |
| `gke_machine_type` | `e2-standard-2` | |
| `gke_spot` | `true` | Spot VMs for the nodes |
| `gke_min_node_count`, `gke_max_node_count` | `1`, `3` | Autoscaling bounds per zone; the pool starts with the minimum. A full-platform session uses `3` and `4` (see `terraform.tfvars.example`). The maximum must be a whole number of at least 1 and not below the minimum. Changing the minimum after the first apply replaces the node pool |
| `gke_disk_size_gb` | `50` | Boot disk of each node, in GiB |
| `gke_disk_type` | `pd-balanced` | `pd-standard`, `pd-balanced` or `pd-ssd` |
| `gke_deletion_protection` | `false` | |
| `gke_kms_name_suffix` | `""` | Set a new suffix (for example `-2`) to re-create the cluster after a destroy, since KMS key rings cannot be deleted |

**Boot disks and the SSD quota.** `pd-balanced` and `pd-ssd` disks both count against the regional quota `SSD_TOTAL_GB`, and so do the `pd-balanced` volumes of the data layer. With the default 50 GB, five nodes use 250 GB before the first volume claim. If the quota is tight, set `gke_disk_size_gb = 30`, or `gke_disk_type = "pd-standard"`, which is slower and counts against `DISKS_TOTAL_GB` instead. The [quota check](../../../../docs/runbooks/gcp-gke.md#the-cpu-and-disk-quotas) is in the runbook.

Network resources (VPC, subnet, router, NAT, firewall rules, secondary ranges and the DNS zone) are named `<project>-<environment>`, for example `multi-cloud-sre-dev`, matching the AWS stack. The GKE cluster, its node pool, node service account (`<cluster>-nodes`) and KMS key ring (`<cluster>-gke`) use `cluster_name`, which defaults to the same value. The secondary range names are passed from the network module to the cluster, so they always match. Prerequisites, apply and destroy steps, and the cost note are in the [GCP GKE runbook](../../../../docs/runbooks/gcp-gke.md).

## DNS inputs

DNS is off by default: an empty `dns_name` creates nothing. A Cloud DNS zone bills monthly.

| Variable | Default | Notes |
| --- | --- | --- |
| `dns_name` | `""` | Zone name such as `gke.example.com`, a subdomain delegated from the AWS parent zone |
| `dns_enable_dnssec` | `false` | Add the DS record at the parent zone before enabling |
| `dns_force_destroy` | `false` | Allow destroying the zone with unmanaged record sets |

After applying, pass the `dns_name_servers` output to the AWS stack as `delegated_subdomains`. See the [global DNS runbook](../../../../docs/runbooks/global-dns.md).

## Add-on IAM inputs

Service accounts for the cluster add-ons in [`platform/addons`](../../../../platform/addons), bound to Kubernetes service accounts with Workload Identity. Nothing is installed by Terraform.

| Variable | Default | Notes |
| --- | --- | --- |
| `enable_external_dns_iam` | `false` | `roles/dns.admin` on the one Cloud DNS zone, plus project-level `roles/dns.reader` to list zones; needs `dns_name` |
| `enable_cert_manager_iam` | `false` | Same permissions for Cloud DNS DNS-01; needs `dns_name` |

Outputs `external_dns_service_account_email` and `cert_manager_service_account_email` go into the `iam.gke.io/gcp-service-account` annotations in the add-on values files. See the [cluster add-ons runbook](../../../../docs/runbooks/cluster-addons.md).

## Outputs

Besides the network, cluster and add-on outputs, the stack exposes what the cluster bootstrap and the network policies need:

| Output | Value | Notes |
| --- | --- | --- |
| `region` | `europe-north1` by default | Region of the stack |
| `cluster_location` | `europe-north1-a` by default | Zone or region of the cluster, for `--location` |
| `vpc_cidr` | `10.20.0.0/16` by default | The whole VPC `/16`. The node subnet, the pod range and the Service range are all carved from it, so it covers the kubelets and every pod address, the same purpose as `vpc_cidr_block` on AWS |
| `master_ipv4_cidr` | `172.16.0.0/28` | The control plane `/28`, outside the VPC, for the network policy rule to the API server. The private endpoint is one address in it; the range is known before apply and fixed for the life of the cluster |
| `project_id` | sensitive | Only to confirm the target. `terraform output` hides it; never print it, and never run `terraform output project_id` or `terraform output -json` |

Read the safe values by name with `terraform output -raw <name>`. Several other outputs contain the project ID inside their value (`get_credentials_command`, `workload_pool`, the service account emails, `kms_key_id`, `network_id`); see [reading outputs](../../../../docs/runbooks/gcp-gke.md#reading-outputs).

## Test

Plan-only tests with a mocked provider check the outputs above, that `project_id` is sensitive, and the validation of the node counts and the boot disk type:

```bash
terraform init -backend=false
terraform test
```

`terraform test` also reads a local `terraform.tfvars`, so a value that differs from a default can fail a test. `scripts/terraform-test.sh infra/terraform/environments/gcp`, from the repository root, leaves that file out.

## Validate without a backend

```bash
terraform init -backend=false
terraform validate
```
