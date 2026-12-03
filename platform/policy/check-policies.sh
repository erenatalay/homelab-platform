#!/usr/bin/env bash
# Tests the policies against REAL manifests.
#
# Two questions are asked, and both are needed:
#   1. Does our own chart pass our own policies
#   2. Is a deliberately broken workload actually caught
#
# If only (1) were tested, a policy that catches nothing would pass too.
#
# The policies are ValidatingAdmissionPolicies (ADR-0014); the Kyverno CLI
# evaluates VAPs and their bindings offline, so only the CLI is needed — nothing
# runs in the cluster.
#
# Mind the namespace labels: bindings match LABELS, not namespace NAMES.
# Kyverno CLI reads those labels via `--values-file` — the file is generated
# from the tenant chart's real output so the test and the cluster look at the
# same labels.
set -euo pipefail
cd "$(dirname "$0")/../.."

command -v kyverno >/dev/null || { echo "kyverno CLI required: brew install kyverno"; exit 1; }

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

# ── Generate namespace labels from the tenant charts ───────────────────────
{
  echo "apiVersion: cli.kyverno.io/v1alpha1"
  echo "kind: Values"
  echo "metadata:"
  echo "  name: tenant-namespaces"
  echo "namespaceSelector:"
} > "$tmp/values.yaml"

for tenant in projects/*/tenant.yaml; do
  helm template t k8s/tenant -f "$tenant"
  # A sample PR namespace, rendered exactly like previews.yaml does, so the
  # `preview.yaml` env files are tested against real labels.
  helm template t k8s/tenant --set project="$(basename "$(dirname "$tenant")")" \
    --set namespacesOnly=true --set environments.pr-0.preview=true \
    --set environments.pr-0.psa=baseline --set environments.pr-0.policyMode=audit
done > "$tmp/tenants.yaml"

python3 - "$tmp/tenants.yaml" "$tmp/values.yaml" <<'PY'
import re, sys
blocks = open(sys.argv[1]).read().split("---")
with open(sys.argv[2], "a") as f:
    for b in blocks:
        if "kind: Namespace" not in b:
            continue
        ad = re.search(r"^  name: (\S+)", b, re.M).group(1)
        f.write(f"  - name: {ad}\n    labels:\n")
        for k, v in re.findall(r"^    ([a-z0-9./-]+): (.+)$", b, re.M):
            f.write(f"      {k}: {v.strip()}\n")
PY

die=0

# ── 1. Does our own chart pass ─────────────────────────────────────────────
for tenant in projects/*/tenant.yaml; do
  project="$(basename "$(dirname "$tenant")")"
  for envdir in "projects/$project/envs"/*/; do
    service="$(basename "$envdir")"
    for envfile in "$envdir"*.yaml; do
      env="$(basename "$envfile" .yaml)"
      ns="$project-$env"
      [ "$env" = preview ] && ns="$project-pr-0"
      # ArgoCD applies the target namespace; behave the same here.
      helm template "$service" k8s/chart -f "$envfile" -n "$ns" \
        | python3 -c "
import re,sys
# Only the kinds the policies match. The Kyverno CLI evaluates every VAP against
# every resource it's given (the API server honours matchConstraints, the CLI
# doesn't) and can't map CRDs such as Traefik's Middleware at all.
kinds = ('Deployment', 'StatefulSet', 'DaemonSet', 'Job', 'CronJob', 'Pod')
docs = [d for d in sys.stdin.read().split('\n---\n') if re.search(r'(?m)^kind: (%s)$' % '|'.join(kinds), d)]
print('\n---\n'.join(re.sub(r'(?m)^(metadata:\n)(  name: )', r'\1  namespace: $ns\n\2', d) for d in docs))
" > "$tmp/w.yaml"
      result="$(kyverno apply platform/policy/ --resource "$tmp/w.yaml" \
                 --values-file "$tmp/values.yaml" 2>/dev/null | grep -E '^pass:' || echo "")"
      if echo "$result" | grep -q 'fail: 0'; then
        printf '  ✓ %-28s %s\n' "$project/$service/$env" "$result"
      else
        printf '  ✗ %-28s %s\n' "$project/$service/$env" "$result"
        die=1
      fi
    done
  done
done

# ── 2. Is a broken workload actually caught ────────────────────────────────
# A policy that doesn't enforce is worse than no policy: it gives confidence
# without protection.
first_ns="$(grep -m1 '^  - name: ' "$tmp/values.yaml" | awk '{print $3}')"
# A Deployment, not a Pod: VAP checks the workload itself (there is no
# autogen as in Kyverno), so this is what ArgoCD would actually submit.
cat > "$tmp/bad.yaml" <<EOF
apiVersion: apps/v1
kind: Deployment
metadata:
  name: deliberately-broken
  namespace: $first_ns
spec:
  selector: { matchLabels: { app: deliberately-broken } }
  template:
    metadata: { labels: { app: deliberately-broken } }
    spec:
      serviceAccountName: default
      containers:
        - name: app
          image: docker.io/nginx:latest
EOF
caught="$(kyverno apply platform/policy/ --resource "$tmp/bad.yaml" \
               --values-file "$tmp/values.yaml" 2>/dev/null \
             | grep -cE 'policy .* -> .* failed' || true)"
# 6 policies, each one broken here.
if [ "$caught" -ge 6 ]; then
  printf '  ✓ %-28s %s rules caught it\n' "deliberately-broken ($first_ns)" "$caught"
else
  printf '  ✗ %-28s only %s rules caught it (>=6 expected)\n' "deliberately-broken" "$caught"
  die=1
fi

exit $die
