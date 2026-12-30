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
curl_could_not_connect=7
curl_got_part_of_the_answer=18

main() {
  trap clean_up EXIT
  start_the_site
  it_finds_a_header_that_comes_early
  it_finds_a_header_that_comes_last
  it_fails_when_no_header_matches
  it_finds_the_expected_status
  it_says_when_the_site_does_not_answer
  it_says_when_an_answer_is_cut_off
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

it_finds_the_expected_status() {
  check_status 200 "$site_url" || fail_with_log 'it did not accept the status it expected'
  ! check_status 404 "$site_url" || fail_with_log 'it accepted another status'
  expect_in_check_log 'expected 404'
}

it_says_when_the_site_does_not_answer() {
  expect_failed_request http://127.0.0.1:1/ "$curl_could_not_connect"
}

it_says_when_an_answer_is_cut_off() {
  expect_failed_request "${site_url}cut-off" "$curl_got_part_of_the_answer"
}

expect_failed_request() {
  local url=$1 curl_status=$2
  ! check_header "$url" '^cache-control:' || fail_with_log 'expect_header passed without a whole answer'
  expect_in_check_log "the request to $url failed (curl exit status $curl_status)"
  ! check_status 200 "$url" || fail_with_log 'expect_status passed without a whole answer'
  expect_in_check_log "the request to $url failed (curl exit status $curl_status)"
}

check_header() {
  run_helper expect_header "$@"
}

check_status() {
  run_helper expect_status "$@"
}

# A smoke check runs with pipefail, so the helper runs in a shell of its own that has it too.
run_helper() {
  bash -euo pipefail -c '. "$1"; shift; "$@"' smoke-check "$nuwa_root/host/smoke-check-helpers.sh" "$@" >"$check_log" 2>&1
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
