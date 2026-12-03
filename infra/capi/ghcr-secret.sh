#!/usr/bin/env bash
# Puts the GHCR pull token into the cluster's secret vault: secrets/ghcr-pull-token (ADR-0019).
# External Secrets copies it into every project namespace as `ghcr-pull`
# (k8s/tenant/templates/app-secrets.yaml) — one write here, every environment follows.
#
#   make ghcr-secret
#
# The token never passes through this repo or a chat: it is read from the macOS Keychain, the
# environment, or typed at a hidden prompt on YOUR machine, and goes straight into the cluster.
#
# Token: GitHub → Settings → Developer settings → Personal access tokens → Tokens (classic),
# scope `read:packages` ONLY. Optionally keep it in the Keychain so re-runs don't ask:
#
#   security add-generic-password -a "$USER" -s platform-lab/ghcr-pull-token -w
#
# Rotation: run this again with the new token. ExternalSecrets refresh hourly; this script
# forces an immediate refresh so you don't have to wait.
set -euo pipefail
export KUBECONFIG="${KUBECONFIG:-$HOME/.kube/proxmox-lab.yaml}"

GHCR_USER="${GHCR_USER:-your-github-user}"

TOKEN="${GHCR_TOKEN:-$(security find-generic-password -a "$USER" -s platform-lab/ghcr-pull-token -w 2>/dev/null || true)}"
if [ -z "$TOKEN" ]; then
  read -rsp "GHCR token (read:packages, not echoed): " TOKEN
  echo
fi
[ -n "$TOKEN" ] || { echo "ERROR: empty token" >&2; exit 1; }
kubectl get nodes >/dev/null 2>&1 || { echo "ERROR: cannot reach the cluster" >&2; exit 1; }
kubectl get namespace secrets >/dev/null 2>&1 \
  || { echo "ERROR: no 'secrets' namespace (ArgoCD has not synced the 'secret-store' app yet)" >&2; exit 1; }

kubectl -n secrets create secret generic ghcr-pull-token \
  --from-literal=username="$GHCR_USER" --from-literal=token="$TOKEN" \
  --dry-run=client -o yaml | kubectl apply -f - >/dev/null
echo "  ✓ secrets/ghcr-pull-token"

# Refresh now instead of within the hour, in every namespace that copies it.
now=$(date +%s)
kubectl get externalsecrets -A --no-headers 2>/dev/null | awk '$2=="ghcr-pull"{print $1}' | while read -r ns; do
  kubectl -n "$ns" annotate externalsecret ghcr-pull force-sync="$now" --overwrite >/dev/null
  echo "  ✓ $ns/ghcr-pull refreshed"
done
echo "done. Status: kubectl get externalsecrets -A"
