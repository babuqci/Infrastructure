#!/bin/sh
# Certbot deploy hook: copy the renewed cert where Asterisk and nginx read it, then reload them.
set -e
L=${RENEWED_LINEAGE:-/etc/letsencrypt/live/voiceip.qcicloud.com}
IDS=$(cat /opt/voiceip/.asterisk-ids)
install -m 0644 "$L/fullchain.pem" /data/asterisk/keys/fullchain.pem
install -m 0600 -o "${IDS%:*}" -g "${IDS#*:}" "$L/privkey.pem" /data/asterisk/keys/privkey.pem
install -m 0644 "$L/fullchain.pem" /data/nginx/certs/fullchain.pem
install -m 0600 "$L/privkey.pem" /data/nginx/certs/privkey.pem
# PJSIP does not reload TLS transports in place, so restart Asterisk (drops live calls).
if [ -n "$(docker ps -q -f name=^asterisk$)" ]; then docker restart asterisk; fi
if [ -n "$(docker ps -q -f name=^provisioning$)" ]; then docker exec provisioning nginx -s reload; fi
