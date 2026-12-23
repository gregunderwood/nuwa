#!/usr/bin/env bash
# Usage: stage-release.sh <version> <registry>: on the host, as root, from the bundle deploy-to-host.sh unpacked into
# releases/<version>.incoming. Keeps the bundle as releases/<version>, installs its host scripts and watches for requests.
set -euo pipefail
host_directory=$(dirname "$(readlink -f "$0")")
# shellcheck source=host/nuwa-config.sh
. "$host_directory/nuwa-config.sh"
load_nuwa_config
version=${1:?version}
registry=${2:?registry}
incoming_release=$(dirname "$host_directory")
staged_release=$APP_DIRECTORY/releases/$version

main() {
  is_release_version "$version" || { echo "$version is not a version such as v1.2.3"; exit 1; }
  mountpoint -q "$DATA_DIRECTORY" || { echo "the data volume is not mounted at $DATA_DIRECTORY"; exit 1; }
  # Waits for a release in progress, so its scripts are not swapped underneath it.
  exec {release_lock}>"$DATA_DIRECTORY/release.lock"
  flock "$release_lock"
  keep_the_bundle
  install_host_scripts
  prepare_request_folders
  install_request_watcher
  echo "Staged $version. The app releases it by writing $version to $RELEASE_REQUEST_DIRECTORY/version."
}

keep_the_bundle() {
  echo "$registry" >"$incoming_release/registry"
  rm -rf "$staged_release"
  mv "$incoming_release" "$staged_release"
}

# nuwa's own scripts serve every staged version, so the newest replace the ones in the app directory.
install_host_scripts() {
  cd "$APP_DIRECTORY"
  rm -rf host.next
  cp -R "$staged_release/host" host.next
  rm -rf host
  mv host.next host
}

# Only the app's user may write a request; the status is for anyone to read and only root to write.
prepare_request_folders() {
  mkdir -p "$RELEASE_REQUEST_DIRECTORY" "$RELEASE_STATUS_DIRECTORY"
  chown "$RELEASE_REQUESTER_UID" "$RELEASE_REQUEST_DIRECTORY"
  chmod 0700 "$RELEASE_REQUEST_DIRECTORY"
  chmod 0755 "$RELEASE_STATUS_DIRECTORY"
}

install_request_watcher() {
  local unit_template
  for unit_template in "$APP_DIRECTORY"/host/release-request/*; do
    render_unit "$unit_template" >"$SYSTEMD_DIRECTORY/$APP_NAME-$(basename "$unit_template")"
  done
  systemctl daemon-reload
  systemctl enable --now "$APP_NAME-release-request.path"
}

main
