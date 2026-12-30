#!/usr/bin/env bash
# An app's own installer, run as its AFTER_RELEASE_COMMAND: installs the timer that it later hands to HOST_UNITS.
set -euo pipefail
cat >"$SYSTEMD_DIRECTORY/release-contact-notice.service" <<UNIT
[Service]
Type=oneshot
ExecStart=/bin/echo Announced by the app itself.
UNIT
cat >"$SYSTEMD_DIRECTORY/release-contact-notice.timer" <<UNIT
[Timer]
OnCalendar=*-*-* 03:00:00

[Install]
WantedBy=timers.target
UNIT
systemctl daemon-reload
systemctl enable --now release-contact-notice.timer
