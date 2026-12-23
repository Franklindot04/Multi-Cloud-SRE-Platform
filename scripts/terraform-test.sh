#!/usr/bin/env bash
# Run `terraform test` in every module and environment stack under infra/terraform that has a tests/
# directory. Tests use mocked providers, so no cloud credentials are needed.
#
# terraform test loads terraform.tfvars and *.auto.tfvars by itself, so the values of a developer's own session
# would replace the defaults the tests check. A directory that has such files is tested as a temporary copy
# without them; the files themselves are not changed.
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

# has_local_vars DIR: variable files that terraform test would load.
has_local_vars() {
  [ -n "$(find "$1" "$1/tests" -maxdepth 1 \( -name '*.tfvars' -o -name '*.tfvars.json' \) -print)" ]
}

# stage DIR TARGET: copy DIR to TARGET/<parent>/<name> without variable files, state and .terraform. Everything next
# to DIR and next to its parent is linked, so relative module sources (../x and ../../modules/x) still resolve.
stage() {
  local dir parent up target="$2" entry
  dir="$(cd "$1" && pwd -P)"
  parent="$(dirname "$dir")"
  up="$(dirname "$parent")"
  mkdir -p "$target/$(basename "$parent")/$(basename "$dir")"
  for entry in "$up"/*; do
    [ "$entry" = "$parent" ] || ln -s "$entry" "$target/"
  done
  for entry in "$parent"/*; do
    [ "$entry" = "$dir" ] || ln -s "$entry" "$target/$(basename "$parent")/"
  done
  tar -C "$dir" --exclude '.terraform' --exclude '*.tfvars' --exclude '*.tfvars.json' --exclude '*.tfstate' --exclude '*.tfstate.*' -cf - . \
    | tar -C "$target/$(basename "$parent")/$(basename "$dir")" -xf -
}

while IFS= read -r dir; do
  echo "==> testing $dir"
  TF_DATA_DIR="$data_dir/$(echo "$dir" | tr '/' '_')"
  export TF_DATA_DIR
  run_dir="$dir"
  if has_local_vars "$dir"; then
    echo "    leaving out the local variable files"
    staged="$TF_DATA_DIR.stage"
    stage "$dir" "$staged"
    run_dir="$staged/$(basename "$(dirname "$(cd "$dir" && pwd -P)")")/$(basename "$dir")"
  fi
  terraform -chdir="$run_dir" init -backend=false -input=false > /dev/null
  terraform -chdir="$run_dir" test
done <<< "$dirs"
