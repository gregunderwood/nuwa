#!/usr/bin/env bash
# Usage: activate-release.sh <image tag> <registry>: on the host, as root, once deploy-to-host.sh has
# unpacked the release into the app directory. Writes .env, installs the backup timer and runs the release.
set -euo pipefail
host_directory=$(dirname "$(readlink -f "$0")")
# shellcheck source=host/nuwa-config.sh
. "$host_directory/nuwa-config.sh"
load_nuwa_config
# shellcheck source=host/host-units.sh
. "$host_directory/host-units.sh"
image_tag=${1:?image tag}
registry=${2:?registry}
mapfile -t services < <(image_services)
previous_env=.env.previous
# Beside the nuwa.env that names them, so each version is released with its own.
app_units=$(dirname "$(readlink -f "${NUWA_CONFIG:-$host_directory/nuwa.env}")")/app-units
declare -A secret_values

main() {
  # Postgres must never quietly write to the root disk.
  mountpoint -q "$DATA_DIRECTORY" || { echo "the data volume is not mounted at $DATA_DIRECTORY"; exit 1; }
  take_release_lock
  cd "$APP_DIRECTORY"
  assert_host_units_are_valid "$app_units"
  local previous_tag previous_images=()
  previous_tag=$(sed -n 's/^IMAGE_TAG=//p' .env 2>/dev/null || true)
  read_secrets
  if has_database; then
    install_backups
  fi
  if [ -n "$previous_tag" ] && [ "$previous_tag" != "$image_tag" ] && has_same_services_as_previous_release; then
    mapfile -t previous_images < <(image_references "$previous_tag")
  fi

  keep_previous_env
  write_env "$image_tag"
  if ! docker compose pull --quiet; then
    echo "Could not pull the $image_tag images; the current release keeps serving."
    put_back_previous_env
    exit 1
  fi
  # A failed release restores the previous tag, whose images are still local because pruning runs only after success.
  if ! "$host_directory/release.sh" "pre-deploy-$image_tag" "${previous_images[@]}"; then
    put_back_previous_env
    exit 1
  fi
  rm -f "$previous_env"
  install_host_units "$app_units"
  # Last, so a unit an earlier version still installs for itself here is not then removed as one of nuwa's.
  if ! run_after_release_command; then
    put_back_host_units
    echo "The after-release command failed."
    exit 1
  fi
  forget_previous_host_units
  docker image prune -af >/dev/null
  docker compose ps --format '{{.Service}}: {{.Status}}'
}

# Held until this process ends, however it ends. Whatever started this may hold the lock already, as the request
# handler does; its descriptor is then open here too, and locking that one again succeeds at once.
take_release_lock() {
  local lock_file=$DATA_DIRECTORY/release.lock release_lock
  release_lock=$(find_open_descriptor "$lock_file")
  [ -n "$release_lock" ] || exec {release_lock}>"$lock_file"
  if ! flock --nonblock "$release_lock"; then
    echo "Another release is running; waiting for it to end."
    flock "$release_lock"
  fi
}

find_open_descriptor() {
  local descriptor
  for descriptor in /proc/self/fd/*; do
    if [ "$descriptor" -ef "$1" ]; then
      basename "$descriptor"
      return
    fi
  done
}

# SECRETS pairs each variable with its parameter: "DATABASE_PASSWORD=database-password".
read_secrets() {
  local secret
  for secret in ${SECRETS:-}; do
    secret_values[${secret%%=*}]=$(aws ssm get-parameter --region "$AWS_REGION" \
      --name "$SECRET_PARAMETER_PATH/${secret#*=}" \
      --with-decryption --query Parameter.Value --output text)
  done
}

# A previous version with other services cannot start under this version's compose files, so the request handler
# releases it again under its own instead.
has_same_services_as_previous_release() {
  [ -n "${PREVIOUS_NUWA_CONFIG:-}" ] || return 0
  [ "$(image_services)" = "$(load_release_config "$PREVIOUS_NUWA_CONFIG" && image_services)" ]
}

image_references() {
  local tag=$1 service
  for service in "${services[@]}"; do
    image_reference "$registry" "$service" "$tag"
  done
}

write_env() {
  local tag=$1 service secret
  (
    umask 077
    {
      echo "COMPOSE_FILE=$COMPOSE_FILES"
      echo "IMAGE_TAG=$tag"
      for service in "${services[@]}"; do
        echo "$(image_variable_name "$service")=$(image_reference "$registry" "$service" "$tag")"
      done
      echo "SITE_DOMAIN=$SITE_DOMAIN"
      for secret in ${SECRETS:-}; do
        echo "${secret%%=*}=${secret_values[${secret%%=*}]}"
      done
    } >.env
  )
}

# The previous release may have other services or compose files, so its .env goes back exactly as it was.
keep_previous_env() {
  rm -f "$previous_env"
  [ ! -f .env ] || cp -p .env "$previous_env"
}

# .env names the release that is serving, so a first release that failed leaves none.
put_back_previous_env() {
  if [ -f "$previous_env" ]; then
    mv -f "$previous_env" .env
  else
    rm -f .env
  fi
}

install_backups() {
  mkdir -p "$HOST_CONFIG_DIRECTORY"
  (umask 077 && printf 'BACKUP_BUCKET=%s\nAWS_REGION=%s\nALERTS_TOPIC_ARN=%s\n' \
    "$BACKUP_BUCKET" "$AWS_REGION" "$ALERTS_TOPIC_ARN" >"$HOST_CONFIG_DIRECTORY/backup.env")
  local unit_template
  for unit_template in "$host_directory"/systemd/*; do
    render_unit "$unit_template" >"$SYSTEMD_DIRECTORY/$APP_NAME-$(basename "$unit_template")"
  done
  systemctl daemon-reload
  systemctl enable --now "$APP_NAME-backup.timer"
}

# A Caddy reload validates the new Caddyfile first and keeps serving the old one if it is invalid.
run_after_release_command() {
  [ -n "$AFTER_RELEASE_COMMAND" ] || return 0
  bash -c "$AFTER_RELEASE_COMMAND"
}

main
