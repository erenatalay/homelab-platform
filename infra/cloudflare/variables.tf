variable "cloudflare_api_token" {
  description = "API token with the permissions listed in providers.tf. Comes from the Keychain (keychain-env.sh)."
  type        = string
  sensitive   = true
}

variable "cloudflare_account_id" {
  description = "Cloudflare account ID (dashboard → any zone → Overview → right column). Not a secret; kept in the Keychain only so the repo carries no account identifiers."
  type        = string
}

variable "cloudflare_zone_id" {
  description = "Zone ID of the domain (dashboard → your domain → Overview → right column)."
  type        = string
}

variable "domain" {
  description = "The registered domain; the zone above must be this one."
  type        = string
  default     = "example.com"
}

variable "enable_dnssec" {
  description = "Sign the zone. After the first apply, copy the DS record from the `dnssec_ds` output to the registrar (automatic when the domain is registered at Cloudflare)."
  type        = bool
  default     = true
}

variable "hsts_max_age" {
  description = "HSTS max-age in seconds. 6 months to start with; raise to a year once nothing under the domain needs plain HTTP. No `preload`: it is a one-way door (.app is already preloaded by the registry anyway)."
  type        = number
  default     = 15552000
}

variable "api_allowed_paths" {
  description = "Paths the API host accepts at the edge; everything else is blocked before it reaches the cluster. `/` is the app itself; the others are the health probes. Every new API route must be added here too."
  type        = list(string)
  default     = ["/", "/healthz", "/readyz"]
}

variable "rate_limit_requests" {
  description = "Requests one client IP may make per 10 seconds, over every host in the zone, before it is blocked for 10 seconds. The Free plan allows ONE rate limiting rule, a 10 s window and path-only matching, so this is a coarse, zone-wide flood guard; finer limits need Pro."
  type        = number
  default     = 100
}
