#!/usr/bin/env bash
# Run in the image before systemd boots there: fails if that systemd could open a terminal or a login session.
set -euo pipefail

masked_units=(
  getty@.service getty-static.service autovt@.service serial-getty@.service console-getty.service
  systemd-logind.service
)

command -v dbus-daemon >/dev/null || { echo "The image has no dbus-daemon, so getty-static.service would run." >&2; exit 1; }
for masked_unit in "${masked_units[@]}"; do
  [ "$(readlink "/etc/systemd/system/$masked_unit")" = /dev/null ] ||
    { echo "$masked_unit is not masked in the image." >&2; exit 1; }
done
echo "The image has dbus-daemon, and masks ${masked_units[*]}"
