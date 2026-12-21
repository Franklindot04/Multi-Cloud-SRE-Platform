#!/usr/bin/env bash
# Offline checks for the metrics and logging stack under platform/observability and its Argo CD definitions.
#
#   1. helm lint, helm template and kubeconform for every chart and cloud (scripts/addons-check.sh), including the
#      optional persistent-volume values of the stack, plus yamllint; custom resources (Prometheus, ServiceMonitor,
#      PodMonitor) are validated against CRD schemas from a pinned commit of the datreeio CRDs-catalog
#   2. the Prometheus Operator CRDs the stack renders are present and well formed, and the Application syncs them with
#      ServerSideApply=true (kubeconform has no schema for the CustomResourceDefinition kind, so addons-check skips it)
#   3. the vendored charts are pinned: Chart.lock matches Chart.yaml, and the downloaded tarball matches the lock
#   4. contracts that a schema check cannot see (scripts/chart-contract-check.py), on the default render of each chart:
#        - the stack, the secrets chart and the collector meet the restricted Pod Security level that the
#          observability namespace enforces (node-exporter would not, which is why it is off)
#        - no persistent volume, Ingress, LoadBalancer or NodePort in the default profile, and the
#          persistent values really switch the volumes on
#        - Alertmanager is on with one replica, requests and limits and no volume, Prometheus sends its alerts to it, and
#          its configuration routes severity page and ticket to separate receivers (everything else to default), groups by
#          alertname, slo and service, has the two inhibitions and has only empty receivers (no URL, token or password)
#        - Grafana reads its admin account from the Secret grafana-admin and no password is rendered anywhere
#        - the Prometheus, Loki and Tempo data sources have fixed uids; the Loki derived field links to Tempo and its
#          regular expression finds the trace id in a log line in the format of each service (and in no other line);
#          the Tempo trace-to-logs link points at Loki; the Alertmanager data source has a fixed uid; no service graph or
#          node graph is on
#        - the collector image is pinned by digest
#        - Loki is single tenant with the TSDB index (schema v13), filesystem storage and retention on; Alloy reads
#          logs only through the Kubernetes API from the shop and data namespaces, turns no log field into a label and
#          cannot read Secrets; both meet the restricted level, render no claim, hostPath volume or Ingress by default,
#          and values-persistent.yaml of Loki really switches its volume on
#        - every pod of the stack, its operator and its hook Job use the class platform-observability, which ranks below the services
#        - Tempo is single tenant with local storage, at most 72h of retention and only the OTLP receivers, with no
#          metrics generator; it meets the restricted level, renders no claim by default, and its values-persistent.yaml
#          really switches its volume on
#        - the SLO rules (PrometheusRule "slo" in the monitors chart) have, for every SLO, the recording rules for every
#          window and the four multi-window burn-rate alerts with their thresholds, the low-traffic guard, severity,
#          annotations and a runbook link; they use only metrics the service code defines, leave the operational routes
#          and client errors out, and use a histogram threshold that is a bucket boundary
#        - the secrets chart renders an ordinary resource and its Job is not a Helm hook
#        - everything every chart renders is allowed by the platform-observability AppProject
#        - every Grafana dashboard is valid JSON with a unique uid and title, uses the data source variable and no
#          fixed data source uid, is held by a ConfigMap that carries the label the Grafana sidecar selects, and
#          uses only metric names confirmed in the service code, the vendored CloudNativePG chart, the vendored
#          stack chart, platform/observability/dashboards/confirmed-upstream.txt or the recording rules the monitors
#          chart renders; Loki panels use only the log
#          stream labels and the level, and no selector can match the empty value
#   5. the OpenTelemetry Collector configuration passes `validate` of the pinned image, the Loki configuration passes
#      -verify-config and the Alloy configuration passes `validate` of the images the charts deploy, and the LogQL of
#      the dashboards is run against a Loki container with sample lines (JSON with a lower-case level, JSON with an
#      upper-case level, plain text) and must parse and return what is expected (needs a running Docker; the
#      collector image is pulled by digest, the other two by the tag the chart sets; the Loki container is removed
#      afterwards); Tempo has no verify option, so its configuration is checked by starting it, and a trace sent to a collector with the chart's
#      configuration is found in a Tempo that runs with a read-only root filesystem (scripts/trace-check.py)
#      the SLO rules are checked and their unit tests are run with promtool from the Prometheus image the stack deploys
#      (`promtool check rules --lint-fatal`, then `promtool test rules` on monitors/tests/slo-rules.test.yaml)
#      the Alertmanager configuration passes `amtool check-config` and `amtool config routes test` (page, ticket and
#      other alerts go to their receivers), and an Alertmanager started from the image the stack deploys, with that
#      configuration, a read-only root filesystem and no capabilities, receives six test alerts through its API
#      (scripts/alertmanager-check.py): they go to the right receivers and the inhibitions hide what they should
#      the delivery rules (aborted, degraded and paused rollouts, failed analysis runs, the controller) are linted and unit tested the same way
#      the platform rules (crash loops, Argo CD syncs and health, Alertmanager deliveries) are linted and unit tested the same way
#      the two queries of the canary analysis (deploy/helm/service, rollout mode) are run by promtool against synthetic series: all good,
#      canary failing, canary slow and four kinds of no traffic, and the tests are shown to fail on a broken query; the address the
#      analysis queries is the Prometheus Service the stack renders
#      the remediation route (values-remediation-true.yaml of the stack) passes amtool check-config, and amtool sends every assist
#      alert of docs/remediation/catalogue.md to the receiver remediation as well as to its page or ticket receiver, and every other
#      alert only to the receiver it had before
#   6. shellcheck on the scripts, through scripts/shellcheck.sh (same flags and version as CI)
#
# The remediation service (platform/observability/remediation, docs/adr/0030-automated-remediation.md) is covered in step 4 too:
# its chart meets the restricted level, renders no volume or Ingress, fits the AppProject and uses the observability class; its
# RBAC is exactly the ADR's (remediation-rbac); the stack rendered with values-remediation-true.yaml has the remediation receiver
# and route and is otherwise the same as without it (alertmanager-remediation); values-remediation-false.yaml changes nothing.
#
# Tools that are not installed are skipped with a message. Nothing is installed in a cluster.
#
# Environment: see scripts/addons-check.sh (EKS_KUBERNETES_VERSION, GKE_KUBERNETES_VERSION, CRD_CATALOG_REF)
set -euo pipefail

case "${1:-}" in
  -h | --help)
    echo "Usage: $0"
    exit 0
    ;;
esac

cd "$(dirname "${BASH_SOURCE[0]}")/.."
have() { command -v "$1" > /dev/null 2>&1; }
status=0

root="platform/observability"
project="platform/argocd/bootstrap/appproject-platform-observability.yaml"
namespace="observability"
stack="$root/kube-prometheus-stack"

# --- 1. charts and yamllint ---

echo "==> charts"
./scripts/addons-check.sh "$root" || status=1

if ! have helm; then
  echo "helm not installed; skipping the CRD, pinning, contract and collector checks"
  echo "==> shellcheck"
  ./scripts/shellcheck.sh || status=1
  exit "$status"
fi

work="$(mktemp -d)"
logql_container=""
trace_containers=""
trace_network=""
# shellcheck disable=SC2329 # called by the trap below
cleanup() {
  rm -rf "$work"
  [ -z "$logql_container" ] || docker rm -f "$logql_container" > /dev/null 2>&1 || true
  # shellcheck disable=SC2086 # a list of container names, none of which has a space
  [ -z "$trace_containers" ] || docker rm -f $trace_containers > /dev/null 2>&1 || true
  [ -z "$trace_network" ] || docker network rm "$trace_network" > /dev/null 2>&1 || true
  [ -z "${am_container:-}" ] || docker rm -f "$am_container" > /dev/null 2>&1 || true
}
trap cleanup EXIT
export HELM_CONFIG_HOME="$work/config" HELM_CACHE_HOME="$work/cache" HELM_DATA_HOME="$work/data"

# The tarballs under charts/ are downloaded, not committed; fetch them from the pinned lock files.
build_dependencies() {
  local dir="$1" repo
  grep -q '^dependencies:' "$dir/Chart.yaml" || return 0
  while IFS= read -r repo; do
    helm repo add "r$(printf '%s' "$repo" | cksum | cut -d' ' -f1)" "$repo" > /dev/null
  done < <(sed -n 's/^ *repository: *//p' "$dir/Chart.yaml")
  helm dependency build "$dir" > /dev/null
}
build_dependencies "$stack" || status=1
build_dependencies "$root/loki" || status=1
build_dependencies "$root/alloy" || status=1
build_dependencies "$root/tempo" || status=1
# The dashboards are checked against the metric names in the vendored CloudNativePG chart, so that one is fetched too.
build_dependencies "platform/data/cloudnative-pg" || status=1

# --- 2. the operator's CRDs ---

# kubeconform has no schema for the CustomResourceDefinition kind (neither the default location nor the catalog has
# one), so addons-check skips it. The CRDs the stack renders are checked here instead, by scripts/chart-contract-check.py
# crds: the ones the platform relies on exist, each has one storage version and a schema, and the Application that
# deploys them syncs with ServerSideApply=true. The custom resources themselves (Prometheus, ServiceMonitor, PodMonitor)
# are validated against the catalog schemas in step 1.
echo "==> Prometheus Operator CRDs"
crd_py="$(./scripts/python-with-yaml.sh)" || crd_py=""
if [ -z "$crd_py" ]; then
  echo "no Python with PyYAML found (installing yamllint provides it); the CRD check fails without it"
  status=1
else
  helm template kube-prometheus-stack "$stack" --namespace "$namespace" -f "$stack/values.yaml" --include-crds > "$work/stack-crds.yaml" || status=1
  echo "    the stack renders $(grep -c '^kind: CustomResourceDefinition$' "$work/stack-crds.yaml" || true) CRDs"
  "$crd_py" scripts/chart-contract-check.py crds kube-prometheus-stack platform/argocd/apps/91-observability-stack.yaml < "$work/stack-crds.yaml" || status=1
fi

# --- 3. the pinned chart ---

echo "==> vendored chart pinning"
if [ -f "$stack/Chart.lock" ]; then
  want="$(sed -n 's/^    version: *//p' "$stack/Chart.yaml")"
  have_lock="$(sed -n 's/^  version: *//p' "$stack/Chart.lock")"
  if [ "$want" = "$have_lock" ] && [ -n "$want" ]; then
    echo "    Chart.yaml and Chart.lock both pin kube-prometheus-stack $want"
  else
    echo "    FAIL Chart.yaml pins '$want' but Chart.lock has '$have_lock'; run helm dependency update"
    status=1
  fi
  if [ -f "$stack/charts/kube-prometheus-stack-$want.tgz" ]; then
    echo "    the downloaded tarball is kube-prometheus-stack-$want.tgz"
  else
    echo "    FAIL charts/kube-prometheus-stack-$want.tgz is missing after helm dependency build"
    status=1
  fi
  if helm dependency list "$stack" | awk 'NR > 1 && NF > 0 && $NF != "ok" { bad = 1 } END { exit bad }'; then
    echo "    helm dependency list reports every dependency as ok"
  else
    echo "    FAIL helm dependency list reports a dependency that is not ok"
    helm dependency list "$stack"
    status=1
  fi
else
  echo "    FAIL $stack/Chart.lock is missing"
  status=1
fi

for chart in loki alloy tempo; do
  dir="$root/$chart"
  want_chart="$(sed -n 's/^    version: *//p' "$dir/Chart.yaml")"
  have_chart="$(sed -n 's/^  version: *//p' "$dir/Chart.lock" 2> /dev/null || true)"
  if [ -n "$want_chart" ] && [ "$want_chart" = "$have_chart" ]; then
    echo "    Chart.yaml and Chart.lock both pin $chart $want_chart"
  else
    echo "    FAIL $dir: Chart.yaml pins '$want_chart' but Chart.lock has '$have_chart'; run helm dependency update"
    status=1
  fi
  if [ ! -f "$dir/charts/$chart-$want_chart.tgz" ]; then
    echo "    FAIL $dir/charts/$chart-$want_chart.tgz is missing after helm dependency build"
    status=1
  fi
  if ! helm dependency list "$dir" | awk 'NR > 1 && NF > 0 && $NF != "ok" { bad = 1 } END { exit bad }'; then
    echo "    FAIL helm dependency list reports a dependency of $dir that is not ok"
    status=1
  fi
done

# --- 4. contracts ---

echo "==> chart contracts"
contract_py="$(./scripts/python-with-yaml.sh)" || contract_py=""
if [ -z "$contract_py" ]; then
  echo "no Python with PyYAML found (installing yamllint provides it); the contract checks fail without it"
  status=1
else
  contract() {
    # contract CHECK LABEL FILE [EXTRA...]: run one check on a rendered file and count it.
    local check="$1" label="$2" file="$3"
    shift 3
    contracts=$((contracts + 1))
    "$contract_py" scripts/chart-contract-check.py "$check" "$label" "$@" < "$file" || status=1
  }
  contracts=0
  render() {
    # render NAME DIR [HELM ARGS...] > file
    local name="$1" dir="$2"
    shift 2
    helm template "$name" "$dir" --namespace "$namespace" "$@"
  }

  render kube-prometheus-stack "$stack" -f "$stack/values.yaml" --include-crds > "$work/stack.yaml" || status=1
  render kube-prometheus-stack "$stack" -f "$stack/values.yaml" -f "$stack/values-persistent.yaml" --include-crds > "$work/stack-persistent.yaml" || status=1
  render observability-secrets "$root/secrets" > "$work/secrets.yaml" || status=1
  render otel-collector "$root/otel-collector" > "$work/collector.yaml" || status=1
  render observability-monitors "$root/monitors" > "$work/monitors.yaml" || status=1
  for cloud in aws gcp; do
    render observability-network-policies "$root/network-policies" -f "$root/network-policies/values-$cloud.yaml" \
      -f "$root/network-policies/ci/$cloud-params.yaml" > "$work/network-policies-$cloud.yaml" || status=1
  done
  render kube-prometheus-stack "$stack" -f "$stack/values.yaml" -f "$stack/values-remediation-true.yaml" --include-crds > "$work/stack-remediation.yaml" || status=1
  render kube-prometheus-stack "$stack" -f "$stack/values.yaml" -f "$stack/values-remediation-false.yaml" --include-crds > "$work/stack-remediation-false.yaml" || status=1
  render remediation "$root/remediation" -f "$root/remediation/values.yaml" -f "$root/remediation/ci/aws-params.yaml" > "$work/remediation.yaml" || status=1
  # The render Argo CD makes: the value files of the ApplicationSet, in its order, from the chart's directory, with the real images.yaml. A file
  # listed after images.yaml that sets the image again (the chart's own values.yaml) would empty the registry and fail here.
  appset_files=()
  while IFS= read -r f; do appset_files+=(-f "$root/remediation/$f"); done < <("$contract_py" -c 'import sys, yaml
for f in yaml.safe_load(open(sys.argv[1]))["spec"]["template"]["spec"]["source"]["helm"]["valueFiles"]:
    print(f)' platform/argocd/apps/101-observability-remediation.yaml)
  registry="$(sed -n 's/^  registry: *//p' deploy/helm/values/images.yaml | head -1)"
  if render remediation "$root/remediation" "${appset_files[@]}" > "$work/remediation-appset.yaml" 2> "$work/remediation-appset.err" \
    && grep -q "image: \"\{0,1\}$registry/remediation:" "$work/remediation-appset.yaml"; then
    echo "    the remediation chart renders with the value files of its ApplicationSet, and its image is from $registry"
  else
    echo "    FAIL the remediation chart does not render with the value files of its ApplicationSet, or its image is not from images.yaml"
    cat "$work/remediation-appset.err"
    status=1
  fi

  for check in restricted ephemeral grafana-admin alertmanager; do contract "$check" "kube-prometheus-stack" "$work/stack.yaml"; done
  contract project-fit "kube-prometheus-stack" "$work/stack.yaml" "$project" "$namespace"
  contract restricted "kube-prometheus-stack + values-persistent.yaml" "$work/stack-persistent.yaml"
  contract grafana-admin "kube-prometheus-stack + values-persistent.yaml" "$work/stack-persistent.yaml"
  contract alertmanager "kube-prometheus-stack + values-persistent.yaml" "$work/stack-persistent.yaml"
  contract project-fit "kube-prometheus-stack + values-persistent.yaml" "$work/stack-persistent.yaml" "$project" "$namespace"
  contract grafana-datasources "kube-prometheus-stack" "$work/stack.yaml"
  # The remediation route: the same configuration plus one receiver and one route first, only where the label picks the file.
  contract alertmanager-remediation "kube-prometheus-stack + values-remediation-true.yaml" "$work/stack-remediation.yaml" "$work/stack.yaml"
  contract restricted "kube-prometheus-stack + values-remediation-true.yaml" "$work/stack-remediation.yaml"
  contract project-fit "kube-prometheus-stack + values-remediation-true.yaml" "$work/stack-remediation.yaml" "$project" "$namespace"
  if cmp -s "$work/stack.yaml" "$work/stack-remediation-false.yaml"; then
    echo "    values-remediation-false.yaml renders the stack unchanged"
  else
    echo "    FAIL values-remediation-false.yaml changes the render of the stack; it must change nothing"
    status=1
  fi
  contracts=$((contracts + 1))
  # The remediation service: restricted, nothing persistent, inside the AppProject, and the RBAC of the ADR exactly.
  for check in restricted ephemeral hooks; do contract "$check" "remediation" "$work/remediation.yaml"; done
  contract project-fit "remediation" "$work/remediation.yaml" "$project" "$namespace"
  contract remediation-rbac "remediation" "$work/remediation.yaml" docs/adr/0030-automated-remediation.md
  # The persistent values must switch the volumes on, or the documented option does nothing.
  if "$contract_py" scripts/chart-contract-check.py ephemeral persistent < "$work/stack-persistent.yaml" > /dev/null; then
    echo "    FAIL values-persistent.yaml does not render any persistent storage"
    status=1
  fi
  contracts=$((contracts + 1))

  contract hooks "observability-secrets" "$work/secrets.yaml"
  contract secret-jobs "observability-secrets" "$work/secrets.yaml"
  contract restricted "observability-secrets" "$work/secrets.yaml"
  contract project-fit "observability-secrets" "$work/secrets.yaml" "$project" "$namespace"

  for check in restricted ephemeral digest-pinned; do contract "$check" "otel-collector" "$work/collector.yaml"; done
  contract project-fit "otel-collector" "$work/collector.yaml" "$project" "$namespace"

  contract project-fit "observability-monitors" "$work/monitors.yaml" "$project" "$namespace"
  contract scaling-rules "observability-monitors" "$work/monitors.yaml" docs/runbooks/alerts.md
  contract delivery-rules "observability-monitors" "$work/monitors.yaml" docs/runbooks/progressive-delivery.md
  contract platform-rules "observability-monitors" "$work/monitors.yaml" docs/runbooks/alerts.md
  for cloud in aws gcp; do
    contract project-fit "observability-network-policies [$cloud]" "$work/network-policies-$cloud.yaml" "$project" "$namespace"
    contract network-policies "observability-network-policies [$cloud]" "$work/network-policies-$cloud.yaml" "$cloud"
    contract hooks "observability-network-policies [$cloud]" "$work/network-policies-$cloud.yaml"
  done
  contract slo-rules "observability-monitors" "$work/monitors.yaml" apps/gateway apps/notifier apps/orders

  render loki "$root/loki" -f "$root/loki/values.yaml" > "$work/loki.yaml" || status=1
  render loki "$root/loki" -f "$root/loki/values.yaml" -f "$root/loki/values-persistent.yaml" > "$work/loki-persistent.yaml" || status=1
  render alloy "$root/alloy" -f "$root/alloy/values.yaml" > "$work/alloy.yaml" || status=1
  render tempo "$root/tempo" -f "$root/tempo/values.yaml" > "$work/tempo.yaml" || status=1
  render tempo "$root/tempo" -f "$root/tempo/values.yaml" -f "$root/tempo/values-persistent.yaml" > "$work/tempo-persistent.yaml" || status=1
  for check in restricted ephemeral loki; do contract "$check" "loki" "$work/loki.yaml"; done
  contract project-fit "loki" "$work/loki.yaml" "$project" "$namespace"
  for check in restricted loki; do contract "$check" "loki + values-persistent.yaml" "$work/loki-persistent.yaml"; done
  contract project-fit "loki + values-persistent.yaml" "$work/loki-persistent.yaml" "$project" "$namespace"
  # The persistent values must switch the volume on, or the documented option does nothing.
  if "$contract_py" scripts/chart-contract-check.py ephemeral persistent < "$work/loki-persistent.yaml" > /dev/null; then
    echo "    FAIL the Loki values-persistent.yaml does not render any persistent storage"
    status=1
  fi
  contracts=$((contracts + 1))
  for check in restricted ephemeral tempo; do contract "$check" "tempo" "$work/tempo.yaml"; done
  contract project-fit "tempo" "$work/tempo.yaml" "$project" "$namespace"
  for check in restricted tempo; do contract "$check" "tempo + values-persistent.yaml" "$work/tempo-persistent.yaml"; done
  contract project-fit "tempo + values-persistent.yaml" "$work/tempo-persistent.yaml" "$project" "$namespace"
  # The persistent values must switch the volume on, or the documented option does nothing.
  if "$contract_py" scripts/chart-contract-check.py ephemeral persistent < "$work/tempo-persistent.yaml" > /dev/null; then
    echo "    FAIL the Tempo values-persistent.yaml does not render any persistent storage"
    status=1
  fi
  contracts=$((contracts + 1))
  for check in restricted ephemeral alloy; do contract "$check" "alloy" "$work/alloy.yaml"; done
  contract project-fit "alloy" "$work/alloy.yaml" "$project" "$namespace"

  # Every pod of the stack ranks below the services (platform-apps) with the class platform-observability: the services scale out
  # without waiting for the stack, and the stack is what goes when a node is short of room.
  contract priority "kube-prometheus-stack" "$work/stack.yaml" platform-observability
  contract priority "kube-prometheus-stack + values-persistent.yaml" "$work/stack-persistent.yaml" platform-observability
  contract priority "observability-secrets" "$work/secrets.yaml" platform-observability
  contract priority "otel-collector" "$work/collector.yaml" platform-observability
  contract priority "loki" "$work/loki.yaml" platform-observability
  contract priority "loki + values-persistent.yaml" "$work/loki-persistent.yaml" platform-observability
  contract priority "alloy" "$work/alloy.yaml" platform-observability
  contract priority "tempo" "$work/tempo.yaml" platform-observability
  contract priority "tempo + values-persistent.yaml" "$work/tempo-persistent.yaml" platform-observability
  contract priority "remediation" "$work/remediation.yaml" platform-observability

  render observability-dashboards "$root/dashboards" > "$work/dashboards.yaml" || status=1
  contract project-fit "observability-dashboards" "$work/dashboards.yaml" "$project" "$namespace"
  cnpg_chart=""
  for f in platform/data/cloudnative-pg/charts/cloudnative-pg-*.tgz; do cnpg_chart="$f"; done
  if [ ! -f "$cnpg_chart" ]; then
    echo "    FAIL the vendored CloudNativePG chart tarball is missing, so the dashboards' metric names cannot be checked"
    status=1
  else
    contract dashboards "observability-dashboards" "$work/dashboards.yaml" "$root/dashboards/files" "$stack/values.yaml" \
      apps "$cnpg_chart" "$stack/charts/kube-prometheus-stack-$want.tgz" "$root/dashboards/confirmed-upstream.txt" "$work/monitors.yaml"
  fi
  echo "    ran $contracts contract check(s)"
fi

# --- 5. collector configuration ---

echo "==> Collector, Loki and Alloy configuration"
if have docker && docker info > /dev/null 2>&1 && [ -n "$contract_py" ]; then
  collector="$root/otel-collector"
  image="$(helm template otel-collector "$collector" --namespace "$namespace" | sed -n 's/^ *image: *//p' | head -1)"
  mkdir -p "$work/collector-config"
  helm template otel-collector "$collector" --namespace "$namespace" -s templates/configmap.yaml \
    | "$contract_py" -c 'import sys, yaml; print(next(yaml.safe_load_all(sys.stdin))["data"]["config.yaml"], end="")' > "$work/collector-config/config.yaml"
  if docker run --rm -e MY_POD_IP=localhost -v "$work/collector-config:/etc/otelcol:ro" "$image" validate --config=/etc/otelcol/config.yaml > /dev/null 2> "$work/validate.err"; then
    echo "    the configuration is valid for $image"
  else
    echo "    FAIL the configuration is not valid for $image"
    cat "$work/validate.err"
    status=1
  fi
  # Loki and Alloy: the configuration the chart renders, checked by the image the chart deploys.
  loki_image="$(helm template loki "$root/loki" --namespace "$namespace" | sed -n 's/^ *image: *//p' | head -1)"
  mkdir -p "$work/loki-config"
  helm template loki "$root/loki" --namespace "$namespace" -s charts/loki/templates/config.yaml \
    | "$contract_py" -c 'import sys, yaml; print(next(yaml.safe_load_all(sys.stdin))["data"]["config.yaml"], end="")' > "$work/loki-config/config.yaml"
  if docker run --rm -v "$work/loki-config:/etc/loki/config:ro" "$loki_image" -config.file=/etc/loki/config/config.yaml -verify-config > /dev/null 2> "$work/loki-verify.err"; then
    echo "    the Loki configuration is valid for $loki_image"
  else
    echo "    FAIL the Loki configuration is not valid for $loki_image"
    cat "$work/loki-verify.err"
    status=1
  fi
  # The LogQL of the dashboards, run against that Loki with sample lines (scripts/logql-check.py).
  mkdir -p "$work/loki-runtime"
  : > "$work/loki-runtime/runtime-config.yaml"
  logql_container="observability-check-loki-$$"
  if docker run -d --rm --name "$logql_container" -p 127.0.0.1::3100 --tmpfs /var/loki:uid=10001 \
    -v "$work/loki-config:/etc/loki/config:ro" -v "$work/loki-runtime:/etc/loki/runtime-config:ro" \
    "$loki_image" -config.file=/etc/loki/config/config.yaml -target=all > /dev/null 2> "$work/logql.err"; then
    loki_port="$(docker port "$logql_container" 3100/tcp | head -1 | sed 's/.*://')"
    if "$contract_py" scripts/logql-check.py "http://127.0.0.1:$loki_port" "$root/dashboards/files" > "$work/logql.out" 2>&1; then
      echo "    the dashboards' LogQL parses and returns the expected lines on $loki_image"
      sed -n 's/^    ran /    ran /p' "$work/logql.out"
    else
      echo "    FAIL the dashboards' LogQL against $loki_image"
      cat "$work/logql.out"
      status=1
    fi
    docker rm -f "$logql_container" > /dev/null 2>&1 || true
    logql_container=""
  else
    echo "    FAIL could not start Loki to run the dashboards' LogQL"
    cat "$work/logql.err"
    logql_container=""
    status=1
  fi
  # Tempo: the configuration the chart renders, which the image the chart deploys must accept when it starts, and the trace path of this
  # profile: a trace sent to a collector configured as the chart configures it (with the Tempo address swapped for the
  # test container) is found in a Tempo that runs with a read-only root filesystem and the same configuration.
  tempo_image="$(helm template tempo "$root/tempo" --namespace "$namespace" | sed -n 's/^ *image: *//p' | head -1)"
  mkdir -p "$work/tempo-config" "$work/collector-trace-config"
  helm template tempo "$root/tempo" --namespace "$namespace" -s charts/tempo/templates/configmap-tempo.yaml \
    | "$contract_py" -c 'import sys, yaml; print(next(yaml.safe_load_all(sys.stdin))["data"]["tempo.yaml"], end="")' > "$work/tempo-config/tempo.yaml"
  helm template tempo "$root/tempo" --namespace "$namespace" -s charts/tempo/templates/configmap-tempo.yaml \
    | "$contract_py" -c 'import sys, yaml; print(next(yaml.safe_load_all(sys.stdin))["data"]["overrides.yaml"], end="")' > "$work/tempo-config/overrides.yaml"
  helm template otel-collector "$collector" --namespace "$namespace" --set tempo.endpoint=tempo-check:4317 -s templates/configmap.yaml \
    | "$contract_py" -c 'import sys, yaml; print(next(yaml.safe_load_all(sys.stdin))["data"]["config.yaml"], end="")' > "$work/collector-trace-config/config.yaml"
  trace_network="observability-check-net-$$"
  trace_containers="tempo-check collector-check-$$"
  if docker network create "$trace_network" > /dev/null 2> "$work/trace.err" \
    && docker run -d --rm --name tempo-check --network "$trace_network" --network-alias tempo-check --read-only --tmpfs /var/tempo:uid=10001 \
      --cap-drop ALL --security-opt no-new-privileges --user 10001:10001 -p 127.0.0.1::3200 \
      -v "$work/tempo-config:/conf:ro" "$tempo_image" -config.file=/conf/tempo.yaml -mem-ballast-size-mbs=0 > /dev/null 2>> "$work/trace.err" \
    && docker run -d --rm --name "collector-check-$$" --network "$trace_network" --read-only --cap-drop ALL \
      --security-opt no-new-privileges -e MY_POD_IP=0.0.0.0 -p 127.0.0.1::4318 \
      -v "$work/collector-trace-config:/etc/otelcol:ro" "$image" --config=/etc/otelcol/config.yaml > /dev/null 2>> "$work/trace.err"; then
    tempo_port="$(docker port tempo-check 3200/tcp | head -1 | sed 's/.*://')"
    collector_port="$(docker port "collector-check-$$" 4318/tcp | head -1 | sed 's/.*://')"
    if "$contract_py" scripts/trace-check.py "http://127.0.0.1:$tempo_port" "http://127.0.0.1:$collector_port" > "$work/trace.out" 2>&1; then
      echo "    the Tempo configuration is accepted by $tempo_image, and a trace sent to the collector is found in it"
    else
      echo "    FAIL the trace path from the collector to Tempo"
      cat "$work/trace.out"
      docker logs tempo-check 2>&1 | tail -15
      docker logs "collector-check-$$" 2>&1 | tail -15
      status=1
    fi
  else
    echo "    FAIL could not start Tempo and the collector to run the trace check"
    cat "$work/trace.err"
    status=1
  fi
  # shellcheck disable=SC2086 # a list of container names, none of which has a space
  docker rm -f $trace_containers > /dev/null 2>&1 || true
  trace_containers=""
  docker network rm "$trace_network" > /dev/null 2>&1 || true
  trace_network=""
  # Alertmanager: the configuration the stack renders, checked by amtool of the image the stack deploys, and then used by
  # a running Alertmanager (read-only root filesystem, no capabilities, a non-root user) that is sent six test alerts.
  am_image="$(sed -n 's/^ *image: *"\{0,1\}\(quay\.io\/prometheus\/alertmanager:[^" ]*\)"\{0,1\} *$/\1/p' "$work/stack.yaml" | head -1)"
  if [ -z "$am_image" ]; then
    echo "    FAIL could not find the Alertmanager image in the rendered stack, so its configuration cannot be tested"
    status=1
  else
    mkdir -p "$work/am"
    "$contract_py" -c 'import base64, sys, yaml
yaml.SafeLoader.add_constructor("tag:yaml.org,2002:value", lambda loader, node: loader.construct_scalar(node))
for d in yaml.safe_load_all(sys.stdin):
    if d and d.get("kind") == "Secret" and d["metadata"]["name"].startswith("alertmanager-"):
        sys.stdout.write(base64.b64decode(d["data"]["alertmanager.yaml"]).decode())' < "$work/stack.yaml" > "$work/am/alertmanager.yaml"
    amtool() { docker run --rm --entrypoint /bin/amtool -v "$work/am:/c:ro" "$am_image" "$@"; }
    if amtool check-config /c/alertmanager.yaml > "$work/amtool-check.out" 2>&1; then
      echo "    amtool check-config: $(sed -n 's/^ *- //p' "$work/amtool-check.out" | tr '\n' ',' | sed 's/,$//; s/,/, /g') in $am_image"
    else
      echo "    FAIL amtool check-config on the Alertmanager configuration"
      cat "$work/amtool-check.out"
      status=1
    fi
    # route_test RECEIVER LABEL=VALUE...: the labels must resolve to exactly that receiver.
    route_test() {
      local want="$1"
      shift
      if amtool config routes test --config.file=/c/alertmanager.yaml --verify.receivers="$want" "$@" > "$work/amtool-route.out" 2>&1; then
        echo "    routing: $* -> $want"
      else
        echo "    FAIL routing: $* should go to $want"
        cat "$work/amtool-route.out"
        status=1
      fi
    }
    route_test page severity=page alertname=SLOBurnRatePageFast slo=gateway-availability service=gateway
    route_test ticket severity=ticket alertname=SLOBurnRateTicketSlow slo=notifier-delivery service=notifier
    route_test default severity=warning alertname=SomethingElse
    route_test default alertname=NoSeverity
    # The remediation route, with values-remediation-true.yaml: each assist alert of the catalogue goes to the service and still to
    # its page or ticket receiver; each never alert goes only where it went before.
    "$contract_py" -c 'import base64, sys, yaml
yaml.SafeLoader.add_constructor("tag:yaml.org,2002:value", lambda loader, node: loader.construct_scalar(node))
for d in yaml.safe_load_all(sys.stdin):
    if d and d.get("kind") == "Secret" and d["metadata"]["name"].startswith("alertmanager-"):
        sys.stdout.write(base64.b64decode(d["data"]["alertmanager.yaml"]).decode())' < "$work/stack-remediation.yaml" > "$work/am/alertmanager-remediation.yaml"
    if amtool check-config /c/alertmanager-remediation.yaml > "$work/amtool-check.out" 2>&1; then
      echo "    amtool check-config with the remediation route: $(sed -n 's/^ *- //p' "$work/amtool-check.out" | tr '\n' ',' | sed 's/,$//; s/,/, /g')"
    else
      echo "    FAIL amtool check-config on the configuration with the remediation route"
      cat "$work/amtool-check.out"
      status=1
    fi
    remediation_routes=0
    # The summary table of the catalogue: name, severity and verdict of each alert.
    # shellcheck disable=SC2016 # the backquotes are the Markdown code marks of the table, not a command
    catalogue_rows='s/^| `\([A-Za-z]*\)` | \([a-z]*\) | \([a-z]*\) |.*/\1 \2 \3/p'
    while read -r alert severity verdict; do
      want="$severity"
      [ "$verdict" != "assist" ] || want="remediation,$severity"
      if amtool config routes test --config.file=/c/alertmanager-remediation.yaml --verify.receivers="$want" \
        alertname="$alert" severity="$severity" service=orders namespace=shop > "$work/amtool-route.out" 2>&1; then
        remediation_routes=$((remediation_routes + 1))
      else
        echo "    FAIL routing with the remediation route: $alert ($verdict, $severity) should go to $want"
        cat "$work/amtool-route.out"
        status=1
      fi
    done < <(sed -n "$catalogue_rows" docs/remediation/catalogue.md)
    if [ "$remediation_routes" -ne 22 ]; then
      echo "    FAIL expected 22 alerts of the catalogue to route as their verdict says, $remediation_routes did"
      status=1
    else
      echo "    routing with the remediation route: the 17 assist alerts also go to remediation, the 5 others do not"
    fi
    if amtool config routes test --config.file=/c/alertmanager-remediation.yaml --verify.receivers=default alertname=SomethingElse severity=warning > "$work/amtool-route.out" 2>&1; then
      echo "    routing with the remediation route: an alert outside the catalogue -> default"
    else
      echo "    FAIL routing with the remediation route: an alert outside the catalogue should go to default only"
      cat "$work/amtool-route.out"
      status=1
    fi
    am_container="observability-check-am-$$"
    if docker run -d --rm --name "$am_container" -p 127.0.0.1::9093 --read-only --tmpfs /alertmanager --cap-drop ALL \
      --security-opt no-new-privileges --user 65534:65534 -v "$work/am:/c:ro" "$am_image" \
      --config.file=/c/alertmanager.yaml --storage.path=/alertmanager --cluster.listen-address= > /dev/null 2> "$work/am-run.err"; then
      am_port="$(docker port "$am_container" 9093/tcp | head -1 | sed 's/.*://')"
      if "$contract_py" scripts/alertmanager-check.py "http://127.0.0.1:$am_port" > "$work/am-live.out" 2>&1; then
        sed -n 's/^    sent /    Alertmanager: sent /p' "$work/am-live.out"
      else
        echo "    FAIL the test alerts did not go where they should in $am_image"
        cat "$work/am-live.out"
        docker logs "$am_container" 2>&1 | tail -10
        status=1
      fi
      docker rm -f "$am_container" > /dev/null 2>&1 || true
    else
      echo "    FAIL could not start Alertmanager to run the routing and inhibition check"
      cat "$work/am-run.err"
      status=1
    fi
  fi
  # The SLO rules: promtool from the Prometheus image the stack deploys lints the rules and runs the unit tests.
  # The rules are the spec of the PrometheusRule "slo" that the monitors chart renders; the tests sit next to the
  # chart and list the rule file by the name it gets here.
  prom_image="$(sed -n 's/^ *image: *"\{0,1\}\(quay\.io\/prometheus\/prometheus:[^" ]*\)"\{0,1\} *$/\1/p' "$work/stack.yaml" | head -1)"
  if [ -z "$prom_image" ]; then
    echo "    FAIL could not find the Prometheus image in the rendered stack, so the SLO rules cannot be tested"
    status=1
  else
    mkdir -p "$work/slo"
    "$contract_py" -c 'import sys, yaml
for d in yaml.safe_load_all(sys.stdin):
    if d and d.get("kind") == "PrometheusRule" and d["metadata"]["name"] == "slo":
        yaml.safe_dump({"groups": d["spec"]["groups"]}, sys.stdout, sort_keys=False, width=250)' < "$work/monitors.yaml" > "$work/slo/slo-rules.yaml"
    cp "$root/monitors/tests/slo-rules.test.yaml" "$work/slo/"
    promtool="docker run --rm --entrypoint /bin/promtool -v $work/slo:/slo -w /slo $prom_image"
    # shellcheck disable=SC2086 # the command is a fixed word list
    if $promtool check rules --lint-fatal slo-rules.yaml > "$work/promtool-check.out" 2>&1; then
      echo "    promtool check rules: $(sed -n 's/^ *SUCCESS: *//p' "$work/promtool-check.out" | head -1) in $prom_image"
    else
      echo "    FAIL promtool check rules on the SLO rules"
      cat "$work/promtool-check.out"
      status=1
    fi
    # shellcheck disable=SC2086
    if $promtool test rules slo-rules.test.yaml > "$work/promtool-test.out" 2>&1; then
      echo "    the SLO unit tests pass (promtool $(docker run --rm --entrypoint /bin/promtool "$prom_image" --version 2> /dev/null | sed -n 's/^promtool, version \([^ ]*\).*/\1/p'))"
    else
      echo "    FAIL the SLO unit tests"
      cat "$work/promtool-test.out"
      status=1
    fi
  fi
  # The scaling rules (autoscalers, disruption budgets, pending pods, PostgreSQL instances): the same, for the PrometheusRule "scaling".
  if [ -n "$prom_image" ]; then
    mkdir -p "$work/scaling"
    "$contract_py" -c 'import sys, yaml
for d in yaml.safe_load_all(sys.stdin):
    if d and d.get("kind") == "PrometheusRule" and d["metadata"]["name"] == "scaling":
        yaml.safe_dump({"groups": d["spec"]["groups"]}, sys.stdout, sort_keys=False, width=250)' < "$work/monitors.yaml" > "$work/scaling/scaling-rules.yaml"
    cp "$root/monitors/tests/scaling-rules.test.yaml" "$work/scaling/"
    promtool="docker run --rm --entrypoint /bin/promtool -v $work/scaling:/scaling -w /scaling $prom_image"
    # shellcheck disable=SC2086 # the command is a fixed word list
    if $promtool check rules --lint-fatal scaling-rules.yaml > "$work/promtool-check.out" 2>&1; then
      echo "    promtool check rules: $(sed -n 's/^ *SUCCESS: *//p' "$work/promtool-check.out" | head -1) in the scaling rules"
    else
      echo "    FAIL promtool check rules on the scaling rules"
      cat "$work/promtool-check.out"
      status=1
    fi
    # shellcheck disable=SC2086
    if $promtool test rules scaling-rules.test.yaml > "$work/promtool-test.out" 2>&1; then
      echo "    the scaling unit tests pass"
    else
      echo "    FAIL the scaling unit tests"
      cat "$work/promtool-test.out"
      status=1
    fi
  fi
  # The delivery rules (rollouts, analysis runs and the controller): the same, for the PrometheusRule "delivery".
  if [ -n "$prom_image" ]; then
    mkdir -p "$work/delivery"
    "$contract_py" -c 'import sys, yaml
for d in yaml.safe_load_all(sys.stdin):
    if d and d.get("kind") == "PrometheusRule" and d["metadata"]["name"] == "delivery":
        yaml.safe_dump({"groups": d["spec"]["groups"]}, sys.stdout, sort_keys=False, width=250)' < "$work/monitors.yaml" > "$work/delivery/delivery-rules.yaml"
    cp "$root/monitors/tests/delivery-rules.test.yaml" "$work/delivery/"
    promtool="docker run --rm --entrypoint /bin/promtool -v $work/delivery:/delivery -w /delivery $prom_image"
    # shellcheck disable=SC2086 # the command is a fixed word list
    if $promtool check rules --lint-fatal delivery-rules.yaml > "$work/promtool-check.out" 2>&1; then
      echo "    promtool check rules: $(sed -n 's/^ *SUCCESS: *//p' "$work/promtool-check.out" | head -1) in the delivery rules"
    else
      echo "    FAIL promtool check rules on the delivery rules"
      cat "$work/promtool-check.out"
      status=1
    fi
    # shellcheck disable=SC2086
    if $promtool test rules delivery-rules.test.yaml > "$work/promtool-test.out" 2>&1; then
      echo "    the delivery unit tests pass"
    else
      echo "    FAIL the delivery unit tests"
      cat "$work/promtool-test.out"
      status=1
    fi
  fi
  # The platform rules (crash loops, Argo CD, Alertmanager): the same, for the PrometheusRule "platform".
  if [ -n "$prom_image" ]; then
    mkdir -p "$work/platform"
    "$contract_py" -c 'import sys, yaml
for d in yaml.safe_load_all(sys.stdin):
    if d and d.get("kind") == "PrometheusRule" and d["metadata"]["name"] == "platform":
        yaml.safe_dump({"groups": d["spec"]["groups"]}, sys.stdout, sort_keys=False, width=250)' < "$work/monitors.yaml" > "$work/platform/platform-rules.yaml"
    cp "$root/monitors/tests/platform-rules.test.yaml" "$work/platform/"
    promtool="docker run --rm --entrypoint /bin/promtool -v $work/platform:/platform -w /platform $prom_image"
    # shellcheck disable=SC2086 # the command is a fixed word list
    if $promtool check rules --lint-fatal platform-rules.yaml > "$work/promtool-check.out" 2>&1; then
      echo "    promtool check rules: $(sed -n 's/^ *SUCCESS: *//p' "$work/promtool-check.out" | head -1) in the platform rules"
    else
      echo "    FAIL promtool check rules on the platform rules"
      cat "$work/promtool-check.out"
      status=1
    fi
    # shellcheck disable=SC2086
    if $promtool test rules platform-rules.test.yaml > "$work/promtool-test.out" 2>&1; then
      echo "    the platform unit tests pass"
    else
      echo "    FAIL the platform unit tests"
      cat "$work/promtool-test.out"
      status=1
    fi
  fi
  # The queries of the canary analysis (deploy/helm/service, rollout mode): the real queries are read from the rendered AnalysisTemplate and
  # run by promtool against synthetic series (deploy/helm/tests/analysis-queries.test.yaml). They read the series the SLO rules read.
  if [ -n "$prom_image" ]; then
    svc_values=deploy/helm/values
    mkdir -p "$work/analysis"
    if helm template gateway deploy/helm/service --namespace shop -f "$svc_values/images.yaml" -f "$svc_values/gateway.yaml" \
      -f "$svc_values/gateway-data.yaml" -f "$svc_values/cloud-aws.yaml" -f "$svc_values/gateway-rollout.yaml" \
      --set networkPolicy.serviceCidr=203.0.113.0/24 --set rollout.enabled=true --set rollout.analysis.enabled=true > "$work/analysis/rollout.yaml" \
      && "$contract_py" scripts/rollout-analysis-test.py "$work/analysis/rollout.yaml" deploy/helm/tests/analysis-queries.test.yaml "$work/analysis/queries.test.yaml"; then
      promtool="docker run --rm --entrypoint /bin/promtool -v $work/analysis:/analysis -w /analysis $prom_image"
      # shellcheck disable=SC2086
      if $promtool test rules queries.test.yaml > "$work/promtool-test.out" 2>&1; then
        echo "    the canary analysis queries pass their tests (all good, canary failing, canary slow, four kinds of no traffic)"
      else
        echo "    FAIL the canary analysis query tests"
        cat "$work/promtool-test.out"
        status=1
      fi
      # The tests must be able to fail: a query that reads the stable pods too, and one that has no no-data value, have to be noticed.
      sed 's/gateway-abc123-\.+/.+/g' "$work/analysis/queries.test.yaml" > "$work/analysis/stable.test.yaml"
      sed 's/ or vector(NaN)//g' "$work/analysis/queries.test.yaml" > "$work/analysis/nodata.test.yaml"
      for broken in stable nodata; do
        # shellcheck disable=SC2086
        if $promtool test rules "$broken.test.yaml" > /dev/null 2>&1; then
          echo "    FAIL the analysis tests did not notice a query broken as '$broken'"
          status=1
        fi
      done
      # The address the analysis queries must be the Service of the Prometheus that the stack renders.
      address="$("$contract_py" -c 'import sys, yaml
for d in yaml.safe_load_all(sys.stdin):
    if d and d["kind"] == "AnalysisTemplate":
        print(d["spec"]["metrics"][0]["provider"]["prometheus"]["address"])' < "$work/analysis/rollout.yaml")"
      if "$contract_py" - "$address" "$work/stack.yaml" << 'PYEND'; then
import sys

import yaml

# A bare "=" in a CRD (an enum value) is the YAML 1.1 "value" tag, which PyYAML cannot construct. Read it as text.
yaml.SafeLoader.add_constructor("tag:yaml.org,2002:value", lambda loader, node: loader.construct_scalar(node))
host = sys.argv[1].split("//", 1)[1]
services = [d for d in yaml.safe_load_all(open(sys.argv[2], encoding="utf-8")) if d and d["kind"] == "Service"]
names = {"{}.{}.svc.cluster.local:{}".format(d["metadata"]["name"], d["metadata"].get("namespace", "observability"), p["port"])
         for d in services for p in d["spec"]["ports"]}
if host not in names:
    print("    FAIL the analysis queries {} but the stack renders no Service at that address".format(host))
    sys.exit(1)
print("    the analysis queries the Prometheus Service the stack renders: " + host)
PYEND
        :
      else
        status=1
      fi
    else
      echo "    FAIL could not build the canary analysis query tests"
      status=1
    fi
  fi
  alloy_image="$(helm template alloy "$root/alloy" --namespace "$namespace" | sed -n 's/^ *image: *\(.*grafana\/alloy:.*\)$/\1/p' | head -1)"
  mkdir -p "$work/alloy-config"
  helm template alloy "$root/alloy" --namespace "$namespace" -s charts/alloy/templates/configmap.yaml \
    | "$contract_py" -c 'import sys, yaml; print(next(yaml.safe_load_all(sys.stdin))["data"]["config.alloy"], end="")' > "$work/alloy-config/config.alloy"
  if docker run --rm -v "$work/alloy-config:/cfg:ro" "$alloy_image" validate /cfg/config.alloy > /dev/null 2> "$work/alloy-validate.err"; then
    echo "    the Alloy configuration is valid for $alloy_image"
  else
    echo "    FAIL the Alloy configuration is not valid for $alloy_image"
    cat "$work/alloy-validate.err"
    status=1
  fi
else
  echo "docker is not available; skipping the collector, Loki and Alloy configuration checks"
fi

# --- 6. shell scripts ---

echo "==> shellcheck"
./scripts/shellcheck.sh || status=1

exit "$status"
