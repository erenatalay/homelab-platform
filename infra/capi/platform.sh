#!/usr/bin/env bash
# Installs the platform layer on the cluster — the part `make cluster` leaves out.
#
#   make platform GITHUB_APP_ID=123 GITHUB_APP_INSTALLATION_ID=456 GITHUB_APP_KEY=~/Downloads/key.pem
#
# ArgoCD is the only thing installed by hand; it then reads this repository from
# GitHub and installs everything else (storage, policies,
# monitoring, the application). This script also creates the few Secrets that
# can't live in Git. It is idempotent: re-run it after fixing whatever it stops on.
#
# `make secrets` (= this script with `secrets`) re-runs only the last part — the Secrets a person
# supplies (GHCR token, database passwords) — once ArgoCD has created the `secrets` namespace.
#
# ── GitHub App (once, by hand — it creates credentials, so it is yours to do) ──
# ONE App gives ArgoCD both read access to this private repo and the PR list for previews
# (k8s/tenant/templates/previews.yaml). An App rather than a personal token: scoped to one repo,
# read-only, not tied to a person, revocable alone.
#   1. GitHub → Settings → Developer settings → GitHub Apps → New GitHub App
#        Webhook: UNCHECK Active. Repository permissions: Contents: Read-only,
#        Pull requests: Read-only (Metadata: Read-only is added automatically).
#        Where can it be installed: Only this account.
#   2. On the App page: note the "App ID", then "Generate a private key" (downloads a .pem).
#   3. Install App → Only select repositories → platform-lab. The Installation ID is the number
#      at the end of the installation page's URL (github.com/settings/installations/<NUMBER>).
#   4. Put the three values into .env (gitignored):
#        GITHUB_APP_ID=...  GITHUB_APP_INSTALLATION_ID=...  GITHUB_APP_KEY=~/path/key.pem
set -euo pipefail
cd "$(dirname "$0")/../.."

# Local settings (gitignored): GITHUB_APP_ID, GITHUB_APP_INSTALLATION_ID, GITHUB_APP_KEY.
# Values passed on the command line win over the file.
if [ -r .env ]; then
  while IFS='=' read -r k v; do
    case "$k" in GITHUB_APP_*) [ -n "${!k:-}" ] || export "$k=$(eval echo "$v")";; esac
  done < <(grep -E '^GITHUB_APP_[A-Z_]+=' .env)
fi

KUBECONFIG="${KUBECONFIG:-$HOME/.kube/proxmox-lab.yaml}"
export KUBECONFIG
step() { printf '\n==> %s\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
warn() { printf 'WARNING: %s\n' "$*" >&2; }

if [ "${1:-}" = secrets ]; then
  kubectl get nodes >/dev/null 2>&1 || die "cannot reach the cluster (is Tailscale on?)"
else
step "Cluster check"
[ -r "$KUBECONFIG" ] || die "no kubeconfig ($KUBECONFIG). First: make cluster"
kubectl get nodes >/dev/null 2>&1 || die "cannot reach the cluster (is Tailscale on? is the subnet route approved?)"
kubectl get nodes

step "Repo check — ArgoCD reads only main on GitHub"
REPO_URL="$(git remote get-url origin)"
case "$REPO_URL" in git@github.com:*) REPO_URL="https://github.com/${REPO_URL#git@github.com:}";; esac
if git grep -q -E "(github|ghcr)\.(com|io)/OWNER/" -- platform k8s projects; then
  die "placeholder still present: make init OWNER=<github user>"
fi
git fetch -q origin main
git cat-file -e origin/main:platform/argocd/root-app.yaml 2>/dev/null \
  || die "main on GitHub has no platform/argocd/root-app.yaml. Commit and push your changes."
if ! git diff --quiet origin/main -- platform k8s projects || [ -n "$(git status --porcelain -- platform k8s projects)" ]; then
  warn "platform/, k8s/ or projects/ differ from main on GitHub; ArgoCD does not see local changes. Continuing without a push installs the old state."
fi

step "GitHub App credentials (private repo; so ArgoCD can read it)"
: "${GITHUB_APP_ID:?GITHUB_APP_ID missing (the App ID on the GitHub App page)}"
: "${GITHUB_APP_INSTALLATION_ID:?GITHUB_APP_INSTALLATION_ID missing (the number at the end of the installation URL)}"
GITHUB_APP_KEY="${GITHUB_APP_KEY/#\~/$HOME}"
[ -r "${GITHUB_APP_KEY:-}" ] || die "cannot read GITHUB_APP_KEY: the path of the downloaded .pem file"

ARGOCD_VERSION="$(grep -o 'argo-cd/v[0-9.]*' platform/argocd/install/kustomization.yaml | cut -d/ -f2)"
step "ArgoCD $ARGOCD_VERSION (slimmed down: platform/argocd/install)"
kubectl create namespace argocd --dry-run=client -o yaml | kubectl apply -f -
# --server-side: the ApplicationSet CRD is too large for client-side apply.
kubectl kustomize platform/argocd/install \
  | kubectl apply -n argocd --server-side --force-conflicts -f -
kubectl -n argocd rollout status deploy/argocd-server --timeout=300s

step "Repo access for ArgoCD (GitHub App)"
secret_yaz() { # name, extra literal args...
  local name="$1"; shift
  kubectl -n argocd create secret generic "$name" "$@" \
    --from-literal=githubAppID="$GITHUB_APP_ID" \
    --from-literal=githubAppInstallationID="$GITHUB_APP_INSTALLATION_ID" \
    --from-file=githubAppPrivateKey="$GITHUB_APP_KEY" \
    --dry-run=client -o yaml
}
# Credentials ArgoCD uses to clone this repo.
secret_yaz repo-platform-lab --from-literal=type=git --from-literal=url="$REPO_URL" \
  | kubectl label --local -f - argocd.argoproj.io/secret-type=repository -o yaml \
  | kubectl apply -f -
# Same App, read by the PR-preview ApplicationSet (k8s/tenant/templates/previews.yaml).
secret_yaz github-app-previews | kubectl apply -f -

step "Proxmox CSI credentials (from the Terraform output)"
kubectl create namespace csi-proxmox --dry-run=client -o yaml | kubectl apply -f -
csi_cfg="$(mktemp)"
trap 'rm -f "$csi_cfg"' EXIT
tf() { terraform -chdir=infra/proxmox output -raw "$1"; }
# The token secret is the bare UUID (older state outputs carried a `user@realm!token=` prefix).
tf_secret() { tf "$1" | sed 's/^.*=//'; }
cat > "$csi_cfg" <<EOF
clusters:
  - url: https://10.10.1.1:8006/api2/json
    insecure: true
    token_id: "$(tf csi_token_id)"
    token_secret: "$(tf_secret csi_token_secret)"
    region: lab
EOF
kubectl -n csi-proxmox create secret generic proxmox-csi-plugin --from-file=config.yaml="$csi_cfg" \
  --dry-run=client -o yaml | kubectl apply -f -

step "Platform layer: projects + root app"
kubectl apply -f platform/argocd/projects.yaml
kubectl apply -f platform/argocd/root-app.yaml

# Optional: the Tailscale operator gives ArgoCD, Grafana and the PR previews their
# tailnet URLs. It needs its OWN OAuth client (devices:core + auth_keys, tag:k8s-operator),
# separate from Terraform's. Without it the cluster works; only those URLs don't.
step "Tailscale operator (optional)"
TS_ID="${TS_OPERATOR_CLIENT_ID:-$(security find-generic-password -a "$USER" -s platform-lab/tailscale-operator-client-id -w 2>/dev/null || true)}"
TS_SECRET="${TS_OPERATOR_CLIENT_SECRET:-$(security find-generic-password -a "$USER" -s platform-lab/tailscale-operator-client-secret -w 2>/dev/null || true)}"
if [ -n "$TS_ID" ] && [ -n "$TS_SECRET" ]; then
  kubectl create namespace tailscale --dry-run=client -o yaml | kubectl apply -f -
  kubectl -n tailscale create secret generic operator-oauth \
    --from-literal=client_id="$TS_ID" --from-literal=client_secret="$TS_SECRET" \
    --dry-run=client -o yaml | kubectl apply -f -
else
  echo "skipped: no operator OAuth credentials (tailnet addresses will not work; reach ArgoCD with port-forward)"
fi

# The tenant chart creates these namespaces once ArgoCD syncs; the pods won't start
# without the Secrets, and Secrets can't be written by ArgoCD (the AppProject blacklists them).
fi

step "Secret'lar (ADR-0019)"
# App keys are generated in the cluster by External Secrets (k8s/tenant/templates/app-secrets.yaml).
# The only value a person supplies is the GHCR pull token, written ONCE into the `secrets`
# namespace; ESO copies it to every environment. Not waited for: the namespace exists only
# after ArgoCD has synced the `secret-store` app.
if kubectl get namespace secrets >/dev/null 2>&1; then
  ./infra/capi/ghcr-secret.sh || warn "could not write the GHCR token; later: make ghcr-secret"
  # Database passwords YOU choose (passwordFromVault), one per project × environment; only the
  # missing ones are asked for. The database waits for its password before it is first created.
  for t in projects/*/tenant.yaml; do
    p=$(basename "$(dirname "$t")")
    grep -q '^ *passwordFromVault: *true' "$t" || continue
    envs=$(awk '/^[a-z]/ { in_db = ($0 ~ /^database:/) } in_db && $1 == "environments:" { $1 = ""; print; exit }' "$t" \
      | tr -d '[] ' | tr ',' ' ')
    for e in $envs; do
      kubectl -n secrets get secret "db-$p-$e" >/dev/null 2>&1 && continue
      PROJECT="$p" ENV="$e" ./infra/capi/db-password.sh || warn "could not write db-$p-$e; later: make db-password ENV=$e PROJECT=$p"
    done
  done
else
  warn "no 'secrets' namespace yet (it appears once ArgoCD syncs). In a few minutes: make secrets"
fi
[ "${1:-}" != secrets ] || exit 0

step "Status"
kubectl get nodes -o wide
kubectl -n argocd get applications 2>/dev/null || true
cat <<'EOF'

ArgoCD UI (until the tailnet address is ready):
  kubectl -n argocd port-forward svc/argocd-server 8080:443     →  https://localhost:8080
  user: admin, password:
  kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d; echo
EOF
