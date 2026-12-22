#!/usr/bin/env bash
# Usage: handle-release-request.sh: on the host, as root, from <app>-release-request.service when the app writes
# a version to RELEASE_REQUEST_DIRECTORY/version. Releases that staged version and reports each step in
# RELEASE_STATUS_DIRECTORY/status.json; requests written meanwhile wait their turn.
set -euo pipefail
host_directory=$(dirname "$(readlink -f "$0")")
# shellcheck source=host/nuwa-config.sh
. "$host_directory/nuwa-config.sh"
load_nuwa_config
mapfile -t services < <(image_services)

request_file=$RELEASE_REQUEST_DIRECTORY/version
# Root-only, beside the request folder, so taking a request is a rename the app can no longer change.
taken_request=$DATA_DIRECTORY/release-request.taken
status_file=$RELEASE_STATUS_DIRECTORY/status.json
status_history=$RELEASE_STATUS_DIRECTORY/history.jsonl
status_history_entries=50
request_max_bytes=128
activation_log=$(mktemp)
trap 'rm -rf "$activation_log" "$taken_request"' EXIT

main() {
  exec {release_lock}>"$DATA_DIRECTORY/release.lock"
  flock "$release_lock"
  cd "$APP_DIRECTORY"
  while has_request; do
    handle_request
  done
}

has_request() {
  [ -e "$request_file" ] || [ -L "$request_file" ]
}

handle_request() {
  local version previous_version
  previous_version=$(current_version)
  take_request
  if ! version=$(read_taken_request); then
    write_status refused '' "$previous_version" 'The request must be one line naming a version such as v1.2.3.'
    return
  fi
  if [ "$version" = "$previous_version" ]; then
    write_status refused "$version" "$previous_version" "$version is already released."
    return
  fi
  if [ ! -f "releases/$version/registry" ]; then
    write_status refused "$version" "$previous_version" "$version was never staged on this host; build its tag first."
    return
  fi
  local registry missing_images
  registry=$(<"releases/$version/registry")
  if ! missing_images=$(services_missing_from_ecr "$version"); then
    write_status failed "$version" "$previous_version" "Could not ask ECR for the $version images; $(serving "$previous_version")."
    return
  fi
  if [ -n "$missing_images" ]; then
    write_status refused "$version" "$previous_version" "ECR has no $missing_images image for $version."
    return
  fi
  release "$version" "$previous_version" "$registry"
}

current_version() {
  sed -n 's/^IMAGE_TAG=//p' .env 2>/dev/null || true
}

take_request() {
  rm -rf "$taken_request"
  mv -fT "$request_file" "$taken_request"
}

# The app may have written anything, including a link to a host file, so only a small regular file is read.
read_taken_request() {
  local lines
  [ -f "$taken_request" ] && [ ! -L "$taken_request" ] || return 1
  [ "$(stat -c %s "$taken_request")" -le "$request_max_bytes" ] || return 1
  mapfile -t lines <"$taken_request"
  [ "${#lines[@]}" -eq 1 ] && is_release_version "${lines[0]}" || return 1
  echo "${lines[0]}"
}

# The host may pull from the app's repositories, and BatchGetImage is part of a pull.
services_missing_from_ecr() {
  local version=$1 service found_tag missing_services=()
  for service in "${services[@]}"; do
    found_tag=$(aws ecr batch-get-image --region "$AWS_REGION" --repository-name "$REPOSITORY_PREFIX/$service" \
      --image-ids imageTag="$version" --query 'images[].imageId.imageTag' --output text) || return 1
    [ "$found_tag" = "$version" ] || missing_services+=("$service")
  done
  echo "${missing_services[*]}"
}

release() {
  local version=$1 previous_version=$2 registry=$3
  write_status releasing "$version" "$previous_version" "Backing up, migrating and starting $version."
  install_release_files "$version"
  if "$host_directory/activate-release.sh" "$version" "$registry" 2>&1 | tee "$activation_log"; then
    write_status released "$version" "$previous_version" "$version is serving."
    return
  fi
  [ -z "$previous_version" ] || install_release_files "$previous_version"
  if is_rolled_back_to "$previous_version"; then
    write_status rolled-back "$version" "$previous_version" "$(why_it_failed) $previous_version is serving again."
  else
    write_status failed "$version" "$previous_version" "$(why_it_failed) $(rollback_problem)"
  fi
}

install_release_files() {
  [ -d "releases/$1" ] || return 0
  # shellcheck disable=SC2086 # RELEASE_FILES is a space-separated list of paths.
  (cd "releases/$1" && cp -R --parents $RELEASE_FILES "$APP_DIRECTORY/")
}

is_rolled_back_to() {
  [ -n "$1" ] && [ "$(current_version)" = "$1" ] && ! grep -q '^ROLLBACK INCOMPLETE' "$activation_log"
}

why_it_failed() {
  if grep -q 'never became healthy' "$activation_log"; then
    echo "The release never became healthy."
  elif grep -q 'A migration failed' "$activation_log"; then
    echo "A migration failed."
  else
    echo "The release failed: $(tail -n 1 "$activation_log")"
  fi
}

rollback_problem() {
  grep -m 1 '^ROLLBACK INCOMPLETE' "$activation_log" || echo "See journalctl -u $APP_NAME-release-request."
}

serving() {
  if [ -n "$1" ]; then echo "$1 keeps serving"; else echo "nothing was released"; fi
}

write_status() {
  local state=$1 requested=$2 previous=$3 reason=$4 status
  status=$(printf '{"requested":%s,"previous":%s,"state":%s,"reason":%s,"updatedAt":%s}' \
    "$(json_string "$requested")" "$(json_string "$previous")" "$(json_string "$state")" \
    "$(json_string "$reason")" "$(json_string "$(date -u +%Y-%m-%dT%H:%M:%SZ)")")
  echo "Release request: $status"
  (
    umask 022
    echo "$status" >"$status_file.next"
    mv -f "$status_file.next" "$status_file"
    { tail -n "$((status_history_entries - 1))" "$status_history" 2>/dev/null || true; echo "$status"; } >"$status_history.next"
    mv -f "$status_history.next" "$status_history"
  )
}

json_string() {
  local text=${1//\\/\\\\}
  text=${text//\"/\\\"}
  printf '"%s"' "${text//[$'\x01'-$'\x1f']/ }"
}

main
