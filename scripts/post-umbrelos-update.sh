#!/bin/sh
# Restore everything an umbrelOS update deletes from this host.
#
# umbrelOS manages its own root filesystem and replaces it on update, so
# anything under /etc and /root is gone afterwards:
#
#   /etc/systemd/system/local-registry.service        -> app updates fail with
#                                                        "connection refused"
#                                                        on localhost:5000
#   /etc/systemd/system/finance-casa-backup.{service,timer}
#                                                     -> nightly backups stop
#                                                        SILENTLY
#   /root/.docker/config.json                         -> `sudo docker pull`
#                                                        from GHCR fails with
#                                                        "unauthorized"
#
# /home/umbrel survives, so registry-data, the database and existing backups
# are intact. Only the wiring is lost.
#
# Usage:
#   sudo sh post-umbrelos-update.sh            repair and report
#   sudo sh post-umbrelos-update.sh --check    report only, change nothing
#
# Run it after every umbrelOS update, and before any release. Idempotent.

set -e

CHECK_ONLY=0
[ "${1:-}" = "--check" ] && CHECK_ONLY=1

if [ "$(id -u)" -ne 0 ]; then
  echo "Run with sudo: sudo sh $0 ${1:-}" >&2
  exit 1
fi

MANUAL=''
note_manual() { MANUAL="$MANUAL
  - $1"; }

say() { printf '%s\n' "$1"; }
say "=== umbrelOS post-update check ==="
[ "$CHECK_ONLY" -eq 1 ] && say "(--check: reporting only, nothing will be changed)"

# --- 1. The local Docker registry -------------------------------------------
say ""
say "1. Local registry unit"
if [ "$CHECK_ONLY" -eq 0 ]; then
  mkdir -p /home/umbrel/registry-data
  chown 1000:1000 /home/umbrel/registry-data
  cat > /etc/systemd/system/local-registry.service <<'UNIT'
[Unit]
Description=Local Docker registry for Umbrel app images
Requires=docker.service
After=docker.service

[Service]
Type=simple
Restart=always
RestartSec=5
ExecStartPre=-/usr/bin/docker rm -f local-registry
ExecStart=/usr/bin/docker run --rm --name local-registry \
  -p 127.0.0.1:5000:5000 \
  -v /home/umbrel/registry-data:/var/lib/registry \
  registry:2
ExecStop=/usr/bin/docker stop local-registry

[Install]
WantedBy=multi-user.target
UNIT
  # The unit cannot start without this image, and after an update the pull
  # needs working egress; do it here so the failure is legible.
  docker image inspect registry:2 >/dev/null 2>&1 || docker pull registry:2
  systemctl daemon-reload
  systemctl enable --now local-registry >/dev/null 2>&1 || true
  systemctl restart local-registry
else
  [ -f /etc/systemd/system/local-registry.service ] \
    && say "   unit file: present" || say "   unit file: MISSING"
fi
REG_EN=$(systemctl is-enabled local-registry 2>&1 || true)
REG_AC=$(systemctl is-active local-registry 2>&1 || true)
say "   enabled: $REG_EN"
say "   active:  $REG_AC"
[ "$REG_EN" = "enabled" ] || note_manual "registry unit not enabled ($REG_EN) - run this script without --check to restore it"
[ "$REG_AC" = "active" ]  || note_manual "registry not running ($REG_AC) - run this script without --check to restore it"

i=0; CATALOG=''
while [ $i -lt 20 ]; do
  CATALOG=$(curl -fs http://localhost:5000/v2/_catalog 2>/dev/null) && break
  i=$((i + 1)); sleep 1
done
if [ -n "$CATALOG" ]; then
  say "   catalog: $CATALOG"
else
  say "   catalog: NO ANSWER on localhost:5000"
  note_manual "registry not answering - sudo journalctl -u local-registry -n 30 --no-pager"
fi

# --- 2. The nightly backup timer --------------------------------------------
say ""
say "2. Nightly backup timer"
if [ ! -f /home/umbrel/scripts/backup-finance-casa.sh ]; then
  say "   backup script: MISSING at /home/umbrel/scripts/"
  note_manual "copy backup-finance-casa.sh to /home/umbrel/scripts/ (the timer runs it from there)"
else
  say "   backup script: present"
fi
if [ "$CHECK_ONLY" -eq 0 ]; then
  cat > /etc/systemd/system/finance-casa-backup.service <<'UNIT'
[Unit]
Description=Finance Casa database backup
Requires=docker.service
After=docker.service

[Service]
Type=oneshot
ExecStart=/bin/sh /home/umbrel/scripts/backup-finance-casa.sh
UNIT
  cat > /etc/systemd/system/finance-casa-backup.timer <<'UNIT'
[Unit]
Description=Nightly Finance Casa database backup

[Timer]
OnCalendar=*-*-* 03:30:00
Persistent=true

[Install]
WantedBy=timers.target
UNIT
  systemctl daemon-reload
  systemctl enable --now finance-casa-backup.timer >/dev/null 2>&1 || true
fi
BAK_EN=$(systemctl is-enabled finance-casa-backup.timer 2>&1 || true)
say "   enabled: $BAK_EN"
say "   next run: $(systemctl show finance-casa-backup.timer -p NextElapseUSecRealtime --value 2>/dev/null)"
# The timer is the silent failure: nothing else reports that it is gone, so it
# must reach the summary rather than only the body of the report.
[ "$BAK_EN" = "enabled" ] || note_manual "nightly backup timer not enabled ($BAK_EN) - NOTHING is scheduled; run this script without --check to restore it"
LATEST=$(ls -1t /home/umbrel/backups/finance-casa/*.gz 2>/dev/null | head -1)
if [ -n "$LATEST" ]; then
  say "   newest backup: $(basename "$LATEST") ($(date -r "$LATEST" '+%Y-%m-%d %H:%M'))"
  if [ -n "$(find "$LATEST" -mtime +2 2>/dev/null)" ]; then
    note_manual "newest backup is more than 2 days old - check: journalctl -u finance-casa-backup -n 30 --no-pager"
  fi
else
  say "   newest backup: NONE FOUND"
  note_manual "no backup files - run: sudo systemctl start finance-casa-backup.service"
fi

# --- 3. GHCR credentials and reachability -----------------------------------
say ""
say "3. GHCR access (needed to mirror images, not to run the app)"
if grep -q 'ghcr.io' /root/.docker/config.json 2>/dev/null; then
  say "   root docker login: present"
else
  say "   root docker login: MISSING (/root/.docker/config.json)"
  note_manual "re-login: sudo docker login ghcr.io -u sportnoi   (classic PAT, read:packages)"
fi
V4=$(curl -4 -s -o /dev/null -w '%{http_code} in %{time_total}s' --max-time 20 https://ghcr.io/v2/ 2>/dev/null || echo 'failed')
VB=$(curl    -s -o /dev/null -w '%{http_code} in %{time_total}s' --max-time 20 https://ghcr.io/v2/ 2>/dev/null || echo 'failed')
say "   reachable IPv4: $V4"
say "   reachable both: $VB"
say "   (401 is the healthy answer. If only IPv4 answers, the host is"
say "    resolving AAAA records with no working IPv6 route.)"

# --- Summary ----------------------------------------------------------------
say ""
if [ -n "$MANUAL" ]; then
  say "=== Needs you ===$MANUAL"
  exit 1
fi
say "=== All clear ==="
