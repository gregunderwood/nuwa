#!/usr/bin/env bash
# Usage: check-version.sh [<tag>]
# Fails unless package.json, package-lock.json and the version pins in the README and the starter deploy.yml files agree.
# Given a tag, also fails unless the tag is v plus that version.
set -euo pipefail

nuwa_root=$(dirname "$(dirname "$(readlink -f "$0")")")
cd "$nuwa_root"
pin_pattern='(nuwa#|deploy\.yml@)v[0-9]+\.[0-9]+\.[0-9]+'
pinned_files=(README.md templates/.github/workflows/deploy.yml templates-release-on-request/.github/workflows/deploy.yml)

main() {
  local package_version expected_tag
  package_version=$(read_version package.json 'document.version')
  expected_tag="v$package_version"
  require_equal "package-lock.json version" "$(read_version package-lock.json 'document.version')" "$package_version"
  require_equal "package-lock.json root package version" "$(read_version package-lock.json 'document.packages[""].version')" "$package_version"
  require_pins_equal "$expected_tag"
  if [ -n "${1:-}" ]; then
    require_equal "tag" "$1" "$expected_tag"
  fi
  echo "version $package_version is consistent"
}

read_version() {
  node -p "const document = JSON.parse(require('fs').readFileSync('$1', 'utf8')); $2"
}

require_equal() {
  [ "$2" = "$3" ] && return 0
  echo "$1 is $2 but should be $3" >&2
  exit 1
}

require_pins_equal() {
  local expected_tag=$1 pinned_file pins pin
  for pinned_file in "${pinned_files[@]}"; do
    pins=$(grep -oE "$pin_pattern" "$pinned_file" || true)
    [ -n "$pins" ] || { echo "$pinned_file has no version pin" >&2; exit 1; }
    while read -r pin; do
      require_equal "$pinned_file pin" "v${pin##*v}" "$expected_tag"
    done <<< "$pins"
  done
}

main "$@"
