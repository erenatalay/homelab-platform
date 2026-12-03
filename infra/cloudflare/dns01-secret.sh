#!/usr/bin/env bash
# Puts the Cloudflare token cert-manager uses for DNS-01 certificates into the cluster
# (dev.example.com / api-dev.example.com, ADR-0028).
#
#   make cloudflare-dns01-secret
#
# This is a SEPARATE, narrow token (Zone · DNS · Edit on example.com only), not the Terraform one:
# the secret lives in the cluster, and that token must not be able to edit tunnels or WAF rules.
#
#   security add-generic-password -a "$USER" -s platform-lab/cloudflare-dns01-token -w
set -euo pipefail
export KUBECONFIG="${KUBECONFIG:-$HOME/.kube/proxmox-lab.yaml}"

TOKEN="${CLOUDFLARE_DNS01_TOKEN:-$(security find-generic-password -a "$USER" -s platform-lab/cloudflare-dns01-token -w 2>/dev/null || true)}"
if [ -z "$TOKEN" ]; then
  echo "ERROR: no platform-lab/cloudflare-dns01-token in the Keychain (command at the top of this file)." >&2
  exit 1
fi
kubectl get nodes >/dev/null 2>&1 || { echo "ERROR: cannot reach the cluster" >&2; exit 1; }

kubectl -n cert-manager create secret generic cloudflare-dns01-token \
  --from-literal=token="$TOKEN" --dry-run=client -o yaml | kubectl apply -f -
echo "done: cert-manager/cloudflare-dns01-token created."
