#!/usr/bin/env bash
# Builds the cluster from scratch with Cluster API and makes it SELF-MANAGING.
#
# Cluster API needs another cluster to create a cluster (the management
# cluster). The home server has no RAM for a second cluster, so the standard
# "pivot" pattern is used:
#
#   1. A temporary kind cluster on the Mac → CAPI + CAPMOX are installed there
#   2. kind creates the real cluster on Proxmox
#   3. CAPI is installed on the real cluster too and management moves there with `clusterctl move`
#   4. kind is deleted — the real cluster now manages its own nodes
#
# Nodes run k3s (cluster-api-k3s bootstrap + control plane providers, ADR-0014).
# Written to be read and followed step by step; if any step fails it stops there
# (set -e) and can be re-run.
set -euo pipefail
cd "$(dirname "$0")"
# shellcheck source=versions.env
. ./versions.env
REPO_ROOT="$(cd ../.. && pwd)"

# ── Pinned versions ───────────────────────────────────────────────────────────
# CAPMOX v0.9 is only tested with CAPI v1.11/v1.12; check CAPMOX's
# compatibility table before moving to a newer CAPI release.
#
# CAPI is HELD at v1.12: cluster-api-k3s v0.4 still implements the v1beta1
# provider contract, which CAPI supports (deprecated) up to v1.13 and drops
# in v1.14. Don't upgrade CAPI before cluster-api-k3s ships a v1beta2-contract release.
CAPI_VERSION="v1.12.11"
CAPMOX_VERSION="v0.9.1"
IPAM_VERSION="v1.1.1"
CAPI_K3S_VERSION="v0.4.0"
# Must match the version baked into the VM template (versions.env).
export K3S_VERSION="${K3S_VERSION:?versions.env}"

HEDEF_KUBECONFIG="${HOME}/.kube/proxmox-lab.yaml"
NS="cluster-lab"

# ── Prerequisites ─────────────────────────────────────────────────────────────
# Missing tools are installed with Homebrew; Docker (or Colima) can't be, it has to run.
for tool in kind kubectl; do
  command -v "$tool" >/dev/null || brew install "$tool"
done
# clusterctl at EXACTLY the CAPI version: Homebrew ships the newest, and a
# clusterctl newer than the core it installs may refuse the k3s provider's
# v1beta1 contract. Cached per version, so a re-run downloads nothing.
CLUSTERCTL="${HOME}/.cache/platform-lab/bin/clusterctl-${CAPI_VERSION}"
if [ ! -x "$CLUSTERCTL" ]; then
  mkdir -p "$(dirname "$CLUSTERCTL")"
  os="$(uname -s | tr '[:upper:]' '[:lower:]')"; arch="$(uname -m)"; [ "$arch" = x86_64 ] && arch=amd64
  curl -fsSL -o "$CLUSTERCTL" \
    "https://github.com/kubernetes-sigs/cluster-api/releases/download/${CAPI_VERSION}/clusterctl-${os}-${arch}"
  chmod +x "$CLUSTERCTL"
fi
clusterctl() { "$CLUSTERCTL" --config "$PWD/clusterctl.yaml" "$@"; }
if ! command -v envsubst >/dev/null; then
  brew install gettext
  export PATH="$(brew --prefix gettext)/bin:$PATH"   # keg-only: not linked by default
fi
docker info >/dev/null 2>&1 || { echo "Docker (or Colima) is not running; kind needs it"; exit 1; }
# VNet gateway = the Proxmox host's address on the cluster network. Reachable
# from the Mac via the Tailscale subnet route (10.10.1.0/24), and directly from
# inside the cluster after the pivot — the same address works in both phases, the secret moves unchanged.
PROXMOX_URL="${PROXMOX_URL:-https://10.10.1.1:8006}"
# Everything below has a default, so `make cluster` needs no exports:
#   token pair  ← Terraform output (state is local; -raw works on sensitive values)
#   SSH key     ← the first public key found in ~/.ssh
tf_output() { terraform -chdir="$REPO_ROOT/infra/proxmox" output -raw "$1" 2>/dev/null || true; }
PROXMOX_TOKEN="${PROXMOX_TOKEN:-$(tf_output capmox_token_id)}"
PROXMOX_SECRET="${PROXMOX_SECRET:-$(tf_output capmox_token_secret)}"
PROXMOX_SECRET="${PROXMOX_SECRET##*=}"   # older state outputs carried the `user@realm!token=` prefix
if [ -z "${VM_SSH_KEYS:-}" ]; then
  for k in "$HOME"/.ssh/id_ed25519_lab.pub "$HOME"/.ssh/id_ed25519.pub "$HOME"/.ssh/id_ecdsa.pub "$HOME"/.ssh/id_rsa.pub; do
    if [ -r "$k" ]; then VM_SSH_KEYS="$(cat "$k")"; break; fi
  done
fi
: "${PROXMOX_TOKEN:?could not read the CAPMOX token: did make proxmox finish? (terraform output capmox_token_id)}"
: "${PROXMOX_SECRET:?could not read the CAPMOX secret: did make proxmox finish? (terraform output -raw capmox_token_secret)}"
: "${VM_SSH_KEYS:?no public key under ~/.ssh: ssh-keygen -t ed25519}"
export VM_SSH_KEYS
# `clusterctl init --infrastructure proxmox` reads these three from the
# ENVIRONMENT and writes them to CAPMOX's default credentials Secret; init stops if they aren't exported.
export PROXMOX_URL PROXMOX_TOKEN PROXMOX_SECRET

step() { printf '\n==> %s\n' "$*"; }

providerlari_kur() {
  clusterctl init \
    --core "cluster-api:${CAPI_VERSION}" \
    --bootstrap "k3s:${CAPI_K3S_VERSION}" \
    --control-plane "k3s:${CAPI_K3S_VERSION}" \
    --infrastructure "proxmox:${CAPMOX_VERSION}" \
    --ipam "in-cluster:${IPAM_VERSION}" \
    --wait-providers
}

# ── 1. Temporary management cluster ──────────────────────────────────────────
step "kind: temporary management cluster"
kind get clusters | grep -qx capi-bootstrap || kind create cluster --name capi-bootstrap
kubectl config use-context kind-capi-bootstrap

step "CAPI + CAPMOX + IPAM (into the temporary cluster)"
# clusterctl installs cert-manager too (for CAPI's webhook certificates).
# Re-runnable: `clusterctl init` fails when the providers are already installed, so after an
# interrupted attempt (e.g. CAPMOX couldn't reach Proxmox yet) just restart CAPMOX and wait.
if kubectl get deploy -n capmox-system capmox-controller-manager >/dev/null 2>&1; then
  echo "providers already installed (earlier attempt)"
  # Restart CAPMOX only if it is NOT healthy. Restarting a healthy controller can cut an
  # in-flight VM clone/configure in half and leave an unconfigured VM behind.
  if ! kubectl -n capmox-system rollout status deploy/capmox-controller-manager --timeout=10s >/dev/null 2>&1; then
    echo "CAPMOX not ready; restarting it"
    kubectl -n capmox-system rollout restart deploy/capmox-controller-manager
  fi
  kubectl -n capmox-system rollout status deploy/capmox-controller-manager --timeout=10m
else
  providerlari_kur
fi

# ── 2. Credentials and CNI ───────────────────────────────────────────────────
step "namespace + Proxmox credentials"
kubectl create namespace "$NS" --dry-run=client -o yaml | kubectl apply -f -
kubectl -n "$NS" create secret generic lab-proxmox-credentials \
  --from-literal=url="$PROXMOX_URL" \
  --from-literal=token="$PROXMOX_TOKEN" \
  --from-literal=secret="$PROXMOX_SECRET" \
  --dry-run=client -o yaml | kubectl apply -f -

step "API server audit policy"
kubectl -n "$NS" create secret generic lab-audit-policy --from-file=policy.yaml=audit-policy.yaml \
  --dry-run=client -o yaml | kubectl apply -f -

# clusterctl move only moves resources it knows are tied to Cluster objects.
# This label means "take this too"; without it, credentials or policies would
# be missing on the real cluster after the pivot.
kubectl -n "$NS" label secret lab-proxmox-credentials lab-audit-policy \
  clusterctl.cluster.x-k8s.io/move= --overwrite

# ── 3. The real cluster ──────────────────────────────────────────────────────
step "cluster definition (k3s ${K3S_VERSION})"
envsubst '${K3S_VERSION} ${VM_SSH_KEYS}' < cluster.yaml | kubectl apply -f -

step "waiting for the control plane (VM clone + k3s server, ~5 min)"
kubectl -n "$NS" wait --for=condition=ControlPlaneInitialized cluster/lab --timeout=30m
clusterctl get kubeconfig lab -n "$NS" > "$HEDEF_KUBECONFIG"
chmod 600 "$HEDEF_KUBECONFIG"
kubectl --kubeconfig "$HEDEF_KUBECONFIG" wait --for=condition=Ready node --all --timeout=15m

# ── 4. Pivot: move management to the real cluster ────────────────────────────
step "installing CAPI into the real cluster"
KUBECONFIG="$HEDEF_KUBECONFIG" providerlari_kur

step "clusterctl move: management from kind to the real cluster"
clusterctl move -n "$NS" --to-kubeconfig "$HEDEF_KUBECONFIG"

# Pin management components to the control plane. With one node this is a no-op,
# but it keeps them off any worker added later (ADR-0015 left room for that).
step "pinning the CAPI components to the control plane"
for ns in capi-system capi-k3s-bootstrap-system capi-k3s-control-plane-system \
          capmox-system capi-ipam-in-cluster-system cert-manager; do
  for d in $(kubectl --kubeconfig "$HEDEF_KUBECONFIG" -n "$ns" get deploy -o name); do
    kubectl --kubeconfig "$HEDEF_KUBECONFIG" -n "$ns" patch "$d" --type merge -p \
      '{"spec":{"template":{"spec":{"nodeSelector":{"node-role.kubernetes.io/control-plane":"true"}}}}}'
    # Soft heap ceiling for every controller (all Go). Measured live use: 26-36 MB for the
    # CAPI controllers, 64-71 MB for cert-manager's cainjector. 160 MiB is >2x the largest;
    # the previous 96 MiB sat right above cainjector's live heap (GC would run constantly).
    kubectl --kubeconfig "$HEDEF_KUBECONFIG" -n "$ns" set env "$d" GOMEMLIMIT=160MiB >/dev/null
  done
done

# ── 5. Cleanup ───────────────────────────────────────────────────────────────
step "deleting the temporary kind cluster"
kind delete cluster --name capi-bootstrap

cat <<SON

The cluster now manages itself.

  export KUBECONFIG=${HEDEF_KUBECONFIG}
  kubectl get nodes
  kubectl -n ${NS} get machines                # lab-control-plane-*: Running

Next: the platform layer (docs/getting-started.md, step 6).
Single-node cluster: no workers and no cluster-autoscaler yet (ADR-0015).
SON
