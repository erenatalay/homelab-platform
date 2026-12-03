#!/usr/bin/env bash
# Installs a Tailscale-issued (Let's Encrypt) certificate as Proxmox's web/API
# certificate, so Terraform, the browser and kubectl tooling can verify TLS
# instead of trusting a self-signed one.
#
# Runs on the Proxmox host, daily, from pve-tailscale-cert.timer. `tailscale cert`
# returns the cached certificate until it's close to expiry and renews it itself;
# Proxmox is only touched when the certificate actually changed.
#
# Needs: MagicDNS + HTTPS Certificates enabled (Tailscale admin → DNS), and
# PVE_FQDN in /etc/default/pve-tailscale-cert, e.g. PVE_FQDN=pve.tail1234.ts.net
set -euo pipefail

: "${PVE_FQDN:?PVE_FQDN is not set (see /etc/default/pve-tailscale-cert)}"

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

tailscale cert --cert-file "$tmp/cert.pem" --key-file "$tmp/key.pem" "$PVE_FQDN"

# pvenode stores a custom certificate here; compare before restarting pveproxy.
if cmp -s "$tmp/cert.pem" /etc/pve/local/pveproxy-ssl.pem; then
  echo "certificate for $PVE_FQDN unchanged"
  exit 0
fi

pvenode cert set "$tmp/cert.pem" "$tmp/key.pem" --force 1 --restart 1
echo "installed new certificate for $PVE_FQDN (expires $(openssl x509 -enddate -noout -in "$tmp/cert.pem" | cut -d= -f2))"
