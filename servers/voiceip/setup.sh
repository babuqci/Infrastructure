#!/usr/bin/env bash
# Host setup for VoiceIP (voiceip.qcicloud.com): data disk, Docker, Let's Encrypt cert,
# Asterisk (PJSIP) + nginx provisioning containers. Safe to re-run.
# Expects this folder copied to /opt/voiceip. Run as root.
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
HOST=voiceip.qcicloud.com
DIR=/opt/voiceip
log() { echo "== $*"; }

# 1. Data disk (LUN 0) -> /data
D=$(readlink -f /dev/disk/azure/data/by-lun/0)
if ! mountpoint -q /data; then
  if blkid -p "$D" >/dev/null 2>&1; then
    [ "$(blkid -s LABEL -o value "$D")" = data ] || { echo "ABORT: $D has data but no 'data' label"; blkid -p "$D"; exit 1; }
  else
    [ "$(lsblk -n "$D" | wc -l)" -eq 1 ] || { echo "ABORT: $D has partitions"; exit 1; }
    log "formatting $D"
    mkfs.ext4 -q -L data "$D"
  fi
  mkdir -p /data
  grep -q ' /data ' /etc/fstab || echo "UUID=$(blkid -s UUID -o value "$D") /data ext4 defaults,nofail 0 2" >> /etc/fstab
  systemctl daemon-reload
  mount /data
fi
log "data disk: $(findmnt -no SOURCE,SIZE /data)"

# 2. Docker CE from Docker's apt repo, data on /data/docker
if ! command -v docker >/dev/null; then
  log "installing docker"
  mkdir -p /etc/docker /data/docker
  cat > /etc/docker/daemon.json <<'EOF'
{"data-root": "/data/docker", "log-driver": "json-file", "log-opts": {"max-size": "50m", "max-file": "5"}}
EOF
  apt-get update -q
  apt-get install -y -q ca-certificates curl
  install -m 0755 -d /etc/apt/keyrings
  curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
  chmod a+r /etc/apt/keyrings/docker.asc
  echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu $(. /etc/os-release && echo "$VERSION_CODENAME") stable" \
    > /etc/apt/sources.list.d/docker.list
  apt-get update -q
  apt-get install -y -q docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
  usermod -aG docker azureuser
fi
log "$(docker --version)"

# 3. Asterisk image and data folders
cd "$DIR"
docker compose build -q asterisk
echo "$(docker run --rm --entrypoint id voiceip-asterisk -u asterisk):$(docker run --rm --entrypoint id voiceip-asterisk -g asterisk)" > "$DIR/.asterisk-ids"
mkdir -p /data/asterisk/keys /data/asterisk/log/cdr-csv /data/asterisk/log/cdr-custom /data/nginx/certs /data/provisioning
chown -R "$(cat "$DIR/.asterisk-ids")" /data/asterisk

# 4. Let's Encrypt cert (standalone on port 80), copied into the containers' key folders
apt-get install -y -q certbot
mkdir -p /etc/letsencrypt/renewal-hooks/deploy
install -m 0755 "$DIR/certbot-deploy-hook.sh" /etc/letsencrypt/renewal-hooks/deploy/voiceip.sh
if [ ! -d "/etc/letsencrypt/live/$HOST" ]; then
  log "requesting certificate"
  certbot certonly --standalone -d "$HOST" --non-interactive --agree-tos --register-unsafely-without-email || true
fi
if [ -d "/etc/letsencrypt/live/$HOST" ]; then
  RENEWED_LINEAGE="/etc/letsencrypt/live/$HOST" /etc/letsencrypt/renewal-hooks/deploy/voiceip.sh
else
  # Let's Encrypt failed: start on a temporary self-signed cert; re-run this script to swap in LE.
  log "WARNING: no Let's Encrypt cert, using temporary self-signed cert"
  T=/data/selfsigned
  if [ ! -f $T/live/fullchain.pem ]; then
    mkdir -p $T/live
    openssl req -x509 -newkey rsa:2048 -nodes -days 30 -subj "/CN=$HOST" -addext "subjectAltName=DNS:$HOST" \
      -keyout $T/live/privkey.pem -out $T/live/fullchain.pem 2>/dev/null
  fi
  RENEWED_LINEAGE=$T/live /etc/letsencrypt/renewal-hooks/deploy/voiceip.sh
fi

# 5. Start
docker compose up -d
sleep 8
docker compose ps
docker exec asterisk asterisk -rx "pjsip show transports"
log "listening (non-loopback):"
ss -tulpn | grep -Ev '127\.0\.0|\[::1\]|%eth0:68' || true
