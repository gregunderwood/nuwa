#!/usr/bin/env bash
# Installs a toy app's host units on a real systemd, in a container of its own, on a GitHub-hosted runner only.
set -euo pipefail

is_github_hosted_runner() {
  [ "${GITHUB_ACTIONS:-}" = true ] && [ "${RUNNER_ENVIRONMENT:-}" = github-hosted ]
}

if ! is_github_hosted_runner; then
  echo "This boots systemd in a container, which can take over the terminals of the computer it runs on and end its login session, so it runs only on GitHub Actions." >&2
  exit 1
fi

test_dir=$(dirname "$(readlink -f "$0")")
nuwa_root=$(dirname "$(dirname "$test_dir")")
image=nuwa-systemd-test
container=nuwa-systemd-test
boot_attempts=60

main() {
  docker build --quiet --tag "$image" "$test_dir/systemd" >/dev/null
  docker run --rm "$image" check-no-terminals
  trap 'docker rm --force "$container" >/dev/null 2>&1 || true' EXIT
  boot_systemd
  wait_for_systemd
  docker exec "$container" /nuwa/test/release/systemd/check-host-units.sh
}

# SYS_ADMIN, with no AppArmor or seccomp profile, lets systemd mount its cgroups. It gets none of the runner's devices.
# The data directory is a mount of its own, as on a host.
boot_systemd() {
  docker run --detach --name "$container" --cap-add SYS_ADMIN \
    --security-opt apparmor=unconfined --security-opt seccomp=unconfined --cgroupns private \
    --tmpfs /run --tmpfs /run/lock --tmpfs /var/lib/release --volume "$nuwa_root:/nuwa:ro" "$image" >/dev/null
}

wait_for_systemd() {
  local attempt
  for attempt in $(seq 1 "$boot_attempts"); do
    ! docker exec "$container" systemctl is-active --quiet multi-user.target 2>/dev/null || return 0
    sleep 1
  done
  docker logs "$container"
  docker exec "$container" systemctl list-jobs || true
  echo "systemd never started (attempt $attempt)" >&2
  exit 1
}

main
