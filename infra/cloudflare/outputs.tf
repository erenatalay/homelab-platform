output "hostnames" {
  description = "Public address of each environment."
  value = {
    for env, e in local.environments : env => {
      site = "https://${e.site_host}"
      api  = "wss://${e.api_host}"
    }
  }
}

# Sensitive: `terraform output -json tunnel_tokens` (make cloudflare-tunnel-secret reads it).
output "tunnel_tokens" {
  description = "Token each environment's cloudflared pod starts with."
  value       = { for env, t in data.cloudflare_zero_trust_tunnel_cloudflared_token.main : env => t.token }
  sensitive   = true
}

output "dnssec_ds" {
  description = "DS record to add at the registrar (not needed when the domain is registered at Cloudflare)."
  value       = var.enable_dnssec ? cloudflare_zone_dnssec.this[0].ds : null
}
