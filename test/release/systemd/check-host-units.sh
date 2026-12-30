#!/usr/bin/env bash
# Run by run-systemd-tests.sh inside its container, as root, with only Docker faked.
set -euo pipefail
[ -e /nuwa-systemd-test ] || { echo "This changes the systemd it runs beside, so it runs only in run-systemd-tests.sh's container." >&2; exit 1; }
test_dir=$(dirname "$(dirname "$(readlink -f "$0")")")
nuwa_root=$(dirname "$(dirname "$test_dir")")
scratch_dir=$(mktemp -d)
export APP_DIRECTORY=/opt/release
export DATA_DIRECTORY=/var/lib/release
export SYSTEMD_DIRECTORY=/etc/systemd/system
export AFTER_RELEASE_COMMAND=true
export FAKE_DOCKER_LOG=$scratch_dir/docker.log
export PATH=$test_dir/fake-docker:$PATH
# shellcheck source=test/release/test-helpers.sh
. "$test_dir/test-helpers.sh"
# shellcheck source=test/release/host-units-helpers.sh
. "$test_dir/host-units-helpers.sh"

main() {
  prepare_the_host
  release v1 first
  expect_scheduled_at 01:00:00
  expect_service_to_say 'Hello from the first release.'

  release v2 second
  expect_scheduled_at 05:00:00
  expect_service_to_say 'Hello from the second release.'

  FAKE_UNHEALTHY_TAG=v3 expect_release_to_fail v3 first
  expect_scheduled_at 05:00:00
  expect_release_to_fail v3 refused
  expect_scheduled_at 05:00:00
  expect_service_to_say 'Hello from the second release.'
  expect_unknown_to_systemd release-refused.timer

  release v1 ''
  expect_no_app_units
  expect_unknown_to_systemd release-greeting.timer
  expect_unknown_to_systemd release-greeting.service

  AFTER_RELEASE_COMMAND=$test_dir/install-own-contact-notice.sh release v1 ''
  expect_release_to_fail v2 contact-notice-refused
  expect_scheduled_at 03:00:00 release-contact-notice.timer
  release v2 contact-notice
  expect_scheduled_at 02:00:00 release-contact-notice.timer
  AFTER_RELEASE_COMMAND=$test_dir/install-own-contact-notice.sh release v1 ''
  expect_scheduled_at 03:00:00 release-contact-notice.timer
  echo "All systemd tests passed."
}

expect_scheduled_at() {
  local next_run timer=${2:-release-greeting.timer}
  systemctl is-enabled --quiet "$timer" || fail 'the timer would not start at boot'
  systemctl is-active --quiet "$timer" || fail 'the timer is not running'
  next_run=$(systemctl show "$timer" --property NextElapseUSecRealtime --value)
  echo "   systemd: $timer next runs $next_run"
  [[ $next_run == *" $1 "* ]] || fail "it should run at $1"
}

expect_service_to_say() {
  local said
  systemctl start release-greeting.service
  journalctl --sync
  said=$(journalctl --unit release-greeting.service --output cat --identifier greet.sh --lines 1)
  echo "   systemd: release-greeting.service says: $said"
  [ "$said" = "$1" ] || fail "it should say: $1"
}

expect_unknown_to_systemd() {
  ! systemctl cat "$1" >/dev/null 2>&1 || fail "systemd still has $1"
  ! systemctl is-active --quiet "$1" || fail "$1 is still running"
  echo "   systemd: $1 is gone"
}

main
