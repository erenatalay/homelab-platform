# Every public name is a PROXIED CNAME to its environment's tunnel (`<tunnel id>.cfargotunnel.com`).
# Proxied (orange cloud) is what puts the traffic through the WAF and the Cloudflare certificate;
# the target itself is not routable from the internet. `ttl = 1` means "automatic" for proxied records.
locals {
  # hostname → environment, for every name that ends up at a tunnel.
  tunnel_hosts = merge([
    for env, e in local.environments : { (e.site_host) = env, (e.api_host) = env }
  ]...)
}

resource "cloudflare_dns_record" "tunnel" {
  for_each = local.tunnel_hosts

  zone_id = var.cloudflare_zone_id
  name    = each.key
  type    = "CNAME"
  content = "${cloudflare_zero_trust_tunnel_cloudflared.main[each.value].id}.cfargotunnel.com"
  proxied = true
  ttl     = 1
  comment = "${each.value} tunnel (managed by infra/cloudflare)"
}

# www is redirected to the apex at the edge (waf.tf), so nothing ever reaches an origin for it; the
# record only has to exist and be proxied for Cloudflare to answer.
resource "cloudflare_dns_record" "www" {
  zone_id = var.cloudflare_zone_id
  name    = "www.${var.domain}"
  type    = "CNAME"
  content = var.domain
  proxied = true
  ttl     = 1
  comment = "redirected to the apex by a redirect rule (managed by infra/cloudflare)"
}
