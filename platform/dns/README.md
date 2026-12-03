# DNS

DNS does work in three separate layers in the cluster, and each one can break on its own:

| Layer | Who resolves | Defined in |
|---|---|---|
| How the pod asks | `dnsConfig` (ndots, timeout) | `k8s/chart/templates/_podspec.tpl` |
| In-cluster names | CoreDNS | installed by k3s + `coredns-custom.yaml` |
| In-VPC names (`lab.internal`) | vpc-dns (a separate, authoritative CoreDNS) | `vpc-dns.yaml` + `coredns-custom.yaml` |

## `ndots` — the most overlooked performance problem

The Kubernetes default is `ndots:5`. Every name with fewer than 5 dots is FIRST tried with the search
domains. Five queries for `s3.amazonaws.com`, ten with IPv6.

To see it:

```bash
kubectl -n example-prod exec deploy/hello -- cat /etc/resolv.conf
# should show: options ndots:2

# How many queries really go out
kubectl -n example-prod debug -it deploy/hello --image=nicolaka/netshoot -- \
  dig +search +trace api.example.com | head -20
```

The chart sets `ndots:2`. Short in-cluster names (`hello` — zero dots) still resolve through the search
domains; outside names go straight out.

## In-VPC names — `lab.internal` (ADR-0024)

In the cloud this is called a **private hosted zone** (Route 53, Cloud DNS, Azure Private DNS): names
that exist only inside the network. Proxmox SDN's `simple` zone offers no DNS, so our own
**authoritative** server serves the zone:

```
pods      → cluster CoreDNS → coredns-custom: lab.internal block → 10.96.0.53 (vpc-dns ClusterIP)
your Mac  → Tailscale split DNS (*.lab.internal) → 10.10.1.53 (kube-vip) → vpc-dns
```

| Record | Address | What |
|---|---|---|
| `ns.lab.internal` | 10.10.1.53 | this server |
| `gw` / `pve.lab.internal` | 10.10.1.1 | VNet gateway = Proxmox host |
| `api.lab.internal` | 10.10.1.5 | kube-apiserver VIP |
| `ingress.lab.internal`, `*.apps.lab.internal` | 10.10.1.200 | Traefik |

**Why a separate CoreDNS, not the cluster's:** the cluster resolver belongs to k3s; opening it to the
tailnet would leak `*.svc.cluster.local` names and turn it into an open resolver. vpc-dns answers only
its own zone, says REFUSED to everything else and has no egress at all.

**Adding a record:** add a line to the zone file in `vpc-dns.yaml` and **bump the SOA serial**
(YYYYMMDDnn); the `file` plugin reloads only when the serial grows. `make network-check` checks that the
zone's addresses match the address plan.

**Using it from your Mac** (once): add the `dns` scope to the OAuth client in the Tailscale admin
console, set `manage_tailscale_dns = true` in `terraform.tfvars`, then `make plan` → `make proxmox`.

```bash
dig +short api.lab.internal @10.10.1.53     # straight at the server
dig +short api.lab.internal                 # through the system resolver, once split DNS is set up
kubectl run -it --rm t --image=nicolaka/netshoot --restart=Never -- dig +short ingress.lab.internal
```

Considered and not chosen: dnsmasq in SDN (affects the static IP setup and the API VIP), a separate DNS VM
outside the cluster (one more VM, no memory to spare on the host), MagicDNS only (needs every machine to
join the tailnet).

## Why we do not edit CoreDNS' main Corefile

k3s manages the `coredns` ConfigMap itself and rewrites it on every upgrade. A manual change there is
silently lost.

`coredns-custom` exists for this: k3s puts two `import` lines in its Corefile:

- `*.override` keys are added **inside the default block**
- `*.server` keys become **a separate server block**

> **Trap:** k3s' default block already has `cache`, `loop` and `forward`. Writing one of them again with
> `.override` stops CoreDNS from starting ("this plugin can only be used once per Server Block") and the
> whole cluster loses DNS. Check:
> `kubectl -n kube-system get cm coredns -o jsonpath='{.data.Corefile}'`

## Not done: NodeLocal DNSCache

A local DNS cache on every node cuts most of the traffic to CoreDNS and relieves the conntrack table — a
real gain under high traffic.

**It is not in this repo** because its setup has a deadlock: kubelet's `--cluster-dns` is switched to the
node-local address (169.254.20.10). If the DaemonSet listening there does not exist yet, DNS does not work
at all — and neither does ArgoCD, so it cannot install the DaemonSet.

There is a way out: install the DaemonSet while the cluster is born (a file under k3s' `server/manifests`,
like kube-vip: infra/capi/cluster.yaml). But then the component leaves GitOps — the same class of
exception as the CSI secret.

A home lab's traffic does not need that gain. If yours does, the path is written above.

## Not done: external-dns

The component that writes a DNS record automatically when an Ingress is created. Not added because it
needs access to a DNS provider's API. cert-manager uses HTTP-01 by default
(`platform/ingress/cluster-issuer.yaml`), and DNS-01 through Cloudflare only for VPN-only hosts when you
use the optional Cloudflare setup (ADR-0028).
