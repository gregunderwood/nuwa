#!/usr/bin/env bash
# Runs host/deploy-to-host.sh against a fake AWS, then checks the release bundle it would send to the host.
set -euo pipefail
test_dir=$(dirname "$(readlink -f "$0")")
nuwa_root=$(dirname "$(dirname "$test_dir")")

scratch_dir=$(mktemp -d)
trap 'rm -rf "$scratch_dir"' EXIT
app_checkout=$scratch_dir/app
unpacked_bundle=$scratch_dir/unpacked
export FAKE_AWS_DIR=$scratch_dir
export PATH=$test_dir/fake-aws:$PATH
export REGISTRY=111111111111.dkr.ecr.ca-central-1.amazonaws.com
export IMAGE_TAG=0123456789abcdef0123456789abcdef01234567
export NUWA_CONFIG=$app_checkout/deploy/nuwa.env
export GITHUB_ENV=$scratch_dir/github-env

main() {
  create_app_checkout
  (cd "$app_checkout" && "$nuwa_root/host/deploy-to-host.sh")
  unpack_the_sent_bundle

  it_finds_the_host_by_its_tag
  it_ships_the_app_files_and_the_host_scripts
  it_ships_the_resolved_config
  it_activates_the_release_with_the_tag_and_registry
  it_shares_the_host_ip_with_later_steps
  echo "All deploy tests passed."
}

create_app_checkout() {
  mkdir -p "$app_checkout/caddy" "$app_checkout/deploy"
  touch "$app_checkout/docker-compose.yml" "$app_checkout/docker-compose.production.yml" "$app_checkout/caddy/Caddyfile"
  cat >"$NUWA_CONFIG" <<CONFIG
APP_NAME=sample
SITE_DOMAIN=sample.example.com
AWS_REGION=ca-central-1
IMAGES=web=Dockerfile.web api=Dockerfile.api
SECRETS=DATABASE_PASSWORD=database-password
BACKUP_BUCKET=sample-backups-111111111111
ALERTS_TOPIC_ARN=arn:aws:sns:ca-central-1:111111111111:sample-alerts
MIGRATION_SERVICE=api
MIGRATE_COMMAND="node main.js migrate:run"
REVERT_MIGRATION_COMMAND="node main.js migrate:revert"
CONFIG
}

unpack_the_sent_bundle() {
  local remote_script
  remote_script=$(jq -r '.commands[0]' "$scratch_dir/parameters.json")
  bash -n <<<"$remote_script" || fail 'the remote script does not parse'
  echo "$remote_script" >"$scratch_dir/remote-script.sh"
  mkdir -p "$unpacked_bundle"
  sed -n "s/^echo '\(.*\)' | base64 -d | tar xzf -$/\1/p" "$scratch_dir/remote-script.sh" |
    base64 -d | tar xzf - -C "$unpacked_bundle"
}

it_finds_the_host_by_its_tag() {
  grep -q 'Name=tag:sample:role,Values=web' "$scratch_dir/describe-instances.args" || fail 'the host was not found by its tag'
}

it_ships_the_app_files_and_the_host_scripts() {
  local expected_file
  for expected_file in docker-compose.yml docker-compose.production.yml caddy/Caddyfile \
    host/release.sh host/activate-release.sh host/backup-database.sh host/restore-database.sh \
    host/nuwa-config.sh host/systemd/backup.timer; do
    [ -e "$unpacked_bundle/$expected_file" ] || fail "the bundle lacks $expected_file"
  done
  [ -x "$unpacked_bundle/host/release.sh" ] || fail 'release.sh lost its execute bit'
}

it_ships_the_resolved_config() {
  local shipped_config=$unpacked_bundle/host/nuwa.env
  grep -qx 'APP_DIRECTORY=/opt/sample' "$shipped_config" || fail 'the default app directory was not resolved'
  grep -qx 'MIGRATE_COMMAND=node main.js migrate:run' "$shipped_config" || fail 'the migrate command lost its words'
  grep -qx 'SECRETS=DATABASE_PASSWORD=database-password' "$shipped_config" || fail 'the secrets were not shipped'
}

it_activates_the_release_with_the_tag_and_registry() {
  grep -qx "host/activate-release.sh '$IMAGE_TAG' '$REGISTRY'" "$scratch_dir/remote-script.sh" ||
    fail 'the release was not activated with the tag and registry'
  grep -qx "mkdir -p '/opt/sample' && cd '/opt/sample'" "$scratch_dir/remote-script.sh" ||
    fail 'the bundle is not unpacked in the app directory'
}

it_shares_the_host_ip_with_later_steps() {
  grep -qx 'HOST_PUBLIC_IP=203.0.113.10' "$GITHUB_ENV" || fail 'the host IP was not shared'
}

fail() {
  echo "FAILED: $1" >&2
  exit 1
}

main
