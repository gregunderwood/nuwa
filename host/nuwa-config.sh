# shellcheck shell=bash
# Sourced by the other host scripts: reads the app's nuwa.env and fills in the defaults.

NUWA_CONFIG_KEYS=(
  APP_NAME SITE_DOMAIN AWS_REGION APP_DIRECTORY DATA_DIRECTORY
  IMAGES REPOSITORY_PREFIX COMPOSE_FILES RELEASE_FILES
  HOST_TAG_KEY HOST_TAG_VALUE
  SECRET_PARAMETER_PATH SECRETS
  BACKUP_BUCKET ALERTS_TOPIC_ARN BACKUP_SCHEDULE
  DATABASE_SERVICE DATABASE_USER DATABASE_NAME
  MIGRATION_SERVICE MIGRATE_COMMAND REVERT_MIGRATION_COMMAND
  MIGRATIONS_TABLE MIGRATION_NAME_COLUMN MIGRATION_ORDER_COLUMN
  HEALTHY_TIMEOUT_SECONDS AFTER_RELEASE_COMMAND
  HOST_CONFIG_DIRECTORY SYSTEMD_DIRECTORY
)

# A variable already set in the environment wins over the file, so CI can point a script elsewhere.
load_nuwa_config() {
  local config_file=${NUWA_CONFIG:-$host_directory/nuwa.env}
  [ -f "$config_file" ] || { echo "No nuwa config at $config_file; set NUWA_CONFIG." >&2; return 1; }
  local key value
  while IFS='=' read -r key value || [ -n "$key" ]; do
    is_config_line "$key" || continue
    [ -z "${!key+set}" ] || continue
    printf -v "$key" '%s' "$(without_surrounding_quotes "$value")"
  done <"$config_file"
  fill_in_defaults
  assert_migrations_can_be_reverted
}

without_surrounding_quotes() {
  local value=$1
  if [[ $value =~ ^\"(.*)\"$ || $value =~ ^\'(.*)\'$ ]]; then
    value=${BASH_REMATCH[1]}
  fi
  echo "$value"
}

is_config_line() {
  [[ $1 =~ ^[A-Z][A-Z0-9_]*$ ]]
}

fill_in_defaults() {
  : "${APP_NAME:?set APP_NAME in nuwa.env}"
  APP_DIRECTORY=${APP_DIRECTORY:-/opt/$APP_NAME}
  DATA_DIRECTORY=${DATA_DIRECTORY:-/var/lib/$APP_NAME}
  REPOSITORY_PREFIX=${REPOSITORY_PREFIX:-$APP_NAME}
  COMPOSE_FILES=${COMPOSE_FILES:-docker-compose.yml:docker-compose.production.yml}
  RELEASE_FILES=${RELEASE_FILES:-docker-compose.yml docker-compose.production.yml caddy}
  HOST_TAG_KEY=${HOST_TAG_KEY:-$APP_NAME:role}
  HOST_TAG_VALUE=${HOST_TAG_VALUE:-web}
  SECRET_PARAMETER_PATH=${SECRET_PARAMETER_PATH:-/$APP_NAME/production}
  BACKUP_SCHEDULE=${BACKUP_SCHEDULE:-*-*-* 10:30:00 UTC}
  DATABASE_SERVICE=${DATABASE_SERVICE-postgres}
  DATABASE_USER=${DATABASE_USER:-$APP_NAME}
  DATABASE_NAME=${DATABASE_NAME:-$APP_NAME}
  MIGRATIONS_TABLE=${MIGRATIONS_TABLE:-migrations}
  MIGRATION_NAME_COLUMN=${MIGRATION_NAME_COLUMN:-name}
  MIGRATION_ORDER_COLUMN=${MIGRATION_ORDER_COLUMN:-id}
  HEALTHY_TIMEOUT_SECONDS=${HEALTHY_TIMEOUT_SECONDS:-180}
  AFTER_RELEASE_COMMAND=${AFTER_RELEASE_COMMAND-docker compose exec -T caddy caddy reload --config /etc/caddy/Caddyfile --adapter caddyfile}
  HOST_CONFIG_DIRECTORY=${HOST_CONFIG_DIRECTORY:-/etc/$APP_NAME}
  SYSTEMD_DIRECTORY=${SYSTEMD_DIRECTORY:-/etc/systemd/system}
}

# A rollback runs the revert command in the migration service; without one, Compose would start the service's server and hang.
assert_migrations_can_be_reverted() {
  local key missing_keys=()
  [ -n "${MIGRATION_SERVICE:-}${MIGRATE_COMMAND:-}${REVERT_MIGRATION_COMMAND:-}" ] || return 0
  for key in MIGRATION_SERVICE MIGRATE_COMMAND REVERT_MIGRATION_COMMAND; do
    [ -n "${!key:-}" ] || missing_keys+=("$key")
  done
  [ ${#missing_keys[@]} -eq 0 ] && return 0
  echo "Migrations need MIGRATION_SERVICE, MIGRATE_COMMAND and REVERT_MIGRATION_COMMAND together; missing ${missing_keys[*]}." >&2
  return 1
}

print_nuwa_config() {
  local key
  for key in "${NUWA_CONFIG_KEYS[@]}"; do
    printf '%s=%s\n' "$key" "${!key:-}"
  done
}

has_database() {
  [ -n "$DATABASE_SERVICE" ]
}

has_migrations() {
  has_database && [ -n "${MIGRATION_SERVICE:-}" ] && [ -n "${MIGRATE_COMMAND:-}" ]
}

# IMAGES pairs each service with its Dockerfile: "web=Dockerfile.web api=Dockerfile.server".
image_services() {
  local image
  for image in ${IMAGES:-}; do
    echo "${image%%=*}"
  done
}

# Compose reads each image from <SERVICE>_IMAGE, e.g. WEB_IMAGE for the web service.
image_variable_name() {
  local service=${1^^}
  echo "${service//-/_}_IMAGE"
}

image_reference() {
  local registry=$1 service=$2 image_tag=$3
  echo "$registry/$REPOSITORY_PREFIX/$service:$image_tag"
}
