# ----------------------------------------------------------------------------
# The prod Cloudflare tunnel (ADR-0028)
#
# The tunnel is an OUTBOUND connection: the cloudflared pod in the cluster (platform/public-tunnel)
# dials Cloudflare, so the home network opens no port and the origin has no public address to
# attack. Traffic can only arrive through Cloudflare, i.e. through the WAF rules in waf.tf.
#
# ONLY prod is public. dev, test and PR previews must never be reachable from the internet: they
# have their own VPN-only names (dns-private.tf), never a tunnel route (ADR-0028). The `check` below fails
# the plan if anything but `prod` is added to `environments`; changing that is an ADR, not an edit.
#
# "Remotely managed" (config_src = cloudflare): the ingress rules below live in Cloudflare and so
# in this Git repo, and the pod needs only a token. Locally-managed tunnels would put the rules
# in a ConfigMap and a credentials JSON in a Secret — two places to keep in step.
#
# Hostnames. The Universal SSL certificate covers the apex and ONE level (*.example.com).
# ----------------------------------------------------------------------------
locals {
  environments = {
    prod = {
      site_host = var.domain
      api_host  = "api.${var.domain}"
      namespace = "example-prod"
    }
  }
}

check "only_prod_is_public" {
  assert {
    condition     = keys(local.environments) == ["prod"]
    error_message = "Only prod may have a public tunnel. dev/test are tailnet-only (ADR-0028)."
  }
}

resource "random_id" "tunnel_secret" {
  for_each    = local.environments
  byte_length = 32
}

resource "cloudflare_zero_trust_tunnel_cloudflared" "main" {
  for_each   = local.environments
  account_id = var.cloudflare_account_id
  name       = "homelab-${each.key}"
  config_src = "cloudflare"

  tunnel_secret = random_id.tunnel_secret[each.key].b64_std

  lifecycle {
    # The API never returns the secret, so it would otherwise show as a diff on every plan.
    ignore_changes = [tunnel_secret]
  }
}

resource "cloudflare_zero_trust_tunnel_cloudflared_config" "main" {
  for_each   = local.environments
  account_id = var.cloudflare_account_id
  tunnel_id  = cloudflare_zero_trust_tunnel_cloudflared.main[each.key].id

  config = {
    ingress = concat([
      {
        # The example app's site. Service port 80 → container 8080 (k8s/chart `service.port`).
        hostname = each.value.site_host
        service  = "http://hello.${each.value.namespace}.svc.cluster.local:80"
      },
      {
        # The API host. In the example it is the same service; a real project points it at its
        # backend. Cloudflare proxies WebSocket upgrades on every plan (100 s idle limit: ping).
        hostname = each.value.api_host
        service  = "http://hello.${each.value.namespace}.svc.cluster.local:80"
      },
      ],
      [{
        # Required last rule: anything else that reaches this tunnel gets a 404, never a default origin.
        service = "http_status:404"
      }],
    )
  }
}

# The token the cloudflared pod starts with. `make cloudflare-tunnel-secret` copies it into the
# cluster; it never goes through the repo or a chat.
data "cloudflare_zero_trust_tunnel_cloudflared_token" "main" {
  for_each   = local.environments
  account_id = var.cloudflare_account_id
  tunnel_id  = cloudflare_zero_trust_tunnel_cloudflared.main[each.key].id
}
