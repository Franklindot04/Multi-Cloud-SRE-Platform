#!/usr/bin/env bash
# Prepares a cluster for `terraform destroy`: removes what Argo CD and the data layer leave behind that
# Terraform does not manage (volumes, load balancers, security groups). Run it before terraform destroy.
#
#   scripts/teardown-prep.sh --context CONTEXT [--region REGION] [--cluster-name NAME] [--dry-run]
#   scripts/teardown-prep.sh --cloud gcp --context CONTEXT [--dry-run]
#
# Steps, in this order. Each one waits for its result and the script stops at the first step that does not
# complete within the timeout; nothing later runs after a failure. Steps 1 to 13 are the same on both clouds. AWS has
# 16 steps (13 with --skip-aws) and GCP has 21.
#
#    1. remove the cluster Secret labels platform.example/apps, platform.example/data,
#       platform.example/observability, platform.example/policy, platform.example/external-secrets and
#       platform.example/progressive-delivery (the label keys are deleted, not set to false), so the ApplicationSets stop recreating
#       Applications
#    2. remove the annotation argocd.argoproj.io/skip-reconcile from every Application that carries it (a chaos experiment sets it to pause
#       an Application; the application controller ignores such an Application, deletion included, so its finalizer would never be
#       cleared), then wait until the apps-*, data-*, observability-*, policy-*, eso-* and delivery-* Applications are gone (this also removes the
#       CloudNativePG, RabbitMQ Cluster, Prometheus, Kyverno, External Secrets and Argo Rollouts controllers; a Rollout needs no step of
#       its own: it has no finalizer that outlives the controller, the CRDs go with the Application, and the ReplicaSets it made are
#       deleted by the garbage collector, which step 5 waits for)
#    3. delete the Kyverno policies (every ClusterPolicy, Policy, ValidatingPolicy and ImageValidatingPolicy), then the validating and mutating webhook
#       configurations whose names start with kyverno, and wait until they are gone; a webhook with no controller
#       behind it can block the deletions that follow
#    4. delete the External Secrets objects (every ExternalSecret, ClusterExternalSecret, SecretStore and ClusterSecretStore), then
#       the validating webhook configurations of the External Secrets Operator (secretstore-validate and
#       externalsecret-validate, and no other), and wait until they are gone; the webhooks fail open, but an object that the
#       operator can no longer reconcile should not outlive it
#    5. delete the pod and the NetworkPolicy of the chaos load helper (scripts/chaos-load.sh, label chaos.platform.example/managed-by=chaos-load)
#       in the shop namespace, then wait until the shop namespace holds no workloads
#    6. if the observability namespace exists, wait until it holds no pods
#    7. if it exists, delete its PersistentVolumeClaims (there are none unless values-persistent.yaml was used)
#    8. delete the CloudNativePG Database objects in the data namespace and wait for them
#    9. delete the CloudNativePG Clusters in the data namespace
#   10. delete the RabbitmqClusters in the data namespace and wait for them, then their StatefulSets if those
#       survive (the operator does not remove them)
#   11. wait until no pods are left in the data namespace
#   12. delete the PersistentVolumeClaims in the data namespace (including platform-valkey)
#   13. confirm kubectl get pv is empty
#   14. AWS: confirm no EBS volume tagged kubernetes.io/created-for/pvc/name remains, so only node root
#       volumes are left
#   15. AWS: confirm no load balancer created by the AWS Load Balancer Controller remains
#   16. AWS: confirm no security group created by the AWS Load Balancer Controller remains
#
# With --cloud gcp, steps 14 to 21 replace the three AWS checks. They look for what GKE creates for claims, Ingresses and LoadBalancer
# Services, in the order the objects depend on each other:
#
#   14. GCP: confirm no persistent disk named pvc-* remains, so only node boot disks are left
#   15. GCP: confirm no forwarding rule remains
#   16. GCP: confirm no target proxy (HTTP or HTTPS) remains
#   17. GCP: confirm no URL map remains
#   18. GCP: confirm no backend service remains
#   19. GCP: confirm no health check remains (the legacy HTTP ones of LoadBalancer Services included)
#   20. GCP: confirm no network endpoint group remains
#   21. GCP: confirm no firewall rule named k8s-* remains
#
# Steps 15 to 20 count the names GKE gives such objects: k8s-*, k8s1-* or k8s2-*, and "a" with 31 hexadecimal digits for a LoadBalancer
# Service. Firewall rules named gke-* belong to the cluster and go with it. The checks cover the region of the cluster and global
# objects. A name does not say which cluster it belongs to, so a second cluster in the same project and region is counted too.
#
# The project and the location come from the Terraform outputs of infra/terraform/environments/gcp, read before step 1. The project is
# handed to gcloud in the environment and never printed. The messages of terraform, gcloud and (with --cloud gcp) kubectl are dropped
# when a command fails, because they can name the project or the account: the script says which step failed instead.
#
# Before step 1 the script also looks for what an unfinished chaos run left (the label chaos.platform.example/managed-by=chaos-run on
# workloads, pods and policies of shop, data, observability, kyverno, external-secrets and argo-rollouts, and on nodes: what
# scripts/chaos-run.sh --cleanup finds) and prints a warning that names that command. It only reads; it never fails because of it.
#
# Deletions name the resource and the namespace (argocd, shop, data and observability are the only namespaces
# changed; cnpg-system, rabbitmq-system, kyverno, external-secrets and argo-rollouts are only read, to see whether an operator is still
# running or a chaos run left something). The
# cluster-scoped kinds steps 3 and 4 delete are Kyverno's (its policies and the webhook configurations whose names
# start with kyverno, and no other) and the External Secrets Operator's (its cluster-scoped objects and the two
# webhook configurations secretstore-validate and externalsecret-validate, and no other). Nothing is
# forced: a deletion that does not finish is reported and the script stops. It does not delete namespaces, the
# storage class, Argo CD or any cloud resource; terraform destroy is a separate, manual step.
#
# Finalizers of operators that are gone. Step 2 removes the operators, and a Database or a RabbitmqCluster
# carries a finalizer that only its operator removes. For these two kinds, and only these, steps 8 and 10 look
# at whether the operator is running while they wait:
#
#   Database          finalizer cnpg.io/deleteDatabase
#                     operator  pods labelled app.kubernetes.io/name=cloudnative-pg in cnpg-system
#   RabbitmqCluster   finalizer deletion.finalizers.rabbitmqclusters.rabbitmq.com
#                     operator  pods labelled app.kubernetes.io/name=rabbitmq-cluster-operator in rabbitmq-system
#
# If the operator has no running pod and the object, already deleted, is stuck on exactly that finalizer, the
# script removes that one finalizer from that one object, prints what it removed and why, and goes on. Any
# other finalizer, on these or on any other resource, is never touched: the script waits, times out and names
# what is holding the object. With the operator running it only waits.
#
# The Prometheus Operator needs no such handling here. The only finalizer it ever sets is
# monitoring.coreos.com/status-cleanup, on the Prometheus (and Alertmanager, ThanosRuler and PrometheusAgent)
# objects themselves, never on ServiceMonitors, PodMonitors or rules, and only when its feature gate
# StatusForConfigurationResources is on. The gate is off by default and platform/observability does not turn it
# on, so nothing holds these objects when the operator goes first. If the gate was switched on by hand and the
# finalizer is stuck, step 6 times out on the pods that remain and says so; this script does not remove that
# finalizer. The only thing the observability stack leaves behind that Terraform does not manage is the
# volumes of values-persistent.yaml, which step 7 deletes.
#
# Options:
#   --context CONTEXT     kubectl context of the cluster to prepare; required
#   --cloud aws|gcp       cloud the cluster runs in (default: aws). gcp needs terraform and gcloud, not the AWS CLI, and a context
#                         named by scripts/gke-credentials.sh; it refuses the three AWS options below
#   --region REGION       AWS region for steps 14 to 16 (default: AWS_REGION, then AWS_DEFAULT_REGION)
#   --cluster-name NAME   only count load balancers and security groups tagged for this cluster (default: any
#                         created by the controller in the region)
#   --skip-aws            stop after step 13 (no AWS credentials yet)
#   --timeout SECONDS     time each step may take (default 600)
#   --dry-run             print what would run, run no change, make no AWS, Google Cloud or Terraform call; read-only kubectl
#                         queries are still used to name the resources
#   -h, --help            show this help
#
# Environment: TEARDOWN_POLL_SECONDS sets the wait between checks (default 5).
# Exit status: 0 done, 1 a step failed or timed out, 2 bad arguments.
set -euo pipefail

CONTEXT=""
CLOUD="aws"
AWS_OPTION=""
DRY_RUN=0
SKIP_AWS=0
TIMEOUT=600
REGION="${AWS_REGION:-${AWS_DEFAULT_REGION:-}}"
CLUSTER_NAME=""
POLL="${TEARDOWN_POLL_SECONDS:-5}"

ARGO_NS="argocd"
CLUSTER_SECRET="cluster-in-cluster"
DATA_NS="data"
OBS_NS="observability"
SHOP_NS="shop"
CNPG_NS="cnpg-system"
CNPG_SELECTOR="app.kubernetes.io/name=cloudnative-pg"
CNPG_DB_FINALIZER="cnpg.io/deleteDatabase"
MQ_NS="rabbitmq-system"
MQ_SELECTOR="app.kubernetes.io/name=rabbitmq-cluster-operator"
MQ_FINALIZER="deletion.finalizers.rabbitmqclusters.rabbitmq.com"
LB_TAG="elbv2.k8s.aws/cluster"
PVC_TAG="kubernetes.io/created-for/pvc/name"
GCP_TF_DIR="infra/terraform/environments/gcp"
# The names GKE gives the parts of a load balancer (see the header), and the columns that say where each one is.
GCP_LB_NAMES='^(k8s[0-9]*-|a[0-9a-f]{31}$)'
GCP_COLUMNS="value(name,zone.basename(),region.basename())"
# The kinds of policies: the classic ClusterPolicy and Policy (kyverno.io/v1) and the CEL-based ValidatingPolicy and ImageValidatingPolicy
# (policies.kyverno.io/v1) that platform/security/policies uses. Only Policy is namespaced.
KYVERNO_POLICY_CRDS="clusterpolicies.kyverno.io policies.kyverno.io validatingpolicies.policies.kyverno.io imagevalidatingpolicies.policies.kyverno.io"
KYVERNO_WEBHOOK_KINDS="validatingwebhookconfigurations.admissionregistration.k8s.io,mutatingwebhookconfigurations.admissionregistration.k8s.io"
# The External Secrets kinds, objects first and stores last, so that no ExternalSecret is left pointing at a store that is gone. Only
# externalsecrets and secretstores are namespaced. The chart's two validating webhook configurations have these names and no others.
ESO_CRDS="externalsecrets.external-secrets.io clusterexternalsecrets.external-secrets.io secretstores.external-secrets.io clustersecretstores.external-secrets.io"
ESO_NAMESPACED="externalsecrets.external-secrets.io secretstores.external-secrets.io"
ESO_WEBHOOK_NAMES="secretstore-validate externalsecret-validate"

usage() {
  sed -n '2,/^set -euo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'
}

usage_error() {
  printf 'error: %s\n' "$*" >&2
  usage >&2
  exit 2
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --context)
      [ "$#" -ge 2 ] || usage_error "--context needs a value"
      CONTEXT="$2"
      shift 2
      ;;
    --cloud)
      [ "$#" -ge 2 ] || usage_error "--cloud needs a value"
      CLOUD="$2"
      shift 2
      ;;
    --region)
      [ "$#" -ge 2 ] || usage_error "--region needs a value"
      REGION="$2"
      AWS_OPTION="--region"
      shift 2
      ;;
    --cluster-name)
      [ "$#" -ge 2 ] || usage_error "--cluster-name needs a value"
      CLUSTER_NAME="$2"
      AWS_OPTION="--cluster-name"
      shift 2
      ;;
    --timeout)
      [ "$#" -ge 2 ] || usage_error "--timeout needs a value"
      TIMEOUT="$2"
      shift 2
      ;;
    --skip-aws)
      SKIP_AWS=1
      AWS_OPTION="--skip-aws"
      shift
      ;;
    --dry-run)
      DRY_RUN=1
      shift
      ;;
    -h | --help)
      usage
      exit 0
      ;;
    *)
      # Not repeated for GKE: someone who passes the project ID by mistake should not see it echoed.
      [ "$CLOUD" = aws ] || usage_error "unknown argument"
      usage_error "unknown argument: $1"
      ;;
  esac
done

[ -n "$CONTEXT" ] || usage_error "--context is required (the cluster is never taken from the current context)"
case "$TIMEOUT" in
  '' | *[!0-9]*) usage_error "--timeout must be a number of seconds" ;;
esac
case "$POLL" in
  '' | *[!0-9]* | 0) usage_error "TEARDOWN_POLL_SECONDS must be a positive number of seconds" ;;
esac
case "$CLOUD" in
  aws) ;;
  gcp)
    [ -z "$AWS_OPTION" ] || usage_error "$AWS_OPTION is for AWS and is not available with --cloud gcp"
    # The context is printed with every command, and the name gcloud gives it has the project in it.
    case "$CONTEXT" in
      gke_*) usage_error "the context has the long name from gcloud: run scripts/gke-credentials.sh and pass the context name it prints" ;;
    esac
    ;;
  *) usage_error "--cloud must be aws or gcp" ;;
esac
if [ "$CLOUD" = aws ] && [ "$SKIP_AWS" -eq 0 ] && [ -z "$REGION" ]; then
  usage_error "--region (or AWS_REGION) is required for the AWS checks; pass --skip-aws to leave them out"
fi

command -v kubectl > /dev/null 2>&1 || usage_error "kubectl is not installed"
if [ "$CLOUD" = aws ] && [ "$SKIP_AWS" -eq 0 ] && [ "$DRY_RUN" -eq 0 ]; then
  command -v aws > /dev/null 2>&1 || usage_error "the AWS CLI is not installed; pass --skip-aws to leave the AWS checks out"
fi
if [ "$CLOUD" = gcp ] && [ "$DRY_RUN" -eq 0 ]; then
  for tool in terraform gcloud; do
    command -v "$tool" > /dev/null 2>&1 || usage_error "$tool is not installed"
  done
fi

k() {
  if [ "$CLOUD" = aws ]; then
    kubectl --context "$CONTEXT" "$@"
    return
  fi
  # On GKE a refused request names the account, so only the fact that it failed is passed on.
  kubectl --context "$CONTEXT" "$@" 2> /dev/null || {
    echo "kubectl failed; its message is not shown because it can name the account (run the command yourself to read it)" >&2
    return 1
  }
}

TOTAL=16
[ "$SKIP_AWS" -eq 0 ] || TOTAL=13
[ "$CLOUD" = aws ] || TOTAL=21
n=0
DETAIL=""

fail() {
  printf '\nerror: %s\n' "$*" >&2
  printf 'Stopped. Nothing after this step was run. Fix the cause and run the script again; every step is safe to repeat.\n' >&2
  exit 1
}

step() {
  n=$((n + 1))
  printf '\n[%s/%s] %s\n' "$n" "$TOTAL" "$1"
}

# run COMMAND...: show the command, run it unless this is a dry run, stop the script if it fails.
run() {
  if [ "$1" = k ]; then
    printf '  + kubectl --context %s %s\n' "$CONTEXT" "${*:2}"
  else
    printf '  + %s\n' "$*"
  fi
  if [ "$DRY_RUN" -eq 1 ]; then
    echo "    dry run: not executed"
    return 0
  fi
  local out
  if out="$("$@" 2>&1)"; then
    [ -z "$out" ] || printf '%s\n' "$out" | sed 's/^/    /'
  else
    [ -z "$out" ] || printf '%s\n' "$out" | sed 's/^/    /' >&2
    fail "command failed or did not finish within ${TIMEOUT}s: $*"
  fi
}

# wait_for DESCRIPTION CHECK: polls the function CHECK until it succeeds; CHECK may set DETAIL.
wait_for() {
  if [ "$DRY_RUN" -eq 1 ]; then
    echo "  dry run: would wait until $1"
    return 0
  fi
  local waited=0
  while ! "$2"; do
    [ "$waited" -lt "$TIMEOUT" ] || fail "timed out after ${TIMEOUT}s waiting until $1.${DETAIL:+ Still present:
$DETAIL}"
    printf '  waiting (%ss of %ss): %s\n' "$waited" "$TIMEOUT" "$1"
    sleep "$POLL"
    waited=$((waited + POLL))
  done
  echo "  ok: $1"
}

# names_in NAMESPACE KIND...: object names (kind/name), one per line; fails if the query itself fails.
names_in() {
  local ns="$1"
  shift
  k -n "$ns" get "$@" -o name
}

# Checks used by wait_for. Each returns 0 when the condition holds and leaves what is still there in DETAIL.
apps_gone() {
  local out
  out="$(k -n "$ARGO_NS" get applications.argoproj.io -o name 2> /dev/null)" || {
    DETAIL="could not list Applications"
    return 1
  }
  DETAIL="$(printf '%s\n' "$out" | grep -E '/(apps|data|observability|policy|eso|delivery)-' || true)"
  [ -z "$DETAIL" ]
}

shop_empty() {
  DETAIL="$(names_in "$SHOP_NS" deployments,statefulsets,jobs,ingresses,pods 2> /dev/null)" || {
    DETAIL="could not list the $SHOP_NS namespace"
    return 1
  }
  [ -z "$DETAIL" ]
}

data_pods_gone() {
  DETAIL="$(names_in "$DATA_NS" pods 2> /dev/null)" || {
    DETAIL="could not list pods in the $DATA_NS namespace"
    return 1
  }
  if [ -n "$DETAIL" ]; then
    DETAIL="$DETAIL
These pods have an owner this script does not delete. Find it with: kubectl --context $CONTEXT -n $DATA_NS get pod <name> -o jsonpath='{.metadata.ownerReferences}'"
    return 1
  fi
}

namespace_present() { k get namespace "$1" -o name > /dev/null 2>&1; }

obs_pods_gone() {
  DETAIL="$(names_in "$OBS_NS" pods 2> /dev/null)" || {
    DETAIL="could not list pods in the $OBS_NS namespace"
    return 1
  }
  if [ -n "$DETAIL" ]; then
    DETAIL="$DETAIL
Their Application is gone, so something still holds their owner. Look at the finalizers of the Prometheus objects: kubectl --context $CONTEXT -n $OBS_NS get prometheuses.monitoring.coreos.com -o yaml
A finalizer monitoring.coreos.com/status-cleanup is set by the Prometheus Operator only when its StatusForConfigurationResources feature gate is on, and only that operator removes it. This script does not remove it."
    return 1
  fi
}

no_obs_pvc() {
  DETAIL="$(names_in "$OBS_NS" persistentvolumeclaims 2> /dev/null)" || {
    DETAIL="could not list claims in the $OBS_NS namespace"
    return 1
  }
  [ -z "$DETAIL" ]
}

no_pvc() {
  DETAIL="$(names_in "$DATA_NS" persistentvolumeclaims 2> /dev/null)" || {
    DETAIL="could not list claims"
    return 1
  }
  [ -z "$DETAIL" ]
}

no_pv() {
  DETAIL="$(k get pv -o name 2> /dev/null)" || {
    DETAIL="could not list persistent volumes"
    return 1
  }
  [ -z "$DETAIL" ]
}

aws_empty() {
  # aws_empty OUTPUT: empty output, or the word None that older CLI versions print for an empty list.
  [ -z "$1" ] || [ "$1" = "None" ]
}

no_ebs_volumes() {
  DETAIL="$(aws --region "$REGION" ec2 describe-volumes --filters "Name=tag-key,Values=$PVC_TAG" \
    --query 'Volumes[].VolumeId' --output text 2> /dev/null)" || {
    DETAIL="the AWS call failed (credentials, region or permissions)"
    return 1
  }
  if aws_empty "$DETAIL"; then DETAIL=""; else return 1; fi
}

no_load_balancers() {
  local filter="Key=$LB_TAG"
  [ -z "$CLUSTER_NAME" ] || filter="$filter,Values=$CLUSTER_NAME"
  DETAIL="$(aws --region "$REGION" resourcegroupstaggingapi get-resources \
    --resource-type-filters elasticloadbalancing:loadbalancer --tag-filters "$filter" \
    --query 'ResourceTagMappingList[].ResourceARN' --output text 2> /dev/null)" || {
    DETAIL="the AWS call failed (credentials, region or permissions)"
    return 1
  }
  if aws_empty "$DETAIL"; then DETAIL=""; else return 1; fi
}

no_security_groups() {
  local filters
  filters=("Name=tag-key,Values=$LB_TAG")
  [ -z "$CLUSTER_NAME" ] || filters=("Name=tag:$LB_TAG,Values=$CLUSTER_NAME")
  DETAIL="$(aws --region "$REGION" ec2 describe-security-groups --filters "${filters[@]}" \
    --query 'SecurityGroups[].GroupId' --output text 2> /dev/null)" || {
    DETAIL="the AWS call failed (credentials, region or permissions)"
    return 1
  }
  if aws_empty "$DETAIL"; then DETAIL=""; else return 1; fi
}

# read_output NAME REGEX: print one output of the GCP stack, or fail without repeating what Terraform said or returned.
read_output() {
  local value
  value="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && terraform -chdir="$GCP_TF_DIR" output -raw "$1" 2> /dev/null)" ||
    fail "could not read the Terraform output $1 (is the GCP stack initialised and applied, and are you signed in?)"
  [[ "$value" =~ $2 ]] || fail "Terraform output $1 is empty or has an unexpected format"
  printf '%s' "$value"
}

GCP_PROJECT=""
GCP_REGION=""

# What the current GCP check looks for: the `gcloud compute` groups to list and the names that count as left behind.
GCP_GROUPS=""
GCP_NAMES=""

# Check used by wait_for: none of GCP_GROUPS lists a name that matches GCP_NAMES in the region of the cluster or among the global
# objects. A gcloud failure ends the script at once: waiting does not mend a login or a permission.
gcp_none_left() {
  local group rows names left=""
  for group in $GCP_GROUPS; do
    rows="$(CLOUDSDK_CORE_PROJECT="$GCP_PROJECT" CLOUDSDK_CORE_DISABLE_PROMPTS=1 \
      gcloud compute "$group" list --format="$GCP_COLUMNS" 2> /dev/null < /dev/null)" ||
      fail "step $n of $TOTAL could not be checked: 'gcloud compute $group list' failed (are you signed in, and may you list them?)"
    names="$(printf '%s\n' "$rows" |
      awk -F '\t' -v region="$GCP_REGION" '($2 == "" && $3 == "") || $3 == region || index($2, region "-") == 1 { print $1 }' |
      grep -E -e "$GCP_NAMES" || true)"
    [ -z "$names" ] || left="${left:+$left
}$names"
  done
  DETAIL=""
  [ -n "$left" ] || return 0
  DETAIL="$left
Count: $(printf '%s\n' "$left" | grep -c .). How to remove them: docs/runbooks/gcp-gke.md, \"Leftovers\""
  return 1
}

# gcp_check WHAT NAMES GROUP...: one step that confirms that nothing of WHAT is left.
gcp_check() {
  local what="$1" group
  GCP_NAMES="$2"
  shift 2
  GCP_GROUPS="$*"
  step "GCP: no $what remains"
  if [ "$DRY_RUN" -eq 1 ]; then
    for group in "$@"; do
      echo "  dry run: would run: gcloud compute $group list (names that match $GCP_NAMES)"
    done
  else
    wait_for "no $what exists" gcp_none_left
  fi
}

crd_present() { k get crd "$1" -o name > /dev/null 2>&1; }

# kyverno_webhooks: the validating and mutating webhook configurations whose names start with kyverno, one per line
# (kind/name). Only those: the ones of cert-manager, the load balancer controller and the rest are never listed.
kyverno_webhooks() {
  local out
  out="$(k get "$KYVERNO_WEBHOOK_KINDS" -o name 2> /dev/null)" || return 1
  printf '%s\n' "$out" | grep -E '^[^/]+/kyverno' || true
}

no_kyverno_webhooks() {
  DETAIL="$(kyverno_webhooks)" || {
    DETAIL="could not list the webhook configurations"
    return 1
  }
  [ -z "$DETAIL" ]
}

# eso_webhooks: the validating webhook configurations of the External Secrets Operator, one per line (kind/name). Only the two the
# chart renders: the ones of cert-manager, the load balancer controller, Kyverno and the rest are never listed.
eso_webhooks() {
  local out
  out="$(k get validatingwebhookconfigurations.admissionregistration.k8s.io -o name 2> /dev/null)" || return 1
  printf '%s\n' "$out" | grep -E '^[^/]+/(secretstore-validate|externalsecret-validate)$' || true
}

no_eso_webhooks() {
  DETAIL="$(eso_webhooks)" || {
    DETAIL="could not list the webhook configurations"
    return 1
  }
  [ -z "$DETAIL" ]
}

# delete_all KIND CRD: delete every object of KIND in the data namespace, by name, waiting for each.
delete_all() {
  local kind="$1" crd="$2" names name
  if ! crd_present "$crd"; then
    echo "  the $crd CRD is not installed: nothing to delete"
    return 0
  fi
  names="$(names_in "$DATA_NS" "$kind")" || fail "could not list $kind in the $DATA_NS namespace"
  if [ -z "$names" ]; then
    echo "  no $kind in the $DATA_NS namespace"
    return 0
  fi
  while IFS= read -r name; do
    run k -n "$DATA_NS" delete "$name" --wait=true --timeout="${TIMEOUT}s"
  done << EOF
$names
EOF
}

# operator_running NAMESPACE SELECTOR: succeeds when an operator pod is Running there and fails when there is
# none. If the cluster cannot be asked, the script stops: an operator that cannot be seen is not one that is gone.
operator_running() {
  local out
  out="$(k -n "$1" get pods -l "$2" --field-selector=status.phase=Running -o name 2>&1)" ||
    fail "could not check whether the operator ($2) is running in namespace $1: $out"
  [ -n "$out" ]
}

# The object delete_owned is waiting for, and the operator that owns its finalizer. owned_gone reads them.
OWNED=""
OWNED_FINALIZER=""
OWNED_OPERATOR=""
OWNED_NS=""
OWNED_SELECTOR=""
OWNED_CLEARED=0

# Check used by wait_for: the object is gone. While it is not, and its operator is not running, remove the one
# finalizer that operator would have removed (once) and say so.
owned_gone() {
  local present finalizers position running
  present="$(k -n "$DATA_NS" get "$OWNED" --ignore-not-found -o name 2>&1)" || {
    DETAIL="could not query $OWNED: $present"
    return 1
  }
  [ -n "$present" ] || return 0
  finalizers="$(k -n "$DATA_NS" get "$OWNED" -o 'jsonpath={range .metadata.finalizers[*]}{@}{"\n"}{end}' 2> /dev/null || true)"
  position="$(printf '%s\n' "$finalizers" | grep -nFx -- "$OWNED_FINALIZER" | head -n 1 | cut -d: -f1 || true)"
  running="not running"
  if operator_running "$OWNED_NS" "$OWNED_SELECTOR"; then running="running"; fi
  if [ "$OWNED_CLEARED" -eq 0 ] && [ -n "$position" ] && [ "$running" = "not running" ]; then
    echo "  the $OWNED_OPERATOR is not running, so nothing is left to run the finalizer $OWNED_FINALIZER on $OWNED."
    echo "  Removing that finalizer from $OWNED only; no other finalizer or object is changed."
    run k -n "$DATA_NS" patch "$OWNED" --type=json -p \
      "[{\"op\":\"test\",\"path\":\"/metadata/finalizers/$((position - 1))\",\"value\":\"$OWNED_FINALIZER\"},{\"op\":\"remove\",\"path\":\"/metadata/finalizers/$((position - 1))\"}]"
    OWNED_CLEARED=1
    DETAIL="$OWNED: the finalizer $OWNED_FINALIZER was just removed"
    return 1
  fi
  DETAIL="$OWNED
Finalizers: $(printf '%s' "$finalizers" | tr '\n' ' ')
The $OWNED_OPERATOR is $running.
This script removes only the finalizer $OWNED_FINALIZER, and only when that operator is not running. It changed nothing else on $OWNED."
  return 1
}

# delete_owned KIND CRD FINALIZER OPERATOR OPERATOR_NS OPERATOR_SELECTOR: delete every object of KIND in the data
# namespace by name and wait for each to go. The delete request returns at once (the finalizer holds the object);
# owned_gone does the waiting and deals with a finalizer whose operator is gone.
delete_owned() {
  local kind="$1" crd="$2" names name
  OWNED_FINALIZER="$3"
  OWNED_OPERATOR="$4"
  OWNED_NS="$5"
  OWNED_SELECTOR="$6"
  if ! crd_present "$crd"; then
    echo "  the $crd CRD is not installed: nothing to delete"
    return 0
  fi
  names="$(names_in "$DATA_NS" "$kind")" || fail "could not list $kind in the $DATA_NS namespace"
  if [ -z "$names" ]; then
    echo "  no $kind in the $DATA_NS namespace"
    return 0
  fi
  while IFS= read -r name; do
    OWNED="$name"
    OWNED_CLEARED=0
    run k -n "$DATA_NS" delete "$name" --wait=false
    if [ "$DRY_RUN" -eq 1 ]; then
      if operator_running "$OWNED_NS" "$OWNED_SELECTOR"; then
        echo "  dry run: the $OWNED_OPERATOR is running; would wait for $name to be deleted"
      else
        echo "  dry run: the $OWNED_OPERATOR is not running; if $name stays stuck on the finalizer $OWNED_FINALIZER, would remove that one finalizer"
      fi
    fi
    wait_for "$name is deleted" owned_gone
  done << EOF
$names
EOF
}

# paused_apps: the name of each Application whose annotation argocd.argoproj.io/skip-reconcile has a true value (a paused Application:
# Argo CD v3.5.6 does not enqueue it, so a deletion with the resources finalizer is not processed until the annotation is gone).
paused_apps() {
  local out name value
  out="$(k -n "$ARGO_NS" get applications.argoproj.io -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{.metadata.annotations.argocd\.argoproj\.io/skip-reconcile}{"\n"}{end}' 2> /dev/null)" || return 0
  while IFS="$(printf '\t')" read -r name value; do
    case "$name:$value" in
      : | *:'' | *:false | *:False | *:FALSE | *:0 | *:f | *:F) continue ;;
    esac
    printf '%s\n' "$name"
  done << LIST
$out
LIST
}

# warn_chaos_leftovers: what scripts/chaos-run.sh --cleanup would find. Reads only, and a read that fails is not an error here.
CHAOS_SELECTOR="chaos.platform.example/managed-by=chaos-run"
warn_chaos_leftovers() {
  local ns out found="" flags="" node_out
  for ns in "$SHOP_NS" "$DATA_NS" "$OBS_NS" kyverno external-secrets argo-rollouts; do
    out="$(k -n "$ns" get deployments,statefulsets,pods,networkpolicies -l "$CHAOS_SELECTOR" -o name 2> /dev/null || true)"
    if [ -n "$out" ]; then
      found="$found$(printf '%s\n' "$out" | sed "s|^|    $ns: |")
"
      flags="$flags --namespace $ns"
    fi
  done
  node_out="$(k get nodes -l "$CHAOS_SELECTOR" -o name 2> /dev/null || true)"
  [ -z "$node_out" ] || found="$found$(printf '%s\n' "$node_out" | sed 's|^|    |')
"
  [ -n "$found" ] || return 0
  echo "warning: an earlier chaos run left something behind (label $CHAOS_SELECTOR):"
  printf '%s' "$found"
  echo "  It is not removed here. Run: scripts/chaos-run.sh --cleanup${flags} --execute"
  echo "  (a workload at zero replicas, a deny policy, an isolated pod or a cordoned node would also block or confuse the steps below)"
  echo
}

echo "Teardown preparation for the cluster in kubectl context: $CONTEXT"
if [ "$DRY_RUN" -eq 1 ]; then
  if [ "$CLOUD" = aws ]; then
    echo "DRY RUN: no change is made and no AWS call is made."
  else
    echo "DRY RUN: no change is made and no Google Cloud or Terraform call is made."
  fi
fi

# Refuse to guess: the context must exist and must hold the Argo CD cluster Secret.
k config get-contexts -o name > /dev/null 2>&1 || usage_error "kubectl could not read its configuration"
if ! k config get-contexts -o name 2> /dev/null | grep -Fxq -- "$CONTEXT"; then
  usage_error "kubectl context '$CONTEXT' does not exist (see: kubectl config get-contexts)"
fi

if [ "$CLOUD" = gcp ] && [ "$DRY_RUN" -eq 0 ]; then
  GCP_PROJECT="$(read_output project_id '^([a-z0-9.-]+:)?[a-z][a-z0-9-]{4,28}[a-z0-9]$')"
  GCP_REGION="$(read_output cluster_location '^[a-z]+-[a-z]+[0-9]+(-[a-z])?$')"
  # A zonal cluster gives a zone (europe-north1-a): the region is what comes before the letter.
  GCP_REGION="${GCP_REGION%-[a-z]}"
fi

warn_chaos_leftovers

step "Remove the cluster Secret labels, so the ApplicationSets stop recreating Applications"
if k -n "$ARGO_NS" get secret "$CLUSTER_SECRET" -o name > /dev/null 2>&1; then
  # A trailing '-' deletes the label key. Absent labels are reported by kubectl and are not an error.
  run k -n "$ARGO_NS" label secret "$CLUSTER_SECRET" platform.example/apps- platform.example/data- platform.example/observability- platform.example/policy- platform.example/external-secrets- platform.example/progressive-delivery- platform.example/remediation-
else
  fail "Secret $ARGO_NS/$CLUSTER_SECRET not found in context '$CONTEXT'. Is this the Argo CD hub cluster?"
fi

step "Wait for the apps-*, data-*, observability-*, policy-*, eso-* and delivery-* Applications to be deleted"
paused="$(paused_apps)"
if [ -n "$paused" ]; then
  echo "  warning: an unfinished chaos run left Applications paused with the annotation argocd.argoproj.io/skip-reconcile."
  echo "  Argo CD does not process a paused Application, not even its deletion, so it would wait here for ever. Removing the annotation from:"
  while IFS= read -r app; do
    run k -n "$ARGO_NS" annotate "application.argoproj.io/$app" argocd.argoproj.io/skip-reconcile-
  done << LIST
$paused
LIST
fi
wait_for "no apps-*, data-*, observability-*, policy-*, eso-* or delivery-* Application remains" apps_gone

step "Delete the Kyverno policies and webhook configurations (a webhook with no controller can block the deletions that follow)"
for crd in $KYVERNO_POLICY_CRDS; do
  if crd_present "$crd"; then
    if [ "$crd" != policies.kyverno.io ]; then
      policies="$(k get "$crd" -o name)" || fail "could not list $crd"
    else
      policies="$(k get "$crd" -A -o name)" || fail "could not list $crd"
    fi
    if [ -z "$policies" ]; then
      echo "  no object of $crd"
    else
      printf '%s\n' "$policies" | sed 's/^/  policy: /'
      if [ "$crd" != policies.kyverno.io ]; then
        run k delete "$crd" --all --wait=true --timeout="${TIMEOUT}s"
      else
        run k delete "$crd" --all -A --wait=true --timeout="${TIMEOUT}s"
      fi
    fi
  else
    echo "  the $crd CRD is not installed: nothing to delete"
  fi
done
webhooks="$(kyverno_webhooks)" || fail "could not list the webhook configurations"
if [ -z "$webhooks" ]; then
  echo "  no webhook configuration whose name starts with kyverno"
else
  printf '%s\n' "$webhooks" | sed 's/^/  webhook configuration: /'
  while IFS= read -r webhook; do
    run k delete "$webhook" --wait=true --timeout="${TIMEOUT}s"
  done << EOF
$webhooks
EOF
fi
wait_for "no webhook configuration whose name starts with kyverno remains" no_kyverno_webhooks

step "Delete the External Secrets objects and webhook configurations (an object with no operator is left for nobody to reconcile)"
for crd in $ESO_CRDS; do
  if crd_present "$crd"; then
    case " $ESO_NAMESPACED " in
      *" $crd "*) scope="-A" ;;
      *) scope="" ;;
    esac
    # shellcheck disable=SC2086 # scope is empty or one flag
    objects="$(k get "$crd" $scope -o name)" || fail "could not list $crd"
    if [ -z "$objects" ]; then
      echo "  no object of $crd"
    else
      printf '%s\n' "$objects" | sed 's/^/  external secrets object: /'
      # shellcheck disable=SC2086
      run k delete "$crd" --all $scope --wait=true --timeout="${TIMEOUT}s"
    fi
  else
    echo "  the $crd CRD is not installed: nothing to delete"
  fi
done
webhooks="$(eso_webhooks)" || fail "could not list the webhook configurations"
if [ -z "$webhooks" ]; then
  echo "  no webhook configuration of the External Secrets Operator ($ESO_WEBHOOK_NAMES)"
else
  printf '%s\n' "$webhooks" | sed 's/^/  webhook configuration: /'
  while IFS= read -r webhook; do
    run k delete "$webhook" --wait=true --timeout="${TIMEOUT}s"
  done << EOF
$webhooks
EOF
fi
wait_for "no webhook configuration of the External Secrets Operator remains" no_eso_webhooks

step "Wait for the $SHOP_NS namespace to empty (after deleting the pod and the policy of the chaos load helper)"
# scripts/chaos-load.sh makes a pod and a NetworkPolicy in this namespace; no Application owns them, so nothing else removes them.
run k -n "$SHOP_NS" delete pod -l chaos.platform.example/managed-by=chaos-load --wait=false
run k -n "$SHOP_NS" delete networkpolicy -l chaos.platform.example/managed-by=chaos-load
wait_for "the $SHOP_NS namespace has no workloads" shop_empty

step "Wait for the pods in the $OBS_NS namespace to be gone (if the namespace exists)"
if namespace_present "$OBS_NS"; then
  wait_for "no pod remains in the $OBS_NS namespace" obs_pods_gone
else
  echo "  no $OBS_NS namespace: the metrics foundation was not deployed here"
fi

step "Delete the PersistentVolumeClaims in the $OBS_NS namespace (only values-persistent.yaml creates any)"
if namespace_present "$OBS_NS"; then
  obs_pvcs="$(names_in "$OBS_NS" persistentvolumeclaims)" || fail "could not list claims in the $OBS_NS namespace"
  if [ -z "$obs_pvcs" ]; then
    echo "  no claims in the $OBS_NS namespace"
  else
    printf '%s\n' "$obs_pvcs" | sed 's/^/  claim: /'
    while IFS= read -r pvc; do
      run k -n "$OBS_NS" delete "$pvc" --wait=true --timeout="${TIMEOUT}s"
    done << EOF
$obs_pvcs
EOF
  fi
  wait_for "no claim remains in the $OBS_NS namespace" no_obs_pvc
else
  echo "  no $OBS_NS namespace: nothing to delete"
fi

step "Delete the CloudNativePG Database objects in the $DATA_NS namespace, before their Cluster"
delete_owned databases.postgresql.cnpg.io databases.postgresql.cnpg.io "$CNPG_DB_FINALIZER" "CloudNativePG operator" "$CNPG_NS" "$CNPG_SELECTOR"

step "Delete the CloudNativePG Clusters in the $DATA_NS namespace (this removes their pods and claims)"
delete_all cluster.postgresql.cnpg.io clusters.postgresql.cnpg.io

step "Delete the RabbitmqClusters in the $DATA_NS namespace, then their StatefulSets if they survive"
if crd_present rabbitmqclusters.rabbitmq.com; then
  mq_names="$(names_in "$DATA_NS" rabbitmqclusters.rabbitmq.com)" || fail "could not list RabbitmqClusters"
  if [ -z "$mq_names" ]; then
    echo "  no RabbitmqCluster in the $DATA_NS namespace"
  else
    delete_owned rabbitmqclusters.rabbitmq.com rabbitmqclusters.rabbitmq.com "$MQ_FINALIZER" "RabbitMQ Cluster Operator" "$MQ_NS" "$MQ_SELECTOR"
  fi
  while IFS= read -r mq; do
    [ -n "$mq" ] || continue
    # Observed on EKS: deleting the RabbitmqCluster leaves <name>-server and its pod running.
    sts="statefulset/${mq##*/}-server"
    if [ "$DRY_RUN" -eq 1 ]; then
      echo "  dry run: would delete $sts if it still exists"
    elif k -n "$DATA_NS" get "$sts" -o name > /dev/null 2>&1; then
      echo "  $sts survived the RabbitmqCluster deletion"
      run k -n "$DATA_NS" delete "$sts" --wait=true --timeout="${TIMEOUT}s"
    else
      echo "  $sts is already gone"
    fi
  done << EOF
$mq_names
EOF
else
  echo "  the rabbitmqclusters.rabbitmq.com CRD is not installed: nothing to delete"
fi

step "Wait for the pods in the $DATA_NS namespace to be gone"
wait_for "no pod remains in the $DATA_NS namespace" data_pods_gone

step "Delete the remaining PersistentVolumeClaims in the $DATA_NS namespace (including platform-valkey)"
pvcs="$(names_in "$DATA_NS" persistentvolumeclaims)" || fail "could not list claims in the $DATA_NS namespace"
if [ -z "$pvcs" ]; then
  echo "  no claims in the $DATA_NS namespace"
else
  printf '%s\n' "$pvcs" | sed 's/^/  claim: /'
  while IFS= read -r pvc; do
    run k -n "$DATA_NS" delete "$pvc" --wait=true --timeout="${TIMEOUT}s"
  done << EOF
$pvcs
EOF
fi
wait_for "no claim remains in the $DATA_NS namespace" no_pvc

step "Confirm kubectl get pv is empty"
wait_for "kubectl get pv lists nothing" no_pv

if [ "$CLOUD" = gcp ]; then
  gcp_check "persistent disk of a claim (pvc-*)" '^pvc-' disks
  gcp_check "forwarding rule created by GKE" "$GCP_LB_NAMES" forwarding-rules
  gcp_check "target proxy created by GKE" "$GCP_LB_NAMES" target-http-proxies target-https-proxies
  gcp_check "URL map created by GKE" "$GCP_LB_NAMES" url-maps
  gcp_check "backend service created by GKE" "$GCP_LB_NAMES" backend-services
  gcp_check "health check created by GKE" "$GCP_LB_NAMES" health-checks http-health-checks
  gcp_check "network endpoint group created by GKE" "$GCP_LB_NAMES" network-endpoint-groups
  gcp_check "firewall rule of a load balancer (k8s-*)" '^k8s[0-9]*-' firewall-rules
elif [ "$SKIP_AWS" -eq 1 ]; then
  echo
  echo "AWS checks skipped (--skip-aws). For GKE, list disks with the commands in docs/runbooks/data-layer.md."
else
  step "AWS: only the node root volumes may remain (no volume tagged $PVC_TAG)"
  if [ "$DRY_RUN" -eq 1 ]; then
    echo "  dry run: would run: aws --region $REGION ec2 describe-volumes --filters Name=tag-key,Values=$PVC_TAG"
  else
    wait_for "no EBS volume tagged $PVC_TAG exists in $REGION" no_ebs_volumes
  fi

  step "AWS: no load balancer created by the AWS Load Balancer Controller remains"
  if [ "$DRY_RUN" -eq 1 ]; then
    echo "  dry run: would run: aws --region $REGION resourcegroupstaggingapi get-resources (tag key $LB_TAG)"
  else
    wait_for "no load balancer tagged $LB_TAG exists in $REGION" no_load_balancers
  fi

  step "AWS: no security group created by the AWS Load Balancer Controller remains"
  if [ "$DRY_RUN" -eq 1 ]; then
    echo "  dry run: would run: aws --region $REGION ec2 describe-security-groups --filters Name=tag-key,Values=$LB_TAG"
  else
    wait_for "no security group tagged $LB_TAG exists in $REGION" no_security_groups
  fi
fi

echo
if [ "$DRY_RUN" -eq 1 ]; then
  echo "Dry run finished. Nothing was changed."
else
  echo "Teardown preparation finished. The cluster holds no data volumes, claims or controller-created load balancers."
  echo "Next: scripts/teardown-argocd.sh --context $CONTEXT removes the namespaces, the storage class and Argo CD."
  if [ "$CLOUD" = aws ]; then
    echo "Then terraform destroy (docs/runbooks/aws-eks.md)."
  else
    echo "Then terraform destroy (docs/runbooks/gcp-gke.md)."
  fi
fi
