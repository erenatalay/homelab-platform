# ----------------------------------------------------------------------------
# dev / test: a real hostname that only works over the VPN (ADR-0028)
#
# `dev.example.com` and `api-dev.example.com` are DNS-ONLY records (grey cloud, not proxied) that
# point at a PRIVATE address: Traefik's load balancer IP inside the VPC (10.10.1.200). Anybody can
# resolve the name; only a device on the tailnet can reach the address, because 10.10.1.0/24 is
# routed solely by the Proxmox host's Tailscale subnet router (infra/proxmox/tailscale.tf). From the
# internet the packets go nowhere: no tunnel, no port forward, no public origin.
#
# What a stranger learns from the record: that a dev environment exists and its VPC address, which
# is not routable. If even that is too much, serve the names from the VPC DNS + Tailscale split DNS
# instead (ADR-0024) and drop these records.
#
# The TLS certificate for these names is a Let's Encrypt one that cert-manager obtains with the
# DNS-01 challenge (platform/ingress/cluster-issuer.yaml `letsencrypt-dns`): proof of control is a
# TXT record, so nothing has to be reachable from the internet. Test environments and PR previews
# follow the same rule and get their own names here, never a tunnel route.
# ----------------------------------------------------------------------------
variable "traefik_vip" {
  description = "Traefik's LoadBalancer IP in the VPC (platform/ingress/traefik.yaml, infra/check-network.py)."
  type        = string
  default     = "10.10.1.200"

  validation {
    condition     = can(regex("^(10\\.|192\\.168\\.|172\\.(1[6-9]|2[0-9]|3[01])\\.)", var.traefik_vip))
    error_message = "traefik_vip must be a private address: dev/test must never point at a public IP."
  }
}

locals {
  vpn_only_hosts = {
    dev_site = "dev.${var.domain}"
    dev_api  = "api-dev.${var.domain}"
  }
}

resource "cloudflare_dns_record" "vpn_only" {
  for_each = local.vpn_only_hosts

  zone_id = var.cloudflare_zone_id
  name    = each.value
  type    = "A"
  content = var.traefik_vip
  # NOT proxied: Cloudflare cannot proxy a private address, and must not (it would need a public origin).
  proxied = false
  ttl     = 300
  comment = "VPN-only: private Traefik VIP, reachable over the tailnet only (managed by infra/cloudflare)"
}
