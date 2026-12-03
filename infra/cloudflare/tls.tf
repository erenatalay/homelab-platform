# ----------------------------------------------------------------------------
# Certificates and transport security
#
# EDGE certificate: Cloudflare's Universal SSL. Issued and renewed automatically for the apex and
# `*.example.com`, free, nothing to rotate — this replaces cert-manager + Let's Encrypt for public
# traffic (HTTP-01 could not work anyway: the cluster has no inbound port).
#
# TUNNEL leg: cloudflared ↔ Cloudflare is mutually authenticated TLS (QUIC), always on.
#
# ORIGIN leg: cloudflared → Service is plain HTTP inside the cluster; there is no public origin, so
# there is nothing to put an Origin CA certificate on. `ssl = strict` still matters as a guard: if
# a record is ever added that bypasses the tunnel, Cloudflare refuses an origin without a valid cert.
# ----------------------------------------------------------------------------
locals {
  zone_settings = {
    # Full (strict): validate the origin certificate, never fall back to plain HTTP.
    ssl = "strict"
    # 301 every http:// request to https:// at the edge.
    always_use_https = "on"
    # TLS 1.0/1.1 are dead; 1.2 is the floor (same as Traefik's TLSOption, platform/ingress).
    min_tls_version = "1.2"
    tls_1_3         = "on"
    # Rewrite http:// links in pages to https://.
    automatic_https_rewrites = "on"
    # The relay is a WebSocket. On by default; stated so a dashboard click can't silently turn it off.
    websockets = "on"
  }
}

resource "cloudflare_zone_setting" "this" {
  for_each = local.zone_settings

  zone_id    = var.cloudflare_zone_id
  setting_id = each.key
  value      = each.value
}

# HSTS for every host under the zone. .app is on the browsers' preload list as a whole TLD, so
# http:// is refused anyway; the header covers clients that don't ship that list and curl-style tools.
resource "cloudflare_zone_setting" "hsts" {
  zone_id    = var.cloudflare_zone_id
  setting_id = "security_header"
  value = {
    strict_transport_security = {
      enabled            = true
      max_age            = var.hsts_max_age
      include_subdomains = true
      preload            = false
      nosniff            = true
    }
  }
}

resource "cloudflare_zone_dnssec" "this" {
  count = var.enable_dnssec ? 1 : 0

  zone_id = var.cloudflare_zone_id
  status  = "active"
}
