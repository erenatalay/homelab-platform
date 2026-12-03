# ----------------------------------------------------------------------------
# We connect to Proxmox over Tailscale
#
# The endpoint is the tailnet address, not the LAN address (192.168.1.10). The
# difference: this configuration works from outside the house too, opening
# no port besides the VPN. No port forwarding on the modem; the Proxmox UI
# doesn't face the internet.
#
# TLS is VERIFIED. Proxmox serves a Let's Encrypt certificate for its MagicDNS
# name, issued through Tailscale and renewed by a timer on the host
# (host/pve-tailscale-cert.sh). So the endpoint must be that name, not an IP.
# WireGuard already encrypts the path; verification adds the other half: proof
# that the machine answering is really the Proxmox host.
#
# Authentication is an API token (`terraform@pve!tf`), never root's password.
# No SSH either: every resource here goes through the API, so the provider has
# no `ssh` block and Terraform needs no key on the host.
# ----------------------------------------------------------------------------
provider "proxmox" {
  endpoint  = "https://${var.pve_endpoint_host}:8006/"
  api_token = var.pve_api_token
  insecure  = var.pve_tls_insecure
}

provider "tailscale" {
  # OAuth client (not an API key): doesn't expire, narrow scope. Least privilege:
  #   devices:core (write)    look up the Proxmox device, disable its key expiry
  #   devices:routes (write)  approve its subnet routes
  #   policy_file (write)     ONLY when manage_tailscale_acl = true
  #   dns (write)             ONLY when manage_tailscale_dns = true (split DNS for lab.internal)
  # A scope the OAuth client doesn't have fails every plan, so each extra one is opt-in.
  oauth_client_id     = var.tailscale_oauth_client_id
  oauth_client_secret = var.tailscale_oauth_client_secret
  scopes = concat(
    ["devices:core", "devices:routes"],
    var.manage_tailscale_acl ? ["policy_file"] : [],
    var.manage_tailscale_dns ? ["dns"] : [],
  )
}
