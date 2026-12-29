# shellcheck shell=bash
# Sourced by the host unit tests: a host whose releases differ only in the units they carry.
: "${nuwa_root:?}" "${test_dir:?}" "${scratch_dir:?}"

registry=nuwa.test
export APP_DIRECTORY=${APP_DIRECTORY:-$scratch_dir/app}
export DATA_DIRECTORY=${DATA_DIRECTORY:-$scratch_dir/data}

prepare_the_host() {
  mkdir -p "$APP_DIRECTORY" "$DATA_DIRECTORY"
  touch "$APP_DIRECTORY/docker-compose.yml"
}

# Like deploy-to-host.sh: nuwa's scripts, the resolved nuwa.env, and the release's units, if it has any.
write_host_directory() {
  local destination=$1 units=$2 host_units=''
  rm -rf "$destination"
  cp -R "$nuwa_root/host" "$destination"
  if [ -n "$units" ]; then
    host_units=deploy/units
    cp -R "$test_dir/host-units/$units" "$destination/app-units"
  fi
  cat >"$destination/nuwa.env" <<CONFIG
APP_NAME=release
SITE_DOMAIN=release.example
AWS_REGION=ca-central-1
IMAGES=app=Dockerfile
RELEASE_FILES=docker-compose.yml
DATABASE_SERVICE=
ALERTS_TOPIC_ARN=arn:aws:sns:ca-central-1:111111111111:release-alerts
HOST_UNITS=$host_units
CONFIG
}

# Prints what happened and answers whether the release went ahead.
release() {
  local tag=$1 units=$2
  echo "-- releases $tag, with ${units:-no} units"
  write_host_directory "$APP_DIRECTORY/host" "$units"
  "$APP_DIRECTORY/host/activate-release.sh" "$tag" "$registry" 2>&1 | sed '/^$/d; s/^/   /'
}

expect_installed() {
  local units=$1 greeting=$2 schedule=$3
  expect_line "$SYSTEMD_DIRECTORY/release-greeting.timer" "OnCalendar=$schedule"
  expect_line "$SYSTEMD_DIRECTORY/release-greeting.service" "ExecStart=$APP_DIRECTORY/host-units/greet.sh"
  [ "$("$APP_DIRECTORY/host-units/greet.sh")" = "$greeting" ] || fail "the unit does not run the $units release's script"
  echo "   installed: the $units release's timer, at $schedule, and its script"
}

expect_release_to_fail() {
  ! release "$1" "$2" || fail "the $1 release went ahead"
}

expect_no_app_units() {
  [ -z "$(find "$SYSTEMD_DIRECTORY" -name 'release-greeting*')" ] || fail 'a greeting unit is still installed'
  [ ! -e "$APP_DIRECTORY/host-units" ] || fail 'the units folder is still on the host'
  echo "   installed: none of the app's units"
}
