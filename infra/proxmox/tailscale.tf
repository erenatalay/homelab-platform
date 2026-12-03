# ----------------------------------------------------------------------------
# Bring the tailnet under code too
#
# In most setups Tailscale stays "a few clicks in the admin panel". The result:
# route approval gets forgotten, keys expire, and who can reach what is written
# down nowhere. Here all three live in Terraform.
#
# The most valuable one is subnet route APPROVAL. When done by hand:
#   `tailscale status` looks healthy, the device is connected, but since the
#   advertised routes aren't approved you can't reach anything. This is the
#   number one "it works but it doesn't" trap in this setup, and the resource
#   below removes it entirely.
# ----------------------------------------------------------------------------

# The Proxmox host is ALREADY in the tailnet (installed by hand, Step 2).
# Terraform doesn't create it; it looks it up and manages its settings.
data "tailscale_device" "pve" {
  hostname = var.tailscale_pve_hostname

  # If the device isn't visible yet (just joined, not reflected in the API), wait.
  wait_for = "30s"
}

# ── Subnet routes: APPROVE ──────────────────────────────────────────────────
# Two networks are advertised:
#   home LAN     Proxmox UI, printer, other devices
#   VPC (SDN)    Kubernetes nodes and kube-apiserver
#
# Without the second you can't reach the cluster from anywhere — the SDN
# network isn't routed from the LAN, the only path is the Proxmox host.
#
# IMPORTANT: these routes must be ADVERTISED on the Proxmox host:
#   tailscale set --advertise-routes=192.168.1.0/24,10.10.1.0/24
# Terraform only approves; it can't approve a route that isn't advertised.
resource "tailscale_device_subnet_routes" "pve" {
  device_id = data.tailscale_device.pve.node_id

  routes = [
    var.pve_lan_cidr,
    var.vpc_cidr,
  ]
}

# ── Key expiry ──────────────────────────────────────────────────────────────
# By default device keys expire after 180 days and the connection drops that
# day. For a subnet router that means access to the whole home network
# vanishing one morning for no apparent reason.
resource "tailscale_device_key" "pve" {
  device_id           = data.tailscale_device.pve.node_id
  key_expiry_disabled = true
}

# ── Split DNS: *.lab.internal → VPC DNS ─────────────────────────────────────
# The cloud equivalent is a private hosted zone (Route 53) attached to the VPC: names that only
# exist inside. Tailnet clients ask the VPC DNS server for this one domain and keep using their
# normal resolver for everything else. The query travels the subnet route like any other packet
# (Mac → Tailscale → Proxmox host → 10.10.1.53), so no extra exposure.
# Opt-in: needs the `dns` OAuth scope (variables.tf, manage_tailscale_dns).
resource "tailscale_dns_split_nameservers" "lab_internal" {
  count = var.manage_tailscale_dns ? 1 : 0

  domain      = "lab.internal"
  nameservers = [local.address_plan.dns_vip]
}

# No auth key is created here on purpose: VMs don't join the tailnet (they're
# reached through the subnet router), and an unused, reusable, pre-authorised
# key would only sit in the state as a credential waiting to leak. If a VM ever
# needs to join directly, create a short-lived, tagged key for that moment.

# ----------------------------------------------------------------------------
# Tailnet policy (ACL)
#
# OFF BY DEFAULT, deliberately: this resource replaces the tailnet's ENTIRE
# policy. If you have an existing policy it gets overwritten, and a wrong
# rule can cut off your access to the tailnet.
#
# Back up your current policy before enabling it:
#   Tailscale admin panel -> Access Controls -> copy all of it
# ----------------------------------------------------------------------------
resource "tailscale_acl" "this" {
  count = var.manage_tailscale_acl ? 1 : 0

  # HuJSON: JSON that allows comments, so WHY the policy is the way it is
  # lives right next to the policy itself.
  acl = <<-HUJSON
    {
      // ── Tag ownership ───────────────────────────────────────────────
      // Who may assign a tag. An undefined tag is rejected with
      // "tag not permitted".
      "tagOwners": {
        "${var.tailscale_tag}": ["autogroup:admin"],
        // Tailscale Kubernetes operator (platform/argocd/apps/tailscale.yaml).
        // The operator tags the proxies it creates (ArgoCD, Grafana, PR
        // previews) with tag:k8s, so it must own that tag.
        "tag:k8s-operator": [],
        "tag:k8s": ["tag:k8s-operator"],
      },

      // ── Automatic route approval ────────────────────────────────────
      // `tailscale_device_subnet_routes` above approves the only subnet
      // router in this tailnet. This block is for routers added later:
      // if a device carrying the tag advertises these networks, they
      // take effect without waiting for approval.
      "autoApprovers": {
        "routes": {
          "${var.pve_lan_cidr}": ["autogroup:admin", "${var.tailscale_tag}"],
          "${var.vpc_cidr}":     ["autogroup:admin", "${var.tailscale_tag}"],
        },
      },

      // ── Access ──────────────────────────────────────────────────────
      // Single-person tailnet: the owner can reach everything. With more
      // people this would be narrowed — e.g. kube-apiserver (6443)
      // allowed only for a specific group.
      "grants": [
        {
          "src": ["autogroup:member"],
          "dst": ["*"],
          "ip":  ["*"],
        },
      ],

      // ── Tailscale SSH ───────────────────────────────────────────────
      // SSH authentication is bound to tailnet identity: distributing,
      // rotating and revoking keys goes away.
      "ssh": [
        {
          "action": "accept",
          "src":    ["autogroup:member"],
          "dst":    ["autogroup:self"],
          "users":  ["autogroup:nonroot", "root"],
        },
      ],
    }
  HUJSON
}
