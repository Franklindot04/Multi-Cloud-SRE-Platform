#!/usr/bin/env bash
# Write the kubeconfig entry of the GKE cluster, under a context named after the cluster.
#
# gcloud names the context gke_<project>_<location>_<cluster>, which puts the project ID on the screen every time the context is
# listed or passed to a command. This script reads cluster_name, cluster_location and project_id from the Terraform outputs of
# infra/terraform/environments/gcp, runs `gcloud container clusters get-credentials`, and renames the context to the cluster name
# (for example multi-cloud-sre-dev). The new context name is the only thing it prints.
#
# The output of terraform, gcloud and kubectl is dropped, errors included, because their messages name the project, the account or
# the state bucket. When a step fails, the message says which one and what to check, and nothing about the values.
#
# A context that already has the cluster's name is replaced when it points at this same cluster, and refused otherwise. As with a
# plain get-credentials, the cluster becomes the current context.
set -euo pipefail

usage() {
  cat << 'USAGE'
Usage: scripts/gke-credentials.sh [--terraform-dir DIR]

Writes the kubeconfig entry of the GKE cluster and names its context after the cluster. Prints the context name and nothing else.

Options:
  --terraform-dir DIR   Terraform root stack to read outputs from (default: infra/terraform/environments/gcp)
  -h, --help            show this help
USAGE
}

die() {
  printf 'error: %s\n' "$*" >&2
  exit 1
}

TF_DIR="infra/terraform/environments/gcp"

while [ "$#" -gt 0 ]; do
  case "$1" in
    --terraform-dir)
      [ "$#" -ge 2 ] || die "--terraform-dir needs a value"
      TF_DIR="$2"
      shift 2
      ;;
    -h | --help)
      usage
      exit 0
      ;;
    *)
      usage >&2
      # The argument is not repeated: someone who passes the project ID by mistake should not see it echoed.
      die "unknown argument"
      ;;
  esac
done

# Run from the repository root so relative paths work wherever the script is called from.
cd "$(dirname "${BASH_SOURCE[0]}")/.."

missing=""
for tool in terraform gcloud kubectl; do
  command -v "$tool" > /dev/null 2>&1 || missing="$missing $tool"
done
[ -z "$missing" ] || die "missing required tools:$missing"

# read_output NAME REGEX: print one Terraform output, or fail without repeating what Terraform said or returned.
read_output() {
  local value
  value="$(terraform -chdir="$TF_DIR" output -raw "$1" 2> /dev/null)" \
    || die "could not read the Terraform output $1 (is the GCP stack initialised and applied, and are you signed in?)"
  [[ "$value" =~ $2 ]] || die "Terraform output $1 is empty or has an unexpected format"
  printf '%s' "$value"
}

name="$(read_output cluster_name '^[a-z][a-z0-9-]{1,22}[a-z0-9]$')"
location="$(read_output cluster_location '^[a-z]+-[a-z]+[0-9]+(-[a-z])?$')"
project="$(read_output project_id '^([a-z0-9.-]+:)?[a-z][a-z0-9-]{4,28}[a-z0-9]$')"

# The names gcloud gives both the context and the cluster entry in the kubeconfig.
long_name="gke_${project}_${location}_${name}"

has_context() {
  local contexts
  contexts="$(kubectl config get-contexts -o name 2> /dev/null)" || die "could not read the kubeconfig"
  grep -Fxq -- "$1" <<< "$contexts"
}

# Decide about an existing context first, so that a refusal leaves the kubeconfig as it was. The cluster entry keeps the name gcloud
# gave it when the context is renamed, and that name identifies the project, the location and the cluster.
replace=0
if has_context "$name"; then
  entry="$(kubectl config view -o "jsonpath={.contexts[?(@.name==\"$name\")].context.cluster}" 2> /dev/null)" \
    || die "could not read the kubeconfig"
  [ "$entry" = "$long_name" ] \
    || die "a kubectl context named '$name' exists and points at another cluster: rename or delete it, then run this again"
  replace=1
fi

# The project goes through the environment, so it is not on a command line that other users of the machine can list. Prompts are off
# because nobody would see them.
CLOUDSDK_CORE_PROJECT="$project" CLOUDSDK_CORE_DISABLE_PROMPTS=1 \
  gcloud container clusters get-credentials "$name" --location "$location" > /dev/null 2>&1 < /dev/null \
  || die "gcloud could not get the credentials of cluster '$name' in $location (are you signed in, is the cluster running, and is gke-gcloud-auth-plugin installed?)"

has_context "$long_name" || die "gcloud reported success but the kubeconfig has no context for cluster '$name'"

rename_failed="could not name the context '$name'; the credentials are in the kubeconfig under the name gcloud gave them, so run this again"
if [ "$replace" -eq 1 ]; then
  kubectl config delete-context "$name" > /dev/null 2>&1 || die "$rename_failed"
fi
kubectl config rename-context "$long_name" "$name" > /dev/null 2>&1 || die "$rename_failed"

printf '%s\n' "$name"
