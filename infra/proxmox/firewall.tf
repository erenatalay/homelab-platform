# ----------------------------------------------------------------------------
# Proxmox firewall — the equivalent of a cloud security group
#
# It works at three levels, all evaluated together:
#   datacenter  cluster-wide default policy
#   node        the Proxmox host itself
#   VM          each virtual machine, with its own rules and security groups
#
# Design mirrors CloudStack ACLs: default DENY, with named security groups on
# top. Instead of writing the rule list onto each VM, we write it to a group
# and attach the group — when a node is added, rules aren't copied, the same
# group is attached.
#
# ── LOCKOUT WARNING ─────────────────────────────────────────────────────
# `enabled = var.firewall_enabled` defaults to `false`. Rules are created but
# not enforced. Verify them visually in the Proxmox UI first, then set
# `firewall_enabled = true`. Reverse the order with a missing rule and you'll
# be plugging a monitor into a headless server.
# ----------------------------------------------------------------------------

resource "proxmox_virtual_environment_cluster_firewall" "this" {
  enabled = var.firewall_enabled

  # Inbound default DROP: nothing gets in unless explicitly allowed.
  input_policy = "DROP"

  # Outbound ACCEPT: the host and VMs can reach out freely. Tightening is
  # possible, but the Proxmox host talks out for apt, the Tailscale
  # coordination server and image downloads; opening those one by one gains
  # less than it would break.
  output_policy = "ACCEPT"

  # FORWARD MUST be ACCEPT: SDN's SNAT routes through the host. With DROP,
  # VMs couldn't reach the internet and the Tailscale subnet router couldn't
  # forward packets.
  forward_policy = "ACCEPT"

  ebtables = false

  log_ratelimit {
    enabled = true
    burst   = 10
    rate    = "5/second"
  }
}

# ── Named address sets ──────────────────────────────────────────────────────
# So rules use names instead of raw CIDRs. Removes the "what was 100.64.0.0/10
# again" question, and if an address changes it changes in one place.

resource "proxmox_virtual_environment_firewall_alias" "tailnet" {
  name    = "tailnet"
  comment = "Tailscale CGNAT range - all management access comes from here"
  cidr    = "100.64.0.0/10"
}

resource "proxmox_virtual_environment_firewall_alias" "ev_lan" {
  name    = "ev-lan"
  comment = "Home LAN - fallback path when Tailscale is down"
  cidr    = var.pve_lan_cidr
}

resource "proxmox_virtual_environment_firewall_alias" "cluster_net" {
  name    = "cluster-net"
  comment = "SDN VNet - node-to-node traffic"
  cidr    = var.vpc_cidr
}

# The VNet gateway = the Proxmox host's address on the VNet. With Tailscale's default
# (`--snat-subnet-routes`, ON) traffic from the TAILNET reaches the nodes FROM THIS ADDRESS, not from
# 100.64.0.0/10. With SNAT off (the target setup, ADR-0024) it arrives with the client's own tailnet
# address and the flow logs finally say WHO connected.
resource "proxmox_virtual_environment_firewall_alias" "vnet_gw" {
  name    = "vnet-gw"
  comment = "VNet gateway = Proxmox host; with SNAT on, tailnet traffic reaches the nodes from here"
  cidr    = "${cidrhost(var.vpc_cidr, 1)}/32"
}

# Who may manage the nodes (SSH, kubectl, Traefik, NodePort, DNS): the tailnet, AND the gateway
# address. Both, so the same rules work whether the subnet router SNATs or not — the switch from one
# to the other needs no firewall change and no moment without access. Once SNAT is off the gateway
# entry only serves connections the Proxmox host itself opens.
resource "proxmox_virtual_environment_firewall_ipset" "management" {
  name    = "management"
  comment = "Node management: tailnet + Proxmox host (SNAT path)"

  cidr {
    name    = "100.64.0.0/10"
    comment = "tailnet"
  }
  cidr {
    name    = cidrhost(var.vpc_cidr, 1)
    comment = "VNet gateway = Proxmox host (SNATed tailnet traffic)"
  }
}

# The cluster nodes only: the VNet WITHOUT its gateway. `cluster-net` contains the gateway, so after
# SNAT it would also cover every tailnet client — node-to-node ports (etcd, kubelet) must not be
# reachable from there.
resource "proxmox_virtual_environment_firewall_ipset" "k8s_nodes" {
  name    = "cluster-nodes"
  comment = "VNet minus the gateway - only nodes and kube-vip addresses"

  cidr {
    name    = var.vpc_cidr
    comment = "VNet"
  }
  cidr {
    name    = cidrhost(var.vpc_cidr, 1)
    comment = "gateway (Proxmox host / SNATed tailnet) - excluded"
    nomatch = true
  }
}

# ── Flow logs ───────────────────────────────────────────────────────────────
# The cloud equivalent is VPC Flow Logs: who connected to what, accepted or rejected.
#   rejected  every packet the default DROP policy discards (VM options: log_level_in = "info")
#   accepted  NEW management connections — rules marked `log = "info"` below: Proxmox UI, SSH,
#             kubectl, Traefik, NodePort. Not node-to-node or DNS (noise; DNS has its own query log).
# Logged on the Proxmox host, rate-limited (cluster firewall log_ratelimit): Proxmox UI →
# node/VM → Firewall → Log, or `ssh pve tail -f /var/log/pve-firewall.log`.
# Limits: while the subnet router SNATs, the source of tailnet traffic is the VNet gateway and "who"
# is the Tailscale admin log's job; with SNAT off the real client address is logged. Pod-to-pod flows
# inside the cluster are not logged (needs an eBPF CNI, ADR-0024).

# ── Security group: Proxmox host ────────────────────────────────────────────
resource "proxmox_virtual_environment_cluster_firewall_security_group" "pve_host" {
  name    = "pve-host"
  comment = "Proxmox management surface - tailnet and home LAN only"

  rule {
    type    = "in"
    action  = "ACCEPT"
    proto   = "tcp"
    dport   = "8006"
    source  = proxmox_virtual_environment_firewall_alias.tailnet.name
    comment = "Proxmox UI (tailnet)"
    log     = "info"
  }

  rule {
    type    = "in"
    action  = "ACCEPT"
    proto   = "tcp"
    dport   = "8006"
    source  = proxmox_virtual_environment_firewall_alias.ev_lan.name
    comment = "Proxmox UI (home LAN - fallback path)"
    log     = "info"
  }

  # The cluster manages its own nodes: CAPMOX clones/deletes VMs, CSI attaches
  # disks. Both go from inside the cluster to the Proxmox API (VNet gateway
  # 10.10.1.1:8006). The permission boundary is the token's ACL, not this rule.
  rule {
    type    = "in"
    action  = "ACCEPT"
    proto   = "tcp"
    dport   = "8006"
    source  = proxmox_virtual_environment_firewall_alias.cluster_net.name
    comment = "Proxmox API (CAPMOX + CSI, from inside the cluster)"
  }

  rule {
    type    = "in"
    action  = "ACCEPT"
    proto   = "tcp"
    dport   = "22"
    source  = proxmox_virtual_environment_firewall_alias.tailnet.name
    comment = "SSH (tailnet)"
    log     = "info"
  }

  rule {
    type    = "in"
    action  = "ACCEPT"
    proto   = "tcp"
    dport   = "22"
    source  = proxmox_virtual_environment_firewall_alias.ev_lan.name
    comment = "SSH (home LAN - fallback path)"
    log     = "info"
  }

  # Direct Tailscale peer-to-peer connection. Works without it, but every packet
  # then travels through a DERP relay — noticeable latency.
  rule {
    type    = "in"
    action  = "ACCEPT"
    proto   = "udp"
    dport   = "41641"
    comment = "Tailscale WireGuard (direct connection)"
  }

  rule {
    type    = "in"
    action  = "ACCEPT"
    proto   = "icmp"
    source  = proxmox_virtual_environment_firewall_alias.tailnet.name
    comment = "ping - also needed for MTU discovery"
  }
}

# ── Security group: Kubernetes node ─────────────────────────────────────────
# Ports come from Kubernetes' official "Ports and Protocols" list plus k3s' own (flannel). Also a CKA
# topic: which component listens on which port.
resource "proxmox_virtual_environment_cluster_firewall_security_group" "k8s_node" {
  name    = "k8s-node"
  comment = "k3s node - management from the tailnet (via the gateway), cluster traffic from the nodes"

  # Sources: `vnet-gw` = anything from the tailnet (SNAT'd by the subnet router, see the alias);
  # `+cluster-nodes` = the other nodes. The LAN can't reach the VNet at all (no route).

  # ── Management (from the tailnet) ────────────────────────────────────
  rule {
    type    = "in"
    action  = "ACCEPT"
    proto   = "tcp"
    dport   = "22"
    source  = "+${proxmox_virtual_environment_firewall_ipset.management.name}"
    comment = "SSH (tailnet, via the gateway)"
    log     = "info"
  }

  rule {
    type    = "in"
    action  = "ACCEPT"
    proto   = "tcp"
    dport   = "6443"
    source  = "+${proxmox_virtual_environment_firewall_ipset.management.name}"
    comment = "kube-apiserver (tailnet) - kubectl"
    log     = "info"
  }

  # Traefik on the kube-vip address 10.10.1.200. Apps on the tailnet use the Tailscale operator's
  # proxies instead, but Ingresses with a real host (cert-manager HTTP-01, future public apps)
  # go through here.
  rule {
    type    = "in"
    action  = "ACCEPT"
    proto   = "tcp"
    dport   = "80,443"
    source  = "+${proxmox_virtual_environment_firewall_ipset.management.name}"
    comment = "Traefik ingress (tailnet)"
    log     = "info"
  }

  # Tailnet only. This isn't how services are exposed (that's Traefik + kube-vip), but being able
  # to hit a NodePort directly helps when debugging.
  rule {
    type    = "in"
    action  = "ACCEPT"
    proto   = "tcp"
    dport   = "30000:32767"
    source  = "+${proxmox_virtual_environment_firewall_ipset.management.name}"
    comment = "NodePort range (tailnet, debugging)"
    log     = "info"
  }

  # VPC DNS (zone lab.internal) on its kube-vip address. Tailscale split DNS sends only
  # *.lab.internal queries here (tailscale.tf); the server answers its own zone and refuses
  # everything else, so this is not an open resolver. UDP for normal queries, TCP for large answers.
  rule {
    type    = "in"
    action  = "ACCEPT"
    proto   = "udp"
    dport   = "53"
    source  = "+${proxmox_virtual_environment_firewall_ipset.management.name}"
    comment = "VPC DNS lab.internal (tailnet)"
  }

  rule {
    type    = "in"
    action  = "ACCEPT"
    proto   = "tcp"
    dport   = "53"
    source  = "+${proxmox_virtual_environment_firewall_ipset.management.name}"
    comment = "VPC DNS lab.internal, TCP (tailnet)"
  }

  # ── Node to node ─────────────────────────────────────────────────────
  # Agents join and talk to the server on 6443 too (k3s multiplexes its supervisor onto the API
  # port). It matters that the ports below are NOT open from the gateway: through 10250 (kubelet
  # API) you can run commands in containers; 2379 (etcd) holds all of the cluster's secrets.
  rule {
    type    = "in"
    action  = "ACCEPT"
    proto   = "tcp"
    dport   = "6443"
    source  = "+${proxmox_virtual_environment_firewall_ipset.k8s_nodes.name}"
    comment = "kube-apiserver + k3s supervisor (between nodes)"
  }

  rule {
    type    = "in"
    action  = "ACCEPT"
    proto   = "tcp"
    dport   = "2379:2380"
    source  = "+${proxmox_virtual_environment_firewall_ipset.k8s_nodes.name}"
    comment = "etcd client + peer"
  }

  rule {
    type    = "in"
    action  = "ACCEPT"
    proto   = "tcp"
    dport   = "10250"
    source  = "+${proxmox_virtual_environment_firewall_ipset.k8s_nodes.name}"
    comment = "kubelet API"
  }

  rule {
    type    = "in"
    action  = "ACCEPT"
    proto   = "tcp"
    dport   = "10256"
    source  = "+${proxmox_virtual_environment_firewall_ipset.k8s_nodes.name}"
    comment = "kube-proxy health check"
  }

  rule {
    type    = "in"
    action  = "ACCEPT"
    proto   = "tcp"
    dport   = "10257:10259"
    source  = "+${proxmox_virtual_environment_firewall_ipset.k8s_nodes.name}"
    comment = "kube-controller-manager + kube-scheduler"
  }

  # flannel VXLAN (inside k3s). Not needed with one node, but the moment a worker joins, a
  # missing rule means pods on different nodes can't see each other — and the symptom shows up
  # somewhere unrelated, like "DNS isn't working". Linux port 8472, NOT IANA 4789.
  rule {
    type    = "in"
    action  = "ACCEPT"
    proto   = "udp"
    dport   = "8472"
    source  = "+${proxmox_virtual_environment_firewall_ipset.k8s_nodes.name}"
    comment = "flannel VXLAN"
  }

  rule {
    type    = "in"
    action  = "ACCEPT"
    proto   = "icmp"
    comment = "ping - also needed for MTU discovery"
  }
}

# ── Attaching to cluster VMs ───────────────────────────────────────────────
# Cluster VMs are now created and deleted by CAPMOX; their IDs aren't known
# in advance. Terraform can't attach rules to them one by one.
#
# So the group is attached to the VM template, the SOURCE of the
# clones. If Proxmox copies the VM's firewall config (/etc/pve/firewall/<vmid>.fw)
# during cloning, every new node inherits the group.
#
# VERIFIED 2026-10-06: the clone DOES inherit the options and the k8s-node rule, but that is not
# enough. A VM firewall only filters a NIC whose config says `firewall=1`, and CAPMOX writes net0
# itself (bridge + model) with no way to ask for that flag — its NetworkDevice API has no
# `firewall` field. So no CAPI node is ever filtered by what Terraform declares here.
# `make node-firewall` (infra/capi/node-firewall.sh) closes the gap on the running nodes: it sets
# firewall=1 on net0 and enables the VM firewall, checks the cluster is still reachable, and rolls
# back on its own if not. Run it again after CAPI creates or replaces a node.
#
# Skipped while `capi_template_vm_id` is null, so the base IaC (network,
# firewall groups, identities) can be applied before the template is built.
resource "proxmox_virtual_environment_firewall_options" "capi_template" {
  count     = var.capi_template_vm_id == null ? 0 : 1
  node_name = var.pve_node
  vm_id     = var.capi_template_vm_id

  enabled       = var.firewall_enabled
  input_policy  = "DROP"
  output_policy = "ACCEPT"
  macfilter     = true
  # OFF on purpose. The IP filter lets a VM send only from its own address, but the control plane
  # also owns the kube-vip addresses (10.10.1.5 API, 10.10.1.200 Traefik) and answers from them:
  # with the filter on, kubectl and every ingress die the moment the firewall is enabled. The MAC
  # filter stays: kube-vip announces those addresses with the node's own MAC.
  ipfilter     = false
  log_level_in = "info"
}

resource "proxmox_virtual_environment_firewall_rules" "capi_template" {
  count     = var.capi_template_vm_id == null ? 0 : 1
  node_name = var.pve_node
  vm_id     = var.capi_template_vm_id

  rule {
    security_group = proxmox_virtual_environment_cluster_firewall_security_group.k8s_node.name
    comment        = "k3s node rules - source template"
    iface          = "net0"
  }
}

resource "proxmox_virtual_environment_firewall_rules" "pve_host" {
  node_name = var.pve_node

  rule {
    security_group = proxmox_virtual_environment_cluster_firewall_security_group.pve_host.name
    comment        = "Proxmox host management rules"
  }
}
