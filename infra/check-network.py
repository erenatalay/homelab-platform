#!/usr/bin/env python3
"""Address plan of the whole platform (IPAM as code) and the check that keeps every consumer in line.

    make network-check      validate (part of `make lint` and CI)
    make address-plan       print the plan as a table

Why this exists: the same addresses are written in many places (Terraform, the Cluster API
definition, Traefik's LoadBalancer IP, the VPC DNS zone, CoreDNS forwarding). Nothing in
Kubernetes or Proxmox notices when two of them disagree, or when a new LoadBalancer IP lands inside
the node pool: the symptom is an ARP fight or a VM that boots with someone else's address, hours
later. In the cloud an IPAM (AWS VPC IPAM, NetBox) plays this role; here it's this file.

To change an address: change PLAN below first, run `make network-check`, then fix every file it
names. Standard library only, so it runs on the Mac and on the GitHub runner without installs.
"""
import ipaddress as ip
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent

# ── The plan ────────────────────────────────────────────────────────────────
# Networks that must never overlap: a pod CIDR inside the home LAN, for instance, would make the
# LAN (and the Tailscale route to it) unreachable from every pod.
NETWORKS = {
    "home_lan": ("192.168.1.0/24", "Home LAN (router DHCP)"),
    "tailnet":  ("100.64.0.0/10",  "Tailscale device addresses (CGNAT range)"),
    "vpc":      ("10.10.1.0/24",   "VPC = Proxmox SDN subnet (Terraform vpc_cidr)"),
    "pods":     ("10.244.0.0/16",  "Pod network (one /24 per node)"),
    "services": ("10.96.0.0/12",   "Service network (ClusterIPs)"),
}

# Fixed addresses inside the VPC, as host offsets so a different vpc_cidr moves them together
# (Terraform derives the same ones with cidrhost(); network.tf `local.address_plan`).
VPC_HOSTS = {
    "gateway":     (1,   "VNet gateway = Proxmox host (SNAT, Proxmox API)"),
    "api_vip":     (5,   "kube-apiserver VIP (kube-vip, cp_enable)"),
    "dns_vip":     (53,  "VPC DNS: lab.internal (kube-vip LoadBalancer)"),
    "ingress_vip": (200, "Traefik (kube-vip LoadBalancer)"),
}
NODE_POOL = (10, 30)          # Cluster API IPAM pool: VMs get addresses from here, nothing else may
RESERVED = [(2, 4), (201, 250)]   # room for future infra hosts / LoadBalancer VIPs; documented, unused

# Fixed ClusterIPs inside the service network.
SERVICE_IPS = {
    "cluster_dns": (10, "CoreDNS (k3s clusterDNS)"),
    "vpc_dns":     (53, "vpc-dns Service's fixed ClusterIP (CoreDNS forwards here)"),
}

ZONE = "lab.internal"
# Every A record the zone must carry, by plan key. Extra records are allowed; wrong ones are not.
ZONE_RECORDS = {"ns": "dns_vip", "gw": "gateway", "pve": "gateway", "api": "api_vip", "ingress": "ingress_vip"}


# ── Derived values ──────────────────────────────────────────────────────────
def net(key):
    return ip.ip_network(NETWORKS[key][0])

VPC, SVC = net("vpc"), net("services")
host = lambda n, off: n.network_address + off                     # noqa: E731
ADDR = {k: host(VPC, off) for k, (off, _) in VPC_HOSTS.items()}
POOL = (host(VPC, NODE_POOL[0]), host(VPC, NODE_POOL[1]))
SVC_ADDR = {k: host(SVC, off) for k, (off, _) in SERVICE_IPS.items()}

errors = []

def fail(msg):
    errors.append(msg)

def read(rel):
    p = ROOT / rel
    if not p.exists():
        fail(f"{rel}: file not found")
        return ""
    return p.read_text(encoding="utf-8")

def expect(rel, label, pattern, want, flags=0):
    """Every match of `pattern` (group 1) in `rel` must equal `want`; at least one must exist."""
    found = re.findall(pattern, read(rel), flags)
    if not found:
        fail(f"{rel}: {label} not found (expected {want})")
    for got in found:
        if got.strip() != str(want):
            fail(f"{rel}: {label} = {got.strip()}, plan says {want}")


# ── 1. The plan is self-consistent ──────────────────────────────────────────
keys = list(NETWORKS)
for i, a in enumerate(keys):
    for b in keys[i + 1:]:
        if net(a).overlaps(net(b)):
            fail(f"plan: {a} ({NETWORKS[a][0]}) overlaps {b} ({NETWORKS[b][0]})")

for k, a in ADDR.items():
    if a not in VPC or a in (VPC.network_address, VPC.broadcast_address):
        fail(f"plan: {k} {a} is not in the usable range of the VPC")
if VPC_HOSTS["gateway"][0] != 1:
    fail("plan: the gateway must be the first address of the VPC (SDN subnet gateway = cidrhost(vpc, 1))")
in_pool = lambda a: POOL[0] <= a <= POOL[1]                        # noqa: E731
for k, a in ADDR.items():
    if k != "gateway" and in_pool(a):
        fail(f"plan: {k} {a} is inside the node pool ({POOL[0]}-{POOL[1]}); CAPI may give it to a VM")
if len(set(ADDR.values())) != len(ADDR):
    fail("plan: two fixed addresses are the same")
for k, a in SVC_ADDR.items():
    if a not in SVC:
        fail(f"plan: {k} {a} is not in the service network")


# ── 2. Every consumer matches the plan ──────────────────────────────────────
# Terraform
expect("infra/proxmox/variables.tf", "vpc_cidr default",
       r'variable "vpc_cidr".*?default\s*=\s*"([^"]+)"', VPC, re.S)
expect("infra/proxmox/variables.tf", "pve_lan_cidr default",
       r'variable "pve_lan_cidr".*?default\s*=\s*"([^"]+)"', net("home_lan"), re.S)
for k, (off, _) in VPC_HOSTS.items():
    expect("infra/proxmox/network.tf", f"local.address_plan.{k}",
           rf'\b{k}\s*=\s*cidrhost\(var\.vpc_cidr,\s*(\d+)\)', off)
expect("infra/proxmox/firewall.tf", "tailnet alias",
       r'"tailnet".*?cidr\s*=\s*"([^"]+)"', net("tailnet"), re.S)

# Cluster API: networks, VIP, pool, gateway, kube-vip
capi = "infra/capi/cluster.yaml"
expect(capi, "pods.cidrBlocks", r'^\s*pods:.*?cidrBlocks:\s*\["([^"]+)"\]', net("pods"), re.S | re.M)
expect(capi, "services.cidrBlocks", r'^\s*services:.*?cidrBlocks:\s*\["([^"]+)"\]', SVC, re.S | re.M)
expect(capi, "clusterCidr", r'clusterCidr:\s*(\S+)', net("pods"))
expect(capi, "serviceCidr", r'serviceCidr:\s*(\S+)', SVC)
expect(capi, "clusterDNS", r'clusterDNS:\s*(\S+)', SVC_ADDR["cluster_dns"])
expect(capi, "controlPlaneEndpoint.host", r'controlPlaneEndpoint:\s*\n\s*host:\s*(\S+)', ADDR["api_vip"])
expect(capi, "kube-vip address", r'name:\s*address,\s*value:\s*"([^"]+)"', ADDR["api_vip"])
expect(capi, "IP pool", r'addresses:\s*\["([^"]+)"\]', f"{POOL[0]}-{POOL[1]}")
expect(capi, "gateway", r'^\s*gateway:\s*(\S+)', ADDR["gateway"], re.M)

# LoadBalancer VIPs: each must be a planned VIP, and the known ones must sit where planned
vips = {str(a) for k, a in ADDR.items() if k.endswith("_vip") and k != "api_vip"}
for p in sorted(ROOT.glob("**/*.yaml")):
    rel = p.relative_to(ROOT).as_posix()
    if rel.startswith(("app/", "node_modules/")) or "/node_modules/" in rel:
        continue
    for got in re.findall(r'kube-vip\.io/loadbalancerIPs:\s*"?([0-9.]+)', p.read_text(encoding="utf-8")):
        if got not in vips:
            fail(f"{rel}: LoadBalancer IP {got} is not in the plan; add it to VPC_HOSTS in {Path(__file__).name} first")
expect("platform/ingress/traefik.yaml", "Traefik LoadBalancer IP",
       r'kube-vip\.io/loadbalancerIPs:\s*"?([0-9.]+)', ADDR["ingress_vip"])
expect("platform/dns/vpc-dns.yaml", "vpc-dns LoadBalancer IP",
       r'kube-vip\.io/loadbalancerIPs:\s*"?([0-9.]+)', ADDR["dns_vip"])
expect("platform/dns/vpc-dns.yaml", "vpc-dns clusterIP", r'clusterIP:\s*(\S+)', SVC_ADDR["vpc_dns"])
expect("platform/dns/coredns-custom.yaml", f"{ZONE} forward target",
       r'forward\s+\.\s+([0-9.]+)', SVC_ADDR["vpc_dns"])
expect("infra/capi/node-firewall.sh", "DNS_VIP default", r'DNS_VIP:-([0-9.]+)', ADDR["dns_vip"])
expect("infra/proxmox/tailscale.tf", "split DNS nameserver",
       r'nameservers\s*=\s*\[\s*local\.address_plan\.(\w+)', "dns_vip")

# Egress allowlists: every private address they name must be one of the plan's networks (or a
# single planned host), so a renumbered VPC can't leave a policy pointing at nothing.
allowed = {str(net(k)) for k in NETWORKS} | {str(ip.ip_network("10.0.0.0/8")), "172.16.0.0/12",
          "192.168.0.0/16", "0.0.0.0/0"} | {f"{a}/32" for a in ADDR.values()} | {f"{host(SVC, 1)}/32"}
for p in sorted((ROOT / "platform/egress").glob("*.yaml")):
    rel = p.relative_to(ROOT).as_posix()
    text = p.read_text(encoding="utf-8")
    cidrs = re.findall(r'cidr:\s*([0-9./]+)', text)
    cidrs += [c for ex in re.findall(r'except:\s*\[([^\]]*)\]', text) for c in re.split(r'[,\s]+', ex) if c]
    for c in cidrs:
        if c not in allowed:
            fail(f"{rel}: {c} is not a network or address defined in the address plan")

# Cilium (ADR-0025): its values must agree with the address plan, and the copy embedded in
# cluster.yaml (for NEW nodes) must be byte-identical to platform/cilium/helmchart.yaml (the
# source the existing node is migrated from).
hc_path = "platform/cilium/helmchart.yaml"
expect(hc_path, "k8sServiceHost (API VIP)", r'k8sServiceHost:\s*(\S+)', ADDR["api_vip"])
expect(hc_path, "ipv4NativeRoutingCIDR (pod network)", r'ipv4NativeRoutingCIDR:\s*(\S+)', net("pods"))
expect(hc_path, "ipam.mode", r'^\s*mode:\s*(\S+)', "kubernetes", re.M)
expect(hc_path, "policyCIDRMatchMode (if ipBlock does not match nodes, platform policies silently break)",
       r'policyCIDRMatchMode:\s*(\S+)', "nodes")
hc_lines = [l.rstrip() for l in read(hc_path).rstrip("\n").split("\n")]
cl = read("infra/capi/cluster.yaml").split("\n")
try:
    i = next(n for n, l in enumerate(cl) if l.strip() == "- path: /var/lib/rancher/k3s/server/manifests/cilium.yaml")
    j = next(n for n in range(i, len(cl)) if cl[n].strip() == "content: |")
    emb = []
    for l in cl[j + 1:]:
        if l.strip() and not l.startswith(" " * 10):
            break
        emb.append(l[10:].rstrip() if l.strip() else "")
    while emb and emb[-1] == "":
        emb.pop()
    if emb != hc_lines:
        fail("infra/capi/cluster.yaml: the embedded cilium.yaml differs from platform/cilium/helmchart.yaml")
except StopIteration:
    fail("infra/capi/cluster.yaml: no cilium.yaml file entry")

# The zone: SOA/NS present, required A records point where the plan says
zone = read("platform/dns/vpc-dns.yaml")
if f"$ORIGIN {ZONE}." not in zone:
    fail(f"platform/dns/vpc-dns.yaml: the zone file has no $ORIGIN {ZONE}.")
records = dict(re.findall(r'^\s*([\w*.-]+)\s+IN\s+A\s+([0-9.]+)', zone, re.M))
for name, key in ZONE_RECORDS.items():
    if records.get(name) != str(ADDR[key]):
        fail(f"platform/dns/vpc-dns.yaml: {name}.{ZONE} A {records.get(name)}, plan says {ADDR[key]} ({key})")
for name, a in records.items():
    if ip.ip_address(a) not in VPC:
        fail(f"platform/dns/vpc-dns.yaml: {name}.{ZONE} -> {a} is outside the VPC")


# ── Output ──────────────────────────────────────────────────────────────────
def table():
    print(f"{'AD':<14} {'ADRES':<20} ACIKLAMA")
    for k, (cidr, d) in NETWORKS.items():
        print(f"{k:<14} {cidr:<20} {d}")
    print(f"{'node_pool':<14} {str(POOL[0]) + '-' + str(POOL[1]).split('.')[-1]:<20} Cluster API IP pool (VMs)")
    for k, (off, d) in VPC_HOSTS.items():
        print(f"{k:<14} {str(ADDR[k]):<20} {d}")
    for lo, hi in RESERVED:
        print(f"{'reserved':<14} {str(host(VPC, lo)) + '-' + str(hi):<20} free, reserved for later")
    for k, (off, d) in SERVICE_IPS.items():
        print(f"{k:<14} {str(SVC_ADDR[k]):<20} {d}")

if "--table" in sys.argv:
    table()
if errors:
    print("  network plan: FAILED", file=sys.stderr)
    for e in errors:
        print(f"    ✗ {e}", file=sys.stderr)
    sys.exit(1)
print("  network plan: OK (no overlaps, every consumer matches the plan)")
