#!/usr/bin/env bash
# Runs the deploy workflow's scripts against a fake AWS: choosing the image tag, planning the image builds, and
# host/deploy-to-host.sh, then checks what it would send to the host. Covers both RELEASE_ON=push and request.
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
export NUWA_CONFIG=$app_checkout/deploy/nuwa.env
export GITHUB_ENV=$scratch_dir/github-env
export BUILD_CONTEXT=.
bake_file=$scratch_dir/bake.json
release_version=v1.4.0

main() {
  create_app_checkout
  echo "== RELEASE_ON=push, on a push to main"
  it_tags_the_images_with_the_commit
  it_builds_only_the_images_not_yet_in_ecr
  deploy
  it_finds_the_host_by_its_tag
  it_ships_the_app_files_and_the_host_scripts
  it_ships_the_resolved_config
  it_ships_the_apps_host_units
  it_refuses_host_units_that_are_not_there
  it_activates_the_release_with_the_tag_and_registry
  it_shares_the_host_ip_with_later_steps

  echo "== RELEASE_ON=request, on the tag $release_version"
  export RELEASE_ON=request GITHUB_REF_TYPE=tag GITHUB_REF_NAME=$release_version
  it_tags_the_images_with_the_version
  it_refuses_to_build_anything_but_a_version
  deploy
  it_stages_the_version_without_releasing_it
  echo "All deploy tests passed."
}

it_tags_the_images_with_the_commit() {
  IMAGE_TAG=$(cd "$app_checkout" && "$nuwa_root/host/choose-image-tag.sh")
  export IMAGE_TAG
  echo "image tag: $IMAGE_TAG"
  [ "$IMAGE_TAG" = "$(git -C "$app_checkout" rev-parse HEAD)" ] || fail 'the images are not tagged with the commit'
}

it_builds_only_the_images_not_yet_in_ecr() {
  echo "sample/api:$IMAGE_TAG" >"$FAKE_AWS_DIR/ecr-images"
  local targets
  targets=$("$nuwa_root/host/plan-image-builds.sh" "$bake_file")
  echo "builds: $targets"
  [ "$targets" = web ] || fail "expected to build only web, got [$targets]"
  expect_bake_tag web "$REGISTRY/sample/web:$IMAGE_TAG"
}

it_tags_the_images_with_the_version() {
  IMAGE_TAG=$(cd "$app_checkout" && "$nuwa_root/host/choose-image-tag.sh")
  echo "image tag: $IMAGE_TAG"
  [ "$IMAGE_TAG" = "$release_version" ] || fail "the images are tagged $IMAGE_TAG, not $release_version"
  local targets
  targets=$("$nuwa_root/host/plan-image-builds.sh" "$bake_file")
  echo "builds: $targets"
  [ "$targets" = api,web ] || fail "expected to build api and web, got [$targets]"
  expect_bake_tag api "$REGISTRY/sample/api:$release_version"
  expect_bake_tag web "$REGISTRY/sample/web:$release_version"
}

it_refuses_to_build_anything_but_a_version() {
  if (cd "$app_checkout" && GITHUB_REF_TYPE=branch GITHUB_REF_NAME=main "$nuwa_root/host/choose-image-tag.sh") 2>/dev/null; then
    fail 'a push to main built images for an app that releases on request'
  fi
  if (cd "$app_checkout" && VERSION="v1.4.0'; reboot" "$nuwa_root/host/choose-image-tag.sh") 2>/dev/null; then
    fail 'a version that is not one was accepted'
  fi
}

it_stages_the_version_without_releasing_it() {
  local staged_release="releases/$release_version"
  grep -qx "'$staged_release.incoming/host/stage-release.sh' '$release_version' '$REGISTRY'" \
    "$scratch_dir/remote-script.sh" || fail 'the version was not staged with its registry'
  ! grep -q 'activate-release.sh' "$scratch_dir/remote-script.sh" || fail 'staging a version released it'
  [ -x "$unpacked_bundle/host/handle-release-request.sh" ] || fail 'the bundle lacks the request handler'
  [ -e "$unpacked_bundle/host/release-request/release-request.path" ] || fail 'the bundle lacks the request watcher'
  grep -qx 'RELEASE_ON=request' "$unpacked_bundle/host/nuwa.env" || fail 'the host was not told it releases on request'
}

deploy() {
  rm -rf "$unpacked_bundle"
  (cd "$app_checkout" && "$nuwa_root/host/deploy-to-host.sh")
  unpack_the_sent_bundle
}

expect_bake_tag() {
  jq -e --arg service "$1" --arg image "$2" '.target[$service].tags == [$image]' "$bake_file" >/dev/null ||
    fail "the $1 image is not tagged $2"
}

create_app_checkout() {
  mkdir -p "$app_checkout/caddy" "$app_checkout/deploy/units"
  touch "$app_checkout"/deploy/units/greeting.{service,timer}
  printf '#!/usr/bin/env bash\n' >"$app_checkout/deploy/units/greet.sh"
  chmod +x "$app_checkout/deploy/units/greet.sh"
  touch "$app_checkout/docker-compose.yml" "$app_checkout/docker-compose.production.yml" "$app_checkout/caddy/Caddyfile"
  cat >"$NUWA_CONFIG" <<CONFIG
APP_NAME=sample
SITE_DOMAIN=sample.example.com
AWS_REGION=ca-central-1
IMAGES=web=Dockerfile.web api=Dockerfile.api
SECRETS=DATABASE_PASSWORD=database-password
BACKUP_BUCKET=sample-backups-111111111111
HOST_UNITS=deploy/units
ALERTS_TOPIC_ARN=arn:aws:sns:ca-central-1:111111111111:sample-alerts
MIGRATION_SERVICE=api
MIGRATE_COMMAND="node main.js migrate:run"
REVERT_MIGRATION_COMMAND="node main.js migrate:revert"
CONFIG
  git -C "$app_checkout" init --quiet
  git -C "$app_checkout" -c user.name=test -c user.email=test@example.com commit --quiet --allow-empty -m sample
}

unpack_the_sent_bundle() {
  local remote_script
  remote_script=$(jq -r '.commands[0]' "$scratch_dir/parameters.json")
  bash -n <<<"$remote_script" || fail 'the remote script does not parse'
  echo "$remote_script" >"$scratch_dir/remote-script.sh"
  mkdir -p "$unpacked_bundle"
  sed -n "s/^echo '\(.*\)' | base64 -d | tar xzf -.*$/\1/p" "$scratch_dir/remote-script.sh" |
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

it_ships_the_apps_host_units() {
  local unit
  for unit in greeting.service greeting.timer; do
    [ -e "$unpacked_bundle/host/app-units/$unit" ] || fail "the bundle lacks the app's $unit"
  done
  [ -x "$unpacked_bundle/host/app-units/greet.sh" ] || fail "the app's unit script lost its execute bit"
  grep -qx 'HOST_UNITS=deploy/units' "$unpacked_bundle/host/nuwa.env" || fail 'the host was not told the app has units'
}

it_refuses_host_units_that_are_not_there() {
  rm "$scratch_dir/parameters.json"
  local refusal
  if refusal=$(cd "$app_checkout" && HOST_UNITS=deploy/no-units "$nuwa_root/host/deploy-to-host.sh" 2>&1); then
    fail 'it deployed without the units nuwa.env names'
  fi
  echo "$refusal"
  [ ! -e "$scratch_dir/parameters.json" ] || fail 'it sent the release before refusing'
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
