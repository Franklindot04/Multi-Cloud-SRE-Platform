#!/usr/bin/env bash
# Offline checks for the service deployment: the shared chart in deploy/helm/service, its values, and the
# RabbitMQ credential copy chart in platform/data/rabbitmq-credentials.
#
#   1. helm lint --strict and helm template for every service under every values profile (memory, data) and
#      cloud (aws, gcp), plus extra renders with the optional features on (ingress, certificate,
#      ServiceMonitor, scrape annotations, internal load balancer) so those templates are checked too
#   2. kubeconform against the Kubernetes version each cloud runs; custom resources (Certificate,
#      ServiceMonitor, BackendConfig) against CRD schemas from a pinned commit of datreeio/CRDs-catalog
#   3. security properties of the rendered output, not only schema validity (scripts/rendered-security-check.py):
#      non-root numeric user, no privilege escalation, all capabilities dropped, seccomp profile, resource
#      limits, read-only root filesystem, no host namespaces or hostPath, no privileged containers, no mounted
#      service account token (except the credential copier), no LoadBalancer or NodePort Service, no secret
#      values, no :latest images. A failure names the offending resource.
#   4. the image values file has a registry and a tag, and (scripts/chart-contract-check.py, run on every render)
#      no Job that creates Secrets is a Helm hook and the credential copy chart is not hooks only
#   5. network policies (scripts/chart-contract-check.py network-policies): every pod of every service render is covered by a
#      default deny for ingress and egress, the allows are applied before the deny, nothing is open to a whole range, and
#      an enabled ingress needs the load balancer's source range. On GCP the services render without the Service range, and a range
#      that is passed anyway does not reach a policy
#   6. resilience (scripts/chart-contract-check.py scaling): the replicas or the autoscaler of every service and profile are the ones
#      below, a PodDisruptionBudget exists only for more than one replica, the pods spread over nodes and zones, and the grace period
#      covers the drain. A service whose state is in memory (the notifier, and everything in the memory profile except the
#      gateway) stays at one replica
#   7. everything rendered is allowed by the platform-apps AppProject (kinds and namespace), so a new kind is not found out by a
#      failed sync
#   8. the Rollout mode of the gateway (rollout.enabled, as Argo CD renders it on a cluster with the Argo Rollouts controller), with and
#      without the analysis: the same checks as a Deployment, and scripts/chart-contract-check.py rollout against the Deployment render
#      of the same inputs (the same pod template, selector, replicas and objects; the autoscaler on the Rollout; a progress deadline that
#      aborts; steps; no traffic router; an analysis with a failure condition, limits, the canary pods only, a minimum request count, a
#      no-data value and thresholds at the SLO objectives minus a margin). The PromQL of the analysis is tested by observability-check.sh
#   9. yamllint on the non-template files, and shellcheck through scripts/shellcheck.sh
#
# Tools that are not installed are skipped with a message. Nothing is installed in a cluster.
#
# Environment:
#   EKS_KUBERNETES_VERSION  schema version for aws (default 1.37.0)
#   GKE_KUBERNETES_VERSION  schema version for gcp (default 1.36.0)
#   CRD_CATALOG_REF         commit of datreeio/CRDs-catalog
set -euo pipefail

usage() {
  echo "Usage: $0"
}

case "${1:-}" in
  -h | --help)
    usage
    exit 0
    ;;
esac

cd "$(dirname "${BASH_SOURCE[0]}")/.."
have() { command -v "$1" > /dev/null 2>&1; }

chart="deploy/helm/service"
values="deploy/helm/values"
creds_chart="platform/data/rabbitmq-credentials"
services="gateway orders payments notifier"
profiles="memory data"
eks_version="${EKS_KUBERNETES_VERSION:-1.37.0}"
gke_version="${GKE_KUBERNETES_VERSION:-1.36.0}"
crd_catalog_ref="${CRD_CATALOG_REF:-3eb90d47aba8d61919d4419dd38301536e32a94b}"
crd_catalog="https://raw.githubusercontent.com/datreeio/CRDs-catalog/${crd_catalog_ref}/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json"

status=0

if ! have helm; then
  echo "helm not installed; skipping the chart checks"
else
  work="$(mktemp -d)"
  trap 'rm -rf "$work"' EXIT
  export HELM_CONFIG_HOME="$work/config" HELM_CACHE_HOME="$work/cache" HELM_DATA_HOME="$work/data"

  # A Python with PyYAML for the security check: the one yamllint runs on has it.
  py=""
  if python3 -c 'import yaml' > /dev/null 2>&1; then
    py="python3"
  elif have yamllint; then
    candidate="$(head -n 1 "$(command -v yamllint)" | sed 's/^#!//')"
    "$candidate" -c 'import yaml' > /dev/null 2>&1 && py="$candidate"
  fi
  [ -n "$py" ] || echo "no Python with PyYAML found (installing yamllint provides it); the security checks will fail"

  # What each service and profile must render for the replica count: replicas=N for a fixed count, hpa for the autoscaler.
  # The orders service in the memory profile keeps its orders in memory and the notifier its notifications and its duplicate
  # detection, so a second replica would see only part of the data. Orders and payments are safe in the data profile (the outbox
  # relay claims its rows with SKIP LOCKED, and PostgreSQL arbitrates the idempotency keys). The gateway keeps no state.
  scaling_expect() {
    case "$1/$2" in
      gateway/memory) echo "replicas=2" ;;
      gateway/data | orders/data) echo "hpa" ;;
      payments/data) echo "replicas=2" ;;
      *) echo "replicas=1" ;;
    esac
  }

  schema_version() {
    case "$1" in
      aws) echo "$eks_version" ;;
      gcp) echo "$gke_version" ;;
    esac
  }

  # validate LABEL CLOUD FILE: kubeconform and the security check on a rendered manifest.
  validate() {
    local label="$1" cloud="$2" file="$3"
    if have kubeconform; then
      kubeconform -strict -summary -kubernetes-version "$(schema_version "$cloud")" \
        -schema-location default -schema-location "$crd_catalog" "$file" > "$work/kubeconform.out" 2>&1 || {
        echo "    FAIL [$label] kubeconform"
        cat "$work/kubeconform.out"
        status=1
      }
    fi
    if [ -n "$py" ]; then
      "$py" scripts/rendered-security-check.py "$label" < "$file" || status=1
      "$py" scripts/chart-contract-check.py secret-jobs "$label" < "$file" || status=1
    else
      status=1
    fi
  }

  # Fixture for what Argo CD supplies from the cluster secret: the Service range of the network policies (a documentation range).
  # Argo CD passes it in both clouds; the values for GCP do not use it, and a GCP render must not depend on it.
  service_cidr=(--set networkPolicy.serviceCidr=203.0.113.0/24)

  echo "==> helm lint"
  for svc in $services; do
    for profile in $profiles; do
      helm lint --strict "$chart" -f "$values/images.yaml" -f "$values/$svc.yaml" -f "$values/$svc-$profile.yaml" "${service_cidr[@]}" \
        > "$work/lint.out" 2>&1 || {
        echo "    FAIL [$svc-$profile] helm lint"
        cat "$work/lint.out"
        status=1
      }
    done
  done
  helm lint --strict "$creds_chart" > "$work/lint.out" 2>&1 || {
    echo "    FAIL [rabbitmq-credentials] helm lint"
    cat "$work/lint.out"
    status=1
  }

  echo "==> render, schema and security checks"
  count=0
  for cloud in aws gcp; do
    for svc in $services; do
      for profile in $profiles; do
        args=(-f "$values/images.yaml" -f "$values/$svc.yaml" -f "$values/$svc-$profile.yaml")
        args+=(-f "$values/cloud-$cloud.yaml")
        label="$svc/$profile/$cloud"
        if [ "$cloud" = gcp ]; then
          if ! helm template "$svc" "$chart" --namespace shop "${args[@]}" > "$work/norange.yaml" 2> "$work/render.err"; then
            echo "    FAIL [$label] helm template without the Service range"
            cat "$work/render.err"
            status=1
          elif ! helm template "$svc" "$chart" --namespace shop "${args[@]}" -f "$chart/ci/gcp-params.yaml" | cmp -s - "$work/norange.yaml"; then
            echo "    FAIL [$label] the Service range changes the render"
            status=1
          fi
        fi
        if helm template "$svc" "$chart" --namespace shop "${args[@]}" "${service_cidr[@]}" > "$work/render.yaml" 2> "$work/render.err"; then
          validate "$label" "$cloud" "$work/render.yaml"
          [ -z "$py" ] || "$py" scripts/chart-contract-check.py network-policies "$label" < "$work/render.yaml" || status=1
          [ -z "$py" ] || "$py" scripts/chart-contract-check.py scaling "$label" "$(scaling_expect "$svc" "$profile")" < "$work/render.yaml" || status=1
          [ -z "$py" ] || "$py" scripts/chart-contract-check.py project-fit "$label" platform/argocd/bootstrap/appproject-platform-apps.yaml shop < "$work/render.yaml" || status=1
        else
          echo "    FAIL [$label] helm template"
          cat "$work/render.err"
          status=1
        fi
        count=$((count + 1))
      done
    done

    # Optional features, on the gateway where the ingress lives: every combination must render and pass.
    for scheme in internet-facing internal; do
      label="gateway/data/$cloud/features-$scheme"
      if helm template gateway "$chart" --namespace shop \
        -f "$values/images.yaml" -f "$values/gateway.yaml" -f "$values/gateway-data.yaml" -f "$values/cloud-$cloud.yaml" \
        --set ingress.enabled=true --set ingress.scheme="$scheme" --set ingress.host=shop.example.test \
        --set certificate.enabled=true --set metrics.serviceMonitor.enabled=true --set metrics.scrapeAnnotations=true \
        --set 'networkPolicy.ingressCidrs[0]=192.0.2.0/24' "${service_cidr[@]}" \
        > "$work/render.yaml" 2> "$work/render.err"; then
        validate "$label" "$cloud" "$work/render.yaml"
        [ -z "$py" ] || "$py" scripts/chart-contract-check.py network-policies "$label" < "$work/render.yaml" || status=1
        [ -z "$py" ] || "$py" scripts/chart-contract-check.py scaling "$label" hpa < "$work/render.yaml" || status=1
        [ -z "$py" ] || "$py" scripts/chart-contract-check.py project-fit "$label" platform/argocd/bootstrap/appproject-platform-apps.yaml shop < "$work/render.yaml" || status=1
        if ! grep -q 'name: gateway-allow-load-balancer' "$work/render.yaml"; then
          echo "    FAIL [$label] the enabled ingress has no network policy for the load balancer"
          status=1
        fi
        # The ingress must not make the Service itself reachable from outside.
        if grep -Eq 'type: (LoadBalancer|NodePort)' "$work/render.yaml"; then
          echo "    FAIL [$label] a Service is exposed"
          status=1
        fi
      else
        echo "    FAIL [$label] helm template"
        cat "$work/render.err"
        status=1
      fi
      count=$((count + 1))
    done

    # The gateway as an Argo Rollout (rollout.enabled), as Argo CD renders it on a cluster with the controller: with the analysis and
    # without it (no Prometheus), in the data profile (autoscaler) and in the memory profile (fixed replicas). Each render must pass the
    # checks of a Deployment and the rollout contract against the Deployment render of the same inputs.
    for profile in data memory; do
      for mode in analysis no-analysis; do
        [ "$profile/$mode" != "memory/analysis" ] || continue
        label="gateway/$profile/$cloud/rollout-$mode"
        base=(-f "$values/images.yaml" -f "$values/gateway.yaml" -f "$values/gateway-$profile.yaml" -f "$values/cloud-$cloud.yaml" -f "$values/gateway-rollout.yaml")
        roll=(--set rollout.enabled=true)
        [ "$mode" != analysis ] || roll+=(--set rollout.analysis.enabled=true)
        if helm template gateway "$chart" --namespace shop "${base[@]}" "${service_cidr[@]}" > "$work/deployment.yaml" 2> "$work/render.err" \
          && helm template gateway "$chart" --namespace shop "${base[@]}" "${service_cidr[@]}" "${roll[@]}" > "$work/render.yaml" 2>> "$work/render.err"; then
          validate "$label" "$cloud" "$work/render.yaml"
          if [ -n "$py" ]; then
            "$py" scripts/chart-contract-check.py network-policies "$label" < "$work/render.yaml" || status=1
            "$py" scripts/chart-contract-check.py scaling "$label" "$(scaling_expect gateway "$profile")" < "$work/render.yaml" || status=1
            "$py" scripts/chart-contract-check.py project-fit "$label" platform/argocd/bootstrap/appproject-platform-apps.yaml shop < "$work/render.yaml" || status=1
            "$py" scripts/chart-contract-check.py rollout "$label" "$work/deployment.yaml" "$mode" platform/observability/monitors/values.yaml < "$work/render.yaml" || status=1
          fi
        else
          echo "    FAIL [$label] helm template"
          cat "$work/render.err"
          status=1
        fi
        count=$((count + 1))
      done
    done

    if helm template data-rabbitmq-credentials "$creds_chart" --namespace shop > "$work/render.yaml" 2> "$work/render.err"; then
      validate "rabbitmq-credentials/$cloud" "$cloud" "$work/render.yaml"
      # The copy is a hook Job: the chart must also render something ordinary, or Argo CD never syncs it.
      if [ -n "$py" ]; then
        "$py" scripts/chart-contract-check.py hooks "rabbitmq-credentials/$cloud" < "$work/render.yaml" || status=1
      fi
    else
      echo "    FAIL [rabbitmq-credentials/$cloud] helm template"
      cat "$work/render.err"
      status=1
    fi
    count=$((count + 1))
  done
  echo "    rendered and checked $count manifest set(s)"

  # The ingress must refuse to render without a cloud, and the chart must not render a Secret.
  if helm template gateway "$chart" -f "$values/gateway.yaml" --set ingress.enabled=true "${service_cidr[@]}" > /dev/null 2>&1; then
    echo "    FAIL the ingress rendered without ingress.cloud"
    status=1
  fi

  # With the ingress on, the load balancer's source range is required: without it the default deny would drop the traffic.
  if helm template gateway "$chart" -f "$values/gateway.yaml" -f "$values/cloud-aws.yaml" --set ingress.enabled=true --set ingress.host=shop.example.test "${service_cidr[@]}" > /dev/null 2>&1; then
    echo "    FAIL the ingress rendered without networkPolicy.ingressCidrs"
    status=1
  fi
  # The egress rules need the Service range: without it the chart must not render.
  if helm template gateway "$chart" -f "$values/gateway.yaml" -f "$values/gateway-memory.yaml" > /dev/null 2>&1; then
    echo "    FAIL the chart rendered without networkPolicy.serviceCidr"
    status=1
  fi
  if ! helm template gateway "$chart" -f "$values/gateway.yaml" -f "$values/gateway-memory.yaml" --set networkPolicy.matchServiceAddresses=false > /dev/null 2>&1; then
    echo "    FAIL the chart did not render with matchServiceAddresses=false and no Service range"
    status=1
  fi

  # The autoscaler and a fixed replica count must not be set together, the autoscaler must not end below its minimum, and the spread
  # mode must be one Kubernetes knows. Each of these fails to render instead of rendering something that fights or means nothing.
  scaling_refused() {
    local what="$1"
    shift
    if helm template gateway "$chart" -f "$values/images.yaml" -f "$values/gateway.yaml" -f "$values/gateway-data.yaml" "${service_cidr[@]}" "$@" \
      > /dev/null 2>&1; then
      echo "    FAIL the chart rendered with $what"
      status=1
    fi
  }
  scaling_refused "replicas set next to the autoscaler" --set replicas=3
  scaling_refused "an autoscaler maximum below its minimum" --set autoscaling.maxReplicas=1
  scaling_refused "an unknown spread mode" --set topologySpread.whenUnsatisfiable=Sometimes
  # A rollout without steps, and an analysis that does not name the series it reads, fail to render instead of rendering a canary that
  # is promoted at once or that measures nothing.
  rollout_refused() {
    local what="$1"
    shift
    if helm template gateway "$chart" -f "$values/images.yaml" -f "$values/gateway.yaml" -f "$values/gateway-data.yaml" "${service_cidr[@]}" \
      --set rollout.enabled=true "$@" > /dev/null 2>&1; then
      echo "    FAIL the chart rendered a Rollout with $what"
      status=1
    fi
  }
  rollout_refused "no steps" --set 'rollout.steps=null'
  rollout_refused "no progress deadline" --set rollout.progressDeadlineSeconds=0
  rollout_refused "an analysis that does not name its service" --set rollout.analysis.enabled=true
  rollout_refused "an analysis without a minimum request count" --set rollout.analysis.enabled=true --set rollout.analysis.service=gateway --set rollout.analysis.minRequests=0
  rollout_refused "a threshold above 1" --set rollout.analysis.enabled=true --set rollout.analysis.service=gateway --set rollout.analysis.successRatio=1.5
  rollout_refused "maxUnavailable above the budget" --set rollout.maxUnavailable=2
  # A production profile can make the spread a hard rule, and the render must still pass the checks.
  if helm template gateway "$chart" -f "$values/images.yaml" -f "$values/gateway.yaml" -f "$values/gateway-data.yaml" "${service_cidr[@]}" \
    --set topologySpread.whenUnsatisfiable=DoNotSchedule > "$work/render.yaml" 2> "$work/render.err"; then
    [ -z "$py" ] || "$py" scripts/chart-contract-check.py scaling "gateway/data/DoNotSchedule" hpa < "$work/render.yaml" || status=1
    if [ "$(grep -c 'whenUnsatisfiable: DoNotSchedule' "$work/render.yaml")" != 2 ]; then
      echo "    FAIL topologySpread.whenUnsatisfiable=DoNotSchedule did not reach both constraints"
      status=1
    fi
  else
    echo "    FAIL the chart did not render with topologySpread.whenUnsatisfiable=DoNotSchedule"
    cat "$work/render.err"
    status=1
  fi

  echo "==> image values"
  if ! grep -Eq '^  registry: [a-z0-9./-]+$' "$values/images.yaml" || ! grep -Eq '^  tag: "?[^" ]+"?$' "$values/images.yaml"; then
    echo "    FAIL $values/images.yaml needs image.registry (lower case) and image.tag"
    status=1
  fi
fi

echo "==> yamllint"
if have yamllint; then
  yamllint --strict deploy platform/data/rabbitmq-credentials platform/argocd || status=1
else
  echo "yamllint not installed; skipping yaml lint"
fi

echo "==> shellcheck"
./scripts/shellcheck.sh || status=1

exit "$status"
