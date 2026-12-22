# shellcheck shell=bash
# Sourced by the release tests: the toy app's images and the checks they share.
test_image_name=nuwa-release-test
test_app_dir=$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")

# Each image carries the named migrations, and is_healthy=false builds one whose healthcheck never passes.
build_image() {
  local tag=$1 migrations=$2 is_healthy=${3:-true}
  docker build --quiet --tag "$test_image_name:$tag" \
    --build-arg MIGRATIONS="$migrations" --build-arg IS_HEALTHY="$is_healthy" "$test_app_dir" >/dev/null
}

expect_line() {
  grep -qxF "$2" "$1" || fail "$1 lacks the line: $2"
}

fail() {
  echo "FAILED: $1" >&2
  exit 1
}
