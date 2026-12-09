#!/usr/bin/env bash
# Usage: compare-with-wayfinder.sh [<wayfinder checkout> [<git ref>]]
# Synthesizes wayfinder's own infra and the nuwa stacks with wayfinder's config, then diffs the templates.
# Exits non-zero on any difference. Reads the checkout through git archive and never changes it.
set -euo pipefail
# wayfinder's infra before it moved onto nuwa: the templates nuwa must reproduce exactly.
wayfinder_reference_commit=2b6d44569e1a46c97305d0c6cdcb6cfb24ec0baa
wayfinder_checkout=$(readlink -f "${1:-../wayfinder}")
wayfinder_ref=${2:-$wayfinder_reference_commit}

nuwa_root=$(dirname "$(dirname "$(readlink -f "$0")")")
work_dir=$(mktemp -d)
trap 'rm -rf "$work_dir"' EXIT
wayfinder_copy=$work_dir/wayfinder
nuwa_app=$work_dir/nuwa-app
stack_names=(WayfinderFoundation WayfinderHost WayfinderUptime)

main() {
  export_wayfinder_infra
  synthesize "$wayfinder_copy/infra" "$work_dir/wayfinder.out"
  prepare_nuwa_app_with_wayfinder_context
  WAYFINDER_INFRA_DIR=$wayfinder_copy/infra \
    synthesize "$nuwa_app" "$work_dir/nuwa.out" \
    --app "$nuwa_root/node_modules/.bin/tsx $nuwa_root/scripts/synth-wayfinder-on-nuwa.ts"
  compare_templates
}

export_wayfinder_infra() {
  mkdir -p "$wayfinder_copy"
  git -C "$wayfinder_checkout" archive "$wayfinder_ref" infra tsconfig.base.json |
    tar -x -C "$wayfinder_copy"
  ln -s "$nuwa_root/node_modules" "$wayfinder_copy/node_modules"
  echo "wayfinder at $(git -C "$wayfinder_checkout" rev-parse "$wayfinder_ref")"
}

prepare_nuwa_app_with_wayfinder_context() {
  mkdir -p "$nuwa_app"
  # The same feature flags and pinned AMI, so only the code under test differs.
  cp "$wayfinder_copy/infra/cdk.json" "$wayfinder_copy/infra/cdk.context.json" "$nuwa_app/"
}

synthesize() {
  local app_dir=$1 output_dir=$2
  shift 2
  if ! (cd "$app_dir" && "$nuwa_root/node_modules/.bin/cdk" synth --quiet --no-lookups \
    --output "$output_dir" "$@" >"$work_dir/synth.log" 2>&1); then
    cat "$work_dir/synth.log"
    exit 1
  fi
}

compare_templates() {
  local stack_name differing_stacks=0
  for stack_name in "${stack_names[@]}"; do
    if diff_outputs "$stack_name template" "jq -S . $stack_name.template.json" &&
      diff_outputs "$stack_name deployment settings" "$(stack_settings_query "$stack_name")"; then
      echo "$stack_name: identical template, stack name, environment and termination protection"
    else
      differing_stacks=$((differing_stacks + 1))
    fi
  done
  [ "$differing_stacks" -eq 0 ]
}

stack_settings_query() {
  echo "jq -S '.artifacts[\"$1\"] | {environment, displayName, terminationProtection: .properties.terminationProtection, stackName: .properties.stackName}' manifest.json"
}

diff_outputs() {
  local subject=$1 command=$2
  diff -u --label "wayfinder: $subject" --label "nuwa: $subject" \
    <(cd "$work_dir/wayfinder.out" && eval "$command") \
    <(cd "$work_dir/nuwa.out" && eval "$command")
}

main
