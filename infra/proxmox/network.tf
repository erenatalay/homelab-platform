# ----------------------------------------------------------------------------
# SDN — Proxmox's VPC
#
# In a flat setup VMs attach directly to `vmbr0`, i.e. the home LAN. Then the
# cluster network shares a broadcast domain with your TV, printer and guests'
# phones. No isolation, no segmentation, and no answer to "which machine can
# talk to what".
#
# SDN changes that. Three concepts:
#
#   Zone    Isolation domain. The `simple` type creates a bridge NOT ATTACHED
#           to a physical interface — traffic stays inside the node.
#   VNet    Virtual network inside that zone. VMs attach to it.
#   Subnet  The VNet's CIDR, gateway and SNAT setting.
#
# AWS equivalent: Zone ≈ VPC, VNet ≈ subnet, `snat` ≈ NAT Gateway.
#
# ── Access path ────────────────────────────────────────────────────────
# VMs are NOT reachable DIRECTLY from the LAN. The path is:
#
#   your PC → Tailscale → Proxmox host → SDN gateway → VM
#
# The Proxmox host is also the subnet router (tailscale.tf) and advertises this
# network to the tailnet. So cluster access depends on the VPN — no open ports on the modem.
#
# ── If it breaks ───────────────────────────────────────────────────────
# If SDN is applied wrongly the VM has no network at all, cloud-init can't
# reach anything and k3s never joins. Symptom: VM boots but no SSH.
# Check: Proxmox UI → Datacenter → SDN → the zone's `Status` column.
# Rollback: set `bridge` in `nodes.tf` to `vmbr0` and give a static IP from the
# LAN range — you're back to a flat, SDN-less setup.
# ----------------------------------------------------------------------------

resource "proxmox_sdn_zone_simple" "lab" {
  id    = var.sdn_zone
  nodes = [var.pve_node]

  # 1500: the SDN bridge isn't attached to a physical interface, so there's no
  # encapsulation overhead and the standard MTU works. A VXLAN zone would need 1450.
  mtu = 1500

  # No `dns`: that field takes the NAME of a DNS server object defined under
  # Datacenter → SDN → Options (used for PowerDNS records), not an IP address.
  # A raw IP is rejected ("dns: 1.1.1.1 don't exist"). Nodes don't need it: their
  # resolver comes from cloud-init and pods use CoreDNS.
}

resource "proxmox_sdn_vnet" "k8s" {
  id   = var.sdn_vnet
  zone = proxmox_sdn_zone_simple.lab.id

  # `isolate_ports` is deliberately off: cluster nodes must see each other
  # (API, kubelet, flannel). With port isolation on, node-to-node traffic
  # would be cut and the cluster would never come up.
}

# ----------------------------------------------------------------------------
# Address plan — the fixed addresses inside the VPC
#
# The full plan (pod and service networks, node pool, reserved ranges) lives in
# infra/check-network.py, which `make lint` and CI run against every file that
# repeats an address. These offsets must match it; the check fails if they don't.
# ----------------------------------------------------------------------------
locals {
  address_plan = {
    gateway     = cidrhost(var.vpc_cidr, 1)   # Proxmox host on the VNet: SNAT, Proxmox API
    api_vip     = cidrhost(var.vpc_cidr, 5)   # kube-apiserver (kube-vip)
    dns_vip     = cidrhost(var.vpc_cidr, 53)  # VPC DNS, zone lab.internal (platform/dns)
    ingress_vip = cidrhost(var.vpc_cidr, 200) # Traefik (kube-vip)
  }
}

resource "proxmox_sdn_subnet" "k8s" {
  vnet = proxmox_sdn_vnet.k8s.id
  cidr = var.vpc_cidr

  # Gateway = first address of the CIDR. The Proxmox host listens here and
  # routes the VMs' outbound traffic.
  gateway = local.address_plan.gateway

  # Without SNAT, VMs can't reach the internet: apt and every app image pull
  # would fail (k3s itself is in the template). It must be on.
  snat = true

  # Deliberately NO DHCP. Node addresses are fixed via cloud-init (nodes.tf)
  # because the API server's advertise address and the kube-vip VIP must be
  # known in advance — an address from DHCP isn't known at that point.
}

# ----------------------------------------------------------------------------
# SDN changes pile up as "pending" and don't take effect until APPLIED — this
# is the equivalent of the "Apply" button in the Proxmox UI.
#
# Without this resource the zone/vnet/subnet exist in Terraform, show as
# "pending" in Proxmox, and the VM's network DOESN'T WORK. A silent failure;
# finding the cause takes hours.
# ----------------------------------------------------------------------------
resource "proxmox_sdn_applier" "finalizer" {
  lifecycle {
    replace_triggered_by = [
      proxmox_sdn_zone_simple.lab,
      proxmox_sdn_vnet.k8s,
      proxmox_sdn_subnet.k8s,
    ]
  }

  depends_on = [
    proxmox_sdn_zone_simple.lab,
    proxmox_sdn_vnet.k8s,
    proxmox_sdn_subnet.k8s,
  ]
}
