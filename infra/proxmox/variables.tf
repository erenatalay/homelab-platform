# ── Proxmox access ──────────────────────────────────────────────────────────
variable "pve_endpoint_host" {
  description = <<-EOT
    MagicDNS name of the Proxmox host, e.g. `pve.tail1234.ts.net`
    (the tailnet name shown under Tailscale admin → DNS).

    NOT an IP: the certificate is issued for this name, so TLS verification
    only passes with it. It goes over the tailnet, so it works away from home
    too and no port has to be opened on the router.
  EOT
  type        = string

  validation {
    condition     = var.pve_tls_insecure || !can(regex("^[0-9.]+$", var.pve_endpoint_host))
    error_message = "pve_endpoint_host must be the MagicDNS name on the certificate, not an IP (e.g. pve.tail1234.ts.net)."
  }
}

variable "pve_tls_insecure" {
  description = <<-EOT
    Do NOT verify the Proxmox certificate. Recovery only: when the
    certificate expired or is not set up yet. Normally stays false.
  EOT
  type        = bool
  default     = false
}

variable "pve_api_token" {
  description = <<-EOT
    Format: `terraform@pve!tf=<token-secret>`

    Pass it as an environment variable, never write it into tfvars:
      export TF_VAR_pve_api_token='terraform@pve!tf=<token-secret>'
  EOT
  type        = string
  sensitive   = true
}

variable "pve_node" {
  description = "Proxmox node name (see `pvesh get /nodes`)"
  type        = string
  default     = "pve"
}

variable "pve_lan_cidr" {
  description = "The home LAN the Proxmox host lives on. Used by the firewall rules."
  type        = string
  default     = "192.168.1.0/24"
}

# ── Tailscale ───────────────────────────────────────────────────────────────
variable "tailscale_oauth_client_id" {
  description = "Tailscale OAuth client ID (Settings -> OAuth clients)"
  type        = string
  sensitive   = true
}

variable "tailscale_oauth_client_secret" {
  description = "Tailscale OAuth client secret"
  type        = string
  sensitive   = true
}

variable "tailscale_pve_hostname" {
  description = <<-EOT
    Name of the Proxmox host on the tailnet. Terraform looks this device up
    to APPROVE its subnet routes — with a wrong name it cannot find it.

    The first column of `tailscale status`.
  EOT
  type        = string
  default     = "pve"
}

variable "tailscale_tag" {
  description = <<-EOT
    Tag put on the generated auth key and the devices.

    The tag is REQUIRED: an untagged key is bound to your personal account,
    the machine acts as you, and it drops off when your account leaves the
    tailnet.

    The tag must be listed under `tagOwners` in the tailnet policy — the ACL
    in `tailscale.tf` does that.
  EOT
  type        = string
  default     = "tag:lab"
}

# ── SDN (VPC) ───────────────────────────────────────────────────────────────
variable "sdn_zone" {
  description = "SDN zone ID. Proxmox limits it to 8 characters."
  type        = string
  default     = "lab"

  validation {
    condition     = can(regex("^[a-z][a-z0-9]{0,7}$", var.sdn_zone))
    error_message = "sdn_zone: lowercase letters/digits, starting with a letter, at most 8 characters."
  }
}

variable "sdn_vnet" {
  description = "VNet ID. Proxmox limits it to 8 characters."
  type        = string
  default     = "k8s"

  validation {
    condition     = can(regex("^[a-z][a-z0-9]{0,7}$", var.sdn_vnet))
    error_message = "sdn_vnet: lowercase letters/digits, starting with a letter, at most 8 characters."
  }
}

variable "vpc_cidr" {
  description = <<-EOT
    The cluster network. It must NOT overlap the home LAN, nor Kubernetes'
    own networks:
      pod network      10.244.0.0/16  (infra/capi/cluster.yaml)
      service network  10.96.0.0/12   (infra/capi/cluster.yaml)
  EOT
  type        = string
  default     = "10.10.1.0/24"
}

variable "capi_template_vm_id" {
  description = <<-EOT
    VM ID of the template CAPMOX clones.

    NOT a plain Ubuntu template: the one built by `make template`, with the
    k3s binary and its images baked in. CAPMOX downloads nothing when it
    creates a node; it clones the ready image (infra/capi/README.md).

    Leave it null while there is no template yet: the network, firewall
    groups and credentials are still created, only the firewall rules bound
    to the template are skipped. Set the ID after building it and apply again.
  EOT
  type        = number
  default     = null
}

variable "node_datastore" {
  description = <<-EOT
    Storage for the node disks (see `pvesm status`).

    MUST BE AN SSD (`local-lvm`): etcd fsyncs on every write. On a spinning
    disk the control plane ends up in an IO-wait storm
    (docs/adr/0015-single-node.md). The template (`make template`) and its
    clones live on the same storage.
  EOT
  type        = string
  default     = "local-lvm"
}

# ── Security ────────────────────────────────────────────────────────────────
variable "firewall_enabled" {
  description = <<-EOT
    Makes the Proxmox firewall ENFORCING.

    Defaults to `false` on purpose: the datacenter input policy is DROP. If
    the rules are wrong you lose access to the Proxmox UI and SSH — on a
    headless home server that means finding a monitor and a keyboard.

    Order:
      1. apply → the rules exist but are not enforced
      2. Proxmox UI → Datacenter → Firewall → review the rules
      3. firewall_enabled = true → apply
  EOT
  type        = bool
  default     = false
}

variable "manage_tailscale_acl" {
  description = <<-EOT
    Whether Terraform manages the tailnet policy.

    Defaults to `false`: this resource replaces the WHOLE policy. It
    overwrites any policy you already have, and a wrong rule can cut your
    access to the tailnet.

    Before turning it on: Tailscale admin → Access Controls → copy your
    current policy and keep it.
  EOT
  type        = bool
  default     = false
}

variable "manage_tailscale_dns" {
  description = <<-EOT
    Whether to write split DNS into the tailnet: *.lab.internal queries go
    to the VPC DNS (local.address_plan.dns_vip), the rest resolves as usual.

    Defaults to `false`, because without the `dns` scope on the OAuth client
    the whole plan fails. Before turning it on: Tailscale admin → Settings →
    OAuth clients → give this client the `dns` (write) scope. The VPC DNS
    must also be running in the cluster (platform/dns/vpc-dns.yaml);
    otherwise lab.internal queries time out.
  EOT
  type        = bool
  default     = false
}
