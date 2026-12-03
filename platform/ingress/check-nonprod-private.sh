#!/usr/bin/env bash
# dev, test and PR previews must NEVER be reachable from the internet; only over the VPN (ADR-0028).
#
# How a service becomes public here: (1) the Cloudflare tunnel routes a hostname to it, and the tunnel
# reaches only what its NetworkPolicy lets in (`*-tunnel` namespace), or (2) the chart's second,
# "public" Ingress (`ingress.public`, a `<service>-public` Ingress built for tunnel/LB traffic).
# A normal Ingress (Traefik at the PRIVATE VPC address, or Tailscale) is VPN-only by network design.
#
# Renders every non-prod environment file (anything but prod.yaml) with the real chart and fails if
#   - there is a `<service>-public` Ingress, or
#   - the NetworkPolicy lets the public tunnel's namespace in.
# The Cloudflare side has its own guards (infra/cloudflare: `check "only_prod_is_public"`, and
# `traefik_vip` must be a private address).
set -euo pipefail
cd "$(dirname "$0")/../.."
command -v helm >/dev/null || { echo "  nonprod-private: helm not installed, skipped"; exit 0; }

bad=0; n=0
for f in projects/*/envs/*/*.yaml; do
  env="$(basename "$f" .yaml)"
  [ "$env" = prod ] && continue
  svc="$(basename "$(dirname "$f")")"
  out="$(helm template "$svc" k8s/chart -f "$f" -n "nonprod-$env")"
  n=$((n + 1))
  if echo "$out" | grep -E '^kind: Ingress$' -A3 | grep -qE '^\s+name: .*-public$'; then
    echo "  ERROR: $f — ingress.public is on (second Ingress for the tunnel/LB); dev/test cannot be public"; bad=1
  fi
  if echo "$out" | grep -E 'kubernetes.io/metadata.name: .*-tunnel' >/dev/null; then
    echo "  ERROR: $f — NetworkPolicy allows the public tunnel namespace"; bad=1
  fi
done
[ "$bad" = 0 ] || exit 1
echo "  nonprod-private: $n dev/test environments are not public (VPN only)"
