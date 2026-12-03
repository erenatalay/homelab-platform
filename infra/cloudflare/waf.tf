# ----------------------------------------------------------------------------
# WAF, rate limit and edge rules (ADR-0028)
#
# Sized for the FREE plan, deliberately (limits from developers.cloudflare.com/waf, 2026-10-21):
# 5 custom rules, ONE rate limiting rule that matches on path (and verified-bot) only and counts
# per IP, no regex. Four custom rules are used, one stays spare. The 10 s window / 10 s block below
# is the shortest the API offers; if the API rejects it on your plan, widen `period` and
# `mitigation_timeout` together. Free also brings DDoS mitigation and Universal SSL without any
# rule here. Host-based rate limits and the OWASP Core Ruleset need a paid plan.
#
# Bot Fight Mode is NOT enabled. It runs outside the rules engine (no Skip rule can exempt anything
# from it) and Cloudflare documents that it "may challenge API or mobile app traffic". The phones
# talk to api.example.com from a React Native client, so a false positive would show up as "the
# camera never connects". Revisit with Super Bot Fight Mode (Pro), which can exempt a path.
# ----------------------------------------------------------------------------
locals {
  api_hosts = [for e in local.environments : e.api_host]

  # Cloudflare's expression language wants `{"a" "b"}` sets.
  api_hosts_set    = "{${join(" ", [for h in local.api_hosts : "\"${h}\""])}}"
  api_allowed_set  = "{${join(" ", [for p in var.api_allowed_paths : "\"${p}\""])}}"
  probe_fragments  = ["/.env", "/.git", "/.aws", "/.ssh", "/wp-admin", "/wp-login", "/xmlrpc.php", "/phpmyadmin", "/cgi-bin", "/vendor/phpunit", "/actuator", "/server-status"]
  scanner_agents   = ["sqlmap", "nikto", "nmap", "masscan", "zgrab", "gobuster", "dirbuster", "wpscan", "nuclei", "acunetix", "havij"]
  probe_expression = join(" or ", [for p in local.probe_fragments : "lower(http.request.uri.path) contains \"${p}\""])
  agent_expression = join(" or ", [for a in local.scanner_agents : "lower(http.user_agent) contains \"${a}\""])
}

resource "cloudflare_ruleset" "custom" {
  zone_id     = var.cloudflare_zone_id
  name        = "homelab custom rules"
  description = "Managed by infra/cloudflare (waf.tf). Edits made in the dashboard are overwritten by the next apply."
  kind        = "zone"
  phase       = "http_request_firewall_custom"

  rules = [
    {
      description = "Block secret/CMS/admin path probes (nothing here serves them)"
      expression  = local.probe_expression
      action      = "block"
    },
    {
      description = "Block methods the apps never use"
      expression  = "not http.request.method in {\"GET\" \"HEAD\" \"POST\" \"PUT\" \"PATCH\" \"DELETE\" \"OPTIONS\"}"
      action      = "block"
    },
    {
      description = "Block well-known vulnerability scanners by user agent"
      expression  = local.agent_expression
      action      = "block"
    },
    {
      description = "API hosts: only the relay upgrade and the health probes reach the cluster"
      expression  = "http.host in ${local.api_hosts_set} and not http.request.uri.path in ${local.api_allowed_set}"
      action      = "block"
    },
  ]
}

# Free plan: ONE rule, matching by path only, counting per IP (per Cloudflare data center, which
# is what `cf.colo.id` does). A flood guard, not a per-endpoint quota; the relay has its own limits
# (CAMERA_ENROLL_PER_HOUR, MAX_CLIENTS) behind the proof-of-key handshake.
resource "cloudflare_ruleset" "rate_limit" {
  zone_id     = var.cloudflare_zone_id
  name        = "homelab rate limit"
  description = "Managed by infra/cloudflare (waf.tf)."
  kind        = "zone"
  phase       = "http_ratelimit"

  rules = [
    {
      description = "Flood guard: ${var.rate_limit_requests} requests per 10 s per client IP"
      expression  = "http.request.uri.path contains \"/\""
      action      = "block"
      ratelimit = {
        characteristics     = ["cf.colo.id", "ip.src"]
        period              = 10
        requests_per_period = var.rate_limit_requests
        mitigation_timeout  = 10
      }
    },
  ]
}

# www → apex, so there is one canonical address (the site's canonical URL is https://example.com).
resource "cloudflare_ruleset" "redirects" {
  zone_id     = var.cloudflare_zone_id
  name        = "homelab redirects"
  description = "Managed by infra/cloudflare (waf.tf)."
  kind        = "zone"
  phase       = "http_request_dynamic_redirect"

  rules = [
    {
      description = "www to apex"
      expression  = "http.host eq \"www.${var.domain}\""
      action      = "redirect"
      action_parameters = {
        from_value = {
          status_code           = 301
          preserve_query_string = true
          target_url = {
            expression = "concat(\"https://${var.domain}\", http.request.uri.path)"
          }
        }
      }
    },
  ]
}
