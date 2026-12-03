#!/usr/bin/env bash
# Rehearses the Cilium migration on a throwaway kind cluster BEFORE it touches production (ADR-0025).
#
#   make cilium-rehearsal MODE=kubeproxy      Cilium next to kube-proxy   (kubeProxyReplacement=false)
#   make cilium-rehearsal MODE=replace        Cilium replaces kube-proxy  (kubeProxyReplacement=true)
#   make cilium-rehearsal MODE=kubeproxy KEEP=1   keep the cluster for poking around
#
# It installs the REAL chart with the REAL values (platform/cilium/helmchart.yaml), applies
# NetworkPolicies built the way the service chart builds them (default-deny ingress, egress to
# DNS + the next hop only, ipBlock to the API server / nodes / the internet) and runs ten checks.
# The question it answers: do our egress allowlists still mean what they meant under flannel?
# The one that worried us: a policy that names a Service's PODS, used through the Service's
# ClusterIP, with kube-proxy doing the translation after Cilium has already looked at the packet.
#
# Needs: docker (running), kind, helm, kubectl, ruby (to read the values out of the HelmChart).
set -uo pipefail
cd "$(dirname "$0")/../.."

MODE="${MODE:-kubeproxy}"
CLUSTER="cilium-lab-$MODE"
CHART_VERSION="$(ruby -ryaml -e 'puts YAML.load_file("platform/cilium/helmchart.yaml")["spec"]["version"]')"
case "$MODE" in
  kubeproxy) KPR=false; KUBE_PROXY_MODE=iptables ;;
  replace)   KPR=true;  KUBE_PROXY_MODE=none ;;
  *) echo "ERROR: MODE must be kubeproxy or replace" >&2; exit 2 ;;
esac

for t in docker kind helm kubectl ruby; do command -v "$t" >/dev/null || { echo "ERROR: $t not installed" >&2; exit 2; }; done
docker info >/dev/null 2>&1 || { echo "ERROR: Docker is not running (start Docker Desktop)" >&2; exit 2; }

tmp="$(mktemp -d)"; trap '[ -n "${KEEP:-}" ] || kind delete cluster --name "$CLUSTER" >/dev/null 2>&1; rm -rf "$tmp"' EXIT
export KUBECONFIG="$tmp/kubeconfig"
pass=0; fail=0
ok()   { printf '  \033[32m✓\033[0m %s\n' "$1"; pass=$((pass+1)); }
bad()  { printf '  \033[31m✗\033[0m %s\n' "$1"; fail=$((fail+1)); }

echo "==> kind cluster ($MODE): no CNI, pod and service networks match our plan"
cat > "$tmp/kind.yaml" <<EOF
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
networking:
  disableDefaultCNI: true
  kubeProxyMode: "$KUBE_PROXY_MODE"
  podSubnet: "10.244.0.0/16"
  serviceSubnet: "10.96.0.0/12"
EOF
kind create cluster --name "$CLUSTER" --config "$tmp/kind.yaml" --kubeconfig "$KUBECONFIG" --wait 0s >/dev/null 2>&1 \
  || { echo "ERROR: could not create the kind cluster" >&2; exit 1; }
node_ip="$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$CLUSTER-control-plane")"
net_cidr="$(docker network inspect kind -f '{{range .IPAM.Config}}{{.Subnet}} {{end}}' | tr ' ' '\n' | grep -E '^[0-9]+\.' | head -1)"
echo "    node $node_ip, docker network $net_cidr"

echo "==> Cilium $CHART_VERSION (platform/cilium/helmchart.yaml values; only the API address and kube-proxy mode differ)"
ruby -ryaml -e 'puts YAML.load_file("platform/cilium/helmchart.yaml")["spec"]["valuesContent"]' > "$tmp/values.yaml"
helm upgrade --install cilium cilium --repo https://helm.cilium.io --version "$CHART_VERSION" -n kube-system \
  -f "$tmp/values.yaml" --set k8sServiceHost="$node_ip" --set k8sServicePort=6443 \
  --set kubeProxyReplacement="$KPR" --wait --timeout 6m >/dev/null 2>&1 \
  || { echo "ERROR: Cilium could not be installed"; kubectl -n kube-system get pods; exit 1; }
kubectl wait --for=condition=Ready node --all --timeout=180s >/dev/null 2>&1 || { echo "ERROR: the node never became Ready"; exit 1; }
ok "Cilium installed, node Ready"

echo "==> Install the app and the policies (the pattern the chart renders)"
kubectl apply -f - >/dev/null <<EOF
apiVersion: v1
kind: Namespace
metadata: { name: lab-app }
---
apiVersion: v1
kind: Namespace
metadata: { name: lab-platform }
$(for n in web backend db; do cat <<POD
---
apiVersion: v1
kind: Pod
metadata:
  name: $n
  namespace: lab-app
  labels: { app.kubernetes.io/name: $n }
spec:
  containers:
    - name: c
      image: nginx:1.27-alpine
    - name: curl
      image: curlimages/curl:8.10.1
      command: [sleep, "86400"]
---
apiVersion: v1
kind: Service
metadata: { name: $n, namespace: lab-app }
spec:
  selector: { app.kubernetes.io/name: $n }
  ports: [{ port: 80 }]
POD
done)
---
apiVersion: v1
kind: Pod
metadata:
  name: plat
  namespace: lab-platform
  labels: { app: plat }
spec:
  containers:
    - name: curl
      image: curlimages/curl:8.10.1
      command: [sleep, "86400"]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: { name: default-deny, namespace: lab-app }
spec: { podSelector: {}, policyTypes: [Ingress] }
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: { name: allow-ingress, namespace: lab-app }
spec:
  podSelector: {}
  policyTypes: [Ingress]
  ingress:
    - from: [{ podSelector: { matchLabels: { app.kubernetes.io/name: web } } }]
      ports: [{ port: 80 }]
    - from: [{ podSelector: { matchLabels: { app.kubernetes.io/name: backend } } }]
      ports: [{ port: 80 }]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: { name: web-egress, namespace: lab-app }
spec:
  podSelector: { matchLabels: { app.kubernetes.io/name: web } }
  policyTypes: [Egress]
  egress:
    - to: [{ namespaceSelector: { matchLabels: { kubernetes.io/metadata.name: kube-system } } }]
      ports: [{ protocol: UDP, port: 53 }, { protocol: TCP, port: 53 }]
    - to: [{ podSelector: { matchLabels: { app.kubernetes.io/name: backend } } }]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: { name: backend-egress, namespace: lab-app }
spec:
  podSelector: { matchLabels: { app.kubernetes.io/name: backend } }
  policyTypes: [Egress]
  egress:
    - to: [{ namespaceSelector: { matchLabels: { kubernetes.io/metadata.name: kube-system } } }]
      ports: [{ protocol: UDP, port: 53 }, { protocol: TCP, port: 53 }]
    - to: [{ podSelector: { matchLabels: { app.kubernetes.io/name: db } } }]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: { name: egress-allowlist, namespace: lab-platform }
spec:
  podSelector: {}
  policyTypes: [Egress]
  egress:
    - to: [{ namespaceSelector: { matchLabels: { kubernetes.io/metadata.name: kube-system } } }]
      ports: [{ protocol: UDP, port: 53 }, { protocol: TCP, port: 53 }]
    - to: [{ ipBlock: { cidr: $net_cidr } }]
      ports: [{ protocol: TCP, port: 6443 }, { protocol: TCP, port: 10250 }]
    - to: [{ ipBlock: { cidr: 10.96.0.1/32 } }]
      ports: [{ protocol: TCP, port: 443 }]
    - to:
        - ipBlock:
            cidr: 0.0.0.0/0
            except: [10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 100.64.0.0/10]
      ports: [{ protocol: TCP, port: 443 }]
EOF
kubectl -n lab-app wait --for=condition=Ready pod --all --timeout=240s >/dev/null 2>&1 || echo "  (warning: lab-app pods not ready)"
kubectl -n lab-platform wait --for=condition=Ready pod/plat --timeout=120s >/dev/null 2>&1
sleep 8   # let policy and identities settle

code() { kubectl exec -n "$1" "$2" ${3:+-c "$3"} -- curl -sk -m 6 -o /dev/null -w '%{http_code}' "$4" 2>/dev/null; }
expect_open()    { local c; c="$(code "$@" | tail -c 3)"; [ "$c" != "000" ] && [ -n "$c" ]; }
expect_blocked() { local c; c="$(code "$@" | tail -c 3)"; [ "$c" = "000" ] || [ -z "$c" ]; }

echo "==> Checks (MODE=$MODE, kubeProxyReplacement=$KPR)"
expect_open    lab-app web curl     http://backend                       && ok "1  web -> backend (through the Service, allowed)"              || bad "1  web -> backend BLOCKED (Service + podSelector problem)"
expect_blocked lab-app web curl     http://db                            && ok "2  web -> db (not allowed, must be blocked)"                       || bad "2  web -> db PASSED (the policy does not work)"
expect_blocked lab-app web curl     http://1.1.1.1                       && ok "3  web -> internet (must be blocked)"                           || bad "3  web -> internet PASSED"
expect_open    lab-app backend curl http://db                            && ok "4  backend -> db (through the Service, allowed)"                || bad "4  backend -> db BLOCKED"
expect_open    lab-platform plat "" https://kubernetes.default.svc/healthz && ok "5  platform -> API server (ClusterIP 10.96.0.1:443)"      || bad "5  platform -> API server BLOCKED (ipBlock ClusterIP)"
expect_open    lab-platform plat "" "https://$node_ip:10250/healthz"     && ok "6  platform -> node IP:10250 (ipBlock + policyCIDRMatchMode=nodes)" || bad "6  platform -> node BLOCKED (policyCIDRMatchMode does not work)"
expect_open    lab-platform plat "" https://example.com                  && ok "7  platform -> internet 443 (private ranges excluded)"              || bad "7  platform -> internet 443 BLOCKED"
expect_blocked lab-platform plat "" http://db.lab-app.svc                && ok "8  platform -> db (not allowed, must be blocked)"                  || bad "8  platform -> db PASSED"

echo "==> Hubble (the real proof: the stdout flow log vlagent ships)"
agent="$(kubectl -n kube-system get pod -l k8s-app=cilium -o name | head -1)"
flowlog="$(kubectl -n kube-system logs "$agent" -c cilium-agent --tail=20000 2>/dev/null | grep '"flow"')"
total="$(printf '%s\n' "$flowlog" | grep -c '"flow"')"
drops="$(printf '%s\n' "$flowlog" | grep -c '"verdict":"DROPPED"')"
[ "${drops:-0}" -gt 0 ] && ok "9  denied flows are in the stdout log ($drops DROPPED / $total total)" || bad "9  no DROPPED flow in the stdout log ($total lines)"
printf '%s\n' "$flowlog" | grep '"verdict":"DROPPED"' | grep '"pod_name":"web"' | head -1 | cut -c1-420
fwd="$(printf '%s\n' "$flowlog" | grep -c '"verdict":"FORWARDED"')"
[ "${fwd:-0}" -gt 0 ] && ok "10 allowed flows are logged too ($fwd FORWARDED): vlagent ships them to VictoriaLogs" || bad "10 no FORWARDED flow"
printf '%s\n' "$flowlog" | grep -E 'kube-system/|"namespace":"kube-system"' | grep -c '"source":{[^}]*"namespace":"kube-system"[^}]*},"destination":{[^}]*"namespace":"kube-system"' | sed 's/^/    kube-system<->kube-system lines (must be 0, denyList): /'

echo
echo "RESULT ($MODE): $pass passed, $fail failed"
[ "$fail" -eq 0 ]
