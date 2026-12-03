# ADR-0024 — Network standards: address plan, in-VPC DNS, egress allowlists, flow logs, protected branch

**Status:** accepted.

## Context
The VPC design was enough for a lab, but four things expected in a company setting were missing:

1. **The address plan was not in one place.** The same addresses were repeated in Terraform, the
   Cluster API definition and Traefik's LoadBalancer IP. If one changed, or a new LoadBalancer IP
   landed inside the node pool, nothing noticed; the symptom would be an ARP conflict or a VM booting
   with someone else's address hours later.
2. **No names inside the VPC.** Everything outside the cluster was reached by IP.
3. **Egress was open.** Only one app's egress was restricted; a compromised backend pod could send
   data anywhere and scan the VPC.
4. **The node firewall** was written but never turned on.

## Decision

| # | What | Where | Cloud equivalent |
|---|---|---|---|
| 1 | The address plan is code; every consumer is checked against it | `infra/check-network.py` (`make network-check`, `make lint`, CI) | AWS VPC IPAM, NetBox |
| 2 | Private DNS zone `lab.internal`: a separate, authoritative-only CoreDNS on `10.10.1.53` (kube-vip); pods reach it through cluster CoreDNS, laptops through Tailscale split DNS | `platform/dns/vpc-dns.yaml`, `coredns-custom.yaml`, `infra/proxmox/tailscale.tf` | Route 53 private hosted zone + Resolver |
| 3 | Default-deny egress for apps: only DNS and their own PostgreSQL; zero egress for vpc-dns | `projects/*/envs/*/*.yaml`, `vpc-dns.yaml` | Security group egress rules |
| 4 | Firewall: 53/udp+tcp only from the tailnet gateway | `infra/proxmox/firewall.tf` | Security group |
| 5 | DNS query log (one line per query → VictoriaLogs) | `vpc-dns.yaml` Corefile `log` | Route 53 Resolver query logging |
| 6 | Egress allowlists in platform namespaces, rolled out **in three stages** | `platform/egress/`, `platform/argocd/apps/egress.yaml` | Security group egress, AWS Network Firewall |
| 7 | Flow log: every denied packet + new management connections (Proxmox UI, SSH, kubectl, Traefik, NodePort) | `infra/proxmox/firewall.tf` (`log = "info"`, `log_level_in`) | VPC Flow Logs |
| 8 | `main` is protected: PRs only, required checks, no force-push; the rule is code | `.github/rulesets/main.json`, `make github-ruleset` | Branch protection / rulesets |
| 9 | PR template: `make plan` output for infra changes, a reason for destroy/replace, the way back | `.github/pull_request_template.md` | Atlantis / HCP plan comment |

The address plan (`make address-plan`): VPC `10.10.1.0/24`; `.1` gateway, `.5` API VIP, `.10–.30`
node pool, `.53` VPC DNS, `.200` Traefik; `.2–.4` and `.201–.250` reserved. Pod network
`10.244.0.0/16`, service network `10.96.0.0/12` (CoreDNS `.10`, vpc-dns `.53`).

## Rationale
- **Egress rules are "internet yes, private networks no"**: each component reaches DNS, the API, its
  own namespace and the internet only on the ports it uses; it cannot reach the VPC, the home LAN or
  the tailnet (except where really needed: monitoring scrapes nodes, CSI talks to the Proxmox API,
  Tailscale proxies talk UDP to LAN peers). A compromised pod cannot move sideways. Domain-based (FQDN)
  rules are not possible with NetworkPolicy; they need a forward proxy or Cilium.
- **Staged rollout:** none of it could be tested live when written, and a wrong egress rule only shows
  up as a timeout. ArgoCD goes last: if its own policy is wrong, it cannot sync the fix.
- **Flow logs at the VM edge:** the Proxmox firewall gives this with no extra component. Pod-to-pod
  flow logs (Hubble) need Cilium (ADR-0025).
- **The ruleset is code:** a rule clicked in a UI is undocumented and cannot be rolled back; its JSON
  is in Git and applying it is one command. GitHub Actions has a bypass, because `ci.yml` pushes the
  version commit straight to the branch.
- **The plan is Python, not Terraform:** the check must also validate files Terraform cannot see
  (Cluster API, Kubernetes manifests, the zone file) and must run anywhere without remote state.
  Terraform derives the same offsets with `cidrhost()` in `local.address_plan`; the check catches a
  mismatch between the two.
- **A separate DNS server, not the cluster resolver:** exposing cluster CoreDNS to the tailnet would
  leak `*.svc.cluster.local` names and make it an open resolver. vpc-dns answers only its own zone,
  says REFUSED to everything else, and has no egress at all; ~20 MiB.
- **Split DNS instead of MagicDNS:** the VMs do not have to join the tailnet; only `*.lab.internal`
  queries are routed, everything else stays on your normal resolver.

## Considered and not chosen
- **Multi-AZ / high availability:** there is one physical host; a second "AZ" is a second machine (with
  its own power and network). Code cannot solve that.
- **A real `terraform plan` in CI:** needs the runner on the tailnet, Proxmox and Tailscale credentials
  in CI, and remote state. Until then the author adds the plan to the PR template.
- **Egress restrictions in kube-system:** the k3s core (CoreDNS going to external DNS, Traefik,
  kube-vip on the host network). A wrong rule takes down all cluster DNS; little gain.
- **Separate subnets (public/private/data):** no benefit on one node, and kube-vip's ARP VIPs must be on
  the same L2 as the nodes. Revisit with many nodes.
- **Growing the VPC to /16:** recreating the subnet cuts the network and means rebuilding the cluster.
  The reserved ranges are enough for now.
- **Restricting VM internet egress in the Proxmox firewall:** 443 has to stay open everywhere to pull
  images anyway; small gain, high risk of breakage.

## The node firewall and Tailscale NAT (measured live)
With the VM firewall on, access from the laptop to the VM broke (kubectl, SSH, DNS, even ping). The
rules were loaded correctly (`iptables -S`: `tap<vmid>i0-IN` → `GROUP-k8s-node-IN`). The packet path:

| Point | Observation |
|---|---|
| `tailscale0` | request `100.a.b.c → 10.10.1.10` arrives |
| `k8s` bridge, `fwbr<vmid>i0` | source `10.10.1.1` (the host's SNAT, expected) |
| `tap<vmid>i0` (the VM's interface) | source **`100.x.y.z`** (the host's own tailnet address); the VM answers it, the answer never returns to the laptop |

Hypothesis: the VM firewall puts the VM behind extra bridges (`fwpr`/`fwln`/`fwbr`); with
`bridge-nf-call-iptables=1` Tailscale's `ts-postrouting` `MASQUERADE` rule (matching mark `0x40000`)
runs a second time because the packet stays marked, and rewrites the source to tailscale0's address.

**Decision:** turn SNAT off on the Tailscale subnet router (`tailscale set --snat-subnet-routes=false`).
- The client identity is kept: the node firewall and flow logs now see the real tailnet address ("who
  connected" has an answer). With SNAT that was lost — the missing half of the flow log item.
- No double NAT. The return path is right by itself: the VM's default gateway is the host
  (`10.10.1.1`), which routes to `tailscale0` (`ts-forward` rule `-o tailscale0 -j ACCEPT`).
- Management rules use the `management` ipset (tailnet + gateway): the same rules work with SNAT on or
  off, so the switch causes no outage.

Rollback: `tailscale set --snat-subnet-routes=true`. This setting lives on the host, not in Terraform.

### Verification and a measured limit
With SNAT off and the `management` set applied, access came back (SSH, API 6443, ping,
`dig @10.10.1.53`, `kubectl get nodes`). The double-NAT hypothesis held.

A negative test showed a **limit**: kubelet (10250) and etcd (2379-2380) are *reachable* from the
tailnet at the network level, although the `k8s-node` group opens them only to nodes. Reading: the
Proxmox VM firewall filters bridged traffic; tailnet traffic routed by the host at L3
(`tailscale0 → k8s`) does not enter that chain. The impact is limited because the services
authenticate: kubelet answers an anonymous request with `401`, etcd rejects a handshake without a
client certificate.

**Consequence:** the right place for a network-level restriction from the tailnet into the VPC is the
**Tailscale ACL** (identity-based, enforced at the subnet router): members get `10.10.1.0/24` only on
`tcp:22,6443,80,443` and `53`. The VM firewall stays on as a layer against another VM bridged on the
same VNet.

**The ACL is not written by default — an accepted gap**, as long as only your own devices are on the
tailnet. Once a second person or a shared device joins, or the cluster holds real user data for a team,
the ACL becomes mandatory: back up your current policy, give the OAuth client the `policy_file` scope,
test the policy with Tailscale's validation endpoint, then set `manage_tailscale_acl = true`.

## Consequences
- `make lint` and CI name every file that drifts from the address plan. A new LoadBalancer IP is not
  accepted before it is added to the plan.
- **Rollout order (live):**
  1. Tailscale on: `kubectl get nodes` works.
  2. Push; the ArgoCD `dns` app installs vpc-dns. Check: `kubectl -n vpc-dns get pod,svc`
     (EXTERNAL-IP `10.10.1.53`) and
     `kubectl run -it --rm t --image=nicolaka/netshoot --restart=Never -- dig +short api.lab.internal`.
  3. App egress: see it work in dev first, then prod. When broken the symptom is "cannot connect to the
     database"; roll back with `egress.enabled: false`.
  4. Proxmox firewall rules: `source infra/proxmox/keychain-env.sh && make plan` → `make proxmox`.
  5. Node firewall: the order in the section above (turn SNAT off). `make node-firewall` is needed only
     after a new node is added.
  6. Names from your laptop: `dns` scope on the OAuth client, `manage_tailscale_dns = true`,
     `make plan` → `make proxmox`.
  7. Egress stages: stage 1 comes with the commit. A day later check `kubectl get externalsecret -A`
     (all `SecretSynced`). Then enable stage 2 in `platform/egress/kustomization.yaml` (CSI: does a new
     PVC attach; cosign: can a new image deploy; CNPG: is `kubectl get cluster -A` healthy), and stage 3
     last (monitoring targets `up`, tailnet addresses open, ArgoCD syncs). **Rollback:** remove the file
     from the kustomization and push; if ArgoCD itself broke,
     `kubectl -n argocd delete networkpolicy egress-allowlist`, then remove it from Git too.
  8. Flow logs come with step 4: `ssh pve tail -f /var/log/pve-firewall.log`.
  9. Protected branch: `brew install gh && gh auth login`, `make github-ruleset CHECK=1`, then
     `make github-ruleset`. From then on changes go through a branch + PR. Private repos need GitHub
     Pro/Team for rulesets.
