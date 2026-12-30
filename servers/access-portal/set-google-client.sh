#!/bin/bash
# Ask for the Google OAuth client ID and secret, save them and start the portal. Run with sudo on the server.
set -euo pipefail
CONF=/etc/qci-access
read -rp "Google client ID: " id
read -rsp "Google client secret (not shown): " secret; echo
[[ $id =~ ^[A-Za-z0-9._-]+\.apps\.googleusercontent\.com$ ]] || { echo "That is not a Google client ID; nothing saved."; exit 1; }
[[ $secret =~ ^[^[:space:]]+$ ]] || { echo "The secret is empty or has spaces; nothing saved."; exit 1; }
printf 'QCI_ACCESS_GOOGLE_CLIENT_ID=%s\n' "$id" > $CONF/app.env
printf '%s' "$secret" > $CONF/google_client.secret
systemctl restart qci-access
curl -fsS --retry 10 --retry-delay 1 --retry-connrefused -o /dev/null http://127.0.0.1:8010/healthz
echo "Saved. The portal is running at https://internal.qcicloud.com"
