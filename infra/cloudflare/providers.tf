# Authentication is an API TOKEN (never the Global API Key), created in
# dash.cloudflare.com → My Profile → API Tokens → Create Custom Token, scoped to this account
# and this one zone. Least privilege:
#
#   Account · Cloudflare Tunnel · Edit     create the two tunnels and their ingress rules
#   Zone · DNS · Edit                      the CNAME records that point at the tunnels
#   Zone · Zone Settings · Edit            SSL mode, minimum TLS, HSTS
#   Zone · Zone WAF · Edit                 custom rules and the rate limit
#   Zone · Single Redirect · Edit          the www → apex redirect rule
#   Zone · DNSSEC · Edit                   only while enable_dnssec = true
#   Zone · Zone · Read                     provider looks the zone up
#
# A permission the token lacks fails the plan with 403 naming the endpoint, so a missing one is
# found at the first `make cloudflare-plan`, not halfway through an apply.
provider "cloudflare" {
  api_token = var.cloudflare_api_token
}
