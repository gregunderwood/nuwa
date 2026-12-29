#!/usr/bin/env bash
# Docker mounts the container's own cgroups read-only, and systemd needs to write to them.
set -euo pipefail
mount -o remount,rw /sys/fs/cgroup
exec /lib/systemd/systemd
