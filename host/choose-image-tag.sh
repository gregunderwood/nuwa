#!/usr/bin/env bash
# Usage: choose-image-tag.sh, from the app's checkout in CI, with NUWA_CONFIG naming its nuwa.env. Prints the tag
# to build the images with: the commit SHA, or for an app that releases on request, VERSION or the git tag run on.
set -euo pipefail
host_directory=$(dirname "$(readlink -f "$0")")
# shellcheck source=host/nuwa-config.sh
. "$host_directory/nuwa-config.sh"
load_nuwa_config

main() {
  if ! releases_on_request; then
    git rev-parse HEAD
    return
  fi
  local version
  version=$(requested_version)
  if ! is_release_version "$version"; then
    echo "An app that releases on request builds a version such as v1.2.3, from its git tag or the version input; got '$version'." >&2
    exit 1
  fi
  echo "$version"
}

requested_version() {
  if [ -n "${VERSION:-}" ]; then
    echo "$VERSION"
  elif [ "${GITHUB_REF_TYPE:-}" = tag ]; then
    echo "$GITHUB_REF_NAME"
  fi
}

main
