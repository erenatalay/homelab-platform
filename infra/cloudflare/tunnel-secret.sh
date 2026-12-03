#!/usr/bin/env bash
# Puts each environment's tunnel token into the cluster, where the cloudflared pod reads it.
#
#   make cloudflare-tunnel-secret
#
# The token goes from Terraform's output straight into `kubectl`: it is never printed, never
# written to a file, never in this repo or a chat. Run it after `make cloudflare` (the first time,
# and again whenever the tunnel is recreated). Re-running with an unchanged token is harmless.
set -euo pipefail
cd "$(dirname "$0")"
export KUBECONFIG="${KUBECONFIG:-$HOME/.kube/proxmox-lab.yaml}"

kubectl get nodes >/dev/null 2>&1 || { echo "ERROR: cannot reach the cluster" >&2; exit 1; }
if [ -z "${TF_VAR_cloudflare_api_token:-}" ]; then
  echo "ERROR: run 'source infra/cloudflare/keychain-env.sh' first." >&2
  exit 1
fi

TOKENS="$(terraform output -json tunnel_tokens)"
kubectl create namespace public-tunnel --dry-run=client -o yaml | kubectl apply -f -

# Only prod has a public tunnel (Deployment `cloudflared-prod`, platform/public-tunnel/tunnel.yaml);
# dev is tailnet-only.
for env in prod; do
  token="$(printf '%s' "$TOKENS" | jq -er --arg e "$env" '.[$e]')"
  kubectl -n public-tunnel create secret generic "cloudflared-$env-token" \
    --from-literal=token="$token" --dry-run=client -o yaml | kubectl apply -f -
done
echo "done: public-tunnel/cloudflared-prod-token created."
echo "If the pod is not ready: kubectl -n public-tunnel rollout restart deploy/cloudflared-prod"
