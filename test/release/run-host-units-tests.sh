#!/usr/bin/env bash
# Releases a toy app that ships its own host units, with Docker and systemd faked: what a healthy, a failed and a cut off
# release leave installed, and what a script on the host learns from release.lock.
set -euo pipefail
test_dir=$(dirname "$(readlink -f "$0")")
nuwa_root=$(dirname "$(dirname "$test_dir")")
scratch_dir=$(mktemp -d)
# shellcheck source=test/release/test-helpers.sh
. "$test_dir/test-helpers.sh"
# shellcheck source=test/release/host-units-helpers.sh
. "$test_dir/host-units-helpers.sh"

export SYSTEMD_DIRECTORY=$scratch_dir/systemd
export HOST_CONFIG_DIRECTORY=$scratch_dir/etc
export AFTER_RELEASE_COMMAND=true
export FAKE_DOCKER_LOG=$scratch_dir/docker.log
export FAKE_SYSTEMCTL_LOG=$scratch_dir/systemctl.log
export FAKE_RESUME_FILE=$scratch_dir/resume
export FAKE_AWS_DIR=$scratch_dir/fake-aws
export FAKE_ECR_IMAGES=$scratch_dir/ecr-images
export PATH=$test_dir/fake-docker:$test_dir/fake-host:$test_dir/fake-aws:$PATH
release_lock=$DATA_DIRECTORY/release.lock
request_dir=$DATA_DIRECTORY/release-request
status_file=$DATA_DIRECTORY/release-status/status.json
nuwa_own_unit=$SYSTEMD_DIRECTORY/release-backup.timer
other_app_unit=$SYSTEMD_DIRECTORY/other-greeting.timer
all_cases=(
  installs-units-with-a-healthy-release leaves-units-alone-when-a-release-fails
  puts-the-previous-units-back-when-systemd-refuses-the-new-ones
  puts-the-previous-units-back-when-the-after-release-command-fails
  takes-over-a-timer-the-app-installed-itself removes-units-a-release-does-not-have
  finishes-a-unit-change-that-was-cut-off refuses-units-it-cannot-install
  keeps-a-running-release-to-its-own-files releases-under-a-lock-its-caller-holds
  tells-when-a-release-is-running follows-the-version-released-on-request
  boots-systemd-nowhere-but-on-github-actions
)

main() {
  trap 'rm -rf "$scratch_dir"' EXIT
  local test_case
  for test_case in "${all_cases[@]}"; do
    echo "== $test_case"
    start_a_fresh_host
    "it_${test_case//-/_}"
  done
  echo "All host unit tests passed."
}

it_installs_units_with_a_healthy_release() {
  release v1 first
  expect_installed first 'Hello from the first release.' '*-*-* 01:00:00'
  expect_line "$SYSTEMD_DIRECTORY/release-greeting.service" \
    'Environment=ALERTS_TOPIC_ARN=arn:aws:sns:ca-central-1:111111111111:release-alerts'
  expect_line "$FAKE_SYSTEMCTL_LOG" 'enable --now release-greeting.timer'

  release v2 second
  expect_installed second 'Hello from the second release.' '*-*-* 05:00:00'
}

it_leaves_units_alone_when_a_release_fails() {
  release v1 first
  local units_before
  units_before=$(describe_installed_units)
  : >"$FAKE_SYSTEMCTL_LOG"

  FAKE_UNREACHABLE_TAG=v2 expect_release_to_fail v2 second
  FAKE_UNHEALTHY_TAG=v2 expect_release_to_fail v2 second
  FAKE_UNHEALTHY_TAG=v2 expect_release_to_fail v2 ''

  [ "$(describe_installed_units)" = "$units_before" ] || fail 'a failed release changed the installed units'
  [ ! -s "$FAKE_SYSTEMCTL_LOG" ] || fail 'a failed release touched systemd'
  expect_installed first 'Hello from the first release.' '*-*-* 01:00:00'
}

it_puts_the_previous_units_back_when_systemd_refuses_the_new_ones() {
  release v1 first
  local units_before
  units_before=$(describe_installed_units)
  expect_release_to_fail v2 refused
  [ "$(describe_installed_units)" = "$units_before" ] || fail 'the previous units are not back as they were'
  expect_installed first 'Hello from the first release.' '*-*-* 01:00:00'
}

it_puts_the_previous_units_back_when_the_after_release_command_fails() {
  release v1 first
  local units_before
  units_before=$(describe_installed_units)
  AFTER_RELEASE_COMMAND=false expect_release_to_fail v2 second
  [ "$(describe_installed_units)" = "$units_before" ] || fail 'the previous units are not back as they were'
}

it_takes_over_a_timer_the_app_installed_itself() {
  local own_installer=$test_dir/install-own-contact-notice.sh own_units
  AFTER_RELEASE_COMMAND=$own_installer release v1 ''
  own_units=$(describe_contact_notice)
  : >"$FAKE_SYSTEMCTL_LOG"

  expect_release_to_fail v2 contact-notice-refused
  [ "$(describe_contact_notice)" = "$own_units" ] || fail "the app's own timer is not back as it was"
  [ "$(tail -n 1 "$FAKE_SYSTEMCTL_LOG")" = 'enable --now release-contact-notice.timer' ] ||
    fail "the app's own timer was not started again"
  [ ! -e "$APP_DIRECTORY/host-units" ] || fail 'the units folder is still on the host'
  echo "   installed: the app's own timer, as it was"

  release v2 contact-notice
  expect_line "$SYSTEMD_DIRECTORY/release-contact-notice.timer" 'OnCalendar=*-*-* 02:00:00'
  echo "   installed: the timer from HOST_UNITS"

  AFTER_RELEASE_COMMAND=$own_installer release v1 ''
  [ "$(describe_contact_notice)" = "$own_units" ] || fail "going back lost the app's own timer"
  echo "   installed: the app's own timer, after going back"

  echo "-- goes back to a nuwa that leaves the units folder in place, then moves again"
  release v2 contact-notice
  "$own_installer"
  expect_release_to_fail v3 contact-notice-refused
  [ "$(describe_contact_notice)" = "$own_units" ] || fail "nuwa's old copy came back, not the app's own timer"
  echo "   installed: the app's own timer, as it was"
}

describe_contact_notice() {
  (cd "$SYSTEMD_DIRECTORY" && sha256sum release-contact-notice.service release-contact-notice.timer)
}

it_removes_units_a_release_does_not_have() {
  touch "$nuwa_own_unit" "$other_app_unit"
  release v1 first
  release v0 ''
  expect_no_app_units
  expect_line "$FAKE_SYSTEMCTL_LOG" 'disable --now release-greeting.timer'
  local kept_unit
  for kept_unit in "$nuwa_own_unit" "$other_app_unit"; do
    [ -e "$kept_unit" ] || fail "it removed $kept_unit, which is not the app's"
  done
}

it_finishes_a_unit_change_that_was_cut_off() {
  release v1 first
  mv "$APP_DIRECTORY/host-units" "$APP_DIRECTORY/host-units.previous"
  release v0 ''
  expect_no_app_units
}

it_refuses_units_it_cannot_install() {
  release v1 first
  : >"$FAKE_DOCKER_LOG"
  write_host_directory "$APP_DIRECTORY/host" second
  mv "$APP_DIRECTORY/host/app-units/greeting.timer" "$APP_DIRECTORY/host/app-units/backup.timer"
  expect_refusal "deploy/units/backup.timer has the name of a unit nuwa installs itself; rename it."
  mv "$APP_DIRECTORY/host/app-units/backup.timer" "$APP_DIRECTORY/host/app-units/release-request.timer"
  expect_refusal "deploy/units/release-request.timer has the name of a unit nuwa installs itself; rename it."
  rm "$APP_DIRECTORY"/host/app-units/*.{timer,service}
  expect_refusal "HOST_UNITS names deploy/units, which has no .service or .timer file."
  [ ! -s "$FAKE_DOCKER_LOG" ] || fail 'the release began before its units were checked'
  expect_installed first 'Hello from the first release.' '*-*-* 01:00:00'
}

# v3 is pushed while v2 is being released, and then fails: v2 must be left serving with v2's units.
it_keeps_a_running_release_to_its_own_files() {
  release v1 first
  write_push_script v2 second
  write_push_script v3 first

  echo "-- pushes v2, which takes a while, then v3, which never becomes healthy"
  FAKE_SLOW_TAG=v2 bash "$scratch_dir/push-v2.sh" >"$scratch_dir/push-v2.log" 2>&1 &
  local push_of_v2=$!
  wait_for_a_release_to_run
  FAKE_UNHEALTHY_TAG=v3 bash "$scratch_dir/push-v3.sh" >"$scratch_dir/push-v3.log" 2>&1 &
  local push_of_v3=$!
  wait_for_output "$scratch_dir/push-v3.log" 'Another release is running; waiting for it to end.'
  touch "$FAKE_RESUME_FILE"

  wait "$push_of_v2" || { cat "$scratch_dir/push-v2.log"; fail 'v2 was not released'; }
  ! wait "$push_of_v3" || fail 'v3 was released'
  expect_line "$APP_DIRECTORY/.env" 'IMAGE_TAG=v2'
  expect_installed second 'Hello from the second release.' '*-*-* 05:00:00'
}

# The script deploy-to-host.sh sends to the host.
write_push_script() {
  local tag=$1 units=$2 checkout=$scratch_dir/checkout-$1
  mkdir -p "$checkout/deploy" "$FAKE_AWS_DIR"
  touch "$checkout/docker-compose.yml"
  write_host_directory "$checkout/host" "$units"
  mv "$checkout/host/nuwa.env" "$checkout/deploy/nuwa.env"
  mv "$checkout/host/app-units" "$checkout/deploy/units"
  (cd "$checkout" && PATH=$nuwa_root/test/deploy/fake-aws:$PATH NUWA_CONFIG=deploy/nuwa.env REGISTRY=$registry IMAGE_TAG=$tag \
    "$nuwa_root/host/deploy-to-host.sh" >/dev/null)
  jq -r '.commands[0]' "$FAKE_AWS_DIR/parameters.json" >"$scratch_dir/push-$tag.sh"
}

# A handler from an earlier nuwa holds the lock without saying so, and may call this activate-release.sh.
it_releases_under_a_lock_its_caller_holds() {
  write_host_directory "$APP_DIRECTORY/host" first
  # shellcheck disable=SC2016 # The inner shell expands these.
  timeout 20 bash -c 'exec {release_lock}>"$1"; flock "$release_lock"; "$2" v1 "$3"' \
    caller "$release_lock" "$APP_DIRECTORY/host/activate-release.sh" "$registry" >/dev/null 2>&1 ||
    fail 'the release waited for the lock its own caller holds'
  expect_installed first 'Hello from the first release.' '*-*-* 01:00:00'

  echo "-- releases v2 while something else holds the lock"
  write_host_directory "$APP_DIRECTORY/host" second
  : >"$FAKE_DOCKER_LOG"
  local other_release release_of_v2
  exec {other_release}>"$release_lock"
  flock "$other_release"
  "$APP_DIRECTORY/host/activate-release.sh" v2 "$registry" >"$scratch_dir/v2.log" 2>&1 {other_release}>&- &
  release_of_v2=$!
  wait_for_output "$scratch_dir/v2.log" 'Another release is running; waiting for it to end.'
  [ ! -s "$FAKE_DOCKER_LOG" ] || fail 'two releases ran at once'
  exec {other_release}>&-
  wait "$release_of_v2" || fail 'v2 was not released once the lock was free'
  expect_installed second 'Hello from the second release.' '*-*-* 05:00:00'
}

wait_for_output() {
  local attempt
  for attempt in $(seq 1 50); do
    ! grep -qF "$2" "$1" || return 0
    sleep 0.1
  done
  echo "   (after $attempt attempts, no line: $2)"
}

it_tells_when_a_release_is_running() {
  release v1 first
  expect_no_release_running

  echo "-- releases v2, which takes a while"
  write_host_directory "$APP_DIRECTORY/host" second
  FAKE_SLOW_TAG=v2 setsid "$APP_DIRECTORY/host/activate-release.sh" v2 "$registry" >/dev/null 2>&1 &
  local cut_off_release=$!
  wait_for_a_release_to_run
  echo "   release.lock is held: a release is running"

  echo "-- cuts it off"
  kill -KILL -- "-$cut_off_release"
  wait "$cut_off_release" 2>/dev/null || true
  [ -e "$APP_DIRECTORY/.env.previous" ] || fail 'the release was not cut off part way'
  expect_no_release_running
}

it_follows_the_version_released_on_request() {
  export RELEASE_ON=request RELEASE_REQUESTER_UID
  RELEASE_REQUESTER_UID=$(id -u)
  stage v1.0.0 first
  stage v1.1.0 second
  stage v1.2.0 ''
  stage v1.3.0 refused

  request v1.0.0 released
  expect_installed first 'Hello from the first release.' '*-*-* 01:00:00'
  FAKE_UNHEALTHY_TAG=v1.1.0 request v1.1.0 rolled-back
  expect_installed first 'Hello from the first release.' '*-*-* 01:00:00'
  request v1.3.0 rolled-back
  expect_installed first 'Hello from the first release.' '*-*-* 01:00:00'
  request v1.1.0 released
  expect_installed second 'Hello from the second release.' '*-*-* 05:00:00'
  request v1.2.0 released
  expect_no_app_units
  request v1.0.0 released
  expect_installed first 'Hello from the first release.' '*-*-* 01:00:00'

  echo "-- asks for v1.1.0, which takes a while"
  echo v1.1.0 >"$request_dir/version"
  FAKE_SLOW_TAG=v1.1.0 setsid "$APP_DIRECTORY/host/handle-release-request.sh" >/dev/null 2>&1 &
  local cut_off_handler=$!
  wait_for_a_release_to_run
  echo "   release.lock is held: a release is running"
  kill -KILL -- "-$cut_off_handler"
  wait "$cut_off_handler" 2>/dev/null || true
  expect_no_release_running
  unset RELEASE_ON
}

# Docker is faked here, so a broken guard shows up as a recorded call and starts nothing.
it_boots_systemd_nowhere_but_on_github_actions() {
  expect_no_systemd_test
  expect_no_systemd_test GITHUB_ACTIONS=true
  expect_no_systemd_test GITHUB_ACTIONS=true RUNNER_ENVIRONMENT=self-hosted
  if "$test_dir/systemd/check-host-units.sh" 2>/dev/null; then fail 'the systemd checks ran outside their container'; fi
  ! grep -q run-systemd-tests "$nuwa_root/package.json" "$nuwa_root/ptah.config.json" ||
    fail 'a command run on a laptop includes the systemd tests'
}

expect_no_systemd_test() {
  local refusal
  if refusal=$(env -u GITHUB_ACTIONS -u RUNNER_ENVIRONMENT "$@" "$test_dir/run-systemd-tests.sh" 2>&1); then
    fail "the systemd tests ran with [$*]"
  fi
  echo "   with [$*]: $refusal"
  [[ $refusal == *'only on GitHub Actions.' ]] || fail 'the refusal does not say where it may run'
  [ ! -s "$FAKE_DOCKER_LOG" ] || fail 'it called Docker before refusing'
}

start_a_fresh_host() {
  rm -rf "${scratch_dir:?}"/*
  mkdir -p "$SYSTEMD_DIRECTORY" "$HOST_CONFIG_DIRECTORY"
  touch "$FAKE_SYSTEMCTL_LOG" "$FAKE_DOCKER_LOG"
  prepare_the_host
}

stage() {
  local version=$1 units=$2 incoming=$APP_DIRECTORY/releases/$1.incoming
  mkdir -p "$incoming"
  touch "$incoming/docker-compose.yml"
  write_host_directory "$incoming/host" "$units"
  "$incoming/host/stage-release.sh" "$version" "$registry" >/dev/null
  echo "release/app:$version" >>"$FAKE_ECR_IMAGES"
  echo "-- stages $version, with ${units:-no} units"
}

request() {
  local version=$1 expected_state=$2
  echo "-- asks for $version"
  echo "$version" >"$request_dir/version"
  timeout 30 "$APP_DIRECTORY/host/handle-release-request.sh" >"$scratch_dir/handler.log" 2>&1 ||
    { cat "$scratch_dir/handler.log"; fail 'the request handler failed'; }
  echo "   $(jq -r '"\(.state): \(.reason)"' "$status_file")"
  [ "$(jq -r .state "$status_file")" = "$expected_state" ] || fail "expected $expected_state"
}

expect_refusal() {
  local refusal
  if refusal=$("$APP_DIRECTORY/host/activate-release.sh" v2 "$registry" 2>&1); then fail 'the units were accepted'; fi
  echo "   $refusal"
  [ "$refusal" = "$1" ] || fail "expected the refusal: $1"
}

describe_installed_units() {
  (cd "$scratch_dir" && find app/host-units systemd -type f -printf '%p %m ' -exec sha256sum {} \; | sort)
}

# The same check the README gives an app's own scripts.
is_release_running() {
  ! flock --nonblock --shared "$release_lock" true
}

expect_no_release_running() {
  ! is_release_running || fail 'release.lock is held with no release running'
  echo "   release.lock is free: no release is running"
}

wait_for_a_release_to_run() {
  local attempt
  for attempt in $(seq 1 100); do
    if is_release_running && grep -q 'compose pull' <(tail -n 1 "$FAKE_DOCKER_LOG"); then return 0; fi
    sleep 0.1
  done
  fail "release.lock was never held (attempt $attempt)"
}

main
