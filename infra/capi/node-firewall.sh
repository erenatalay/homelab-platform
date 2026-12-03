#!/usr/bin/env bash
# Turns the Proxmox VM firewall ON for the cluster nodes, with an automatic rollback.
#
#   make node-firewall           apply (checks before, checks after, rolls back on failure)
#   make node-firewall CHECK=1   only run the reachability checks
#
# Why a script and not Terraform: the nodes are created by CAPMOX, which writes net0 itself and
# has no way to set `firewall=1` on it — and a VM firewall filters nothing on a NIC without that
# flag (infra/proxmox/firewall.tf, "Attaching to cluster VMs"). Run again whenever CAPI creates
# or replaces a node.
#
# Safety: the VM firewall cannot lock you out of Proxmox itself (that's the host firewall), so
# the rollback below always has a path. What it CAN break is everything behind the node:
# kubectl, SSH, the apps. Those are exactly what the checks test.
set -euo pipefail
export KUBECONFIG="${KUBECONFIG:-$HOME/.kube/proxmox-lab.yaml}"

PVE_HOST="${PVE_HOST:-pve.your-tailnet.ts.net}"
PVE_NODE="${PVE_NODE:-pve}"
TAILNET="${TAILNET:-your-tailnet.ts.net}"
# Tailnet web addresses to probe, space separated (none by default: public apps go through the tunnel).
APPS="${APPS:-}"
DNS_VIP="${DNS_VIP:-10.10.1.53}"   # address plan: dns_vip (infra/check-network.py)
API="https://$PVE_HOST:8006/api2/json"

TOKEN="${TF_VAR_pve_api_token:-$(security find-generic-password -a "$USER" -s platform-lab/pve-api-token -w 2>/dev/null || true)}"
[ -n "$TOKEN" ] || { echo "ERROR: no Proxmox API token (Keychain: platform-lab/pve-api-token)" >&2; exit 1; }
pve() { curl -fsS --max-time 20 -H "Authorization: PVEAPIToken=$TOKEN" "$@"; }

# ── Reachability: what a wrong rule would cut ───────────────────────────────
checks() {
  local ok=0
  # --request-timeout: without it kubectl waits on a dead connection for minutes and the script looks hung
  # (the very moment this check exists for: the firewall just cut the API).
  if kubectl --request-timeout=10s get --raw /readyz >/dev/null 2>&1; then echo "  ✓ kube-apiserver (10.10.1.5:6443)"
  else echo "  ✗ kube-apiserver"; ok=1; fi
  for ip in $(kubectl --request-timeout=10s get nodes -o jsonpath='{.items[*].status.addresses[?(@.type=="InternalIP")].address}' 2>/dev/null); do
    if nc -z -w5 "$ip" 22 2>/dev/null; then echo "  ✓ SSH $ip:22"; else echo "  ✗ SSH $ip:22"; ok=1; fi
  done
  for app in $APPS; do
    code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 15 "https://$app.$TAILNET/" || true)
    if [ "$code" = 200 ]; then echo "  ✓ https://$app.$TAILNET ($code)"; else echo "  ✗ https://$app.$TAILNET ($code)"; ok=1; fi
  done
  # VPC DNS (ADR-0024), only once it's deployed: 53/udp is the one non-TCP port the rules open.
  if command -v dig >/dev/null && kubectl --request-timeout=10s -n vpc-dns get svc vpc-dns >/dev/null 2>&1; then
    if [ -n "$(dig +short +time=3 +tries=2 api.lab.internal @"$DNS_VIP" 2>/dev/null)" ]; then
      echo "  ✓ VPC DNS ($DNS_VIP:53/udp)"
    else echo "  ✗ VPC DNS ($DNS_VIP:53/udp)"; ok=1; fi
  fi
  return $ok
}

echo "==> Access (before)"
checks || { echo "ERROR: access is already broken before the firewall is on; fix that first." >&2; exit 1; }
[ -z "${CHECK:-}" ] || exit 0

# CAPI-managed nodes = the VMs in the `capi` pool (infra/proxmox/capmox.tf).
vmids=$(pve "$API/pools/capi" | jq -r '.data.members[]? | select(.type=="qemu") | .vmid')
[ -n "$vmids" ] || { echo "ERROR: no VM in the 'capi' pool" >&2; exit 1; }

# macOS bash 3.2 has no associative arrays: keep each VM's original net0 in a temp file.
old_net0=$(mktemp)
trap 'rm -f "$old_net0"' EXIT
rollback() {
  echo "==> ROLLING BACK"
  for id in $vmids; do
    net0=$(awk -v id="$id" '$1==id {print $2}' "$old_net0")
    [ -n "$net0" ] && pve -X PUT "$API/nodes/$PVE_NODE/qemu/$id/config" \
      --data-urlencode "net0=$net0" >/dev/null || true
    pve -X PUT "$API/nodes/$PVE_NODE/qemu/$id/firewall/options" -d enable=0 >/dev/null || true
    echo "  ↺ VM $id: firewall off, net0 restored"
  done
}

for id in $vmids; do
  net0=$(pve "$API/nodes/$PVE_NODE/qemu/$id/config" | jq -r '.data.net0')
  echo "$id $net0" >> "$old_net0"
  # Options first (ipfilter OFF — kube-vip answers from extra addresses), THEN the NIC flag:
  # filtering starts the moment net0 carries firewall=1.
  pve -X PUT "$API/nodes/$PVE_NODE/qemu/$id/firewall/options" \
    -d enable=1 -d policy_in=DROP -d policy_out=ACCEPT -d ipfilter=0 -d macfilter=1 -d log_level_in=info >/dev/null
  case "$net0" in
    *firewall=1*) echo "  VM $id: net0 already firewall=1" ;;
    *) pve -X PUT "$API/nodes/$PVE_NODE/qemu/$id/config" --data-urlencode "net0=${net0},firewall=1" >/dev/null
       echo "  VM $id: firewall on (net0 firewall=1)" ;;
  esac
done

echo "==> Access (after) — 3 tries"
for try in 1 2 3; do
  sleep 10
  if checks; then echo "done: the node firewall is on and everything is reachable."; exit 0; fi
  echo "  try $try failed"
done
rollback
echo "ERROR: access broke with the firewall on; rolled back. Rules: infra/proxmox/firewall.tf (k8s-node)" >&2
exit 1
