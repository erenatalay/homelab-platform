#!/usr/bin/env bash
# Sets the database password of one environment, chosen by YOU, in the cluster's secret vault.
#
#   make db-password ENV=dev                  (then test, prod)
#   make db-password ENV=dev PROJECT=<name>   (only needed once there is more than one project)
#
# What happens next (nothing here touches the database itself):
#   secrets/db-<project>-<env>  ──External Secrets──▶  <project>-<env>/<database.name>-credentials
#                                              ├─ CloudNativePG uses it ONCE, when it first creates the database
#                                              └─ the backend reads it every time it starts
#
# The password is typed at a hidden prompt on YOUR machine and goes straight into the cluster: not
# into Git, not into a chat, not into your shell history. Any characters are fine (the app percent-
# encodes it). Use a long one; nothing needs you to remember it — the cluster holds it.
#
# TIMING: the database reads the password only when it is FIRST created. Run this BEFORE the
# environment's database exists. For one that already exists with a generated password, see
# docs/adr/0023-postgres-and-prisma.md ("Setting the password yourself").
set -euo pipefail
cd "$(dirname "$0")/../.."
export KUBECONFIG="${KUBECONFIG:-$HOME/.kube/proxmox-lab.yaml}"

# The project: given, or the only one under projects/.
PROJECT="${PROJECT:-}"
if [ -z "$PROJECT" ]; then
  set -- projects/*/tenant.yaml
  [ $# -eq 1 ] || { echo "More than one project: make db-password ENV=<env> PROJECT=<name>" >&2; exit 1; }
  PROJECT=$(basename "$(dirname "$1")")
fi
TENANT="projects/$PROJECT/tenant.yaml"
[ -r "$TENANT" ] || { echo "ERROR: $TENANT not found" >&2; exit 1; }
# A key of the top-level `database:` block in tenant.yaml (plain awk: no yq needed).
db_field() { awk -v k="$1:" '/^[a-z]/ { in_db = ($0 ~ /^database:/) } in_db && $1 == k { $1 = ""; print; exit }' "$TENANT"; }
DB_NAME=$(db_field name | tr -d ' "')
DB_ENVS=$(db_field environments | tr -d '[] ' | tr ',' ' ')
[ -n "$DB_NAME" ] || { echo "ERROR: $TENANT has no database.name" >&2; exit 1; }

ENV_NAME="${ENV:-}"
case " $DB_ENVS " in
  *" $ENV_NAME "*) [ -n "$ENV_NAME" ] || { echo "Usage: make db-password ENV=<${DB_ENVS// /|}>" >&2; exit 1; } ;;
  *) echo "Usage: make db-password ENV=<${DB_ENVS// /|}>" >&2; exit 1 ;;
esac

kubectl get nodes >/dev/null 2>&1 || { echo "ERROR: cannot reach the cluster" >&2; exit 1; }
kubectl get namespace secrets >/dev/null 2>&1 \
  || { echo "ERROR: no 'secrets' namespace (ArgoCD has not synced the 'secret-store' app yet)" >&2; exit 1; }

PASSWORD="${DB_PASSWORD_INPUT:-}"
if [ -z "$PASSWORD" ]; then
  read -rsp "$ENV_NAME database password (at least 16 characters, not echoed): " PASSWORD; echo
  read -rsp "Again: " CONFIRM; echo
  [ "$PASSWORD" = "$CONFIRM" ] || { echo "ERROR: the passwords do not match" >&2; exit 1; }
fi
[ "${#PASSWORD}" -ge 8 ] || { echo "ERROR: at least 8 characters (got ${#PASSWORD})" >&2; exit 1; }

VAULT_KEY="db-$PROJECT-$ENV_NAME"
kubectl -n secrets create secret generic "$VAULT_KEY" --from-literal=password="$PASSWORD" \
  --dry-run=client -o yaml | kubectl apply -f - >/dev/null
echo "  ✓ secrets/$VAULT_KEY"

# Copy it into the environment now instead of within the hour, if that namespace already exists.
NS="$PROJECT-$ENV_NAME"
if kubectl -n "$NS" get externalsecret "$DB_NAME-credentials" >/dev/null 2>&1; then
  kubectl -n "$NS" annotate externalsecret "$DB_NAME-credentials" force-sync="$(date +%s)" --overwrite >/dev/null
  echo "  ✓ $NS/$DB_NAME-credentials refreshed"
fi
echo "done. Next: if the database does not exist yet, ArgoCD creates it; if it does, see ADR-0023."
