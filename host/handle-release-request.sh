#!/usr/bin/env bash
# Usage: handle-release-request.sh: on the host, as root, from <app>-release-request.service when the app writes
# a version to RELEASE_REQUEST_DIRECTORY/version. Releases that staged version and reports each step in
# RELEASE_STATUS_DIRECTORY/status.json; requests written meanwhile wait their turn.
set -euo pipefail
host_directory=$(dirname "$(readlink -f "$0")")
# shellcheck source=host/nuwa-config.sh
. "$host_directory/nuwa-config.sh"
load_nuwa_config
installed_config=${NUWA_CONFIG:-$host_directory/nuwa.env}

request_file=$RELEASE_REQUEST_DIRECTORY/version
# Root-only, beside the request folder, so taking a request is a rename the app can no longer change.
taken_request=$DATA_DIRECTORY/release-request.taken
status_file=$RELEASE_STATUS_DIRECTORY/status.json
status_history=$RELEASE_STATUS_DIRECTORY/history.jsonl
status_history_entries=50
request_max_bytes=128
activation_log=$(mktemp)
unfinished_release=()
trap 'report_unfinished_release; rm -rf "$activation_log" "$taken_request"' EXIT

main() {
  exec {RELEASE_LOCK_DESCRIPTOR}>"$DATA_DIRECTORY/release.lock"
  flock "$RELEASE_LOCK_DESCRIPTOR"
  export RELEASE_LOCK_DESCRIPTOR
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
  if ! missing_images=$(in_release "$version" services_missing_from_ecr "$version"); then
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
  local request lines LC_ALL=C
  [ -f "$taken_request" ] && [ ! -L "$taken_request" ] || return 1
  # The app can still hold the file open and grow it, so no more than one byte past the limit is read.
  request=$(head -c "$((request_max_bytes + 1))" "$taken_request" && echo end)
  request=${request%end}
  [ "${#request}" -le "$request_max_bytes" ] || return 1
  mapfile -t lines < <(printf '%s' "$request")
  [ "${#lines[@]}" -eq 1 ] && is_release_version "${lines[0]}" || return 1
  echo "${lines[0]}"
}

release_config_file() {
  local staged_config=$APP_DIRECTORY/releases/$1/host/nuwa.env
  if [ -f "$staged_config" ]; then echo "$staged_config"; else echo "$installed_config"; fi
}

in_release() {
  local version=$1
  shift
  (
    load_release_config "$(release_config_file "$version")"
    "$@"
  )
}

# The host may pull from the app's repositories, and BatchGetImage is part of a pull.
services_missing_from_ecr() {
  local version=$1 service found_tag missing_services=()
  for service in $(image_services); do
    found_tag=$(aws ecr batch-get-image --region "$AWS_REGION" --repository-name "$REPOSITORY_PREFIX/$service" \
      --image-ids imageTag="$version" --query 'images[].imageId.imageTag' --output text) || return 1
    [ "$found_tag" = "$version" ] || missing_services+=("$service")
  done
  echo "${missing_services[*]}"
}

release() {
  local version=$1 previous_version=$2 registry=$3
  write_status releasing "$version" "$previous_version" "Backing up, migrating and starting $version."
  unfinished_release=("$version" "$previous_version")
  in_release "$version" install_release_files "$version"
  if activate "$version" "$registry" "$previous_version" 2>&1 | tee "$activation_log"; then
    finish_release released "$version" "$previous_version" "$version is serving."
    return
  fi
  recover_from_failed_release "$version" "$previous_version" "$registry"
}

activate() {
  local version=$1 registry=$2 previous_version=$3 previous_config=''
  [ -z "$previous_version" ] || previous_config=$(release_config_file "$previous_version")
  NUWA_CONFIG=$(release_config_file "$version") PREVIOUS_NUWA_CONFIG=$previous_config \
    "$host_directory/activate-release.sh" "$version" "$registry"
}

recover_from_failed_release() {
  local version=$1 previous_version=$2 registry=$3 failure rollback_problem
  failure=$(why_it_failed)
  rollback_problem=$(grep -m 1 '^ROLLBACK INCOMPLETE' "$activation_log" || true)
  if [ -z "$previous_version" ]; then
    finish_release failed "$version" "$previous_version" "$failure ${rollback_problem:-Nothing was released.}"
  elif is_pull_failure; then
    in_release "$previous_version" install_release_files "$previous_version"
    finish_release failed "$version" "$previous_version" "$failure $previous_version keeps serving."
  elif ! release_again "$previous_version" "$registry"; then
    finish_release failed "$version" "$previous_version" \
      "$failure $previous_version never became healthy again under its own release files. See journalctl -u $APP_NAME-release-request."
  elif [ -n "$rollback_problem" ]; then
    finish_release failed "$version" "$previous_version" "$failure $previous_version is serving again, but $rollback_problem"
  else
    finish_release rolled-back "$version" "$previous_version" "$failure $previous_version is serving again."
  fi
}

# A failed pull never stopped the previous containers, so only its release files go back; a release that started
# leaves the failed version's files, services and .env on disk, so the previous version is released again under its own.
release_again() {
  local previous_version=$1 registry=$2
  [ ! -f "releases/$previous_version/registry" ] || registry=$(<"releases/$previous_version/registry")
  in_release "$previous_version" install_release_files "$previous_version" &&
    NUWA_CONFIG=$(release_config_file "$previous_version") "$host_directory/activate-release.sh" "$previous_version" "$registry"
}

finish_release() {
  write_status "$@"
  unfinished_release=()
}

# Whatever stops the handler mid-release, the app must not be left waiting on "releasing".
report_unfinished_release() {
  [ ${#unfinished_release[@]} -gt 0 ] || return 0
  write_status failed "${unfinished_release[0]}" "${unfinished_release[1]}" \
    "The release stopped unexpectedly. See journalctl -u $APP_NAME-release-request."
}

install_release_files() {
  [ -d "releases/$1" ] || return 0
  # shellcheck disable=SC2086 # RELEASE_FILES is a space-separated list of paths.
  (cd "releases/$1" && cp -R --parents $RELEASE_FILES "$APP_DIRECTORY/")
}

is_pull_failure() {
  grep -q '^Could not pull' "$activation_log"
}

why_it_failed() {
  if is_pull_failure; then
    echo "The images could not be pulled."
  elif grep -q 'never became healthy' "$activation_log"; then
    echo "The release never became healthy."
  elif grep -q 'A migration failed' "$activation_log"; then
    echo "A migration failed."
  else
    echo "The release failed: $(tail -n 1 "$activation_log")"
  fi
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
