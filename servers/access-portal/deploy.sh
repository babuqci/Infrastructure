#!/bin/bash
# Deploy the access portal from this checkout: bundle -> Mac Studio (az login) -> Run Command on the VM.
set -euo pipefail
HOST=${QCI_HOST:-qciadmin@mac.attlocal.net}
cd "$(dirname "$0")/../.."
bundle=$(COPYFILE_DISABLE=1 tar czf - --exclude __pycache__ -C src qci_access -C ../servers/access-portal . | base64 | tr -d '\n')
out=$(ssh "$HOST" 'f=$(mktemp) && trap "rm -f $f" EXIT && cat > $f && PATH=/opt/homebrew/bin:$PATH az vm run-command invoke \
  --subscription b7e90e29-6cd5-4df4-bdbd-1bf574510709 -g QCIDevelopment -n CustomerChatalyticsServer \
  --command-id RunShellScript --scripts @$f --query "value[0].message" -o tsv' <<EOF
#!/bin/bash
d=\$(mktemp -d)
echo '$bundle' | base64 -d | tar xz -C "\$d" --no-same-owner
bash "\$d/setup.sh"; code=\$?
rm -rf "\$d"
echo "exit \$code"
EOF
)
echo "$out"
grep -qx "exit 0" <<<"$out"  # Run Command reports success even when setup.sh failed
