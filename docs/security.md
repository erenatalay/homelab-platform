# Security — which control stops which attack

This document is not a checklist, it is a **threat model**: every section first says "what can happen",
then "what stops it" and "what happens when it does not".

No control is enough on its own; each one sits in a different layer. When one is bypassed, the next one
takes over.

---

## 1. Malicious or broken code gets into the repo

| Control | Where | What it catches |
|---|---|---|
| Mandatory review | GitHub branch protection, CODEOWNERS | Human judgement |
| `npm audit` | `.github/workflows/ci.yml` | Known dependency vulnerabilities |
| Trivy — repo scan | ci.yml | Leaked secrets, bad IaC settings |
| Tests | ci.yml | Regressions |

**If bypassed:** the code ends up in an image. Next layer below.

---

## 2. A harmful image gets into the cluster

| Control | Where | What it catches |
|---|---|---|
| Trivy — image scan | ci.yml | CVEs in the base image |
| SBOM + provenance | ci.yml | "What is inside" — searchable when a new CVE appears |
| **cosign signature** | ci.yml | "Who built this" |
| **Signature verification** | sigstore policy-controller + promote.yml | An unsigned image **cannot run** in dev/test/prod; one more `cosign verify` when promoting to prod (ADR-0019) |
| **VAP `restrict-registries`** | `platform/policy/` | Unapproved registries |
| **VAP `disallow-latest-tag`** | `platform/policy/` | Versions you cannot roll back to |

Verification does not only ask "is it signed"; it also checks **which workflow** produced the signature.
Otherwise anyone could produce a signature.

**If bypassed:** the container runs. Next layer below.

---

## 3. A container is compromised — the attacker is inside

| Control | Where | What it prevents |
|---|---|---|
| `runAsNonRoot`, `seccomp: RuntimeDefault` | chart `_podspec.tpl` | Root privileges, syscall surface |
| `readOnlyRootFilesystem` | chart | Dropping binaries, persistence |
| `capabilities: drop ALL` | chart | Kernel capabilities |
| **PSA `restricted`** (prod) | tenant chart, `psa: restricted` | Enforces all of the above per namespace |
| **`automountServiceAccountToken: false`** | chart `serviceaccount.yaml` | No Kubernetes API token in the container |
| **Its own ServiceAccount** | chart | `default` is not shared; permissions and audit are separate |
| NetworkPolicy — deny egress | chart `networkpolicy.yaml` | Data exfiltration, C2 connections |
| NetworkPolicy — deny ingress | chart | Lateral movement |

**The two most important:** no token is mounted and egress is denied by default. Without the first the
attacker could talk to the Kubernetes API; without the second they could send what they stole out.

**If bypassed:** the attacker is inside a pod, cannot reach the network and cannot talk to the API.

---

## 4. Access to secrets

| Control | Where | What it prevents |
|---|---|---|
| No secrets in Git, only their address | `platform/secrets/` (ADR-0005) | A repo leak is not a secret leak |
| CNPG generates the database password | `k8s/tenant/` | The password never passes through human hands |
| **RBAC: no role can read `secrets`** | `platform/rbac/` | Developers and on-call cannot read secrets |
| **RBAC: `pods/exec` only for `oncall`** | `platform/rbac/` | Exec is the easiest way to read secrets from env |
| Trivy secret scan | ci.yml | A key committed by mistake |
| **Audit log — `Metadata` for secrets** | `infra/capi/audit-policy.yaml` | "Who read it" is recorded, **the value is not** |
| **`HumanReadSecret` alert** | `platform/monitoring/slo-rules.yaml` | A secret read does not go unnoticed |

**Known weakness:** the "vault" is not a separate secret manager, it is the cluster's own `secrets`
namespace (ESO Kubernetes provider, ADR-0019). Secrets sit unencrypted in etcd; a cluster admin can read
all of them.

---

## 5. Attacks on the cluster itself

| Control | Where | What it prevents |
|---|---|---|
| kube-apiserver not reachable from outside | `infra/proxmox/firewall.tf` | API scans from the internet |
| NO SSH to the nodes from outside | `infra/proxmox/firewall.tf` | Only from the tailnet |
| **Tailscale: no inbound ports** | `platform/tailscale/` | The whole management surface can live behind the VPN |
| Egress restriction | — | **NONE** — open item, below |
| **ArgoCD AppProject `apps`** | `platform/argocd/projects.yaml` | An app manifest cannot write a ClusterRole |
| **RBAC: prod is read-only** | `platform/rbac/` | Manual changes in prod |
| CI has NO cluster access | ADR-0001 | A compromised Actions run ≠ cluster access |
| **Audit log** | ADR-0010 | Privilege use is visible: exec, RBAC changes, 403 spikes, anonymous requests |

**The AppProject restriction matters most:** without it, a single bad manifest that got merged could bind
`cluster-admin` through ArgoCD — and ArgoCD would apply it without complaint.

---

## 6. Data loss

| Control | Where | State |
|---|---|---|
| CNPG WAL archive + full backup (PITR) | `k8s/tenant/` → `database.backup` | **off** by default — needs S3-compatible storage outside the cluster |
| PVC contents (namespace restore) | — | **none** |
| etcd snapshot | k3s, on the node's own disk | lost together with the node |
| Git | GitHub | All configuration |

**Rule:** a backup cannot live in the same place as what it protects. A cheap first step: Cloudflare R2
(10 GB free) → `database.backup` ([ADR-0023](adr/0023-postgres-and-prisma.md), "What is not protected").

---

## Network layer — review notes

Network security is built in two places and **neither replaces the other**:

| | Where | What it filters | What it does not filter |
|---|---|---|---|
| Hypervisor layer | `infra/proxmox/firewall.tf` | Public IP ↔ outside world | **Traffic INSIDE the network** |
| Cluster layer | `k8s/chart/templates/networkpolicy.yaml` | Pod ↔ pod | The node's own ports |

### Are the in-cluster policies really enforced?

This is the first question to ask: NetworkPolicy is enforced by the **CNI**, not by Kubernetes. If the
CNI does not support it, every policy you write is decorative — `kubectl get networkpolicy` lists them
but they stop no packet.

A cluster created from this repo runs **Cilium** (ADR-0025, `infra/capi/cluster.yaml`), which enforces
NetworkPolicy and logs dropped flows through Hubble. Older clusters on k3s' built-in flannel rely on k3s'
embedded kube-router netpol controller instead; passing `--disable-network-policy` to k3s without
Cilium silently turns every policy decorative. Check by behaviour, not by listing objects:

```bash
# Are the policies there
kubectl -n example-prod get networkpolicy
# Do they really block — this request MUST TIME OUT
kubectl -n example-prod run netpol-test --rm -it --restart=Never \
  --image=busybox -- wget -qO- --timeout=5 http://hello/healthz
```
If the second one answers, the policies are not enforced and everything else is a false sense of safety.

### Port inventory

**Reachable from the internet: nothing.** No port forwarding on the router; Tailscale and the Cloudflare
tunnel work over outbound connections. Opening anything to the outside takes three deliberate steps:
forwarding on the router + a row in this table + a firewall rule.

**From the tailnet:**

| Target | Port | What |
|---|---|---|
| Proxmox host | 8006, 22/tcp, icmp | UI, SSH |
| k8s node | 22/tcp | SSH |
| k8s node (VIP 10.10.1.5) | 6443/tcp | kube-apiserver — `kubectl` goes here |
| k8s node | 30000-32767/tcp | NodePort (debugging only) |
| 10.10.1.200 (kube-vip) | 80, 443/tcp | Traefik |
| 10.10.1.53 (kube-vip) | 53/udp+tcp | VPC DNS: only the `lab.internal` zone, REFUSED for anything else (not an open resolver) |

**Only from the cluster network (10.10.1.0/24)** — closed to the tailnet:

| Port | What | Why it is closed to the outside |
|---|---|---|
| 6443/tcp | API + k3s supervisor | Workers while joining and afterwards (also open to the tailnet, above) |
| 10250/tcp | kubelet API | Can run commands in containers |
| 2379-2380/tcp | etcd (embedded) | Every secret of the cluster is here |
| 10256-10259/tcp | kube-proxy, controller-manager, scheduler | Internal traffic |
| 8472/udp | VXLAN | Pod traffic between nodes |

Source: `infra/proxmox/firewall.tf` (the `pve-host` and `k8s-node` security groups). If this table and
the code disagree, **the code is right**.

**In-cluster (NetworkPolicy):** Traefik (only its pods in kube-system) and monitoring → the service; the
tunnel namespace → prod services that list it in `networkPolicy.allowedNamespaces`; everyone →
CoreDNS:53. Everything else is denied. Access between services is narrowed **down to the pod label**.

### Coverage gap: egress only on labelled pods

Ingress has a namespace-wide `default-deny` (`podSelector: {}`). Egress does **not**: the egress policy
only selects pods with the `app.kubernetes.io/name` label. Any other workload that lands in the
namespace — a debug pod, a new helper — can reach anything outside.

```bash
make netpol-check NS=example-dev    # which pods fall outside every egress policy
```

A namespace-wide egress `default-deny` is the right answer, **but apply it carefully**: the database runs
in the same namespace; once backups (`database.backup`) are on, it writes the WAL archive to S3. If you
apply a namespace-wide deny without an explicit allow policy for CNPG, **backups stop silently** — and you
only find out on the day you need a restore.

### Infrastructure layer: Proxmox SDN + firewall

A plain single bridge (`vmbr0`) would put the cluster network in the same broadcast domain as every
device at home. Proxmox SDN separates them ([ADR-0012](adr/0012-cloudstack-to-proxmox.md)):

| Layer | What | Where |
|---|---|---|
| SDN zone + vnet + subnet | Isolated network, outbound through SNAT | `infra/proxmox/network.tf` |
| Security group `pve-host` | Proxmox UI + SSH, only from tailnet/LAN | `infra/proxmox/firewall.tf` |
| Security group `k8s-node` | kubelet/etcd only from the VNet, API from the tailnet | same file |

**Zero ports open to the internet.** Tailscale works over outbound connections; no port forwarding on the
router.

**Remaining limits:**

- **Egress allowlists are staged.** Egress for the app services and vpc-dns is allowlisted; policies for
  the platform namespaces are written and switched on in three stages (`platform/egress/`, ADR-0024).
  kube-system, cert-manager, the CAPI namespaces and the VMs' own internet access are unrestricted.
- **Flow logs only at the VM boundary — and in Cilium.** The Proxmox firewall logs denied packets and new
  management connections (on the host); pod-to-pod flows are visible through Hubble (ADR-0025).
- **Node ports are reachable from the tailnet at the network level.** kubelet (10250) and etcd
  (2379-2380) can be reached; only service authentication protects them (`401` / TLS rejection). The
  Proxmox VM firewall does not filter traffic routed by the host (ADR-0024). The way to close it: a
  Tailscale ACL that limits members to the needed ports in `10.10.1.0/24`. **Deliberately not done** for a
  single-person tailnet (ports are authenticated, every policy change is risky); it becomes mandatory
  once a second member joins (ADR-0024).
- **One VNet.** VMs in the same VNet see each other on every port; filtering happens only at the VNet
  boundary. Do not put other VMs into the `nodes` network by hand.
- **Outbound from the node to the Proxmox API is open.** The CSI token lives in the cluster; a
  compromised pod (with hostNetwork) could connect to the hypervisor as an admin. **Not closed yet.**

## The public entry: `example.com` (ADR-0028, optional)

The **only** path from the internet into the cluster is prod's Cloudflare tunnel; there is no open port
at home and no public origin address. So the edge controls cannot be bypassed: traffic has to pass
Cloudflare first. **dev, test and previews are never public**, they are reachable only over the VPN
(`dev.example.com` points at a private address); `make lint`
(`platform/ingress/check-nonprod-private.sh`) and a Terraform `check` enforce this.

| Layer | Control | Where |
|---|---|---|
| Edge | Universal SSL, TLS ≥ 1.2, HSTS, HTTPS for every request, DNSSEC | `infra/cloudflare/tls.tf` |
| Edge | WAF custom rules (probe paths, methods, scanner UAs, path allowlist on the API host), per-IP rate limit | `infra/cloudflare/waf.tf` |
| Tunnel | Mutually authenticated TLS; only a prod tunnel exists, none for dev/test | `infra/cloudflare/tunnel.tf` |
| Cluster | Egress allowlist for the tunnel; in the target namespace only the tunnel may enter | `platform/public-tunnel/tunnel.yaml`, `networkPolicy.allowedNamespaces` |
| App | Your app's own authentication | your service |

Accepted limits: the Free plan has no OWASP rule set and no per-host rate limit; Bot Fight Mode is off
because it can break mobile/API clients; the tunnel → Service hop is plain HTTP inside the cluster; remote
access to dev needs the VPN (Tailscale on your phone).

## Known gaps — accepted, not hidden

1. **The secret vault lives inside the cluster.** ESO + the `secrets` namespace (ADR-0019). The values are
   in etcd; unless etcd encryption is turned on they sit in plain text on disk, and if the cluster is
   lost the GHCR token has to be entered again (`make ghcr-secret`). App keys can be regenerated anyway.
2. **One control plane.** etcd on one node; if that node is gone, the cluster is gone. You can come back
   from a snapshot, but with downtime. A lab decision.
3. **Certificate-based user identities cannot be revoked.** They stay valid until they expire. A real
   setup uses OIDC. `platform/rbac/README.md`
4. **Signature verification happens at admission, as long as the webhook is up.** The sigstore
   policy-controller (ADR-0019) runs with `failurePolicy: Fail`; still, a cluster admin can delete the
   webhook and run an unsigned image. Platform namespaces are out of scope.
5. **The audit log is kept for 7 days.** VictoriaLogs' retention. A real compliance requirement wants 1
   year and immutable (WORM) storage. ADR-0010
6. **The node firewall is switched on outside CAPI.** CAPMOX cannot write `firewall=1` on the NIC;
   `make node-firewall` does it on running nodes. When CAPI creates a new node, it is unfiltered until
   the command runs again (ADR-0019).
7. **No namespace-wide egress default-deny.** Unlabelled pods can reach anything. The fix must go
   TOGETHER with the CNPG allow policy.
8. **Some platform namespaces have no NetworkPolicy yet.** A compromised dashboard pod is free on the
   cluster network until the egress stages are on.
9. **Outbound from the node to the Proxmox API is open.** The CSI token is in the cluster; a compromised
   node can connect to the hypervisor as an admin. The fix: an outbound deny rule in
   `infra/proxmox/firewall.tf`.
10. **The Proxmox host is a single point of failure.** It is both the hypervisor and the subnet router.
    If it goes down, both the cluster and the access go. With one physical machine this is an accepted
    limit, not a gap you can close.
11. **No off-site backup by default.** If the machine or the disk dies, the database goes with it
    (section 6).
