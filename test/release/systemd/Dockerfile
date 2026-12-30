FROM debian:bookworm-slim
# Without dbus, Debian's getty-static.service opens logins on tty2 to tty6.
RUN apt-get update && apt-get install --yes --no-install-recommends dbus systemd && rm -rf /var/lib/apt/lists/*
RUN systemctl mask getty@.service getty-static.service autovt@.service serial-getty@.service console-getty.service \
  systemd-logind.service
COPY boot-systemd.sh /usr/local/bin/boot-systemd
COPY check-no-terminals.sh /usr/local/bin/check-no-terminals
# check-host-units.sh changes the systemd it runs beside, so it looks for this file first.
RUN touch /nuwa-systemd-test
STOPSIGNAL SIGRTMIN+3
CMD ["boot-systemd"]
