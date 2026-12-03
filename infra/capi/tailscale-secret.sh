#!/usr/bin/env bash
# Creates the Secret the Tailscale operator reads its OAuth client from.
#
#   make tailscale-secret
#
# The credentials never pass through this repo or a chat: they are read from the macOS Keychain
# (or the environment) on YOUR machine and go straight into the cluster.
#
#   security add-generic-password -a "$USER" -s platform-lab/tailscale-operator-client-id -w
#   security add-generic-password -a "$USER" -s platform-lab/tailscale-operator-client-secret -w
#
# (`-w` with no value makes `security` prompt for it.) Same lookup platform.sh uses.
set -euo pipefail
export KUBECONFIG="${KUBECONFIG:-$HOME/.kube/proxmox-lab.yaml}"

TS_ID="${TS_OPERATOR_CLIENT_ID:-$(security find-generic-password -a "$USER" -s platform-lab/tailscale-operator-client-id -w 2>/dev/null || true)}"
TS_SECRET="${TS_OPERATOR_CLIENT_SECRET:-$(security find-generic-password -a "$USER" -s platform-lab/tailscale-operator-client-secret -w 2>/dev/null || true)}"
if [ -z "$TS_ID" ] || [ -z "$TS_SECRET" ]; then
  echo "ERROR: no OAuth credentials. Add them to the Keychain first (commands at the top of this file)." >&2
  exit 1
fi
kubectl get nodes >/dev/null 2>&1 || { echo "ERROR: cannot reach the cluster" >&2; exit 1; }

kubectl create namespace tailscale --dry-run=client -o yaml | kubectl apply -f -
kubectl -n tailscale create secret generic operator-oauth \
  --from-literal=client_id="$TS_ID" --from-literal=client_secret="$TS_SECRET" \
  --dry-run=client -o yaml | kubectl apply -f -
echo "done: tailscale/operator-oauth created. ArgoCD installs the operator (tailscale-operator app)."
