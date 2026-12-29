#!/usr/bin/env bash
# Runs host/smoke-check-helpers.sh with the real curl against a local site, under the strict mode a smoke check uses.
set -euo pipefail
test_dir=$(dirname "$(readlink -f "$0")")
nuwa_root=$(dirname "$(dirname "$test_dir")")
export SITE_DOMAIN=release.example
export HOST_PUBLIC_IP=127.0.0.1

scratch_dir=$(mktemp -d)
site_log=$scratch_dir/site.log
check_log=$scratch_dir/check.log

main() {
  trap clean_up EXIT
  start_the_site
  it_finds_a_header_that_comes_early
  it_finds_a_header_that_comes_last
  it_fails_when_no_header_matches
  it_fails_when_the_site_does_not_answer
  echo "All smoke check tests passed."
}

it_finds_a_header_that_comes_early() {
  check_header "$site_url" '^cache-control: no-cache' || fail_with_log 'it missed a header before the end of the response'
  echo "Found cache-control, the first header of a long response"
}

it_finds_a_header_that_comes_last() {
  check_header "$site_url" '^strict-transport-security:' || fail_with_log 'it missed the last header'
  echo "Found strict-transport-security, the last header"
}

it_fails_when_no_header_matches() {
  ! check_header "$site_url" '^x-robots-tag:' || fail_with_log 'it passed without the header'
  expect_in_check_log "$site_url has no header matching ^x-robots-tag:"
}

it_fails_when_the_site_does_not_answer() {
  local unanswered_url=http://127.0.0.1:1/
  ! check_header "$unanswered_url" '^cache-control:' || fail_with_log 'it passed without an answer'
  expect_in_check_log "$unanswered_url did not answer"
}

# A smoke check runs with pipefail, so the helper runs in a shell of its own that has it too.
check_header() {
  bash -euo pipefail -c '. "$1"; expect_header "$2" "$3"' smoke-check \
    "$nuwa_root/host/smoke-check-helpers.sh" "$1" "$2" >"$check_log" 2>&1
}

expect_in_check_log() {
  grep -xF "$1" "$check_log" || fail_with_log "the check did not say: $1"
}

fail_with_log() {
  cat "$check_log"
  echo "FAILED: $1" >&2
  exit 1
}

start_the_site() {
  node "$test_dir/site-with-long-headers.mjs" >"$site_log" &
  site_pid=$!
  local attempt
  for attempt in $(seq 1 50); do
    [ ! -s "$site_log" ] || break
    sleep 0.1
  done
  site_url=$(<"$site_log")
  [ -n "$site_url" ] || { echo "The test site never started after $attempt attempts." >&2; exit 1; }
}

clean_up() {
  [ -z "${site_pid:-}" ] || kill "$site_pid" 2>/dev/null || true
  rm -rf "$scratch_dir"
}

main
