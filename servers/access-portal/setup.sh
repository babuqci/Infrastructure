#!/bin/bash
# Install or update the access portal on CustomerChatalyticsServer. Safe to run again.
# Runs as root from the unpacked bundle (see deploy.sh). Touches only qci-access files and its two nginx sites.
set -euo pipefail
SRC=$(cd "$(dirname "$0")" && pwd)
APP=/opt/qci-access CONF=/etc/qci-access HOST=internal.qcicloud.com

id qci-access &>/dev/null || useradd --system --home-dir $APP --no-create-home --shell /usr/sbin/nologin qci-access
install -d -m 755 $APP $APP/app $APP/app/qci_access $APP/app/qci_access/templates
install -d -m 750 -g qci-access $CONF
install -m 644 "$SRC"/qci_access/*.py $APP/app/qci_access/
install -m 644 "$SRC"/qci_access/templates/*.html $APP/app/qci_access/templates/
install -m 755 "$SRC/imds-guard.sh" "$SRC/set-google-client.sh" $APP/
[ -x $APP/venv/bin/python ] || python3 -m venv $APP/venv
$APP/venv/bin/pip install -q --disable-pip-version-check --require-hashes --only-binary :all: -r "$SRC/requirements.txt"
[ -s $CONF/session.key ] || (umask 077; openssl rand -hex 32 > $CONF/session.key)
[ -e $CONF/app.env ] || echo 'QCI_ACCESS_GOOGLE_CLIENT_ID=' > $CONF/app.env
[ -e $CONF/google_client.secret ] || : > $CONF/google_client.secret
chown root:qci-access $CONF/*; chmod 640 $CONF/*

install -m 644 "$SRC"/qci-access.service "$SRC"/qci-access-imds-guard.service /etc/systemd/system/
systemctl daemon-reload
systemctl enable -q qci-access-imds-guard qci-access
systemctl restart qci-access-imds-guard

site() {  # install one nginx site, or take it out again if nginx rejects it
  install -m 644 "$SRC/$1" "/etc/nginx/sites-available/$2"
  ln -sfn "/etc/nginx/sites-available/$2" "/etc/nginx/sites-enabled/$2"
  nginx -t 2>/dev/null || { unlink "/etc/nginx/sites-enabled/$2"; echo "nginx rejected $2, site disabled"; exit 1; }
  systemctl reload nginx
}
site nginx-acme.conf qci-access-acme.conf
if [ ! -e /etc/letsencrypt/live/$HOST/fullchain.pem ]; then
  certbot certonly -n --webroot --webroot-path /var/www/qci-certbot -d $HOST --deploy-hook "systemctl reload nginx"
fi
site nginx-site.conf qci-access-site.conf

if [ -s $CONF/google_client.secret ] && grep -q '=.' $CONF/app.env; then
  systemctl restart qci-access
  curl -fsS --retry 10 --retry-delay 1 --retry-connrefused -o /dev/null http://127.0.0.1:8010/healthz && echo "portal running"
else
  echo "portal installed but not started: run sudo $APP/set-google-client.sh"
fi
