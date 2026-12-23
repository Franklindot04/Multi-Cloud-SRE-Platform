#!/usr/bin/env bash
# Tests for the helper scripts: scripts/update-image-values.sh and scripts/changed-services.sh (used by CI),
# scripts/check-trivyignore.sh, scripts/teardown-prep.sh and scripts/teardown-argocd.sh (against a fake kubectl,
# a fake aws and a fake helm) and
# scripts/verify-image.sh (against a fake cosign) and scripts/seed-secrets.sh (against a fake aws that keeps a small Parameter Store);
# the fakes are in scripts/tests/fakes. It also tests the
# --enable-observability flag of scripts/bootstrap-argocd.sh (dry run only) and the observability checks of
# scripts/chart-contract-check.py, and runs the chaos framework tests (scripts/chaos-tests.sh).
# scripts/gke-credentials.sh, the --cloud gcp path of scripts/bootstrap-argocd.sh and of scripts/teardown-prep.sh, and the cloud each
# ApplicationSet selects are tested
# against the fakes in scripts/tests/fakes/gke.
# Plain bash (3.2 compatible), no framework, no network. Fixtures are in scripts/tests/fixtures.
#
#   scripts/test-scripts.sh
set -euo pipefail

case "${1:-}" in
  -h | --help)
    echo "Usage: $0"
    exit 0
    ;;
esac

cd "$(dirname "${BASH_SOURCE[0]}")/.."

# Start from a clean slate: a region, profile or kubeconfig exported in the caller's shell must not change what
# the scripts under test see (for example, a region from the environment makes the "no region" tests fail).
# Tests that need one pass it explicitly.
for var in $(env | sed -n 's/^\(AWS_[A-Za-z0-9_]*\)=.*/\1/p; s/^\(KUBECONFIG\)=.*/\1/p; s/^\(KUBECTL_[A-Za-z0-9_]*\)=.*/\1/p; s/^\(TEARDOWN_[A-Za-z0-9_]*\)=.*/\1/p; s/^\(TRIVYIGNORE_[A-Za-z0-9_]*\)=.*/\1/p'); do
  unset "$var"
done
fixtures="scripts/tests/fixtures"
update="./scripts/update-image-values.sh"
changed="./scripts/changed-services.sh"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

passed=0
failed=0

ok() {
  passed=$((passed + 1))
  printf '  ok    %s\n' "$1"
}

bad() {
  failed=$((failed + 1))
  printf '  FAIL  %s\n' "$1" >&2
}

# check LABEL COMMAND...: the command must succeed.
check() {
  local label="$1"
  shift
  if "$@" > /dev/null 2>&1; then ok "$label"; else bad "$label"; fi
}

# rejects LABEL FILE ARGS...: the update script must exit 2 and leave FILE as it was.
rejects() {
  local label="$1" file="$2" rc=0 before
  shift 2
  before="$(cksum < "$file")"
  "$update" --file "$file" "$@" > "$work/out" 2>&1 || rc=$?
  if [ "$rc" -eq 2 ] && [ "$before" = "$(cksum < "$file")" ]; then ok "$label"; else bad "$label (exit $rc)"; fi
}

fresh() { cp "$fixtures/images.yaml" "$work/images.yaml"; }

d1="sha256:$(printf 'a%.0s' $(seq 64))"
d2="sha256:$(printf 'b%.0s' $(seq 64))"
d3="sha256:$(printf 'c%.0s' $(seq 64))"
tag="0123456789abcdef0123456789abcdef01234567"

echo "update-image-values.sh"

fresh
"$update" --file "$work/images.yaml" --tag "$tag" --digest "gateway=$d1" --dry-run > "$work/out"
check "a dry run leaves the file untouched" cmp -s "$work/images.yaml" "$fixtures/images.yaml"
check "a dry run prints the diff" grep -q "+  tag: \"$tag\"" "$work/out"

fresh
"$update" --file "$work/images.yaml" --tag "$tag" --digest "gateway=$d1" --digest "notifier=$d2" > "$work/out"
check "the tag is written" grep -q "^  tag: \"$tag\"$" "$work/images.yaml"
check "digests are written in the fixed service order" test "$(grep -c '^  [a-z]*: "sha256:' "$work/images.yaml")" = 2
check "gateway comes before notifier" test "$(grep -n 'gateway:' "$work/images.yaml" | cut -d: -f1)" -lt "$(grep -n 'notifier:' "$work/images.yaml" | cut -d: -f1)"
check "the registry line is unchanged" grep -q '^  registry: ghcr.io/example-owner$' "$work/images.yaml"
check "the comments are preserved" test "$(grep -c '^#' "$work/images.yaml")" = "$(grep -c '^#' "$fixtures/images.yaml")"
check "only the tag and digests differ from the original" test "$(diff "$fixtures/images.yaml" "$work/images.yaml" | grep -c '^[<>]')" = 6

cp "$work/images.yaml" "$work/once.yaml"
"$update" --file "$work/images.yaml" --tag "$tag" --digest "gateway=$d1" --digest "notifier=$d2" > "$work/out"
check "running it again changes nothing" cmp -s "$work/images.yaml" "$work/once.yaml"
check "and says so" grep -q '^no changes' "$work/out"

"$update" --file "$work/images.yaml" --tag "$tag" --digest "orders=$d3" > /dev/null
check "a digest for another service is merged, not replacing the others" test "$(grep -c '^  [a-z]*: "sha256:' "$work/images.yaml")" = 3
check "the earlier digests are kept" grep -q "gateway: \"$d1\"" "$work/images.yaml"
"$update" --file "$work/images.yaml" --tag "$tag" --digest "gateway=$d3" > /dev/null
check "a new digest replaces the old one" grep -q "gateway: \"$d3\"" "$work/images.yaml"
"$update" --file "$work/images.yaml" --tag "next-tag.1" > /dev/null
check "a new tag alone keeps the digests" test "$(grep -c '^  [a-z]*: "sha256:' "$work/images.yaml")" = 3

fresh
"$update" --file "$work/images.yaml" --tag "$tag" > /dev/null
check "a tag without digests keeps digests as an empty map" grep -q '^digests: {}$' "$work/images.yaml"

fresh
rejects "no tag is rejected" "$work/images.yaml" --digest "gateway=$d1"
rejects "a tag with a space is rejected" "$work/images.yaml" --tag "bad tag"
rejects "a tag with a colon is rejected" "$work/images.yaml" --tag "a:b"
rejects "a tag with a leading dash is rejected" "$work/images.yaml" --tag "-x"
rejects "an empty tag is rejected" "$work/images.yaml" --tag ""
rejects "a tag with shell characters is rejected" "$work/images.yaml" --tag 'x;rm -rf /'
rejects "a short digest is rejected" "$work/images.yaml" --tag "$tag" --digest "gateway=sha256:abc"
rejects "an upper-case digest is rejected" "$work/images.yaml" --tag "$tag" --digest "gateway=sha256:$(printf 'A%.0s' $(seq 64))"
rejects "a digest without the algorithm is rejected" "$work/images.yaml" --tag "$tag" --digest "gateway=$(printf 'a%.0s' $(seq 64))"
rejects "an unknown service is rejected" "$work/images.yaml" --tag "$tag" --digest "frontend=$d1"
fresh
"$update" --file "$work/images.yaml" --tag "$tag" --digest "remediation=$d1" --digest "gateway=$d2" > /dev/null
check "a remediation digest is written after the four services" test "$(grep -n 'gateway:' "$work/images.yaml" | cut -d: -f1)" -lt "$(grep -n 'remediation:' "$work/images.yaml" | cut -d: -f1)"
fresh
rejects "a digest without a service is rejected" "$work/images.yaml" --tag "$tag" --digest "$d1"
rejects "a service given twice is rejected" "$work/images.yaml" --tag "$tag" --digest "gateway=$d1" --digest "gateway=$d2"
rejects "an unknown option is rejected" "$work/images.yaml" --tag "$tag" --force
rejects "a file without a tag line is rejected" "$fixtures/no-tag.yaml" --tag "$tag"
rejects "a digests block with unexpected content is rejected" "$fixtures/odd-digests.yaml" --tag "$tag"
rejc=0
"$update" --file "$work/missing.yaml" --tag "$tag" > /dev/null 2>&1 || rejc=$?
if [ "$rejc" -eq 2 ]; then ok "a missing file is rejected"; else bad "a missing file is rejected (exit $rejc)"; fi
check "the script runs no version control command" test "$(grep -Ec '(^|[;&| ])git( |$)' "$update")" = 0

echo "changed-services.sh"

run_changed() {
  # run_changed "file1 file2" ARGS...
  local files="$1"
  shift
  printf '%s\n' "$files" | tr ' ' '\n' | "$changed" "$@"
}

shared=(--all-on scripts/apps.sh --all-on .github/workflows/apps.yml --all-on apps/data/)

check "a gateway change affects only the gateway" test "$(run_changed 'apps/gateway/internal/x.go' "${shared[@]}" | head -1)" = 'services=["gateway"]'
check "two services are listed in the fixed order" test "$(run_changed 'apps/payments/pom.xml apps/gateway/main.go' "${shared[@]}" | head -1)" = 'services=["gateway","payments"]'
check "docs do not affect any service" test "$(run_changed 'docs/adr/README.md README.md' "${shared[@]}" | tail -1)" = 'any=false'
check "an empty change affects nothing" test "$(run_changed '' "${shared[@]}" | head -1)" = 'services=[]'
check "a shared script affects every service" test "$(run_changed 'scripts/apps.sh' "${shared[@]}" | head -1)" = 'services=["gateway","orders","payments","notifier","remediation"]'
check "the workflow itself affects every service" test "$(run_changed '.github/workflows/apps.yml' "${shared[@]}" | head -1)" = 'services=["gateway","orders","payments","notifier","remediation"]'
check "a remediation change affects only the remediation service" test "$(run_changed 'apps/remediation/internal/guard/guard.go' "${shared[@]}" | head -1)" = 'services=["remediation"]'
check "a directory prefix matches files below it" test "$(run_changed 'apps/data/init.sh' "${shared[@]}" | tail -1)" = 'any=true'
check "a similarly named path is not a prefix match" test "$(run_changed 'apps/database/x' "${shared[@]}" | tail -1)" = 'any=false'
check "--all forces every service" test "$(run_changed 'README.md' --all | head -1)" = 'services=["gateway","orders","payments","notifier","remediation"]'
check "paths with .. are ignored" test "$(run_changed 'apps/gateway/../orders/x' "${shared[@]}" | tail -1)" = 'any=false'
check "a leading ./ is accepted" test "$(run_changed './apps/orders/x.py' "${shared[@]}" | head -1)" = 'services=["orders"]'
check "an unknown option is rejected" test "$(run_changed 'x' --bogus > /dev/null 2>&1; echo $?)" = 2

echo "teardown-prep.sh"

teardown="./scripts/teardown-prep.sh"
fakes="$PWD/scripts/tests/fakes"

# new_cluster: a fresh fake cluster state in $state with both operators installed and an AWS account that
# still shows leftovers until the script has cleaned up (the fakes keep the leftovers listed only when a
# file says so).
new_cluster() {
  state="$work/state"
  rm -rf "$state"
  mkdir -p "$state"
  printf '%s\n' test-cluster other-cluster > "$state/contexts"
  printf '%s\n' clusters.postgresql.cnpg.io rabbitmqclusters.rabbitmq.com databases.postgresql.cnpg.io > "$state/crds"
}

# teardown ARGS...: run the script with the fakes first on PATH; output in $work/tdout, status in $rc.
run_teardown() {
  rc=0
  PATH="$fakes:$PATH" FAKE_STATE="$state" TEARDOWN_POLL_SECONDS=1 "$teardown" "$@" > "$work/tdout" 2>&1 || rc=$?
}

line_of() { grep -n -m1 -e "$1" "$state/kubectl.log" | cut -d: -f1; }
out_line() { grep -n -m1 -e "$1" "$work/tdout" | cut -d: -f1; }

new_cluster
touch "$state/mq-survives"
run_teardown --context test-cluster --region eu-north-1 --timeout 5
check "the happy path exits 0" test "$rc" -eq 0
check "it removes the label keys, not sets them to false" grep -q 'label secret cluster-in-cluster platform.example/apps- platform.example/data- platform.example/observability- platform.example/policy- platform.example/external-secrets- platform.example/progressive-delivery- platform.example/remediation-$' "$state/kubectl.log"
check "labels come before the Cluster deletion" test "$(line_of 'label secret')" -lt "$(line_of 'delete cluster.postgresql')"
check "the Cluster is deleted before the RabbitmqCluster" test "$(line_of 'delete cluster.postgresql')" -lt "$(line_of 'delete rabbitmqcluster')"
check "the surviving StatefulSet is deleted after the RabbitmqCluster" test "$(line_of 'delete rabbitmqcluster')" -lt "$(line_of 'delete statefulset')"
check "claims are deleted after the StatefulSet" test "$(line_of 'delete statefulset')" -lt "$(line_of 'delete persistentvolumeclaim/platform-valkey')"
check "platform-valkey is deleted" grep -q 'delete persistentvolumeclaim/platform-valkey' "$state/kubectl.log"
check "the claim of each of the two PostgreSQL instances is deleted, by name" test "$(grep -c -e '-n data delete persistentvolumeclaim/platform-pg-[12] ' "$state/kubectl.log")" = 2
check "three claims in all, one deletion each" test "$(grep -c -e '-n data delete persistentvolumeclaim/' "$state/kubectl.log")" = 3
check "the output lists the claims of both instances" test "$(grep -c -e '  claim: persistentvolumeclaim/platform-pg-[12]$' "$work/tdout")" = 2
check "the pods of both instances are waited for before the claims are deleted" test "$(line_of '-n data get pods')" -lt "$(line_of '-n data delete persistentvolumeclaim/platform-pg-1')"
check "kubectl get pv is checked after the claims are deleted" test "$(line_of 'get pv')" -gt "$(line_of 'delete persistentvolumeclaim/platform-valkey')"
check "the AWS checks run after kubectl get pv: volumes, load balancers, security groups" test "$(sed -n 's/^--region eu-north-1 \([a-z0-9]*\) \([a-z-]*\).*/\2/p' "$state/aws.log" | tr '\n' ' ')" = "describe-volumes get-resources describe-security-groups "
check "the volume query uses the pvc name tag" grep -q 'Name=tag-key,Values=kubernetes.io/created-for/pvc/name' "$state/aws.log"
check "the load balancer query uses the controller tag" grep -q 'Key=elbv2.k8s.aws/cluster ' "$state/aws.log"
check "every deletion names its namespace, and the only ones outside data are the load helper's, by label, in shop" test "$(grep ' delete ' "$state/kubectl.log" | grep -vc -e '-n data delete' -e '-n shop delete pod -l chaos.platform.example/managed-by=chaos-load ' -e '-n shop delete networkpolicy -l chaos.platform.example/managed-by=chaos-load$')" = 0
check "no call uses --force" test "$(cat "$state/kubectl.log" "$state/aws.log" | grep -c -e '--force')" = 0
check "it changes nothing outside argocd, shop, data and observability, and only lists operator pods elsewhere" test "$(grep -e '-n ' "$state/kubectl.log" | grep -v -e '-n argocd' -e '-n shop' -e '-n data' -e '-n observability' | grep -vc -e '^-n cnpg-system get pods -l ' -e '^-n rabbitmq-system get pods -l ' -e ' get deployments,statefulsets,pods,networkpolicies -l chaos.platform.example/managed-by=chaos-run -o name$')" = 0
check "without an observability namespace nothing is read or deleted in it, except the look for chaos leftovers" test "$(grep -v 'managed-by=chaos-run' "$state/kubectl.log" | grep -c -e '-n observability')" = 0
check "and the output says the metrics foundation was not deployed" grep -q 'no observability namespace: the metrics foundation was not deployed here' "$work/tdout"
check "the Database objects are deleted before the Cluster" test "$(line_of 'delete database.postgresql.cnpg.io/platform-pg-payments')" -lt "$(line_of 'delete cluster.postgresql')"
check "the output says it finished" grep -q 'Teardown preparation finished' "$work/tdout"
check "an ordinary run removes no finalizer" test "$(grep -c ' patch ' "$state/kubectl.log")" = 0

new_cluster
run_teardown --context test-cluster --region eu-north-1 --timeout 5
check "a RabbitMQ StatefulSet that did not survive is not deleted" test "$(grep -c 'delete statefulset' "$state/kubectl.log")" = 0
check "and the run still succeeds" test "$rc" -eq 0

# Operators running: the finalizers are removed by the operators, so the script only waits.
new_cluster
touch "$state/cnpg-operator-up" "$state/mq-operator-up" "$state/stuck-databases" "$state/stuck-mq" "$state/mq-survives"
run_teardown --context test-cluster --region eu-north-1 --timeout 5
check "with the operators running the run exits 0" test "$rc" -eq 0
check "with the operators running no finalizer is removed" test "$(grep -c ' patch ' "$state/kubectl.log")" = 0
check "with the operators running the output does not claim a finalizer was removed" test "$(grep -c 'Removing that finalizer' "$work/tdout")" = 0

# Operators gone, objects stuck on exactly their operator finalizer: the script removes those and goes on.
new_cluster
touch "$state/stuck-databases" "$state/stuck-mq" "$state/mq-survives"
run_teardown --context test-cluster --region eu-north-1 --timeout 5
check "with the operators gone and the finalizers stuck the run exits 0" test "$rc" -eq 0
check "three finalizers are removed: two Databases and the RabbitmqCluster" test "$(grep -c ' patch ' "$state/kubectl.log")" = 3
check "each patch names one object in the data namespace" test "$(grep ' patch ' "$state/kubectl.log" | grep -c -e '-n data patch database.postgresql.cnpg.io/platform-pg-orders --type=json' -e '-n data patch database.postgresql.cnpg.io/platform-pg-payments --type=json' -e '-n data patch rabbitmqcluster.rabbitmq.com/platform-mq --type=json')" = 3
check "the Database patch removes cnpg.io/deleteDatabase and tests it first" grep -q '"op":"test","path":"/metadata/finalizers/0","value":"cnpg.io/deleteDatabase"},{"op":"remove","path":"/metadata/finalizers/0"}' "$state/kubectl.log"
check "the RabbitmqCluster patch removes its operator finalizer" grep -q '"value":"deletion.finalizers.rabbitmqclusters.rabbitmq.com"}' "$state/kubectl.log"
check "the output says what was removed and why" grep -q 'the CloudNativePG operator is not running, so nothing is left to run the finalizer cnpg.io/deleteDatabase on database.postgresql.cnpg.io/platform-pg-orders' "$work/tdout"
check "and says the same for RabbitMQ" grep -q 'the RabbitMQ Cluster Operator is not running, so nothing is left to run the finalizer deletion.finalizers.rabbitmqclusters.rabbitmq.com' "$work/tdout"
check "the object is deleted before its finalizer is removed" test "$(line_of 'delete rabbitmqcluster')" -lt "$(line_of 'patch rabbitmqcluster')"
check "the Database finalizers go before the Cluster is deleted" test "$(line_of 'patch database.postgresql.cnpg.io/platform-pg-payments')" -lt "$(line_of 'delete cluster.postgresql')"
check "the StatefulSet is still deleted after the RabbitmqCluster" test "$(line_of 'patch rabbitmqcluster')" -lt "$(line_of 'delete statefulset')"
check "nothing is forced and no grace period is set" test "$(cat "$state/kubectl.log" | grep -c -e '--force' -e 'grace-period')" = 0
check "no object other than the three is patched" test "$(grep -c -e ' patch ' -e ' annotate ' -e ' edit ' -e ' replace ' "$state/kubectl.log")" = 3

# Run it again on the finished cluster: nothing is left to do and nothing is removed.
run_teardown --context test-cluster --region eu-north-1 --timeout 5
check "a repeat run exits 0" test "$rc" -eq 0
check "a repeat run removes no further finalizer" test "$(grep -c ' patch ' "$state/kubectl.log")" = 3
check "a repeat run finds no Database objects" grep -q 'no databases.postgresql.cnpg.io in the data namespace' "$work/tdout"

# A finalizer that is not the operator's: left alone, the script stops and names it.
new_cluster
touch "$state/odd-finalizer-mq" "$state/mq-survives"
run_teardown --context test-cluster --region eu-north-1 --timeout 2
check "a RabbitmqCluster stuck on another finalizer stops the script with exit 1" test "$rc" -eq 1
check "no finalizer is removed from it" test "$(grep -c ' patch ' "$state/kubectl.log")" = 0
check "the message names the finalizer and the object" grep -q 'Finalizers: example.com/keep' "$work/tdout"
check "the timeout message names the object that is stuck" grep -q 'timed out after 2s waiting until rabbitmqcluster.rabbitmq.com/platform-mq is deleted' "$work/tdout"
check "nothing after that step runs: no StatefulSet, claim or AWS call" test "$(grep -c -e 'delete statefulset' -e 'persistentvolumeclaim' "$state/kubectl.log")" = 0 -a ! -e "$state/aws.log"

new_cluster
touch "$state/odd-finalizer-databases"
run_teardown --context test-cluster --region eu-north-1 --timeout 2
check "a Database stuck on another finalizer stops the script with exit 1" test "$rc" -eq 1
check "no finalizer is removed from the Database" test "$(grep -c ' patch ' "$state/kubectl.log")" = 0
check "the Cluster is not deleted after that" test "$(grep -c 'delete cluster.postgresql' "$state/kubectl.log")" = 0

new_cluster
touch "$state/stuck-mq" "$state/odd-finalizer-mq" "$state/mq-survives"
run_teardown --context test-cluster --region eu-north-1 --timeout 2
check "with both finalizers only the operator's is removed" test "$(grep -c ' patch ' "$state/kubectl.log")" = 1
check "and the run then stops on the other one" test "$rc" -eq 1
check "and names it" grep -q 'Finalizers: example.com/keep' "$work/tdout"

# The operator's own finalizer, but its operator is running and has not finished: only wait, never patch.
new_cluster
touch "$state/mq-operator-up" "$state/odd-finalizer-mq"
run_teardown --context test-cluster --region eu-north-1 --timeout 2
check "a running operator with a stuck object is waited for, not patched" test "$rc" -eq 1 -a "$(grep -c ' patch ' "$state/kubectl.log")" = 0
check "and the message says the operator is running" grep -q 'The RabbitMQ Cluster Operator is running' "$work/tdout"

# If the operator cannot be looked up, nothing is assumed.
new_cluster
touch "$state/stuck-databases" "$state/operator-api-error"
run_teardown --context test-cluster --region eu-north-1 --timeout 2
check "an operator lookup that fails stops the script" test "$rc" -eq 1
check "and no finalizer is removed" test "$(grep -c ' patch ' "$state/kubectl.log")" = 0
check "and the message says the lookup failed" grep -q 'could not check whether the operator' "$work/tdout"

new_cluster
touch "$state/stuck-shop"
run_teardown --context test-cluster --region eu-north-1 --timeout 2
check "a step that times out exits 1" test "$rc" -eq 1
check "the timeout message names the step and what remains" grep -q 'timed out after 2s waiting until the shop namespace has no workloads' "$work/tdout"
check "nothing is deleted before or after the wait that timed out, except the load helper's pod and policy at its start" test "$(grep ' delete ' "$state/kubectl.log" | grep -vc 'chaos-load')" = 0
check "no AWS call is made after a timeout" test ! -e "$state/aws.log"

new_cluster
touch "$state/stuck-pods"
run_teardown --context test-cluster --region eu-north-1 --timeout 2
check "pods that never go away stop the script before claims are deleted" test "$rc" -eq 1 -a "$(grep -c 'persistentvolumeclaim' "$state/kubectl.log")" = 0

# The observability namespace, without and with the volumes of values-persistent.yaml.
new_cluster
touch "$state/stuck-apps"
run_teardown --context test-cluster --region eu-north-1 --timeout 2
check "an observability Application that does not go away stops the script" test "$rc" -eq 1
check "and is named" grep -q 'observability-stack-in-cluster' "$work/tdout"
check "the Argo Rollouts Application is waited for in the same list" grep -q 'delivery-argo-rollouts-in-cluster' "$work/tdout"
check "and the wait names the delivery Applications" grep -q 'delivery-\*' "$work/tdout"

new_cluster
touch "$state/obs-namespace" "$state/mq-survives"
run_teardown --context test-cluster --region eu-north-1 --timeout 5
check "with the observability namespace and no claims the run exits 0" test "$rc" -eq 0
check "the observability pods are checked after the shop namespace and before the Databases" test "$(line_of '-n observability get pods')" -gt "$(line_of '-n shop get deployments,statefulsets,jobs')" -a "$(line_of '-n observability get pods')" -lt "$(line_of 'delete database.postgresql.cnpg.io/platform-pg-orders')"
check "the output says there are no claims in it" grep -q 'no claims in the observability namespace' "$work/tdout"
check "nothing is deleted in the observability namespace" test "$(grep -c -e '-n observability delete' "$state/kubectl.log")" = 0
check "no observability resource is patched or force-deleted" test "$(grep -e '-n observability' "$state/kubectl.log" | grep -c -e ' patch ' -e '--force' -e 'grace-period')" = 0
check "the cluster is not left holding a volume" test "$(grep -c 'get pv' "$state/kubectl.log")" -ge 1

new_cluster
touch "$state/obs-namespace" "$state/obs-persistent" "$state/mq-survives"
run_teardown --context test-cluster --region eu-north-1 --timeout 5
check "with the persistent volumes the run exits 0" test "$rc" -eq 0
check "both claims are deleted, each by name in the observability namespace" test "$(grep -c -e '-n observability delete persistentvolumeclaim/' "$state/kubectl.log")" = 2
check "the Prometheus claim is deleted" grep -q -e '-n observability delete persistentvolumeclaim/prometheus-kube-prometheus-stack-prometheus-db' "$state/kubectl.log"
check "the Grafana claim is deleted" grep -q -e '-n observability delete persistentvolumeclaim/kube-prometheus-stack-grafana ' "$state/kubectl.log"
check "the claims go after the observability pods are gone" test "$(line_of '-n observability get pods')" -lt "$(line_of '-n observability delete persistentvolumeclaim')"
check "kubectl get pv is checked after the observability claims are deleted" test "$(line_of 'get pv')" -gt "$(line_of '-n observability delete persistentvolumeclaim')"
check "no call uses --force" test "$(grep -c -e '--force' "$state/kubectl.log")" = 0

new_cluster
touch "$state/obs-namespace" "$state/obs-persistent" "$state/stuck-obs-pods"
run_teardown --context test-cluster --region eu-north-1 --timeout 2
check "observability pods that never go away stop the script" test "$rc" -eq 1
check "the message names the pods" grep -q 'pod/kube-prometheus-stack-grafana-0' "$work/tdout"
check "and the finalizer the Prometheus Operator can set, and says the script leaves it alone" grep -q 'monitoring.coreos.com/status-cleanup.*This script does not remove it' "$work/tdout"
check "no finalizer is removed and nothing is patched" test "$(grep -c -e ' patch ' "$state/kubectl.log")" = 0
check "no claim is deleted after that, in observability or data" test "$(grep -c 'delete persistentvolumeclaim' "$state/kubectl.log")" = 0
check "and nothing in the data namespace is deleted" test "$(grep -c -e '-n data delete' "$state/kubectl.log")" = 0

new_cluster
touch "$state/obs-namespace" "$state/obs-persistent" "$state/mq-survives"
run_teardown --context test-cluster --region eu-north-1 --dry-run
check "a dry run with the persistent volumes exits 0" test "$rc" -eq 0
check "it deletes no claim" test "$(grep -c 'delete persistentvolumeclaim' "$state/kubectl.log")" = 0
check "it prints the claim deletions it would run" grep -q '+ kubectl --context test-cluster -n observability delete persistentvolumeclaim/kube-prometheus-stack-grafana --wait=true' "$work/tdout"

new_cluster
printf 'vol-0123456789abcdef0\n' > "$state/aws-volumes"
run_teardown --context test-cluster --region eu-north-1 --timeout 2
check "a leftover EBS volume fails the run" test "$rc" -eq 1
check "and the volume is named" grep -q 'vol-0123456789abcdef0' "$work/tdout"
check "the security group check does not run after that" test "$(grep -c 'describe-security-groups' "$state/aws.log")" = 0

new_cluster
printf 'vol-0123456789abcdef0\nvol-0123456789abcdef1\n' > "$state/aws-volumes"
run_teardown --context test-cluster --region eu-north-1 --timeout 2
check "two leftover volumes (one for each PostgreSQL instance) fail the run" test "$rc" -eq 1
check "and both are named" test "$(grep -c -e 'vol-0123456789abcdef0' -e 'vol-0123456789abcdef1' "$work/tdout")" -ge 1 -a "$(grep -c 'vol-0123456789abcdef1' "$work/tdout")" -ge 1

new_cluster
touch "$state/stuck-pg2-claim"
run_teardown --context test-cluster --region eu-north-1 --timeout 2
check "the claim of the replica that is not removed fails the run" test "$rc" -eq 1
check "and the claim is named" grep -q 'persistentvolumeclaim/platform-pg-2' "$work/tdout"
check "the AWS checks do not run after that" test ! -e "$state/aws.log"

new_cluster
printf 'arn:aws:elasticloadbalancing:eu-north-1:000000000000:loadbalancer/app/example/abc\n' > "$state/aws-load-balancers"
run_teardown --context test-cluster --region eu-north-1 --cluster-name platform --timeout 2
check "a leftover load balancer fails the run" test "$rc" -eq 1
check "--cluster-name narrows the load balancer query" grep -q 'Key=elbv2.k8s.aws/cluster,Values=platform' "$state/aws.log"

new_cluster
printf 'sg-0123456789abcdef0\n' > "$state/aws-security-groups"
run_teardown --context test-cluster --region eu-north-1 --timeout 2
check "a leftover security group fails the run" test "$rc" -eq 1

new_cluster
run_teardown --region eu-north-1
check "a missing --context is rejected with exit 2" test "$rc" -eq 2
check "and the message says so" grep -q -e '--context is required' "$work/tdout"
check "and kubectl is never called" test ! -e "$state/kubectl.log"

new_cluster
run_teardown --context no-such-context --region eu-north-1
check "an unknown context is rejected with exit 2" test "$rc" -eq 2
check "and nothing is changed" test "$(grep -c -e ' delete ' -e ' label ' "$state/kubectl.log")" = 0

new_cluster
touch "$state/no-secret"
run_teardown --context test-cluster --region eu-north-1
check "a cluster without the Argo CD cluster Secret is refused" test "$rc" -eq 1

new_cluster
run_teardown --context test-cluster
check "AWS checks without a region are rejected with exit 2" test "$rc" -eq 2

new_cluster
run_teardown --context test-cluster --skip-aws --timeout 5
check "--skip-aws stops after kubectl get pv and exits 0" test "$rc" -eq 0 -a ! -e "$state/aws.log"

new_cluster
touch "$state/mq-survives"
run_teardown --context test-cluster --region eu-north-1 --dry-run
check "a dry run exits 0" test "$rc" -eq 0
check "a dry run runs no label, delete or other change" test "$(grep -c -e ' delete ' -e ' label ' -e ' patch ' -e ' apply ' -e ' annotate ' "$state/kubectl.log")" = 0
check "a dry run makes no AWS call" test ! -e "$state/aws.log"
check "a dry run prints the commands it would run" grep -q '+ kubectl --context test-cluster -n argocd label secret cluster-in-cluster platform.example/apps- platform.example/data-' "$work/tdout"
check "and says nothing was changed" grep -q 'Nothing was changed' "$work/tdout"
check "a dry run with the operators gone says it would remove only the operator finalizer" test "$(grep -c 'dry run: the .* is not running; if .* stays stuck on the finalizer' "$work/tdout")" = 3

new_cluster
touch "$state/cnpg-operator-up" "$state/mq-operator-up" "$state/stuck-databases" "$state/stuck-mq"
run_teardown --context test-cluster --region eu-north-1 --dry-run
check "a dry run with the operators running exits 0 and changes nothing" test "$rc" -eq 0 -a "$(grep -c -e ' delete ' -e ' label ' -e ' patch ' "$state/kubectl.log")" = 0
check "and says it would only wait" test "$(grep -c 'dry run: the .* is running; would wait for' "$work/tdout")" = 3
check "the dry run prints the Database delete it would run" grep -q '+ kubectl --context test-cluster -n data delete database.postgresql.cnpg.io/platform-pg-orders --wait=false' "$work/tdout"

new_cluster
run_teardown --context test-cluster --region eu-north-1 --bogus
check "an unknown option is rejected with exit 2" test "$rc" -eq 2
check "the script never uses --force or runs version control" test "$(grep -Ec -e '--force|(^|[;&| ])git( |$)' "$teardown")" = 0

# Kyverno: its policies and webhook configurations go before anything else is deleted, and only Kyverno's.
new_cluster
printf '%s\n' clusterpolicies.kyverno.io policies.kyverno.io validatingpolicies.policies.kyverno.io imagevalidatingpolicies.policies.kyverno.io >> "$state/crds"
touch "$state/kyverno-policies" "$state/kyverno-webhooks"
run_teardown --context test-cluster --region eu-north-1 --timeout 5
check "with Kyverno policies and webhooks the run exits 0" test "$rc" -eq 0
check "the steps are numbered 1 to 16" grep -q -e '^\[1/16\]' -e '^\[16/16\]' "$work/tdout"
check "the step for Kyverno is the third" grep -q '^\[3/16\] Delete the Kyverno policies and webhook configurations' "$work/tdout"
check "the cluster Secret label of the policy engine is removed with the others" grep -q 'platform.example/observability- platform.example/policy- platform.example/external-secrets- platform.example/progressive-delivery- platform.example/remediation-$' "$state/kubectl.log"
check "every kind of Kyverno policy is deleted: ClusterPolicy, Policy, ValidatingPolicy and ImageValidatingPolicy" test "$(grep -c -e 'delete clusterpolicies.kyverno.io --all --wait=true' -e 'delete policies.kyverno.io --all -A --wait=true' -e 'delete validatingpolicies.policies.kyverno.io --all --wait=true' -e 'delete imagevalidatingpolicies.policies.kyverno.io --all --wait=true' "$state/kubectl.log")" = 4
check "the two Kyverno webhook configurations are deleted by name" test "$(grep -c -e 'delete validatingwebhookconfiguration.admissionregistration.k8s.io/kyverno-resource-validating-webhook-cfg ' -e 'delete mutatingwebhookconfiguration.admissionregistration.k8s.io/kyverno-policy-mutating-webhook-cfg ' "$state/kubectl.log")" = 2
check "no other webhook configuration is deleted" test "$(grep ' delete ' "$state/kubectl.log" | grep -c -e 'cert-manager-webhook' -e 'aws-load-balancer-webhook')" = 0
check "the policies go before the webhook configurations" test "$(line_of 'delete policies.kyverno.io')" -lt "$(line_of 'delete validatingwebhookconfiguration')"
check "Kyverno is dealt with after the labels and before the shop, data and observability namespaces are read" test "$(line_of 'label secret')" -lt "$(line_of 'delete clusterpolicies.kyverno.io')" -a "$(line_of 'delete mutatingwebhookconfiguration')" -lt "$(line_of '-n shop get deployments,statefulsets,jobs')"
check "the output waits for the webhook configurations to be gone" grep -q 'ok: no webhook configuration whose name starts with kyverno remains' "$work/tdout"
check "the Applications of the policy engine and of the External Secrets Operator are waited for" grep -q 'no apps-\*, data-\*, observability-\*, policy-\*, eso-\* or delivery-\* Application remains' "$work/tdout"
run_teardown --context test-cluster --region eu-north-1 --timeout 5
check "a repeat run finds no Kyverno policy and no webhook configuration" grep -q 'no object of clusterpolicies.kyverno.io' "$work/tdout" -a "$rc" -eq 0
check "and says so for the webhook configurations" grep -q 'no webhook configuration whose name starts with kyverno' "$work/tdout"

# External Secrets: its objects and its two webhook configurations go after Kyverno's, and only those.
new_cluster
printf '%s\n' externalsecrets.external-secrets.io clusterexternalsecrets.external-secrets.io secretstores.external-secrets.io clustersecretstores.external-secrets.io >> "$state/crds"
touch "$state/eso-objects" "$state/eso-webhooks"
run_teardown --context test-cluster --region eu-north-1 --timeout 5
check "with External Secrets objects and webhooks the run exits 0" test "$rc" -eq 0
check "the step for External Secrets is the fourth, after Kyverno's" grep -q '^\[4/16\] Delete the External Secrets objects and webhook configurations' "$work/tdout"
check "the label of the operator is removed with the others, in the first step" grep -q 'label secret cluster-in-cluster .* platform.example/external-secrets- .*platform.example/remediation-$' "$state/kubectl.log"
check "every kind is deleted: ExternalSecret and SecretStore in every namespace, ClusterExternalSecret and ClusterSecretStore" test "$(grep -c -e 'delete externalsecrets.external-secrets.io --all -A --wait=true' -e 'delete secretstores.external-secrets.io --all -A --wait=true' -e 'delete clusterexternalsecrets.external-secrets.io --all --wait=true' -e 'delete clustersecretstores.external-secrets.io --all --wait=true' "$state/kubectl.log")" = 4
check "the ExternalSecrets go before the stores" test "$(line_of 'delete externalsecrets.external-secrets.io')" -lt "$(line_of 'delete clustersecretstores.external-secrets.io')" -a "$(line_of 'delete externalsecrets.external-secrets.io')" -lt "$(line_of 'delete secretstores.external-secrets.io')"
check "the two webhook configurations are deleted by name" test "$(grep -c -e 'delete validatingwebhookconfiguration.admissionregistration.k8s.io/secretstore-validate ' -e 'delete validatingwebhookconfiguration.admissionregistration.k8s.io/externalsecret-validate ' "$state/kubectl.log")" = 2
check "no other webhook configuration is deleted by that step" test "$(grep ' delete ' "$state/kubectl.log" | grep -c 'cert-manager-webhook')" = 0
check "the objects go before the webhook configurations" test "$(line_of 'delete clustersecretstores.external-secrets.io')" -lt "$(line_of 'delete validatingwebhookconfiguration.admissionregistration.k8s.io/secretstore-validate')"
check "and everything goes before the shop namespace is waited for" test "$(line_of 'delete validatingwebhookconfiguration.admissionregistration.k8s.io/externalsecret-validate')" -lt "$(line_of '-n shop get deployments,statefulsets,jobs')"
new_cluster
run_teardown --context test-cluster --region eu-north-1 --timeout 5
check "without the CRDs the step finds nothing to delete and the run exits 0" test "$rc" -eq 0 && grep -q 'the externalsecrets.external-secrets.io CRD is not installed: nothing to delete' "$work/tdout"
new_cluster
printf '%s\n' externalsecrets.external-secrets.io clusterexternalsecrets.external-secrets.io secretstores.external-secrets.io clustersecretstores.external-secrets.io >> "$state/crds"
touch "$state/eso-webhooks" "$state/stuck-eso-webhooks"
run_teardown --context test-cluster --region eu-north-1 --timeout 2
check "a webhook configuration that is not removed fails the run" test "$rc" -eq 1
check "and the one that is left is named" grep -q 'secretstore-validate' "$work/tdout"
check "nothing after that step runs" test "$(grep -c -e 'persistentvolumeclaim' -e 'delete statefulset' "$state/kubectl.log")" = 0 -a ! -e "$state/aws.log"
new_cluster
run_teardown --context test-cluster --region eu-north-1 --dry-run --skip-aws
check "a dry run with --skip-aws numbers the steps 1 to 13 and names the External Secrets step" grep -q '^\[4/13\] Delete the External Secrets objects' "$work/tdout"

new_cluster
run_teardown --context test-cluster --region eu-north-1 --timeout 5
check "without Kyverno the run exits 0 and says the CRDs are not installed" test "$rc" -eq 0 -a "$(grep -c 'kyverno.io CRD is not installed: nothing to delete' "$work/tdout")" = 4
check "and no webhook configuration is deleted" test "$(grep -c 'delete validatingwebhookconfiguration' "$state/kubectl.log")" = 0

new_cluster
touch "$state/kyverno-webhooks" "$state/stuck-kyverno-webhooks"
run_teardown --context test-cluster --region eu-north-1 --timeout 2
check "a Kyverno webhook configuration that does not go makes the run stop with exit 1" test "$rc" -eq 1
check "and the message names it" grep -q 'kyverno-resource-validating-webhook-cfg' "$work/tdout"
check "nothing after that step runs" test "$(grep -c -e 'delete cluster.postgresql' -e 'get pv' "$state/kubectl.log")" = 0

new_cluster
printf '%s\n' clusterpolicies.kyverno.io policies.kyverno.io validatingpolicies.policies.kyverno.io imagevalidatingpolicies.policies.kyverno.io >> "$state/crds"
touch "$state/kyverno-policies" "$state/kyverno-webhooks"
run_teardown --context test-cluster --region eu-north-1 --timeout 5 --dry-run
check "a dry run with Kyverno exits 0 and deletes nothing" test "$rc" -eq 0 -a "$(grep -c ' delete ' "$state/kubectl.log")" = 0
check "it prints the Kyverno deletions it would run" grep -q '+ kubectl --context test-cluster delete validatingwebhookconfiguration.admissionregistration.k8s.io/kyverno-resource-validating-webhook-cfg --wait=true' "$work/tdout"
check "and the policy deletions" grep -q '+ kubectl --context test-cluster delete clusterpolicies.kyverno.io --all --wait=true' "$work/tdout"
check "and that it would wait for the webhook configurations" grep -q 'dry run: would wait until no webhook configuration whose name starts with kyverno remains' "$work/tdout"

echo "teardown-prep.sh: the chaos load helper, chaos leftovers and paused Applications"

new_cluster
run_teardown --context test-cluster --region eu-north-1 --timeout 5
check "a clean cluster: no chaos warning" test "$(grep -c 'earlier chaos run left something' "$work/tdout")" = 0
check "a clean cluster: no Application is annotated, because none carries the annotation" test "$(grep -c ' annotate ' "$state/kubectl.log")" = 0
check "the pod and the policy of the load helper are deleted by label in shop before the wait for the namespace" test "$(line_of 'delete pod -l chaos.platform.example/managed-by=chaos-load')" -lt "$(line_of 'delete networkpolicy -l chaos.platform.example/managed-by=chaos-load')" -a "$(line_of 'delete networkpolicy -l chaos.platform.example/managed-by=chaos-load')" -lt "$(line_of '-n shop get deployments,statefulsets,jobs')"
check "they are the only deletions by label" test "$(grep ' delete ' "$state/kubectl.log" | grep -c ' -l ')" = 2
check "the step count is still 16" grep -q '^\[16/16\]' "$work/tdout"

new_cluster
touch "$state/chaos-load"
run_teardown --context test-cluster --region eu-north-1 --timeout 5
check "a load pod in shop does not block the teardown: it exits 0" test "$rc" -eq 0
check "the shop namespace wait passes after the pod is deleted" grep -q 'ok: the shop namespace has no workloads' "$work/tdout"

new_cluster
touch "$state/chaos-load" "$state/stuck-shop"
run_teardown --context test-cluster --region eu-north-1 --timeout 2
check "a load pod is not the only thing that can keep the shop namespace full: other workloads still time the wait out" test "$rc" -eq 1
check "and the load helper's objects were deleted first anyway" test "$(line_of 'delete pod -l chaos.platform.example/managed-by=chaos-load')" -lt "$(line_of '-n shop get deployments,statefulsets,jobs')"

new_cluster
touch "$state/chaos-leftovers" "$state/chaos-leftovers-kyverno" "$state/chaos-node"
run_teardown --context test-cluster --region eu-north-1 --timeout 5
check "chaos leftovers: the script still exits 0, because the warning does not fail it" test "$rc" -eq 0
check "the warning says what was found, by label, in each namespace and on the node" test "$(grep -c -e 'warning: an earlier chaos run left something behind (label chaos.platform.example/managed-by=chaos-run)' -e 'shop: networkpolicy.networking.k8s.io/chaos-deny-' -e 'kyverno: deployment.apps/kyverno-admission-controller' -e 'node/ip-10-0-1-10' "$work/tdout")" = 4
check "and names the command, with the namespaces" grep -q 'Run: scripts/chaos-run.sh --cleanup --namespace shop --namespace kyverno --execute' "$work/tdout"
check "the warning comes before step 1" test "$(out_line 'earlier chaos run left something')" -lt "$(out_line '^\[1/16\]')"
check "nothing it found is deleted, patched, scaled or uncordoned by the teardown" test "$(grep -e ' delete ' -e ' patch ' -e ' scale ' -e uncordon "$state/kubectl.log" | grep -c -e 'chaos-deny' -e 'kyverno-admission' -e 'ip-10-0-1-10')" = 0

new_cluster
printf '%s\n' data-valkey-in-cluster eso-operator-in-cluster > "$state/skip-annotated"
run_teardown --context test-cluster --region eu-north-1 --timeout 5
check "paused Applications: the teardown exits 0, which it could not if the controller ignored them (the fake keeps them until the annotation is gone)" test "$rc" -eq 0
check "the warning says why, and names the annotation" grep -q 'left Applications paused with the annotation argocd.argoproj.io/skip-reconcile' "$work/tdout"
check "the annotation is removed from each of the two Applications, by name" test "$(grep -c -e '-n argocd annotate application.argoproj.io/data-valkey-in-cluster argocd.argoproj.io/skip-reconcile-$' -e '-n argocd annotate application.argoproj.io/eso-operator-in-cluster argocd.argoproj.io/skip-reconcile-$' "$state/kubectl.log")" = 2
check "and from no other: the Application without the annotation is left alone" test "$(grep -c ' annotate ' "$state/kubectl.log")" = 2
check "the annotations are removed before the wait for the Applications" test "$(line_of ' annotate ')" -lt "$(line_of 'get applications.argoproj.io -o name')"

new_cluster
printf '%s\n' data-valkey-in-cluster > "$state/skip-annotated"
touch "$state/chaos-load" "$state/chaos-leftovers"
run_teardown --context test-cluster --region eu-north-1 --timeout 5 --dry-run
check "a dry run exits 0" test "$rc" -eq 0
check "it prints the annotation removal, and does not run it" grep -q -A1 '^  + kubectl --context test-cluster -n argocd annotate application.argoproj.io/data-valkey-in-cluster argocd.argoproj.io/skip-reconcile-$' "$work/tdout"
check "it prints the deletion of the load helper's pod and policy, and does not run them" test "$(grep -c -e '^  + kubectl --context test-cluster -n shop delete pod -l chaos.platform.example/managed-by=chaos-load --wait=false$' -e '^  + kubectl --context test-cluster -n shop delete networkpolicy -l chaos.platform.example/managed-by=chaos-load$' "$work/tdout")" = 2
check "it still warns about the chaos leftovers" grep -q 'earlier chaos run left something behind' "$work/tdout"
check "and nothing was annotated or deleted" test "$(grep -c -e ' annotate ' -e ' delete ' -e ' label ' "$state/kubectl.log")" = 0

echo "teardown-argocd.sh"

teardown_argocd="./scripts/teardown-argocd.sh"

# new_argo_cluster: a cluster as teardown-prep.sh leaves it, with Argo CD still installed: no volumes or claims,
# the namespaces data, shop, observability and argocd, the storage class, and a running application controller.
# Tests add stuck-argo-apps, stuck-projects and the like to change that.
new_argo_cluster() {
  new_cluster
  printf '%s\n' applications.argoproj.io applicationsets.argoproj.io appprojects.argoproj.io >> "$state/crds"
  touch "$state/argocd-script" "$state/ns-data" "$state/ns-shop" "$state/ns-argocd" "$state/obs-namespace" \
    "$state/storageclass" "$state/argo-controller-up" "$state/pvc-deleted" "$state/obs-pvc-deleted"
}

# run_argocd ARGS...: run the script with the fakes first on PATH; output in $work/tdout, status in $rc.
run_argocd() {
  rc=0
  PATH="$fakes:$PATH" FAKE_STATE="$state" TEARDOWN_POLL_SECONDS=1 "$teardown_argocd" "$@" > "$work/tdout" 2>&1 || rc=$?
}

out_line() { grep -n -m1 -e "$1" "$work/tdout" | cut -d: -f1; }

# The only patch the script may send: the finalizer tested and removed at position 0, on one of seven objects.
argo_patch_re='-n argocd patch (application|appproject)\.argoproj\.io/(platform-root|argocd|platform-addons|platform-apps|platform-data|platform-observability|platform-system) --type=json -p \[\{"op":"test","path":"/metadata/finalizers/0","value":"resources-finalizer\.argocd\.argoproj\.io"\},\{"op":"remove","path":"/metadata/finalizers/0"\}\]$'

new_argo_cluster
run_argocd --context test-cluster --timeout 5
check "the normal path exits 0" test "$rc" -eq 0
check "the steps are numbered 1 to 11" grep -q -e '^\[1/11\]' -e '^\[11/11\]' "$work/tdout"
check "the volume check comes first, before anything is deleted" test "$(line_of 'get pv')" -lt "$(line_of ' delete ')"
check "the namespaces data, shop and observability are deleted without waiting in the command" test "$(grep -c -e 'delete namespace data --wait=false' -e 'delete namespace shop --wait=false' -e 'delete namespace observability --wait=false' "$state/kubectl.log")" = 3
check "the storage class is deleted after the namespaces" test "$(line_of 'delete namespace observability')" -lt "$(line_of 'delete storageclass platform-data')"
check "platform-root is deleted after the storage class" test "$(line_of 'delete storageclass platform-data')" -lt "$(line_of 'delete application.argoproj.io/platform-root')"
check "the ApplicationSets are deleted after platform-root, each by name" test "$(line_of 'delete application.argoproj.io/platform-root')" -lt "$(line_of 'delete applicationset.argoproj.io/apps')" -a "$(grep -c 'delete applicationset.argoproj.io/' "$state/kubectl.log")" = 2
check "helm uninstalls the release argocd once, with the context" test "$(cat "$state/helm.log")" = "--kube-context test-cluster uninstall argocd -n argocd"
check "helm runs after the Applications are gone" test "$(out_line 'ok: no Application remains')" -lt "$(out_line '+ helm ')"
check "the argocd namespace is deleted after helm, last" test "$(out_line '+ helm ')" -lt "$(out_line 'delete namespace argocd')" -a "$(line_of 'delete namespace argocd')" = "$(grep -n ' delete ' "$state/kubectl.log" | tail -n 1 | cut -d: -f1)"
check "with the controller running no finalizer is patched" test "$(grep -c ' patch ' "$state/kubectl.log")" = 0
check "the CRDs are not deleted" test "$(grep -c 'delete crd' "$state/kubectl.log")" = 0
check "waiting is bounded: every wait line shows its limit" test "$(grep 'waiting (' "$work/tdout" | grep -vc 's of 5s)')" = 0
check "the commands are echoed with a plus sign" grep -q '^  + kubectl --context test-cluster delete namespace data --wait=false$' "$work/tdout"
check "no Application carries the skip-reconcile annotation: the output says so and nothing is annotated" test "$(grep -c 'no Application carries the annotation argocd.argoproj.io/skip-reconcile' "$work/tdout")" = 1 -a "$(grep -c ' annotate ' "$state/kubectl.log")" = 0
check "the output ends with the next step" grep -q 'Next: terraform destroy' "$work/tdout"
check "no call uses --force or a grace period" test "$(cat "$state/kubectl.log" "$state/helm.log" | grep -c -e '--force' -e 'grace-period')" = 0

# Run it again on the finished cluster: everything is skipped, helm reports no release, and that is fine.
deletes_before="$(grep -c ' delete ' "$state/kubectl.log")"
run_argocd --context test-cluster --timeout 5
check "a repeat run exits 0" test "$rc" -eq 0
check "a repeat run deletes nothing more" test "$(grep -c ' delete ' "$state/kubectl.log")" = "$deletes_before"
check "a repeat run skips what is gone" grep -q 'no data namespace: nothing to delete' "$work/tdout"
check "a repeat run finds no storage class" grep -q 'no storage class platform-data: nothing to delete' "$work/tdout"
check "a repeat run tolerates the missing release" grep -q 'the release argocd is not installed: nothing to uninstall' "$work/tdout"

# Argo CD removed itself: no controller, and the Applications and AppProjects are stuck on its finalizer.

new_argo_cluster
printf '%s\n' data-valkey-in-cluster > "$state/skip-annotated"
run_argocd --context test-cluster --timeout 5
check "a paused Application: the script exits 0" test "$rc" -eq 0
check "the annotation is removed from it, by name" test "$(grep -c -e '-n argocd annotate application.argoproj.io/data-valkey-in-cluster argocd.argoproj.io/skip-reconcile-$' "$state/kubectl.log")" = 1
check "and only from it" test "$(grep -c ' annotate ' "$state/kubectl.log")" = 1
check "the annotation is removed before platform-root is deleted" test "$(line_of ' annotate ')" -lt "$(line_of 'delete application.argoproj.io/platform-root')"
check "the output says why" grep -q 'carry argocd.argoproj.io/skip-reconcile; the controller would not process their deletion until it is gone' "$work/tdout"
check "the step count is still 11" grep -q '^\[11/11\]' "$work/tdout"

new_argo_cluster
printf '%s\n' data-valkey-in-cluster eso-operator-in-cluster > "$state/skip-annotated"
run_argocd --context test-cluster --timeout 5 --dry-run
check "a dry run with paused Applications exits 0" test "$rc" -eq 0
check "it prints the removal for each, and does not run it" test "$(grep -c -e '^  + kubectl --context test-cluster -n argocd annotate application.argoproj.io/data-valkey-in-cluster argocd.argoproj.io/skip-reconcile-$' -e '^  + kubectl --context test-cluster -n argocd annotate application.argoproj.io/eso-operator-in-cluster argocd.argoproj.io/skip-reconcile-$' "$work/tdout")" = 2 -a "$(grep -c -e ' annotate ' -e ' delete ' "$state/kubectl.log")" = 0

new_argo_cluster
rm "$state/argo-controller-up"
touch "$state/stuck-argo-apps" "$state/stuck-projects"
run_argocd --context test-cluster --timeout 5
check "with the controller gone and the finalizers stuck the run exits 0" test "$rc" -eq 0
check "seven finalizers are removed: two Applications and five AppProjects" test "$(grep -c ' patch ' "$state/kubectl.log")" = 7
check "every patch is the guarded one: test the finalizer at its position, then remove it" test "$(grep ' patch ' "$state/kubectl.log" | grep -cvE -e "$argo_patch_re")" = 0
check "the Applications patched are platform-root and argocd, once each" test "$(grep -c -e 'patch application.argoproj.io/platform-root ' -e 'patch application.argoproj.io/argocd ' "$state/kubectl.log")" = 2
check "all five AppProjects are patched" test "$(grep -c 'patch appproject.argoproj.io/platform-' "$state/kubectl.log")" = 5
check "nothing else is patched, annotated, edited or replaced" test "$(grep -c -e ' annotate ' -e ' edit ' -e ' replace ' -e ' apply ' -e ' label ' "$state/kubectl.log")" = 0
check "the output says why the Application finalizer is removed" grep -q 'the Argo CD application controller is not running, so nothing is left to run the finalizer resources-finalizer.argocd.argoproj.io on application.argoproj.io/argocd' "$work/tdout"
check "and says only that finalizer is removed" grep -q 'Removing that finalizer from application.argoproj.io/argocd only; no other finalizer or object is changed' "$work/tdout"
check "the Application finalizers go before helm uninstall" test "$(out_line 'Removing that finalizer from application.argoproj.io/argocd')" -lt "$(out_line '+ helm ')"
check "the AppProject finalizers go after helm uninstall and before the namespace is deleted" test "$(out_line '+ helm ')" -lt "$(out_line 'Removing that finalizer from appproject.argoproj.io/platform-addons')" -a "$(out_line 'Removing that finalizer from appproject.argoproj.io/platform-system')" -lt "$(out_line 'delete namespace argocd')"
check "the namespace is deleted last" test "$(line_of 'patch appproject.argoproj.io/platform-system')" -lt "$(line_of 'delete namespace argocd')"
check "no call uses --force or a grace period" test "$(cat "$state/kubectl.log" | grep -c -e '--force' -e 'grace-period')" = 0

# Only Applications that are being deleted are patched, and only the Argo CD finalizer is removed from them.
new_argo_cluster
rm "$state/argo-controller-up"
touch "$state/undeleted-argo-app"
run_argocd --context test-cluster --timeout 2
check "an Application that is not being deleted stops the script with exit 1" test "$rc" -eq 1
check "it is not patched" test "$(grep -c ' patch ' "$state/kubectl.log")" = 0
check "the message says it is not being deleted" grep -q 'application.argoproj.io/unmanaged' "$work/tdout"
check "helm is not run after that" test ! -e "$state/helm.log"

new_argo_cluster
rm "$state/argo-controller-up"
touch "$state/stuck-argo-apps" "$state/odd-finalizer-argo"
run_argocd --context test-cluster --timeout 2
check "an Application with another finalizer too has only the Argo CD one removed" test "$(grep -c ' patch ' "$state/kubectl.log")" = 2
check "the Argo CD finalizer is found at its position, after the other one" grep -q 'patch application.argoproj.io/argocd --type=json -p \[{"op":"test","path":"/metadata/finalizers/1","value":"resources-finalizer.argocd.argoproj.io"},{"op":"remove","path":"/metadata/finalizers/1"}\]' "$state/kubectl.log"
check "the run then stops with exit 1" test "$rc" -eq 1
check "and names the finalizer it left" grep -q 'Finalizers: example.com/keep' "$work/tdout"
check "helm is not run after that" test ! -e "$state/helm.log"

new_argo_cluster
rm "$state/argo-controller-up"
touch "$state/stuck-projects" "$state/odd-finalizer-projects"
run_argocd --context test-cluster --timeout 2
check "AppProjects with another finalizer too have only the Argo CD one removed" test "$(grep -c 'patch appproject' "$state/kubectl.log")" = 5
check "each AppProject patch is at the position of the Argo CD finalizer" test "$(grep -c 'patch appproject.*"path":"/metadata/finalizers/1","value":"resources-finalizer.argocd.argoproj.io"' "$state/kubectl.log")" = 5
check "the namespace stays and the run stops with exit 1" test "$rc" -eq 1
check "and the message names the namespace" grep -q 'namespace/argocd' "$work/tdout"

# The controller is still running: wait, never patch.
new_argo_cluster
touch "$state/stuck-argo-apps" "$state/stuck-projects"
run_argocd --context test-cluster --timeout 2
check "with the controller running and an Application stuck the script times out with exit 1" test "$rc" -eq 1
check "no finalizer is patched" test "$(grep -c ' patch ' "$state/kubectl.log")" = 0
check "the message names the Application and says the controller is running" grep -q 'The Argo CD application controller is running' "$work/tdout"
check "the timeout message says what it waited for" grep -q 'timed out after 2s waiting until no Application remains in the argocd namespace' "$work/tdout"
check "helm is not run and the argocd namespace is not deleted" test ! -e "$state/helm.log" -a "$(grep -c 'delete namespace argocd' "$state/kubectl.log")" = 0

new_argo_cluster
touch "$state/stuck-argo-apps" "$state/operator-api-error"
run_argocd --context test-cluster --timeout 2
check "a controller lookup that fails stops the script and patches nothing" test "$rc" -eq 1 -a "$(grep -c ' patch ' "$state/kubectl.log")" = 0
check "and the message says the lookup failed" grep -q 'could not check whether the Argo CD application controller is running' "$work/tdout"

# Volumes or claims that are still there: refuse before changing anything.
new_argo_cluster
touch "$state/stuck-pv"
run_argocd --context test-cluster --timeout 2
check "a persistent volume that is still there makes the script refuse with exit 1" test "$rc" -eq 1
check "the message names the volume and says to run teardown-prep.sh first" grep -q 'persistent volume: persistentvolume/pvc-0123' "$work/tdout"
check "and points at the other script" grep -q 'Run scripts/teardown-prep.sh --context test-cluster first' "$work/tdout"
check "nothing is deleted, patched or uninstalled" test "$(grep -c -e ' delete ' -e ' patch ' -e ' label ' "$state/kubectl.log")" = 0 -a ! -e "$state/helm.log"

new_argo_cluster
rm "$state/pvc-deleted"
touch "$state/no-pv"
run_argocd --context test-cluster --timeout 2
check "a claim in the data namespace makes the script refuse with exit 1" test "$rc" -eq 1
check "the message names the claim" grep -q 'claim in the data namespace: persistentvolumeclaim/platform-valkey' "$work/tdout"
check "nothing is deleted after the refusal" test "$(grep -c -e ' delete ' -e ' patch ' "$state/kubectl.log")" = 0

new_argo_cluster
rm "$state/pvc-deleted"
run_argocd --context test-cluster --timeout 2
check "a volume and a claim together are both named" test "$rc" -eq 1 -a "$(grep -c -e 'persistent volume: ' -e 'claim in the data namespace: ' "$work/tdout")" -ge 2
check "a refusal also applies to a dry run" test "$(PATH="$fakes:$PATH" FAKE_STATE="$state" "$teardown_argocd" --context test-cluster --dry-run > /dev/null 2>&1; echo $?)" = 1

# Kyverno policies or webhook configurations that are left: refuse before changing anything.
new_argo_cluster
printf '%s\n' clusterpolicies.kyverno.io policies.kyverno.io validatingpolicies.policies.kyverno.io imagevalidatingpolicies.policies.kyverno.io >> "$state/crds"
touch "$state/kyverno-policies"
run_argocd --context test-cluster --timeout 2
check "a Kyverno policy that is left makes the script refuse with exit 1" test "$rc" -eq 1
check "the message names it and says to run teardown-prep.sh first" grep -q 'left: clusterpolicy.kyverno.io/disallow-latest-tag' "$work/tdout"
check "a ValidatingPolicy and an ImageValidatingPolicy that are left are named too" test "$(grep -c -e 'left: validatingpolicy.policies.kyverno.io/require-image-digest' -e 'left: imagevalidatingpolicy.policies.kyverno.io/verify-image-signatures' "$work/tdout")" = 2
check "and points at the other script" grep -q 'Run scripts/teardown-prep.sh --context test-cluster first' "$work/tdout"
check "nothing is deleted, patched or uninstalled" test "$(grep -c -e ' delete ' -e ' patch ' -e ' label ' "$state/kubectl.log")" = 0 -a ! -e "$state/helm.log"

new_argo_cluster
touch "$state/kyverno-webhooks"
run_argocd --context test-cluster --timeout 2
check "a Kyverno webhook configuration that is left makes the script refuse with exit 1" test "$rc" -eq 1
check "both Kyverno webhook configurations are named, and no other" test "$(grep -c 'left: .*kyverno-' "$work/tdout")" = 2 -a "$(grep -c -e 'cert-manager-webhook' -e 'aws-load-balancer-webhook' "$work/tdout")" = 0
check "a refusal for Kyverno also applies to a dry run" test "$(PATH="$fakes:$PATH" FAKE_STATE="$state" "$teardown_argocd" --context test-cluster --dry-run > /dev/null 2>&1; echo $?)" = 1

new_argo_cluster
run_argocd --context test-cluster --timeout 5
check "without Kyverno the check passes and says so" grep -q 'ok: no Kyverno policy and no webhook configuration whose name starts with kyverno' "$work/tdout"
check "the Kyverno check is the second step, before anything is deleted" grep -q '^\[2/11\] Check that no Kyverno policy' "$work/tdout"

# External Secrets: the objects and the webhook configurations of the operator must be gone before Argo CD is removed.
new_argo_cluster
printf '%s\n' externalsecrets.external-secrets.io clusterexternalsecrets.external-secrets.io secretstores.external-secrets.io clustersecretstores.external-secrets.io >> "$state/crds"
touch "$state/eso-objects" "$state/eso-webhooks"
run_argocd --context test-cluster --timeout 5
check "External Secrets objects and webhook configurations that are left make the script refuse with exit 1" test "$rc" -eq 1
check "the objects are named" test "$(grep -c -e 'left: externalsecret.external-secrets.io/orders-db' -e 'left: clustersecretstore.external-secrets.io/aws-parameter-store' "$work/tdout")" = 2
check "and both webhook configurations, and no other" test "$(grep -c -e 'left: .*secretstore-validate' -e 'left: .*externalsecret-validate' "$work/tdout")" = 2 -a "$(grep -c 'left: .*cert-manager-webhook' "$work/tdout")" = 0
check "nothing is deleted after the refusal" test "$(grep -c -e ' delete ' -e ' patch ' "$state/kubectl.log")" = 0 -a ! -e "$state/helm.log"
check "a refusal for External Secrets also applies to a dry run" test "$(PATH="$fakes:$PATH" FAKE_STATE="$state" "$teardown_argocd" --context test-cluster --dry-run > /dev/null 2>&1; echo $?)" = 1
new_argo_cluster
run_argocd --context test-cluster --timeout 5
check "without External Secrets the check passes and says so" grep -q 'ok: no External Secrets object and no webhook configuration of the External Secrets Operator' "$work/tdout"
check "the External Secrets check is the third step, before anything is deleted" grep -q '^\[3/11\] Check that no External Secrets object' "$work/tdout"

# Helm.
new_argo_cluster
touch "$state/helm-not-found"
run_argocd --context test-cluster --timeout 5
check "a release that is not found is fine" test "$rc" -eq 0
check "and the output says so" grep -q 'the release argocd is not installed: nothing to uninstall' "$work/tdout"
check "the remaining steps still run" grep -q 'delete namespace argocd' "$state/kubectl.log"

new_argo_cluster
touch "$state/helm-fails"
run_argocd --context test-cluster --timeout 5
check "any other helm failure stops the script with exit 1" test "$rc" -eq 1
check "and the argocd namespace is not deleted" test "$(grep -c 'delete namespace argocd' "$state/kubectl.log")" = 0

# Namespaces.
new_argo_cluster
touch "$state/stuck-ns-data"
run_argocd --context test-cluster --timeout 2
check "a namespace that never goes away stops the script with exit 1" test "$rc" -eq 1
check "the timeout message names the namespace" grep -q 'namespace/data' "$work/tdout"
check "nothing after that step is run" test "$(grep -c -e 'delete storageclass' -e 'delete application' "$state/kubectl.log")" = 0

new_argo_cluster
rm "$state/ns-data" "$state/ns-shop" "$state/obs-namespace" "$state/storageclass"
run_argocd --context test-cluster --timeout 5
check "namespaces and a storage class that are already gone are skipped" test "$rc" -eq 0
check "and are not deleted" test "$(grep -c -e 'delete namespace data' -e 'delete namespace shop' -e 'delete namespace observability' -e 'delete storageclass' "$state/kubectl.log")" = 0
check "and the skip is one short line each" test "$(grep -c -e 'no data namespace: nothing to delete' -e 'no shop namespace: nothing to delete' -e 'no observability namespace: nothing to delete' "$work/tdout")" = 3

# Dry run.
new_argo_cluster
rm "$state/argo-controller-up"
touch "$state/stuck-argo-apps" "$state/stuck-projects"
run_argocd --context test-cluster --dry-run
check "a dry run exits 0" test "$rc" -eq 0
check "a dry run runs no delete, patch or other change" test "$(grep -c -e ' delete ' -e ' patch ' -e ' label ' -e ' apply ' -e ' annotate ' "$state/kubectl.log")" = 0
check "a dry run does not call helm" test ! -e "$state/helm.log"
check "a dry run prints the commands it would run" grep -q '^  + kubectl --context test-cluster delete namespace data --wait=false$' "$work/tdout"
check "including the helm uninstall" grep -q '^  + helm --kube-context test-cluster uninstall argocd -n argocd$' "$work/tdout"
check "and marks them as not executed" grep -q 'dry run: not executed' "$work/tdout"
check "a dry run does not wait" test "$(grep -c 'waiting (' "$work/tdout")" = 0
check "a dry run with the controller gone says it would remove only the Argo CD finalizer" grep -q 'dry run: the Argo CD application controller is not running; if an Application stays stuck on the finalizer resources-finalizer.argocd.argoproj.io, would remove that one finalizer' "$work/tdout"
check "and says nothing was changed" grep -q 'Nothing was changed' "$work/tdout"

new_argo_cluster
run_argocd --context test-cluster --dry-run
check "a dry run with the controller running says it would only wait" grep -q 'dry run: the Argo CD application controller is running; would wait' "$work/tdout"

# Arguments.
new_argo_cluster
run_argocd --timeout 5
check "a missing --context is rejected with exit 2" test "$rc" -eq 2
check "and the message says so" grep -q -e '--context is required' "$work/tdout"
check "and kubectl is never called" test ! -e "$state/kubectl.log"

new_argo_cluster
run_argocd --context
check "--context without a value is rejected with exit 2" test "$rc" -eq 2
check "and the message says so" grep -q -e '--context needs a value' "$work/tdout"

new_argo_cluster
run_argocd --context test-cluster --bogus
check "an unknown option is rejected with exit 2" test "$rc" -eq 2
check "and the message names it" grep -q 'unknown argument: --bogus' "$work/tdout"
check "and nothing is called" test ! -e "$state/kubectl.log"

new_argo_cluster
run_argocd --context test-cluster --timeout soon
check "a timeout that is not a number is rejected with exit 2" test "$rc" -eq 2

new_argo_cluster
run_argocd --context no-such-context
check "an unknown context is rejected with exit 2" test "$rc" -eq 2
check "and nothing is changed" test "$(grep -c -e ' delete ' -e ' patch ' "$state/kubectl.log")" = 0

new_argo_cluster
run_argocd --help
check "--help prints the usage and exits 0" test "$rc" -eq 0 -a "$(grep -c 'teardown-argocd.sh --context CONTEXT' "$work/tdout")" = 1
check "the script never uses --force or runs version control" test "$(grep -Ec -e '--force|(^|[;&| ])git( |$)' "$teardown_argocd")" = 0
check "teardown-prep.sh ends by pointing at teardown-argocd.sh" grep -q 'scripts/teardown-argocd.sh --context' "$teardown"

echo "check-trivyignore.sh"

ignore="./scripts/check-trivyignore.sh"
# trivyignore TODAY FILE: run the check with a fixed date; output in $work/igout, status in $rc.
trivyignore() {
  rc=0
  TRIVYIGNORE_TODAY="$1" "$ignore" "$2" > "$work/igout" 2>&1 || rc=$?
}

printf '# nothing accepted\n' > "$work/ignore-empty"
trivyignore 2026-10-30 "$work/ignore-empty"
check "an ignore file without entries passes" test "$rc" -eq 0

printf '# reason: the library is only used by a build tool, never at runtime\nCVE-2026-1111 exp:2026-12-31\n' > "$work/ignore-ok"
trivyignore 2026-10-30 "$work/ignore-ok"
check "an entry with a reason and a future expiry passes" test "$rc" -eq 0
check "and the output counts the entry" grep -q 'ok (1 entry)' "$work/igout"

printf 'CVE-2026-1111 exp:2026-12-31\n' > "$work/ignore-noreason"
trivyignore 2026-10-30 "$work/ignore-noreason"
check "an entry without a reason fails" test "$rc" -eq 1
check "and the message names the entry and the missing reason" grep -q 'CVE-2026-1111 has no reason' "$work/igout"

printf '# reason: see the issue tracker\n\nCVE-2026-1111 exp:2026-12-31\n' > "$work/ignore-gap"
trivyignore 2026-10-30 "$work/ignore-gap"
check "a reason separated from its entry by a blank line does not count" test "$rc" -eq 1

printf '# reason: ok\nCVE-2026-1111 exp:2026-12-31\n' > "$work/ignore-short"
trivyignore 2026-10-30 "$work/ignore-short"
check "a reason shorter than ten characters fails" test "$rc" -eq 1

printf '# reason:\nCVE-2026-1111 exp:2026-12-31\n' > "$work/ignore-blank-reason"
trivyignore 2026-10-30 "$work/ignore-blank-reason"
check "an empty reason fails" test "$rc" -eq 1

printf '# an ordinary comment about the entry below\nCVE-2026-1111 exp:2026-12-31\n' > "$work/ignore-comment"
trivyignore 2026-10-30 "$work/ignore-comment"
check "an ordinary comment is not a reason" test "$rc" -eq 1

printf '# reason: the fix needs a major version upgrade, planned\nCVE-2026-1111\n' > "$work/ignore-noexp"
trivyignore 2026-10-30 "$work/ignore-noexp"
check "an entry without an expiry date fails" test "$rc" -eq 1
check "and the message asks for exp:YYYY-MM-DD" grep -q 'exactly one expiry, exp:YYYY-MM-DD' "$work/igout"

printf '# reason: the fix needs a major version upgrade, planned\nCVE-2026-1111 exp:2026-13-45\n' > "$work/ignore-baddate"
trivyignore 2026-10-30 "$work/ignore-baddate"
check "an expiry that is not a calendar date fails" test "$rc" -eq 1

trivyignore 2027-01-01 "$work/ignore-ok"
check "an entry whose expiry has passed fails" test "$rc" -eq 1
check "and the message says when it expired" grep -q 'expired on 2026-12-31' "$work/igout"
trivyignore 2026-12-31 "$work/ignore-ok"
check "an entry is still accepted on its expiry date" test "$rc" -eq 0

printf '# reason: the fix needs a major version upgrade, planned\nCVE-2026-1111 exp:2026-12-31 extra\n' > "$work/ignore-extra"
trivyignore 2026-10-30 "$work/ignore-extra"
check "extra text on an entry line fails" test "$rc" -eq 1

printf 'CVE-2026-1111 exp:2020-01-01\nCVE-2026-2222\n# reason: fine for now, reviewed monthly\nCVE-2026-3333 exp:2026-12-31\n' > "$work/ignore-many"
trivyignore 2026-10-30 "$work/ignore-many"
check "every problem is reported, not just the first" test "$(grep -c '^FAIL' "$work/igout")" = 4

check "the repository's .trivyignore passes the check" "$ignore" .trivyignore
rc=0
"$ignore" "$work/does-not-exist" > /dev/null 2>&1 || rc=$?
check "a missing file is rejected with exit 2" test "$rc" -eq 2
rc=0
"$ignore" --bogus > /dev/null 2>&1 || rc=$?
check "an unknown option is rejected with exit 2" test "$rc" -eq 2

echo "verify-image.sh"

verify="./scripts/verify-image.sh"
signer="https://github.com/Franklindot04/Multi-Cloud-SRE-Platform/.github/workflows/images.yml@refs/heads/main"
vd_gateway="sha256:$(printf '1%.0s' $(seq 64))"
vd_orders="sha256:$(printf '2%.0s' $(seq 64))"
vd_payments="sha256:$(printf '3%.0s' $(seq 64))"
vd_notifier="sha256:$(printf '4%.0s' $(seq 64))"
vd_other="sha256:$(printf '9%.0s' $(seq 64))"

cat > "$work/values.yaml" << VALUES
image:
  registry: ghcr.io/franklindot04
  tag: "0123456789abcdef0123456789abcdef01234567"
digests:
  gateway: "$vd_gateway"
  orders: "$vd_orders"
  payments: "$vd_payments"
  notifier: "$vd_notifier"
VALUES

# run_verify ARGS...: run with the fake cosign first on PATH and the test values file; output in $work/vout.
run_verify() {
  rc=0
  PATH="$fakes:$PATH" FAKE_STATE="$state" VALUES_FILE="$work/values.yaml" "$verify" "$@" > "$work/vout" 2>&1 || rc=$?
}

new_cluster
run_verify gateway
check "a verified image exits 0" test "$rc" -eq 0
check "and prints PASS for the signature" grep -q 'PASS  signature' "$work/vout"
check "and for the SBOM attestation" grep -q 'PASS  SBOM attestation (spdxjson)' "$work/vout"
check "and for the build provenance" grep -q 'PASS  build provenance (slsaprovenance1)' "$work/vout"
check "and for the image" grep -q '^PASS  gateway$' "$work/vout"
check "and says how many verified" grep -q '^PASS: 1 of 1 image(s) verified' "$work/vout"
check "the default digest comes from the values file" grep -q "ghcr.io/franklindot04/gateway@$vd_gateway" "$state/cosign.log"
check "three cosign calls are made: verify, then the two attestations" test "$(awk '{print $1}' "$state/cosign.log" | tr '\n' ' ')" = "verify verify-attestation verify-attestation "
check "the attestation types are spdxjson and slsaprovenance1" test "$(grep -c -e '--type spdxjson' -e '--type slsaprovenance1' "$state/cosign.log")" = 2
check "every call pins the exact signer identity" test "$(grep -c -e "--certificate-identity $signer " "$state/cosign.log")" = 3
check "every call pins the GitHub Actions issuer" test "$(grep -c -e '--certificate-oidc-issuer https://token.actions.githubusercontent.com ' "$state/cosign.log")" = 3
check "no call uses an identity pattern or skips a check" test "$(grep -c -e 'identity-regexp' -e 'issuer-regexp' -e 'insecure' -e 'private-infrastructure' "$state/cosign.log")" = 0
check "the script text does not weaken verification either" test "$(grep -c -e 'identity-regexp' -e 'issuer-regexp' -e 'insecure' -e 'private-infrastructure' -e 'skip' "$verify")" = 0
check "the image is always referenced by digest" test "$(grep -c '@sha256:' "$state/cosign.log")" = 3

new_cluster
run_verify orders "$vd_other"
check "a digest argument replaces the one in the values file" grep -q "ghcr.io/franklindot04/orders@$vd_other" "$state/cosign.log"
check "and the values file digest is not used" test "$(grep -c "$vd_orders" "$state/cosign.log")" = 0

new_cluster
run_verify all
check "all verifies the four images" test "$rc" -eq 0 -a "$(grep -c '^PASS  [a-z]*$' "$work/vout")" = 4
check "all makes twelve cosign calls" test "$(wc -l < "$state/cosign.log" | tr -d ' ')" = 12
check "all uses each image's digest from the values file" test "$(grep -c -e "orders@$vd_orders" -e "payments@$vd_payments" -e "notifier@$vd_notifier" -e "gateway@$vd_gateway" "$state/cosign.log")" = 12
check "all says 4 of 4" grep -q '^PASS: 4 of 4 image(s) verified' "$work/vout"
check "the remediation image, whose digest is not pinned yet, is named and not checked" grep -q "^remediation: no digest in $work/values.yaml yet; not checked" "$work/vout"

new_cluster
vd_remediation="sha256:$(printf '5%.0s' $(seq 64))"
cp "$work/values.yaml" "$work/values-four.yaml"
printf '  remediation: "%s"\n' "$vd_remediation" >> "$work/values.yaml"
run_verify all
check "once its digest is pinned, all verifies five images" test "$rc" -eq 0 -a "$(grep -c '^PASS  [a-z]*$' "$work/vout")" = 5
check "and uses the remediation digest" test "$(grep -c "remediation@$vd_remediation" "$state/cosign.log")" = 3
new_cluster
run_verify remediation
check "the remediation image can be verified on its own" test "$rc" -eq 0 -a "$(grep -c '^PASS  remediation$' "$work/vout")" = 1
cp "$work/values-four.yaml" "$work/values.yaml"
new_cluster
run_verify remediation
check "verifying the remediation image alone without a digest fails" test "$rc" -ne 0

new_cluster
touch "$state/no-signature"
run_verify gateway
check "a missing signature exits 1" test "$rc" -eq 1
check "and prints FAIL for the signature" grep -q 'FAIL  signature' "$work/vout"
check "and the other checks still run and pass or fail on their own" test "$(grep -c -e 'PASS  SBOM' -e 'PASS  build provenance' "$work/vout")" = 2
check "and the image is reported as failed" grep -q '^FAIL  gateway$' "$work/vout"
check "and the cosign error is shown" grep -q 'no signatures found' "$work/vout"
check "and the summary says FAIL" grep -q '^FAIL: 1 of 1 image(s) did not verify' "$work/vout"

new_cluster
touch "$state/no-sbom"
run_verify gateway
check "a missing SBOM attestation exits 1" test "$rc" -eq 1 -a "$(grep -c 'FAIL  SBOM attestation' "$work/vout")" = 1

new_cluster
touch "$state/no-provenance"
run_verify gateway
check "missing provenance exits 1" test "$rc" -eq 1 -a "$(grep -c 'FAIL  build provenance' "$work/vout")" = 1

new_cluster
printf 'https://github.com/Franklindot04/Multi-Cloud-SRE-Platform/.github/workflows/images.yml@refs/heads/feature\n' > "$state/signer"
run_verify gateway
check "an image signed from another branch fails all three checks" test "$rc" -eq 1 -a "$(grep -c '^  FAIL' "$work/vout")" = 3

new_cluster
printf 'https://github.com/someone-else/Multi-Cloud-SRE-Platform/.github/workflows/images.yml@refs/heads/main\n' > "$state/signer"
run_verify gateway
check "an image signed by another repository fails" test "$rc" -eq 1

new_cluster
printf 'https://example.com/issuer\n' > "$state/issuer"
run_verify gateway
check "an image from another OIDC issuer fails" test "$rc" -eq 1

new_cluster
printf '%s\n' "$vd_payments" > "$state/unsigned"
run_verify all
check "one unsigned image among four makes the run exit 1" test "$rc" -eq 1
check "and only that image is reported as failed" test "$(grep -c '^FAIL  [a-z]*$' "$work/vout")" = 1 -a "$(grep -c '^PASS  [a-z]*$' "$work/vout")" = 3
check "and the summary counts it" grep -q '^FAIL: 1 of 4 image(s) did not verify' "$work/vout"

new_cluster
rc=0
SIGNER_REPOSITORY=Other/fork PATH="$fakes:$PATH" FAKE_STATE="$state" VALUES_FILE="$work/values.yaml" "$verify" gateway > "$work/vout" 2>&1 || rc=$?
check "SIGNER_REPOSITORY changes the pinned identity" grep -q -e '--certificate-identity https://github.com/Other/fork/.github/workflows/images.yml@refs/heads/main ' "$state/cosign.log"
check "and an image signed by the default repository then fails" test "$rc" -eq 1

new_cluster
run_verify
check "no service is rejected with exit 2" test "$rc" -eq 2
check "and the message asks for a service" grep -q 'a service name is required' "$work/vout"
check "and cosign is never called" test ! -e "$state/cosign.log"
run_verify frontend
check "an unknown service is rejected with exit 2" test "$rc" -eq 2
run_verify gateway latest
check "a tag instead of a digest is rejected with exit 2" test "$rc" -eq 2
run_verify gateway "sha256:abc"
check "a short digest is rejected with exit 2" test "$rc" -eq 2
run_verify gateway "sha256:$(printf 'A%.0s' $(seq 64))"
check "an upper-case digest is rejected with exit 2" test "$rc" -eq 2
run_verify all "$vd_gateway"
check "a digest together with all is rejected with exit 2" test "$rc" -eq 2
run_verify gateway "$vd_gateway" extra
check "too many arguments are rejected with exit 2" test "$rc" -eq 2
run_verify --bogus gateway
check "an unknown option is rejected with exit 2" test "$rc" -eq 2
check "none of the rejected calls reached cosign" test ! -e "$state/cosign.log"

rc=0
printf 'digests: {}\n' > "$work/values-empty.yaml"
PATH="$fakes:$PATH" FAKE_STATE="$state" VALUES_FILE="$work/values-empty.yaml" "$verify" gateway > "$work/vout" 2>&1 || rc=$?
check "a service without a digest in the values file is rejected with exit 2" test "$rc" -eq 2
check "and the message says to pass one" grep -q 'pass one as the second argument' "$work/vout"

rc=0
PATH="/usr/bin:/bin" FAKE_STATE="$state" VALUES_FILE="$work/values.yaml" "$verify" gateway > "$work/vout" 2>&1 || rc=$?
check "a missing cosign is rejected with exit 2" test "$rc" -eq 2
check "and the message names cosign" grep -q 'cosign is not installed' "$work/vout"
check "neither script runs a version control command" test "$(cat "$verify" "$ignore" | grep -Ec '(^|[;&| ])git( |$)')" = 0

echo "bootstrap-argocd.sh (--enable-observability)"

bootstrap="./scripts/bootstrap-argocd.sh"
# The dry run must not touch a cluster, a cloud account or Terraform: these stand-ins record any call and fail it.
stubs="$work/stubs"
mkdir -p "$stubs"
for tool in kubectl helm aws terraform; do
  printf '#!/bin/sh\necho "%s $*" >> "%s/calls.log"\nexit 99\n' "$tool" "$stubs" > "$stubs/$tool"
  chmod +x "$stubs/$tool"
done

# run_bootstrap ARGS...: a dry run with the stand-ins first on PATH; output in $work/bout, status in $rc.
run_bootstrap() {
  rc=0
  PATH="$stubs:$PATH" "$bootstrap" --context test-context --dry-run "$@" > "$work/bout" 2>&1 || rc=$?
}

run_bootstrap
check "a plain dry run exits 0" test "$rc" -eq 0
check "observability is off by default" grep -q '"platform.example/observability": "false"' "$work/bout"
check "and nothing says it is enabled" test "$(grep -c 'observability enabled' "$work/bout")" = 0
check "the dry run called no cluster, cloud or Terraform tool" test ! -e "$stubs/calls.log"
check "the cluster secret carries the VPC range for the network policies" grep -q '"platform.example/vpc-cidr": "<vpc_cidr_block>"' "$work/bout"
check "and the Service range, from the Terraform output service_cidr_block" grep -q '"platform.example/service-cidr": "<service_cidr_block>"' "$work/bout"
check "the script reads both outputs and checks the Service range's format" test "$(grep -c -e 'tf_value service_cidr_block' -e 'require_match service_cidr_block' -e 'Terraform output service_cidr_block is empty' scripts/bootstrap-argocd.sh)" = 3

run_bootstrap --enable-observability
check "the flag exits 0 on its own" test "$rc" -eq 0
check "the flag sets the label to true" grep -q '"platform.example/observability": "true"' "$work/bout"
check "the label is written once" test "$(grep -c 'platform.example/observability' "$work/bout")" = 1
check "the output says what the flag does and costs" grep -q 'observability enabled: Prometheus, Alertmanager, Grafana, Loki and Tempo keep their data in emptyDir' "$work/bout"
check "the output gives the current size of the stack, as rendered" grep -q 'about 0.5 vCPU and 1.5 GiB of memory (515m and 1560Mi)' "$work/bout"
check "and says that alerts are sent nowhere" grep -q 'alerts are recorded in Alertmanager and sent nowhere' "$work/bout"
check "and that there is no ingress" grep -q 'there is no ingress' "$work/bout"
check "the other feature labels stay false" test "$(grep -c -e '"platform.example/data": "false"' -e '"platform.example/apps": "false"' -e '"platform.example/external-dns": "false"' -e '"platform.example/dns01": "false"' "$work/bout")" = 4
check "the cluster is still registered as managed on AWS" grep -q '"platform.example/cloud": "aws"' "$work/bout"
check "the dry run still called no tool" test ! -e "$stubs/calls.log"

run_bootstrap --enable-data --enable-apps --apps-profile data --enable-observability
check "together with the data layer and the services it exits 0" test "$rc" -eq 0
check "every label is set on the same run" test "$(grep -c -e '"platform.example/observability": "true"' -e '"platform.example/data": "true"' -e '"platform.example/apps": "true"' -e '"platform.example/apps-profile": "data"' "$work/bout")" = 4

run_bootstrap --enable-observability extra
check "the flag takes no value" test "$rc" -eq 1
check "and the message names the argument" grep -q 'unknown argument: extra' "$work/bout"

"$bootstrap" --help > "$work/bout" 2>&1
check "the help lists the flag" grep -q -e '--enable-observability' "$work/bout"
check "and says it is off by default" test "$(sed -n '/--enable-observability/,/--enable-apps/p' "$work/bout" | grep -c 'off by')" -ge 1
check "and says how to reach Grafana" test "$(sed -n '/--enable-observability/,/--enable-apps/p' "$work/bout" | grep -c 'port-forward')" -ge 1

# The label the script writes must be the one the ApplicationSets select on, or the flag deploys nothing.
check "every observability ApplicationSet selects the label the flag sets" test "$(grep -l 'platform.example/observability: "true"' platform/argocd/apps/9*-observability-*.yaml | wc -l | tr -d ' ')" = 9
check "no other ApplicationSet selects it" test "$(grep -l 'platform.example/observability' platform/argocd/apps/*.yaml | grep -vc -e '/9[0-9]-observability-' -e '/101-observability-remediation' -e '/83-apps-gateway')" = 0

run_bootstrap
check "the policy engine is off by default" grep -q '"platform.example/policy": "false"' "$work/bout"
check "and nothing says it is enabled" test "$(grep -c 'policy engine enabled' "$work/bout")" = 0

run_bootstrap --enable-policy
check "the policy flag exits 0 on its own" test "$rc" -eq 0
check "the policy flag sets the label to true" grep -q '"platform.example/policy": "true"' "$work/bout"
check "the policy label is written once" test "$(grep -c 'platform.example/policy' "$work/bout")" = 1
check "the output says what the flag deploys and what it asks for" grep -q 'policy engine enabled: Kyverno (admission, background, cleanup and reports controllers, no policies) in the kyverno namespace, requests 225m CPU and 320Mi of memory' "$work/bout"
check "and that the webhooks fail open and skip the system namespaces" grep -q 'its webhooks fail open and skip kube-system, kube-node-lease, argocd and kyverno' "$work/bout"
check "and that the network policies need the ranges from the cluster Secret" grep -q 'the network policies need the address ranges from the cluster Secret' "$work/bout"
check "the observability and data labels stay false" test "$(grep -c -e '"platform.example/observability": "false"' -e '"platform.example/data": "false"' "$work/bout")" = 2
check "the dry run with the policy flag called no tool" test ! -e "$stubs/calls.log"

run_bootstrap --enable-policy --enable-observability --enable-data
check "with the other layers every label is set on the same run" test "$(grep -c -e '"platform.example/observability": "true"' -e '"platform.example/data": "true"' -e '"platform.example/policy": "true"' "$work/bout")" = 3

run_bootstrap --enable-policy extra
check "the policy flag takes no value" test "$rc" -eq 1
check "and the message names the argument" grep -q 'unknown argument: extra' "$work/bout"

"$bootstrap" --help > "$work/bout" 2>&1
check "the help lists the policy flag" grep -q -e '--enable-policy' "$work/bout"
check "and says it is off by default" test "$(sed -n '/--enable-policy/,/--enable-apps/p' "$work/bout" | grep -c 'Off by default')" -ge 1
check "and what it requests" test "$(sed -n '/--enable-policy/,/--enable-apps/p' "$work/bout" | grep -c '225m CPU and 320Mi of memory')" -ge 1

echo "bootstrap-argocd.sh --enable-external-secrets"

run_bootstrap
check "the External Secrets Operator is off by default" grep -q '"platform.example/external-secrets": "false"' "$work/bout"
check "and nothing says it is enabled" test "$(grep -c 'external secrets enabled' "$work/bout")" = 0

run_bootstrap --enable-external-secrets
check "the flag exits 0 on its own" test "$rc" -eq 0
check "it sets the label to true" grep -q '"platform.example/external-secrets": "true"' "$work/bout"
check "the label is written once" test "$(grep -c '"platform.example/external-secrets":' "$work/bout")" = 1
check "the cluster secret carries the role of the operator, from the Terraform output external_secrets_role_arn" grep -q '"platform.example/external-secrets-role-arn": "<external_secrets_role_arn>"' "$work/bout"
check "and the parameter path, from the Terraform output secrets_parameter_prefix" grep -q '"platform.example/secrets-prefix": "<secrets_parameter_prefix>"' "$work/bout"
check "the output says what the flag deploys, what it asks for and that no credential is stored" grep -q 'external secrets enabled: the External Secrets Operator (controller, webhook and certificate controller, requests 100m CPU and 228Mi of memory) in the external-secrets namespace' "$work/bout"
check "and that the webhooks fail open and that no ExternalSecret is deployed" grep -q 'its validating webhooks fail open; no ExternalSecret is deployed by it, and the values are written by scripts/seed-secrets.sh' "$work/bout"
check "the other layers stay off" test "$(grep -c -e '"platform.example/observability": "false"' -e '"platform.example/data": "false"' -e '"platform.example/policy": "false"' "$work/bout")" = 3
check "the dry run with the flag called no tool" test ! -e "$stubs/calls.log"

run_bootstrap --enable-external-secrets --enable-policy --enable-data --enable-observability
check "with the other flags every label is set on the same run" test "$(grep -c -e '"platform.example/external-secrets": "true"' -e '"platform.example/policy": "true"' -e '"platform.example/data": "true"' -e '"platform.example/observability": "true"' "$work/bout")" = 4

run_bootstrap --enable-external-secrets extra
check "the flag takes no value" test "$rc" -eq 1 -a "$(grep -c 'unknown argument: extra' "$work/bout")" = 1

"$bootstrap" --help > "$work/bout" 2>&1
check "the help lists the flag, says it is off by default and names the two Terraform outputs" test "$(sed -n '/--enable-external-secrets/,/--enable-apps/p' "$work/bout" | grep -c -e 'Off by default' -e 'external_secrets_role_arn' -e 'secrets_parameter_prefix')" -ge 2
check "and where the values come from" test "$(sed -n '/--enable-external-secrets/,/--enable-apps/p' "$work/bout" | grep -c 'scripts/seed-secrets.sh')" -ge 1
check "the script reads both outputs, checks their format and refuses an empty one when the flag is set" test "$(grep -c -e 'tf_value external_secrets_role_arn' -e 'tf_value secrets_parameter_prefix' -e 'require_match external_secrets_role_arn' -e 'require_match secrets_parameter_prefix' -e 'needs the external_secrets_role_arn Terraform output' -e 'needs the secrets_parameter_prefix Terraform output' scripts/bootstrap-argocd.sh)" = 6
check "the three ApplicationSets of the operator select the label the flag sets" test "$(grep -l 'platform.example/external-secrets: "true"' platform/argocd/apps/8[789]-eso-*.yaml | wc -l | tr -d ' ')" = 3
check "no other ApplicationSet selects it" test "$(grep -l 'platform.example/external-secrets:' platform/argocd/apps/*.yaml | grep -vc '/8[789]-eso-')" = 0

echo "bootstrap-argocd.sh --enable-progressive-delivery"

run_bootstrap
check "progressive delivery is off by default" grep -q '"platform.example/progressive-delivery": "false"' "$work/bout"
check "and nothing says it is enabled" test "$(grep -c 'progressive delivery enabled' "$work/bout")" = 0
run_bootstrap --enable-progressive-delivery
check "the flag exits 0 on its own" test "$rc" -eq 0
check "it sets the label to true, once" test "$(grep -c '"platform.example/progressive-delivery": "true"' "$work/bout")" = 1
check "the output says what the flag deploys and what it asks for" grep -q 'progressive delivery enabled: the Argo Rollouts controller (one replica, requests 50m CPU and 64Mi of memory, no dashboard, no notifications) in the argo-rollouts namespace' "$work/bout"
check "and that the controller deploys no Rollout itself, that the gateway becomes one in the data profile and that the network policies need the address ranges" grep -q 'the controller deploys no Rollout itself (with --enable-apps and --apps-profile data the gateway becomes a canary Rollout, with its analysis when observability is enabled too); the network policies need the address ranges from the cluster Secret' "$work/bout"
check "the other layers stay off" test "$(grep -c -e '"platform.example/policy": "false"' -e '"platform.example/external-secrets": "false"' -e '"platform.example/data": "false"' "$work/bout")" = 3
check "the dry run with the flag called no tool" test ! -e "$stubs/calls.log"
run_bootstrap --enable-progressive-delivery --enable-policy --enable-external-secrets --enable-data --enable-observability
check "with the other flags every label is set on the same run" test "$(grep -c -e '"platform.example/progressive-delivery": "true"' -e '"platform.example/policy": "true"' -e '"platform.example/external-secrets": "true"' -e '"platform.example/data": "true"' -e '"platform.example/observability": "true"' "$work/bout")" = 5
run_bootstrap --enable-progressive-delivery extra
check "the flag takes no value" test "$rc" -eq 1 -a "$(grep -c 'unknown argument: extra' "$work/bout")" = 1
"$bootstrap" --help > "$work/bout" 2>&1
check "the help lists the flag and says it is off by default" test "$(sed -n '/--enable-progressive-delivery/,/^  --enable-apps/p' "$work/bout" | grep -c 'Off by')" -ge 1
check "and what it asks for" test "$(sed -n '/--enable-progressive-delivery/,/^  --enable-apps/p' "$work/bout" | grep -c '50m CPU and 64Mi')" -ge 1
check "the two ApplicationSets of the controller select the label the flag sets" test "$(grep -l 'platform.example/progressive-delivery: "true"' platform/argocd/apps/99-delivery-argo-rollouts.yaml platform/argocd/apps/100-delivery-network-policies.yaml | wc -l | tr -d ' ')" = 2
check "no other ApplicationSet selects it" test "$(grep -l 'platform.example/progressive-delivery:' platform/argocd/apps/*.yaml | grep -vc -e '/99-delivery-' -e '/100-delivery-' -e '/83-apps-gateway')" = 0

echo "bootstrap-argocd.sh --enable-remediation"

rem_images="$work/rem-images"
mkdir -p "$rem_images"
printf 'digests:\n  gateway: "sha256:%s"\n' "$(printf '1%.0s' $(seq 64))" > "$rem_images/unpinned.yaml"
printf 'digests:\n  gateway: "sha256:%s"\n  remediation: "sha256:%s"\n' "$(printf '1%.0s' $(seq 64))" "$(printf '2%.0s' $(seq 64))" > "$rem_images/pinned.yaml"
run_bootstrap
check "remediation is off by default" grep -q '"platform.example/remediation": "false"' "$work/bout"
check "and nothing says it is enabled or warns about its digest" test "$(grep -c -e 'remediation enabled' -e 'no remediation digest' "$work/bout")" = 0
run_bootstrap --enable-remediation
check "the flag needs --enable-observability" test "$rc" -eq 1 -a "$(grep -c 'error: --enable-remediation needs --enable-observability' "$work/bout")" = 1
check "and the refusal writes no Secret" test "$(grep -c 'platform.example/remediation' "$work/bout")" = 0
IMAGES_FILE="$rem_images/unpinned.yaml" run_bootstrap --enable-remediation --enable-observability
check "with observability the flag exits 0" test "$rc" -eq 0
check "it sets the label to true, once, next to observability" test "$(grep -c -e '"platform.example/remediation": "true"' -e '"platform.example/observability": "true"' "$work/bout")" = 2
check "the output says what the flag deploys, what it asks for and that it starts in dry-run" grep -q 'remediation enabled: the remediation service (one replica, requests 10m CPU and 32Mi of memory, mode dry-run) in the observability namespace' "$work/bout"
check "and how to stop it" grep -q 'stop it with the ConfigMap remediation-stop; see docs/runbooks/remediation.md' "$work/bout"
check "without a pinned digest it warns that the pod cannot pull, naming the file" grep -q "warning: no remediation digest in $rem_images/unpinned.yaml yet: the pod cannot pull its image" "$work/bout"
check "the warning does not stop the run" grep -q '\[dry-run\] kubectl --context test-context apply' "$work/bout"
IMAGES_FILE="$rem_images/pinned.yaml" run_bootstrap --enable-remediation --enable-observability
check "with a pinned digest there is no warning" test "$rc" -eq 0 -a "$(grep -c 'no remediation digest' "$work/bout")" = 0
IMAGES_FILE="$rem_images/absent.yaml" run_bootstrap --enable-remediation --enable-observability
check "a missing images file warns too" test "$rc" -eq 0 -a "$(grep -c 'no remediation digest' "$work/bout")" = 1
check "the dry run with the flag called no tool" test ! -e "$stubs/calls.log"
run_bootstrap --enable-remediation extra
check "the flag takes no value" test "$rc" -eq 1 -a "$(grep -c 'unknown argument: extra' "$work/bout")" = 1
"$bootstrap" --help > "$work/bout" 2>&1
sed -n '/--enable-remediation/,/^  --enable-apps/p' "$work/bout" | tr '\n' ' ' | tr -s ' ' > "$work/rem-help"
check "the help lists the flag, what it needs and what it asks for" test "$(grep -o -e 'needs --enable-observability' -e 'Requests 10m CPU and 32Mi' -e 'Starts in dry-run mode' "$work/rem-help" | wc -l | tr -d ' ')" = 3
check "and that the digest must be pinned first" test "$(sed -n '/--enable-remediation/,/^  --enable-apps/p' "$work/bout" | grep -c 'digest must be pinned')" = 1
check "the remediation ApplicationSet selects the label the flag sets, with observability" test "$(grep -c -e 'platform.example/remediation: "true"' -e 'platform.example/observability: "true"' platform/argocd/apps/101-observability-remediation.yaml)" = 2
check "the stack ApplicationSet picks its Alertmanager file by the same label, off by default" grep -q "values-remediation-{{ default \"false\" (index .metadata.labels \"platform.example/remediation\") }}.yaml" platform/argocd/apps/91-observability-stack.yaml
check "both files the label can pick exist" test -f platform/observability/kube-prometheus-stack/values-remediation-true.yaml -a -f platform/observability/kube-prometheus-stack/values-remediation-false.yaml
check "no other ApplicationSet uses the label" test "$(grep -l 'platform.example/remediation' platform/argocd/apps/*.yaml | grep -vc -e '/101-observability-remediation' -e '/91-observability-stack')" = 0

echo "chart-contract-check.py (observability checks)"

contract_py="$(./scripts/python-with-yaml.sh)" || contract_py=""
obs="$fixtures/observability"
project="platform/argocd/bootstrap/appproject-platform-observability.yaml"

# contract FILE ARGS...: run one check on a manifest file; output in $work/cout, status in $rc.
contract() {
  local file="$1"
  shift
  rc=0
  "$contract_py" scripts/chart-contract-check.py "$@" < "$file" > "$work/cout" 2>&1 || rc=$?
}

if [ -z "$contract_py" ]; then
  echo "  skip  no Python with PyYAML found (installing yamllint provides it)"
else
  contract "$obs/compliant.yaml" restricted t
  check "a locked-down workload meets the restricted level" test "$rc" -eq 0
  contract "$obs/privileged.yaml" restricted t
  check "a host-network, hostPath, privileged workload does not" test "$rc" -eq 1
  check "the failure names hostNetwork" grep -q 'sets hostNetwork' "$work/cout"
  check "and the hostPath volume" grep -q 'volume type hostPath (root)' "$work/cout"
  check "and the host port" grep -q 'uses hostPort 9100' "$work/cout"
  check "and the missing capability drop" grep -q 'must drop ALL capabilities' "$work/cout"
  check "and the user 0" grep -q 'runs as user 0' "$work/cout"
  contract "$obs/prometheus-unsafe.yaml" restricted t
  check "a Prometheus resource that would run as root is refused" test "$rc" -eq 1
  check "and so is one without a seccomp profile" grep -q 'needs a seccomp profile' "$work/cout"

  contract "$obs/loki-ok.yaml" loki t
  check "a single-tenant TSDB v13 filesystem Loki with retention passes (the older schema entry is ignored)" test "$rc" -eq 0
  contract "$obs/loki-bad.yaml" loki t
  check "a Loki with tenants, an old schema, object storage, no retention and no limits fails" test "$rc" -eq 1
  check "the tenant setting is named" grep -q 'auth_enabled must be false' "$work/cout"
  check "the schema is named" grep -q 'must be store tsdb, schema v13 (it is tsdb, v12)' "$work/cout"
  check "the storage is named" grep -q 'common.storage must be the filesystem' "$work/cout"
  check "the compactor is named" grep -q 'compactor.retention_enabled must be true' "$work/cout"
  check "a retention longer than a week is named" grep -q "retention_period must be set in hours and be at most 168h (it is '720h')" "$work/cout"
  check "a missing limit is named" grep -q 'limits_config.max_line_size must be set' "$work/cout"
  contract "$obs/tempo-ok.yaml" tempo t
  check "a single-tenant Tempo with local storage, a day of retention and only the OTLP receiver passes" test "$rc" -eq 0
  contract "$obs/tempo-bad.yaml" tempo t
  check "a Tempo with tenants, object storage, a month of retention, a Jaeger receiver and a metrics generator fails" test "$rc" -eq 1
  check "the tenant setting is named" grep -q 'multitenancy_enabled must be false' "$work/cout"
  check "the storage is named" grep -q 'storage.trace.backend must be local' "$work/cout"
  check "the retention is named" grep -q "block_retention must be set in hours and be at most 72h (it is '720h')" "$work/cout"
  check "the receivers are named" grep -q 'must receive only otlp (it has jaeger, otlp)' "$work/cout"
  check "the metrics generator is named" grep -q 'the metrics generator needs a remote-write endpoint' "$work/cout"
  check "the usage report is named" grep -q 'usage_report.reporting_enabled must be false' "$work/cout"
  contract "$obs/datasources-ok.yaml" grafana-datasources t
  check "data sources with unique uids, a Loki derived field that finds the trace id and the links both ways pass" test "$rc" -eq 0
  contract "$obs/datasources-bad.yaml" grafana-datasources t
  check "a derived field with a loose expression and a wrong uid, and a Tempo link to the wrong data source fail" test "$rc" -eq 1
  check "the wrong derived field uid is named" grep -q 'must link to the Tempo data source by its uid (it links to tempo-typo)' "$work/cout"
  check "the loose expression is rejected on a log line it should find" grep -q 'does not find the trace id in a gateway log line' "$work/cout"
  check "and on a line it should not match" grep -q 'matches a line that has no trace id in the format of the services' "$work/cout"
  check "the derived field url is named" grep -q 'the derived field url must be' "$work/cout"
  check "the trace to logs target is named" grep -q 'must point at the Loki data source by its uid (it points at prometheus)' "$work/cout"
  check "the missing time shift is named" grep -q 'needs a time shift before (negative) and after (positive) the span' "$work/cout"
  check "the service map is named" grep -q 'serviceMap needs metrics from Tempo' "$work/cout"
  check "the node graph is named" grep -q 'the node graph needs the metrics generator of Tempo' "$work/cout"
  check "the wrong Alertmanager port is named" grep -q 'must point at port 9093 of the Alertmanager Service' "$work/cout"
  check "and an Alertmanager that handles Grafana-managed alerts" grep -q 'must not handle Grafana-managed alerts' "$work/cout"
  sed '/- name: Alertmanager/,/implementation: prometheus/d' "$obs/datasources-ok.yaml" > "$work/datasources-no-am.yaml"
  contract "$work/datasources-no-am.yaml" grafana-datasources t
  check "data sources without Alertmanager fail" test "$rc" -eq 1
  check "and the missing uid is named" grep -q 'no data source with the uid alertmanager' "$work/cout"
  contract "$obs/alloy-ok.yaml" alloy t
  check "an Alloy that reads the API for two namespaces and the remediation pod and stores the level as metadata passes" test "$rc" -eq 0
  contract "$obs/alloy-bad.yaml" alloy t
  check "an Alloy that reads files from the node, makes labels and reads Secrets fails" test "$rc" -eq 1
  check "the file source is named" grep -q 'loki.source.file reads files or CRDs from the node' "$work/cout"
  check "the missing API source is named" grep -q 'must be read with loki.source.kubernetes' "$work/cout"
  check "the label stage is named" grep -q 'stage.labels would turn parts of a log line into labels' "$work/cout"
  check "the extra namespace is named" grep -q 'exactly data, shop (found data, kube-system, shop)' "$work/cout"
  check "the Secret access is named" grep -q 'can read pods, secrets' "$work/cout"
  sed 's#label = "app.kubernetes.io/name=remediation"#label = "app.kubernetes.io/part-of=observability"#' "$obs/alloy-ok.yaml" > "$work/alloy-wide.yaml"
  contract "$work/alloy-wide.yaml" alloy t
  check "an Alloy that reads more of observability than the remediation pod fails" test "$rc" -eq 1
  check "and the selector is named" grep -q 'the observability namespace may only be read for the pod selected by app.kubernetes.io/name=remediation' "$work/cout"
  sed '/selectors {/,/}/d' "$obs/alloy-ok.yaml" > "$work/alloy-noselector.yaml"
  contract "$work/alloy-noselector.yaml" alloy t
  check "an Alloy that reads all of observability fails" test "$rc" -eq 1 -a "$(grep -c 'may only be read for the pod selected by' "$work/cout")" = 1

  contract "$obs/compliant.yaml" ephemeral t
  check "a workload with only an emptyDir is ephemeral" test "$rc" -eq 0
  contract "$obs/stateful.yaml" ephemeral t
  check "claims, Prometheus and Alertmanager storage, an Ingress and a load balancer are refused" test "$rc" -eq 1
  check "the claim is named" grep -q 'PersistentVolumeClaim/data is rendered' "$work/cout"
  check "the claim template is named" grep -q 'StatefulSet/db has volume claim templates' "$work/cout"
  check "the Prometheus storage is named" grep -q 'Prometheus/demo has persistent storage' "$work/cout"
  check "the Alertmanager storage is named" grep -q 'Alertmanager/demo has persistent storage' "$work/cout"
  check "the Ingress is named" grep -q 'Ingress/demo is rendered' "$work/cout"
  check "the load balancer is named" grep -q 'is a LoadBalancer Service' "$work/cout"

  contract "$obs/grafana-secret-ref.yaml" grafana-admin t
  check "Grafana reading the generated Secret passes" test "$rc" -eq 0
  contract "$obs/grafana-literal.yaml" grafana-admin t
  check "Grafana with a literal password fails" test "$rc" -eq 1
  check "and the literal variable is named" grep -q 'sets GF_SECURITY_ADMIN_PASSWORD to a literal value' "$work/cout"
  check "and a Secret carrying a password fails" grep -q 'Secret/demo-grafana carries a password' "$work/cout"
  contract "$obs/compliant.yaml" grafana-admin t
  check "a stream without Grafana fails the Grafana check" test "$rc" -eq 1

  contract "$obs/compliant.yaml" digest-pinned t
  check "an image pinned by digest passes" test "$rc" -eq 0
  contract "$obs/unpinned.yaml" digest-pinned t
  check "an image pinned by tag only fails" test "$rc" -eq 1

  contract "$obs/inside-project.yaml" project-fit t "$project" observability
  check "resources the AppProject allows pass, with the default namespace applied" test "$rc" -eq 0
  contract "$obs/outside-project.yaml" project-fit t "$project" observability
  check "resources it does not allow fail" test "$rc" -eq 1
  check "the cluster-scoped kind is named" grep -q 'ValidatingWebhookConfiguration/demo (admissionregistration.k8s.io) is cluster-scoped and not in clusterResourceWhitelist' "$work/cout"
  check "the namespaced kind is named" grep -q 'DaemonSet/demo (apps) is not in namespaceResourceWhitelist' "$work/cout"
  check "the namespace is named" grep -q 'Deployment/demo is in the namespace shop' "$work/cout"

  # CRDs are built here because a realistic one is far larger than a fixture should be.
  "$contract_py" - "$work" << 'PYEOF'
import sys
import yaml

out = sys.argv[1]
PLURALS = ["alertmanagers", "podmonitors", "probes", "prometheuses", "prometheusrules", "servicemonitors"]


def crd(plural, storage=(True,), pad=0):
    versions = [
        {
            "name": "v1" if i == 0 else "v1beta{}".format(i),
            "served": True,
            "storage": flag,
            "schema": {"openAPIV3Schema": {"type": "object", "description": "x" * pad}},
        }
        for i, flag in enumerate(storage)
    ]
    return {
        "apiVersion": "apiextensions.k8s.io/v1",
        "kind": "CustomResourceDefinition",
        "metadata": {"name": plural + ".monitoring.coreos.com"},
        "spec": {
            "group": "monitoring.coreos.com",
            "scope": "Namespaced",
            "names": {"plural": plural, "kind": plural[:-1].capitalize()},
            "versions": versions,
        },
    }


def write(name, docs):
    with open("{}/{}".format(out, name), "w") as f:
        yaml.safe_dump_all(docs, f)


write("crds-ok.yaml", [crd(p) for p in PLURALS])
write("crds-missing.yaml", [crd(p) for p in PLURALS if p != "podmonitors"])
write("crds-two-storage.yaml", [crd(p, storage=(True, True)) if p == "probes" else crd(p) for p in PLURALS])
write("crds-large.yaml", [crd(p, pad=300000) if p == "prometheuses" else crd(p) for p in PLURALS])
write("crds-none.yaml", [])
PYEOF
  stack_app="platform/argocd/apps/91-observability-stack.yaml"
  grep -v 'ServerSideApply=true' "$stack_app" > "$work/stack-no-ssa.yaml"
  contract "$work/crds-ok.yaml" crds t "$stack_app"
  check "well-formed CRDs pass" test "$rc" -eq 0
  contract "$work/crds-none.yaml" crds t "$stack_app"
  check "a render with no CRDs fails" test "$rc" -eq 1
  contract "$work/crds-missing.yaml" crds t "$stack_app"
  check "a missing CRD is named" grep -q 'podmonitors.monitoring.coreos.com is not rendered' "$work/cout"
  contract "$work/crds-two-storage.yaml" crds t "$stack_app"
  check "two storage versions fail" grep -q 'probes.monitoring.coreos.com must have exactly one storage version' "$work/cout"
  contract "$work/crds-large.yaml" crds t "$stack_app"
  check "a CRD over the annotation limit passes when the Application uses server-side apply" test "$rc" -eq 0
  contract "$work/crds-large.yaml" crds t "$work/stack-no-ssa.yaml"
  check "and fails when it does not" test "$rc" -eq 1
  check "and the message names the CRD and the sync option" grep -q 'prometheuses.monitoring.coreos.com.*ServerSideApply=true' "$work/cout"
  contract "$work/crds-ok.yaml" crds t "$work/stack-no-ssa.yaml"
  check "small CRDs do not need server-side apply" test "$rc" -eq 0

  # Sync waves: the real files agree with the README, and a misplaced wave is caught.
  rc=0
  "$contract_py" scripts/chart-contract-check.py waves platform/argocd/apps platform/argocd/README.md > "$work/cout" 2>&1 || rc=$?
  check "the real sync waves are in the documented order and match the README" test "$rc" -eq 0
  rm -rf "$work/apps"
  cp -R platform/argocd/apps "$work/apps"
  sed 's/sync-wave: "13"/sync-wave: "9"/' platform/argocd/apps/93-observability-monitors.yaml > "$work/apps/93-observability-monitors.yaml"
  rc=0
  "$contract_py" scripts/chart-contract-check.py waves "$work/apps" platform/argocd/README.md > "$work/cout" 2>&1 || rc=$?
  check "monitors before the stack's CRDs fail the wave check" test "$rc" -eq 1
  check "the failure names both" grep -q 'observability-stack (wave 11) must come before observability-monitors (wave 9)' "$work/cout"
  check "and the README mismatch" grep -q 'observability-monitors: wave 9' "$work/cout"
  cp platform/argocd/apps/93-observability-monitors.yaml "$work/apps/93-observability-monitors.yaml"
  grep -v 'sync-wave: "10"' platform/argocd/apps/90-observability-secrets.yaml > "$work/apps/90-observability-secrets.yaml"
  rc=0
  "$contract_py" scripts/chart-contract-check.py waves "$work/apps" platform/argocd/README.md > "$work/cout" 2>&1 || rc=$?
  check "an observability ApplicationSet without a wave fails" test "$rc" -eq 1

  # Server-side diff: every Application that syncs with ServerSideApply=true has ServerSideDiff=true, and each way to lose it is caught.
  ssd() {
    rc=0
    "$contract_py" scripts/chart-contract-check.py server-side-diff "$1" > "$work/cout" 2>&1 || rc=$?
  }
  ssd_reset() {
    rm -rf "$work/apps"
    cp -R platform/argocd/apps "$work/apps"
  }
  ssd platform/argocd/apps
  check "every real Application with ServerSideApply=true is compared server-side" test "$rc" -eq 0
  ssd_reset
  grep -v 'compare-options: ServerSideDiff=true' platform/argocd/apps/84-policy-kyverno.yaml > "$work/apps/84-policy-kyverno.yaml"
  ssd "$work/apps"
  check "the Kyverno ApplicationSet without ServerSideDiff fails, and only that one is named" test "$rc" -eq 1 -a "$(grep -c 'FAIL' "$work/cout")" = 1 -a "$(grep -c 'policy-kyverno .*needs the annotation argocd.argoproj.io/compare-options: ServerSideDiff=true' "$work/cout")" = 1
  sed 's/compare-options: ServerSideDiff=true/compare-options: ServerSideDiff=false/' platform/argocd/apps/84-policy-kyverno.yaml > "$work/apps/84-policy-kyverno.yaml"
  ssd "$work/apps"
  check "ServerSideDiff=false fails" test "$rc" -eq 1
  sed 's/compare-options: ServerSideDiff=true/compare-options: IgnoreExtraneous, ServerSideDiff=true/' platform/argocd/apps/84-policy-kyverno.yaml > "$work/apps/84-policy-kyverno.yaml"
  ssd "$work/apps"
  check "a second compare option next to it is accepted" test "$rc" -eq 0
  # On the ApplicationSet instead of its template the annotation reaches no Application.
  grep -v 'compare-options: ServerSideDiff=true' platform/argocd/apps/84-policy-kyverno.yaml \
    | awk '{ print } /sync-wave: "18"/ { print "    argocd.argoproj.io/compare-options: ServerSideDiff=true" }' > "$work/apps/84-policy-kyverno.yaml"
  check "the misplaced annotation is in the test file" grep -q '^    argocd.argoproj.io/compare-options: ServerSideDiff=true' "$work/apps/84-policy-kyverno.yaml"
  ssd "$work/apps"
  check "the annotation on the ApplicationSet instead of its template fails" test "$rc" -eq 1
  ssd_reset
  grep -v 'compare-options: ServerSideDiff=true' platform/argocd/apps/00-argocd.yaml > "$work/apps/00-argocd.yaml"
  ssd "$work/apps"
  check "a plain Application without it fails too" test "$rc" -eq 1 -a "$(grep -c 'argocd .*00-argocd.yaml' "$work/cout")" = 1
  ssd_reset
  grep -v -e 'compare-options: ServerSideDiff=true' -e '- ServerSideApply=true' platform/argocd/apps/84-policy-kyverno.yaml > "$work/apps/84-policy-kyverno.yaml"
  ssd "$work/apps"
  check "an Application without server-side apply does not need it" test "$rc" -eq 0
  mkdir -p "$work/apps-empty"
  ssd "$work/apps-empty"
  check "a directory with nothing to check fails instead of passing" test "$rc" -eq 1
fi

echo "chart-contract-check.py (Alertmanager)"

if [ -z "$contract_py" ]; then
  echo "  skip  no Python with PyYAML found (installing yamllint provides it)"
else
  am="$work/am-cases"
  rm -rf "$am"
  mkdir -p "$am"
  # The good case is a reduced render of the stack; each bad case changes one thing in it.
  "$contract_py" - "$obs/alertmanager-ok.yaml" "$am" << 'AMPY'
import copy
import sys

import yaml

src, out = sys.argv[1], sys.argv[2]
base = list(yaml.safe_load_all(open(src, encoding="utf-8")))


def of(docs, kind):
    return next(d for d in docs if d["kind"] == kind)


def config_of(docs):
    return yaml.safe_load(of(docs, "Secret")["stringData"]["alertmanager.yaml"])


def save_config(docs, config):
    of(docs, "Secret")["stringData"]["alertmanager.yaml"] = yaml.safe_dump(config, sort_keys=False)


cases = {}


def case(name, change):
    docs = copy.deepcopy(base)
    change(docs)
    cases[name] = docs


def edit_config(change):
    def apply(docs):
        config = config_of(docs)
        change(config)
        save_config(docs, config)
    return apply


case("good", lambda d: None)
case("replicas", lambda d: of(d, "Alertmanager")["spec"].update(replicas=2))
case("limits", lambda d: of(d, "Alertmanager")["spec"]["resources"].pop("limits"))
case("local", lambda d: of(d, "Alertmanager")["spec"].update(listenLocal=True))
case("unwired", lambda d: of(d, "Prometheus")["spec"].update(alerting={}))
case("ingress", lambda d: d.append({"apiVersion": "networking.k8s.io/v1", "kind": "Ingress", "metadata": {"name": "am", "namespace": "observability"}, "spec": {}}))
case("nosecret", lambda d: d.remove(of(d, "Secret")))
case("receiver", edit_config(lambda c: c["receivers"][2].update(webhook_configs=[{"url_file": "/etc/alertmanager/secrets/hook"}])))
case("global", edit_config(lambda c: c["global"].update(slack_api_url="x")))
case("pageroute", edit_config(lambda c: c["route"]["routes"][0].update(receiver="ticket")))
case("ticketroute", edit_config(lambda c: c["route"]["routes"].pop(1)))
case("extraroute", edit_config(lambda c: c["route"]["routes"].append({"matchers": ['severity = "critical"'], "receiver": "page"})))
case("defaultroute", edit_config(lambda c: c["route"].update(receiver="page")))
case("groupby", edit_config(lambda c: c["route"].update(group_by=["alertname"])))
case("timing", edit_config(lambda c: c["route"].pop("repeat_interval")))
case("noreceiver", edit_config(lambda c: c["receivers"].pop(0)))
case("inhibit-page", edit_config(lambda c: c["inhibit_rules"].pop(0)))
case("inhibit-down", edit_config(lambda c: c["inhibit_rules"].pop(1)))
case("inhibit-equal", edit_config(lambda c: c["inhibit_rules"][0].update(equal=["slo"])))

# The remediation route and receiver (values-remediation-true.yaml of the stack), and one change each to them.
ASSIST = ("SLOBurnRate(PageFast|PageSlow|TicketFast|TicketSlow)|ServiceTargetDown|NotifierBrokerDisconnected|OutboxBacklog|HpaAtMaxReplicas|"
          "PodDisruptionBudgetBlocked|PodsPending|RolloutDegraded|AnalysisRunError|RolloutsControllerDown|RolloutsControllerNotReconciling|"
          "PodCrashLooping|ArgoCDSyncFailed|ArgoCDApplicationUnhealthy")
URL = "http://remediation.observability.svc.cluster.local:8080/v1/alerts"


def remediation(pattern=ASSIST, hook=None, **route):
    def apply(c):
        r = {"matchers": ['alertname =~ "{}"'.format(pattern)], "receiver": "remediation", "group_by": ["..."],
             "group_wait": "30s", "group_interval": "5m", "repeat_interval": "24h", "continue": True}
        r.update(route)
        c["route"]["routes"].insert(0, {k: v for k, v in r.items() if v is not None})
        c["receivers"].append({"name": "remediation", "webhook_configs": [hook or {"url": URL, "send_resolved": True, "max_alerts": 0, "timeout": "10s"}]})
    return apply


def then(*changes):
    def apply(c):
        for change in changes:
            change(c)
    return apply


case("rem-good", edit_config(remediation()))
case("rem-url", edit_config(remediation(hook={"url": "https://hooks.example.test/remediation", "send_resolved": True})))
case("rem-auth", edit_config(remediation(hook={"url": URL, "send_resolved": True, "http_config": {"authorization": {"credentials": "x"}}})))
case("rem-two", edit_config(then(remediation(), lambda c: c["receivers"][-1]["webhook_configs"].append({"url": URL, "send_resolved": True}))))
case("rem-resolved", edit_config(remediation(hook={"url": URL, "send_resolved": False})))
case("rem-missing", edit_config(remediation(pattern=ASSIST.replace("|PodsPending", ""))))
case("rem-never", edit_config(remediation(pattern=ASSIST + "|PostgresInstancesNotReady")))
case("rem-pattern", edit_config(remediation(pattern=ASSIST.replace("SLOBurnRate(PageFast|PageSlow|TicketFast|TicketSlow)", "SLOBurnRate.*"))))
case("rem-continue", edit_config(remediation(**{"continue": None})))
case("rem-groupby", edit_config(remediation(group_by=["alertname"])))
case("rem-last", edit_config(then(remediation(), lambda c: c["route"]["routes"].append(c["route"]["routes"].pop(0)))))
case("rem-other-continue", edit_config(then(remediation(), lambda c: c["route"]["routes"][1].update({"continue": True}))))
case("rem-noreceiver", edit_config(then(remediation(), lambda c: c["receivers"].pop())))
case("rem-extra-receiver", edit_config(then(remediation(), lambda c: c["receivers"].append({"name": "chat"}))))
case("rem-changed", edit_config(then(remediation(), lambda c: c["route"]["routes"][2].update(repeat_interval="48h"))))
for name, docs in cases.items():
    yaml.safe_dump_all(docs, open("{}/{}.yaml".format(out, name), "w", encoding="utf-8"), sort_keys=False)
AMPY

  am_fails() {
    # am_fails CASE MESSAGE LABEL: the case fails and the output names the problem.
    contract "$am/$1.yaml" alertmanager t
    if [ "$rc" -eq 1 ] && grep -qF -- "$2" "$work/cout"; then ok "$3"; else bad "$3 (exit $rc)"; fi
  }
  contract "$am/good.yaml" alertmanager t
  check "an Alertmanager with one replica, limits, a wired Prometheus, page and ticket routes, empty receivers and both inhibitions passes" test "$rc" -eq 0
  am_fails replicas "the Alertmanager must have one replica (it has 2)" "two replicas are refused"
  am_fails limits "the Alertmanager needs resources.limits.cpu" "missing limits are named"
  am_fails local "listens on localhost only" "an Alertmanager Prometheus cannot reach is named"
  am_fails unwired "Prometheus does not send alerts to the Alertmanager demo-alertmanager" "a Prometheus that does not send alerts to it is named"
  am_fails ingress "an Ingress is rendered; access is by port-forward only" "an Ingress is refused"
  am_fails nosecret "no Secret alertmanager-demo-alertmanager with the configuration" "a missing configuration Secret is named"
  am_fails receiver "the receiver ticket is not empty (it has webhook_configs)" "a receiver that sends somewhere is refused"
  am_fails global "the global section holds something that looks like a URL, token or password" "a credential in the global section is refused"
  am_fails pageroute "severity page must be routed to the receiver page (it goes to ticket)" "a page alert routed to the ticket receiver is named"
  am_fails ticketroute "severity ticket must be routed to the receiver ticket (it goes to None)" "a missing ticket route is named"
  am_fails extraroute "only the severities page and ticket have routes (found critical, page, ticket)" "a route for another severity is named"
  am_fails defaultroute "the root route must send to the receiver default (it sends to page)" "a default route to the page receiver is named"
  am_fails groupby "the root route must group by alertname, slo and service" "the wrong grouping is named"
  am_fails timing "the root route needs repeat_interval" "a missing repeat interval is named"
  am_fails noreceiver "the configuration has no receiver default" "a missing receiver is named"
  am_fails inhibit-page "the inhibition from ['severity = \"page\"'] to ['severity = \"ticket\"'] on ['slo', 'service'] is missing" "a missing page-hides-ticket inhibition is named"
  am_fails inhibit-down "the inhibition from ['alertname = \"ServiceTargetDown\"'] to ['alertname =~ \"SLOBurnRate.*\"'] on ['service'] is missing" "a missing target-down inhibition is named"
  am_fails inhibit-equal "the inhibition from ['severity = \"page\"'] to ['severity = \"ticket\"'] on ['slo', 'service'] is missing" "an inhibition on too few labels is named"

  # The remediation receiver and route (docs/adr/0030-automated-remediation.md): allowed in exactly one shape.
  contract "$am/rem-good.yaml" alertmanager t
  check "the remediation receiver and its route first, matching the 17 assist alerts with continue, pass" test "$rc" -eq 0
  contract "$am/rem-good.yaml" alertmanager-remediation t "$am/good.yaml"
  check "and the configuration is otherwise the one without them" test "$rc" -eq 0
  contract "$am/good.yaml" alertmanager-remediation t "$am/good.yaml"
  check "the configuration without them fails the remediation comparison" test "$rc" -eq 1 -a "$(grep -c 'the first route does not send to the receiver remediation' "$work/cout")" = 1
  am_fails rem-url "the remediation webhook must post to $(printf 'http://remediation.observability.svc.cluster.local:8080/v1/alerts') (it posts to https://hooks.example.test/remediation)" "a remediation webhook to another address is named"
  am_fails rem-auth "the remediation webhook may only set max_alerts, send_resolved, timeout, url (it also sets http_config)" "credentials on the remediation webhook are refused"
  am_fails rem-two "the receiver remediation must have exactly one webhook (it has 2)" "a second remediation webhook is refused"
  am_fails rem-resolved "the remediation webhook must send resolved notifications" "a remediation webhook without resolved notifications is named"
  am_fails rem-missing "the remediation route misses assist alerts of the catalogue: PodsPending" "an assist alert missing from the route is named"
  am_fails rem-never "the remediation route matches alerts that are not assist in the catalogue: PostgresInstancesNotReady" "a never alert in the route is named"
  am_fails rem-pattern "the remediation matcher must list alert names, not a pattern that could match others" "a wildcard in the route is refused"
  am_fails rem-continue "the remediation route must have continue: true" "a remediation route without continue is named"
  am_fails rem-groupby "the remediation route must group by \"...\"" "a remediation route that groups alerts is named"
  am_fails rem-last "exactly one route may send to the receiver remediation, and it must be the first (found at [2])" "a remediation route that is not first is named"
  am_fails rem-other-continue "only the remediation route may have continue: true (route 0 with receiver page has it)" "continue on another route is refused"
  am_fails rem-noreceiver "a route sends to the receiver remediation, which is not defined" "a route to a missing remediation receiver is named"
  am_fails rem-extra-receiver "receivers other than default, page, ticket and remediation: chat" "another receiver is refused"
  contract "$am/rem-changed.yaml" alertmanager-remediation t "$am/good.yaml"
  check "the remediation file changing another route fails the comparison, naming the route section" test "$rc" -eq 1 -a "$(grep -c 'route differs from the render without values-remediation-true.yaml' "$work/cout")" = 1
fi

echo "chart-contract-check.py (remediation RBAC)"

if [ -z "$contract_py" ]; then
  echo "  skip  no Python with PyYAML found (installing yamllint provides it)"
else
  rb="$work/rbac-cases"
  rm -rf "$rb"
  mkdir -p "$rb"
  adr=docs/adr/0030-automated-remediation.md
  # The good case is the committed render of the RBAC of platform/observability/remediation; each bad case changes one thing.
  "$contract_py" - "$obs/remediation-rbac-ok.yaml" "$rb" << 'RBPY'
import copy
import sys

import yaml

src, out = sys.argv[1], sys.argv[2]
base = list(yaml.safe_load_all(open(src, encoding="utf-8")))


def of(docs, kind):
    return next(d for d in docs if d["kind"] == kind)


cases = {}


def case(name, change):
    docs = copy.deepcopy(base)
    change(docs)
    cases[name] = docs


case("good", lambda d: None)
case("watch", lambda d: of(d, "ClusterRole")["rules"][0]["verbs"].append("watch"))
case("secrets", lambda d: of(d, "ClusterRole")["rules"][0]["resources"].append("secrets"))
case("logs", lambda d: of(d, "ClusterRole")["rules"].append({"apiGroups": [""], "resources": ["pods/log"], "verbs": ["get"]}))
case("patch", lambda d: of(d, "ClusterRole")["rules"][2].update(verbs=["get", "list", "patch"]))
case("missing", lambda d: of(d, "ClusterRole")["rules"].pop())
case("anyname", lambda d: of(d, "Role")["rules"][0].pop("resourceNames"))
case("extra-role", lambda d: d.append({"apiVersion": "rbac.authorization.k8s.io/v1", "kind": "Role", "metadata": {"name": "more", "namespace": "observability"},
                                       "rules": [{"apiGroups": [""], "resources": ["configmaps"], "verbs": ["get"]}]}))
case("subject", lambda d: of(d, "ClusterRoleBinding")["subjects"][0].update(name="default"))
case("roleref", lambda d: of(d, "RoleBinding")["roleRef"].update(kind="ClusterRole", name="view"))
case("urls", lambda d: of(d, "ClusterRole")["rules"].append({"nonResourceURLs": ["/metrics"], "verbs": ["get"]}))
case("account", lambda d: of(d, "Deployment")["spec"]["template"]["spec"].update(serviceAccountName="default"))
for name, docs in cases.items():
    yaml.safe_dump_all(docs, open("{}/{}.yaml".format(out, name), "w", encoding="utf-8"), sort_keys=False)
RBPY

  rb_fails() {
    # rb_fails CASE MESSAGE LABEL: the case fails and the output names the problem.
    contract "$rb/$1.yaml" remediation-rbac t "$adr"
    if [ "$rc" -eq 1 ] && grep -qF -- "$2" "$work/cout"; then ok "$3"; else bad "$3 (exit $rc)"; fi
  }
  contract "$rb/good.yaml" remediation-rbac t "$adr"
  check "the RBAC of the remediation chart is the RBAC of the ADR" test "$rc" -eq 0
  rb_fails watch "ClusterRole remediation-read grants the verb watch on pods (core API group), which the ADR does not" "an extra verb is named with its resource"
  rb_fails secrets "ClusterRole remediation-read grants the verb get on secrets (core API group), which the ADR does not" "read access to Secrets is named"
  rb_fails logs "ClusterRole remediation-read grants the verb get on pods/log (core API group), which the ADR does not" "read access to logs is named"
  rb_fails patch "ClusterRole remediation-read grants the verb patch on deployments in the API group apps, which the ADR does not" "a write verb is named"
  rb_fails missing "ClusterRole remediation-read lacks the verb get on externalsecrets in the API group external-secrets.io that the ADR grants" "a missing resource is named"
  rb_fails anyname "Role remediation-kill-switch grants the verb get on configmaps (core API group), which the ADR does not" "the kill-switch Role on every ConfigMap is named"
  rb_fails extra-role "renders Role more (namespace observability), which the ADR does not have" "an extra Role is named"
  rb_fails subject "ClusterRoleBinding remediation-read binds" "a binding to another account is named"
  rb_fails roleref "RoleBinding remediation-kill-switch refers to" "a binding to another role is named"
  rb_fails urls "ClusterRole remediation-read grants non-resource URLs" "non-resource URLs are named"
  rb_fails account "Deployment/remediation runs as default, not the ADR's service account" "a Deployment under another account is named"
  printf '# The RBAC\n\nNo block here.\n' > "$rb/no-adr.md"
  contract "$rb/good.yaml" remediation-rbac t "$rb/no-adr.md"
  check "an ADR without the RBAC block fails, naming the heading" test "$rc" -eq 1 -a "$(grep -c 'no RBAC yaml block under' "$work/cout")" = 1
fi

echo "chart-contract-check.py (SLO rules)"

if [ -z "$contract_py" ]; then
  echo "  skip  no Python with PyYAML found (installing yamllint provides it)"
else
  slo="$work/slo-cases"
  rm -rf "$slo"
  mkdir -p "$slo"
  # The rendered PrometheusRule of the monitors chart is the good case; each bad case changes one thing in it.
  "$contract_py" - "$obs/slo-rules-ok.yaml" "$slo" << 'SLOPY'
import copy
import re
import sys

import yaml

src, out = sys.argv[1], sys.argv[2]
base = yaml.safe_load(open(src, encoding="utf-8"))


def rules(doc):
    return [r for g in doc["spec"]["groups"] for r in g["rules"]]


def find(doc, name, slo):
    for r in rules(doc):
        if (r.get("record") == name or r.get("alert") == name) and (r.get("labels") or {}).get("slo") == slo:
            return r
    raise KeyError(name + " " + slo)


def drop(doc, name, slo):
    for g in doc["spec"]["groups"]:
        g["rules"] = [r for r in g["rules"] if not ((r.get("record") == name or r.get("alert") == name) and r["labels"].get("slo") == slo)]


GA, GL = "gateway-availability", "gateway-latency"
cases = {}


def case(name, change):
    doc = copy.deepcopy(base)
    change(doc)
    cases[name] = doc


case("good", lambda d: None)
case("burn", lambda d: find(d, "SLOBurnRatePageFast", GA).update(expr=find(d, "SLOBurnRatePageFast", GA)["expr"].replace("14.4", "10")))
case("window", lambda d: find(d, "SLOBurnRatePageSlow", GA).update(expr=find(d, "SLOBurnRatePageSlow", GA)["expr"].replace("ratio_rate30m", "ratio_rate1h")))
case("noguard", lambda d: find(d, "SLOBurnRateTicketFast", GA).update(expr=find(d, "SLOBurnRateTicketFast", GA)["expr"].rsplit("\nand\n", 1)[0]))
case("lowguard", lambda d: find(d, "SLOBurnRatePageFast", GA).update(expr=re.sub(r">= [0-9.]+$", ">= 1", find(d, "SLOBurnRatePageFast", GA)["expr"])))
case("bucket", lambda d: find(d, "slo:sli_error:ratio_rate5m", GL).update(expr=find(d, "slo:sli_error:ratio_rate5m", GL)["expr"].replace('le="0.5"', 'le="0.3"')))
case("budget", lambda d: find(d, "slo:error_budget:ratio", GA).update(expr="vector(0.01)"))
case("norunbook", lambda d: find(d, "SLOBurnRatePageFast", GA)["annotations"].pop("runbook_url"))
case("noanchor", lambda d: find(d, "SLOBurnRatePageFast", GA)["annotations"].update(runbook_url="https://example.com/docs/runbooks/alerts.md"))
case("route", lambda d: find(d, "slo:sli_error:ratio_rate1h", GA).update(expr=find(d, "slo:sli_error:ratio_rate1h", GA)["expr"].replace("/readyz|", "")))
case("client", lambda d: find(d, "slo:sli_error:ratio_rate5m", GA).update(expr=find(d, "slo:sli_error:ratio_rate5m", GA)["expr"].replace('status!~"4.."', 'status!~"9.."')))
case("metric", lambda d: find(d, "slo:sli_error:ratio_rate1h", "notifier-delivery").update(expr=find(d, "slo:sli_error:ratio_rate1h", "notifier-delivery")["expr"].replace("messages_consumed_total", "messages_handled_total")))
case("nowindow", lambda d: drop(d, "slo:sli_error:ratio_rate2h", GA))
case("noevents", lambda d: drop(d, "slo:sli_events:increase1d", GL))
case("severity", lambda d: find(d, "SLOBurnRateTicketFast", GA)["labels"].update(severity="page"))
case("name", lambda d: find(d, "slo:sli_error:ratio_rate6h", GA).update(record="slo_sli_error_6h"))
case("range", lambda d: find(d, "slo:sli_error:ratio_rate1h", GA).update(expr=find(d, "slo:sli_error:ratio_rate1h", GA)["expr"].replace("[1h]", "[5m]")))
case("nofor", lambda d: find(d, "SLOBurnRateTicketSlow", GA).pop("for"))
case("noservice", lambda d: [r["labels"].pop("service") for r in rules(d) if r.get("alert") == "OutboxBacklog"])
case("noalert", lambda d: drop(d, "SLOBurnRatePageSlow", "notifier-delivery"))
for name, doc in cases.items():
    yaml.safe_dump(doc, open("{}/{}.yaml".format(out, name), "w", encoding="utf-8"), sort_keys=False, width=250)
SLOPY

  slo_check() {
    # slo_check CASE: run the check on one case; output in $work/cout, status in $rc.
    contract "$slo/$1.yaml" slo-rules t "$obs/slo-sources"
  }
  slo_check good
  check "the SLO rules of the monitors chart pass: every window, the four alerts per SLO with their thresholds and guard" test "$rc" -eq 0
  slo_fails() {
    # slo_fails CASE MESSAGE LABEL: the case fails and the output names the problem.
    slo_check "$1"
    if [ "$rc" -eq 1 ] && grep -qF -- "$2" "$work/cout"; then ok "$3"; else bad "$3 (exit $rc)"; fi
  }
  slo_fails burn "SLOBurnRatePageFast must compare slo:sli_error:ratio_rate1h to 14.4 x the error budget" "a fast page alert with the wrong burn rate is named"
  slo_fails window "must compare slo:sli_error:ratio_rate30m to 6 x the error budget" "an alert whose short window is not the documented one is named"
  slo_fails noguard "needs the low-traffic guard" "an alert without the minimum-traffic guard is named"
  slo_fails lowguard "has a low-traffic guard of 1, below the minimum of 3" "a guard that lets one failed request alert is named"
  slo_fails bucket 'uses le="0.3", which is not a bucket boundary' "a latency threshold that is not a bucket is named"
  slo_fails budget "do not add up to 1" "an objective and error budget that do not add up to 1 are named"
  slo_fails norunbook "needs the annotation runbook_url" "an alert without a runbook link is named"
  slo_fails noanchor "runbook_url must end in docs/runbooks/alerts.md#<anchor>" "a runbook link without an anchor is named"
  slo_fails route "without leaving out the routes /healthz, /readyz, /metrics" "a gateway selector that counts the readiness route is named"
  slo_fails client 'must leave out client errors (status!~"4..")' "an availability SLI that counts client errors is named"
  slo_fails metric "uses the metric messages_handled_total, which is not confirmed" "a metric no service defines is named"
  slo_fails nowindow "gateway-availability has no recording rule slo:sli_error:ratio_rate2h" "a missing window is named"
  slo_fails noevents "gateway-latency has no recording rule slo:sli_events:increase1d" "a missing event count is named"
  slo_fails severity "SLOBurnRateTicketFast must have severity ticket" "a ticket alert that pages is named"
  slo_fails name "does not follow slo:<what>:<unit>[_<window>]" "a recording rule outside the naming convention is named"
  slo_fails range "slo:sli_error:ratio_rate1h for gateway-availability does not use a [1h] range" "a recording rule whose name and range disagree is named"
  slo_fails nofor "needs a 'for' duration" "an alert without a for duration is named"
  slo_fails noalert "notifier-delivery has no alert SLOBurnRatePageSlow" "a missing alert is named"
  slo_fails noservice "alert OutboxBacklog (no slo) needs the label service" "an alert without the service label is named"
fi

echo "chart-contract-check.py (dashboards)"

if [ -z "$contract_py" ]; then
  echo "  skip  no Python with PyYAML found (installing yamllint provides it)"
else
  dash="$work/dash"
  rm -rf "$dash"
  mkdir -p "$dash"
  # Each case is a directory of dashboard files plus CASE.yaml, the ConfigMaps Helm would render for it.
  "$contract_py" - "$obs/dashboards" "$dash" << 'DASHPY'
import copy
import json
import os
import sys

import yaml

src, out = sys.argv[1], sys.argv[2]
good = json.load(open(src + "/ok-board.json"))


def make(name, boards, label=True, configmaps=True, stale=False):
    d = os.path.join(out, name)
    os.makedirs(d)
    docs = []
    for fname, board in boards.items():
        text = board if isinstance(board, str) else json.dumps(board, indent=2)
        with open(os.path.join(d, fname), "w") as f:
            f.write(text)
        if isinstance(board, str) or not configmaps:
            continue
        shown = copy.deepcopy(board)
        if stale:
            shown["title"] = "An older title"
        docs.append(
            {
                "apiVersion": "v1",
                "kind": "ConfigMap",
                "metadata": {
                    "name": "dashboard-" + fname[:-5],
                    "namespace": "observability",
                    "labels": {"grafana_dashboard": "1"} if label else {},
                },
                "data": {fname: json.dumps(shown)},
            }
        )
    with open(d + ".yaml", "w") as f:
        yaml.safe_dump_all(docs, f)


def changed(fn):
    board = copy.deepcopy(good)
    fn(board)
    return board


def other(uid, title):
    board = copy.deepcopy(good)
    board["uid"], board["title"] = uid, title
    return board


make("good", {"ok-board.json": good})
make("not-json", {"ok-board.json": "{not json"})
make("same-title", {"ok-board.json": good, "other.json": other("other", good["title"])})
make("wrong-uid", {"ok-board.json": changed(lambda b: b.update(uid="something-else"))})
make("fixed-uid", {"ok-board.json": changed(lambda b: b["panels"][1]["datasource"].update(uid="abc123"))})
make("string-ds", {"ok-board.json": changed(lambda b: b["panels"][1]["targets"][0].update(datasource="Prometheus"))})
make("no-variable", {"ok-board.json": changed(lambda b: b["templating"]["list"].pop(0))})
make("invented", {"ok-board.json": changed(lambda b: b["panels"][1]["targets"][0].update(expr="sum(rate(demo_invented_total[5m]))"))})
make("bad-variable", {"ok-board.json": changed(lambda b: b["templating"]["list"][1].update(query={"query": "metrics(.*)", "refId": "x"}))})
make("no-query", {"ok-board.json": changed(lambda b: b["panels"][1].update(targets=[]))})
make("no-label", {"ok-board.json": good}, label=False)
make("no-configmap", {"ok-board.json": good}, configmaps=False)
make("stale-configmap", {"ok-board.json": good}, stale=True)
logs = json.load(open(src + "/ok-logs.json"))


def logs_changed(fn):
    board = copy.deepcopy(logs)
    fn(board)
    return board


def logs_expr(board, expr):
    board["panels"][2]["targets"][0]["expr"] = expr


make("logs-good", {"ok-logs.json": logs})
make("logs-fixed-uid", {"ok-logs.json": logs_changed(lambda b: b["panels"][2]["datasource"].update(uid="loki"))})
make("logs-no-variable", {"ok-logs.json": logs_changed(lambda b: b["templating"]["list"].pop(0))})
make("logs-bad-label", {"ok-logs.json": logs_changed(lambda b: logs_expr(b, "sum(rate({namespace=~\"$namespace\", job=\"x\"} [$__auto]))"))})
make("logs-empty-selector", {"ok-logs.json": logs_changed(lambda b: logs_expr(b, "sum(rate({service_name=~\"$service\"} [$__auto]))"))})
make("logs-bad-filter-label", {"ok-logs.json": logs_changed(lambda b: logs_expr(b, "sum(rate({namespace=~\"$namespace\"} | status=\"500\" [$__auto]))"))})
make("logs-bad-group", {"ok-logs.json": logs_changed(lambda b: logs_expr(b, "sum by (host) (rate({namespace=~\"$namespace\"} [$__auto]))"))})
make("logs-unknown-variable", {"ok-logs.json": logs_changed(lambda b: logs_expr(b, "sum(rate({namespace=~\"$nope\"} [$__auto]))"))})
make("logs-search-in-quotes", {"ok-logs.json": logs_changed(lambda b: logs_expr(b, "sum(rate({namespace=~\"$namespace\"} |~ \"(?i)$search\" [$__auto]))"))})
make("logs-unclosed-backtick", {"ok-logs.json": logs_changed(lambda b: logs_expr(b, "sum(rate({namespace=~\"$namespace\"} |~ `(?i)$search [$__auto]))"))})
make("logs-unbalanced", {"ok-logs.json": logs_changed(lambda b: logs_expr(b, "sum(rate({namespace=~\"$namespace\"} [$__auto])"))})
make("logs-all-matches-empty", {"ok-logs.json": logs_changed(lambda b: b["templating"]["list"][1].update(allValue=".*"))})
make("logs-bad-variable-label", {"ok-logs.json": logs_changed(lambda b: b["templating"]["list"][2].update(query={"query": "label_values({namespace=~\"$namespace\"}, host)", "refId": "x"}))})
make("slo-recorded", {"ok-board.json": changed(lambda b: b["panels"][1]["targets"][0].update(expr="1 - slo:sli_error:ratio_rate1h{slo=\"gateway-availability\"} / slo:error_budget:ratio{slo=\"gateway-availability\"}"))})
make("slo-unknown", {"ok-board.json": changed(lambda b: b["panels"][1]["targets"][0].update(expr="slo:sli_error:ratio_rate9m{slo=\"gateway-availability\"}"))})
make("alerts-series", {"ok-board.json": changed(lambda b: b["panels"][1]["targets"][0].update(expr="count(ALERTS{alertstate=\"firing\"}) or vector(0)"))})
DASHPY

  # dash_check CASE: run the dashboard check on a case; output in $work/cout, status in $rc.
  dash_check() {
    rc=0
    "$contract_py" scripts/chart-contract-check.py dashboards t "$dash/$1" "$obs/dashboards/stack-values.yaml" "$obs/dashboards/sources.txt" < "$dash/$1.yaml" > "$work/cout" 2>&1 || rc=$?
  }

  # dash_check_rules CASE: the same, with the rendered recording rules of the monitors chart as one more source.
  dash_check_rules() {
    rc=0
    "$contract_py" scripts/chart-contract-check.py dashboards t "$dash/$1" "$obs/dashboards/stack-values.yaml" "$obs/dashboards/sources.txt" "$obs/slo-rules-ok.yaml" < "$dash/$1.yaml" > "$work/cout" 2>&1 || rc=$?
  }

  dash_check good
  check "a dashboard that follows the rules passes" test "$rc" -eq 0
  dash_check_rules slo-recorded
  check "a dashboard that uses recording rules the monitors chart renders passes" test "$rc" -eq 0
  dash_check slo-recorded
  check "the same dashboard fails when the rules are not a source" test "$rc" -eq 1
  check "and the recording rule is named" grep -q 'uses the metric slo:sli_error:ratio_rate1h, which is not confirmed' "$work/cout"
  dash_check_rules slo-unknown
  check "a dashboard that uses a recording rule nobody defines fails" test "$rc" -eq 1
  check "and the name is given" grep -q 'uses the metric slo:sli_error:ratio_rate9m, which is not confirmed' "$work/cout"
  dash_check_rules alerts-series
  check "the ALERTS series passes once it is in the confirmed list" test "$rc" -eq 0
  dash_check not-json
  check "a file that is not JSON fails" test "$rc" -eq 1
  check "and the file is named" grep -q 'ok-board.json is not valid JSON' "$work/cout"
  dash_check same-title
  check "two dashboards with the same title fail" grep -q "the title 'Example board' is also used by ok-board.json" "$work/cout"
  dash_check wrong-uid
  check "a uid that is not the file name fails" grep -q "the uid 'something-else' must equal the file name 'ok-board'" "$work/cout"
  dash_check fixed-uid
  check "a fixed data source uid fails" test "$rc" -eq 1
  check "and the message names the variable to use" grep -qF "uid: \${datasource}" "$work/cout"
  dash_check string-ds
  check "a data source given by name fails" grep -q "has the data source 'Prometheus'" "$work/cout"
  dash_check no-variable
  check "a dashboard without the data source variable fails" grep -q 'has no data source variable' "$work/cout"
  dash_check invented
  check "a metric that no source confirms fails" grep -q 'uses the metric demo_invented_total, which is not confirmed in any source' "$work/cout"
  dash_check bad-variable
  check "a variable that is not label_values fails" grep -q "the variable 'service' must be label_values" "$work/cout"
  dash_check no-query
  check "a panel without a query fails" grep -q "panel 'Requests per second' has no query" "$work/cout"
  dash_check no-label
  check "a ConfigMap without the sidecar label fails" grep -q 'does not carry the sidecar label grafana_dashboard: "1"' "$work/cout"
  dash_check no-configmap
  check "a dashboard file that no ConfigMap holds fails" grep -q 'ok-board.json is not in any rendered ConfigMap' "$work/cout"
  dash_check stale-configmap
  check "a ConfigMap whose content differs from the file fails" grep -q 'with different content than the file' "$work/cout"

  # Loki panels.
  dash_check logs-good
  check "a dashboard that queries only Loki, through the loki variable, with allowed labels, passes" test "$rc" -eq 0
  dash_check logs-fixed-uid
  check "a fixed Loki data source uid fails" grep -q "has the data source {'type': 'loki', 'uid': 'loki'}" "$work/cout"
  dash_check logs-no-variable
  check "a Loki dashboard without the loki variable fails" grep -q 'has no data source variable (name loki, type datasource, query loki)' "$work/cout"
  dash_check logs-bad-label
  check "a selector on a label that is not a log stream label fails" grep -q 'uses the label job, which is not a log stream label' "$work/cout"
  dash_check logs-empty-selector
  check "a selector whose only matcher can match the empty value fails" grep -q 'has no matcher that excludes the empty value' "$work/cout"
  dash_check logs-all-matches-empty
  check "the same when the variable's All value is .*" grep -q 'has no matcher that excludes the empty value' "$work/cout"
  dash_check logs-bad-filter-label
  check "a label filter on something that is neither a stream label nor the level fails" grep -q 'the label filter uses status' "$work/cout"
  dash_check logs-bad-group
  check "grouping by an unknown label fails" grep -q 'groups by host' "$work/cout"
  dash_check logs-unknown-variable
  check "a variable the dashboard does not define fails" grep -qF "uses \$nope, which is not a variable of the dashboard" "$work/cout"
  dash_check logs-unbalanced
  check "unbalanced brackets fail" grep -q 'unbalanced ()' "$work/cout"
  dash_check logs-search-in-quotes
  check "the search text inside a double-quoted string fails" grep -q 'search text is inside a double-quoted string' "$work/cout"
  dash_check logs-unclosed-backtick
  check "an unclosed backtick fails" grep -q 'unclosed backtick' "$work/cout"
  dash_check logs-bad-variable-label
  check "a variable that lists values of an unknown label fails" grep -q "lists values of host, which is not a log stream label" "$work/cout"
  # shellcheck disable=SC2016 # the backticks are LogQL, not command substitution
  check "the query listing fills in the variables, with All and with concrete values, and the intervals" test "$("$contract_py" scripts/chart-contract-check.py loki-queries "$dash/logs-good" | awk -F'\t' '$2 ~ /^Log volume/ {print $2 ": " $4}' | tr '\n' '|')" = 'Log volume by service (all): sum by (service_name) (rate({namespace=~".+", service_name=~".*"} |~ `(?i)` [1m]))|Log volume by service (concrete): sum by (service_name) (rate({namespace=~"shop", service_name=~"gateway|payments"} |~ `(?i)request` [1m]))|'

  # The real dashboards: valid, labelled like the sidecar expects, and built only from confirmed metrics.
  check "the metric extractor keeps metric names and drops functions, label names, variables and keywords" test "$("$contract_py" - << 'MPY'
import importlib.util
spec = importlib.util.spec_from_file_location("c", "scripts/chart-contract-check.py")
c = importlib.util.module_from_spec(spec)
spec.loader.exec_module(c)
print(" ".join(c.metrics_in('histogram_quantile(0.95, sum by (le, route) (rate(http_request_duration_seconds_bucket{route=~"$route", status="5.."}[$__rate_interval]))) / on (a) group_left (b) up or vector(0)')))
MPY
)" = "http_request_duration_seconds_bucket up"
fi

echo "chart-contract-check.py (network policies)"

if [ -z "$contract_py" ]; then
  echo "  skip  no Python with PyYAML found (installing yamllint provides it)"
else
  np="$work/netpol-cases"
  rm -rf "$np"
  mkdir -p "$np"
  # The good case is a reduced render of the policy charts; each bad case changes one thing in it.
  "$contract_py" - "$obs/netpol-ok.yaml" "$np" << 'NPPY'
import copy
import sys

import yaml

src, out = sys.argv[1], sys.argv[2]
base = list(yaml.safe_load_all(open(src, encoding="utf-8")))
WAVE = "argocd.argoproj.io/sync-wave"


def policy(docs, name):
    return next(d for d in docs if d["kind"] == "NetworkPolicy" and d["metadata"]["name"] == name)


cases = {}


def case(name, change):
    docs = copy.deepcopy(base)
    change(docs)
    cases[name] = docs


case("good", lambda d: None)
case("nodeny", lambda d: d.remove(policy(d, "default-deny")))
case("egress-only", lambda d: policy(d, "default-deny")["spec"].update(policyTypes=["Ingress"]))
case("order", lambda d: policy(d, "default-deny")["metadata"]["annotations"].update({WAVE: "-2"}))
case("world", lambda d: policy(d, "allow-dns")["spec"]["egress"][0].update(to=[{"ipBlock": {"cidr": "0.0.0.0/0"}}]))
case("wide", lambda d: policy(d, "allow-dns")["spec"]["egress"][0].update(to=[{"ipBlock": {"cidr": "10.0.0.0/0"}}]))
case("noports", lambda d: policy(d, "allow-dns")["spec"]["egress"][0].pop("ports"))
case("nopeer", lambda d: policy(d, "allow-dns")["spec"]["egress"][0].pop("to"))
case("empty", lambda d: policy(d, "allow-dns")["spec"].update(egress=[{}]))
case("uncovered", lambda d: policy(d, "default-deny")["spec"].update(podSelector={"matchLabels": {"app": "other"}}))
case("badlabel", lambda d: policy(d, "web-allow-prometheus-scrape")["spec"]["ingress"][0]["from"][0]["podSelector"]["matchLabels"].update({"app.kubernetes.io/name": "promethues"}))
case("badpod", lambda d: policy(d, "web-allow-prometheus-scrape")["spec"]["podSelector"]["matchLabels"].update({"app": "web2"}))
def internet_policy(docs, **change):
    policy = copy.deepcopy(next(d for d in docs if d["kind"] == "NetworkPolicy" and d["metadata"]["name"] == "allow-dns"))
    policy["metadata"]["name"] = "web-allow-internet-https"
    policy["metadata"]["annotations"] = {WAVE: "-2", "platform.example/internet-egress": change.get("reason", "image signature checks")}
    policy["spec"]["egress"] = [{"to": [{"ipBlock": {"cidr": "0.0.0.0/0", "except": ["192.0.2.0/24"]}}], "ports": change.get("ports", [{"protocol": "TCP", "port": 443}])}]
    if change.get("ingress"):
        policy["spec"]["policyTypes"] = ["Ingress"]
        policy["spec"]["ingress"] = [{"from": [{"ipBlock": {"cidr": "0.0.0.0/0"}}], "ports": [{"protocol": "TCP", "port": 443}]}]
        del policy["spec"]["egress"]
    docs.append(policy)


def halves(docs, reason):
    internet_policy(docs, reason=reason)
    docs[-1]["spec"]["egress"][0]["to"] = [{"ipBlock": {"cidr": "0.0.0.0/1"}}, {"ipBlock": {"cidr": "128.0.0.0/1"}}]


case("halves", lambda d: halves(d, ""))
case("halves-reason", lambda d: halves(d, "image signature checks"))
case("internet-ok", lambda d: internet_policy(d))
case("internet-noreason", lambda d: internet_policy(d, reason=""))
case("internet-ports", lambda d: internet_policy(d, ports=[{"protocol": "TCP", "port": 443}, {"protocol": "TCP", "port": 80}]))
case("internet-ingress", lambda d: internet_policy(d, ingress=True))
case("badnamespace", lambda d: policy(d, "allow-dns")["spec"]["egress"][0]["to"][0]["namespaceSelector"]["matchLabels"].update({"kubernetes.io/metadata.name": "kube-systm"}))
for name, docs in cases.items():
    yaml.safe_dump_all(docs, open("{}/{}.yaml".format(out, name), "w", encoding="utf-8"), sort_keys=False)
NPPY

  np_fails() {
    # np_fails CASE CHECK MESSAGE LABEL: the case fails and the output names the problem.
    if [ "$2" = policy-labels ]; then
      contract "$np/$1.yaml" "$2" t kube-system observability demo
    else
      contract "$np/$1.yaml" "$2" t
    fi
    if [ "$rc" -eq 1 ] && grep -qF -- "$3" "$work/cout"; then ok "$4"; else bad "$4 (exit $rc)"; fi
  }
  contract "$np/good.yaml" network-policies t
  check "policies with a default deny, allows that come first and no open range pass" test "$rc" -eq 0
  contract "$np/good.yaml" policy-labels t kube-system observability demo
  check "and every label and namespace they use is carried by a pod, a Service or a real namespace" test "$rc" -eq 0
  np_fails nodeny network-policies "there is no default deny" "a missing default deny is named"
  np_fails egress-only network-policies "there is no default deny" "a deny for ingress only is not a default deny"
  np_fails order network-policies "must have a lower sync wave than NetworkPolicy/default-deny" "an allow applied with or after the deny is named"
  np_fails world network-policies "allows the whole range 0.0.0.0/0" "an allow to every address is refused"
  np_fails wide network-policies "allows the whole range 10.0.0.0/0" "an allow to a /0 range is refused"
  np_fails halves network-policies "allows the whole range 0.0.0.0/1" "the two halves of the address space are refused like the whole"
  contract "$np/halves-reason.yaml" network-policies t
  check "and accepted with the reason of an internet egress on TCP 443" test "$rc" -eq 0
  np_fails internet-noreason network-policies "allows the whole range 0.0.0.0/0" "an internet egress without its reason is refused"
  np_fails internet-ports network-policies "allows the whole range 0.0.0.0/0" "an internet egress on more than TCP 443 is refused"
  np_fails internet-ingress network-policies "allows the whole range 0.0.0.0/0" "an ingress from every address is refused even with the reason"
  contract "$np/internet-ok.yaml" network-policies t
  check "an egress policy with the reason that allows TCP 443 to every address passes" test "$rc" -eq 0
  np_fails noports network-policies "has an egress rule without ports" "a rule without ports is named"
  np_fails nopeer network-policies "has an egress rule without a to" "a rule without a peer is named"
  np_fails empty network-policies "has an empty egress rule, which allows everything" "an empty rule is named"
  np_fails uncovered network-policies "the pods of Deployment/web are not covered by a default deny" "a workload the deny does not select is named"
  np_fails badlabel policy-labels "names pods with labels {'app.kubernetes.io/name': 'promethues'} that no pod in the manifests has" "a peer label that matches no pod is named"
  np_fails badpod policy-labels "selects pods with labels {'app': 'web2'} that no pod in the manifests has" "a policy for pods that do not exist is named"
  np_fails badnamespace policy-labels "names the namespace kube-systm" "a misspelt namespace is named"
fi

echo "network-policy-flows.py (evaluator semantics)"

if [ -z "$contract_py" ]; then
  echo "  skip  no Python with PyYAML found (installing yamllint provides it)"
else
  # Small hand-made policies against the evaluator; each case prints "ok NAME" or "bad NAME".
  "$contract_py" - << 'NPUNITPY' > "$work/npunit.out" 2>&1 || true
import importlib.util

spec = importlib.util.spec_from_file_location("flows", "scripts/network-policy-flows.py")
flows = importlib.util.module_from_spec(spec)
spec.loader.exec_module(flows)
E = flows.Endpoint
results = []


def pod(ns, name, ip, **labels):
    return E(ns + "/" + name, ns, labels, ip, True, "")


def addr(name, ip):
    return E(name, None, {}, ip, False, "")


def model(policies, namespaces=None):
    m = flows.Model()
    m.namespaces = {"a": {flows.METADATA_NAME: "a"}, "b": {flows.METADATA_NAME: "b", "team": "x"}}
    m.namespaces.update(namespaces or {})
    for i, spec in enumerate(policies):
        namespace = spec.pop("ns", "a")
        m.policies.append({"kind": "NetworkPolicy", "metadata": {"name": spec.pop("name", "p%d" % i), "namespace": namespace}, "spec": spec})
    return m


def case(name, expected, m, src, dst, port=80, protocol="TCP"):
    allowed, _ = m.evaluate(src, dst, port, protocol)
    results.append(("ok" if allowed == expected else "bad") + " " + name)


web = pod("a", "web", "10.0.0.1", app="web")
db = pod("a", "db", "10.0.0.2", app="db")
other = pod("b", "other", "10.0.1.1", app="other", tier="front")
lb = addr("lb", "192.0.2.50")

case("with no policy everything is allowed", True, model([]), web, db)
m = model([{"podSelector": {"matchLabels": {"app": "db"}}, "policyTypes": ["Ingress"]}])
case("a policy with Ingress and no rule isolates the pod for ingress", False, m, web, db)
case("and leaves its egress open", True, m, db, web)
m = model([{"podSelector": {"matchLabels": {"app": "db"}}, "policyTypes": ["Egress"]}])
case("a policy with Egress isolates egress only", False, m, db, web)
case("and leaves ingress open", True, m, web, db)
m = model([{"podSelector": {}, "egress": []}])
case("a policy without policyTypes but with an egress section isolates both directions (egress)", False, m, web, db)
case("and (ingress)", False, m, other, db)
m = model([{"podSelector": {}, "ingress": [{"from": [{"podSelector": {"matchLabels": {"app": "web"}}}]}]}])
case("a policy without policyTypes and without an egress section leaves egress open", True, m, db, other)
case("an empty podSelector selects every pod of the namespace", True, m, web, db)
case("and a pod that matches no rule is blocked", False, m, other, db)
m = model([{"podSelector": {}, "policyTypes": ["Ingress"], "ingress": [{"from": [{"podSelector": {"matchLabels": {"app": "db"}}}]}]}, {"ns": "b", "podSelector": {}, "policyTypes": ["Ingress"]}])
case("traffic inside the namespace gets no special treatment", False, m, web, db)
case("a policy of another namespace does not select the pod", True, m, db, web) if False else None

# union of policies and the AND of the two sides
db_in = lambda *peers: {"podSelector": {"matchLabels": {"app": "db"}}, "policyTypes": ["Ingress"], "ingress": [{"from": list(peers)}]}
m = model([db_in({"podSelector": {"matchLabels": {"app": "web"}}}), db_in({"podSelector": {"matchLabels": {"app": "cache"}}})])
cache = pod("a", "cache", "10.0.0.3", app="cache")
case("the rules of two policies are added up (first)", True, m, web, db)
case("the rules of two policies are added up (second)", True, m, cache, db)
case("a pod named by neither is blocked", False, m, other, db)
m = model([db_in({"podSelector": {"matchLabels": {"app": "web"}}}), {"podSelector": {"matchLabels": {"app": "web"}}, "policyTypes": ["Egress"]}])
case("the source egress can block what the destination ingress allows", False, m, web, db)
m = model([{"podSelector": {"matchLabels": {"app": "web"}}, "policyTypes": ["Egress"], "egress": [{"to": [{"podSelector": {"matchLabels": {"app": "db"}}}]}]}, {"podSelector": {"matchLabels": {"app": "db"}}, "policyTypes": ["Ingress"]}])
case("the destination ingress can block what the source egress allows", False, m, web, db)
m = model([{"podSelector": {"matchLabels": {"app": "web"}}, "policyTypes": ["Egress"], "egress": [{"to": [{"podSelector": {"matchLabels": {"app": "db"}}}]}]}, db_in({"podSelector": {"matchLabels": {"app": "web"}}})])
case("both sides allowing is an allow", True, m, web, db)

# selectors
sel = lambda s: model([db_in({"podSelector": s})])
case("matchExpressions In selects a value in the list", True, sel({"matchExpressions": [{"key": "app", "operator": "In", "values": ["web", "x"]}]}), web, db)
case("matchExpressions In does not select another value", False, sel({"matchExpressions": [{"key": "app", "operator": "In", "values": ["x"]}]}), web, db)
case("matchExpressions NotIn selects a value outside the list", True, sel({"matchExpressions": [{"key": "app", "operator": "NotIn", "values": ["x"]}]}), web, db)
case("matchExpressions NotIn does not select a value in the list", False, sel({"matchExpressions": [{"key": "app", "operator": "NotIn", "values": ["web"]}]}), web, db)
case("matchExpressions Exists needs the key", True, sel({"matchExpressions": [{"key": "app", "operator": "Exists"}]}), web, db)
case("matchExpressions DoesNotExist refuses the key", False, sel({"matchExpressions": [{"key": "app", "operator": "DoesNotExist"}]}), web, db)
case("matchLabels and matchExpressions must both hold", False, sel({"matchLabels": {"app": "web"}, "matchExpressions": [{"key": "tier", "operator": "Exists"}]}), web, db)

# namespaces
case("a podSelector alone does not reach into another namespace", False, sel({"matchLabels": {"app": "other"}}), other, db)
nsel = lambda peer, **kw: model([db_in(peer)], **kw)
case("a namespaceSelector alone selects every pod of the namespace (by name label)", True, nsel({"namespaceSelector": {"matchLabels": {flows.METADATA_NAME: "b"}}}), other, db)
case("and not the pods of another namespace", False, nsel({"namespaceSelector": {"matchLabels": {flows.METADATA_NAME: "b"}}}), web, db)
case("a namespaceSelector uses the other labels of the namespace", True, nsel({"namespaceSelector": {"matchLabels": {"team": "x"}}}), other, db)
case("an empty namespaceSelector selects every namespace", True, nsel({"namespaceSelector": {}}), other, db)
both = {"namespaceSelector": {"matchLabels": {flows.METADATA_NAME: "b"}}, "podSelector": {"matchLabels": {"app": "other"}}}
case("a namespaceSelector and a podSelector in one peer must both match", True, nsel(both), other, db)
case("in one peer a pod of the right namespace with the wrong label is blocked", False, nsel(both), pod("b", "x", "10.0.1.2", app="x"), db)
case("in one peer a pod with the right label in the wrong namespace is blocked", False, nsel(both), pod("a", "y", "10.0.0.9", app="other"), db)
two = [{"namespaceSelector": {"matchLabels": {flows.METADATA_NAME: "b"}}}, {"podSelector": {"matchLabels": {"app": "other"}}}]
m2 = model([db_in(*two)])
case("as two peers they add up (any pod of b)", True, m2, pod("b", "x", "10.0.1.2", app="x"), db)
case("as two peers they add up (the labelled pod of a)", True, m2, pod("a", "y", "10.0.0.9", app="other"), db)

# addresses
ipb = lambda block: model([db_in({"ipBlock": block})])
case("an ipBlock matches an address in the range", True, ipb({"cidr": "192.0.2.0/24"}), lb, db)
case("an ipBlock does not match an address outside the range", False, ipb({"cidr": "198.51.100.0/24"}), lb, db)
case("an ipBlock keeps out an excepted address", False, ipb({"cidr": "192.0.2.0/24", "except": ["192.0.2.48/28"]}), lb, db)
case("an ipBlock keeps in an address next to the exception", True, ipb({"cidr": "192.0.2.0/24", "except": ["192.0.2.0/28"]}), lb, db)
case("an ipBlock also matches the address of a pod", True, ipb({"cidr": "10.0.1.0/24"}), other, db)
case("a podSelector never matches an address that is not a pod", False, sel({"matchLabels": {"app": "web"}}), lb, db)
eg = lambda block: model([{"podSelector": {"matchLabels": {"app": "web"}}, "policyTypes": ["Egress"], "egress": [{"to": [{"ipBlock": block}], "ports": [{"protocol": "TCP", "port": 443}]}]}])
case("an egress ipBlock lets the source reach an address outside the cluster", True, eg({"cidr": "192.0.2.0/24"}), web, lb, 443)
case("and only on the listed port", False, eg({"cidr": "192.0.2.0/24"}), web, lb, 80)
case("and not another address", False, eg({"cidr": "192.0.2.0/24"}), web, addr("net", "198.51.100.7"), 443)

# ports
pp = lambda ports: model([{"podSelector": {"matchLabels": {"app": "db"}}, "policyTypes": ["Ingress"], "ingress": [{"from": [{"podSelector": {}}], "ports": ports}]}])
case("a rule without ports allows every port", True, pp(None), web, db, 5432)
case("a rule with an empty ports list allows every port", True, pp([]), web, db, 5432)
case("a port allows that port", True, pp([{"protocol": "TCP", "port": 5432}]), web, db, 5432)
case("and not another port", False, pp([{"protocol": "TCP", "port": 5432}]), web, db, 5433)
case("the protocol is TCP when not given", True, pp([{"port": 5432}]), web, db, 5432, "TCP")
case("and a UDP flow is not allowed by it", False, pp([{"port": 5432}]), web, db, 5432, "UDP")
case("UDP is allowed when listed", True, pp([{"protocol": "UDP", "port": 53}]), web, db, 53, "UDP")
case("endPort includes both ends of the range (start)", True, pp([{"protocol": "TCP", "port": 35672, "endPort": 35682}]), web, db, 35672)
case("endPort includes both ends of the range (end)", True, pp([{"protocol": "TCP", "port": 35672, "endPort": 35682}]), web, db, 35682)
case("endPort excludes the port after the range", False, pp([{"protocol": "TCP", "port": 35672, "endPort": 35682}]), web, db, 35683)
case("a port entry without a number allows every port of the protocol", True, pp([{"protocol": "TCP"}]), web, db, 9999)

# from and to lists
fl = lambda rule: model([{"podSelector": {"matchLabels": {"app": "db"}}, "policyTypes": ["Ingress"], "ingress": [rule]}])
case("a rule without from allows every peer", True, fl({"ports": [{"port": 80}]}), other, db)
case("a rule with an empty from list allows every peer", True, fl({"from": [], "ports": [{"port": 80}]}), other, db)
case("an empty rule allows everything", True, fl({}), lb, db, 1234)
case("an empty rule list allows nothing", False, model([{"podSelector": {}, "policyTypes": ["Ingress"], "ingress": []}]), web, db)

# connections through a Service: the egress side sees the ClusterIP, the ingress side the pod
def case_via(name, expected, m, src, dst, via, port=80):
    m.cluster_ips[dst.key] = flows.ipaddress.ip_address("203.0.113.9")
    allowed, _ = m.evaluate(src, dst, port, "TCP", via)
    results.append(("ok" if allowed == expected else "bad") + " " + name)


def egress_to(peers, port=80):
    return {"podSelector": {"matchLabels": {"app": "web"}}, "policyTypes": ["Egress"], "egress": [{"to": peers, "ports": [{"protocol": "TCP", "port": port}]}]}


db_peer = {"podSelector": {"matchLabels": {"app": "db"}}}
svc_peer = {"ipBlock": {"cidr": "203.0.113.0/24"}}
case_via("an egress rule that names the pods does not let a connection through their Service", False, model([egress_to([db_peer])]), web, db, "service")
case_via("and lets a connection to the pod address through", True, model([egress_to([db_peer])]), web, db, "pod")
case_via("an egress rule for the Service range lets a connection through the Service", True, model([egress_to([svc_peer])]), web, db, "service")
case_via("and not a connection to the pod address, which is outside that range", False, model([egress_to([svc_peer])]), web, db, "pod")
case_via("the Service range on another port is no use", False, model([egress_to([svc_peer], 443)]), web, db, "service")
case_via("both peers cover both ways", True, model([egress_to([db_peer, svc_peer])]), web, db, "service")
case_via("both peers cover both ways (pod address)", True, model([egress_to([db_peer, svc_peer])]), web, db, "pod")
only_web = {"podSelector": {"matchLabels": {"app": "db"}}, "policyTypes": ["Ingress"], "ingress": [{"from": [{"podSelector": {"matchLabels": {"app": "web"}}}]}]}
case_via("through a Service the ingress of the destination is matched against the source pod (allowed)", True, model([egress_to([svc_peer]), only_web]), web, db, "service")
case_via("through a Service the ingress of the destination is matched against the source pod (refused)", False, model([egress_to([svc_peer]), only_web]), pod("a", "cache", "10.0.0.3", app="cache"), db, "service")
open_egress = model([only_web, {"podSelector": {"matchLabels": {"app": "cache"}}, "policyTypes": ["Egress"], "egress": [{"to": [svc_peer]}]}])
case_via("an open egress to the Service range does not open a destination that refuses the source", False, open_egress, pod("a", "cache", "10.0.0.3", app="cache"), db, "service")
case_via("an address that is not a pod is refused by the ingress of the destination", False, model([only_web]), lb, db, "service")
case_via("an ipBlock for the Service range also reaches a destination that is not a pod", True, model([egress_to([svc_peer])]), web, addr("api", "203.0.113.1"), "pod")

# GKE Dataplane V2: the policy sees the pod behind a Service, and an ipBlock never matches a pod or a Service
GKE = flows.GKE_DATAPLANE_V2


def gke(name, expected, policies, src, dst, via="service", port=80, node_blocks=False):
    m = model(policies)
    m.dataplane = GKE
    m.cluster_ips[dst.key] = flows.ipaddress.ip_address("203.0.113.9")
    allowed, _ = m.evaluate(src, dst, port, "TCP", via, node_blocks)
    results.append(("ok" if allowed == expected else "bad") + " gke-dataplane-v2: " + name)


control_plane = addr("control-plane", "198.51.100.18")
api_service = E("api", None, {}, "203.0.113.1", False, "", "service")
node = E("node", None, {}, "192.0.2.20", False, "", "node")
block = lambda cidr, *excepted: {"ipBlock": {"cidr": cidr, **({"except": list(excepted)} if excepted else {})}}
gke("an egress rule that names the pods lets a connection through their Service", True, [egress_to([db_peer])], web, db)
gke("and a connection to the pod address", True, [egress_to([db_peer])], web, db, "pod")
gke("a rule for the Service range alone does not let a connection through the Service", False, [egress_to([svc_peer])], web, db)
gke("a rule for the range the pods are in does not reach a pod", False, [egress_to([block("10.0.0.0/8")])], web, db, "pod")
gke("not even a rule for every address reaches a pod", False, [egress_to([block("0.0.0.0/0")])], web, db)
gke("and a rule for every address does not let a pod in", False, [db_in(block("0.0.0.0/0"))], other, db, "pod")
gke("the pod selector still has to name the right pod", False, [egress_to([{"podSelector": {"matchLabels": {"app": "x"}}}])], web, db)
gke("the ingress of the destination is matched against the source pod (allowed)", True, [egress_to([db_peer]), only_web], web, db)
gke("the ingress of the destination is matched against the source pod (refused)", False, [only_web], other, db)
gke("an ipBlock does not match a Service address that is not a pod", False, [egress_to([svc_peer])], web, api_service, "pod")
gke("an ipBlock for the control plane range reaches the control plane", True, [egress_to([block("198.51.100.16/28")], 443)], web, control_plane, "pod", 443)
gke("on the listed port only", False, [egress_to([block("198.51.100.16/28")], 443)], web, control_plane, "pod", 80)
gke("and the exceptions of an ipBlock hold for it", False, [egress_to([block("0.0.0.0/0", "198.51.100.16/28")], 443)], web, control_plane, "pod", 443)
gke("an ipBlock lets a load balancer or a health check in", True, [db_in(block("192.0.2.48/28"))], lb, db, "pod")
gke("an ipBlock is not counted on to reach a node", False, [egress_to([block("192.0.2.0/24")], 10250)], web, node, "pod", 10250)
gke("a pod selector does not name a node", False, [egress_to([{"namespaceSelector": {}}], 10250)], web, node, "pod", 10250)
no_peer = {"podSelector": {"matchLabels": {"app": "web"}}, "policyTypes": ["Egress"], "egress": [{"ports": [{"protocol": "TCP", "port": 10250}]}]}
gke("a rule with a port and no peer reaches a node", True, [no_peer], web, node, "pod", 10250)
gke("on that port only", False, [no_peer], web, node, "pod", 22)
gke("in the unfavourable reading an ipBlock that holds the node reaches it", True, [egress_to([block("192.0.2.0/24")], 10250)], web, node, "pod", 10250, True)
gke("and an exception does not take the node out", True, [egress_to([block("0.0.0.0/0", "192.0.2.0/24")], 443)], web, node, "pod", 443, True)
gke("while a range without the node does not reach it", False, [egress_to([block("198.51.100.0/24")], 443)], web, node, "pod", 443, True)


# the matrix for a dataplane
def refused(what, matrix, dataplane):
    try:
        flows.matrix_for(matrix, dataplane)
        results.append("bad " + what)
    except flows.ModelError:
        results.append("ok " + what)


small = {
    "vpcCidr": "192.0.2.0/24",
    "serviceCidr": "203.0.113.0/24",
    "enforced": ["a", "b"],
    "endpoints": {"api": {"ip": "203.0.113.1", "kind": "service"}, "node": {"ip": "192.0.2.20", "kind": "node"}},
    "pods": [{"name": "a/web", "labels": {"app": "web"}}, {"name": "b/other", "labels": {"app": "other"}}, {"name": "c/x", "labels": {"app": "x"}}],
    "dataplanes": {GKE: {"enforced": ["a"], "endpoints": {"api": {"ip": "198.51.100.18"}}, "pods": [{"name": "c/cache", "labels": {"app": "cache"}}], "names": {"cache": "c/cache"}}},
    "flows": [
        {"from": "a/web", "to": "api", "port": 443, "expect": "allow"},
        {"from": "b/other", "to": "c/x", "port": 80, "expect": "deny"},
        {"from": "a/web", "to": "cache", "port": 53, "expect": "allow", "via": "service", "dataplanes": [GKE]},
        {"from": "a/web", "to": "node", "port": 443, "expect": "deny"},
    ],
}
expanded = lambda dataplane: [f[:2] for f in flows.expand_flows(flows.matrix_for(small, dataplane), "data")]
truth = lambda name, value: results.append(("ok" if value else "bad") + " " + name)
truth("a row for one dataplane is left out of the other, and nothing else changes for aws-vpc-cni", expanded(flows.AWS_VPC_CNI) == [("a/web", "api"), ("b/other", "c/x"), ("a/web", "node")])
truth("on GKE a flow between namespaces without policies for it is left out", expanded(GKE) == [("a/web", "api"), ("a/web", "cache"), ("a/web", "node")])
truth("the pods and addresses of a dataplane are added for it only", "c/cache" not in flows.build_model([], flows.matrix_for(small, flows.AWS_VPC_CNI))[0].endpoints and str(flows.build_model([], flows.matrix_for(small, GKE), GKE)[0].endpoints["api"].ip) == "198.51.100.18")
refused("an unknown dataplane is refused", small, "calico")
refused("a flow for an unknown dataplane is refused", {**small, "flows": [{"dataplanes": ["gke"]}]}, GKE)


def small_policies(cidr, *excepted):
    peers = [block(cidr, *excepted), {"namespaceSelector": {"matchLabels": {flows.METADATA_NAME: "c"}}}]
    ports = [{"protocol": "TCP", "port": 443}, {"protocol": "TCP", "port": 53}]
    return [{"kind": "NetworkPolicy", "metadata": {"name": "p", "namespace": "a"}, "spec": {"podSelector": {}, "policyTypes": ["Ingress", "Egress"], "egress": [{"to": peers, "ports": ports}]}}]


truth("the control plane range satisfies the small matrix on GKE", not flows.run(small, small_policies("198.51.100.16/28"), "data", GKE)[0])
truth("a denied flow to a node fails when an ipBlock may reach it, exception or not", "flow a/web -> node:443/TCP should be denied but is allowed" in "\n".join(flows.run(small, small_policies("0.0.0.0/0", "192.0.2.0/24"), "data", GKE)[0]))

# unsupported input stops the check
try:
    pp([{"protocol": "TCP", "port": "http"}]).evaluate(web, db, 80, "TCP")
    results.append("bad a named port is refused")
except flows.ModelError:
    results.append("ok a named port is refused")
for line in results:
    print(line)
NPUNITPY
  while IFS= read -r line; do
    case "$line" in
      "ok "*) ok "${line#ok }" ;;
      "bad "*) bad "${line#bad }" ;;
      *) bad "evaluator unit cases: $line" ;;
    esac
  done < "$work/npunit.out"
fi

echo "network-policy-flows.py (the real policies, mutated)"

if [ -z "$contract_py" ] || ! command -v helm > /dev/null 2>&1; then
  echo "  skip  needs helm and a Python with PyYAML"
else
  # The local charts only (no downloaded dependencies): the services, and the two policy charts. The other pods are the
  # ones the matrix declares.
  npm="$work/npmut"
  rm -rf "$npm"
  mkdir -p "$npm"
  for svc in gateway orders payments notifier; do
    helm template "$svc" deploy/helm/service --namespace shop -f deploy/helm/values/images.yaml -f "deploy/helm/values/$svc.yaml" -f "deploy/helm/values/$svc-data.yaml" --set networkPolicy.serviceCidr=203.0.113.0/24 > "$npm/shop-$svc.yaml" 2> /dev/null || true
  done
  helm template data-network-policies platform/data/network-policies --namespace data -f platform/data/network-policies/ci/aws-params.yaml > "$npm/data.yaml" 2> /dev/null || true
  helm template observability-network-policies platform/observability/network-policies --namespace observability -f platform/observability/network-policies/ci/aws-params.yaml > "$npm/observability.yaml" 2> /dev/null || true
  helm template policy-network-policies platform/security/network-policies --namespace kyverno -f platform/security/network-policies/ci/aws-params.yaml > "$npm/kyverno.yaml" 2> /dev/null || true
  helm template eso-network-policies platform/security/external-secrets-network-policies --namespace external-secrets -f platform/security/external-secrets-network-policies/ci/aws-params.yaml > "$npm/external-secrets.yaml" 2> /dev/null || true
  helm template delivery-network-policies platform/delivery/argo-rollouts-network-policies --namespace argo-rollouts -f platform/delivery/argo-rollouts-network-policies/ci/aws-params.yaml > "$npm/argo-rollouts.yaml" 2> /dev/null || true
  "$contract_py" - "$npm" << 'NPMUTPY' > "$npm/results.out" 2>&1 || true
import copy
import importlib.util
import sys

import yaml

d = sys.argv[1]
spec = importlib.util.spec_from_file_location("flows", "scripts/network-policy-flows.py")
flows = importlib.util.module_from_spec(spec)
spec.loader.exec_module(flows)
matrix = yaml.safe_load(open("scripts/tests/fixtures/network-policies/flows.yaml", encoding="utf-8"))
entries = [("shop", d + "/shop-" + s + ".yaml") for s in ("gateway", "orders", "payments", "notifier")]
entries += [("data", d + "/data.yaml"), ("observability", d + "/observability.yaml"), ("kyverno", d + "/kyverno.yaml"), ("external-secrets", d + "/external-secrets.yaml"), ("argo-rollouts", d + "/argo-rollouts.yaml")]
base = flows.load_manifests(entries)
results = []


def policy(docs, name, namespace=None):
    for doc in docs:
        if doc["kind"] == "NetworkPolicy" and doc["metadata"]["name"] == name and namespace in (None, doc["metadata"]["namespace"]):
            return doc
    raise KeyError(name)


def run(change):
    docs = copy.deepcopy(base)
    change(docs)
    return flows.run(matrix, docs, "data")[0]


def drop(name, namespace=None):
    return lambda docs: docs.remove(policy(docs, name, namespace))


def expect(label, change, *fragments):
    problems = run(change)
    text = "\n".join(problems)
    good = bool(problems) and all(f in text for f in fragments)
    results.append(("ok " if good else "bad ") + label + ("" if good else " (got: %s)" % (text.replace("\n", " | ")[:600] or "no problem")))


problems = run(lambda docs: None)
results.append(("ok " if not problems else "bad ") + "the rendered policies satisfy every flow of the matrix" + ("" if not problems else ": " + problems[0]))
expect("removing the allow from orders to payments breaks an allowed flow", drop("orders-allow-to-payments"), "flow orders -> payments:8082/TCP through the Service should be allowed but is blocked", "egress of shop/orders")
expect("removing the ingress allow of PostgreSQL breaks an allowed flow", drop("postgres-allow-from-services"), "flow orders -> postgres:5432/TCP through the Service should be allowed but is blocked", "ingress of data/platform-pg-1")
expect("removing the DNS allow of the namespace breaks every DNS flow", drop("allow-dns", "observability"), "should be allowed but is blocked", "egress of observability/")
expect("removing the Prometheus scrape allow of a service breaks the scrape", drop("gateway-allow-prometheus-scrape"), "flow prometheus -> gateway:8080/TCP should be allowed but is blocked", "ingress of shop/gateway")


def open_valkey(docs):
    del policy(docs, "valkey-allow-from-services")["spec"]["ingress"][0]["from"]


expect("an allow rule without from breaks a denied flow (the source has no egress policy; the AND of both sides holds the others)", open_valkey, "flow internet -> valkey:6379/TCP should be denied but is allowed", "ingress of data/platform-valkey allowed by valkey-allow-from-services")


def open_rabbitmq(docs):
    policy(docs, "rabbitmq-allow-from-services")["spec"]["ingress"].append({})


expect("an empty ingress rule breaks a denied flow", open_rabbitmq, "flow internet -> rabbitmq:5672/TCP should be denied but is allowed")
expect("removing the default deny of the data namespace lets a new pod through", drop("default-deny", "data"), "flow internet -> data-stray:8080/TCP should be denied but is allowed", "ingress of data/stray open: no policy isolates it")
expect("removing the default deny of the observability namespace lets a new pod through", drop("default-deny", "observability"), "flow vpc-client -> obs-stray:3000/TCP should be denied but is allowed", "ingress of observability/stray open: no policy isolates it")


def change_port(docs):
    policy(docs, "orders-allow-to-payments")["spec"]["egress"][0]["ports"][0]["port"] = 8083


expect("changing the port of an allow breaks the allowed flow", change_port, "flow orders -> payments:8082/TCP through the Service should be allowed but is blocked")


def wrong_namespace(docs):
    policy(docs, "orders-allow-prometheus-scrape")["spec"]["ingress"][0]["from"][0]["namespaceSelector"]["matchLabels"]["kubernetes.io/metadata.name"] = "monitoring"


expect("a namespace that does not exist breaks the allowed flow", wrong_namespace, "flow prometheus -> orders:8081/TCP should be allowed but is blocked")


def everyone_to_internet(docs):
    policy(docs, "allow-dns", "data")["spec"]["egress"].append({"to": [{"ipBlock": {"cidr": "0.0.0.0/0"}}]})


expect("a rule open to every address breaks the denied flows to the internet", everyone_to_internet, "flow postgres -> internet:443/TCP should be denied but is allowed")

def without_service_peer(name, namespace=None):
    def change(docs):
        for rule in policy(docs, name, namespace)["spec"]["egress"]:
            rule["to"] = [peer for peer in rule["to"] if "ipBlock" not in peer]
    return change


expect(
    "egress to a Service by pod selector only breaks the flow through the Service (shop)",
    without_service_peer("orders-allow-to-payments"),
    "flow orders -> payments:8082/TCP through the Service should be allowed but is blocked",
    "egress of shop/orders blocked",
)
expect(
    "egress to a Service by pod selector only breaks the flow through the Service (observability)",
    without_service_peer("grafana-allow-to-loki", "observability"),
    "flow grafana -> loki:3100/TCP through the Service should be allowed but is blocked",
)
expect("DNS by pod selector only breaks name resolution through the DNS Service", without_service_peer("allow-dns", "data"), "flow postgres -> coredns:53/UDP through the Service should be allowed but is blocked")
expect("DNS by pod selector only breaks name resolution in the shop", without_service_peer("orders-allow-dns"), "flow orders -> coredns:53/UDP through the Service should be allowed but is blocked")


def old_api_rule(docs):
    policy(docs, "allow-kube-api-postgres", "data")["spec"]["egress"][0]["to"][0]["ipBlock"]["cidr"] = matrix["vpcCidr"]


expect("the old API rule (443 to the VPC range) no longer reaches the API server", old_api_rule, "flow postgres -> api-server:443/TCP should be allowed but is blocked")


def old_api_rule_observability(docs):
    policy(docs, "allow-kube-api-grafana", "observability")["spec"]["egress"][0]["to"][0]["ipBlock"]["cidr"] = matrix["vpcCidr"]


expect("and the same in the observability namespace", old_api_rule_observability, "flow grafana -> api-server:443/TCP should be allowed but is blocked")


def open_valkey_ports(docs):
    del policy(docs, "valkey-allow-from-services")["spec"]["ingress"][0]["ports"]


expect(
    "an ingress rule without ports lets a flow through the Service range that the destination should refuse",
    open_valkey_ports,
    "flow orders -> valkey:5432/TCP through the Service should be denied but is allowed",
    "ingress of data/platform-valkey allowed by valkey-allow-from-services",
)


def whole_service_range(docs):
    policy(docs, "orders-allow-dns")["spec"]["egress"][0].pop("ports")


expect("an egress rule to the Service range on every port opens what the destinations must refuse", whole_service_range, "should be denied but is allowed")

def kyverno_without_ipblock_rule(docs):
    policy(docs, "allow-kube-api-admission", "kyverno")["spec"]["egress"][0]["to"][0]["ipBlock"]["cidr"] = matrix["vpcCidr"]


expect("the old API rule (443 to the VPC range) no longer reaches the API server from the kyverno namespace", kyverno_without_ipblock_rule, "flow kyverno-admission -> api-server:443/TCP should be allowed but is blocked")
expect("removing the webhook rule breaks the call of the API server", drop("admission-allow-webhook-from-api-server", "kyverno"), "flow api-server-eni -> kyverno-admission:9443/TCP should be allowed but is blocked", "ingress of kyverno/kyverno-admission-controller")
expect("removing the scrape rule of a controller breaks the metrics flow", drop("reports-allow-prometheus-scrape", "kyverno"), "flow prometheus -> kyverno-reports:8000/TCP should be allowed but is blocked")
expect("removing the egress to Kyverno from the observability policies breaks the scrape", drop("prometheus-allow-to-kyverno", "observability"), "flow prometheus -> kyverno-background:8000/TCP should be allowed but is blocked", "egress of observability/")
expect("removing the default deny of the kyverno namespace lets a new pod through", drop("default-deny", "kyverno"), "flow internet -> kyverno-stray:8000/TCP should be denied but is allowed", "ingress of kyverno/stray open: no policy isolates it")


def webhook_open_to_all(docs):
    policy(docs, "admission-allow-webhook-from-api-server", "kyverno")["spec"]["ingress"][0]["from"][0]["ipBlock"]["cidr"] = "0.0.0.0/0"


expect("a webhook port open to every address lets the internet in", webhook_open_to_all, "flow internet -> kyverno-admission:9443/TCP should be denied but is allowed")


def internet_without_except(docs):
    policy(docs, "admission-allow-internet-https", "kyverno")["spec"]["egress"][0]["to"][0]["ipBlock"].pop("except")


expect("an internet rule that does not leave out the VPC range reaches the API server addresses", internet_without_except, "flow kyverno-admission -> api-server-eni:443/TCP should be denied but is allowed")


def internet_for_background(docs):
    policy(docs, "admission-allow-internet-https", "kyverno")["spec"]["podSelector"]["matchLabels"]["app.kubernetes.io/component"] = "background-controller"


expect("an internet rule given to another controller is found", internet_for_background, "flow kyverno-background -> internet:443/TCP should be denied but is allowed")


def internet_on_all_ports(docs):
    policy(docs, "admission-allow-internet-https", "kyverno")["spec"]["egress"][0].pop("ports")


expect("an internet rule without ports opens more than 443", internet_on_all_ports, "flow kyverno-admission -> internet:80/TCP should be denied but is allowed")


expect("removing the webhook rule of the External Secrets Operator breaks the call of the API server", drop("webhook-allow-webhook-from-api-server", "external-secrets"), "flow api-server-eni -> eso-webhook:10250/TCP should be allowed but is blocked", "ingress of external-secrets/external-secrets-webhook")
expect("removing the scrape rule of the controller breaks the metrics flow", drop("controller-allow-prometheus-scrape", "external-secrets"), "flow prometheus -> eso-controller:8080/TCP should be allowed but is blocked")
expect("removing the egress to the operator from the observability policies breaks the scrape", drop("prometheus-allow-to-external-secrets", "observability"), "flow prometheus -> eso-webhook:8080/TCP should be allowed but is blocked", "egress of observability/")
expect("removing the API rule of the controller breaks its calls to the API", drop("allow-kube-api-controller", "external-secrets"), "flow eso-controller -> api-server:443/TCP should be allowed but is blocked")
expect("removing the internet rule of the controller breaks its calls to AWS", drop("controller-allow-internet-https", "external-secrets"), "flow eso-controller -> internet:443/TCP should be allowed but is blocked")
expect("removing the default deny of the external-secrets namespace lets a new pod through", drop("default-deny", "external-secrets"), "flow internet -> eso-stray:8080/TCP should be denied but is allowed", "ingress of external-secrets/stray open: no policy isolates it")


def eso_webhook_open_to_all(docs):
    policy(docs, "webhook-allow-webhook-from-api-server", "external-secrets")["spec"]["ingress"][0]["from"][0]["ipBlock"]["cidr"] = "0.0.0.0/0"


expect("a webhook port open to every address lets the internet in", eso_webhook_open_to_all, "flow internet -> eso-webhook:10250/TCP should be denied but is allowed")


def eso_internet_for_webhook(docs):
    policy(docs, "controller-allow-internet-https", "external-secrets")["spec"]["podSelector"]["matchLabels"]["app.kubernetes.io/name"] = "external-secrets-webhook"


expect("an internet rule given to the webhook is found", eso_internet_for_webhook, "flow eso-webhook -> internet:443/TCP should be denied but is allowed")


def eso_internet_without_except(docs):
    policy(docs, "controller-allow-internet-https", "external-secrets")["spec"]["egress"][0]["to"][0]["ipBlock"].pop("except")


expect("an internet rule that does not leave out the VPC range reaches the API server addresses", eso_internet_without_except, "flow eso-controller -> api-server-eni:443/TCP should be denied but is allowed")
for line in results:
    print(line)
NPMUTPY
  while IFS= read -r line; do
    case "$line" in
      "ok "*) ok "${line#ok }" ;;
      "bad "*) bad "${line#bad }" ;;
      *) bad "mutation cases: $line" ;;
    esac
  done < "$npm/results.out"

  # The services and the platform namespaces as they render for GKE, against the same matrix in the gke-dataplane-v2 mode.
  for svc in gateway orders payments notifier; do
    helm template "$svc" deploy/helm/service --namespace shop -f deploy/helm/values/images.yaml -f "deploy/helm/values/$svc.yaml" -f "deploy/helm/values/$svc-data.yaml" -f deploy/helm/values/cloud-gcp.yaml -f deploy/helm/service/ci/gcp-params.yaml > "$npm/gke-$svc.yaml" 2> /dev/null || true
  done
  for entry in data:data observability:observability security:kyverno delivery:argo-rollouts; do
    chart="platform/${entry%%:*}/network-policies"
    [ "${entry%%:*}" != delivery ] || chart=platform/delivery/argo-rollouts-network-policies
    ns="${entry#*:}"
    helm template check "$chart" --namespace "$ns" -f "$chart/values-gcp.yaml" -f "$chart/ci/gcp-params.yaml" > "$npm/gke-$ns.yaml" 2> /dev/null || true
    helm template check "$chart" --namespace "$ns" -f "$chart/ci/aws-params.yaml" > "$npm/aws-default.yaml" 2> /dev/null || true
    helm template check "$chart" --namespace "$ns" -f "$chart/values-aws.yaml" -f "$chart/ci/aws-params.yaml" > "$npm/aws-file.yaml" 2> /dev/null || true
    check "$chart: the aws value file is the default" test -s "$npm/aws-file.yaml" -a "$(cksum < "$npm/aws-default.yaml")" = "$(cksum < "$npm/aws-file.yaml")"
    helm template check "$chart" -f "$chart/values-gcp.yaml" --set vpcCidr=192.0.2.0/24 --set serviceCidr=203.0.113.0/24 > "$npm/nocp.out" 2>&1 || true
    check "$chart: with cloud gcp it needs the control plane range and says so" grep -q 'controlPlaneCidr must be set with cloud: gcp' "$npm/nocp.out"
    helm template check "$chart" -f "$chart/ci/gcp-params.yaml" --set cloud=other > "$npm/cloud.out" 2>&1 || true
    check "$chart: another cloud is refused" grep -q 'cloud must be aws or gcp, got "other"' "$npm/cloud.out"
  done
  "$contract_py" - "$npm" << 'NPGKEPY' > "$npm/gke-results.out" 2>&1 || true
import copy
import importlib.util
import sys

import yaml

d = sys.argv[1]
spec = importlib.util.spec_from_file_location("flows", "scripts/network-policy-flows.py")
flows = importlib.util.module_from_spec(spec)
spec.loader.exec_module(flows)
matrix = yaml.safe_load(open("scripts/tests/fixtures/network-policies/flows.yaml", encoding="utf-8"))
SERVICES = ("gateway", "orders", "payments", "notifier")
PLATFORM = ("data", "observability", "kyverno", "argo-rollouts")
platform = [(n, "%s/gke-%s.yaml" % (d, n)) for n in PLATFORM]
gcp = flows.load_manifests([("shop", "%s/gke-%s.yaml" % (d, s)) for s in SERVICES] + platform)
aws = flows.load_manifests([("shop", "%s/shop-%s.yaml" % (d, s)) for s in SERVICES] + platform)
eks_platform = flows.load_manifests([("shop", "%s/gke-%s.yaml" % (d, s)) for s in SERVICES] + [(n, "%s/%s.yaml" % (d, n)) for n in PLATFORM])
CONTROL_PLANE = {"ipBlock": {"cidr": "198.51.100.16/28"}}
SERVICE_RANGE = {"ipBlock": {"cidr": matrix["serviceCidr"]}}


def policy(docs, name, namespace=None):
    return next(x for x in docs if x["kind"] == "NetworkPolicy" and x["metadata"]["name"] == name and namespace in (None, x["metadata"]["namespace"]))


def expect(label, base, change, *fragments):
    docs = copy.deepcopy(base)
    change(docs)
    text = "\n".join(flows.run(matrix, docs, "data", flows.GKE_DATAPLANE_V2)[0])
    good = all(f in text for f in fragments) if fragments else not text
    print(("ok " if good else "bad ") + label + ("" if good else " (got: %s)" % (text.replace("\n", " | ")[:600] or "no problem")))


def peers(name, new):
    def change(docs):
        for rule in policy(docs, name)["spec"]["egress"]:
            rule["to"] = copy.deepcopy(new)
    return change


def service_range_only(docs):
    for doc in docs:
        for rule in (doc.get("spec") or {}).get("egress") or [] if doc["kind"] == "NetworkPolicy" else []:
            rule["to"] = [copy.deepcopy(SERVICE_RANGE)]


def kube_dns_only(docs):
    rule = policy(docs, "orders-allow-dns")["spec"]["egress"][0]
    rule["to"] = [p for p in rule["to"] if p["podSelector"]["matchLabels"] != {"k8s-app": "node-local-dns"}]


def add_egress(name, rule):
    return lambda docs: policy(docs, name)["spec"]["egress"].append(rule)


tcp = lambda port: [{"protocol": "TCP", "port": port}]
print(("ok " if len([x for x in gcp if x["kind"] == "NetworkPolicy"]) >= 20 else "bad ") + "the services render their policies for GKE")
expect("the policies of every namespace satisfy every flow of the matrix on GKE", gcp, lambda docs: None)
expect("the Service range alone does not allow a flow on GKE", gcp, peers("orders-allow-to-payments", [SERVICE_RANGE]), "flow orders -> payments:8082/TCP through the Service should be allowed but is blocked", "egress of shop/orders blocked")
expect("nor does it allow DNS on GKE", gcp, peers("orders-allow-dns", [SERVICE_RANGE]), "flow orders -> coredns:53/UDP through the Service should be allowed but is blocked")
expect("with the Service range in place of every pod peer nothing of the request path works", gcp, service_range_only, "flow gateway -> orders:8081/TCP", "flow payments -> postgres:5432/TCP", "flow notifier -> rabbitmq:5672/TCP", "flow gateway -> collector:4317/TCP")
expect("a rule for every address does not stand in for the pods either", gcp, peers("orders-allow-to-payments", [{"ipBlock": {"cidr": "0.0.0.0/0"}}]), "flow orders -> payments:8082/TCP through the Service should be allowed but is blocked")
problems = flows.run(matrix, copy.deepcopy(aws), "data", flows.GKE_DATAPLANE_V2)[0]
print(("ok " if problems and all("-> node-local-dns:53/" in p for p in problems) else "bad ") + "the policies rendered for the VPC CNI miss the DNS cache on GKE and nothing else: their pod peers match there, their Service range does not")
expect("a DNS rule that names kube-dns only does not reach the DNS cache of the node", gcp, kube_dns_only, "flow orders -> node-local-dns:53/UDP through the Service should be allowed but is blocked")
expect("removing the ingress rule of the destination breaks the flow on GKE too", gcp, lambda docs: docs.remove(policy(docs, "payments-allow-from-orders")), "flow orders -> payments:8082/TCP through the Service should be allowed but is blocked", "ingress of shop/payments")
expect("a rule for the control plane range opens the API server to a service", gcp, add_egress("orders-allow-dns", {"to": [{"ipBlock": {"cidr": "198.51.100.16/28"}}], "ports": tcp(443)}), "flow orders -> api-server:443/TCP should be denied but is allowed")
expect("a rule that may reach the nodes is found", gcp, add_egress("orders-allow-dns", {"to": [{"ipBlock": {"cidr": matrix["vpcCidr"]}}], "ports": tcp(10250)}), "flow orders -> kubelet:10250/TCP should be denied but is allowed")
expect("an ingress rule for the agents of the control plane is found", gcp, lambda docs: policy(docs, "orders-allow-prometheus-scrape")["spec"]["ingress"][0]["from"].append({"namespaceSelector": {"matchLabels": {"kubernetes.io/metadata.name": "kube-system"}}}), "flow konnectivity-agent -> orders:8081/TCP should be denied but is allowed")

# --- the platform namespaces ---

with_eso = [sum(any(n.startswith("eso-") for n in f[:2]) for f in flows.expand_flows(flows.matrix_for(matrix, dp), "data")) for dp in flows.DATAPLANES]
print(("ok " if with_eso[0] > 0 and with_eso[1] == 0 else "bad ") + "flows with the External Secrets pods are evaluated for EKS only: a GKE cluster does not have them")


def internet_rule(*blocks):
    def change(docs):
        policy(docs, "admission-allow-internet-https", "kyverno")["spec"]["egress"][0]["to"] = [{"ipBlock": b} for b in blocks]
    return change


def without_node_local(namespace):
    def change(docs):
        rule = policy(docs, "allow-dns", namespace)["spec"]["egress"][0]
        rule["to"] = [p for p in rule["to"] if p["podSelector"]["matchLabels"] != {"k8s-app": "node-local-dns"}]
    return change


def webhook_from(peer):
    def change(docs):
        policy(docs, "admission-allow-webhook-from-api-server", "kyverno")["spec"]["ingress"][0]["from"] = [peer]
    return change


def peerless(name, namespace, port):
    return lambda docs: policy(docs, name, namespace)["spec"]["egress"].append({"ports": tcp(port)})


def kubelet_rule_to(*new):
    return lambda docs: policy(docs, "prometheus-allow-to-kubelets")["spec"]["egress"][0].update(to=list(new))


NODES = {"ipBlock": {"cidr": matrix["vpcCidr"]}}
NOT_THE_VPC = [matrix["vpcCidr"], "198.51.100.16/28"]
expect("an internet rule of every address opens the nodes, although its exceptions list the VPC range", gcp, internet_rule({"cidr": "0.0.0.0/0", "except": NOT_THE_VPC}), "flow kyverno-admission -> kubelet:443/TCP should be denied but is allowed", "flow kyverno-admission -> private-node:443/TCP should be denied but is allowed")
expect("so do the two halves of the address space", gcp, internet_rule({"cidr": "0.0.0.0/1"}, {"cidr": "128.0.0.0/1", "except": NOT_THE_VPC}), "flow kyverno-admission -> kubelet:443/TCP should be denied but is allowed", "flow kyverno-admission -> private-node:443/TCP should be denied but is allowed")
expect("and one private range next to the computed ones", gcp, lambda docs: policy(docs, "admission-allow-internet-https")["spec"]["egress"][0]["to"].append({"ipBlock": {"cidr": "10.0.0.0/8"}}), "flow kyverno-admission -> private-node:443/TCP should be denied but is allowed")
expect("without the internet rule the signature checks reach no registry", gcp, lambda docs: docs.remove(policy(docs, "admission-allow-internet-https")), "flow kyverno-admission -> internet:443/TCP should be allowed but is blocked")
expect("a kubelet rule with the node range is not counted on", gcp, kubelet_rule_to(NODES), "flow prometheus -> kubelet:10250/TCP should be allowed but is blocked")
expect("a node range on another pod is found", gcp, lambda docs: policy(docs, "allow-kube-api-grafana")["spec"]["egress"][0]["to"].append(NODES), "flow grafana -> kubelet:443/TCP should be denied but is allowed")
expect("a webhook rule for the control plane range blocks the webhook and opens it to the wrong source", gcp, webhook_from(CONTROL_PLANE), "flow konnectivity-agent -> kyverno-admission:9443/TCP should be allowed but is blocked", "flow api-server-eni -> kyverno-admission:9443/TCP should be denied but is allowed")
expect("a webhook rule for the VPC range, as on EKS, blocks the webhook too", gcp, webhook_from(NODES), "flow konnectivity-agent -> kyverno-admission:9443/TCP should be allowed but is blocked", "flow kubelet -> kyverno-admission:9443/TCP should be denied but is allowed")
expect("a webhook rule for all of kube-system is found", gcp, lambda docs: policy(docs, "background-allow-prometheus-scrape")["spec"]["ingress"].append({"from": [{"namespaceSelector": {"matchLabels": {"kubernetes.io/metadata.name": "kube-system"}}}], "ports": tcp(9443)}), "flow konnectivity-agent -> kyverno-background:9443/TCP should be denied but is allowed")
for namespace, pod in (("data", "postgres"), ("observability", "prometheus"), ("kyverno", "kyverno-admission"), ("argo-rollouts", "rollouts-controller")):
    expect("a DNS rule of %s without the DNS cache is found" % namespace, gcp, without_node_local(namespace), "flow %s -> node-local-dns:53/UDP through the Service should be allowed but is blocked" % pod)
expect("a rule without a peer on another pod reaches the kubelets", gcp, peerless("allow-kube-api-grafana", "observability", 10250), "flow grafana -> kubelet:10250/TCP should be denied but is allowed")
expect("a rule without a peer on another port of Prometheus reaches the nodes and the internet", gcp, peerless("prometheus-allow-to-kubelets", "observability", 443), "flow prometheus -> kubelet:443/TCP should be denied but is allowed")
expect("a rule without a peer in another namespace is found", gcp, peerless("allow-kube-api-controller", "argo-rollouts", 443), "flow rollouts-controller -> internet:443/TCP should be denied but is allowed", "flow rollouts-controller -> kubelet:443/TCP should be denied but is allowed")
expect("removing the kubelet rule stops the kubelet scrape", gcp, lambda docs: docs.remove(policy(docs, "prometheus-allow-to-kubelets")), "flow prometheus -> kubelet:10250/TCP should be allowed but is blocked")
expect("an API rule with the Service range does not reach the API server", gcp, lambda docs: policy(docs, "allow-kube-api-remediation")["spec"]["egress"][0].update(to=[SERVICE_RANGE]), "flow remediation -> api-server:443/TCP should be allowed but is blocked")
expect("the platform policies rendered for EKS do not work on GKE", eks_platform, lambda docs: None, "flow prometheus -> kubelet:10250/TCP should be allowed but is blocked", "flow postgres -> api-server:443/TCP should be allowed but is blocked", "flow konnectivity-agent -> kyverno-admission:9443/TCP should be allowed but is blocked", "flow kyverno-admission -> kubelet:443/TCP should be denied but is allowed")
expect("the Argo CD scrape needs its rule on GKE too", gcp, lambda docs: docs.remove(policy(docs, "prometheus-allow-to-argocd")), "flow prometheus -> argocd-controller:8082/TCP should be allowed but is blocked")

# --- the ranges of the internet rule ---
import ipaddress

blocks = [p["ipBlock"] for p in policy(gcp, "admission-allow-internet-https")["spec"]["egress"][0]["to"]]
ranges = [ipaddress.ip_network(b["cidr"]) for b in blocks]
cut = [ipaddress.ip_network(c) for c in NOT_THE_VPC + ["10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "100.64.0.0/10", "169.254.0.0/16", "224.0.0.0/3"]]
exact = not any(a.overlaps(b) for a in ranges for b in cut) and sum(r.num_addresses for r in ranges) + sum(c.num_addresses for c in cut) == 2**32
print(("ok " if exact and not any("except" in b for b in blocks) else "bad ") + "the ranges of the internet rule are every address but the private, reserved, VPC and control plane ranges, without an exception list")
NPGKEPY
  while IFS= read -r line; do
    case "$line" in
      "ok "*) ok "${line#ok }" ;;
      "bad "*) bad "${line#bad }" ;;
      *) bad "GKE mutation cases: $line" ;;
    esac
  done < "$npm/gke-results.out"
  helm template check platform/security/network-policies -f platform/security/network-policies/values-gcp.yaml --set controlPlaneCidr=198.51.100.16/28 --set vpcCidr=192.0.2.0 > "$npm/range.out" 2>&1 || true
  check "a VPC range that is not a range is refused, so the internet rule cannot leave out nothing" grep -q '"192.0.2.0" is not an IPv4 range' "$npm/range.out"

  # The one rule without a peer that the contract accepts: the kubelet rule, as it is. Each case changes one thing in the real render.
  "$contract_py" - "$npm/gke-observability.yaml" "$npm" << 'NPKUBEPY'
import copy
import sys

import yaml

src, out = sys.argv[1], sys.argv[2]
base = list(yaml.safe_load_all(open(src, encoding="utf-8")))
NAME = "prometheus-allow-to-kubelets"
REASON = "platform.example/any-destination"


def case(name, change):
    docs = copy.deepcopy(base)
    change(next(x for x in docs if x["metadata"]["name"] == NAME), docs)
    yaml.safe_dump_all(docs, open("{}/kubelet-{}.yaml".format(out, name), "w", encoding="utf-8"), sort_keys=False)


def rule(policy):
    return policy["spec"]["egress"][0]


def ingress(policy, docs):
    policy["spec"]["policyTypes"] = ["Ingress"]
    policy["spec"]["ingress"] = policy["spec"].pop("egress")


case("good", lambda p, docs: None)
case("noreason", lambda p, docs: p["metadata"]["annotations"].pop(REASON))
case("emptyreason", lambda p, docs: p["metadata"]["annotations"].update({REASON: " "}))
case("port", lambda p, docs: rule(p).update(ports=[{"protocol": "TCP", "port": 443}]))
case("twoports", lambda p, docs: rule(p)["ports"].append({"protocol": "TCP", "port": 443}))
case("range", lambda p, docs: rule(p)["ports"][0].update(endPort=10260))
case("udp", lambda p, docs: rule(p)["ports"][0].update(protocol="UDP"))
case("noports", lambda p, docs: rule(p).update(ports=[]))
case("pod", lambda p, docs: p["spec"]["podSelector"].update(matchLabels={"app.kubernetes.io/name": "grafana", "app.kubernetes.io/instance": "kube-prometheus-stack"}))
case("lesslabels", lambda p, docs: p["spec"]["podSelector"]["matchLabels"].pop("operator.prometheus.io/name"))
case("allpods", lambda p, docs: p["spec"].update(podSelector={}))
case("namespace", lambda p, docs: p["metadata"].update(namespace="kyverno"))
case("ingress", ingress)
case("second", lambda p, docs: p["spec"]["egress"].append({"ports": [{"protocol": "TCP", "port": 443}]}))
case("elsewhere", lambda p, docs: next(x for x in docs if x["metadata"]["name"] == "allow-kube-api-grafana")["spec"]["egress"][0].pop("to"))
NPKUBEPY
  contract "$npm/kubelet-good.yaml" network-policies t gcp
  check "the observability policies for GKE pass the policy contract, with the kubelet rule that has no peer" test "$rc" -eq 0
  # kubelet_fails CASE LABEL: with gcp the case is refused for its rule without a peer.
  kubelet_fails() {
    contract "$npm/kubelet-$1.yaml" network-policies t gcp
    if [ "$rc" -eq 1 ] && grep -q "rule without a \(to\|from\), which allows every address" "$work/cout"; then ok "$2"; else bad "$2 (exit $rc)"; fi
  }
  kubelet_fails noreason "the kubelet rule without its reason is refused"
  kubelet_fails emptyreason "an empty reason is not a reason"
  kubelet_fails port "a rule without a peer on another port is refused"
  kubelet_fails twoports "so is a second port next to 10250"
  kubelet_fails range "and a port range that starts at 10250"
  kubelet_fails udp "and the port over UDP"
  kubelet_fails noports "and no port at all"
  kubelet_fails pod "a rule without a peer for Grafana is refused"
  kubelet_fails lesslabels "so is one for any pod named prometheus"
  kubelet_fails allpods "and one for the whole namespace"
  kubelet_fails namespace "and one in another namespace"
  kubelet_fails ingress "an ingress rule without a peer is refused"
  kubelet_fails second "a second rule without a peer in the same policy is refused"
  kubelet_fails elsewhere "a rule without a peer in another policy is refused"
  for cloud in "" aws; do
    # shellcheck disable=SC2086
    contract "$npm/kubelet-good.yaml" network-policies t $cloud
    check "the same kubelet rule is refused with ${cloud:-no} cloud" test "$rc" -eq 1 -a "$(grep -c 'prometheus-allow-to-kubelets has an egress rule without a to' "$work/cout")" = 1
  done
  contract "$npm/kubelet-good.yaml" network-policies t azure
  check "another cloud is not accepted by the contract" test "$rc" -eq 2
  for ns in data kyverno argo-rollouts; do
    contract "$npm/gke-$ns.yaml" network-policies t gcp
    check "the $ns policies for GKE pass the policy contract" test "$rc" -eq 0
    contract "$npm/gke-$ns.yaml" network-policies t
    check "and need no exemption" test "$rc" -eq 0
  done
  contract "$npm/gke-data.yaml" project-fit data platform/argocd/bootstrap/appproject-platform-data.yaml data
  check "the data policies for GKE fit their AppProject" test "$rc" -eq 0

  if "$contract_py" scripts/network-policy-flows.py --dataplane calico scripts/tests/fixtures/network-policies/flows.yaml "shop:$npm/gke-orders.yaml" > "$npm/dataplane.out" 2>&1; then
    bad "an unknown --dataplane was accepted"
  else
    ok "an unknown --dataplane stops the check"
  fi
  check "and the message lists the dataplanes" grep -q 'use one of aws-vpc-cni, gke-dataplane-v2' "$npm/dataplane.out"

  # The charts render the Service range into every egress rule, and refuse to render without it.
  svc_render() {
    helm template orders deploy/helm/service --namespace shop -f deploy/helm/values/images.yaml -f deploy/helm/values/orders.yaml \
      -f deploy/helm/values/orders-data.yaml "$@"
  }
  if svc_render > "$npm/nocidr.out" 2>&1; then bad "the service chart rendered without the Service range"; else ok "the service chart refuses to render without the Service range"; fi
  check "and says which value is missing" grep -q 'networkPolicy.serviceCidr must be set' "$npm/nocidr.out"
  svc_render --set networkPolicy.serviceCidr=203.0.113.0/24 > "$npm/withcidr.out" 2> /dev/null || true
  check "with the Service range every egress rule of orders has it (DNS, Collector, payments, PostgreSQL, Valkey, RabbitMQ)" test "$(grep -c 'cidr: 203.0.113.0/24' "$npm/withcidr.out")" = 6
  svc_render --set networkPolicy.matchServiceAddresses=false > "$npm/nomatch.out" 2> /dev/null || true
  check "and without matching Service addresses the chart needs no range and renders none" test "$(grep -c 'kind: NetworkPolicy' "$npm/nomatch.out")" -gt 0 -a "$(grep -c 'ipBlock' "$npm/nomatch.out")" = 0
  if helm template check platform/data/network-policies > "$npm/data-nocidr.out" 2>&1; then bad "the data policies rendered without the Service range"; else ok "the data policy chart refuses to render without the Service range"; fi
  check "and says which value is missing (data)" grep -q 'serviceCidr must be set' "$npm/data-nocidr.out"
  if helm template check platform/observability/network-policies --set vpcCidr=192.0.2.0/24 > "$npm/obs-nocidr.out" 2>&1; then bad "the observability policies rendered without the Service range"; else ok "the observability policy chart refuses to render without the Service range"; fi
  check "and says which value is missing (observability)" grep -q 'serviceCidr must be set' "$npm/obs-nocidr.out"
  if helm template check platform/observability/network-policies --set serviceCidr=203.0.113.0/24 > "$npm/obs-novpc.out" 2>&1; then bad "the observability policies rendered without the VPC range"; else ok "and without the VPC range, which Prometheus needs for the kubelets and the API server addresses"; fi
  check "the data policies keep the API rule on the Service range, not the VPC range" grep -q 'cidr: 203.0.113.0/24' "$npm/data.yaml"
  if helm template check platform/security/network-policies --set vpcCidr=192.0.2.0/24 > "$npm/kv-nocidr.out" 2>&1; then bad "the Kyverno policies rendered without the Service range"; else ok "the Kyverno policy chart refuses to render without the Service range"; fi
  check "and says which value is missing (Service range)" grep -q 'serviceCidr must be set' "$npm/kv-nocidr.out"
  if helm template check platform/security/network-policies --set serviceCidr=203.0.113.0/24 > "$npm/kv-novpc.out" 2>&1; then bad "the Kyverno policies rendered without the VPC range"; else ok "and without the VPC range, which the webhook rule needs (the API server calls it from the VPC)"; fi
  check "and says which value is missing (VPC range)" grep -q 'vpcCidr must be set' "$npm/kv-novpc.out"
  check "the Kyverno API rule is on the Service range and the webhook rule on the VPC range" test "$(grep -c 'cidr: 203.0.113.0/24' "$npm/kyverno.yaml")" -ge 5 -a "$(grep -c 'cidr: 192.0.2.0/24' "$npm/kyverno.yaml")" = 2
  check "the one internet rule is for the admission controller, says why and leaves out both ranges" test "$(grep -c 'platform.example/internet-egress' "$npm/kyverno.yaml")" = 1 -a "$(grep -c 'cidr: 0.0.0.0/0' "$npm/kyverno.yaml")" = 1
  check "with the policies switched off nothing is rendered" test "$(helm template check platform/security/network-policies --set enabled=false 2> /dev/null | grep -c '^kind:')" = 0
fi

echo "Kyverno (the policy engine)"

# The Applications: label, waves, project, ServerSideApply.
kv_apps="platform/argocd/apps"
check "both policy ApplicationSets select the label the flag sets" test "$(grep -l 'platform.example/policy: "true"' "$kv_apps"/84-policy-kyverno.yaml "$kv_apps"/85-policy-network-policies.yaml | wc -l | tr -d ' ')" = 2
check "Kyverno is wave 18, after the observability stack and before the services" grep -q 'argocd.argoproj.io/sync-wave: "18"' "$kv_apps/84-policy-kyverno.yaml"
check "its network policies are wave 19, after Kyverno" grep -q 'argocd.argoproj.io/sync-wave: "19"' "$kv_apps/85-policy-network-policies.yaml"
check "Kyverno syncs with ServerSideApply, because its CRDs are larger than client-side apply can store" grep -q 'ServerSideApply=true' "$kv_apps/84-policy-kyverno.yaml"
check "Kyverno is deployed from platform/security/kyverno to the kyverno namespace by platform-addons" test "$(grep -c -e 'path: platform/security/kyverno$' -e 'namespace: kyverno$' -e 'project: platform-addons$' "$kv_apps/84-policy-kyverno.yaml")" = 3
check "the namespace is created at the restricted Pod Security level" grep -q 'pod-security.kubernetes.io/enforce: restricted' "$kv_apps/84-policy-kyverno.yaml"
check "the network policies get the VPC, Service and control plane ranges from the cluster Secret annotations" test "$(grep -c -e "value: '.*platform.example/vpc-cidr" -e "value: '.*platform.example/service-cidr" -e "value: '.*platform.example/control-plane-cidr" "$kv_apps/85-policy-network-policies.yaml")" = 3
check "the four service ApplicationSets read the values of their cloud, which turn the Service range off on GKE" test "$(grep -l "'../values/cloud-{{ index .metadata.labels \"platform.example/cloud\" }}.yaml'" "$kv_apps"/8[0-3]-apps-*.yaml | wc -l | tr -d ' ')" = 4
check "the four service ApplicationSets get the Service range too" test "$(grep -l 'platform.example/service-cidr' "$kv_apps"/8[0-3]-apps-*.yaml | wc -l | tr -d ' ')" = 4
check "the AppProject has the kyverno namespace as a destination" grep -q 'namespace: kyverno$' platform/argocd/bootstrap/appproject-platform-addons.yaml

if [ -z "$contract_py" ]; then
  echo "  skip  no Python with PyYAML found (installing yamllint provides it)"
else
  kv="$work/kyverno-cases"
  rm -rf "$kv"
  mkdir -p "$kv"
  # The good case is a reduced render of the chart; each bad case changes one thing in it or in the ApplicationSet.
  "$contract_py" - "$fixtures/policy/kyverno-ok.yaml" platform/argocd/apps/84-policy-kyverno.yaml "$kv" << 'KVPY'
import copy
import json
import sys

import yaml

src, appset_src, out = sys.argv[1], sys.argv[2], sys.argv[3]
base = list(yaml.safe_load_all(open(src, encoding="utf-8")))
appset_text = open(appset_src, encoding="utf-8").read()
yaml.SafeLoader.add_constructor("tag:yaml.org,2002:value", lambda loader, node: loader.construct_scalar(node))


def deployment(docs, name):
    return next(d for d in docs if d["kind"] == "Deployment" and d["metadata"]["name"] == name)


def config(docs):
    return next(d for d in docs if d["kind"] == "ConfigMap")


def big_crd(docs):
    crd = next(d for d in docs if d["kind"] == "CustomResourceDefinition")
    crd["spec"]["description"] = "x" * 300000


cases = {}


def case(name, change, appset=None):
    docs = copy.deepcopy(base)
    change(docs)
    cases[name] = docs
    open("{}/{}.appset.yaml".format(out, name), "w", encoding="utf-8").write(appset if appset is not None else appset_text)


def webhooks(docs, change):
    data = json.loads(config(docs)["data"]["webhooks"])
    change(data)
    config(docs)["data"]["webhooks"] = json.dumps(data)


case("good", lambda d: big_crd(d))
case("nolimits", lambda d: deployment(d, "kyverno-background-controller")["spec"]["template"]["spec"]["containers"][0]["resources"].pop("limits"))
case("noinit", lambda d: deployment(d, "kyverno-admission-controller")["spec"]["template"]["spec"]["initContainers"][0]["resources"].pop("requests"))
case("cpu", lambda d: deployment(d, "kyverno-admission-controller")["spec"]["template"]["spec"]["containers"][0]["resources"]["requests"].update(cpu="500m"))
case("replicas", lambda d: deployment(d, "kyverno-admission-controller")["spec"].update(replicas=6))
case("memory", lambda d: deployment(d, "kyverno-reports-controller")["spec"]["template"]["spec"]["containers"][0]["resources"]["requests"].update(memory="900Mi"))
case("noignore", lambda d: deployment(d, "kyverno-admission-controller")["spec"]["template"]["spec"]["containers"][0].update(args=[]))
case("argocd", lambda d: webhooks(d, lambda w: w["namespaceSelector"]["matchExpressions"][0]["values"].remove("argocd")))
case("kyvernons", lambda d: webhooks(d, lambda w: w["namespaceSelector"]["matchExpressions"].pop()))
case("noconfig", lambda d: d.remove(config(d)))
case("metrics", lambda d: deployment(d, "kyverno-cleanup-controller")["spec"]["template"]["spec"]["containers"][0].update(ports=[]))
case("missing", lambda d: d.remove(deployment(d, "kyverno-reports-controller")))
case("webhook", lambda d: d.append({"apiVersion": "admissionregistration.k8s.io/v1", "kind": "ValidatingWebhookConfiguration", "metadata": {"name": "kyverno-x"}}))
case("predelete", lambda d: d.append({"apiVersion": "batch/v1", "kind": "Job", "metadata": {"name": "kyverno-rm-webhooks", "annotations": {"helm.sh/hook": "pre-delete"}}}))
case("nocrd", lambda d: d.remove(next(x for x in d if x["kind"] == "CustomResourceDefinition")))
case("noserverside", lambda d: big_crd(d), appset_text.replace("          - ServerSideApply=true\n", ""))
case("smallcrd", lambda d: None, appset_text.replace("          - ServerSideApply=true\n", ""))
case("baseline", lambda d: big_crd(d), appset_text.replace("pod-security.kubernetes.io/enforce: restricted", "pod-security.kubernetes.io/enforce: baseline"))
case("label", lambda d: big_crd(d), appset_text.replace('platform.example/policy: "true"', 'platform.example/policy: "yes"'))
case("namespace", lambda d: big_crd(d), appset_text.replace("        namespace: kyverno\n", "        namespace: default\n"))
for name, docs in cases.items():
    yaml.safe_dump_all(docs, open("{}/{}.yaml".format(out, name), "w", encoding="utf-8"), sort_keys=False)
KVPY

  kv_fails() {
    # kv_fails CASE MESSAGE LABEL: the case fails and the output names the problem.
    contract "$kv/$1.yaml" kyverno t "$kv/$1.appset.yaml"
    if [ "$rc" -eq 1 ] && grep -qF -- "$2" "$work/cout"; then ok "$3"; else bad "$3 (exit $rc)"; fi
  }
  contract "$kv/good.yaml" kyverno t "$kv/good.appset.yaml"
  check "controllers with requests and limits under 600m and 1Gi, failing open, excluding the system namespaces, with a ServerSideApply Application, pass" test "$rc" -eq 0
  kv_fails nolimits "kyverno-background-controller container controller has no limits cpu" "a controller without limits is named"
  kv_fails noinit "kyverno-admission-controller container kyverno-pre has no requests cpu" "an init container without requests is named"
  kv_fails cpu "the controllers request 625m CPU, which is not under 600m" "requests of 600m CPU or more are refused"
  kv_fails replicas "the controllers request 725m CPU, which is not under 600m" "replicas count in the total"
  kv_fails memory "which is not under 1Gi" "requests of 1Gi of memory or more are refused"
  kv_fails noignore "does not force the webhook failure policy to Ignore (a dead Kyverno could block the cluster)" "webhooks that can fail closed are refused"
  kv_fails argocd "the webhooks do not exclude the namespaces argocd" "a webhook that covers argocd is named"
  kv_fails kyvernons "the webhooks do not exclude the namespaces kyverno" "a webhook that covers Kyverno's own namespace is named"
  kv_fails noconfig "no ConfigMap kyverno with the webhook settings" "missing webhook settings are named"
  kv_fails metrics "kyverno-cleanup-controller does not serve metrics on port 8000" "a controller without the metrics port is named"
  kv_fails missing "the Deployment kyverno-reports-controller is not rendered" "a missing controller is named"
  kv_fails webhook "is rendered; Kyverno creates its own webhook configurations" "a rendered webhook configuration is refused"
  kv_fails predelete "is a Helm pre-delete hook, which Argo CD does not run" "a pre-delete hook is refused"
  kv_fails nocrd "no CRD is rendered; render with --include-crds" "a render without CRDs is named"
  kv_fails noserverside "clusterpolicies.kyverno.io is larger than client-side apply can store (256 KiB), so the ApplicationSet needs ServerSideApply=true" "a large CRD without ServerSideApply is named"
  contract "$kv/smallcrd.yaml" kyverno t "$kv/smallcrd.appset.yaml"
  check "a CRD that client-side apply can store does not require ServerSideApply" test "$rc" -eq 0
  kv_fails baseline "the kyverno namespace is not created at the restricted Pod Security level" "a namespace below the restricted level is named"
  kv_fails label "does not select clusters by platform.example/policy=true" "the wrong cluster label is named"
  kv_fails namespace "does not deploy to the kyverno namespace" "the wrong namespace is named"

  # The AppProject: what Kyverno renders is allowed, and the whitelist is no wider than that.
  addons_project="platform/argocd/bootstrap/appproject-platform-addons.yaml"
  contract "$fixtures/policy/kyverno-project-ok.yaml" project-fit kyverno "$addons_project" kyverno
  check "everything the Kyverno chart renders is allowed by the platform-addons project (a Helm test hook needs no place)" test "$rc" -eq 0
  contract "$fixtures/policy/kyverno-project-bad.yaml" project-fit kyverno "$addons_project" kyverno
  check "a workload in another namespace and cluster-scoped kinds outside the list are refused" test "$rc" -eq 1
  check "the namespace is named" grep -q 'is in the namespace shop, which is not a destination of platform-addons' "$work/cout"
  check "a storage class is named" grep -q 'StorageClass/demo (storage.k8s.io) is cluster-scoped and not in clusterResourceWhitelist of platform-addons' "$work/cout"
  check "a persistent volume is named" grep -q 'PersistentVolume/demo (core) is cluster-scoped and not in clusterResourceWhitelist of platform-addons' "$work/cout"
fi


echo "Kyverno admission policies"

check "the policy ApplicationSet selects the label the flag sets" grep -q 'platform.example/policy: "true"' "$kv_apps/86-policy-policies.yaml"
check "it is wave 20, after Kyverno and its network policies, with the services" grep -q 'argocd.argoproj.io/sync-wave: "20"' "$kv_apps/86-policy-policies.yaml"
check "it deploys platform/security/policies by platform-addons, with the default values only" test "$(grep -c -e 'path: platform/security/policies$' -e 'project: platform-addons$' -e '            - values.yaml$' "$kv_apps/86-policy-policies.yaml")" = 3
check "values-enforce.yaml is not among the value files" test "$(grep -c 'values-enforce' "$kv_apps/86-policy-policies.yaml")" -le 1 -a "$(grep -c -e '- values-enforce' "$kv_apps/86-policy-policies.yaml")" = 0
check "every policy tolerates missing CRDs at sync time" test "$(grep -l 'SkipDryRunOnMissingResource=true' platform/security/policies/templates/*.yaml | wc -l | tr -d ' ')" = 6
check "the AppProject allows the two policy kinds it uses and no other" test "$(grep -c -e 'kind: ValidatingPolicy$' -e 'kind: ImageValidatingPolicy$' platform/argocd/bootstrap/appproject-platform-addons.yaml)" = 2 -a "$(grep -c 'kind: ClusterPolicy$' platform/argocd/bootstrap/appproject-platform-addons.yaml)" = 0
check "the credential copy Job carries the exempt label on the Job and on its pod" test "$(grep -c 'platform.example/policy-exempt: "true"' platform/data/rabbitmq-credentials/templates/copy.yaml)" = 2
check "the chart README says which policy types are used and why" grep -q 'ClusterPolicy' platform/security/policies/README.md
check "and that the Pod Security levels already enforce what the policies leave out" grep -q 'Pod Security' platform/security/policies/README.md

if [ -n "$contract_py" ]; then
  addons_project="platform/argocd/bootstrap/appproject-platform-addons.yaml"
  contract "$fixtures/policy/kyverno-project-ok.yaml" project-fit kyverno "$addons_project" kyverno
  check "a ValidatingPolicy and an ImageValidatingPolicy are allowed by the platform-addons project" test "$rc" -eq 0
  contract "$fixtures/policy/kyverno-project-bad.yaml" project-fit kyverno "$addons_project" kyverno
  check "the deprecated ClusterPolicy is refused" grep -q 'ClusterPolicy/demo (kyverno.io) is cluster-scoped and not in clusterResourceWhitelist of platform-addons' "$work/cout"
  check "and so is a MutatingPolicy, which no policy here uses" grep -q 'MutatingPolicy/demo (policies.kyverno.io) is cluster-scoped and not in clusterResourceWhitelist of platform-addons' "$work/cout"
fi

if [ -z "$contract_py" ] || ! command -v helm > /dev/null 2>&1; then
  echo "  skip  needs helm and a Python with PyYAML"
else
  ap="$work/policy-cases"
  rm -rf "$ap"
  mkdir -p "$ap"
  helm template policies platform/security/policies --namespace kyverno -f platform/security/policies/values.yaml > "$ap/audit.yaml" 2> /dev/null || true
  helm template policies platform/security/policies --namespace kyverno -f platform/security/policies/values.yaml -f platform/security/policies/values-enforce.yaml > "$ap/enforce.yaml" 2> /dev/null || true
  # A copy of the verify script with another issuer, and of the images file with another registry.
  sed 's#^ISSUER="https://token.actions.githubusercontent.com"#ISSUER="https://accounts.example.test"#' scripts/verify-image.sh > "$ap/verify-other-issuer.sh"
  sed 's#registry: ghcr.io/franklindot04#registry: ghcr.io/other#' deploy/helm/values/images.yaml > "$ap/images-other.yaml"
  "$contract_py" - "$ap" << 'APPY'
import copy
import sys

import yaml

d = sys.argv[1]
audit = list(yaml.safe_load_all(open(d + "/audit.yaml", encoding="utf-8")))
enforce = list(yaml.safe_load_all(open(d + "/enforce.yaml", encoding="utf-8")))
cases = {}


def policy(docs, name):
    return next(x for x in docs if x and x["metadata"]["name"] == name)


def case(name, change, base=audit):
    docs = [copy.deepcopy(x) for x in base if x]
    change(docs)
    cases[name] = docs


def spec(docs, name):
    return policy(docs, name)["spec"]


def keyless(docs):
    return spec(docs, "verify-image-signatures")["attestors"][0]["cosign"]


case("good-audit", lambda x: None)
case("good-enforce", lambda x: None, enforce)
case("deny-in-audit", lambda x: spec(x, "require-resources").update(validationActions=["Deny"]))
case("audit-in-enforce", lambda x: spec(x, "require-probes").update(validationActions=["Audit"]), enforce)
case("signature-deny", lambda x: spec(x, "verify-image-signatures").update(validationActions=["Deny"]), enforce)
case("clusterpolicy", lambda x: x.append({"apiVersion": "kyverno.io/v1", "kind": "ClusterPolicy", "metadata": {"name": "old"}, "spec": {}}))
case("everywhere", lambda x: spec(x, "require-resources")["matchConstraints"].pop("namespaceSelector"))
case("system", lambda x: spec(x, "require-resources")["matchConstraints"]["namespaceSelector"]["matchExpressions"][0]["values"].append("kube-system"))
case("objectselector", lambda x: spec(x, "require-resources")["matchConstraints"].update(objectSelector={"matchLabels": {"a": "b"}}))
case("noexempt", lambda x: spec(x, "require-resources").update(matchConditions=[]))
case("fail", lambda x: spec(x, "require-resources").update(failurePolicy="Fail"))
case("subresource", lambda x: spec(x, "restrict-image-registries")["matchConstraints"]["resourceRules"][0].update(resources=["pods", "pods/ephemeralcontainers"]))
case("ephemeral", lambda x: spec(x, "require-image-digest")["validations"].append({"expression": "object.spec.ephemeralContainers.all(c, c.image.matches('@sha256:'))", "message": "x"}))
case("nocronjobs", lambda x: spec(x, "require-resources")["autogen"]["podControllers"].update(controllers=["deployments", "jobs"]))
case("probes-jobs", lambda x: spec(x, "require-probes")["matchConstraints"]["resourceRules"][0].update(resources=["deployments", "jobs"]))
case("probes-norollout", lambda x: spec(x, "require-probes")["matchConstraints"].update(resourceRules=spec(x, "require-probes")["matchConstraints"]["resourceRules"][:1]))
case("registry", lambda x: spec(x, "restrict-image-registries")["validations"][0].update(expression="variables.containers.all(c, c.image.startsWith('docker.io/'))"))
case("missing", lambda x: x.remove(policy(x, "require-probes")))
case("wrong-issuer", lambda x: keyless(x)["keyless"]["identities"][0].update(issuer="https://accounts.example.test"))
case("wrong-subject", lambda x: keyless(x)["keyless"]["identities"][0].update(subject="https://github.com/Franklindot04/Multi-Cloud-SRE-Platform/.github/workflows/images.yml@refs/heads/dev"))
case("two-identities", lambda x: keyless(x)["keyless"]["identities"].append({"issuer": "https://accounts.example.test", "subject": "someone"}))
case("no-tlog", lambda x: keyless(x)["ctlog"].update(insecureIgnoreTlog=True))
case("no-ctlog", lambda x: keyless(x).pop("ctlog"))
case("key", lambda x: keyless(x).update(key={"data": "x"}))
case("no-provenance", lambda x: spec(x, "verify-image-signatures").update(attestations=[a for a in spec(x, "verify-image-signatures")["attestations"] if a["name"] != "provenance"]))
case("no-sbom-validation", lambda x: spec(x, "verify-image-signatures").update(validations=[v for v in spec(x, "verify-image-signatures")["validations"] if "attestations.sbom" not in v["expression"]]))
case("loose-result", lambda x: spec(x, "verify-image-signatures")["validations"][0].update(expression="(images.containers + images.initContainers).map(image, verifyImageSignatures(image, [attestors.cosign])).all(e, e >= 0)"))
case("wrong-glob", lambda x: spec(x, "verify-image-signatures").update(matchImageReferences=[{"glob": "*"}]))
for name, docs in cases.items():
    yaml.safe_dump_all(docs, open("{}/{}.yaml".format(d, name), "w", encoding="utf-8"), sort_keys=False)
APPY

  pol() {
    # pol CASE MODE: run the policies contract on the case with the real images file and verify script.
    contract "$ap/$1.yaml" policies t "$2" deploy/helm/values/images.yaml scripts/verify-image.sh
  }
  pol_fails() {
    # pol_fails CASE MODE MESSAGE LABEL
    pol "$1" "$2"
    if [ "$rc" -eq 1 ] && grep -qF -- "$3" "$work/cout"; then ok "$4"; else bad "$4 (exit $rc)"; fi
  }
  pol good-audit audit
  check "the policies with the default values pass: every action Audit, shop only, failing open, matching pods, signature as verify-image.sh" test "$rc" -eq 0
  pol good-enforce enforce
  check "and with values-enforce.yaml: Deny everywhere but the signature policy" test "$rc" -eq 0
  pol_fails deny-in-audit audit "has the action ['Deny'] (expected ['Audit'] in audit mode)" "a policy that denies by default is named"
  pol_fails audit-in-enforce enforce "require-probes has the action ['Audit'] (expected ['Deny'] in enforce mode)" "a policy that is not enforced by values-enforce.yaml is named"
  pol_fails signature-deny enforce "verify-image-signatures has the action ['Deny'] (expected ['Audit'] in enforce mode)" "the signature policy that is enforced by values-enforce.yaml is named"
  pol_fails clusterpolicy audit "ClusterPolicy/old (kyverno.io/v1) is not a ValidatingPolicy or ImageValidatingPolicy of policies.kyverno.io/v1" "the deprecated ClusterPolicy is refused"
  pol_fails everywhere audit "require-resources must apply to the namespace shop only (it selects every namespace)" "a policy for every namespace is named"
  pol_fails system audit "selects the system or platform namespaces ['kube-system']" "a policy that selects a system namespace is named"
  pol_fails objectselector audit "has an objectSelector, which turns off the rules for pod controllers (autogen)" "an objectSelector is refused because it turns autogen off"
  pol_fails noexempt audit "does not skip the workloads that carry platform.example/policy-exempt" "a policy that ignores the exempt label is named"
  pol_fails fail audit "must fail open (failurePolicy Ignore)" "a policy that fails closed is named"
  pol_fails subresource audit "restrict-image-registries must match pods and no subresource, so the ephemeral debug container is not stopped" "a policy that matches pods/ephemeralcontainers is refused"
  pol_fails ephemeral audit "looks at ephemeral containers" "a policy that looks at ephemeral containers is refused"
  pol_fails nocronjobs audit "require-resources has no autogen for cronjobs" "missing autogen for CronJobs is named"
  pol_fails probes-jobs audit "require-probes must match deployments, statefulsets, daemonsets and rollouts only (Jobs are exempt)" "a probe policy that matches Jobs is refused"
  pol_fails probes-norollout audit "require-probes must match deployments, statefulsets, daemonsets and rollouts only (Jobs are exempt), not ['deployments', 'statefulsets', 'daemonsets']" "a probe policy that leaves out Argo Rollouts is named"
  pol_fails registry audit "restrict-image-registries does not use the registry ghcr.io/franklindot04 of deploy/helm/values/images.yaml" "a registry that is not the one of images.yaml is named"
  pol_fails missing audit "the policy require-probes is not rendered" "a missing policy is named"
  pol_fails wrong-issuer audit "must accept one identity: issuer https://token.actions.githubusercontent.com" "a different OIDC issuer is refused"
  pol_fails wrong-subject audit "must accept one identity" "a different workflow identity is refused"
  pol_fails two-identities audit "must accept one identity" "a second accepted identity is refused"
  pol_fails no-tlog audit "must require the transparency log entry" "a signature policy that ignores the transparency log is refused"
  pol_fails no-ctlog audit "must require the transparency log entry" "a signature policy without a log url is refused"
  pol_fails key audit "must have one cosign attestor with keyless verification and the transparency log, nothing else" "a key attestor next to the keyless one is refused"
  pol_fails no-provenance audit "must require the provenance attestation of type https://slsa.dev/provenance/v1" "a missing provenance attestation is named"
  pol_fails no-sbom-validation audit "has no validation that calls verifyAttestationSignatures(image, attestations.sbom" "a missing SBOM validation is named"
  pol_fails loose-result audit "must require a verified result (e > 0)" "a validation that accepts an unverified image is refused"
  pol_fails wrong-glob audit "must match the images of ghcr.io/franklindot04/*" "a glob that is not the registry is refused"
  contract "$ap/good-audit.yaml" policies t audit "$ap/images-other.yaml" scripts/verify-image.sh
  check "a registry in images.yaml that is not the one of the policies is named" grep -q 'does not use the registry ghcr.io/other of' "$work/cout"
  contract "$ap/good-audit.yaml" policies t audit deploy/helm/values/images.yaml "$ap/verify-other-issuer.sh"
  check "an issuer in verify-image.sh that is not the one of the policy is named" grep -q 'must accept one identity: issuer https://accounts.example.test' "$work/cout"
fi

echo "chart-contract-check.py (replicas, budgets, spread and autoscaler)"

if [ -z "$contract_py" ] || ! command -v helm > /dev/null 2>&1; then
  echo "  skip  needs helm and a Python with PyYAML"
else
  sc="$work/scaling"
  rm -rf "$sc"
  mkdir -p "$sc"
  # sc_render SERVICE PROFILE [HELM ARGS]: the real chart with the real values files.
  sc_render() {
    local svc="$1" profile="$2"
    shift 2
    helm template "$svc" deploy/helm/service --namespace shop -f deploy/helm/values/images.yaml -f "deploy/helm/values/$svc.yaml" \
      -f "deploy/helm/values/$svc-$profile.yaml" --set networkPolicy.serviceCidr=203.0.113.0/24 "$@"
  }
  for pair in gateway:memory gateway:data orders:memory orders:data payments:memory payments:data notifier:memory notifier:data; do
    sc_render "${pair%%:*}" "${pair##*:}" > "$sc/${pair%%:*}-${pair##*:}.yaml" 2> /dev/null || true
  done
  contract "$sc/orders-data.yaml" scaling t hpa
  check "orders in the data profile: an autoscaler, no replicas in the Deployment, a budget, the spread, the grace period" test "$rc" -eq 0
  contract "$sc/gateway-data.yaml" scaling t hpa
  check "and the gateway in the data profile" test "$rc" -eq 0
  contract "$sc/gateway-memory.yaml" scaling t replicas=2
  check "the gateway in the memory profile: two fixed replicas and a budget, no autoscaler" test "$rc" -eq 0
  contract "$sc/payments-data.yaml" scaling t replicas=2
  check "payments in the data profile: two fixed replicas and a budget" test "$rc" -eq 0
  for pair in orders:memory payments:memory notifier:memory notifier:data; do
    contract "$sc/${pair%%:*}-${pair##*:}.yaml" scaling t replicas=1
    check "${pair%%:*} in the $(printf '%s' "${pair##*:}") profile: one replica, no budget, no autoscaler" test "$rc" -eq 0
  done
  check "a service on one replica renders no PodDisruptionBudget" test "$(cat "$sc/notifier-data.yaml" "$sc/orders-memory.yaml" "$sc/payments-memory.yaml" | grep -c 'kind: PodDisruptionBudget')" = 0
  check "and the memory profile renders no autoscaler" test "$(cat "$sc"/*-memory.yaml | grep -c 'kind: HorizontalPodAutoscaler')" = 0
  check "with an autoscaler the Deployment has no replicas field" test "$(grep -c '^  replicas:' "$sc/orders-data.yaml" "$sc/gateway-data.yaml" | grep -vc ':0$')" = 0

  # What a service renders is compared with what it is allowed to do: the notifier keeps its state in memory.
  contract "$sc/notifier-data.yaml" scaling t hpa
  check "the notifier is not expected to scale (an autoscaler is expected and missing)" test "$rc" -eq 1
  if sc_render notifier data --set autoscaling.enabled=true > /dev/null 2>&1; then bad "the notifier rendered an autoscaler next to its fixed replicas"; else ok "an autoscaler switched on for the notifier does not render while its values file fixes the replicas"; fi
  sc_render notifier data --set autoscaling.enabled=true --set replicas=null > "$sc/notifier-hpa.yaml" 2> /dev/null || true
  contract "$sc/notifier-hpa.yaml" scaling t replicas=1
  check "and if both are changed, the check refuses an autoscaler for the notifier" test "$rc" -eq 1
  check "and named" grep -q 'an autoscaler on a service that is fixed at 1 replica(s)' "$work/cout"
  sc_render notifier data --set replicas=2 > "$sc/notifier-2.yaml" 2> /dev/null || true
  contract "$sc/notifier-2.yaml" scaling t replicas=1
  check "so is a second replica of the notifier" grep -q 'replicas is 2, expected 1' "$work/cout"
  sc_render orders memory --set replicas=2 > "$sc/orders-memory-2.yaml" 2> /dev/null || true
  contract "$sc/orders-memory-2.yaml" scaling t replicas=1
  check "and a second replica of orders in the memory profile, which would see only half of the orders" grep -q 'replicas is 2, expected 1' "$work/cout"
  contract "$sc/orders-memory-2.yaml" scaling t replicas=2
  check "a second replica comes with its budget, so only the expectation of the service stops it" test "$rc" -eq 0

  cat > "$sc/mutate.py" << 'SCPY'
import copy
import sys

import yaml

src, dst, how = sys.argv[1:4]
docs = [d for d in yaml.safe_load_all(open(src, encoding="utf-8")) if d]


def one(kind):
    return next(d for d in docs if d["kind"] == kind)


dep = one("Deployment")
pod = dep["spec"]["template"]["spec"]
if how == "replicas-with-hpa":
    dep["spec"]["replicas"] = 2
elif how == "no-hpa":
    docs = [d for d in docs if d["kind"] != "HorizontalPodAutoscaler"]
elif how == "cpu-80":
    one("HorizontalPodAutoscaler")["spec"]["metrics"][0]["resource"]["target"]["averageUtilization"] = 80
elif how == "memory-metric":
    one("HorizontalPodAutoscaler")["spec"]["metrics"][0]["resource"]["name"] = "memory"
elif how == "window-60":
    one("HorizontalPodAutoscaler")["spec"]["behavior"]["scaleDown"]["stabilizationWindowSeconds"] = 60
elif how == "min-1":
    one("HorizontalPodAutoscaler")["spec"]["minReplicas"] = 1
elif how == "max-equals-min":
    h = one("HorizontalPodAutoscaler")["spec"]
    h["maxReplicas"] = h["minReplicas"]
elif how == "other-target":
    one("HorizontalPodAutoscaler")["spec"]["scaleTargetRef"]["name"] = "other"
elif how == "no-pdb":
    docs = [d for d in docs if d["kind"] != "PodDisruptionBudget"]
elif how == "pdb-two":
    one("PodDisruptionBudget")["spec"]["maxUnavailable"] = 2
elif how == "pdb-min-available":
    s = one("PodDisruptionBudget")["spec"]
    del s["maxUnavailable"]
    s["minAvailable"] = 1
elif how == "pdb-selector":
    one("PodDisruptionBudget")["spec"]["selector"]["matchLabels"] = {"app.kubernetes.io/name": "other"}
elif how == "add-pdb":
    pdb = {"apiVersion": "policy/v1", "kind": "PodDisruptionBudget", "metadata": {"name": "x"},
           "spec": {"maxUnavailable": 1, "selector": {"matchLabels": dep["spec"]["selector"]["matchLabels"]}}}
    docs.append(pdb)
elif how == "no-zone":
    pod["topologySpreadConstraints"] = [c for c in pod["topologySpreadConstraints"] if c["topologyKey"] != "topology.kubernetes.io/zone"]
elif how == "no-node":
    pod["topologySpreadConstraints"] = [c for c in pod["topologySpreadConstraints"] if c["topologyKey"] != "kubernetes.io/hostname"]
elif how == "no-spread":
    del pod["topologySpreadConstraints"]
elif how == "spread-selector":
    pod["topologySpreadConstraints"][0]["labelSelector"]["matchLabels"] = {"app.kubernetes.io/name": "other"}
elif how == "spread-mode":
    pod["topologySpreadConstraints"][0]["whenUnsatisfiable"] = "Never"
elif how == "spread-mixed":
    pod["topologySpreadConstraints"][0]["whenUnsatisfiable"] = "DoNotSchedule"
    pod["topologySpreadConstraints"][1]["whenUnsatisfiable"] = "ScheduleAnyway"
elif how == "unavailable-1":
    dep["spec"]["strategy"]["rollingUpdate"]["maxUnavailable"] = 1
elif how == "recreate":
    dep["spec"]["strategy"] = {"type": "Recreate"}
elif how == "grace-20":
    pod["terminationGracePeriodSeconds"] = 20
elif how == "no-prestop":
    del pod["containers"][0]["lifecycle"]
else:
    sys.exit("unknown mutation " + how)
yaml.safe_dump_all(docs, open(dst, "w", encoding="utf-8"), sort_keys=False)
SCPY
  # sc_fails FILE EXPECT MUTATION MESSAGE DESCRIPTION
  sc_fails() {
    "$contract_py" "$sc/mutate.py" "$1" "$sc/mutated.yaml" "$3" || { bad "$5 (mutation $3 failed)"; return; }
    contract "$sc/mutated.yaml" scaling t "$2"
    if [ "$rc" -eq 1 ] && grep -qF -- "$4" "$work/cout"; then ok "$5"; else bad "$5 (exit $rc)"; fi
  }
  sc_fails "$sc/orders-data.yaml" hpa replicas-with-hpa "next to an autoscaler; they would fight over the count" "replicas in the Deployment next to an autoscaler is named"
  sc_fails "$sc/orders-data.yaml" hpa no-hpa "expected an autoscaler" "a missing autoscaler is named"
  sc_fails "$sc/orders-data.yaml" hpa cpu-80 "a target of 70 percent" "a CPU target other than 70 percent is refused"
  sc_fails "$sc/orders-data.yaml" hpa memory-metric "a target of 70 percent" "an autoscaler on memory is refused"
  sc_fails "$sc/orders-data.yaml" hpa window-60 "the scale-down stabilisation window is 60" "a short scale-down window is named"
  sc_fails "$sc/orders-data.yaml" hpa min-1 "the autoscaler minimum is 1" "an autoscaler that can go down to one pod is named"
  sc_fails "$sc/orders-data.yaml" hpa max-equals-min "the autoscaler maximum must be above its minimum" "an autoscaler that cannot scale is named"
  sc_fails "$sc/orders-data.yaml" hpa other-target "does not target the Deployment orders" "an autoscaler for another Deployment is named"
  sc_fails "$sc/orders-data.yaml" hpa no-pdb "2 replicas at the start and 0 PodDisruptionBudgets" "a service with two replicas and no budget is named"
  sc_fails "$sc/gateway-memory.yaml" replicas=2 no-pdb "2 replicas at the start and 0 PodDisruptionBudgets" "and for fixed replicas"
  sc_fails "$sc/orders-data.yaml" hpa pdb-two "the budget must be maxUnavailable: 1" "a budget that allows two pods down is refused"
  sc_fails "$sc/orders-data.yaml" hpa pdb-min-available "the budget must be maxUnavailable: 1" "a minAvailable budget is refused"
  sc_fails "$sc/orders-data.yaml" hpa pdb-selector "the budget does not select the pods of the Deployment" "a budget that selects other pods is named"
  sc_fails "$sc/notifier-data.yaml" replicas=1 add-pdb "a PodDisruptionBudget on a single replica would block every node drain" "a budget on a single replica is named"
  sc_fails "$sc/orders-data.yaml" hpa no-zone "no topology spread constraint over topology.kubernetes.io/zone" "a missing spread over zones is named"
  sc_fails "$sc/orders-data.yaml" hpa no-node "no topology spread constraint over kubernetes.io/hostname" "a missing spread over nodes is named"
  sc_fails "$sc/orders-data.yaml" hpa no-spread "no topology spread constraint over kubernetes.io/hostname" "no spread at all is named"
  sc_fails "$sc/orders-data.yaml" hpa spread-selector "does not select the pods of the Deployment" "a spread that selects other pods is named"
  sc_fails "$sc/orders-data.yaml" hpa spread-mode "has no valid whenUnsatisfiable" "a spread mode Kubernetes does not know is named"
  sc_fails "$sc/orders-data.yaml" hpa spread-mixed "disagree on whenUnsatisfiable" "a hard rule for nodes and a soft one for zones is named"
  sc_fails "$sc/orders-data.yaml" hpa unavailable-1 "maxUnavailable 0" "a rollout that lowers capacity is refused"
  sc_fails "$sc/orders-data.yaml" hpa recreate "maxUnavailable 0" "a Recreate rollout is refused"
  sc_fails "$sc/orders-data.yaml" hpa grace-20 "the grace period 20 is shorter than the preStop sleep, the drain and the shutdown time (30s)" "a grace period shorter than the drain is named"
  sc_fails "$sc/orders-data.yaml" hpa no-prestop "no preStop sleep" "a missing preStop sleep is named"

  # The chart itself refuses what would fight or mean nothing.
  if sc_render orders data --set replicas=2 > "$sc/refused.out" 2>&1; then bad "the chart rendered replicas next to the autoscaler"; else ok "the chart refuses replicas next to the autoscaler"; fi
  check "and says what to do" grep -q 'replicas must not be set when autoscaling.enabled is true' "$sc/refused.out"
  if sc_render orders data --set autoscaling.maxReplicas=1 > /dev/null 2>&1; then bad "the chart rendered a maximum below the minimum"; else ok "the chart refuses a maximum below the minimum"; fi
  if sc_render orders data --set topologySpread.whenUnsatisfiable=Sometimes > "$sc/refused.out" 2>&1; then bad "the chart rendered an unknown spread mode"; else ok "the chart refuses an unknown spread mode"; fi
  check "and says which values are allowed" grep -q 'ScheduleAnyway or DoNotSchedule' "$sc/refused.out"
  sc_render orders data --set topologySpread.whenUnsatisfiable=DoNotSchedule > "$sc/hard.yaml" 2> /dev/null || true
  check "a production profile can make the spread a hard rule, for nodes and for zones" test "$(grep -c 'whenUnsatisfiable: DoNotSchedule' "$sc/hard.yaml")" = 2
  contract "$sc/hard.yaml" scaling t hpa
  check "and the render still passes" test "$rc" -eq 0
  sc_render orders data --set podDisruptionBudget.enabled=false > "$sc/nopdb.yaml" 2> /dev/null || true
  check "the budget can be switched off" test "$(grep -c 'kind: PodDisruptionBudget' "$sc/nopdb.yaml")" = 0
  sc_render orders data --set autoscaling.enabled=false --set replicas=3 > "$sc/fixed3.yaml" 2> /dev/null || true
  check "without the autoscaler the Deployment sets the count and the budget stays" test "$(grep -c '^  replicas: 3' "$sc/fixed3.yaml")" = 1 -a "$(grep -c 'kind: PodDisruptionBudget' "$sc/fixed3.yaml")" = 1
  check "the platform-apps project allows the autoscaler" grep -q 'kind: HorizontalPodAutoscaler' platform/argocd/bootstrap/appproject-platform-apps.yaml
fi

echo "Argo Rollouts mode of the service chart (the gateway)"

rl_apps="platform/argocd/apps"
check "only the gateway ApplicationSet passes rollout.enabled" test "$(grep -l 'rollout.enabled' "$rl_apps"/*.yaml | wc -l | tr -d ' ')" = 1 -a "$(grep -c 'name: rollout.enabled' "$rl_apps/83-apps-gateway.yaml")" = 1
check "it sets it from the cluster label platform.example/progressive-delivery and only in the data profile" test "$(sed -n '/name: rollout.enabled/,/name: rollout.analysis.enabled/p' "$rl_apps/83-apps-gateway.yaml" | grep -c -e 'platform.example/progressive-delivery' -e '"data"')" = 2
check "the analysis also needs the observability label" test "$(sed -n '/name: rollout.analysis.enabled/,/name: networkPolicy.serviceCidr/p' "$rl_apps/83-apps-gateway.yaml" | grep -c -e 'platform.example/progressive-delivery' -e 'platform.example/observability' -e '"data"')" = 3
check "neither value is forced to a string, because a string \"false\" would be true for Helm" test "$(sed -n '/name: rollout.enabled/,/name: networkPolicy.serviceCidr/p' "$rl_apps/83-apps-gateway.yaml" | grep -c 'forceString')" = 0
check "the gateway lists its rollout values file, and no other service has one" test "$(grep -c 'gateway-rollout.yaml' "$rl_apps/83-apps-gateway.yaml")" = 1 -a "$(find deploy/helm/values -name '*-rollout.yaml' | wc -l | tr -d ' ')" = 1
check "the rollout values file does not switch the Rollout on" test "$(grep -v '^ *#' deploy/helm/values/gateway-rollout.yaml | grep -c 'enabled')" = 0
check "and rollout.enabled is false there" test "$(sed -n '/^rollout:/,/^  revisionHistoryLimit/p' deploy/helm/service/values.yaml | grep -c 'enabled: false')" = 1
check "the platform-apps AppProject allows Rollout and AnalysisTemplate of argoproj.io, and nothing else of the group" test "$(grep -c 'group: argoproj.io' platform/argocd/bootstrap/appproject-platform-apps.yaml)" = 2 -a "$(grep -A1 'group: argoproj.io' platform/argocd/bootstrap/appproject-platform-apps.yaml | grep -c -e 'kind: Rollout$' -e 'kind: AnalysisTemplate$')" = 2
check "the orders ApplicationSet has no rollout setting" test "$(grep -c -i 'rollout' "$rl_apps/82-apps-orders.yaml")" = 0

if [ -z "$contract_py" ] || ! command -v helm > /dev/null 2>&1; then
  echo "  skip  needs helm and a Python with PyYAML"
else
  ro="$work/rollout-mode"
  rm -rf "$ro"
  mkdir -p "$ro"
  rv="deploy/helm/values"
  # ro_render PROFILE [HELM ARGS]: the gateway with the real values files, as the ApplicationSet gives them.
  ro_render() {
    local profile="$1"
    shift
    helm template gateway deploy/helm/service --namespace shop -f "$rv/images.yaml" -f "$rv/gateway.yaml" -f "$rv/gateway-$profile.yaml" \
      -f "$rv/cloud-aws.yaml" -f "$rv/gateway-rollout.yaml" --set networkPolicy.serviceCidr=203.0.113.0/24 "$@"
  }
  ro_render data > "$ro/dep.yaml" 2> /dev/null || true
  ro_render data --set rollout.enabled=true --set rollout.analysis.enabled=true > "$ro/roa.yaml" 2> /dev/null || true
  ro_render data --set rollout.enabled=true > "$ro/ron.yaml" 2> /dev/null || true
  ro_render memory > "$ro/dep-memory.yaml" 2> /dev/null || true
  ro_render memory --set rollout.enabled=true > "$ro/rom.yaml" 2> /dev/null || true
  mon="platform/observability/monitors/values.yaml"

  check "the default render has a Deployment and no Rollout, no AnalysisTemplate" test "$(grep -c '^kind: Deployment' "$ro/dep.yaml")" = 1 -a "$(grep -c -e '^kind: Rollout' -e '^kind: AnalysisTemplate' "$ro/dep.yaml")" = 0
  check "the rollout render has a Rollout and no Deployment" test "$(grep -c '^kind: Rollout' "$ro/roa.yaml")" = 1 -a "$(grep -c '^kind: Deployment' "$ro/roa.yaml")" = 0
  check "the AnalysisTemplate is rendered only with the analysis" test "$(grep -c '^kind: AnalysisTemplate' "$ro/roa.yaml")" = 1 -a "$(grep -c '^kind: AnalysisTemplate' "$ro/ron.yaml")" = 0
  check "every service in both profiles still renders a Deployment and nothing of Argo Rollouts" test "$(for s in gateway orders payments notifier; do for p in memory data; do helm template "$s" deploy/helm/service --namespace shop -f "$rv/images.yaml" -f "$rv/$s.yaml" -f "$rv/$s-$p.yaml" --set networkPolicy.serviceCidr=203.0.113.0/24 2> /dev/null; done; done | grep -c -e '^kind: Rollout' -e '^kind: AnalysisTemplate' -e 'apiVersion: argoproj.io')" = 0
  check "the Rollout has no replicas field next to the autoscaler" test "$(awk '/^kind: Rollout/,/^  strategy:/' "$ro/roa.yaml" | grep -c '^  replicas:')" = 0
  check "without the autoscaler (memory profile) it has two" test "$(awk '/^kind: Rollout/,/^  strategy:/' "$ro/rom.yaml" | grep -c '^  replicas: 2')" = 1
  check "the autoscaler targets the Rollout" test "$(sed -n '/scaleTargetRef:/,/name:/p' "$ro/roa.yaml" | grep -c -e 'apiVersion: argoproj.io/v1alpha1' -e 'kind: Rollout')" = 2
  check "the Rollout is a canary with no traffic router, a progress deadline that aborts and no abort delay" test "$(grep -c -e '^  progressDeadlineSeconds: 600' -e '^  progressDeadlineAbort: true' -e '^    canary:' "$ro/roa.yaml")" = 3 -a "$(grep -c -e 'trafficRouting' -e 'abortScaleDownDelaySeconds' "$ro/roa.yaml")" = 0
  check "the topology spread tells the revisions apart with the label the Rollout controller sets" test "$(grep -c 'rollouts-pod-template-hash' "$ro/roa.yaml")" = 2 -a "$(grep -c '^ *- pod-template-hash' "$ro/roa.yaml")" = 0
  check "and a Deployment with the one the Deployment controller sets" test "$(grep -c '^ *- pod-template-hash' "$ro/dep.yaml")" = 2

  contract "$ro/roa.yaml" rollout t "$ro/dep.yaml" analysis "$mon"
  check "the gateway as a Rollout with the analysis passes: the same pod template, selector and objects as the Deployment" test "$rc" -eq 0
  contract "$ro/ron.yaml" rollout t "$ro/dep.yaml" no-analysis "$mon"
  check "and without the analysis" test "$rc" -eq 0
  contract "$ro/rom.yaml" rollout t "$ro/dep-memory.yaml" no-analysis "$mon"
  check "and in the memory profile, with fixed replicas" test "$rc" -eq 0
  for f in roa ron; do
    contract "$ro/$f.yaml" scaling t hpa
    check "the scaling contract holds for the Rollout render ($f): autoscaler on the Rollout, budget, spread, canary without unavailable pods" test "$rc" -eq 0
    contract "$ro/$f.yaml" network-policies t
    check "the pods of the Rollout ($f) are covered by the default deny" test "$rc" -eq 0
    contract "$ro/$f.yaml" project-fit t platform/argocd/bootstrap/appproject-platform-apps.yaml shop
    check "everything the Rollout render ($f) holds is allowed by the platform-apps AppProject" test "$rc" -eq 0
  done
  contract "$ro/rom.yaml" scaling t replicas=2
  check "the memory profile Rollout keeps its two fixed replicas and its budget" test "$rc" -eq 0
  contract "$ro/roa.yaml" rollout t "$ro/dep.yaml" no-analysis "$mon"
  check "a render with the analysis is refused when none is wanted" grep -q 'asked to have no analysis' "$work/cout"
  contract "$ro/ron.yaml" rollout t "$ro/dep.yaml" analysis "$mon"
  check "and a render without it is refused when it is wanted" grep -q 'expected one AnalysisTemplate, found 0' "$work/cout"

  rr_refused() {
    local what="$1"
    shift
    if ro_render data --set rollout.enabled=true "$@" > /dev/null 2> "$ro/refused.err"; then bad "the chart rendered a Rollout with $what"; else ok "the chart refuses a Rollout with $what"; fi
  }
  rr_refused "no steps" --set 'rollout.steps=null'
  check "and says why" grep -q 'rollout.steps must list at least one step' "$ro/refused.err"
  rr_refused "no progress deadline" --set rollout.progressDeadlineSeconds=0
  check "and says why (the deadline)" grep -q 'rollout.progressDeadlineSeconds must be set' "$ro/refused.err"
  rr_refused "an analysis that does not name its service" --set rollout.analysis.enabled=true --set rollout.analysis.service=""
  check "and says why (the service)" grep -q 'rollout.analysis.service must name the service label' "$ro/refused.err"
  rr_refused "no minimum request count" --set rollout.analysis.enabled=true --set rollout.analysis.service=gateway --set rollout.analysis.minRequests=0
  check "and says why (the minimum)" grep -q 'rollout.analysis.minRequests must be at least 1' "$ro/refused.err"
  rr_refused "a threshold above 1" --set rollout.analysis.enabled=true --set rollout.analysis.service=gateway --set rollout.analysis.fastRatio=1.5
  check "and says why (the threshold)" grep -q 'must be above 0 and at most 1' "$ro/refused.err"
  rr_refused "maxUnavailable above the budget" --set rollout.maxUnavailable=2
  check "and says why (the budget)" grep -q 'rollout.maxUnavailable must not be above podDisruptionBudget.maxUnavailable' "$ro/refused.err"
  if ro_render data --set rollout.enabled=true --set replicas=3 > /dev/null 2>&1; then bad "a Rollout rendered with replicas next to the autoscaler"; else ok "replicas next to the autoscaler is refused in Rollout mode too"; fi

  cat > "$ro/mutate.py" << 'ROPY'
import copy
import sys

import yaml

src, dst, how = sys.argv[1:4]
docs = [d for d in yaml.safe_load_all(open(src, encoding="utf-8")) if d]


def one(kind):
    return next(d for d in docs if d["kind"] == kind)


ro = one("Rollout")
spec = ro["spec"]
canary = spec["strategy"]["canary"]
pod = spec["template"]["spec"]
tpl = next((d for d in docs if d["kind"] == "AnalysisTemplate"), None)
metrics = tpl["spec"]["metrics"] if tpl else []
if how == "no-deadline":
    del spec["progressDeadlineSeconds"]
elif how == "no-abort":
    spec["progressDeadlineAbort"] = False
elif how == "no-steps":
    canary["steps"] = []
elif how == "pause-only":
    canary["steps"] = [{"pause": {"duration": "5m"}}]
elif how == "falling-weights":
    canary["steps"] = [{"setWeight": 50}, {"pause": {"duration": "5m"}}, {"setWeight": 25}, {"pause": {"duration": "5m"}}]
elif how == "traffic-routing":
    canary["trafficRouting"] = {"istio": {}}
elif how == "unavailable":
    canary["maxUnavailable"] = 1
elif how == "abort-delay":
    canary["abortScaleDownDelaySeconds"] = 30
elif how == "image":
    pod["containers"][0]["image"] = "ghcr.io/example/other:1"
elif how == "probe":
    del pod["containers"][0]["readinessProbe"]
elif how == "priority":
    pod["priorityClassName"] = "platform-observability"
elif how == "spread-key":
    for c in pod["topologySpreadConstraints"]:
        c["matchLabelKeys"] = ["pod-template-hash"]
elif how == "selector":
    spec["selector"]["matchLabels"]["extra"] = "x"
elif how == "replicas-with-hpa":
    spec["replicas"] = 2
elif how == "hpa-deployment":
    one("HorizontalPodAutoscaler")["spec"]["scaleTargetRef"] = {"apiVersion": "apps/v1", "kind": "Deployment", "name": "gateway"}
elif how == "service-hash":
    one("Service")["spec"]["selector"]["rollouts-pod-template-hash"] = "abc"
elif how == "service-port":
    one("Service")["spec"]["ports"][0]["port"] = 9999
elif how == "extra-deployment":
    d = copy.deepcopy(ro)
    d["kind"] = "Deployment"
    docs.append(d)
elif how == "root":
    spec["template"]["spec"]["securityContext"]["runAsNonRoot"] = False
    pod["containers"][0]["securityContext"]["runAsNonRoot"] = False
elif how == "no-failure-condition":
    del metrics[0]["failureCondition"]
elif how == "no-success-condition":
    del metrics[1]["successCondition"]
elif how == "no-failure-limit":
    del metrics[0]["failureLimit"]
elif how == "no-inconclusive-limit":
    del metrics[1]["inconclusiveLimit"]
elif how == "no-interval":
    del metrics[0]["interval"]
elif how == "weak-threshold":
    metrics[0]["successCondition"] = "result[0] >= 0.5"
    metrics[0]["failureCondition"] = "result[0] < 0.5"
elif how == "strict-threshold":
    metrics[1]["successCondition"] = "result[0] >= 0.99"
    metrics[1]["failureCondition"] = "result[0] < 0.99"
elif how == "gap-conditions":
    metrics[0]["failureCondition"] = "result[0] < 0.9"
elif how == "all-pods":
    for m in metrics:
        q = m["provider"]["prometheus"]["query"]
        m["provider"]["prometheus"]["query"] = q.replace("gateway-{{args.canary-hash}}-.+", ".+")
elif how == "no-nan":
    q = metrics[0]["provider"]["prometheus"]["query"]
    metrics[0]["provider"]["prometheus"]["query"] = q.replace(" or vector(NaN)", "")
elif how == "no-minimum":
    q = metrics[1]["provider"]["prometheus"]["query"]
    metrics[1]["provider"]["prometheus"]["query"] = q.replace(" >= 20)) or vector(NaN)", ")) or vector(NaN)")
elif how == "address":
    metrics[0]["provider"]["prometheus"]["address"] = "http://prometheus.example.test:9090"
elif how == "operational-routes":
    for m in metrics:
        q = m["provider"]["prometheus"]["query"]
        m["provider"]["prometheus"]["query"] = q.replace("/healthz|/readyz|/metrics|/version", "/nothing")
elif how == "no-hash-arg":
    del canary["analysis"]["args"]
elif how == "no-starting-step":
    del canary["analysis"]["startingStep"]
elif how == "no-analysis-in-rollout":
    del canary["analysis"]
elif how == "other-template":
    canary["analysis"]["templates"][0]["templateName"] = "other"
elif how == "short-pauses":
    canary["steps"] = [{"setWeight": 25}, {"pause": {"duration": "1m"}}, {"setWeight": 50}, {"pause": {"duration": "1m"}}]
elif how == "slow-start":
    for m in metrics:
        m["initialDelay"] = "10m"
elif how == "one-metric":
    del metrics[1]
else:
    sys.exit("unknown mutation " + how)
yaml.safe_dump_all(docs, open(dst, "w", encoding="utf-8"), sort_keys=False)
ROPY
  # ro_fails FILE DEPLOYMENT MODE MUTATION MESSAGE DESCRIPTION
  ro_fails() {
    "$contract_py" "$ro/mutate.py" "$1" "$ro/mutated.yaml" "$4" || { bad "$6 (mutation $4 failed)"; return; }
    contract "$ro/mutated.yaml" rollout t "$2" "$3" "$mon"
    if [ "$rc" -eq 1 ] && grep -qF -- "$5" "$work/cout"; then ok "$6"; else bad "$6 (exit $rc)"; fi
  }
  a="$ro/roa.yaml"
  d="$ro/dep.yaml"
  ro_fails "$a" "$d" analysis no-deadline "the Rollout has no progress deadline" "a Rollout without a progress deadline is named"
  ro_fails "$a" "$d" analysis no-abort "does not abort when it passes its progress deadline" "a Rollout that does not abort on its deadline is named"
  ro_fails "$a" "$d" analysis no-steps "the canary has no steps with a setWeight" "a Rollout without steps is named"
  ro_fails "$a" "$d" analysis pause-only "the canary has no steps with a setWeight" "steps that only pause are named"
  ro_fails "$a" "$d" analysis falling-weights "must rise and stay between 0 and 100" "weights that fall are named"
  ro_fails "$a" "$d" analysis traffic-routing "sets trafficRouting" "a traffic router is named"
  ro_fails "$a" "$d" analysis unavailable "the canary must have maxUnavailable 0" "a canary that may lower capacity is named"
  ro_fails "$a" "$d" analysis abort-delay "abortScaleDownDelaySeconds is set" "a setting the project documents only for a traffic router is named"
  ro_fails "$a" "$d" analysis image "the pod template of the Rollout differs from the pod template of the Deployment" "a different image in the Rollout is named"
  ro_fails "$a" "$d" analysis probe "the pod template of the Rollout differs from the pod template of the Deployment" "a missing probe in the Rollout is named"
  ro_fails "$a" "$d" analysis priority "the pod template of the Rollout differs from the pod template of the Deployment" "another priority class in the Rollout is named"
  ro_fails "$a" "$d" analysis spread-key "must tell the revisions apart with rollouts-pod-template-hash" "the Deployment's revision label in a Rollout is named"
  ro_fails "$a" "$d" analysis selector "the selector of the Rollout differs from the selector of the Deployment" "a different selector is named"
  ro_fails "$a" "$d" analysis replicas-with-hpa "the Rollout sets replicas next to an autoscaler" "replicas next to the autoscaler are named"
  ro_fails "$a" "$d" analysis hpa-deployment "does not target the Rollout" "an autoscaler that still targets the Deployment is named"
  ro_fails "$a" "$d" analysis service-hash "must select the labels that the stable and the canary pods share" "a Service that selects one revision is named"
  ro_fails "$a" "$d" analysis service-port "the objects other than the workload and the analysis are not the same" "a Service that differs between the modes is named"
  ro_fails "$a" "$d" analysis extra-deployment "the Rollout render still has a Deployment" "a Deployment next to the Rollout is named"
  ro_fails "$a" "$d" analysis no-failure-condition "metric success-ratio has no failureCondition" "a metric without a failure condition is named"
  ro_fails "$a" "$d" analysis no-success-condition "metric fast-ratio has no successCondition" "a metric without a success condition is named"
  ro_fails "$a" "$d" analysis no-failure-limit "metric success-ratio has no failureLimit" "a metric without a failure limit is named"
  ro_fails "$a" "$d" analysis no-inconclusive-limit "metric fast-ratio has no inconclusiveLimit" "a metric without an inconclusive limit is named"
  ro_fails "$a" "$d" analysis no-interval "metric success-ratio needs an interval and an initialDelay" "a metric without an interval is named"
  ro_fails "$a" "$d" analysis weak-threshold "metric success-ratio has the threshold 0.5, which is not between the SLO objective 0.995" "a success threshold far below the SLO is named"
  ro_fails "$a" "$d" analysis strict-threshold "metric fast-ratio has the threshold 0.99, which is not between the SLO objective 0.95" "a latency threshold above the SLO is named"
  ro_fails "$a" "$d" analysis gap-conditions "metric success-ratio must have the conditions result[0] >= T and result[0] < T with the same T" "conditions with a gap between them are named"
  ro_fails "$a" "$d" analysis all-pods "does not select the canary pods only" "a query on all pods is named"
  ro_fails "$a" "$d" analysis no-nan "has no no-data value (or vector(NaN))" "a query without a no-data value is named"
  ro_fails "$a" "$d" analysis no-minimum "metric fast-ratio has no minimum request count in the query" "a query without a minimum request count is named"
  ro_fails "$a" "$d" analysis address "does not query the in-cluster Prometheus Service on port 9090" "another Prometheus address is named"
  ro_fails "$a" "$d" analysis operational-routes "counts the operational routes" "a query that counts /healthz is named"
  ro_fails "$a" "$d" analysis no-hash-arg "does not pass the canary pod template hash" "a Rollout that does not pass the hash is named"
  ro_fails "$a" "$d" analysis no-starting-step "the background analysis has no startingStep" "an analysis with no starting step is named"
  ro_fails "$a" "$d" analysis no-analysis-in-rollout "the Rollout has no background analysis" "a Rollout that does not use its analysis is named"
  ro_fails "$a" "$d" analysis other-template "the Rollout analysis does not use the AnalysisTemplate gateway-canary" "a Rollout that names another template is named"
  ro_fails "$a" "$d" analysis short-pauses "an idle canary would be promoted before it is decided" "pauses shorter than the analysis are named"
  ro_fails "$a" "$d" analysis slow-start "an idle canary would be promoted before it is decided" "an analysis that starts too late is named"
  ro_fails "$a" "$d" analysis one-metric "the AnalysisTemplate must have two metrics" "an analysis with one metric is named"
  # The Rollout is subject to the same security rules as any workload.
  "$contract_py" "$ro/mutate.py" "$a" "$ro/mutated.yaml" root
  rc=0
  "$contract_py" scripts/rendered-security-check.py t < "$ro/mutated.yaml" > "$work/cout" 2>&1 || rc=$?
  check "a Rollout that may run as root is refused by the rendered security check, which names the Rollout" test "$rc" -eq 1 -a "$(grep -c 'Rollout' "$work/cout")" -ge 1
  "$contract_py" "$ro/mutate.py" "$ro/ron.yaml" "$ro/mutated.yaml" unavailable
  contract "$ro/mutated.yaml" scaling t hpa
  check "the scaling contract names a canary that may lower capacity" grep -q 'the canary must have maxUnavailable 0 and a surge' "$work/cout"
  "$contract_py" "$ro/mutate.py" "$ro/ron.yaml" "$ro/mutated.yaml" hpa-deployment
  contract "$ro/mutated.yaml" scaling t hpa
  check "and an autoscaler that targets a Deployment which is not there" grep -q 'does not target the Rollout gateway' "$work/cout"
fi

echo "chart-contract-check.py (PostgreSQL instances, priority classes, scaling alerts)"

if [ -z "$contract_py" ] || ! command -v helm > /dev/null 2>&1; then
  echo "  skip  needs helm and a Python with PyYAML"
else
  pm="$work/pm"
  rm -rf "$pm"
  mkdir -p "$pm"
  pgc=platform/data/postgres
  helm template postgres "$pgc" --namespace data -f "$pgc/values.yaml" -f "$pgc/values-standard.yaml" > "$pm/pg2.yaml" 2> /dev/null || true
  helm template postgres "$pgc" --namespace data -f "$pgc/values.yaml" -f "$pgc/values-standard.yaml" --set cluster.instances=1 > "$pm/pg1.yaml" 2> /dev/null || true
  helm template postgres "$pgc" --namespace data -f "$pgc/values.yaml" -f "$pgc/values-standard.yaml" -f "$pgc/values-ha.yaml" > "$pm/pg3.yaml" 2> /dev/null || true
  helm template pc platform/addons/priority-classes > "$pm/classes.yaml" 2> /dev/null || true
  helm template m platform/observability/monitors --namespace observability > "$pm/monitors.yaml" 2> /dev/null || true

  contract "$pm/pg2.yaml" postgres-ha t 2
  check "the standard profile renders two instances, off one node, asynchronous, updated by switchover, with the operator's budgets" test "$rc" -eq 0
  contract "$pm/pg1.yaml" postgres-ha t 1
  check "cluster.instances=1 goes back to one instance with no budget" test "$rc" -eq 0
  contract "$pm/pg3.yaml" postgres-ha t 3
  check "the high availability profile renders three" test "$rc" -eq 0
  check "and requires the instances to be on different nodes" test "$(grep -c 'podAntiAffinityType: required' "$pm/pg3.yaml")" = 1
  check "the standard profile only prefers it, so two nodes lost do not leave a pod Pending" test "$(grep -c 'podAntiAffinityType: preferred' "$pm/pg2.yaml")" = 1
  check "the standard profile does not order the zones as a rule" grep -q 'whenUnsatisfiable: ScheduleAnyway' "$pm/pg2.yaml"
  check "the chart renders no PodDisruptionBudget of its own" test "$(cat "$pm"/pg*.yaml | grep -c 'kind: PodDisruptionBudget')" = 0
  contract "$pm/pg1.yaml" postgres-ha t 2
  check "a render with one instance is not accepted as two" grep -q 'instances is 1, expected 2' "$work/cout"

  cat > "$pm/mutate.py" << 'PMPY'
import sys

import yaml

src, dst, how = sys.argv[1:4]
docs = [d for d in yaml.safe_load_all(open(src, encoding="utf-8")) if d]


def one(kind):
    return next(d for d in docs if d["kind"] == kind)


def rules(documents):
    return [r for d in documents if d["kind"] == "PrometheusRule" and d["metadata"]["name"] == "scaling"
            for g in d["spec"]["groups"] for r in g["rules"]]


if how == "add-pdb":
    docs.append({"apiVersion": "policy/v1", "kind": "PodDisruptionBudget", "metadata": {"name": "x"}, "spec": {"maxUnavailable": 1}})
elif how == "pdb-off":
    one("Cluster")["spec"]["enablePDB"] = False
elif how == "pdb-on":
    one("Cluster")["spec"]["enablePDB"] = True
elif how == "no-affinity":
    del one("Cluster")["spec"]["affinity"]
elif how == "no-zone":
    del one("Cluster")["spec"]["topologySpreadConstraints"]
elif how == "sync":
    one("Cluster")["spec"]["minSyncReplicas"] = 1
    one("Cluster")["spec"]["maxSyncReplicas"] = 1
elif how == "restart":
    one("Cluster")["spec"]["primaryUpdateMethod"] = "restart"
elif how == "supervised":
    one("Cluster")["spec"]["primaryUpdateStrategy"] = "supervised"
elif how == "delay-3600":
    one("Cluster")["spec"]["switchoverDelay"] = 3600
elif how == "no-class":
    del one("Cluster")["spec"]["priorityClassName"]
elif how == "wrong-class":
    one("Cluster")["spec"]["priorityClassName"] = "platform-apps"
elif how == "swap-classes":
    a = next(d for d in docs if d["metadata"]["name"] == "platform-apps")
    b = next(d for d in docs if d["metadata"]["name"] == "platform-observability")
    a["value"], b["value"] = b["value"], a["value"]
elif how == "default-class":
    next(d for d in docs if d["metadata"]["name"] == "platform-observability")["globalDefault"] = True
elif how == "drop-class":
    docs = [d for d in docs if d["metadata"]["name"] != "platform-observability"]
elif how == "page":
    next(r for r in rules(docs) if r["alert"] == "PodsPending")["labels"]["severity"] = "page"
elif how == "short-for":
    next(r for r in rules(docs) if r["alert"] == "HpaAtMaxReplicas")["for"] = "5m"
elif how == "bad-anchor":
    next(r for r in rules(docs) if r["alert"] == "PodsPending")["annotations"]["runbook_url"] = "https://example.test/docs/runbooks/alerts.md#nowhere"
elif how == "other-metric":
    next(r for r in rules(docs) if r["alert"] == "PodsPending")["expr"] = 'kube_pod_info{namespace="shop"} == 1'
elif how == "drop-alert":
    for d in docs:
        if d["kind"] == "PrometheusRule" and d["metadata"]["name"] == "scaling":
            for g in d["spec"]["groups"]:
                g["rules"] = [r for r in g["rules"] if r["alert"] != "PodDisruptionBudgetBlocked"]
elif how.startswith("delivery-"):
    delivery = [r for d in docs if d["kind"] == "PrometheusRule" and d["metadata"]["name"] == "delivery" for g in d["spec"]["groups"] for r in g["rules"]]

    def alert(name):
        return next(r for r in delivery if r["alert"] == name)

    if how == "delivery-page":
        alert("RolloutAborted")["labels"]["severity"] = "page"
    elif how == "delivery-short-for":
        alert("RolloutPausedTooLong")["for"] = "5m"
    elif how == "delivery-bad-anchor":
        alert("AnalysisRunFailed")["annotations"]["runbook_url"] = "https://example.test/docs/runbooks/progressive-delivery.md#nowhere"
    elif how == "delivery-wrong-anchor":
        alert("AnalysisRunFailed")["annotations"]["runbook_url"] = alert("AnalysisRunError")["annotations"]["runbook_url"]
    elif how == "delivery-other-doc":
        alert("RolloutDegraded")["annotations"]["runbook_url"] = "https://example.test/docs/runbooks/alerts.md#rollout-degraded"
    elif how == "delivery-other-metric":
        alert("RolloutAborted")["expr"] = 'kube_pod_info{namespace="shop"} == 1'
    elif how == "delivery-no-namespace":
        alert("AnalysisRunFailed")["expr"] = 'analysis_run_info{phase="Failed"} == 1'
    elif how == "delivery-no-summary":
        del alert("RolloutsControllerDown")["annotations"]["summary"]
    elif how == "delivery-drop":
        for d in docs:
            if d["kind"] == "PrometheusRule" and d["metadata"]["name"] == "delivery":
                for g in d["spec"]["groups"]:
                    g["rules"] = [r for r in g["rules"] if r["alert"] != "AnalysisRunError"]
    elif how == "delivery-extra":
        delivery.append(dict(alert("RolloutAborted"), alert="Unknown"))
        for d in docs:
            if d["kind"] == "PrometheusRule" and d["metadata"]["name"] == "delivery":
                d["spec"]["groups"][0]["rules"].append(dict(alert("RolloutAborted"), alert="Unknown"))
    else:
        sys.exit("unknown mutation " + how)
elif how.startswith("platform-"):
    group = next(g for d in docs if d["kind"] == "PrometheusRule" and d["metadata"]["name"] == "platform" for g in d["spec"]["groups"])

    def alert(name):
        return next(r for r in group["rules"] if r["alert"] == name)

    def podmonitor():
        return next(d for d in docs if d["kind"] == "PodMonitor" and d["metadata"]["name"] == "argocd-application-controller")

    if how == "platform-page":
        alert("PodCrashLooping")["labels"]["severity"] = "page"
    elif how == "platform-short-for":
        alert("ArgoCDApplicationUnhealthy")["for"] = "10m"
    elif how == "platform-wrong-anchor":
        alert("ArgoCDSyncFailed")["annotations"]["runbook_url"] = "https://example.test/docs/runbooks/alerts.md#argo-cd-application-unhealthy"
    elif how == "platform-other-metric":
        alert("ArgoCDApplicationUnhealthy")["expr"] = 'argocd_app_health{namespace="argocd", health_status="Degraded"} == 1'
    elif how == "platform-no-namespace":
        alert("PodCrashLooping")["expr"] = 'kube_pod_container_status_waiting_reason{reason="CrashLoopBackOff"} >= 1'
    elif how == "platform-no-description":
        del alert("AlertmanagerNotificationsFailing")["annotations"]["description"]
    elif how == "platform-drop":
        group["rules"] = [r for r in group["rules"] if r["alert"] != "AlertmanagerNotificationsFailing"]
    elif how == "platform-extra":
        group["rules"].append(dict(alert("PodCrashLooping"), alert="Unknown"))
    elif how == "platform-no-podmonitor":
        docs[:] = [d for d in docs if not (d["kind"] == "PodMonitor" and d["metadata"]["name"] == "argocd-application-controller")]
    elif how == "platform-podmonitor-port":
        podmonitor()["spec"]["podMetricsEndpoints"][0]["port"] = "http"
    elif how == "platform-podmonitor-namespaces":
        podmonitor()["spec"]["namespaceSelector"] = {"any": True}
    else:
        sys.exit("unknown mutation " + how)
else:
    sys.exit("unknown mutation " + how)
yaml.safe_dump_all(docs, open(dst, "w", encoding="utf-8"), sort_keys=False)
PMPY
  # pm_fails FILE MUTATION MESSAGE DESCRIPTION CHECK ARGS...: the mutated file must fail the check with the message
  pm_fails() {
    local file="$1" how="$2" message="$3" description="$4"
    shift 4
    "$contract_py" "$pm/mutate.py" "$file" "$pm/mutated.yaml" "$how" || { bad "$description (mutation $how failed)"; return; }
    contract "$pm/mutated.yaml" "$@"
    if [ "$rc" -eq 1 ] && grep -qF -- "$message" "$work/cout"; then ok "$description"; else bad "$description (exit $rc)"; fi
  }
  pm_fails "$pm/pg2.yaml" add-pdb "the chart renders a PodDisruptionBudget" "a budget of our own next to the operator's is named" postgres-ha t 2
  pm_fails "$pm/pg2.yaml" pdb-off "with 2 instances enablePDB must be true" "two instances without the operator's budgets are named" postgres-ha t 2
  pm_fails "$pm/pg1.yaml" pdb-on "a single instance must have enablePDB: false" "a budget on a single instance is named" postgres-ha t 1
  pm_fails "$pm/pg2.yaml" no-affinity "the instances must avoid sharing a node" "instances that may share a node are named" postgres-ha t 2
  pm_fails "$pm/pg2.yaml" no-zone "the instances need one spread over topology.kubernetes.io/zone" "no zone spread is named" postgres-ha t 2
  pm_fails "$pm/pg2.yaml" sync "synchronous replication is on" "synchronous replicas are named (the profile is asynchronous)" postgres-ha t 2
  pm_fails "$pm/pg2.yaml" restart "primaryUpdateMethod must be switchover" "an in-place restart of the primary is named" postgres-ha t 2
  pm_fails "$pm/pg2.yaml" supervised "primaryUpdateStrategy must be unsupervised" "a manual primary update is named" postgres-ha t 2
  pm_fails "$pm/pg2.yaml" delay-3600 "switchoverDelay 3600 must be set, and at most 900 seconds" "the operator's default hour for a switchover is named" postgres-ha t 2
  pm_fails "$pm/pg2.yaml" no-class "the Cluster must use platform-addons-critical" "a database without its priority class is named" postgres-ha t 2

  contract "$pm/pg2.yaml" priority t platform-addons-critical
  check "the PostgreSQL Cluster and its gate Job have the class of the data layer" test "$rc" -eq 0
  pm_fails "$pm/pg2.yaml" no-class "Cluster/platform-pg has priorityClassName None, expected platform-addons-critical" "a Cluster with no class is named" priority t platform-addons-critical
  pm_fails "$pm/pg2.yaml" wrong-class "Cluster/platform-pg has priorityClassName 'platform-apps'" "a database on the class of the services is named" priority t platform-addons-critical
  contract "$pm/pg2.yaml" priority t platform-addons-critical Job/not-there
  check "an exception that is not in the render is named, so the list does not go stale" grep -q 'the exception Job/not-there is not in the render' "$work/cout"
  contract "$pm/monitors.yaml" priority t platform-addons-critical
  check "a render with no pod in it is not accepted as passing" grep -q 'no pod or pod-creating resource found' "$work/cout"

  contract "$pm/classes.yaml" priority-classes t
  check "the priority classes are in order: add-ons, services, observability" test "$rc" -eq 0
  pm_fails "$pm/classes.yaml" swap-classes "the values must fall in the order" "the stack ranked above the services is named" priority-classes t
  pm_fails "$pm/classes.yaml" default-class "is the global default" "a class that becomes the default is named" priority-classes t
  pm_fails "$pm/classes.yaml" drop-class "PriorityClass platform-observability is missing" "a missing class is named" priority-classes t

  contract "$pm/monitors.yaml" scaling-rules t docs/runbooks/alerts.md
  check "the four scaling alerts are tickets, wait long enough, use known metrics and link to headings of the runbook" test "$rc" -eq 0
  pm_fails "$pm/monitors.yaml" page "PodsPending must have severity ticket" "a scaling alert that pages is named" scaling-rules t docs/runbooks/alerts.md
  pm_fails "$pm/monitors.yaml" short-for "HpaAtMaxReplicas waits 5m and must wait at least 15m" "a duration below the minimum is named" scaling-rules t docs/runbooks/alerts.md
  pm_fails "$pm/monitors.yaml" bad-anchor "points at #nowhere, which is not a heading of the alerts runbook" "a runbook link to a heading that does not exist is named" scaling-rules t docs/runbooks/alerts.md
  pm_fails "$pm/monitors.yaml" other-metric "PodsPending uses the metrics ['kube_pod_info']" "a metric that was not checked is named" scaling-rules t docs/runbooks/alerts.md
  pm_fails "$pm/monitors.yaml" drop-alert "the alert PodDisruptionBudgetBlocked is missing" "a missing alert is named" scaling-rules t docs/runbooks/alerts.md

  contract "$pm/monitors.yaml" delivery-rules t docs/runbooks/progressive-delivery.md
  check "the seven delivery alerts are tickets, wait long enough, use the metrics of the controller and link to headings of the progressive delivery runbook" test "$rc" -eq 0
  dr="docs/runbooks/progressive-delivery.md"
  pm_fails "$pm/monitors.yaml" delivery-page "RolloutAborted must have severity ticket" "a delivery alert that pages is named" delivery-rules t "$dr"
  pm_fails "$pm/monitors.yaml" delivery-short-for "RolloutPausedTooLong waits 5m and must wait at least 30m" "a delivery alert with a short wait is named" delivery-rules t "$dr"
  pm_fails "$pm/monitors.yaml" delivery-bad-anchor "points at #nowhere, and should point at #analysis-run-failed" "a runbook link to a heading that does not exist is named" delivery-rules t "$dr"
  pm_fails "$pm/monitors.yaml" delivery-wrong-anchor "AnalysisRunFailed points at #analysis-run-error, and should point at #analysis-run-failed" "a runbook link to the heading of another alert is named" delivery-rules t "$dr"
  pm_fails "$pm/monitors.yaml" delivery-other-doc "the runbook_url of RolloutDegraded is not a link to docs/runbooks/progressive-delivery.md with an anchor" "a link to another runbook is named" delivery-rules t "$dr"
  pm_fails "$pm/monitors.yaml" delivery-other-metric "RolloutAborted uses the metrics ['kube_pod_info'] and should use ['rollout_info']" "a metric that was not checked is named" delivery-rules t "$dr"
  pm_fails "$pm/monitors.yaml" delivery-no-namespace "AnalysisRunFailed does not select a namespace" "an alert on every namespace is named" delivery-rules t "$dr"
  pm_fails "$pm/monitors.yaml" delivery-no-summary "RolloutsControllerDown has no summary" "an alert without a summary is named" delivery-rules t "$dr"
  pm_fails "$pm/monitors.yaml" delivery-drop "the alert AnalysisRunError is missing" "a missing delivery alert is named" delivery-rules t "$dr"
  pm_fails "$pm/monitors.yaml" delivery-extra "the alert Unknown is not one the check knows" "an alert the check does not know is named" delivery-rules t "$dr"
  check "the ServiceMonitor of the controller keeps the namespace label of the rollouts (honorLabels), which every delivery alert selects on" test "$(awk '/^kind: ServiceMonitor/,0' "$pm/monitors.yaml" | sed -n '/name: argo-rollouts$/,/^---/p' | grep -c 'honorLabels: true')" = 1
  contract "$pm/monitors.yaml" platform-rules t docs/runbooks/alerts.md
  check "the four platform alerts are tickets, wait long enough, use their own metrics, select a namespace and link to their headings, and Argo CD is scraped" test "$rc" -eq 0
  pm_fails "$pm/monitors.yaml" platform-page "PodCrashLooping must have severity ticket" "a platform alert that pages is named" platform-rules t docs/runbooks/alerts.md
  pm_fails "$pm/monitors.yaml" platform-short-for "ArgoCDApplicationUnhealthy waits 10m and must wait at least 30m" "a platform alert with a short wait is named" platform-rules t docs/runbooks/alerts.md
  pm_fails "$pm/monitors.yaml" platform-wrong-anchor "ArgoCDSyncFailed points at #argo-cd-application-unhealthy, and should point at #argo-cd-sync-failed" "a runbook link to the heading of another alert is named" platform-rules t docs/runbooks/alerts.md
  pm_fails "$pm/monitors.yaml" platform-other-metric "ArgoCDApplicationUnhealthy uses the metrics ['argocd_app_health'] and should use ['argocd_app_info']" "a metric Argo CD does not expose is named" platform-rules t docs/runbooks/alerts.md
  pm_fails "$pm/monitors.yaml" platform-no-namespace "PodCrashLooping does not select a namespace" "a crash loop alert on every namespace is named" platform-rules t docs/runbooks/alerts.md
  pm_fails "$pm/monitors.yaml" platform-no-description "AlertmanagerNotificationsFailing has no description" "an alert without a description is named" platform-rules t docs/runbooks/alerts.md
  pm_fails "$pm/monitors.yaml" platform-drop "the alert AlertmanagerNotificationsFailing is missing" "a missing platform alert is named" platform-rules t docs/runbooks/alerts.md
  pm_fails "$pm/monitors.yaml" platform-extra "the alert Unknown is not one the check knows" "a platform alert the check does not know is named" platform-rules t docs/runbooks/alerts.md
  pm_fails "$pm/monitors.yaml" platform-no-podmonitor "the Argo CD alerts need one PodMonitor for the application controller, found 0" "Argo CD alerts with nothing scraping Argo CD are named" platform-rules t docs/runbooks/alerts.md
  pm_fails "$pm/monitors.yaml" platform-podmonitor-port "must scrape the port metrics, not ['http']" "a PodMonitor on another port is named" platform-rules t docs/runbooks/alerts.md
  pm_fails "$pm/monitors.yaml" platform-podmonitor-namespaces "must select the argocd namespace only" "a PodMonitor over every namespace is named" platform-rules t docs/runbooks/alerts.md
  check "the progressive delivery dashboard is one of the dashboards, with the same uid as its file name" test "$(grep -c '"uid": "sre-delivery"' platform/observability/dashboards/files/sre-delivery.json)" = 1
fi

echo "seed-secrets.sh (against a fake aws)"

seed="./scripts/seed-secrets.sh"
manifest="scripts/secrets/manifest.yaml"
seed_state="$work/seed"

new_store() {
  rm -rf "$seed_state"
  mkdir -p "$seed_state"
}

# run_seed ARGS...: the output (standard output and error) is in $work/sout, the status in $rc, the recorded calls in $seed_state.
run_seed() {
  rc=0
  PATH="$fakes:$PATH" FAKE_STATE="$seed_state" "$seed" "$@" > "$work/sout" 2>&1 < /dev/null || rc=$?
}

# run_seed_answer ANSWER ARGS...: the same, with ANSWER typed at the prompt.
run_seed_answer() {
  local answer="$1"
  shift
  rc=0
  printf '%s\n' "$answer" | PATH="$fakes:$PATH" FAKE_STATE="$seed_state" "$seed" "$@" > "$work/sout" 2>&1 || rc=$?
}

n_calls() { if [ -f "$seed_state/aws.log" ]; then grep -c -e "$1" "$seed_state/aws.log" || true; else echo 0; fi; }
n_params() { grep -c . "$seed_state/ssm/names" 2> /dev/null || true; }

check "--help prints the usage and exits 0" test "$("$seed" --help | grep -c -e '--purge' -e '--check' -e '--dry-run')" -ge 3
new_store
run_seed
check "without a region the script exits 2" test "$rc" -eq 2
check "and says so" grep -q -e '--region is required' "$work/sout"
run_seed --region eu-north-1 --yes
check "--yes is not accepted" test "$rc" -eq 2
check "and the message says --purge always asks" grep -q 'always asks you to type the environment name' "$work/sout"
run_seed --region eu-north-1 --check --purge
check "--check and --purge cannot be combined" test "$rc" -eq 2
run_seed --region eu-north-1 --environment production
check "an environment that is not dev, staging or prod is refused" test "$rc" -eq 2
run_seed --region eu-north-1 --prefix 'Bad/Prefix'
check "a prefix with a slash or capitals is refused" test "$rc" -eq 2
run_seed --region 'eu north' --dry-run
check "a region that is not a region name is refused" test "$rc" -eq 2
run_seed --region eu-north-1 --nonsense
check "an unknown option is refused" test "$rc" -eq 2
check "none of these made an AWS call" test ! -e "$seed_state/aws.log"
rc=0
AWS_REGION=eu-west-1 PATH="$fakes:$PATH" FAKE_STATE="$seed_state" "$seed" --dry-run > "$work/sout" 2>&1 || rc=$?
check "the region can come from AWS_REGION" grep -q 'in eu-west-1 (dev)' "$work/sout"

# A dry run makes no call and generates nothing.
new_store
run_seed --region eu-north-1 --dry-run
check "a dry run exits 0" test "$rc" -eq 0
check "it makes no AWS call" test ! -e "$seed_state/aws.log"
check "it writes nothing" test ! -e "$seed_state/ssm"
check "it names the six parameters it would write" test "$(grep -c 'would write  /multi-cloud-sre/dev/' "$work/sout")" = 6
check "the steps are numbered" grep -q '^\[3/3\] Create the parameters that are missing' "$work/sout"
run_seed --region eu-north-1 --check --dry-run
check "--check --dry-run makes no call either" test "$rc" -eq 0 -a ! -e "$seed_state/aws.log"
run_seed --region eu-north-1 --purge --dry-run
check "--purge --dry-run makes no call and does not ask" test "$rc" -eq 0 -a ! -e "$seed_state/aws.log"

# The first run creates everything.
new_store
run_seed --region eu-north-1
check "the first run exits 0" test "$rc" -eq 0
check "it reports six created" grep -q '^6 created, 0 already existed, 0 failed\.$' "$work/sout"
check "each parameter is reported as created, under /multi-cloud-sre/dev" test "$(grep -c '^  created  /multi-cloud-sre/dev/' "$work/sout")" = 6
check "six put-parameter calls were made" test "$(n_calls ' ssm put-parameter ')" = 6
check "each is a SecureString of the standard tier with the AWS-managed key, and does not overwrite, with the JSON in a file" test "$(grep -c -e ' --type SecureString --tier Standard --key-id alias/aws/ssm --no-overwrite --cli-input-json file:///[^ ]*/seed-secrets\.[A-Za-z0-9]*/parameter\.json$' "$seed_state/aws.log")" = 6
check "the file was mode 0600 in a directory of mode 0700 at every call" test "$(grep -c '^dir drwx------ file -rw-------$' "$seed_state/ssm/modes")" = 6
check "one directory was used for the whole run, and it is gone" test "$(sed 's#/[^/]*$##' "$seed_state/ssm/paths" | sort -u | wc -l | tr -d ' ')" = 1 -a ! -e "$(sed 's#/[^/]*$##' "$seed_state/ssm/paths" | head -n 1)"
check "the file of every call is gone" test "$(while read -r f; do [ -e "$f" ] && echo left; done < "$seed_state/ssm/paths" | wc -l | tr -d ' ')" = 0
check "no call reads a value: there is no get-parameter and no decryption" test "$(grep -c -e 'get-parameter' -e 'with-decryption' "$seed_state/aws.log")" = 0
check "the names are the ones of the manifest" test "$(sort "$seed_state/ssm/names" | tr '\n' ' ')" = "/multi-cloud-sre/dev/grafana/admin-password /multi-cloud-sre/dev/postgres/orders-password /multi-cloud-sre/dev/postgres/payments-password /multi-cloud-sre/dev/rabbitmq/default-password /multi-cloud-sre/dev/rabbitmq/default-username /multi-cloud-sre/dev/valkey/default-password "

# Length and characters of what was generated, against the manifest.
if [ -n "$contract_py" ]; then
  "$contract_py" - "$manifest" "$seed_state/ssm/values" << 'SEEDPY' > "$work/seedcheck.out" 2>&1 || true
import os
import re
import sys

import yaml

doc = yaml.safe_load(open(sys.argv[1], encoding="utf-8"))
values = sys.argv[2]
seen = []
for s in doc["secrets"]:
    path = os.path.join(values, ("/multi-cloud-sre/dev/" + s["name"]).replace("/", "_"))
    if not os.path.exists(path):
        print("missing value for " + s["name"])
        continue
    v = open(path, encoding="utf-8").read()
    seen.append(v)
    cls = doc["charsets"][s["charset"]]
    if len(v) != s["length"]:
        print("%s has %d characters, expected %d" % (s["name"], len(v), s["length"]))
    if not re.fullmatch("[" + cls + "]+", v):
        print("%s has a character outside %s" % (s["name"], cls))
    if s.get("prefix") and not v.startswith(s["prefix"]):
        print("%s does not start with %s" % (s["name"], s["prefix"]))
if len(set(seen)) != len(seen):
    print("two values are equal")
print("checked %d" % len(seen))
SEEDPY
  check "every generated value has the length and the character set of its manifest entry, and no two are equal" test "$(cat "$work/seedcheck.out")" = "checked 6"
fi
user_file="$seed_state/ssm/values/_multi-cloud-sre_dev_rabbitmq_default-username"
check "the user name starts with its prefix and is 16 characters" test "$(cut -c1-2 "$user_file")" = mq -a "$(wc -c < "$user_file" | tr -d ' ')" = 16

# No value is ever printed or recorded in a command line.
leak=0
for f in "$seed_state"/ssm/values/*; do
  v="$(cat "$f")"
  if grep -qF -- "$v" "$work/sout" || grep -qF -- "$v" "$seed_state/aws.log"; then leak=$((leak + 1)); fi
done
check "no value appears in the output or in the recorded command lines" test "$leak" = 0
check "neither the output nor the command lines have a Value field" test "$(grep -c '"Value"' "$work/sout" "$seed_state/aws.log" | grep -vc ':0$')" = 0
check "the recorded file names and modes hold no value" test "$(cat "$seed_state/ssm/paths" "$seed_state/ssm/modes" | grep -c -F -f <(cat "$seed_state"/ssm/values/*; echo) | tr -d ' ')" = 0

# Running again changes nothing.
before="$(cat "$seed_state"/ssm/values/* | cksum)"
run_seed --region eu-north-1
check "a second run exits 0" test "$rc" -eq 0
check "it reports six already existing and none created" grep -q '^0 created, 6 already existed, 0 failed\.$' "$work/sout"
check "the stored values are the same as before" test "$(cat "$seed_state"/ssm/values/* | cksum)" = "$before"
sed -i.bak '/postgres\/orders-password/d' "$seed_state/ssm/names"
rm -f "$seed_state/ssm/names.bak"
run_seed --region eu-north-1
check "when one parameter is gone only that one is created" grep -q '^1 created, 5 already existed, 0 failed\.$' "$work/sout"
run_seed --region eu-north-1 --profile example
check "--profile is passed to the AWS CLI" grep -q -e '^--region eu-north-1 --profile example ssm put-parameter ' "$seed_state/aws.log"
run_seed --region eu-north-1 --environment staging --prefix shop
check "the environment and the prefix make the path" test "$(grep -c '^  created  /shop/staging/' "$work/sout")" = 6

# A failure is reported with its code and not with the CLI's message, and the exit status says so.
new_store
touch "$seed_state/ssm-put-denied"
run_seed --region eu-north-1
check "a put that is refused exits 1" test "$rc" -eq 1
check "each parameter is reported as an error with the AWS error code" test "$(grep -c 'AccessDeniedException (exit status 254)$' "$work/sout")" = 6
check "the message of the CLI is not repeated" test "$(grep -c 'not authorized' "$work/sout")" = 0
check "the exit status of the CLI is shown with the code" test "$(grep -c 'AccessDeniedException (exit status 254)$' "$work/sout")" = 6
check "no file or directory is left after failed puts" test "$(while read -r f; do [ -e "$f" ] && echo left; [ -e "$(dirname "$f")" ] && echo left; done < "$seed_state/ssm/paths" | wc -l | tr -d ' ')" = 0
check "and the summary counts the failures" grep -q '^0 created, 0 already existed, 6 failed\.$' "$work/sout"

# The old hand-over fails like the real CLI, so it cannot come back unnoticed.
new_store
rc=0
PATH="$fakes:$PATH" FAKE_STATE="$seed_state" aws --region eu-north-1 ssm put-parameter --name /x/y --cli-input-json file:///dev/stdin < /dev/null > "$work/old.out" 2>&1 || rc=$?
check "the fake refuses the JSON from file:///dev/stdin with Invalid JSON received" test "$rc" -ne 0 -a "$(grep -c 'Invalid JSON received' "$work/old.out")" = 1
rc=0
PATH="$fakes:$PATH" FAKE_STATE="$seed_state" aws --region eu-north-1 ssm put-parameter --name /x/y --cli-input-json "file://$work/no-such-file.json" > "$work/old.out" 2>&1 || rc=$?
check "and from a path it cannot read" test "$rc" -ne 0 -a "$(grep -c 'Invalid JSON received' "$work/old.out")" = 1
check "nothing was stored by either" test ! -s "$seed_state/ssm/names"

# An interrupt while the AWS CLI is running leaves nothing behind. (Job control gives the background job default signal handling;
# without it a non-interactive shell starts a background job with SIGINT ignored, which a script cannot trap.)
set -m
for sig in TERM INT HUP; do
  new_store
  mkdir -p "$seed_state/ssm"
  touch "$seed_state/ssm-put-wait"
  rc=0
  PATH="$fakes:$PATH" FAKE_STATE="$seed_state" "$seed" --region eu-north-1 > "$work/sout" 2>&1 < /dev/null &
  seed_pid=$!
  waited=0
  while [ ! -e "$seed_state/ssm-waiting" ] && [ "$waited" -lt 100 ]; do
    sleep 0.1
    waited=$((waited + 1))
  done
  held_dir="$(dirname "$(head -n 1 "$seed_state/ssm/paths")")"
  held_mode="$(cut -c1-10 < <(ls -ld "$held_dir"))"
  kill "-$sig" "$seed_pid"
  rm -f "$seed_state/ssm-put-wait"
  wait "$seed_pid" || rc=$?
  check "SIG$sig while the CLI runs: the directory was mode 0700 and the script stops with a non-zero status" test "$held_mode" = drwx------ -a "$rc" -ne 0
  check "SIG$sig: the directory and the file are gone" test ! -e "$held_dir"
  check "SIG$sig: no value in the output or the recorded names" test "$(cat "$seed_state"/ssm/values/* 2> /dev/null | grep -c -F -f - "$work/sout" "$seed_state/aws.log" "$seed_state/ssm/paths" 2> /dev/null | grep -vc ':0$')" = 0
done
set +m

# --check
new_store
run_seed --region eu-north-1 --check
check "--check on an empty path exits 1" test "$rc" -eq 1
check "it lists six missing parameters" test "$(grep -c '^  missing  /multi-cloud-sre/dev/' "$work/sout")" = 6
check "and says how many" grep -q '^6 of 6 parameter(s) missing\.$' "$work/sout"
check "it writes nothing" test "$(n_calls ' ssm put-parameter ')" = 0 -a "$(n_params)" = 0
run_seed --region eu-north-1
run_seed --region eu-north-1 --check
check "--check after a seed exits 0" test "$rc" -eq 0
check "it lists six existing parameters" test "$(grep -c '^  exists   /multi-cloud-sre/dev/' "$work/sout")" = 6
check "it uses describe-parameters, which returns names and not values" test "$(n_calls ' ssm describe-parameters ')" -ge 1 -a "$(n_calls 'get-parameter')" = 0
sed -i.bak '/grafana\/admin-password/d' "$seed_state/ssm/names"
rm -f "$seed_state/ssm/names.bak"
run_seed --region eu-north-1 --check
check "one parameter missing makes --check exit 1" test "$rc" -eq 1
check "and it is the one named" grep -q '^  missing  /multi-cloud-sre/dev/grafana/admin-password$' "$work/sout"
touch "$seed_state/ssm-list-denied"
run_seed --region eu-north-1 --check
check "a listing that is refused is an error, not an empty result" test "$rc" -eq 1

# --purge
new_store
run_seed --region eu-north-1
printf '%s\n' /other/dev/keep /multi-cloud-sre/staging/postgres/orders-password >> "$seed_state/ssm/names"
run_seed_answer "yes" --region eu-north-1 --purge
check "--purge with a wrong answer exits 1" test "$rc" -eq 1
check "it deletes nothing" test "$(n_calls ' ssm delete-parameters ')" = 0 -a "$(n_params)" = 8
check "and says so" grep -q 'Not confirmed\. Nothing was deleted' "$work/sout"
run_seed --region eu-north-1 --purge
check "--purge with no answer at all exits 1 and deletes nothing" test "$rc" -eq 1 -a "$(n_calls ' ssm delete-parameters ')" = 0
run_seed_answer "prod" --region eu-north-1 --purge
check "the name of another environment does not confirm" test "$rc" -eq 1 -a "$(n_calls ' ssm delete-parameters ')" = 0
run_seed_answer "dev" --region eu-north-1 --purge
check "typing the environment name deletes the parameters under the path" test "$rc" -eq 0 -a "$(grep -c '^  deleted  /multi-cloud-sre/dev/' "$work/sout")" = 6
check "six parameters go in one call" test "$(n_calls ' ssm delete-parameters ')" = 1
check "a parameter outside the path and one of another environment are kept" test "$(sort "$seed_state/ssm/names" | tr '\n' ' ')" = "/multi-cloud-sre/staging/postgres/orders-password /other/dev/keep "
run_seed_answer "dev" --region eu-north-1 --purge
check "purging an empty path is a no-op that exits 0" test "$rc" -eq 0 -a "$(n_calls ' ssm delete-parameters ')" = 1
check "and says there is nothing to delete" grep -q 'nothing to delete' "$work/sout"
new_store
mkdir -p "$seed_state/ssm"
i=0
while [ "$i" -lt 12 ]; do
  echo "/multi-cloud-sre/dev/x/p$i" >> "$seed_state/ssm/names"
  i=$((i + 1))
done
run_seed_answer "dev" --region eu-north-1 --purge
check "twelve parameters go in two calls (the API takes ten at a time)" test "$(n_calls ' ssm delete-parameters ')" = 2 -a "$(n_params)" = 0

# The manifest is checked before anything is done.
bad_manifest() {
  printf '%s\n' "$2" > "$work/manifest-$1.yaml"
  run_seed --region eu-north-1 --dry-run --manifest "$work/manifest-$1.yaml"
  check "$3" test "$rc" -eq 2
}
good='version: 1
charsets: {alnum: "A-Za-z0-9"}
secrets:
  - {name: a/b, length: 32, charset: alnum, consumers: [x]}'
printf '%s\n' "$good" > "$work/manifest-good.yaml"
run_seed --region eu-north-1 --dry-run --manifest "$work/manifest-good.yaml"
check "a small valid manifest passes" test "$rc" -eq 0
bad_manifest short 'version: 1
charsets: {alnum: "A-Za-z0-9"}
secrets:
  - {name: a/b, length: 8, charset: alnum, consumers: [x]}' "a value shorter than 16 characters is refused"
bad_manifest charset 'version: 1
charsets: {odd: "A-Za-z0-9+/="}
secrets:
  - {name: a/b, length: 32, charset: odd, consumers: [x]}' "a character set with characters that need escaping is refused"
bad_manifest unknown 'version: 1
charsets: {alnum: "A-Za-z0-9"}
secrets:
  - {name: a/b, length: 32, charset: hex, consumers: [x]}' "a character set that is not defined is refused"
bad_manifest twice 'version: 1
charsets: {alnum: "A-Za-z0-9"}
secrets:
  - {name: a/b, length: 32, charset: alnum, consumers: [x]}
  - {name: a/b, length: 32, charset: alnum, consumers: [x]}' "a name listed twice is refused"
bad_manifest noconsumer 'version: 1
charsets: {alnum: "A-Za-z0-9"}
secrets:
  - {name: a/b, length: 32, charset: alnum}' "a secret nobody reads is refused"
bad_manifest badname 'version: 1
charsets: {alnum: "A-Za-z0-9"}
secrets:
  - {name: A_b, length: 32, charset: alnum, consumers: [x]}' "a name that is not <component>/<name> is refused"
bad_manifest nolist 'version: 1
charsets: {alnum: "A-Za-z0-9"}
secrets: []' "a manifest without secrets is refused"

# The real manifest: every credential the charts generate is listed, and the script has no way to print or trace a value.
if [ -n "$contract_py" ]; then
  "$contract_py" - << 'SEEDPY' > "$work/seedcover.out" 2>&1 || true
import yaml

manifest = yaml.safe_load(open("scripts/secrets/manifest.yaml", encoding="utf-8"))
names = {s["name"] for s in manifest["secrets"]}
data = yaml.safe_load(open("platform/data/secrets/values.yaml", encoding="utf-8"))
need = {"postgres/%s-password" % u["name"] for u in data["postgres"]["users"]}
need.add("valkey/default-password")
need.add("grafana/admin-password")
need.add("rabbitmq/default-password")
missing = sorted(need - names)
print("missing: " + ", ".join(missing) if missing else "all listed")
SEEDPY
  check "the manifest lists a password for each PostgreSQL role, Valkey, RabbitMQ and Grafana" test "$(cat "$work/seedcover.out")" = "all listed"
fi
check "the script turns shell tracing off and never on" test "$(grep -v '^ *#' "$seed" | grep -c -e 'set -x' -e 'set -o xtrace' -e 'set -[a-z]*x')" = 0
check "the line that turns it off is there" grep -q '^set +o xtrace$' "$seed"
check "the script does not call get-parameter or ask for decryption" test "$(grep -v '^ *#' "$seed" | grep -c -e 'get-parameter' -e 'with-decryption')" = 0
# shellcheck disable=SC2016 # the patterns are literal text of the script
check "the value goes to the CLI in a file, not on the command line and not through /dev/stdin" test "$(grep -v '^ *#' "$seed" | grep -c 'cli-input-json "file://\$SEED_FILE"')" = 1 -a "$(grep -v '^ *#' "$seed" | grep -c '/dev/stdin')" = 0
check "the directory is made with umask 077 and mktemp -d" grep -q -e 'umask 077' -e 'mktemp -d' "$seed"
check "the directory is removed on exit, interrupt, termination and hangup" test "$(grep -c -e "^trap .*rm -rf .*' EXIT$" -e "^trap 'exit 130' INT$" -e "^trap 'exit 143' TERM$" -e "^trap 'exit 129' HUP$" "$seed")" = 4
check "the script does not claim to erase the file" test "$(grep -i -c -e 'securely erase' -e 'shred' "$seed" | tr -d ' ')" = 0 -a "$(grep -c 'does not erase the value' "$seed")" = 1
new_store
rc=0
PATH="$fakes:$PATH" FAKE_STATE="$seed_state" bash -x "$seed" --region eu-north-1 > "$work/sout" 2>&1 < /dev/null || rc=$?
leak=0
for f in "$seed_state"/ssm/values/*; do
  if grep -qF -- "$(cat "$f")" "$work/sout"; then leak=$((leak + 1)); fi
done
check "even when started with bash -x no value reaches the output" test "$rc" -eq 0 -a "$leak" = 0 -a "$(n_params)" = 6

echo "External Secrets Operator (the operator, the store and the AppProjects)"

eso_apps="platform/argocd/apps"
check "the operator ApplicationSet selects the label the flag sets, EKS clusters only, and syncs server-side" test "$(grep -c -e 'platform.example/external-secrets: "true"' -e 'platform.example/cloud: aws' -e '- ServerSideApply=true' "$eso_apps/87-eso-operator.yaml")" = 3
check "it is wave 3, before the data layer (5), the observability stack (10) and the services (20)" grep -q 'argocd.argoproj.io/sync-wave: "3"' "$eso_apps/87-eso-operator.yaml"
check "the store is wave 4 and the network policies wave 4, after the operator" test "$(grep -c 'argocd.argoproj.io/sync-wave: "4"' "$eso_apps/88-eso-store.yaml" "$eso_apps/89-eso-network-policies.yaml" | grep -vc ':0$')" = 2
check "the three are deployed by the platform-addons project" test "$(grep -l 'project: platform-addons$' "$eso_apps"/8[789]-eso-*.yaml | wc -l | tr -d ' ')" = 3
check "the operator namespace is created at the restricted Pod Security level" test "$(grep -c -e 'pod-security.kubernetes.io/enforce: restricted' "$eso_apps/87-eso-operator.yaml")" = 1
check "the role comes from the cluster annotation and is passed as a string" test "$(grep -c -e 'name: roleArn' -e 'forceString: true' "$eso_apps/87-eso-operator.yaml")" = 2 -a "$(grep -c "value: '.*platform.example/external-secrets-role-arn" "$eso_apps/87-eso-operator.yaml")" = 1
check "the store gets the region and the parameter path from cluster annotations" test "$(grep -c -e 'platform.example/region' -e 'platform.example/secrets-prefix' "$eso_apps/88-eso-store.yaml")" -ge 2
check "the network policies get both ranges from cluster annotations" test "$(grep -c -e 'platform.example/vpc-cidr' -e 'platform.example/service-cidr' "$eso_apps/89-eso-network-policies.yaml")" -ge 2
check "no ApplicationSet of the operator passes a credential, a key or a token" test "$(grep -i -c -e 'secretAccessKey' -e 'accessKeyID' -e 'token:' "$eso_apps"/8[789]-eso-*.yaml | grep -vc ':0$')" = 0
check "the operator values carry no credential of any kind" test "$(grep -i -c -e 'accessKey' -e 'secretKey' -e 'AKIA' platform/security/external-secrets/values.yaml platform/security/external-secrets-store/values.yaml | grep -vc ':0$')" = 0
check "the monitors chart has the ServiceMonitor and Prometheus may reach the operator's metrics port" test -f platform/observability/monitors/templates/secrets.yaml -a "$(grep -c 'prometheus-allow-to-external-secrets' platform/observability/network-policies/templates/other-namespaces.yaml)" = 1

if [ -z "$contract_py" ] || ! command -v helm > /dev/null 2>&1; then
  echo "  skip  needs helm and a Python with PyYAML"
else
  es="$work/eso"
  rm -rf "$es"
  mkdir -p "$es"
  op="platform/security/external-secrets"
  st="platform/security/external-secrets-store"
  np="platform/security/external-secrets-network-policies"
  # The operator chart is a wrapper whose dependency is downloaded (helm dependency build), which this job does not do, as for the Kyverno
  # chart. So the tests use a committed render of it, and scripts/external-secrets-check.sh, which builds the chart, fails if the render
  # is out of date and runs the same contracts on the real chart.
  cp "$fixtures/secrets/eso-operator.yaml" "$es/operator.yaml"
  helm template external-secrets-store "$st" --namespace external-secrets -f "$st/values.yaml" -f "$st/ci/aws-params.yaml" > "$es/store.yaml" 2> /dev/null || true
  helm template eso-network-policies "$np" --namespace external-secrets -f "$np/values.yaml" -f "$np/ci/aws-params.yaml" > "$es/policies.yaml" 2> /dev/null || true

  contract "$es/operator.yaml" external-secrets t "$eso_apps/87-eso-operator.yaml"
  check "the operator as rendered passes: three workloads, small, failing open, with its role, no store, server-side apply" test "$rc" -eq 0
  contract "$es/store.yaml" eso-store t "$eso_apps/88-eso-store.yaml"
  check "the store as rendered passes: Parameter Store, the web identity of the operator's service account, no credential" test "$rc" -eq 0
  check "the store names the service account the IAM role trusts" test "$(grep -c -e 'name: external-secrets$' -e 'namespace: external-secrets$' "$es/store.yaml")" = 2
  check "the operator's service account is the one the store names, with the role annotation" test "$(grep -c -e 'serviceAccountName: external-secrets$' "$es/operator.yaml")" = 1 -a "$(grep -c 'eks.amazonaws.com/role-arn: ' "$es/operator.yaml")" = 1
  check "the validating webhooks fail open" test "$(grep -c 'failurePolicy: Ignore' "$es/operator.yaml")" = 3 -a "$(grep -c 'failurePolicy: Fail' "$es/operator.yaml")" = 0
  check "the operator requests under 200m CPU and 300Mi of memory (100m and 228Mi)" test "$(grep -c -e 'cpu: 50m' -e 'cpu: 25m' -e 'memory: 100Mi' -e 'memory: 64Mi' "$es/operator.yaml")" -ge 6
  # An oversized CRD (the real ones are about 740 KB): the real ApplicationSet syncs server-side, so it passes.
  "$contract_py" - "$es/operator.yaml" "$es/operator-big.yaml" << 'ESOPY'
import sys

import yaml

docs = [d for d in yaml.safe_load_all(open(sys.argv[1], encoding="utf-8")) if d]
big = next(d for d in docs if d["kind"] == "CustomResourceDefinition")
big["metadata"]["name"] = "clustersecretstores.external-secrets.io"
big["metadata"]["annotations"] = {"description": "x" * 300000}
yaml.safe_dump_all(docs + [big], open(sys.argv[2], "w", encoding="utf-8"), sort_keys=False)
ESOPY
  contract "$es/operator-big.yaml" external-secrets t "$eso_apps/87-eso-operator.yaml"
  check "a CRD larger than 256 KiB passes with the real ApplicationSet, which syncs server-side" test "$rc" -eq 0

  cat > "$es/mutate.py" << 'ESOPY'
import copy
import sys

import yaml

src, dst, how = sys.argv[1:4]
docs = [d for d in yaml.safe_load_all(open(src, encoding="utf-8")) if d]


def one(kind, name=None):
    return next(d for d in docs if d["kind"] == kind and (name is None or d["metadata"]["name"] == name))


def containers(name):
    return one("Deployment", name)["spec"]["template"]["spec"]["containers"]


if how == "webhook-closed":
    for d in docs:
        if d["kind"] == "ValidatingWebhookConfiguration":
            for h in d["webhooks"]:
                h["failurePolicy"] = "Fail"
elif how == "no-role":
    del one("ServiceAccount", "external-secrets")["metadata"]["annotations"]["eks.amazonaws.com/role-arn"]
elif how == "wrong-account":
    one("Deployment", "external-secrets")["spec"]["template"]["spec"]["serviceAccountName"] = "default"
elif how == "extra-deployment":
    d = copy.deepcopy(one("Deployment", "external-secrets"))
    d["metadata"]["name"] = "extra"
    docs.append(d)
elif how == "no-limits":
    del containers("external-secrets-webhook")[0]["resources"]["limits"]
elif how == "too-big":
    containers("external-secrets")[0]["resources"]["requests"]["cpu"] = "300m"
elif how == "too-much-memory":
    containers("external-secrets")[0]["resources"]["requests"]["memory"] = "400Mi"
elif how == "has-store":
    docs.append({"apiVersion": "external-secrets.io/v1", "kind": "ClusterSecretStore", "metadata": {"name": "x"}, "spec": {}})
elif how == "has-externalsecret":
    docs.append({"apiVersion": "external-secrets.io/v1", "kind": "ExternalSecret", "metadata": {"name": "x", "namespace": "shop"}, "spec": {}})
elif how == "wrong-webhook-service":
    for d in docs:
        if d["kind"] == "ValidatingWebhookConfiguration":
            d["webhooks"][0]["clientConfig"]["service"]["name"] = "other"
elif how == "no-crds":
    docs = [d for d in docs if d["kind"] != "CustomResourceDefinition"]
elif how == "no-metrics-service":
    docs = [d for d in docs if not (d["kind"] == "Service" and d["metadata"]["name"].endswith("-metrics"))]
elif how == "store-v1beta1":
    one("ClusterSecretStore")["apiVersion"] = "external-secrets.io/v1beta1"
elif how == "store-secrets-manager":
    one("ClusterSecretStore")["spec"]["provider"]["aws"]["service"] = "SecretsManager"
elif how == "store-no-region":
    one("ClusterSecretStore")["spec"]["provider"]["aws"]["region"] = ""
elif how == "store-secretref":
    one("ClusterSecretStore")["spec"]["provider"]["aws"]["auth"]["secretRef"] = {"accessKeyIDSecretRef": {"name": "aws", "key": "id"}}
elif how == "store-access-key":
    one("ClusterSecretStore")["spec"]["provider"]["aws"]["externalID"] = "AKIAABCDEFGHIJKLMNOP"
elif how == "store-wrong-sa":
    one("ClusterSecretStore")["spec"]["provider"]["aws"]["auth"]["jwt"]["serviceAccountRef"]["name"] = "default"
elif how == "store-wrong-namespace":
    one("ClusterSecretStore")["spec"]["provider"]["aws"]["auth"]["jwt"]["serviceAccountRef"]["namespace"] = "kube-system"
elif how == "store-no-skip":
    del one("ClusterSecretStore")["metadata"]["annotations"]["argocd.argoproj.io/sync-options"]
elif how == "store-extra":
    docs.append({"apiVersion": "v1", "kind": "Secret", "metadata": {"name": "keys"}})
elif how == "store-other-provider":
    one("ClusterSecretStore")["spec"]["provider"]["fake"] = {}
else:
    sys.exit("unknown mutation " + how)
yaml.safe_dump_all(docs, open(dst, "w", encoding="utf-8"), sort_keys=False)
ESOPY
  # eso_fails FILE CHECK APPSET MUTATION MESSAGE DESCRIPTION
  eso_fails() {
    "$contract_py" "$es/mutate.py" "$1" "$es/mutated.yaml" "$4" || { bad "$6 (mutation $4 failed)"; return; }
    contract "$es/mutated.yaml" "$2" t "$3"
    if [ "$rc" -eq 1 ] && grep -qF -- "$5" "$work/cout"; then ok "$6"; else bad "$6 (exit $rc)"; fi
  }
  oa="$eso_apps/87-eso-operator.yaml"
  sa="$eso_apps/88-eso-store.yaml"
  eso_fails "$es/operator.yaml" external-secrets "$oa" webhook-closed "fails closed (failurePolicy Fail); a dead operator could block the cluster" "a webhook that fails closed is named"
  eso_fails "$es/operator.yaml" external-secrets "$oa" no-role "has no eks.amazonaws.com/role-arn annotation with a role ARN" "a controller service account without its role is named"
  eso_fails "$es/operator.yaml" external-secrets "$oa" wrong-account "not as the service account external-secrets that the IAM role trusts" "a controller that runs as another service account is named"
  eso_fails "$es/operator.yaml" external-secrets "$oa" extra-deployment "is not one of the three of the operator" "a fourth workload is named"
  eso_fails "$es/operator.yaml" external-secrets "$oa" no-limits "external-secrets-webhook container webhook has no limits cpu" "a container without limits is named"
  eso_fails "$es/operator.yaml" external-secrets "$oa" too-big "which is not under 200m" "requests of 200m CPU or more are named"
  eso_fails "$es/operator.yaml" external-secrets "$oa" too-much-memory "of memory, which is not under 300Mi" "requests of 300Mi or more are named"
  eso_fails "$es/operator.yaml" external-secrets "$oa" has-store "the operator chart holds no store and no ExternalSecret" "a store inside the operator chart is named"
  eso_fails "$es/operator.yaml" external-secrets "$oa" has-externalsecret "the operator chart holds no store and no ExternalSecret" "an ExternalSecret inside the operator chart is named"
  eso_fails "$es/operator.yaml" external-secrets "$oa" wrong-webhook-service "does not call the Service external-secrets-webhook in external-secrets" "a webhook that calls another Service is named"
  eso_fails "$es/operator.yaml" external-secrets "$oa" no-crds "no CRD is rendered; render with --include-crds" "a render without CRDs is named"
  eso_fails "$es/operator.yaml" external-secrets "$oa" no-metrics-service "expected a metrics Service (port 8080) for each of the three pods" "a missing metrics Service is named"
  eso_fails "$es/store.yaml" eso-store "$sa" store-v1beta1 "the store must be external-secrets.io/v1" "the deprecated v1beta1 API is named"
  eso_fails "$es/store.yaml" eso-store "$sa" store-secrets-manager "the service must be ParameterStore, not SecretsManager" "another AWS service is named"
  eso_fails "$es/store.yaml" eso-store "$sa" store-no-region "the store has no AWS region" "a store without a region is named"
  eso_fails "$es/store.yaml" eso-store "$sa" store-secretref "the only authentication is jwt" "a store with a key pair secret reference is named"
  eso_fails "$es/store.yaml" eso-store "$sa" store-secretref "the store has accessKeyIDSecretRef" "and the credential field is named"
  eso_fails "$es/store.yaml" eso-store "$sa" store-access-key "an AWS access key id is in the store" "an access key id in the store is named"
  eso_fails "$es/store.yaml" eso-store "$sa" store-wrong-sa "must sign in with the service account external-secrets in the namespace external-secrets" "a store that signs in as another service account is named"
  eso_fails "$es/store.yaml" eso-store "$sa" store-wrong-namespace "must sign in with the service account external-secrets in the namespace external-secrets" "and one that names another namespace"
  eso_fails "$es/store.yaml" eso-store "$sa" store-no-skip "must carry SkipDryRunOnMissingResource=true" "a store that does not skip the dry run is named"
  eso_fails "$es/store.yaml" eso-store "$sa" store-extra "the store chart renders only the store" "another object in the store chart is named"
  eso_fails "$es/store.yaml" eso-store "$sa" store-other-provider "must have the aws provider and no other" "a second provider is named"

  # The ApplicationSets: a changed file must be noticed.
  "$contract_py" - "$oa" "$es" << 'ESOPY'
import sys

import yaml

src, out = sys.argv[1:3]
base = yaml.safe_load(open(src, encoding="utf-8"))


def write(name, fn):
    d = yaml.safe_load(yaml.safe_dump(base))
    fn(d)
    yaml.safe_dump(d, open(out + "/" + name, "w", encoding="utf-8"), sort_keys=False)


tpl = lambda d: d["spec"]["template"]["spec"]
write("appset-no-ssa.yaml", lambda d: tpl(d)["syncPolicy"]["syncOptions"].remove("ServerSideApply=true"))
write("appset-baseline.yaml", lambda d: tpl(d)["syncPolicy"]["managedNamespaceMetadata"]["labels"].update({"pod-security.kubernetes.io/enforce": "baseline"}))
write("appset-label.yaml", lambda d: d["spec"]["generators"][0]["clusters"]["selector"]["matchLabels"].pop("platform.example/external-secrets"))
write("appset-namespace.yaml", lambda d: tpl(d)["destination"].update({"namespace": "default"}))
write("appset-no-role.yaml", lambda d: tpl(d)["source"]["helm"].update({"parameters": []}))
write("appset-no-ignore.yaml", lambda d: tpl(d).pop("ignoreDifferences"))
write("appset-no-respect.yaml", lambda d: tpl(d)["syncPolicy"]["syncOptions"].remove("RespectIgnoreDifferences=true"))
ESOPY
  contract "$es/operator-big.yaml" external-secrets t "$es/appset-no-ssa.yaml"
  check "an ApplicationSet without ServerSideApply is named, because the CRDs are larger than client-side apply can store" test "$rc" -eq 1 -a "$(grep -c 'is larger than client-side apply can store (256 KiB), so the ApplicationSet needs ServerSideApply=true' "$work/cout")" = 1
  contract "$es/operator.yaml" external-secrets t "$es/appset-baseline.yaml"
  check "a namespace created below the restricted level is named" grep -q 'not created at the restricted Pod Security level' "$work/cout"
  contract "$es/operator.yaml" external-secrets t "$es/appset-label.yaml"
  check "the wrong cluster label is named" grep -q 'does not select clusters by platform.example/external-secrets=true' "$work/cout"
  contract "$es/operator.yaml" external-secrets t "$es/appset-namespace.yaml"
  check "the wrong namespace is named" grep -q 'does not deploy to the external-secrets namespace' "$work/cout"
  contract "$es/operator.yaml" external-secrets t "$es/appset-no-role.yaml"
  check "an ApplicationSet that does not pass the role is named" grep -q 'does not pass roleArn from the annotation platform.example/external-secrets-role-arn' "$work/cout"
  contract "$es/operator.yaml" external-secrets t "$es/appset-no-ignore.yaml"
  check "a CA bundle that the certificate controller writes and Argo CD does not ignore is named" grep -q 'is not ignored' "$work/cout"
  contract "$es/operator.yaml" external-secrets t "$es/appset-no-respect.yaml"
  check "ignored differences that the sync does not respect are named" grep -q 'RespectIgnoreDifferences=true' "$work/cout"

  # The charts refuse to render without what the cluster Secret supplies.
  # These need the chart itself, with its downloaded dependency. Without it they are skipped, loudly; scripts/external-secrets-check.sh builds the
  # chart and runs the same refusals.
  if ls "$op"/charts/external-secrets-*.tgz > /dev/null 2>&1; then
    if helm template check "$op" --namespace external-secrets -f "$op/values.yaml" > "$es/norole.out" 2>&1; then bad "the operator chart rendered without a role"; else ok "the operator chart refuses to render without the role"; fi
    check "and says which value and where it comes from" grep -q 'roleArn must be set: Argo CD passes it from the cluster annotation platform.example/external-secrets-role-arn' "$es/norole.out"
    if helm template check "$op" --namespace external-secrets -f "$op/values.yaml" --set roleArn= > /dev/null 2>&1; then bad "the operator chart rendered with an empty role"; else ok "an empty role fails the render too"; fi
  else
    echo "  skip  the operator chart is not built (helm dependency build $op): its refusal to render without a role is checked by scripts/external-secrets-check.sh"
  fi
  if helm template check "$st" --set parameterPrefix=/multi-cloud-sre/dev > "$es/noregion.out" 2>&1; then bad "the store rendered without a region"; else ok "the store chart refuses to render without the region"; fi
  check "and says so" grep -q 'region must be set' "$es/noregion.out"
  if helm template check "$st" --set region=eu-north-1 > "$es/noprefix.out" 2>&1; then bad "the store rendered without the parameter path"; else ok "and without the parameter path"; fi
  check "and says which annotation it comes from" grep -q 'platform.example/secrets-prefix' "$es/noprefix.out"
  helm template check "$st" -f "$st/ci/aws-params.yaml" --set parameterPrefix=/other/prod > "$es/prefix.yaml" 2> /dev/null || true
  check "the parameter path reaches the store" grep -q 'platform.example/parameter-prefix: "/other/prod"' "$es/prefix.yaml"
  if helm template check "$np" --set serviceCidr=203.0.113.0/24 > /dev/null 2>&1; then bad "the policies rendered without the VPC range"; else ok "the network policy chart refuses to render without the VPC range"; fi
  if helm template check "$np" --set vpcCidr=192.0.2.0/24 > /dev/null 2>&1; then bad "the policies rendered without the Service range"; else ok "and without the Service range"; fi
  helm template check "$np" -f "$np/ci/aws-params.yaml" --set enabled=false > "$es/off.yaml" 2> /dev/null || true
  check "the network policies can be switched off" test "$(grep -c '^kind:' "$es/off.yaml")" = 0
  check "only the controller may reach the internet, with the reason on the policy" test "$(grep -c 'platform.example/internet-egress:' "$es/policies.yaml")" = 1 -a "$(grep -c 'cidr: 0.0.0.0/0' "$es/policies.yaml")" = 1

  # The AppProjects: what the charts render is allowed, and the lists are no wider than that.
  addons_project="platform/argocd/bootstrap/appproject-platform-addons.yaml"
  obs_project="platform/argocd/bootstrap/appproject-platform-observability.yaml"
  apps_project="platform/argocd/bootstrap/appproject-platform-apps.yaml"
  data_project="platform/argocd/bootstrap/appproject-platform-data.yaml"
  contract "$fixtures/secrets/eso-project-ok.yaml" project-fit eso "$addons_project" external-secrets
  check "everything the operator and the store render is allowed by the platform-addons project" test "$rc" -eq 0
  contract "$es/operator.yaml" project-fit eso "$addons_project" external-secrets
  check "and so is the real render of the operator" test "$rc" -eq 0
  contract "$es/store.yaml" project-fit eso "$addons_project" external-secrets
  check "the real render of the store" test "$rc" -eq 0
  contract "$es/policies.yaml" project-fit eso "$addons_project" external-secrets
  check "and of the network policies" test "$rc" -eq 0
  contract "$fixtures/secrets/eso-project-bad.yaml" project-fit eso "$addons_project" external-secrets
  check "a workload in another namespace and kinds outside the list are refused" test "$rc" -eq 1
  check "the namespace is named" grep -q 'is in the namespace shop, which is not a destination of platform-addons' "$work/cout"
  check "a storage class and a persistent volume are named" test "$(grep -c -e 'StorageClass/demo (storage.k8s.io) is cluster-scoped and not in clusterResourceWhitelist' -e 'PersistentVolume/demo (core) is cluster-scoped and not in clusterResourceWhitelist' "$work/cout")" = 2
  check "the push kinds and the cluster generator are refused: only the ClusterSecretStore is added" test "$(grep -c -e 'ClusterPushSecret/demo (external-secrets.io) is cluster-scoped and not in clusterResourceWhitelist' -e 'ClusterGenerator/demo (generators.external-secrets.io) is cluster-scoped and not in clusterResourceWhitelist' "$work/cout")" = 2
  check "the addons project allows the ClusterSecretStore and no other kind of the group" test "$(grep -c 'group: external-secrets.io' "$addons_project")" = 1 -a "$(grep -A1 'group: external-secrets.io' "$addons_project" | grep -c 'kind: ClusterSecretStore$')" = 1
  contract "$fixtures/secrets/externalsecret-observability.yaml" project-fit eso "$obs_project" observability
  check "an ExternalSecret in the observability namespace is allowed by the observability project" test "$rc" -eq 0
  contract "$fixtures/secrets/externalsecret-bad.yaml" project-fit eso "$obs_project" observability
  check "an ExternalSecret in the shop namespace is refused by the observability project" grep -q 'ExternalSecret/orders-db is in the namespace shop, which is not a destination of platform-observability' "$work/cout"
  check "a ClusterSecretStore is refused by it" grep -q 'ClusterSecretStore/demo (external-secrets.io) is cluster-scoped and not in clusterResourceWhitelist of platform-observability' "$work/cout"
  check "a SecretStore is refused by it" grep -q 'SecretStore/demo (external-secrets.io) is not in namespaceResourceWhitelist of platform-observability' "$work/cout"
  contract "$fixtures/secrets/externalsecret-shop.yaml" project-fit eso "$apps_project" shop
  check "the apps project does not allow ExternalSecret: the shop Secrets come from the data charts" grep -q 'ExternalSecret/orders-db (external-secrets.io) is not in namespaceResourceWhitelist of platform-apps' "$work/cout"
  contract "$fixtures/secrets/externalsecret-shop.yaml" project-fit eso "$data_project" shop
  check "the data project, which deploys into data and shop, allows an ExternalSecret (it allows every namespaced kind)" test "$rc" -eq 0
  contract "$fixtures/secrets/eso-clusterstore.yaml" project-fit eso "$data_project" data
  check "but the data project does not allow a ClusterSecretStore" grep -q 'ClusterSecretStore/aws-parameter-store (external-secrets.io) is cluster-scoped and not in clusterResourceWhitelist of platform-data' "$work/cout"
fi

echo "Argo Rollouts (the controller, its network policies and the AppProject)"

dl_apps="platform/argocd/apps"
check "the controller is wave 18, after the observability stack and before the services" grep -q 'argocd.argoproj.io/sync-wave: "18"' "$dl_apps/99-delivery-argo-rollouts.yaml"
check "its network policies are wave 19, after the controller" grep -q 'argocd.argoproj.io/sync-wave: "19"' "$dl_apps/100-delivery-network-policies.yaml"
check "the controller is deployed from platform/delivery/argo-rollouts to the argo-rollouts namespace by platform-addons" test "$(grep -c -e 'path: platform/delivery/argo-rollouts$' -e 'namespace: argo-rollouts$' -e 'project: platform-addons$' "$dl_apps/99-delivery-argo-rollouts.yaml")" = 3
check "it syncs with ServerSideApply and passes no value file but the defaults" test "$(grep -c -e '- ServerSideApply=true' "$dl_apps/99-delivery-argo-rollouts.yaml")" = 1 -a "$(grep -c 'values-ha' "$dl_apps/99-delivery-argo-rollouts.yaml")" = 0
check "the namespace is created at the restricted Pod Security level" grep -q 'pod-security.kubernetes.io/enforce: restricted' "$dl_apps/99-delivery-argo-rollouts.yaml"
check "the network policies get the Service range and the control plane range from the cluster Secret" test "$(grep -c -e "value: '.*platform.example/service-cidr" -e "value: '.*platform.example/control-plane-cidr" "$dl_apps/100-delivery-network-policies.yaml")" = 2
check "and not the VPC range: the controller has no webhook" test "$(grep -v '^ *#' "$dl_apps/100-delivery-network-policies.yaml" platform/delivery/argo-rollouts-network-policies/values.yaml platform/delivery/argo-rollouts-network-policies/templates/*.yaml | grep -c -i -e 'vpc')" = 0
check "the AppProject has the argo-rollouts namespace as a destination and no new cluster-scoped kind for it" test "$(grep -c 'namespace: argo-rollouts$' platform/argocd/bootstrap/appproject-platform-addons.yaml)" = 1
check "the monitors chart has the ServiceMonitor, and Prometheus may scrape the controller and be queried by it" test -f platform/observability/monitors/templates/delivery.yaml -a "$(grep -c -e 'prometheus-allow-to-argo-rollouts' -e 'prometheus-allow-from-argo-rollouts' platform/observability/network-policies/templates/other-namespaces.yaml)" = 2
check "the chart README says that the controller queries Prometheus for the analysis of the gateway canary" grep -q 'to run the analysis of a gateway canary' platform/delivery/argo-rollouts/README.md

if [ -z "$contract_py" ] || ! command -v helm > /dev/null 2>&1; then
  echo "  skip  needs helm and a Python with PyYAML"
else
  rl="$work/rollouts"
  rm -rf "$rl"
  mkdir -p "$rl"
  np="platform/delivery/argo-rollouts-network-policies"
  # The controller chart is a wrapper whose dependency is downloaded (helm dependency build), which this job does not do, as for the Kyverno and
  # External Secrets charts. So the tests use a committed render, and scripts/delivery-check.sh, which builds the chart, fails if it is out of
  # date and runs the same contracts on the real chart.
  cp "$fixtures/delivery/argo-rollouts.yaml" "$rl/controller.yaml"
  helm template delivery-network-policies "$np" --namespace argo-rollouts -f "$np/ci/aws-params.yaml" > "$rl/policies.yaml" 2> /dev/null || true
  da="$dl_apps/99-delivery-argo-rollouts.yaml"

  contract "$rl/controller.yaml" argo-rollouts t "$da"
  check "the controller as rendered passes: one small, non-root, restricted pod with its priority class, five CRDs, nothing else, server-side apply" test "$rc" -eq 0
  check "the controller has requests and limits, the priority class of the add-ons and a read-only root filesystem" test "$(grep -c -e 'priorityClassName: platform-addons-critical' -e 'readOnlyRootFilesystem: true' -e 'cpu: 50m' -e 'memory: 192Mi' "$rl/controller.yaml")" -ge 4
  check "the chart renders no dashboard, no notifications Secret and no webhook" test "$(grep -c -e 'argo-rollouts-dashboard' -e '^kind: Secret' -e 'WebhookConfiguration' "$rl/controller.yaml")" = 0
  contract "$rl/controller.yaml" project-fit rollouts "platform/argocd/bootstrap/appproject-platform-addons.yaml" argo-rollouts
  check "everything the controller chart renders is allowed by the platform-addons project, as it is" test "$rc" -eq 0
  contract "$rl/policies.yaml" project-fit rollouts "platform/argocd/bootstrap/appproject-platform-addons.yaml" argo-rollouts
  check "and the network policies" test "$rc" -eq 0
  contract "$rl/policies.yaml" network-policies rollouts
  check "the network policies of the namespace meet the policy contract (a default deny for both directions, allows first, no open range)" test "$rc" -eq 0
  check "the controller may be scraped by Prometheus and may query it, through the Service range, and nothing else" test "$(grep -c -e 'allow-prometheus-scrape' -e 'allow-prometheus-query' -e 'allow-kube-api-controller' -e 'name: allow-dns' -e 'name: default-deny' "$rl/policies.yaml")" = 5 -a "$(grep -c 'cidr: 0.0.0.0/0' "$rl/policies.yaml")" = 0
  if helm template check "$np" > "$rl/nocidr.out" 2>&1; then bad "the policies rendered without the Service range"; else ok "the network policy chart refuses to render without the Service range"; fi
  check "and says which value is missing" grep -q 'serviceCidr must be set' "$rl/nocidr.out"
  helm template check "$np" -f "$np/ci/aws-params.yaml" --set enabled=false > "$rl/off.yaml" 2> /dev/null || true
  check "the network policies can be switched off" test "$(grep -c '^kind:' "$rl/off.yaml")" = 0

  cat > "$rl/mutate.py" << 'RLPY'
import copy
import sys

import yaml

src, dst, how = sys.argv[1:4]
docs = [d for d in yaml.safe_load_all(open(src, encoding="utf-8")) if d]


def dep():
    return next(d for d in docs if d["kind"] == "Deployment")


def cont():
    return dep()["spec"]["template"]["spec"]["containers"][0]


pod = dep()["spec"]["template"]["spec"]
if how == "extra-deployment":
    d = copy.deepcopy(dep())
    d["metadata"]["name"] = "argo-rollouts-dashboard"
    docs.append(d)
elif how == "no-limits":
    del cont()["resources"]["limits"]
elif how == "no-requests":
    del cont()["resources"]["requests"]["memory"]
elif how == "too-big":
    cont()["resources"]["requests"]["cpu"] = "150m"
elif how == "too-much-memory":
    cont()["resources"]["requests"]["memory"] = "256Mi"
elif how == "no-priority":
    del pod["priorityClassName"]
elif how == "root":
    pod["securityContext"]["runAsNonRoot"] = False
elif how == "no-seccomp":
    del pod["securityContext"]["seccompProfile"]
    del cont()["securityContext"]["seccompProfile"]
elif how == "escalation":
    cont()["securityContext"]["allowPrivilegeEscalation"] = True
elif how == "writable":
    cont()["securityContext"]["readOnlyRootFilesystem"] = False
elif how == "capabilities":
    cont()["securityContext"]["capabilities"]["drop"] = ["NET_RAW"]
elif how == "privileged":
    cont()["securityContext"]["privileged"] = True
elif how == "host-network":
    pod["hostNetwork"] = True
elif how == "two-replicas":
    dep()["spec"]["replicas"] = 2
elif how == "webhook":
    docs.append({"apiVersion": "admissionregistration.k8s.io/v1", "kind": "ValidatingWebhookConfiguration", "metadata": {"name": "x"}, "webhooks": []})
elif how == "rollout":
    docs.append({"apiVersion": "argoproj.io/v1alpha1", "kind": "Rollout", "metadata": {"name": "x", "namespace": "shop"}, "spec": {}})
elif how == "analysis":
    docs.append({"apiVersion": "argoproj.io/v1alpha1", "kind": "AnalysisTemplate", "metadata": {"name": "x", "namespace": "shop"}, "spec": {}})
elif how == "secret":
    docs.append({"apiVersion": "v1", "kind": "Secret", "metadata": {"name": "notifications", "namespace": "argo-rollouts"}})
elif how == "provider-rights":
    docs.append({"apiVersion": "rbac.authorization.k8s.io/v1", "kind": "ClusterRole", "metadata": {"name": "mesh"},
                 "rules": [{"apiGroups": ["networking.istio.io"], "resources": ["virtualservices"], "verbs": ["get"]}]})
elif how == "no-crd":
    docs = [d for d in docs if d["kind"] != "CustomResourceDefinition"]
elif how == "missing-crd":
    docs.append({"apiVersion": "apiextensions.k8s.io/v1", "kind": "CustomResourceDefinition", "metadata": {"name": "other.example.test"}})
    docs = [d for d in docs if not (d["kind"] == "CustomResourceDefinition" and d["metadata"]["name"] == "rollouts.argoproj.io")]
elif how == "no-metrics-service":
    docs = [d for d in docs if d["kind"] != "Service"]
elif how == "near-limit-crd":
    big = next(d for d in docs if d["kind"] == "CustomResourceDefinition")
    big["metadata"]["annotations"] = {"description": "x" * 230000}
else:
    sys.exit("unknown mutation " + how)
yaml.safe_dump_all(docs, open(dst, "w", encoding="utf-8"), sort_keys=False)
RLPY
  # rl_fails FILE APPSET MUTATION MESSAGE DESCRIPTION
  rl_fails() {
    "$contract_py" "$rl/mutate.py" "$1" "$rl/mutated.yaml" "$3" || { bad "$5 (mutation $3 failed)"; return; }
    contract "$rl/mutated.yaml" argo-rollouts t "$2"
    if [ "$rc" -eq 1 ] && grep -qF -- "$4" "$work/cout"; then ok "$5"; else bad "$5 (exit $rc)"; fi
  }
  c="$rl/controller.yaml"
  rl_fails "$c" "$da" extra-deployment "the only Deployment must be argo-rollouts (no dashboard)" "a dashboard Deployment is named"
  rl_fails "$c" "$da" no-limits "container argo-rollouts has no limits cpu" "a container without limits is named"
  rl_fails "$c" "$da" no-requests "container argo-rollouts has no requests memory" "a container without requests is named"
  rl_fails "$c" "$da" too-big "which is not under 100m" "requests of 100m CPU or more are named"
  rl_fails "$c" "$da" too-much-memory "which is not under 128Mi" "requests of 128Mi or more are named"
  rl_fails "$c" "$da" no-priority "must use the priority class platform-addons-critical" "a controller without its priority class is named"
  rl_fails "$c" "$da" root "must set runAsNonRoot: true" "a pod that may run as root is named"
  rl_fails "$c" "$da" no-seccomp "must have the seccomp profile RuntimeDefault" "a missing seccomp profile is named"
  rl_fails "$c" "$da" escalation "must set allowPrivilegeEscalation: false" "privilege escalation is named"
  rl_fails "$c" "$da" writable "must have a read-only root filesystem" "a writable root filesystem is named"
  rl_fails "$c" "$da" capabilities "must drop all capabilities" "capabilities that are not all dropped are named"
  rl_fails "$c" "$da" privileged "is privileged" "a privileged container is named"
  rl_fails "$c" "$da" host-network "must not use the host network" "the host network is named"
  rl_fails "$c" "$da" two-replicas "replicas without --leader-elect would all act at once" "two replicas without leader election are named"
  rl_fails "$c" "$da" webhook "the controller has no webhook" "a webhook configuration is named"
  rl_fails "$c" "$da" rollout "the controller chart holds no Rollout and no analysis" "a Rollout in the controller chart is named"
  rl_fails "$c" "$da" analysis "the controller chart holds no Rollout and no analysis" "an AnalysisTemplate in the controller chart is named"
  rl_fails "$c" "$da" secret "there are no notifications to configure" "a notifications Secret is named"
  rl_fails "$c" "$da" provider-rights "no traffic router is used, so the provider rights stay off" "rights for a service mesh are named"
  rl_fails "$c" "$da" no-crd "no CRD is rendered; render with --include-crds" "a render without CRDs is named"
  rl_fails "$c" "$da" missing-crd "the CRD rollouts.argoproj.io is not rendered" "a missing CRD of the project is named"
  rl_fails "$c" "$da" no-metrics-service "expected one Service with the port metrics (8090)" "a missing metrics Service is named"

  # The ApplicationSet: a changed file must be noticed.
  "$contract_py" - "$da" "$rl" << 'RLPY'
import sys

import yaml

src, out = sys.argv[1:3]
base = yaml.safe_load(open(src, encoding="utf-8"))


def write(name, fn):
    d = yaml.safe_load(yaml.safe_dump(base))
    fn(d)
    yaml.safe_dump(d, open(out + "/" + name, "w", encoding="utf-8"), sort_keys=False)


tpl = lambda d: d["spec"]["template"]["spec"]
write("appset-no-ssa.yaml", lambda d: tpl(d)["syncPolicy"]["syncOptions"].remove("ServerSideApply=true"))
write("appset-baseline.yaml", lambda d: tpl(d)["syncPolicy"]["managedNamespaceMetadata"]["labels"].update({"pod-security.kubernetes.io/enforce": "baseline"}))
write("appset-label.yaml", lambda d: d["spec"]["generators"][0]["clusters"]["selector"]["matchLabels"].pop("platform.example/progressive-delivery"))
write("appset-namespace.yaml", lambda d: tpl(d)["destination"].update({"namespace": "default"}))
write("appset-project.yaml", lambda d: tpl(d).update({"project": "default"}))
RLPY
  "$contract_py" "$rl/mutate.py" "$c" "$rl/near.yaml" near-limit-crd
  contract "$rl/near.yaml" argo-rollouts t "$rl/appset-no-ssa.yaml"
  check "a CRD within 20 percent of the limit of client-side apply needs ServerSideApply, and its absence is named" test "$rc" -eq 1 -a "$(grep -c 'is within 20 percent of what client-side apply can store (256 KiB), or over it, so the ApplicationSet needs ServerSideApply=true' "$work/cout")" = 1
  contract "$rl/near.yaml" argo-rollouts t "$da"
  check "and it passes with the real ApplicationSet" test "$rc" -eq 0
  contract "$c" argo-rollouts t "$rl/appset-baseline.yaml"
  check "a namespace created below the restricted level is named" grep -q 'not created at the restricted Pod Security level' "$work/cout"
  contract "$c" argo-rollouts t "$rl/appset-label.yaml"
  check "the wrong cluster label is named" grep -q 'does not select clusters by platform.example/progressive-delivery=true' "$work/cout"
  contract "$c" argo-rollouts t "$rl/appset-namespace.yaml"
  check "the wrong namespace is named" grep -q 'does not deploy to the argo-rollouts namespace' "$work/cout"
  contract "$c" argo-rollouts t "$rl/appset-project.yaml"
  check "the wrong project is named" grep -q 'does not use the platform-addons project' "$work/cout"

  # The AppProject: nothing wider than the controller needs.
  cat > "$rl/project-bad.yaml" << 'RLYAML'
apiVersion: apps/v1
kind: Deployment
metadata:
  name: demo
  namespace: shop
---
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  name: demo
---
apiVersion: v1
kind: PersistentVolume
metadata:
  name: demo
RLYAML
  contract "$rl/project-bad.yaml" project-fit rollouts "platform/argocd/bootstrap/appproject-platform-addons.yaml" argo-rollouts
  check "a workload in another namespace and cluster-scoped kinds outside the list are refused" test "$rc" -eq 1
  check "the namespace is named" grep -q 'is in the namespace shop, which is not a destination of' "$work/cout"
  check "a storage class and a persistent volume are named" test "$(grep -c 'is cluster-scoped and not in clusterResourceWhitelist' "$work/cout")" -ge 2
fi

echo "Secrets from Parameter Store (the credential charts in both modes)"

sec_apps="platform/argocd/apps"
check "the four ApplicationSets of the credential charts pass the mode and the path as parameters" test "$(grep -l -e 'name: externalSecrets.enabled' "$sec_apps/72-data-secrets.yaml" "$sec_apps/77-data-rabbitmq.yaml" "$sec_apps/78-data-rabbitmq-credentials.yaml" "$sec_apps/90-observability-secrets.yaml" | wc -l | tr -d ' ')" = 4
check "the mode comes from the cluster label and is off when the label is absent" test "$(grep -c "value: '{{ default \"false\" (index .metadata.labels \"platform.example/external-secrets\") }}'" "$sec_apps/72-data-secrets.yaml" "$sec_apps/77-data-rabbitmq.yaml" "$sec_apps/78-data-rabbitmq-credentials.yaml" "$sec_apps/90-observability-secrets.yaml" | grep -vc ':0$')" = 4
check "the path comes from the cluster annotation and is passed as a string" test "$(grep -c -e "platform.example/secrets-prefix" "$sec_apps/72-data-secrets.yaml" "$sec_apps/77-data-rabbitmq.yaml" "$sec_apps/78-data-rabbitmq-credentials.yaml" "$sec_apps/90-observability-secrets.yaml" | grep -vc ':0$')" = 4
check "the charts are off by default" test "$(grep -A1 '^externalSecrets:' platform/data/secrets/values.yaml platform/data/rabbitmq/values.yaml platform/data/rabbitmq-credentials/values.yaml platform/observability/secrets/values.yaml | grep -c 'enabled: false')" = 4
check "the seed manifest and the contract exist and the contract lists every Secret once" test "$(grep -c '^  - namespace:' scripts/secrets/contract.yaml)" = 9

if [ -z "$contract_py" ] || ! command -v helm > /dev/null 2>&1; then
  echo "  skip  needs helm and a Python with PyYAML"
else
  sc="$work/sec"
  rm -rf "$sc"
  mkdir -p "$sc"
  cred_charts="platform/data/secrets platform/data/rabbitmq platform/data/rabbitmq-credentials platform/observability/secrets"
  : > "$sc/generated.yaml"
  : > "$sc/external.yaml"
  for chart in $cred_charts; do
    ns="$(basename "$(dirname "$chart")")"
    printf '\n---\n' >> "$sc/generated.yaml"
    helm template "$(basename "$chart")" "$chart" --namespace "$ns" -f "$chart/values.yaml" >> "$sc/generated.yaml" 2> /dev/null || true
    printf '\n---\n' >> "$sc/external.yaml"
    helm template "$(basename "$chart")" "$chart" --namespace "$ns" -f "$chart/values.yaml" --set externalSecrets.enabled=true --set externalSecrets.prefix=/multi-cloud-sre/dev >> "$sc/external.yaml" 2> /dev/null || true
  done
  contract_file="scripts/secrets/contract.yaml"
  manifest_file="scripts/secrets/manifest.yaml"

  contract "$sc/generated.yaml" secrets-generated t "$contract_file"
  check "in the default mode the generators make every Secret of the contract, with its keys, types and labels" test "$rc" -eq 0
  contract "$sc/external.yaml" secrets-external t /multi-cloud-sre/dev "$contract_file" "$manifest_file"
  check "in external mode the ExternalSecrets declare the same Secrets, from entries of the seed manifest, and every entry is read" test "$rc" -eq 0
  check "external mode renders no Job, no ServiceAccount of a generator and no Role for Secrets" test "$(grep -c -e '^kind: Job' -e 'secrets-generator' -e 'credentials-copier' "$sc/external.yaml")" = 0
  check "external mode renders no Secret and none with a value" test "$(grep -c '^kind: Secret$' "$sc/external.yaml")" = 0
  check "the exempt label is not rendered in external mode, and is in the default mode (the copy Job)" test "$(grep -c 'platform.example/policy-exempt' "$sc/external.yaml")" = 0 -a "$(grep -c 'platform.example/policy-exempt' "$sc/generated.yaml")" -ge 2
  check "the default mode still renders the generators and the copy Job" test "$(grep -c -e '^kind: Job' "$sc/generated.yaml")" = 3 -a "$(grep -c '^kind: ExternalSecret' "$sc/generated.yaml")" = 0
  check "the broker starts from the Secret of the store in external mode, and not in the default mode" test "$(grep -c 'secretBackend:' "$sc/external.yaml")" = 1 -a "$(grep -c 'secretBackend:' "$sc/generated.yaml")" = 0
  check "the cluster of the broker names the Secret the ExternalSecret makes" test "$(grep -A2 'externalSecret:' "$sc/external.yaml" | grep -c 'name: platform-mq-default-user')" = 1
  check "the role Secrets keep the label CloudNativePG watches and the basic-auth type" test "$(grep -c -e 'type: kubernetes.io/basic-auth' -e 'cnpg.io/reload: "true"' "$sc/external.yaml")" = 4

  for chart in $cred_charts; do
    if helm template check "$chart" --set externalSecrets.enabled=true > "$sc/noprefix.out" 2>&1; then bad "$chart rendered in external mode without the prefix"; else ok "$chart refuses to render in external mode without the parameter path"; fi
  done
  check "and the message names the annotation it comes from" grep -q 'platform.example/secrets-prefix' "$sc/noprefix.out"
  helm template check platform/data/secrets --set externalSecrets.enabled=true --set externalSecrets.prefix=/other/prod/ > "$sc/slash.yaml" 2> /dev/null || true
  check "a trailing slash on the path does not double up" grep -q 'key: /other/prod/postgres/orders-password$' "$sc/slash.yaml"
  helm template check platform/data/secrets --set externalSecrets.enabled=false --set externalSecrets.prefix=/other/prod > "$sc/off.yaml" 2> /dev/null || true
  check "the prefix alone does not switch the mode on" test "$(grep -c '^kind: ExternalSecret' "$sc/off.yaml")" = 0

  cat > "$sc/mutate.py" << 'SECPY'
import copy
import sys

import yaml

src, dst, how = sys.argv[1:4]
docs = [d for d in yaml.safe_load_all(open(src, encoding="utf-8")) if d]


def es(name):
    return next(d for d in docs if d["kind"] == "ExternalSecret" and d["metadata"]["name"] == name)


if how == "missing-key":
    del es("orders-db")["spec"]["target"]["template"]["data"]["dbname"]
elif how == "extra-key":
    es("orders-db")["spec"]["target"]["template"]["data"]["token"] = "x"
elif how == "wrong-name":
    es("orders-db")["spec"]["target"]["name"] = "orders-database"
    es("orders-db")["metadata"]["name"] = "orders-database"
elif how == "wrong-namespace":
    es("cache-auth")["metadata"]["namespace"] = "data"
elif how == "unknown-remote":
    es("pg-orders")["spec"]["data"][0]["remoteRef"]["key"] = "/multi-cloud-sre/dev/postgres/unknown-password"
elif how == "other-prefix":
    es("pg-orders")["spec"]["data"][0]["remoteRef"]["key"] = "/another/prod/postgres/orders-password"
elif how == "wrong-parameter":
    es("pg-orders")["spec"]["data"][0]["remoteRef"]["key"] = "/multi-cloud-sre/dev/postgres/payments-password"
elif how == "wrong-type":
    es("pg-orders")["spec"]["target"]["template"]["type"] = "Opaque"
elif how == "no-label":
    del es("pg-payments")["spec"]["target"]["template"]["metadata"]
elif how == "refresh":
    es("grafana-admin")["spec"]["refreshInterval"] = "6h"
elif how == "orphan":
    es("grafana-admin")["spec"]["target"]["creationPolicy"] = "Orphan"
elif how == "other-store":
    es("grafana-admin")["spec"]["secretStoreRef"]["name"] = "other"
elif how == "namespaced-store":
    es("grafana-admin")["spec"]["secretStoreRef"]["kind"] = "SecretStore"
elif how == "v1beta1":
    es("grafana-admin")["apiVersion"] = "external-secrets.io/v1beta1"
elif how == "no-skip":
    del es("grafana-admin")["metadata"]["annotations"]["argocd.argoproj.io/sync-options"]
elif how == "datafrom":
    es("grafana-admin")["spec"]["dataFrom"] = [{"extract": {"key": "/multi-cloud-sre/dev/grafana"}}]
elif how == "missing-es":
    docs = [d for d in docs if not (d["kind"] == "ExternalSecret" and d["metadata"]["name"] == "valkey-auth")]
elif how == "unknown-secret":
    d = copy.deepcopy(es("grafana-admin"))
    d["metadata"]["name"] = "surprise"
    d["spec"]["target"]["name"] = "surprise"
    docs.append(d)
elif how == "secret-with-data":
    docs.append({"apiVersion": "v1", "kind": "Secret", "metadata": {"name": "leak", "namespace": "data"}, "stringData": {"password": "not-a-real-value"}})
elif how == "empty-secret":
    docs.append({"apiVersion": "v1", "kind": "Secret", "metadata": {"name": "empty", "namespace": "data"}})
elif how == "exempt-label":
    es("grafana-admin")["metadata"]["labels"] = {"platform.example/policy-exempt": "true"}
elif how == "role-for-secrets":
    docs.append({"apiVersion": "rbac.authorization.k8s.io/v1", "kind": "Role", "metadata": {"name": "gen", "namespace": "data"},
                 "rules": [{"apiGroups": [""], "resources": ["secrets"], "verbs": ["create"]}]})
elif how == "wrong-remote-count":
    es("rabbitmq-auth")["spec"]["data"] = es("rabbitmq-auth")["spec"]["data"][:1]
else:
    sys.exit("unknown mutation " + how)
yaml.safe_dump_all(docs, open(dst, "w", encoding="utf-8"), sort_keys=False)
SECPY
  # sec_fails FILE MUTATION MESSAGE DESCRIPTION [CHECK ARGS...]
  sec_fails() {
    "$contract_py" "$sc/mutate.py" "$1" "$sc/mutated.yaml" "$2" || { bad "$4 (mutation $2 failed)"; return; }
    contract "$sc/mutated.yaml" secrets-external t /multi-cloud-sre/dev "$contract_file" "${5:-$manifest_file}"
    if [ "$rc" -eq 1 ] && grep -qF -- "$3" "$work/cout"; then ok "$4"; else bad "$4 (exit $rc)"; fi
  }
  ext="$sc/external.yaml"
  sec_fails "$ext" missing-key "has the keys" "a missing key of a Secret is named"
  sec_fails "$ext" missing-key "missing ['dbname']" "and the key is named"
  sec_fails "$ext" extra-key "not in the contract ['token']" "a key that the contract does not have is named"
  sec_fails "$ext" wrong-name "no ExternalSecret makes the Secret shop/orders-db" "a wrong Secret name is named (the one that is missing)"
  sec_fails "$ext" wrong-name "makes the Secret shop/orders-database, which is not in scripts/secrets/contract.yaml" "and the one that is not in the contract"
  sec_fails "$ext" wrong-namespace "no ExternalSecret makes the Secret shop/cache-auth" "a Secret in the wrong namespace is named"
  sec_fails "$ext" unknown-remote "which is not an entry of scripts/secrets/manifest.yaml" "a remote key that is not in the manifest is named"
  sec_fails "$ext" other-prefix "which is not under /multi-cloud-sre/dev" "a remote key under another path is named"
  sec_fails "$ext" wrong-parameter "the contract says ['/multi-cloud-sre/dev/postgres/orders-password']" "a Secret made from another parameter is named"
  sec_fails "$ext" wrong-type "makes a Secret of type Opaque, the contract says kubernetes.io/basic-auth" "a role Secret that is not basic-auth is named"
  sec_fails "$ext" no-label "labels the Secret {}, the contract says {'cnpg.io/reload': 'true'}" "a role Secret without the label CloudNativePG watches is named"
  sec_fails "$ext" refresh "has the refresh interval 6h, not 1h" "another refresh interval is named"
  sec_fails "$ext" orphan "does not have creationPolicy Owner" "another creation policy is named"
  sec_fails "$ext" other-store "does not use the ClusterSecretStore aws-parameter-store" "another store is named"
  sec_fails "$ext" namespaced-store "does not use the ClusterSecretStore aws-parameter-store" "a namespaced store is named"
  sec_fails "$ext" v1beta1 "is external-secrets.io/v1beta1, not external-secrets.io/v1" "the deprecated API version is named"
  sec_fails "$ext" no-skip "does not skip the dry run" "an ExternalSecret that does not skip the dry run is named"
  sec_fails "$ext" datafrom "uses dataFrom; every key must be listed" "dataFrom, which hides the keys from the manifest check, is named"
  sec_fails "$ext" missing-es "no ExternalSecret makes the Secret data/valkey-auth" "a missing ExternalSecret is named"
  sec_fails "$ext" unknown-secret "which is not in scripts/secrets/contract.yaml" "a Secret the contract does not know is named"
  sec_fails "$ext" secret-with-data "holds data; in external mode no chart renders a Secret with a value" "a Secret with a value in external mode is named"
  sec_fails "$ext" empty-secret "is rendered; the Secrets are made by the ExternalSecrets" "any Secret in external mode is named"
  sec_fails "$ext" exempt-label "carries the label platform.example/policy-exempt" "the exempt label in external mode is named"
  sec_fails "$ext" role-for-secrets "may write Secrets; in external mode nothing needs to" "a Role that writes Secrets in external mode is named"
  sec_fails "$ext" wrong-remote-count "the contract says ['/multi-cloud-sre/dev/rabbitmq/default-password', '/multi-cloud-sre/dev/rabbitmq/default-username']" "a Secret made from fewer parameters than the contract names is named"

  # A leftover generator in external mode: the Jobs of the default mode next to the ExternalSecrets.
  cat "$sc/external.yaml" "$sc/generated.yaml" > "$sc/mixed.yaml"
  contract "$sc/mixed.yaml" secrets-external t /multi-cloud-sre/dev "$contract_file" "$manifest_file"
  check "a Job that is left in external mode is refused" test "$rc" -eq 1
  check "and named: it makes Secrets" grep -q 'Job/data-secrets-generator makes Secrets; in external mode no Job generates or copies a credential' "$work/cout"
  check "the copy Job of the RabbitMQ credentials, which uses a public image, is named too" grep -q 'Job/rabbitmq-credentials-copy makes Secrets' "$work/cout"
  check "and the exempt label that goes with it" grep -q 'carries the label platform.example/policy-exempt' "$work/cout"

  # The manifest: an entry that nothing reads is found, unless it is marked unused.
  "$contract_py" - "$manifest_file" "$sc" << 'SECPY'
import sys

import yaml

doc = yaml.safe_load(open(sys.argv[1], encoding="utf-8"))
extra = {"name": "demo/unused-password", "length": 32, "charset": "alnum", "consumers": ["nobody"]}
doc["secrets"].append(extra)
yaml.safe_dump(doc, open(sys.argv[2] + "/manifest-extra.yaml", "w", encoding="utf-8"), sort_keys=False)
extra["unused"] = True
yaml.safe_dump(doc, open(sys.argv[2] + "/manifest-unused.yaml", "w", encoding="utf-8"), sort_keys=False)
SECPY
  contract "$ext" secrets-external t /multi-cloud-sre/dev "$contract_file" "$sc/manifest-extra.yaml"
  check "a manifest entry that no ExternalSecret reads is named" test "$rc" -eq 1 -a "$(grep -c 'the manifest entry demo/unused-password is read by no ExternalSecret' "$work/cout")" = 1
  contract "$ext" secrets-external t /multi-cloud-sre/dev "$contract_file" "$sc/manifest-unused.yaml"
  check "unless it is marked unused" test "$rc" -eq 0
  run_seed --region eu-north-1 --dry-run --manifest "$sc/manifest-unused.yaml"
  check "the seed script accepts an entry marked unused" test "$rc" -eq 0

  # The default mode: a generator that no longer sets a key is found.
  "$contract_py" - "$sc/generated.yaml" "$sc" << 'SECPY'
import sys

import yaml

docs = [d for d in yaml.safe_load_all(open(sys.argv[1], encoding="utf-8")) if d]


def write(name, fn):
    out = yaml.safe_load(yaml.safe_dump(docs))
    for d in out:
        if d["kind"] == "Job":
            c = d["spec"]["template"]["spec"]["containers"][0]
            c["args"] = [fn(a) for a in c["args"]]
        if d["kind"] == "ConfigMap":
            d["data"] = {k: fn(v) for k, v in (d.get("data") or {}).items()}
    yaml.safe_dump_all(out, open(sys.argv[2] + "/" + name, "w", encoding="utf-8"), sort_keys=False)


write("gen-nokey.yaml", lambda a: a.replace('\\"dbname\\"', '\\"database\\"'))
write("gen-notype.yaml", lambda a: a.replace("kubernetes.io/basic-auth", "Opaque"))
write("gen-nolabel.yaml", lambda a: a.replace("cnpg.io/reload", "cnpg.io/other"))
write("gen-nosecret.yaml", lambda a: a.replace("cache-auth", "cache-credentials"))
write("gen-nograf.yaml", lambda a: a.replace("admin-password", "password"))
SECPY
  contract "$sc/gen-nokey.yaml" secrets-generated t "$contract_file"
  check "a generator that does not set a key of the contract is named" grep -q 'the generator of shop/orders-db does not set the key dbname' "$work/cout"
  contract "$sc/gen-notype.yaml" secrets-generated t "$contract_file"
  check "a generator that does not set the basic-auth type is named" grep -q 'does not set the type kubernetes.io/basic-auth' "$work/cout"
  contract "$sc/gen-nolabel.yaml" secrets-generated t "$contract_file"
  check "a generator that does not set the reload label is named" grep -q 'does not set the label cnpg.io/reload' "$work/cout"
  contract "$sc/gen-nosecret.yaml" secrets-generated t "$contract_file"
  check "a generator that makes another Secret is named" grep -q 'no generator makes the Secret shop/cache-auth' "$work/cout"
  contract "$sc/gen-nograf.yaml" secrets-generated t "$contract_file"
  check "the Grafana key is checked in the observability generator" grep -q 'the generator of observability/grafana-admin does not set the key admin-password' "$work/cout"

  # The mode off: everything of the default mode is as it was (the unit checks of ADR-0018 still run on it).
  for chart in $cred_charts; do
    helm template "$(basename "$chart")" "$chart" -f "$chart/values.yaml" > "$sc/default.yaml" 2> /dev/null || true
    contract "$sc/default.yaml" hooks "$chart"
  done
  check "the default mode of each chart still renders ordinary resources next to its hooks" test "$rc" -eq 0
fi

echo "gke-credentials.sh"

gke_fakes="$PWD/scripts/tests/fakes/gke"
gke_state="$work/gke-state"
gke_project="example-project"
gke_name="multi-cloud-sre-dev"
gke_entry="gke_${gke_project}_europe-north1-a_${gke_name}"
gke_endpoint="203.0.113.10"
gke_help="$work/gke-help"
credentials="./scripts/gke-credentials.sh"
: > "$work/gke-kubeconfig"
: > "$work/gke-all-output"
mkdir -p "$work/gke-cloudsdk"

# The same for the Google Cloud and Terraform settings of the caller's shell as for the AWS ones at the top.
for var in $(env | sed -n 's/^\(CLOUDSDK_[A-Za-z0-9_]*\)=.*/\1/p; s/^\(GOOGLE_[A-Za-z0-9_]*\)=.*/\1/p; s/^\(TF_[A-Za-z0-9_]*\)=.*/\1/p; s/^\(FAKE_[A-Za-z0-9_]*\)=.*/\1/p'); do
  unset "$var"
done

# The fakes, and only the fakes, must be what the scripts find: refuse to go on otherwise, because a real tool could reach a real cloud.
# The shell remembers where it found a command it ran before (helm, above) and would not look at the new PATH, hence hash -r.
hash -r
for tool in gcloud kubectl terraform helm aws; do
  found="$(PATH="$gke_fakes:$PATH" command -v "$tool" || true)"
  if [ "$found" != "$gke_fakes/$tool" ] || [ "$(PATH="$gke_fakes:$PATH" "$tool" fake-identity 2> /dev/null)" != "FAKE_$(echo "$tool" | tr '[:lower:]' '[:upper:]')=1" ]; then
    echo "FATAL: the $tool on the PATH is not the fake ($found): refusing to run the GKE tests, because one could reach a real account or cluster" >&2
    exit 1
  fi
done
ok "gcloud, kubectl, terraform, helm and aws resolve to the fakes"

# new_gke_state: an applied stack, the right active project and a kubeconfig with one unrelated context.
new_gke_state() {
  rm -rf "$gke_state"
  mkdir -p "$gke_state/outputs"
  printf '%s' "$gke_project" > "$gke_state/project"
  printf '%s\n' "$gke_project" > "$gke_state/active-project"
  printf '%s\n' "$gke_endpoint" > "$gke_state/endpoint"
  echo "other-cluster other-entry https://198.51.100.7" > "$gke_state/contexts"
  printf '%s' "$gke_project" > "$gke_state/outputs/project_id"
  printf '%s' "$gke_name" > "$gke_state/outputs/cluster_name"
  printf 'europe-north1-a' > "$gke_state/outputs/cluster_location"
  printf 'europe-north1' > "$gke_state/outputs/region"
  printf '10.20.0.0/16' > "$gke_state/outputs/vpc_cidr"
  printf '10.20.16.0/20' > "$gke_state/outputs/services_cidr"
  printf '172.16.0.0/28' > "$gke_state/outputs/master_ipv4_cidr"
}

# gke_run COMMAND ARGS...: run a script against the fakes, with an empty kubeconfig and an empty gcloud configuration in case a real
# tool were ever started. Standard output is in $work/gout, standard error in $work/gerr, both in $work/gboth, the status in $rc.
gke_run() {
  rc=0
  PATH="${gke_path:-$gke_fakes:$PATH}" FAKE_STATE="$gke_state" KUBECONFIG="$work/gke-kubeconfig" CLOUDSDK_CONFIG="$work/gke-cloudsdk" \
    "$@" > "$work/gout" 2> "$work/gerr" < /dev/null || rc=$?
  cat "$work/gout" "$work/gerr" > "$work/gboth"
  cat "$work/gboth" >> "$work/gke-all-output"
}

# clean_output [FILE]: no project ID, long context name, account or control plane address in the output.
clean_output() { ! grep -qF -e "$gke_project" -e 'gke_' -e 'operator@' -e "$gke_endpoint" "${1:-$work/gboth}"; }
# gke_refused TEXT: the last run failed, said TEXT and gave nothing away.
gke_refused() { [ "$rc" -ne 0 ] && grep -qF -- "$1" "$work/gerr" && clean_output; }

new_gke_state
gke_run "$credentials"
check "the helper exits 0" test "$rc" -eq 0
check "it prints the new context name and nothing else" test "$(cat "$work/gboth")" = "$gke_name"
check "the context points at the cluster gcloud described" grep -qxF "$gke_name $gke_entry https://$gke_endpoint" "$gke_state/contexts"
check "no context keeps the long name" test "$(grep -c '^gke_' "$gke_state/contexts")" = 0
check "another context is left alone" grep -q '^other-cluster other-entry ' "$gke_state/contexts"
check "the project ID is not on the gcloud command line" clean_output "$gke_state/gcloud.log"
check "the outputs are read by name, never with -json" test "$(grep -c -- '-json' "$gke_state/terraform.log")" = 0

gke_run "$credentials"
check "a second run replaces the context of the same cluster" test "$rc" -eq 0 -a "$(cat "$work/gboth")" = "$gke_name" -a "$(grep -c "^$gke_name " "$gke_state/contexts")" = 1

echo "203.0.113.20" > "$gke_state/endpoint"
gke_run "$credentials"
check "and picks up the new address of a re-created cluster" grep -qxF "$gke_name $gke_entry https://203.0.113.20" "$gke_state/contexts"

for entry in "arn:aws:eks:eu-north-1:123456789012:cluster/$gke_name" "gke_another-project_europe-north1-a_$gke_name"; do
  new_gke_state
  echo "$gke_name $entry https://198.51.100.9" >> "$gke_state/contexts"
  gke_before="$(cksum < "$gke_state/contexts")"
  gke_run "$credentials"
  check "a context of that name on another cluster is refused (${entry%%[:_]*})" gke_refused "a kubectl context named '$gke_name' exists and points at another cluster"
  check "and the refusal does not name that cluster, and leaves the kubeconfig as it was" test "$(grep -c -e 'another-project' -e '123456789012' "$work/gboth")" = 0 -a "$(cksum < "$gke_state/contexts")" = "$gke_before"
  check "and gcloud was not called" test ! -e "$gke_state/gcloud.log"
done

new_gke_state
: > "$gke_state/gcloud-fails"
gke_run "$credentials"
check "a gcloud failure is reported without the project or the account" gke_refused "gcloud could not get the credentials of cluster '$gke_name'"

new_gke_state
: > "$gke_state/no-context"
gke_run "$credentials"
check "a kubeconfig without the expected context is reported" gke_refused "the kubeconfig has no context for cluster '$gke_name'"

new_gke_state
: > "$gke_state/rename-fails"
gke_run "$credentials"
check "a rename failure is reported without the long name" gke_refused "could not name the context '$gke_name'"

for output in cluster_name cluster_location project_id; do
  new_gke_state
  rm "$gke_state/outputs/$output"
  gke_run "$credentials"
  check "a missing output $output is reported without what Terraform said" gke_refused "could not read the Terraform output $output"
  new_gke_state
  printf 'Not %s valid' "$gke_project" > "$gke_state/outputs/$output"
  gke_run "$credentials"
  check "an output $output in another format is refused without showing it" gke_refused "Terraform output $output is empty or has an unexpected format"
done

new_gke_state
gke_run "$credentials" "$gke_project"
check "an unknown argument is refused without repeating it" gke_refused "unknown argument"
gke_run "$credentials" --help
check "the help exits 0 and calls nothing" test "$rc" -eq 0 -a ! -e "$gke_state/terraform.log" -a ! -e "$gke_state/kubectl.log"

echo "bootstrap-argocd.sh --cloud gcp"

# with_context: the kubeconfig as the helper leaves it.
with_context() { echo "$gke_name $gke_entry https://$gke_endpoint" >> "$gke_state/contexts"; }
gke_bootstrap() { gke_run "$bootstrap" --cloud gcp --context "$gke_name" --yes "$@"; }
gke_applied() { [ -e "$gke_state/applied.json" ]; }
gke_changed_nothing() { ! gke_applied && [ ! -e "$gke_state/helm.log" ]; }
annotation() { jq -r --arg k "platform.example/$1" '.metadata.annotations[$k] // "absent"' "$gke_state/applied.json"; }

new_gke_state
gke_run "$credentials"
gke_bootstrap
check "the gcp bootstrap exits 0 with the context of the helper" test "$rc" -eq 0
check "nothing it prints has the project, an account or an address in it" clean_output
check "it installs Argo CD on that context and applies the root Application" test "$(grep -c -e "--kube-context $gke_name" "$gke_state/helm.log")" = 1 -a "$(grep -c "^--context $gke_name apply -f platform/argocd/bootstrap$" "$gke_state/kubectl.log")" = 1
check "it names the target" grep -qF "target: cluster '$gke_name' in europe-north1 via context '$gke_name'" "$work/gout"
check "the cluster Secret is labelled gcp" test "$(jq -r '.metadata.labels["platform.example/cloud"]' "$gke_state/applied.json")" = gcp
check "service-cidr comes from services_cidr" test "$(annotation service-cidr)" = 10.20.16.0/20
check "vpc-cidr comes from vpc_cidr" test "$(annotation vpc-cidr)" = 10.20.0.0/16
check "control-plane-cidr comes from master_ipv4_cidr" test "$(annotation control-plane-cidr)" = 172.16.0.0/28
check "the AWS identifiers are absent" test "$(for a in account-id vpc-id lbc-role-arn external-dns-role-arn cert-manager-role-arn external-secrets-role-arn hosted-zone-id; do annotation "$a"; done | sort -u)" = absent
check "the project ID is not in the Secret" clean_output "$gke_state/applied.json"
check "nor on a gcloud, kubectl or helm command line of the bootstrap" test "$(cat "$gke_state/gcloud.log" "$gke_state/helm.log" "$gke_state/kubectl.log" | grep -v 'config rename-context' | grep -c "$gke_project")" = 0
check "aws was never called" test ! -e "$gke_state/aws.log"

# The same run with no aws command at all on the PATH.
mkdir -p "$work/gke-bin"
for tool in gcloud kubectl terraform helm; do ln -sf "$gke_fakes/$tool" "$work/gke-bin/$tool"; done
ln -sf "$(command -v jq)" "$work/gke-bin/jq"
new_gke_state
with_context
if PATH="$work/gke-bin:/usr/bin:/bin" command -v aws > /dev/null 2>&1; then
  echo "  skip  this machine has an aws command in /usr/bin, so running without one cannot be tested"
else
  gke_path="$work/gke-bin:/usr/bin:/bin" gke_bootstrap
  check "the gcp bootstrap runs on a machine without the aws CLI" test "$rc" -eq 0
fi
if PATH="$stubs:/usr/bin:/bin" command -v gcloud > /dev/null 2>&1; then
  echo "  skip  this machine has a gcloud command in /usr/bin, so running without one cannot be tested"
else
  ln -sf "$gke_fakes/aws" "$work/gke-bin/aws"
  rm "$work/gke-bin/gcloud"
  gke_path="$work/gke-bin:/usr/bin:/bin" gke_bootstrap
  check "and asks for gcloud when it is missing" gke_refused "missing required tools: gcloud"
fi

new_gke_state
echo "$gke_name $gke_entry https://198.51.100.9" >> "$gke_state/contexts"
gke_bootstrap
check "a context that points at another cluster is refused" gke_refused "context '$gke_name' does not point at the GKE cluster '$gke_name' from Terraform"
check "neither address is shown, and nothing was installed" test "$(grep -c -e '198.51.100.9' -e "$gke_endpoint" "$work/gboth")" = 0 -a ! -e "$gke_state/helm.log" -a ! -e "$gke_state/applied.json"

new_gke_state
gke_bootstrap
check "a context that does not exist is refused, naming the helper" gke_refused "does not exist (scripts/gke-credentials.sh creates it)"

new_gke_state
with_context
echo "another-project" > "$gke_state/active-project"
gke_bootstrap
check "a project mismatch is refused" gke_refused "the active gcloud project is not the project of the Terraform stack"
check "and prints neither project" test "$(grep -c -e "$gke_project" -e 'another-project' "$work/gboth")" = 0
check "and installs nothing" gke_changed_nothing
rm "$gke_state/active-project"
gke_bootstrap
check "an unset gcloud project is refused the same way" gke_refused "the active gcloud project is not the project of the Terraform stack"

new_gke_state
with_context
: > "$gke_state/gcloud-fails"
gke_bootstrap
check "a gcloud failure is reported without the project or the account" gke_refused "gcloud could not describe the GKE cluster '$gke_name'"
check "and installs nothing" gke_changed_nothing

for output in cluster_name cluster_location region vpc_cidr services_cidr master_ipv4_cidr project_id; do
  new_gke_state
  with_context
  rm "$gke_state/outputs/$output"
  gke_bootstrap
  check "a missing output $output is reported without what Terraform said" gke_refused "could not read the Terraform output $output"
  printf 'Not %s valid' "$gke_project" > "$gke_state/outputs/$output"
  gke_bootstrap
  check "an output $output in another format is refused without showing it" gke_refused "Terraform output $output is empty or has an unexpected format"
done

new_gke_state
with_context
gke_bootstrap --enable-external-secrets
check "--enable-external-secrets is refused, with the reason and what to do instead" gke_refused "--enable-external-secrets is not available with --cloud gcp: it reads AWS Systems Manager Parameter Store. On GKE the passwords are generated in the cluster, which is the default and needs no flag"
check "before anything is read" test ! -e "$gke_state/terraform.log" -a ! -e "$gke_state/gcloud.log"
gke_bootstrap --enable-external-dns --dns-domain gke.example.com
check "--enable-external-dns is refused" gke_refused "are not available with --cloud gcp yet"
gke_bootstrap --enable-dns01 --acme-email you@example.com
check "--enable-dns01 is refused" gke_refused "are not available with --cloud gcp yet"
gke_bootstrap --hosted-zone-id Z0EXAMPLE
check "--hosted-zone-id is refused" gke_refused "is a Route 53 zone and is not available with --cloud gcp"
gke_run "$bootstrap" --cloud gcp --context "$gke_entry" --dry-run
check "the long context name is refused without repeating it" gke_refused "run scripts/gke-credentials.sh and pass the context name it prints"
gke_run "$bootstrap" --cloud azure --context "$gke_name" --dry-run
check "another cloud is refused" gke_refused "--cloud must be aws or gcp, got 'azure'"
gke_run "$bootstrap" --context "$gke_name" --cloud
check "--cloud needs a value" gke_refused "--cloud needs a value"

new_gke_state
with_context
IMAGES_FILE="$rem_images/pinned.yaml" gke_bootstrap --enable-data --enable-observability --enable-remediation --enable-policy --enable-progressive-delivery --enable-apps
check "every layer that GKE supports can be switched on together" test "$rc" -eq 0 -a -e "$gke_state/applied.json"
check "and there is no warning about network policies: every namespace has them on both clouds" test "$(grep -c -i -e 'default-deny' -e 'default deny' -e 'warning.*network polic' "$work/gboth")" = 0

new_gke_state
gke_run "$bootstrap" --cloud gcp --context "$gke_name" --dry-run --enable-data --enable-observability --enable-policy --enable-progressive-delivery --enable-apps --apps-profile data
check "the gcp dry run exits 0" test "$rc" -eq 0
check "and calls no tool at all" test "$(find "$gke_state" -name '*.log' | wc -l | tr -d ' ')" = 0
check "it says which outputs it would read and that the project is only compared" grep -q 'project_id (only to compare, never printed)' "$work/gout"
check "and what it would confirm" grep -q 'points at the GKE cluster from Terraform' "$work/gout"
check "it shows the label and the three ranges" test "$(grep -c -e '"platform.example/cloud": "gcp"' -e '"platform.example/vpc-cidr": "<vpc_cidr>"' -e '"platform.example/service-cidr": "<services_cidr>"' -e '"platform.example/control-plane-cidr": "<master_ipv4_cidr>"' "$work/gout")" = 4
check "and nothing about AWS" test "$(grep -c -e 'EKS cluster from Terraform' -e 'AWS credentials' -e 'account-id' "$work/gboth")" = 0
sed -n '/^{$/,/^}$/p' "$work/gout" > "$work/secret-gcp.json"

"$bootstrap" --help > "$gke_help"
check "the help covers --cloud, its default, the helper and what gcp refuses" test "$(sed -n '/--cloud aws|gcp/,/--dry-run/p' "$gke_help" | grep -c -e 'default: aws' -e 'scripts/gke-credentials.sh' -e 'Refused with gcp: --enable-external-secrets')" = 3

# The aws path, for real against the fakes: it is the default, and it needs and calls nothing of Google Cloud.
new_gke_state
: > "$gke_state/aws-ok"
echo "eks-context eks-entry https://eks.example.com" >> "$gke_state/contexts"
jq -n --arg name "$gke_name" '{
  cluster_name: $name, region: "eu-north-1", account_id: "123456789012", vpc_id: "vpc-0abc", vpc_cidr_block: "10.0.0.0/16",
  service_cidr_block: "172.20.0.0/16", aws_load_balancer_controller_role_arn: "arn:aws:iam::123456789012:role/lbc"
} | map_values({value: .})' > "$gke_state/aws-outputs.json"
gke_run "$bootstrap" --context eks-context --yes --enable-data
check "without --cloud the aws path still runs to the end" test "$rc" -eq 0
check "and labels the cluster aws, with its own ranges and identifiers" test "$(jq -r '.metadata.labels["platform.example/cloud"]' "$gke_state/applied.json") $(annotation service-cidr) $(annotation vpc-cidr) $(annotation vpc-id)" = "aws 172.20.0.0/16 10.0.0.0/16 vpc-0abc"
check "and has no control plane range and no gcloud call" test "$(annotation control-plane-cidr)" = absent -a ! -e "$gke_state/gcloud.log"
cp "$work/gboth" "$work/aws-default"
gke_run "$bootstrap" --cloud aws --context eks-context --yes --enable-data
check "--cloud aws is the same as the default" cmp "$work/aws-default" "$work/gboth"
gke_run "$bootstrap" --context test-context --dry-run
sed -n '/^{$/,/^}$/p' "$work/gout" > "$work/secret-aws.json"

echo "teardown-prep.sh --cloud gcp and teardown-argocd.sh on GKE"

# The kubectl fake of the AWS teardown tests, because the steps in the cluster are the same, next to the gcloud, terraform, helm and aws
# fakes for GKE. aws is there to record a call: this path must make none.
gke_teardown_bin="$work/gke-teardown-bin"
mkdir -p "$gke_teardown_bin"
ln -sf "$fakes/kubectl" "$gke_teardown_bin/kubectl"
ln -sf "$fakes/helm" "$gke_teardown_bin/helm"
for tool in gcloud terraform aws; do ln -sf "$gke_fakes/$tool" "$gke_teardown_bin/$tool"; done
hash -r
for tool in kubectl helm gcloud terraform aws; do
  found="$(PATH="$gke_teardown_bin:$PATH" command -v "$tool" || true)"
  case "$found:$(readlink "$found" 2> /dev/null || true)" in
    "$gke_teardown_bin/$tool:$fakes/"*) ;;
    *)
      echo "FATAL: the $tool on the PATH is not the fake ($found): refusing to run the GKE teardown tests" >&2
      exit 1
      ;;
  esac
done
ok "kubectl, helm, gcloud, terraform and aws resolve to the fakes"

# new_gke_teardown: an applied GCP stack, and a cluster as new_cluster makes it with the operators gone.
new_gke_teardown() {
  new_gke_state
  mkdir -p "$gke_state/compute"
  printf '%s\n' "$gke_name" other-cluster > "$gke_state/contexts"
  printf '%s\n' clusters.postgresql.cnpg.io rabbitmqclusters.rabbitmq.com databases.postgresql.cnpg.io > "$gke_state/crds"
}
gke_teardown() {
  gke_path="$gke_teardown_bin:$PATH" TEARDOWN_POLL_SECONDS=1 gke_run "$teardown" --cloud gcp --context "$gke_name" --timeout 1 "$@"
}
# gke_left GROUP LINE...: what gcloud lists for a group (name, zone and region).
gke_left() {
  local group="$1"
  shift
  printf '%b\n' "$@" > "$gke_state/compute/$group"
}
gke_groups() { sed -n 's/^compute \([a-z-]*\) list .*/\1/p' "$gke_state/gcloud.log" | tr '\n' ' '; }

new_gke_teardown
gke_teardown
check "nothing left behind: the script exits 0" test "$rc" -eq 0
check "it has 21 steps, all of them run" test "$(grep -c -E '^\[[0-9]+/21\] ' "$work/gout")" = 21 -a "$(grep -c '^\[21/21\] ' "$work/gout")" = 1
check "the first 13 are the steps of the AWS run" test "$(sed -n 's/^\[\([0-9]*\)\/21\] //p' "$work/gout" | head -13)" = "$(sed -n 's/^\[\([0-9]*\)\/13\] //p' <<< "$(PATH="$fakes:$PATH" FAKE_STATE="$gke_state" "$teardown" --context "$gke_name" --skip-aws --dry-run)")"
check "steps 14 to 21 list the disks, then the parts of a load balancer from the outside in, then the firewall rules" test "$(gke_groups)" = "disks forwarding-rules target-http-proxies target-https-proxies url-maps backend-services health-checks http-health-checks network-endpoint-groups firewall-rules "
check "gcloud is only asked to list" test "$(grep -v -c -E '^compute [a-z-]+ list --format=' "$gke_state/gcloud.log")" = 0
check "the project is on no gcloud, terraform or kubectl command line" test "$(cat "$gke_state/gcloud.log" "$gke_state/terraform.log" "$gke_state/kubectl.log" | grep -c "$gke_project")" = 0
check "aws is never called" test ! -e "$gke_state/aws.log"
check "Terraform is asked for the project and the location, by name" test "$(sed 's/.*output //' "$gke_state/terraform.log" | tr '\n' ' ')" = "-raw project_id -raw cluster_location "
check "the end points at the next script and the GKE runbook" test "$(grep -c -e "scripts/teardown-argocd.sh --context $gke_name " -e 'docs/runbooks/gcp-gke.md' "$work/gout")" = 2
check "no output has the project, the account or the endpoint in it" clean_output

# What belongs to someone else: another region, a name GKE does not give, and the firewall rules of the cluster and the stack.
new_gke_teardown
gke_left disks "gke-$gke_name-default-0a1b\teurope-north1-a\t" 'pvc-far\tus-east1-b\t' 'data-pvc-1\teurope-north1-a\t' 'pvc-far2\teurope-north10-a\t'
gke_left forwarding-rules 'website\t\t' 'a-front-door\t\t' 'k8s-fw-far\t\tus-east1' 'a0123456789abcdef\t\teurope-north1'
gke_left backend-services 'k8sites\t\t' 'website-k8s-be\t\t'
gke_left firewall-rules "gke-$gke_name-0a1b2c3d-all\t\t" "$gke_name-allow-internal\t\t" 'allow-k8s-api\t\t'
gke_teardown
check "names from another region, other names and the rules of the cluster and the stack are not counted" test "$rc" -eq 0

# Each kind of leftover, by the name GKE gives it: GROUP, step, name, zone, region.
while IFS='|' read -r group step_no name zone region; do
  new_gke_teardown
  gke_left "$group" 'unrelated\t\t' "$name\t$zone\t$region"
  gke_teardown
  check "$group: a leftover fails step $step_no" test "$rc" -eq 1 -a "$(grep -c '^\[' "$work/gout")" = "$step_no"
  check "$group: it is named and counted, and nothing else is" test "$(grep -c -x -e "$name" -e "Count: 1\..*" "$work/gerr")" = 2 -a "$(grep -c unrelated "$work/gboth")" = 0
  check "$group: the output is clean" clean_output
done << 'LEFTOVERS'
disks|14|pvc-0a1b2c3d-0000-4000-8000-000000000001|europe-north1-a|
disks|14|pvc-0a1b2c3d-0000-4000-8000-000000000002||europe-north1
forwarding-rules|15|k8s2-fr-0a1b2c3d-shop-gateway-abcdefgh||
forwarding-rules|15|a0123456789abcdef0123456789abcde||europe-north1
target-http-proxies|16|k8s2-tp-0a1b2c3d-shop-gateway-abcdefgh||
target-https-proxies|16|k8s-tps-shop-gateway--0a1b2c3d4e5f6a7b||
url-maps|17|k8s2-um-0a1b2c3d-shop-gateway-abcdefgh||
backend-services|18|k8s1-0a1b2c3d-shop-gateway-8080-abcdefgh||
health-checks|19|k8s1-0a1b2c3d-shop-gateway-8080-abcdefgh||
http-health-checks|19|k8s-0a1b2c3d4e5f6a7b-node||
network-endpoint-groups|20|k8s1-0a1b2c3d-shop-gateway-8080-abcdefgh|europe-north1-a|
firewall-rules|21|k8s-fw-a0123456789abcdef0123456789abcde||
firewall-rules|21|k8s-fw-l7--0a1b2c3d4e5f6a7b||
LEFTOVERS

new_gke_teardown
gke_left disks 'pvc-1\teurope-north1-a\t' 'pvc-2\teurope-north1-a\t' 'pvc-3\teurope-north1-b\t'
gke_teardown
check "three disks are all named, with their count" test "$(grep -c -x -e 'pvc-[123]' -e 'Count: 3\..*' "$work/gerr")" = 4

for group in disks forwarding-rules target-http-proxies target-https-proxies url-maps backend-services health-checks http-health-checks network-endpoint-groups firewall-rules; do
  new_gke_teardown
  echo "$group" > "$gke_state/compute-fails"
  gke_teardown
  step_no="$(grep -c '^\[' "$work/gout")"
  check "a gcloud failure on $group ends the run at once and names step $step_no" test "$rc" -eq 1 -a "$(grep -c "^error: step $step_no of 21 could not be checked: 'gcloud compute $group list' failed" "$work/gerr")" = 1 -a "$(grep -c "^compute $group " "$gke_state/gcloud.log")" = 1
  check "and its message is not repeated" test "$(grep -c -i -e 'requests did not succeed' -e 'lacks compute' "$work/gboth")" = 0 -a "$(clean_output && echo clean)" = clean
done

for output in project_id cluster_location; do
  new_gke_teardown
  rm "$gke_state/outputs/$output"
  gke_teardown
  check "a missing output $output stops the script before it changes anything" test "$rc" -eq 1 -a "$(grep -c -e ' label ' -e ' delete ' "$gke_state/kubectl.log")" = 0
  check "and is reported without what Terraform said" gke_refused "could not read the Terraform output $output"
  printf 'Not %s valid' "$gke_project" > "$gke_state/outputs/$output"
  gke_teardown
  check "an output $output in another format is refused without showing it" gke_refused "Terraform output $output is empty or has an unexpected format"
done

new_gke_teardown
printf 'europe-north1' > "$gke_state/outputs/cluster_location"
gke_left disks 'pvc-1\teurope-north1-c\t'
gke_teardown
check "a regional cluster: a disk in any of its zones is found" test "$rc" -eq 1 -a "$(grep -c -x 'pvc-1' "$work/gerr")" = 1

new_gke_teardown
: > "$gke_state/forbidden"
gke_teardown
check "a kubectl failure is reported by its command" gke_refused "command failed or did not finish within 1s: k -n data delete persistentvolumeclaim/platform-pg-1"
check "and says why its message is not shown" grep -q 'kubectl failed; its message is not shown' "$work/gerr"

new_gke_teardown
gke_teardown --dry-run
check "a dry run exits 0 and shows the 21 steps" test "$rc" -eq 0 -a "$(grep -c -E '^\[[0-9]+/21\] ' "$work/gout")" = 21
check "it calls neither gcloud nor terraform and changes nothing" test ! -e "$gke_state/gcloud.log" -a ! -e "$gke_state/terraform.log" -a "$(grep -c -e ' delete ' -e ' label ' -e ' patch ' -e ' annotate ' "$gke_state/kubectl.log")" = 0
check "it prints the ten list commands it would run" test "$(grep -c 'dry run: would run: gcloud compute [a-z-]* list' "$work/gout")" = 10

for option in "--region eu-north-1" "--cluster-name platform" "--skip-aws"; do
  new_gke_teardown
  # shellcheck disable=SC2086 # an option and its value
  gke_teardown $option
  check "${option%% *} is refused with --cloud gcp" test "$rc" -eq 2 -a "$(grep -c -- "^error: ${option%% *} is for AWS" "$work/gerr")" = 1 -a ! -e "$gke_state/kubectl.log"
done
gke_path="$gke_teardown_bin:$PATH" gke_run "$teardown" --cloud gcp --context "$gke_entry" --dry-run
check "the long context name is refused without repeating it" gke_refused "run scripts/gke-credentials.sh and pass the context name it prints"
gke_teardown "$gke_project"
check "an unknown argument is refused without repeating it" gke_refused "error: unknown argument"
gke_path="$gke_teardown_bin:$PATH" gke_run "$teardown" --cloud azure --context "$gke_name"
check "another cloud is refused with exit 2" test "$rc" -eq 2 -a "$(grep -c -- '^error: --cloud must be aws or gcp' "$work/gerr")" = 1

# The default is AWS, and naming it changes nothing. The region of the caller's shell must not matter for GKE either.
new_cluster
run_teardown --context test-cluster --region eu-north-1 --timeout 5
cp "$work/tdout" "$work/teardown-default"
check "without --cloud there are 16 steps, the last three for AWS" test "$rc" -eq 0 -a "$(grep -c -E '^\[[0-9]+/16\] ' "$work/tdout")" = 16 -a "$(grep -c -E '^\[1[456]/16\] AWS: ' "$work/tdout")" = 3 -a "$(grep -c -i -e gcloud -e gcp "$work/tdout")" = 0
new_cluster
run_teardown --cloud aws --context test-cluster --region eu-north-1 --timeout 5
check "--cloud aws prints the same as the default" cmp "$work/teardown-default" "$work/tdout"
new_cluster
run_teardown --context test-cluster --skip-aws --timeout 5
check "and 13 with --skip-aws" test "$(grep -c -E '^\[[0-9]+/13\] ' "$work/tdout")" = 13

# teardown-argocd.sh works on the cluster alone, so it is the same script on GKE.
new_argo_cluster
printf '%s\n' "$gke_name" > "$state/contexts"
run_argocd --context "$gke_name" --timeout 5
check "teardown-argocd.sh runs its 11 steps on a GKE context" test "$rc" -eq 0 -a "$(grep -c -E '^\[[0-9]+/11\] ' "$work/tdout")" = 11
check "and names the GKE runbook at the end" grep -q 'Next: terraform destroy (docs/runbooks/aws-eks.md, or docs/runbooks/gcp-gke.md on GKE)' "$work/tdout"
new_argo_cluster
run_argocd --context "$gke_entry" --dry-run
check "it refuses the long context name without repeating it, before any call" test "$rc" -eq 2 -a "$(clean_output "$work/tdout" && echo clean)" = clean -a ! -e "$state/kubectl.log"

check "no output of any run above has the project, an account or the endpoint in it" clean_output "$work/gke-all-output"

echo "ApplicationSets per cloud"

# Which cloud each ApplicationSet deploys to when every optional layer is on. A new ApplicationSet has to be added here.
cat > "$work/clouds.txt" << 'CLOUDS'
10-priority-classes aws gcp
20-cert-manager-aws aws
21-cert-manager-gcp gcp
30-cert-manager-issuers-aws aws
31-cert-manager-issuers-gcp gcp
40-metrics-server aws
50-aws-load-balancer-controller aws
60-external-dns-aws aws
61-external-dns-gcp gcp
70-data-namespaces aws gcp
71-data-storage aws gcp
72-data-secrets aws gcp
73-data-cnpg-operator aws gcp
74-data-rabbitmq-operator aws gcp
75-data-postgres aws gcp
76-data-valkey aws gcp
77-data-rabbitmq aws gcp
78-data-rabbitmq-credentials aws gcp
79-data-network-policies aws gcp
80-apps-notifier aws gcp
81-apps-payments aws gcp
82-apps-orders aws gcp
83-apps-gateway aws gcp
84-policy-kyverno aws gcp
85-policy-network-policies aws gcp
86-policy-policies aws gcp
87-eso-operator aws
88-eso-store aws
89-eso-network-policies aws
90-observability-secrets aws gcp
91-observability-stack aws gcp
92-observability-collector aws gcp
93-observability-monitors aws gcp
94-observability-dashboards aws gcp
95-observability-loki aws gcp
96-observability-alloy aws gcp
97-observability-tempo aws gcp
98-observability-network-policies aws gcp
99-delivery-argo-rollouts aws gcp
100-delivery-network-policies aws gcp
101-observability-remediation aws gcp
CLOUDS

# Reads the ApplicationSets of a directory and the two cluster Secrets the dry runs printed. Every optional label is set to true, so the
# cloud label alone decides, and prints "OK|BAD <what>" for each ApplicationSet and for the annotations it reads.
cat > "$work/clouds.py" << 'PYEOF'
import json
import pathlib
import re
import sys

import yaml

apps, table, *secrets = sys.argv[1:]
clusters = {}
for path in secrets:
    meta = json.load(open(path, encoding="utf-8"))["metadata"]
    labels = {k: "true" if v == "false" else v for k, v in meta["labels"].items()}
    clusters[labels["platform.example/cloud"]] = (labels, meta["annotations"])
wanted = {line.split()[0]: line.split()[1:] for line in open(table, encoding="utf-8")}
seen = {}
ANNOTATION = r'index \.metadata\.annotations "platform\.example/([a-z0-9-]+)"'
OPTIONAL = r'default "" \(' + ANNOTATION + r'\)'
for path in sorted(pathlib.Path(apps).glob("*.yaml")):
    text = path.read_text(encoding="utf-8")
    doc = yaml.safe_load(text)
    if doc["kind"] != "ApplicationSet":
        continue
    selected = []
    for generator in doc["spec"]["generators"]:
        selector = generator["clusters"]["selector"]
        if set(selector) != {"matchLabels"}:
            print("BAD", path.stem, "uses a selector this test does not evaluate")
        for cloud, (labels, annotations) in sorted(clusters.items()):
            if all(labels.get(k) == v for k, v in selector.get("matchLabels", {}).items()):
                selected.append(cloud)
                read = set(re.findall(ANNOTATION, re.sub(OPTIONAL, "", text)))
                for key in sorted(k for k in read if "platform.example/" + k not in annotations):
                    print("BAD", path.stem, "reads the annotation", key, "which a", cloud, "cluster does not have")
    # An annotation with an empty default may be missing on a cluster, but not on all of them.
    for key in sorted(set(re.findall(OPTIONAL, text))):
        if not any("platform.example/" + key in clusters[cloud][1] for cloud in selected):
            print("BAD", path.stem, "reads the annotation", key, "which no cluster it selects has")
    seen[path.stem] = selected
for stem in sorted(set(seen) | set(wanted), key=lambda s: int(s.split("-")[0])):
    got, want = seen.get(stem), wanted.get(stem)
    state = "OK" if got == want else "BAD"
    print(state, stem, "selects", " and ".join(got or ["nothing"]), "" if got == want else "(expected %s)" % want)
PYEOF

if [ -z "$contract_py" ]; then
  echo "  skip  no Python with PyYAML found (installing yamllint provides it)"
else
  "$contract_py" "$work/clouds.py" platform/argocd/apps "$work/clouds.txt" "$work/secret-aws.json" "$work/secret-gcp.json" > "$work/clouds.out" 2>&1 \
    || bad "the ApplicationSet selectors cannot be evaluated: $(tail -1 "$work/clouds.out")"
  while read -r state text; do
    if [ "$state" = "OK" ]; then ok "$text"; else bad "$text"; fi
  done < "$work/clouds.out"
  check "every ApplicationSet was looked at" test "$(grep -c '^OK' "$work/clouds.out")" = "$(grep -l '^kind: ApplicationSet$' platform/argocd/apps/*.yaml | wc -l | tr -d ' ')"

  for app in 79-data 85-policy 98-observability 100-delivery; do
    check "$app-network-policies picks the rules by the cloud label and passes the control plane range, which may be missing" test "$(grep -c -F \
      -e "- 'values-{{ index .metadata.labels \"platform.example/cloud\" }}.yaml'" \
      -e "value: '{{ default \"\" (index .metadata.annotations \"platform.example/control-plane-cidr\") }}'" \
      "platform/argocd/apps/$app-network-policies.yaml")" = 2
  done

  # The check has to be able to fail, both ways, and for an annotation the bootstrap does not write.
  mkdir -p "$work/clouds-apps"
  cp platform/argocd/apps/*.yaml "$work/clouds-apps/"
  sed '/platform.example\/cloud: aws/d' platform/argocd/apps/50-aws-load-balancer-controller.yaml > "$work/clouds-apps/50-aws-load-balancer-controller.yaml"
  awk '{ print } /platform.example\/data: "true"/ { print "            platform.example/cloud: aws" }' platform/argocd/apps/75-data-postgres.yaml > "$work/clouds-apps/75-data-postgres.yaml"
  sed 's/default "" (\(index [^)]*control-plane-cidr"\))/\1/' platform/argocd/apps/79-data-network-policies.yaml > "$work/clouds-apps/79-data-network-policies.yaml"
  "$contract_py" "$work/clouds.py" "$work/clouds-apps" "$work/clouds.txt" "$work/secret-aws.json" "$work/secret-gcp.json" > "$work/clouds.out" 2>&1 || true
  check "an AWS-only ApplicationSet that selects a gcp cluster is found" grep -q '^BAD 50-aws-load-balancer-controller selects aws and gcp' "$work/clouds.out"
  check "and so is a cloud-agnostic one that leaves gcp out" grep -q '^BAD 75-data-postgres selects aws (' "$work/clouds.out"
  sed 's/control-plane-cidr") }}/control-plane-range") }}/' platform/argocd/apps/85-policy-network-policies.yaml > "$work/clouds-apps/85-policy-network-policies.yaml"
  "$contract_py" "$work/clouds.py" "$work/clouds-apps" "$work/clouds.txt" "$work/secret-aws.json" "$work/secret-gcp.json" > "$work/clouds-optional.out" 2>&1 || true
  check "an optional annotation that no cluster has is found" grep -q '^BAD 85-policy-network-policies reads the annotation control-plane-range which no cluster it selects has' "$work/clouds-optional.out"
  check "and an annotation only a gcp cluster has, read on every cluster" grep -q '^BAD 79-data-network-policies reads the annotation control-plane-cidr which a aws cluster does not have' "$work/clouds.out"
  check "and an annotation a gcp cluster does not have" grep -q '^BAD 50-aws-load-balancer-controller reads the annotation vpc-id which a gcp cluster does not have' "$work/clouds.out"
fi

echo "terraform-test.sh (local variable files)"

# A fake terraform that records the directory it is given, what is in it, and whether a relative module resolves.
tft="$work/terraform-test"
mkdir -p "$tft/bin" "$tft/tf/environments/local/tests" "$tft/tf/environments/clean/tests" "$tft/tf/modules/net"
cat > "$tft/bin/terraform" << 'FAKE'
#!/usr/bin/env bash
dir="${1#-chdir=}"
[ "$2" = test ] || exit 0
{
  echo "dir $dir"
  (cd "$dir" && find . -type f | sed 's/^/file /')
  [ ! -f "$dir/../../modules/net/main.tf" ] || echo "module found"
} >> "$FAKE_LOG"
exit "${FAKE_STATUS:-0}"
FAKE
chmod +x "$tft/bin/terraform"
echo 'x' | tee "$tft/tf/modules/net/main.tf" "$tft/tf/environments/clean/main.tf" "$tft/tf/environments/clean/tests/a.tftest.hcl" \
  "$tft/tf/environments/local/main.tf" "$tft/tf/environments/local/.terraform.lock.hcl" "$tft/tf/environments/local/terraform.tfvars.example" \
  "$tft/tf/environments/local/terraform.tfvars" "$tft/tf/environments/local/b.auto.tfvars" "$tft/tf/environments/local/tests/c.tfvars.json" \
  "$tft/tf/environments/local/tests/a.tftest.hcl" > /dev/null
tft_run() {
  # tft_run DIR [FAKE_STATUS]
  rc=0
  : > "$tft/log"
  FAKE_LOG="$tft/log" FAKE_STATUS="${2:-0}" PATH="$tft/bin:$PATH" ./scripts/terraform-test.sh "$tft/tf/environments/$1" > "$tft/out" 2>&1 || rc=$?
}
tft_run local
check "a directory with local variable files is tested" test "$rc" -eq 0 -a "$(grep -c '^dir ' "$tft/log")" = 1
check "without any variable file" test "$(grep -c 'tfvars$\|tfvars.json$' "$tft/log")" = 0
check "with the code, the lock file, the example and the tests" test "$(grep -c -e '^file ./main.tf$' -e '^file ./.terraform.lock.hcl$' -e '^file ./terraform.tfvars.example$' -e '^file ./tests/a.tftest.hcl$' "$tft/log")" = 4
check "and its relative modules resolve" grep -q '^module found$' "$tft/log"
check "the output says so" grep -q 'leaving out the local variable files' "$tft/out"
check "the variable files are still there" test -f "$tft/tf/environments/local/terraform.tfvars" -a -f "$tft/tf/environments/local/b.auto.tfvars" -a -f "$tft/tf/environments/local/tests/c.tfvars.json"
check "the copy is removed afterwards" test ! -e "$(sed -n 's/^dir //p' "$tft/log")"
tft_run local 1
check "a failing test in the copy fails the script" test "$rc" -ne 0
tft_run clean
check "a directory without them is tested in place" grep -qxF "dir $tft/tf/environments/clean" "$tft/log"

echo "chaos framework (scripts/chaos-tests.sh)"

chaos_log="$work/chaos-tests.log"
if ./scripts/chaos-tests.sh > "$chaos_log" 2>&1; then
  ok "the chaos framework tests pass ($(tail -1 "$chaos_log"))"
else
  bad "the chaos framework tests fail:"
  grep -E 'FAIL' "$chaos_log" | head -10 >&2 || true
fi

echo
echo "$passed passed, $failed failed"
[ "$failed" -eq 0 ]
