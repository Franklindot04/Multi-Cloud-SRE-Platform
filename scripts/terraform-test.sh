#!/usr/bin/env bash
# Run `terraform test` in every module and environment stack under infra/terraform that has a tests/
# directory. Tests use mocked providers, so no cloud credentials are needed.
set -euo pipefail

usage() {
  echo "Usage: $0 [terraform-root]   (default: infra/terraform)"
}

case "${1:-}" in
  -h | --help)
    usage
    exit 0
    ;;
esac

root="${1:-infra/terraform}"

if ! command -v terraform > /dev/null 2>&1; then
  echo "terraform not installed; skipping tests"
  exit 0
fi

dirs="$(find "$root" -type d -name tests -not -path '*/.terraform/*' -exec dirname {} \; | sort -u)"

if [ -z "$dirs" ]; then
  echo "no Terraform tests found; nothing to run"
  exit 0
fi

# Use a throwaway data directory so a test never reads or changes a developer's own .terraform state
# (an environment stack may have been initialised against real state).
data_dir="$(mktemp -d)"
trap 'rm -rf "$data_dir"' EXIT

while IFS= read -r dir; do
  echo "==> testing $dir"
  TF_DATA_DIR="$data_dir/$(echo "$dir" | tr '/' '_')"
  export TF_DATA_DIR
  terraform -chdir="$dir" init -backend=false -input=false > /dev/null
  terraform -chdir="$dir" test
done <<< "$dirs"
