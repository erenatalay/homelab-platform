#!/usr/bin/env bash
# Prod worker pool (workers.yaml, ADR-0029): show what would change, then apply it.
#
#   make workers              # asks first, then applies
#   make workers CHECK=1      # server-side dry run only, changes nothing
#
# Only touches the worker pool objects (MachineDeployment lab-prod and its templates). The control
# plane lives in cluster.yaml and is NOT applied here on purpose: editing a live KThreesControlPlane
# rolls the control plane onto a second VM.
set -euo pipefail
cd "$(dirname "$0")"

# shellcheck disable=SC1091
set -a; . ./versions.env; set +a
: "${K3S_VERSION:?versions.env}"

KUBECONFIG="${KUBECONFIG:-$HOME/.kube/proxmox-lab.yaml}"
export KUBECONFIG

if [ -z "${VM_SSH_KEYS:-}" ]; then
  for k in "$HOME"/.ssh/id_ed25519_lab.pub "$HOME"/.ssh/id_ed25519.pub "$HOME"/.ssh/id_ecdsa.pub "$HOME"/.ssh/id_rsa.pub; do
    if [ -r "$k" ]; then VM_SSH_KEYS="$(cat "$k")"; break; fi
  done
fi
: "${VM_SSH_KEYS:?no public key under ~/.ssh: ssh-keygen -t ed25519}"
export VM_SSH_KEYS

command -v envsubst >/dev/null || { echo "envsubst missing: brew install gettext"; exit 1; }
render() { envsubst '${K3S_VERSION} ${VM_SSH_KEYS}' < workers.yaml; }

echo "== server-side dry run (k3s ${K3S_VERSION}) =="
render | kubectl apply --server-side --dry-run=server -f -

if [ "${CHECK:-}" = "1" ]; then
  echo "CHECK=1: nothing was changed."
  exit 0
fi

echo
echo "This creates 2 VMs (4 GB / 2 vCPU each) on the Proxmox host. Host RAM must have room:"
echo "  Proxmox ~3.5 GB + control plane ~8 GB + 2 × 4 GB = ~19.5 GB of 28 GB."
read -r -p "Apply? [y/N] " answer
[ "$answer" = "y" ] || { echo "cancelled."; exit 1; }

render | kubectl apply --server-side --field-manager=workers-sh -f -

echo
echo "Watch the machines come up (clone + boot + join, ~3-5 min each):"
echo "  kubectl -n cluster-lab get machinedeployment,machines"
echo "  kubectl get nodes -L platform-lab.io/nonprod"
echo "AFTER the first worker is Ready, check the SSD pool: ssh root@<proxmox> lvs pve/data (docs/runbooks/prod-nodes.md)."
