#!/usr/bin/env bash
# Renders the HelmChartConfig for k3s' bundled Traefik against the REAL chart.
#
# Why this exists: a HelmChartConfig is, to Kubernetes, one string of YAML. kubeconform
# validates the wrapper and never the values inside, so two mistakes sailed through
# `make lint` and kept Traefik from ever getting its config (k3s' helm-controller retried
# the install 311 times):
#   1. keys the chart's values schema rejects (`ports.web.redirections` is
#      `ports.web.http.redirections` in chart 40.x)
#   2. a second definition of an env var the chart already sets (GOMEMLIMIT) — only the
#      API server notices that, as "duplicate entries for key", so we check it ourselves.
#
# The chart version is the one k3s ships (K3S_VERSION in infra/capi/versions.env →
# manifests/traefik.yaml in that k3s release). Bump both together.
set -euo pipefail
cd "$(dirname "$0")/../.."

CHART_VERSION="${TRAEFIK_CHART_VERSION:-40.1.0}"
command -v helm >/dev/null || { echo "  traefik: helm not installed, skipped"; exit 0; }

tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
if ! helm pull traefik --repo https://traefik.github.io/charts --version "$CHART_VERSION" \
      --destination "$tmp" >/dev/null 2>&1; then
  echo "  traefik: could not download the chart (offline?), skipped"; exit 0
fi

python3 - platform/ingress/traefik.yaml "$tmp/values.yaml" <<'PY'
import re, sys
text = open(sys.argv[1]).read()
m = re.search(r"valuesContent: \|-\n(.*?)\n---\n", text, re.S)
if not m:
    sys.exit("traefik.yaml: no valuesContent")
open(sys.argv[2], "w").write("\n".join(l[4:] if l.startswith("    ") else l for l in m.group(1).split("\n")))
PY

helm template traefik "$tmp"/traefik-*.tgz -n kube-system -f "$tmp/values.yaml" > "$tmp/out.yaml" \
  || { echo "  traefik: values do not match the chart schema (error above)"; exit 1; }

python3 - "$tmp/out.yaml" <<'PY'
import re, sys
bad = 0
for doc in open(sys.argv[1]).read().split("\n---\n"):
    if not re.search(r"(?m)^kind: (Deployment|DaemonSet)$", doc):
        continue
    # container blocks: "- name: X ... env:\n - name: A" — count env names per container
    for block in re.split(r"(?m)^      containers:\n", doc)[1:]:
        env = re.search(r"(?m)^        env:\n((?:        (?:-|  ).*\n)+)", block)
        if not env:
            continue
        names = re.findall(r"(?m)^        - name: (\S+)", env.group(1))
        dup = {n for n in names if names.count(n) > 1}
        if dup:
            print(f"  traefik: env key defined twice: {sorted(dup)}")
            bad = 1
sys.exit(bad)
PY
echo "  traefik: HelmChartConfig values match chart ${CHART_VERSION}"
