#!/usr/bin/env bash
# Bootstrap Argo CD on the EKS hub cluster, or with --cloud gcp on the GKE cluster as its own hub (ADR-0031).
#
# Installs Argo CD from platform/argocd/install, records the cluster's identifiers as labels and
# annotations on the in-cluster Argo CD cluster secret (so they never appear in Git), then applies
# the AppProjects and the root Application, which deploys everything else from Git.
#
# Identifiers come from the Terraform outputs of infra/terraform/environments/aws:
#   cluster_name, region, account_id, vpc_id, vpc_cidr_block, service_cidr_block, aws_load_balancer_controller_role_arn
# and, when present, external_dns_role_arn, cert_manager_role_arn, dns_zone_id, external_secrets_role_arn and
# secrets_parameter_prefix (the last two are required by --enable-external-secrets).
#
# With --cloud gcp they come from infra/terraform/environments/gcp instead, each read by name:
#   cluster_name, cluster_location, region, vpc_cidr, services_cidr, master_ipv4_cidr
# and project_id, which is only compared with the active gcloud project. The project ID is never printed or stored in the cluster,
# and neither is the output of a gcloud or terraform command that fails, because those messages name the project.
#
# Nothing is written to disk except a temporary Helm cache that is removed on exit, and no secret
# value is printed. With --dry-run nothing is read from or changed in any cluster or cloud account.
set -euo pipefail

usage() {
  cat << 'EOF'
Usage: scripts/bootstrap-argocd.sh --context CONTEXT [options]

Required:
  --context CONTEXT        kubectl context of the hub cluster (never defaults to the current one)

Options:
  --cloud aws|gcp          cloud the cluster runs in (default: aws). With gcp, Argo CD runs on the GKE cluster as its own hub:
                           create the context with scripts/gke-credentials.sh first, and set the active gcloud project to
                           the one of the Terraform stack. The aws CLI is not needed, and what is AWS-only is not deployed
                           (the load balancer controller, metrics-server, which GKE has built in, and the External Secrets
                           Operator). Refused with gcp: --enable-external-secrets, --enable-external-dns, --enable-dns01
                           and --hosted-zone-id. See docs/runbooks/gcp-gke.md
  --dry-run                print what would be done and change nothing
  --yes                    do not ask for confirmation
  --terraform-dir DIR      Terraform root stack to read outputs from
                           (default: infra/terraform/environments/aws, or .../gcp with --cloud gcp)
  --enable-external-dns    label the cluster so external-dns is deployed (needs --dns-domain and
                           the external_dns_role_arn Terraform output)
  --dns-domain DOMAIN      domain external-dns may manage, for example example.com
  --enable-dns01           label the cluster so the Let's Encrypt DNS-01 issuer is created
                           (needs --acme-email and a Route 53 hosted zone)
  --acme-email EMAIL       contact address for the ACME account
  --hosted-zone-id ID      Route 53 hosted zone ID (defaults to the dns_zone_id Terraform output)
  --enable-data            label the cluster so the data layer (PostgreSQL, Valkey, RabbitMQ) is deployed;
                           off by default. Volumes it creates are not managed by Terraform and are not
                           removed by terraform destroy: see docs/runbooks/data-layer.md
  --data-profile PROFILE   standard (one instance of each, default) or ha (three); needs --enable-data
  --enable-observability   label the cluster so the metrics, alerting, logging and tracing stack (Prometheus
                           Operator, Prometheus, Alertmanager, Grafana, OpenTelemetry Collector, monitors and
                           SLO rules, Loki, Alloy and Tempo) is deployed to the observability namespace; off by
                           default. Requests about 0.5 vCPU and 1.5 GiB of memory (515m and 1560Mi) on the
                           nodes, and uses no volumes and no load balancer. Alertmanager has no receiver that
                           sends anywhere. Reach Grafana, Prometheus and Alertmanager by port-forward: see
                           platform/observability/README.md
  --enable-policy          label the cluster so the Kyverno policy engine is deployed to the kyverno namespace,
                           with default-deny network policies; no policy is deployed by it. Off by default.
                           Requests 225m CPU and 320Mi of memory. Kyverno's webhooks fail open (a dead Kyverno does
                           not block the cluster) and skip kube-system, kube-node-lease, argocd and kyverno: see
                           platform/security/kyverno/README.md
  --enable-external-secrets
                           label the cluster so the External Secrets Operator is deployed to the external-secrets
                           namespace, with the ClusterSecretStore aws-parameter-store (AWS Systems Manager Parameter
                           Store, signing in with the operator's IAM role) and default-deny network policies; no
                           ExternalSecret is deployed by it. Off by default. Needs the Terraform outputs
                           external_secrets_role_arn and secrets_parameter_prefix, which become the cluster annotations
                           platform.example/external-secrets-role-arn and platform.example/secrets-prefix. The
                           secret values are written separately by scripts/seed-secrets.sh. Requests 100m CPU and
                           228Mi of memory: see platform/security/external-secrets/README.md
  --enable-progressive-delivery
                           label the cluster so the Argo Rollouts controller is deployed to the argo-rollouts namespace,
                           with default-deny network policies; the controller deploys no Rollout itself. With
                           --enable-apps and --apps-profile data the gateway becomes a canary Rollout in place of its
                           Deployment (with an analysis of the canary on Prometheus when --enable-observability is also
                           set). Off by default. Requests 50m CPU and 64Mi of memory (one replica; values-ha.yaml has
                           two). The network policies need the Service range from the cluster Secret: see
                           platform/delivery/argo-rollouts/README.md and deploy/helm/README.md
  --enable-remediation     label the cluster so the remediation service is deployed to the observability namespace and
                           Alertmanager sends it the assist alerts of docs/remediation/catalogue.md; needs
                           --enable-observability. It reads object state through the Kubernetes API (get and list only,
                           no Secret, no log) and writes each snapshot to its standard output, which Alloy ships to
                           Loki; it changes nothing in the cluster. Starts in dry-run mode. Requests 10m CPU and 32Mi of
                           memory. Its image digest must be pinned in deploy/helm/values/images.yaml first, or the pod
                           cannot pull (the script warns): see apps/remediation/README.md and docs/runbooks/remediation.md
  --enable-apps            label the cluster so the sample services (gateway, orders, payments, notifier) are
                           deployed from deploy/helm; off by default. Images must be published first: see
                           docs/runbooks/service-deployment.md
  --apps-profile PROFILE   memory (no infrastructure, default) or data (PostgreSQL, Valkey and RabbitMQ in the
                           data namespace); needs --enable-apps, and data also needs --enable-data
  -h, --help               show this help
EOF
}

info() { printf '==> %s\n' "$*"; }
warn() { printf 'warning: %s\n' "$*" >&2; }
die() {
  printf 'error: %s\n' "$*" >&2
  exit 1
}

CONTEXT=""
CLOUD="aws"
DRY_RUN=0
ASSUME_YES=0
ENABLE_EXTERNAL_DNS=0
ENABLE_DNS01=0
ENABLE_DATA=0
ENABLE_OBSERVABILITY=0
ENABLE_POLICY=0
ENABLE_EXTERNAL_SECRETS=0
ENABLE_PROGRESSIVE_DELIVERY=0
ENABLE_REMEDIATION=0
ENABLE_APPS=0
APPS_PROFILE="memory"
DATA_PROFILE="standard"
DNS_DOMAIN=""
ACME_EMAIL=""
HOSTED_ZONE_ID=""
TF_DIR=""

while [ "$#" -gt 0 ]; do
  case "$1" in
    --context)
      [ "$#" -ge 2 ] || die "--context needs a value"
      CONTEXT="$2"
      shift 2
      ;;
    --cloud)
      [ "$#" -ge 2 ] || die "--cloud needs a value"
      CLOUD="$2"
      shift 2
      ;;
    --dry-run)
      DRY_RUN=1
      shift
      ;;
    --yes)
      ASSUME_YES=1
      shift
      ;;
    --terraform-dir)
      [ "$#" -ge 2 ] || die "--terraform-dir needs a value"
      TF_DIR="$2"
      shift 2
      ;;
    --enable-external-dns)
      ENABLE_EXTERNAL_DNS=1
      shift
      ;;
    --dns-domain)
      [ "$#" -ge 2 ] || die "--dns-domain needs a value"
      DNS_DOMAIN="$2"
      shift 2
      ;;
    --enable-dns01)
      ENABLE_DNS01=1
      shift
      ;;
    --enable-data)
      ENABLE_DATA=1
      shift
      ;;
    --data-profile)
      [ "$#" -ge 2 ] || die "--data-profile needs a value"
      DATA_PROFILE="$2"
      shift 2
      ;;
    --enable-observability)
      ENABLE_OBSERVABILITY=1
      shift
      ;;
    --enable-external-secrets)
      ENABLE_EXTERNAL_SECRETS=1
      shift
      ;;
    --enable-progressive-delivery)
      ENABLE_PROGRESSIVE_DELIVERY=1
      shift
      ;;
    --enable-policy)
      ENABLE_POLICY=1
      shift
      ;;
    --enable-remediation)
      ENABLE_REMEDIATION=1
      shift
      ;;
    --enable-apps)
      ENABLE_APPS=1
      shift
      ;;
    --apps-profile)
      [ "$#" -ge 2 ] || die "--apps-profile needs a value"
      APPS_PROFILE="$2"
      shift 2
      ;;
    --acme-email)
      [ "$#" -ge 2 ] || die "--acme-email needs a value"
      ACME_EMAIL="$2"
      shift 2
      ;;
    --hosted-zone-id)
      [ "$#" -ge 2 ] || die "--hosted-zone-id needs a value"
      HOSTED_ZONE_ID="$2"
      shift 2
      ;;
    -h | --help)
      usage
      exit 0
      ;;
    *)
      usage >&2
      die "unknown argument: $1"
      ;;
  esac
done

[ -n "$CONTEXT" ] || {
  usage >&2
  die "--context is required: this script never uses the current kubectl context implicitly"
}

case "$CLOUD" in
  aws | gcp) ;;
  *) die "--cloud must be aws or gcp, got '$CLOUD'" ;;
esac
[ -n "$TF_DIR" ] || TF_DIR="infra/terraform/environments/$CLOUD"

if [ "$CLOUD" = "gcp" ]; then
  # The name is not repeated here: gcloud builds it from the project ID.
  case "$CONTEXT" in
    gke_*) die "this context has the name gcloud gave it, which contains the project ID: run scripts/gke-credentials.sh and pass the context name it prints" ;;
  esac
  if [ "$ENABLE_EXTERNAL_SECRETS" -eq 1 ]; then
    die "--enable-external-secrets is not available with --cloud gcp: it reads AWS Systems Manager Parameter Store. On GKE the passwords are generated in the cluster, which is the default and needs no flag"
  fi
  if [ "$ENABLE_EXTERNAL_DNS" -eq 1 ] || [ "$ENABLE_DNS01" -eq 1 ]; then
    die "--enable-external-dns and --enable-dns01 are not available with --cloud gcp yet: both need the project ID on the cluster Secret, and this script does not write it there"
  fi
  [ -z "$HOSTED_ZONE_ID" ] || die "--hosted-zone-id is a Route 53 zone and is not available with --cloud gcp"
fi

# Run from the repository root so relative paths work wherever the script is called from.
cd "$(dirname "${BASH_SOURCE[0]}")/.."

INSTALL_DIR="platform/argocd/install"
BOOTSTRAP_DIR="platform/argocd/bootstrap"
[ -f "$INSTALL_DIR/Chart.lock" ] || die "$INSTALL_DIR/Chart.lock is missing"
[ -d "$BOOTSTRAP_DIR" ] || die "$BOOTSTRAP_DIR is missing"

# --- prerequisites ---

cloud_cli="aws"
[ "$CLOUD" = "aws" ] || cloud_cli="gcloud"
missing=""
for tool in kubectl helm "$cloud_cli" jq terraform; do
  command -v "$tool" > /dev/null 2>&1 || missing="$missing $tool"
done
if [ -n "$missing" ]; then
  if [ "$DRY_RUN" -eq 1 ]; then
    warn "missing tools (needed for a real run):$missing"
  else
    die "missing required tools:$missing"
  fi
fi

case "$DATA_PROFILE" in
  standard | ha) ;;
  *) die "--data-profile must be standard or ha, got '$DATA_PROFILE'" ;;
esac
if [ "$ENABLE_DATA" -eq 0 ] && [ "$DATA_PROFILE" != "standard" ]; then
  die "--data-profile ha needs --enable-data"
fi
case "$APPS_PROFILE" in
  memory | data) ;;
  *) die "--apps-profile must be memory or data, got '$APPS_PROFILE'" ;;
esac
if [ "$ENABLE_APPS" -eq 0 ] && [ "$APPS_PROFILE" != "memory" ]; then
  die "--apps-profile data needs --enable-apps"
fi
if [ "$APPS_PROFILE" = "data" ] && [ "$ENABLE_DATA" -eq 0 ]; then
  die "--apps-profile data needs --enable-data (this script sets every label on each run, so the data layer would be switched off otherwise)"
fi
if [ "$ENABLE_REMEDIATION" -eq 1 ] && [ "$ENABLE_OBSERVABILITY" -eq 0 ]; then
  die "--enable-remediation needs --enable-observability (Alertmanager sends it the alerts, and Loki keeps what it records)"
fi
if [ "$ENABLE_EXTERNAL_DNS" -eq 1 ] && [ -z "$DNS_DOMAIN" ]; then
  die "--enable-external-dns needs --dns-domain"
fi
if [ "$ENABLE_DNS01" -eq 1 ] && [ -z "$ACME_EMAIL" ]; then
  die "--enable-dns01 needs --acme-email"
fi

if [ "$DRY_RUN" -eq 1 ]; then
  info "dry run: nothing will be read from or changed in any cluster, cloud account or Terraform state"
fi

# The policy charts of these namespaces select EKS clusters only for now. The services are not in the list: their chart carries its own
# policies, on both clouds. The warning comes before the confirmation prompt, so it can still change the answer.
if [ "$CLOUD" = "gcp" ]; then
  open_namespaces=""
  [ "$ENABLE_DATA" -eq 0 ] || open_namespaces="$open_namespaces, data"
  [ "$ENABLE_OBSERVABILITY" -eq 0 ] || open_namespaces="$open_namespaces, observability"
  [ "$ENABLE_POLICY" -eq 0 ] || open_namespaces="$open_namespaces, kyverno"
  [ "$ENABLE_PROGRESSIVE_DELIVERY" -eq 0 ] || open_namespaces="$open_namespaces, argo-rollouts"
  if [ -n "$open_namespaces" ]; then
    warn "no default-deny network policy on this cluster yet in: ${open_namespaces#, } (their policy charts are for EKS only; any pod can reach the pods there)"
  fi
fi

# Run a command, or only print it in dry-run mode.
run() {
  if [ "$DRY_RUN" -eq 1 ]; then
    printf '[dry-run] %s\n' "$*"
  else
    "$@"
  fi
}

# --- identifiers from Terraform ---

CLUSTER_NAME=""
REGION=""
ACCOUNT_ID=""
VPC_ID=""
VPC_CIDR=""
SERVICE_CIDR=""
CLUSTER_LOCATION=""
CONTROL_PLANE_CIDR=""
PROJECT_ID=""
LBC_ROLE_ARN=""
EXTERNAL_DNS_ROLE_ARN=""
CERT_MANAGER_ROLE_ARN=""
EXTERNAL_SECRETS_ROLE_ARN=""
SECRETS_PREFIX=""

tf_value() {
  # tf_value NAME prints the output value, or nothing when it is missing or null.
  printf '%s' "$TF_JSON" | jq -r --arg n "$1" '.[$n].value // empty'
}

require_match() {
  # require_match LABEL VALUE REGEX
  printf '%s' "$2" | grep -Eq "$3" || die "Terraform output $1 has an unexpected format"
}

gcp_output() {
  # gcp_output NAME REGEX prints one output of the GCP stack. The outputs are read by name and not with -json, and neither the
  # message of a failure nor an unexpected value is shown: both can contain the project ID.
  local value
  value="$(terraform -chdir="$TF_DIR" output -raw "$1" 2> /dev/null)" \
    || die "could not read the Terraform output $1 (is the GCP stack initialised and applied, and are you signed in?)"
  [[ "$value" =~ $2 ]] || die "Terraform output $1 is empty or has an unexpected format"
  printf '%s' "$value"
}

if [ "$CLOUD" = "gcp" ] && [ "$DRY_RUN" -eq 1 ]; then
  info "would read these outputs from $TF_DIR, each with: terraform -chdir=$TF_DIR output -raw NAME"
  info "  cluster_name cluster_location region vpc_cidr services_cidr master_ipv4_cidr, and project_id (only to compare, never printed)"
  CLUSTER_NAME="<cluster_name>"
  REGION="<region>"
  VPC_CIDR="<vpc_cidr>"
  SERVICE_CIDR="<services_cidr>"
  CONTROL_PLANE_CIDR="<master_ipv4_cidr>"
elif [ "$CLOUD" = "gcp" ]; then
  info "reading Terraform outputs from $TF_DIR"
  cidr_re='^[0-9]{1,3}(\.[0-9]{1,3}){3}/[0-9]{1,2}$'
  CLUSTER_NAME="$(gcp_output cluster_name '^[a-z][a-z0-9-]{1,22}[a-z0-9]$')"
  CLUSTER_LOCATION="$(gcp_output cluster_location '^[a-z]+-[a-z]+[0-9]+(-[a-z])?$')"
  REGION="$(gcp_output region '^[a-z]+-[a-z]+[0-9]+$')"
  VPC_CIDR="$(gcp_output vpc_cidr "$cidr_re")"
  SERVICE_CIDR="$(gcp_output services_cidr "$cidr_re")"
  CONTROL_PLANE_CIDR="$(gcp_output master_ipv4_cidr "$cidr_re")"
  PROJECT_ID="$(gcp_output project_id '^([a-z0-9.-]+:)?[a-z][a-z0-9-]{4,28}[a-z0-9]$')"
elif [ "$DRY_RUN" -eq 1 ]; then
  info "would read outputs from $TF_DIR with: terraform -chdir=$TF_DIR output -json"
  CLUSTER_NAME="<cluster_name>"
  REGION="<region>"
  ACCOUNT_ID="<account_id>"
  VPC_ID="<vpc_id>"
  VPC_CIDR="<vpc_cidr_block>"
  SERVICE_CIDR="<service_cidr_block>"
  LBC_ROLE_ARN="<aws_load_balancer_controller_role_arn>"
  EXTERNAL_DNS_ROLE_ARN="<external_dns_role_arn>"
  CERT_MANAGER_ROLE_ARN="<cert_manager_role_arn>"
  EXTERNAL_SECRETS_ROLE_ARN="<external_secrets_role_arn>"
  SECRETS_PREFIX="<secrets_parameter_prefix>"
  [ -n "$HOSTED_ZONE_ID" ] || HOSTED_ZONE_ID="<dns_zone_id>"
else
  info "reading Terraform outputs from $TF_DIR"
  TF_JSON="$(terraform -chdir="$TF_DIR" output -json)" || die "could not read Terraform outputs (is the stack initialised and applied?)"

  CLUSTER_NAME="$(tf_value cluster_name)"
  REGION="$(tf_value region)"
  ACCOUNT_ID="$(tf_value account_id)"
  VPC_ID="$(tf_value vpc_id)"
  VPC_CIDR="$(tf_value vpc_cidr_block)"
  SERVICE_CIDR="$(tf_value service_cidr_block)"
  LBC_ROLE_ARN="$(tf_value aws_load_balancer_controller_role_arn)"
  EXTERNAL_DNS_ROLE_ARN="$(tf_value external_dns_role_arn)"
  CERT_MANAGER_ROLE_ARN="$(tf_value cert_manager_role_arn)"
  EXTERNAL_SECRETS_ROLE_ARN="$(tf_value external_secrets_role_arn)"
  SECRETS_PREFIX="$(tf_value secrets_parameter_prefix)"
  [ -n "$HOSTED_ZONE_ID" ] || HOSTED_ZONE_ID="$(tf_value dns_zone_id)"

  [ -n "$CLUSTER_NAME" ] || die "Terraform output cluster_name is empty"
  [ -n "$REGION" ] || die "Terraform output region is empty"
  [ -n "$ACCOUNT_ID" ] || die "Terraform output account_id is empty"
  [ -n "$VPC_ID" ] || die "Terraform output vpc_id is empty"
  [ -n "$VPC_CIDR" ] || die "Terraform output vpc_cidr_block is empty (apply the network stack first)"
  [ -n "$SERVICE_CIDR" ] || die "Terraform output service_cidr_block is empty (apply the cluster stack first)"
  [ -n "$LBC_ROLE_ARN" ] || die "Terraform output aws_load_balancer_controller_role_arn is empty (is enable_load_balancer_controller_iam true?)"

  require_match cluster_name "$CLUSTER_NAME" '^[a-z][a-z0-9-]{1,38}[a-z0-9]$'
  require_match region "$REGION" '^[a-z]{2}(-[a-z]+)+-[0-9]$'
  require_match account_id "$ACCOUNT_ID" '^[0-9]{12}$'
  require_match vpc_id "$VPC_ID" '^vpc-[0-9a-f]+$'
  require_match vpc_cidr_block "$VPC_CIDR" '^[0-9]{1,3}(\.[0-9]{1,3}){3}/[0-9]{1,2}$'
  require_match service_cidr_block "$SERVICE_CIDR" '^[0-9]{1,3}(\.[0-9]{1,3}){3}/[0-9]{1,2}$'
  role_re='^arn:aws[a-z-]*:iam::[0-9]{12}:role/[A-Za-z0-9+=,.@_/-]+$'
  require_match aws_load_balancer_controller_role_arn "$LBC_ROLE_ARN" "$role_re"
  [ -z "$EXTERNAL_DNS_ROLE_ARN" ] || require_match external_dns_role_arn "$EXTERNAL_DNS_ROLE_ARN" "$role_re"
  [ -z "$CERT_MANAGER_ROLE_ARN" ] || require_match cert_manager_role_arn "$CERT_MANAGER_ROLE_ARN" "$role_re"
  [ -z "$EXTERNAL_SECRETS_ROLE_ARN" ] || require_match external_secrets_role_arn "$EXTERNAL_SECRETS_ROLE_ARN" "$role_re"
  [ -z "$SECRETS_PREFIX" ] || require_match secrets_parameter_prefix "$SECRETS_PREFIX" '^/[a-z0-9]([a-z0-9-]*[a-z0-9])?/(dev|staging|prod)$'
  [ -z "$HOSTED_ZONE_ID" ] || require_match dns_zone_id "$HOSTED_ZONE_ID" '^Z[A-Z0-9]+$'
fi

if [ "$ENABLE_EXTERNAL_SECRETS" -eq 1 ] && [ -z "$EXTERNAL_SECRETS_ROLE_ARN" ]; then
  die "--enable-external-secrets needs the external_secrets_role_arn Terraform output (set enable_external_secrets = true and apply)"
fi
if [ "$ENABLE_EXTERNAL_SECRETS" -eq 1 ] && [ -z "$SECRETS_PREFIX" ]; then
  die "--enable-external-secrets needs the secrets_parameter_prefix Terraform output (set enable_external_secrets = true and apply)"
fi
if [ "$ENABLE_EXTERNAL_DNS" -eq 1 ] && [ -z "$EXTERNAL_DNS_ROLE_ARN" ]; then
  die "--enable-external-dns needs the external_dns_role_arn Terraform output (set enable_external_dns_iam = true and apply)"
fi
if [ "$ENABLE_DNS01" -eq 1 ]; then
  [ -n "$CERT_MANAGER_ROLE_ARN" ] || die "--enable-dns01 needs the cert_manager_role_arn Terraform output (set enable_cert_manager_iam = true and apply)"
  [ -n "$HOSTED_ZONE_ID" ] || die "--enable-dns01 needs a hosted zone (--hosted-zone-id or the dns_zone_id output)"
fi

# --- confirm the target cluster ---

# Both check_* functions stop the script unless the context points at the cluster from Terraform, in the right account or project.

check_aws_target() {
  kubectl config get-contexts -o name | grep -Fxq -- "$CONTEXT" || die "kubectl context '$CONTEXT' does not exist"
  server="$(kubectl config view --minify --context "$CONTEXT" -o 'jsonpath={.clusters[0].cluster.server}')"
  eks_endpoint="$(aws eks describe-cluster --name "$CLUSTER_NAME" --region "$REGION" --query cluster.endpoint --output text)"
  [ "$server" = "$eks_endpoint" ] || die "context '$CONTEXT' points at $server, which is not the EKS cluster '$CLUSTER_NAME' ($eks_endpoint)"
  caller_account="$(aws sts get-caller-identity --query Account --output text)"
  [ "$caller_account" = "$ACCOUNT_ID" ] || die "AWS credentials are for a different account than the Terraform stack"
}

# No message here shows the project ID or an address of the control plane, and what gcloud says on failure is dropped, because it
# names the project and the account.
check_gcp_target() {
  local contexts server active_project endpoint
  contexts="$(kubectl config get-contexts -o name 2> /dev/null)" || die "could not read the kubeconfig"
  grep -Fxq -- "$CONTEXT" <<< "$contexts" || die "kubectl context '$CONTEXT' does not exist (scripts/gke-credentials.sh creates it)"
  active_project="$(gcloud config get-value project 2> /dev/null < /dev/null)" || active_project=""
  [ "$active_project" = "$PROJECT_ID" ] || die "the active gcloud project is not the project of the Terraform stack (set it with gcloud config set project)"
  # The project is not passed: the command uses the active one, which was just compared.
  endpoint="$(gcloud container clusters describe "$CLUSTER_NAME" --location "$CLUSTER_LOCATION" --format 'value(endpoint)' 2> /dev/null < /dev/null)" \
    || die "gcloud could not describe the GKE cluster '$CLUSTER_NAME' in $CLUSTER_LOCATION (are you signed in, and is the cluster there?)"
  [ -n "$endpoint" ] || die "the GKE cluster '$CLUSTER_NAME' has no endpoint yet (is it still being created?)"
  server="$(kubectl config view --minify --context "$CONTEXT" -o 'jsonpath={.clusters[0].cluster.server}' 2> /dev/null)" || die "could not read the kubeconfig"
  [ "$server" = "https://$endpoint" ] || die "context '$CONTEXT' does not point at the GKE cluster '$CLUSTER_NAME' from Terraform (run scripts/gke-credentials.sh)"
}

if [ "$DRY_RUN" -eq 1 ] && [ "$CLOUD" = "gcp" ]; then
  info "would confirm that kubectl context '$CONTEXT' exists and points at the GKE cluster from Terraform,"
  info "and that the active gcloud project is the project from Terraform (compared, not printed)"
elif [ "$DRY_RUN" -eq 1 ]; then
  info "would confirm that kubectl context '$CONTEXT' exists and points at the EKS cluster from Terraform,"
  info "and that the AWS credentials belong to the account from Terraform"
else
  "check_${CLOUD}_target"

  info "target: cluster '$CLUSTER_NAME' in $REGION via context '$CONTEXT'"
  if [ "$ASSUME_YES" -ne 1 ]; then
    printf 'Install Argo CD on this cluster? [y/N] '
    read -r answer
    case "$answer" in
      y | Y | yes | YES) ;;
      *) die "aborted" ;;
    esac
  fi
fi

# --- install Argo CD ---

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
export HELM_CONFIG_HOME="$work/config" HELM_CACHE_HOME="$work/cache" HELM_DATA_HOME="$work/data"

info "installing Argo CD (pinned chart from $INSTALL_DIR)"
run helm repo add argo https://argoproj.github.io/argo-helm
run helm dependency build "$INSTALL_DIR"
run helm upgrade --install argocd "$INSTALL_DIR" \
  --namespace argocd --create-namespace \
  --kube-context "$CONTEXT" \
  --values "$INSTALL_DIR/values.yaml" \
  --wait --timeout 10m

info "waiting for Argo CD to be ready"
run kubectl --context "$CONTEXT" -n argocd rollout status deployment/argocd-server --timeout=300s
run kubectl --context "$CONTEXT" -n argocd rollout status deployment/argocd-repo-server --timeout=300s
run kubectl --context "$CONTEXT" -n argocd rollout status deployment/argocd-applicationset-controller --timeout=300s
run kubectl --context "$CONTEXT" -n argocd rollout status statefulset/argocd-application-controller --timeout=300s

# --- register the in-cluster secret with labels and annotations ---

bool_word() { if [ "$1" -eq 1 ]; then echo true; else echo false; fi; }

# The labels select which add-ons a cluster gets; the annotations carry identifiers that the
# ApplicationSets turn into Helm parameters. None of it is stored in Git.
# On gcp, project-id, the two service account emails and secrets-prefix are empty: ApplicationSets that select the cluster read them,
# but only for features this script does not switch on there, and the project ID is not written to the cluster.
build_cluster_secret() {
  jq -n \
    --arg cloud "$CLOUD" \
    --arg external_dns "$(bool_word "$ENABLE_EXTERNAL_DNS")" \
    --arg dns01 "$(bool_word "$ENABLE_DNS01")" \
    --arg data "$(bool_word "$ENABLE_DATA")" \
    --arg data_profile "$DATA_PROFILE" \
    --arg observability "$(bool_word "$ENABLE_OBSERVABILITY")" \
    --arg policy "$(bool_word "$ENABLE_POLICY")" \
    --arg external_secrets "$(bool_word "$ENABLE_EXTERNAL_SECRETS")" \
    --arg progressive_delivery "$(bool_word "$ENABLE_PROGRESSIVE_DELIVERY")" \
    --arg remediation "$(bool_word "$ENABLE_REMEDIATION")" \
    --arg eso_role "$EXTERNAL_SECRETS_ROLE_ARN" \
    --arg secrets_prefix "$SECRETS_PREFIX" \
    --arg apps "$(bool_word "$ENABLE_APPS")" \
    --arg apps_profile "$APPS_PROFILE" \
    --arg cluster_name "$CLUSTER_NAME" \
    --arg region "$REGION" \
    --arg account_id "$ACCOUNT_ID" \
    --arg vpc_id "$VPC_ID" \
    --arg vpc_cidr "$VPC_CIDR" \
    --arg service_cidr "$SERVICE_CIDR" \
    --arg control_plane_cidr "$CONTROL_PLANE_CIDR" \
    --arg lbc_role "$LBC_ROLE_ARN" \
    --arg extdns_role "$EXTERNAL_DNS_ROLE_ARN" \
    --arg certmgr_role "$CERT_MANAGER_ROLE_ARN" \
    --arg zone "$HOSTED_ZONE_ID" \
    --arg domain "$DNS_DOMAIN" \
    --arg email "$ACME_EMAIL" \
    '{
      apiVersion: "v1",
      kind: "Secret",
      metadata: {
        name: "cluster-in-cluster",
        namespace: "argocd",
        labels: {
          "argocd.argoproj.io/secret-type": "cluster",
          "platform.example/managed": "true",
          "platform.example/cloud": $cloud,
          "platform.example/external-dns": $external_dns,
          "platform.example/dns01": $dns01,
          "platform.example/data": $data,
          "platform.example/data-profile": $data_profile,
          "platform.example/observability": $observability,
          "platform.example/policy": $policy,
          "platform.example/external-secrets": $external_secrets,
          "platform.example/progressive-delivery": $progressive_delivery,
          "platform.example/remediation": $remediation,
          "platform.example/apps": $apps,
          "platform.example/apps-profile": $apps_profile
        },
        annotations: (if $cloud == "gcp" then {
          "platform.example/cluster-name": $cluster_name,
          "platform.example/region": $region,
          "platform.example/vpc-cidr": $vpc_cidr,
          "platform.example/service-cidr": $service_cidr,
          "platform.example/control-plane-cidr": $control_plane_cidr,
          "platform.example/project-id": "",
          "platform.example/cert-manager-sa-email": "",
          "platform.example/external-dns-sa-email": "",
          "platform.example/secrets-prefix": "",
          "platform.example/dns-domain": $domain,
          "platform.example/acme-email": $email
        } else {
          "platform.example/cluster-name": $cluster_name,
          "platform.example/region": $region,
          "platform.example/account-id": $account_id,
          "platform.example/vpc-id": $vpc_id,
          "platform.example/vpc-cidr": $vpc_cidr,
          "platform.example/service-cidr": $service_cidr,
          "platform.example/lbc-role-arn": $lbc_role,
          "platform.example/external-dns-role-arn": $extdns_role,
          "platform.example/cert-manager-role-arn": $certmgr_role,
          "platform.example/external-secrets-role-arn": $eso_role,
          "platform.example/secrets-prefix": $secrets_prefix,
          "platform.example/hosted-zone-id": $zone,
          "platform.example/dns-domain": $domain,
          "platform.example/acme-email": $email
        } end)
      },
      type: "Opaque",
      stringData: {
        name: "in-cluster",
        server: "https://kubernetes.default.svc",
        config: "{\"tlsClientConfig\":{\"insecure\":false}}"
      }
    }'
}

if [ "$ENABLE_DATA" -eq 1 ]; then
  info "data layer enabled (profile: $DATA_PROFILE): its volumes are not managed by Terraform; see docs/runbooks/data-layer.md for teardown"
fi
if [ "$ENABLE_POLICY" -eq 1 ]; then
  info "policy engine enabled: Kyverno (admission, background, cleanup and reports controllers, no policies) in the kyverno namespace, requests 225m CPU and 320Mi of memory; its webhooks fail open and skip kube-system, kube-node-lease, argocd and kyverno; the network policies need the VPC and Service ranges from the cluster Secret; see platform/security/kyverno/README.md"
fi
if [ "$ENABLE_PROGRESSIVE_DELIVERY" -eq 1 ]; then
  info "progressive delivery enabled: the Argo Rollouts controller (one replica, requests 50m CPU and 64Mi of memory, no dashboard, no notifications) in the argo-rollouts namespace; the controller deploys no Rollout itself (with --enable-apps and --apps-profile data the gateway becomes a canary Rollout, with its analysis when observability is enabled too); the network policies need the Service range from the cluster Secret; see platform/delivery/argo-rollouts/README.md"
fi
if [ "$ENABLE_EXTERNAL_SECRETS" -eq 1 ]; then
  info "external secrets enabled: the External Secrets Operator (controller, webhook and certificate controller, requests 100m CPU and 228Mi of memory) in the external-secrets namespace, and the ClusterSecretStore aws-parameter-store for the parameters under $SECRETS_PREFIX in $REGION; it signs in with its IAM role and holds no credential; its validating webhooks fail open; no ExternalSecret is deployed by it, and the values are written by scripts/seed-secrets.sh; see platform/security/external-secrets/README.md"
fi
if [ "$ENABLE_OBSERVABILITY" -eq 1 ]; then
  info "observability enabled: Prometheus, Alertmanager, Grafana, Loki and Tempo keep their data in emptyDir (lost when a pod is rescheduled), there is no ingress, alerts are recorded in Alertmanager and sent nowhere, and the stack requests about 0.5 vCPU and 1.5 GiB of memory (515m and 1560Mi); see platform/observability/README.md"
fi
if [ "$ENABLE_REMEDIATION" -eq 1 ]; then
  info "remediation enabled: the remediation service (one replica, requests 10m CPU and 32Mi of memory, mode dry-run) in the observability namespace, and an Alertmanager route that sends it the assist alerts as well as to their usual receivers; it reads with get and list only and records into Loki through its standard output; stop it with the ConfigMap remediation-stop; see docs/runbooks/remediation.md"
  # The image is pulled by digest once a release has pinned it; before that the pod cannot start (the same as the services
  # before their first release). The file can be overridden for the tests.
  images_file="${IMAGES_FILE:-deploy/helm/values/images.yaml}"
  if ! grep -Eq '^[[:space:]]+remediation:[[:space:]]+"?sha256:[0-9a-f]{64}"?[[:space:]]*$' "$images_file" 2> /dev/null; then
    warn "no remediation digest in $images_file yet: the pod cannot pull its image until a release pins it (apps/remediation/README.md); Alertmanager retries the webhook and its other routes are not affected"
  fi
fi
if [ "$ENABLE_APPS" -eq 1 ]; then
  info "services enabled (profile: $APPS_PROFILE): the images in deploy/helm/values/images.yaml must exist in the registry; an enabled ingress creates a billed load balancer"
fi
info "registering the in-cluster secret (labels and annotations only; no credentials)"
if [ "$DRY_RUN" -eq 1 ]; then
  printf '[dry-run] kubectl --context %s apply -f - <<< (Secret cluster-in-cluster, built with jq):\n' "$CONTEXT"
  if command -v jq > /dev/null 2>&1; then
    build_cluster_secret
  else
    echo "(jq is not installed, so the manifest is not shown)"
  fi
else
  build_cluster_secret | kubectl --context "$CONTEXT" apply -f -
fi

# --- projects and the root Application ---

info "applying the AppProjects and the root Application from $BOOTSTRAP_DIR"
warn "the root Application reads Git, not this working tree: the platform/argocd/apps changes must be on 'main' in GitHub"
run kubectl --context "$CONTEXT" apply -f "$BOOTSTRAP_DIR"

# --- access instructions ---

cat << EOF

Argo CD is installed. It has no ingress; reach it through a port-forward:

  kubectl --context $CONTEXT -n argocd port-forward svc/argocd-server 8080:80

Then open http://localhost:8080 and sign in as "admin".

Initial admin password (printed only when you run this yourself):

  kubectl --context $CONTEXT -n argocd get secret argocd-initial-admin-secret \\
    -o jsonpath='{.data.password}' | base64 -d; echo

Rotate it right after the first login, then delete the initial secret:

  argocd login localhost:8080 --username admin --plaintext
  argocd account update-password
  kubectl --context $CONTEXT -n argocd delete secret argocd-initial-admin-secret

Watch the add-ons sync:

  kubectl --context $CONTEXT -n argocd get applications

EOF
