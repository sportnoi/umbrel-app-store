#!/bin/sh
# Install (or reinstall) the local registry systemd unit on the Umbrel host.
#
# Run this after every umbrelOS update. An update replaces the OS partition,
# which deletes /etc/systemd/system/local-registry.service — the symptom is
# "Unit local-registry.service not found", and then every app update fails
# with "connection refused" on localhost:5000. /home/umbrel survives, so the
# registry's stored images do not need re-mirroring; only the unit is lost.
#
#   sudo sh install-local-registry.sh
#
# Safe to run when the unit is already installed: it rewrites the same file
# and restarts the service.
set -e

if [ "$(id -u)" -ne 0 ]; then
  echo "Run with sudo: sudo sh $0" >&2
  exit 1
fi

mkdir -p /home/umbrel/registry-data
chown 1000:1000 /home/umbrel/registry-data

cat > /etc/systemd/system/local-registry.service <<'EOF'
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
EOF

systemctl daemon-reload
systemctl enable --now local-registry

# Give the container a moment to bind the port before reporting.
i=0
while [ $i -lt 20 ]; do
  if curl -fs http://localhost:5000/v2/_catalog >/dev/null 2>&1; then
    echo "registry up: $(curl -s http://localhost:5000/v2/_catalog)"
    exit 0
  fi
  i=$((i + 1))
  sleep 1
done

echo "Unit installed but the registry did not answer within 20s." >&2
echo "Check: sudo journalctl -u local-registry --no-pager -n 30" >&2
exit 1
