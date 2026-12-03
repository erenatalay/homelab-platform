#!/usr/bin/env bash
# The service list, read from the repo instead of written into every workflow.
#
#   .github/scripts/services.sh                 JSON array of services CI builds (have <dir>/Dockerfile)
#   .github/scripts/services.sh package.json    ... that have <dir>/package.json (Node tests)
#   .github/scripts/services.sh --dir hello
#                                               code directory of one service (app/example/hello)
#   .github/scripts/services.sh --dirs package-lock.json
#                                               code directories (one per line) that have that file
#   .github/scripts/services.sh --envfile web prod
#                                               path of web's prod values file (projects/*/envs/web/prod.yaml)
#   .github/scripts/services.sh --revision projects/example/envs/hello/dev.yaml
#                                               Git branch that file's environment tracks (dev): its
#                                               `targetRevision` in the project's tenant.yaml, else the
#                                               project's top-level `targetRevision`, else main (ADR-0027)
#
# A service is a `services[].name` in some projects/*/tenant.yaml. Its name is also its image
# (ghcr.io/<repo>/<name>), so names are unique across projects. Its code directory is the
# optional `path:` next to the name; without one it is app/<name>/.
# Adding a service = a few lines in tenant.yaml + its code directory + projects/<project>/envs/<name>/;
# no workflow changes.
set -euo pipefail
cd "$(dirname "$0")/../.."

# `name path` lines for every service of every tenant.yaml (plain awk: no yq needed on a laptop).
# Both `- name: x` and the `path:` under it live inside the top-level `services:` block.
pairs() {
  awk '
    function flush() { if (name != "") print name, (path != "" ? path : "app/" name); name = ""; path = "" }
    FNR == 1 { flush(); in_svc = 0 }
    /^[a-z]/ { if (in_svc) flush(); in_svc = ($0 ~ /^services:/) }
    in_svc && /^ *- name:/ { flush(); name = $3 }
    in_svc && name != "" && /^ +path:/ { path = $2 }
    END { flush() }
  ' projects/*/tenant.yaml | sort -u
}

case "${1:-}" in
  --revision)
    # projects/<project>/envs/<service>/<env>.yaml → environments.<env>.targetRevision of
    # projects/<project>/tenant.yaml. Environment names are the two-space keys under `environments:`.
    project=$(cut -d/ -f2 <<< "$2")
    env=$(basename "$2" .yaml)
    awk -v want="$env" '
      /^targetRevision:/ { top = $2 }
      /^[a-z]/ { in_env = ($0 ~ /^environments:/); cur = "" }
      in_env && /^  [a-z0-9-]+:/ { cur = $1; sub(/:$/, "", cur) }
      in_env && cur == want && /^    targetRevision:/ { rev = $2 }
      END {
        gsub(/"/, "", rev); gsub(/"/, "", top)
        print (rev != "" ? rev : (top != "" ? top : "main"))
      }
    ' "projects/$project/tenant.yaml"
    exit 0
    ;;
  --envfile)
    # Exactly one project owns a service name; no match prints nothing.
    for f in projects/*/envs/"$2"/"$3".yaml; do
      if [ -f "$f" ]; then echo "$f"; break; fi
    done
    exit 0
    ;;
  --dir)
    pairs | awk -v n="$2" '$1 == n { print $2; exit }'
    exit 0
    ;;
  --dirs)
    pairs | while read -r _ dir; do
      if [ -f "$dir/$2" ]; then echo "$dir"; fi
    done
    exit 0
    ;;
esac

file="${1:-Dockerfile}"
pairs | while read -r name dir; do
  if [ -f "$dir/$file" ]; then echo "$name"; fi
done | jq -R . | jq -sc .
