#!/usr/bin/env bash
# Checks the storage tiers BEFORE they reach the cluster (ADR-0016).
#
# Kubernetes has no "SSD, else HDD" fallback: a PVC on a full or over-quota class just stays
# Pending (or is rejected at creation). So the fallback is decided here, at review time:
#
#   1. every PVC names a StorageClass that exists (platform/storage/classes/)
#   2. feature/test never use the SSD tier   (their SSD quota is 0)
#   3. in each namespace, the PVCs on the SSD tier fit that namespace's SSD budget
#      (tenant.yaml → quota.ssdStorage)
#
# It renders the REAL charts (same as `make lint`), so a values file and the chart can't
# drift apart. A volume that doesn't fit the SSD gets `storageClass: proxmox-disk`.
set -euo pipefail
cd "$(dirname "$0")/../.."
command -v helm >/dev/null || { echo "  storage: helm not installed, skipped"; exit 0; }

tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT

# Namespaces and their SSD budgets, from the tenant chart's own output.
: > "$tmp/render.yaml"
for tenant in projects/*/tenant.yaml; do
  helm template t k8s/tenant -f "$tenant" >> "$tmp/render.yaml"; echo "---" >> "$tmp/render.yaml"
done
# One chart render per service/environment, tagged with the namespace it deploys into
# (same mapping as platform/policy/check-policies.sh).
for tenant in projects/*/tenant.yaml; do
  project="$(basename "$(dirname "$tenant")")"
  for envdir in "projects/$project/envs"/*/; do
    service="$(basename "$envdir")"
    for envfile in "$envdir"*.yaml; do
      env="$(basename "$envfile" .yaml)"
      ns="$project-$env"; [ "$env" = preview ] && ns="$project-pr-0"
      printf '# NS=%s FILE=%s\n' "$ns" "$envfile" >> "$tmp/pvc.yaml"
      helm template "$service" k8s/chart -f "$envfile" -n "$ns" >> "$tmp/pvc.yaml"
      echo "---" >> "$tmp/pvc.yaml"
    done
  done
done

python3 - "$tmp/render.yaml" "$tmp/pvc.yaml" <<'PY'
import glob, re, sys
UNITS = {"Ki": 2**10, "Mi": 2**20, "Gi": 2**30, "Ti": 2**40, "K": 1e3, "M": 1e6, "G": 1e9, "T": 1e12}
def b(v):
    m = re.fullmatch(r"(\d+(?:\.\d+)?)([A-Za-z]*)", str(v).strip().strip('"'))
    return float(m.group(1)) * UNITS.get(m.group(2), 1) if m else 0.0
gi = lambda x: f"{x / 2**30:.0f} Gi"

# classes that exist
classes = set()
for f in glob.glob("platform/storage/classes/*.yaml"):
    classes |= set(re.findall(r"(?m)^kind: StorageClass\nmetadata:\n  name: (\S+)", open(f).read()))
SSD = "proxmox-ssd"

# SSD budget per namespace (ResourceQuota <ns>-quota)
budget = {}
for doc in open(sys.argv[1]).read().split("\n---\n"):
    n = re.search(r"(?m)^  name: (\S+)-quota$", doc)
    q = re.search(r"proxmox-ssd\.storageclass\.storage\.k8s\.io/requests\.storage: \"?(\S+?)\"?$", doc, re.M)
    if n and q:
        budget[n.group(1)] = b(q.group(1))

used, bad = {}, 0
cur = ""
for chunk in open(sys.argv[2]).read().split("# NS="):
    if not chunk.strip():
        continue
    head, _, body = chunk.partition("\n")
    ns, _, fl = head.partition(" FILE=")
    for doc in body.split("\n---\n"):
        if not re.search(r"(?m)^kind: PersistentVolumeClaim$", doc):
            continue
        sc = re.search(r"(?m)^  storageClassName: (\S+)", doc)
        sz = re.search(r"(?m)^      storage: (\S+)", doc)
        sc, sz = (sc.group(1) if sc else ""), (sz.group(1) if sz else "0")
        where = f"{ns} ({fl})"
        if sc not in classes:
            print(f"  storage: {where}: StorageClass '{sc}' does not exist (existing: {', '.join(sorted(classes))})"); bad = 1
        if sc == SSD:
            used[ns] = used.get(ns, 0) + b(sz)
            if budget.get(ns, 0) == 0:
                print(f"  storage: {where}: uses the SSD tier but this environment's SSD budget is 0 "
                      f"(feature/test cannot use SSD; for prod see tenant.yaml quota.ssdStorage). Fix: storageClass: proxmox-disk"); bad = 1

for ns, u in sorted(used.items()):
    if u > budget.get(ns, 0) > 0:
        print(f"  storage: {ns}: PVCs on SSD total {gi(u)} but the budget is {gi(budget[ns])}. "
              f"The volume that does not fit must use storageClass: proxmox-disk (HDD) or shrink"); bad = 1
if bad:
    sys.exit(1)
tot = ", ".join(f"{ns} {gi(u)}/{gi(budget[ns])}" for ns, u in sorted(used.items())) or "no PVC on SSD"
print(f"  storage: tiers consistent ({tot}); {len(budget)} namespaces, with an SSD budget: "
      f"{sum(1 for v in budget.values() if v > 0)}")
PY
