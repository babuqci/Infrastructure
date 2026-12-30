#!/bin/bash
# Only root and qci-access may reach the metadata address, which hands out tokens for the VM's identity.
# Kept in its own chain of the "security" table, apart from ufw's rules and the Azure agent's.
set -euo pipefail
ipt() { iptables -w 10 -t security "$@"; }
ipt -N QCI-IMDS 2>/dev/null || ipt -F QCI-IMDS
ipt -A QCI-IMDS -m owner --uid-owner 0 -j ACCEPT
ipt -A QCI-IMDS -m owner --uid-owner qci-access -j ACCEPT
ipt -A QCI-IMDS -j DROP
ipt -C OUTPUT -d 169.254.169.254/32 -j QCI-IMDS 2>/dev/null || ipt -A OUTPUT -d 169.254.169.254/32 -j QCI-IMDS
