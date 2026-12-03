# ADR-0028 — Your domain: a named Cloudflare tunnel for prod; dev/test VPN-only; Universal SSL and Free-plan WAF

**Status:** accepted. Replaces the random `trycloudflare.com` Quick Tunnel address assumed by ADR-0022.
Optional: the platform works without a domain (tailnet addresses only).

## Context
A Quick Tunnel gives a random `*.trycloudflare.com` address that changes when the pod restarts, with no
WAF and no rate limit. With a domain on Cloudflare, prod can be served on a stable address with a
certificate and a WAF. **Rule: dev, test and previews are never public; they work over the VPN
(Tailscale) only. Only prod is on the internet.**

No port is opened at home: the tunnel does not leave from Proxmox but from inside the cluster, as a
`cloudflared` pod (an outbound connection; no port forwarding on the router).

## Decision

### Addresses
| Environment | Access | Site | API |
|---|---|---|---|
| prod | **internet** (Cloudflare tunnel) | `https://example.com` (`www` → apex redirect) | `https://api.example.com` |
| dev | **VPN only (tailnet)** | `https://dev.example.com` | `https://api-dev.example.com` |
| test / PR previews | VPN only | same rule | same rule |

In the boilerplate both the site and the API host route to the example `hello` service; point them at
your own services in `infra/cloudflare/tunnel.tf`.

**Why the dev addresses do not open without the VPN:** `dev.example.com` and `api-dev.example.com` are
**DNS-only** (grey cloud, no proxy) A records pointing at a **private** address: Traefik's VPC IP
`10.10.1.200` ([dns-private.tf](../../infra/cloudflare/dns-private.tf)). Anyone can resolve the name,
but `10.10.1.0/24` is not routed on the internet; only tailnet devices going through the Proxmox host's
subnet router reach it. No tunnel, no open port. cert-manager gets the certificate from Let's Encrypt
with **DNS-01** (`letsencrypt-dns`; validated with a TXT record, no inbound access needed). The only
thing the record reveals is that a dev environment exists and its VPC address (not routable). If even
that is too much, serve it with the VPC DNS + Tailscale split DNS of ADR-0024.

**The guarantee (in three places; if one is skipped another catches it):**
1. Terraform: `check "only_prod_is_public"` ([tunnel.tf](../../infra/cloudflare/tunnel.tf)) warns if
   anything other than `prod` is added to the tunnel's `environments`; `traefik_vip` must be a private
   address (validation); dev records are not proxied.
2. Repo: `make lint` → [check-nonprod-private.sh](../../platform/ingress/check-nonprod-private.sh)
   renders every dev/test env file with the chart and fails on a `<service>-public` Ingress
   (`ingress.public`) or on access allowed from the `*-tunnel` namespace.
3. Cluster: the `cloudflared` egress policy only reaches `<project>-prod` pods; dev namespaces cannot be
   reached through the tunnel.

### Tunnel
- **One named tunnel, prod only** (`cloudflared-prod` Deployment, token `cloudflared-prod-token`).
- **Remotely managed** (`config_src = cloudflare`): host → Service rules live in Terraform
  ([infra/cloudflare/tunnel.tf](../../infra/cloudflare/tunnel.tf)), i.e. in Git. The pod only needs
  `TUNNEL_TOKEN`. A locally managed tunnel would keep the rules in a ConfigMap and the identity in a
  Secret: two places that can drift apart.
- **Not through Traefik**, straight to the Service: the tunnel does host routing, the Cloudflare edge
  does rate limiting and WAF, and nothing extra sits in front of WebSockets. The cost: the chart's
  `ingress.public` (Traefik rate limit) is not used on this path.
- The token never enters Git, a chat or `kubectl describe`: `make cloudflare-tunnel-secret` writes it
  from the Terraform output into the `public-tunnel/cloudflared-prod-token` Secret, and the pod reads it
  as an env var through `secretKeyRef`.
- NetworkPolicy: the `public-tunnel` egress list only allows the prod service pods; the prod service's
  `allowedNamespaces` includes `public-tunnel`. dev has no path from the tunnel.

### Certificate and TLS
| Hop | What | Managed by |
|---|---|---|
| Visitor ↔ Cloudflare | **Universal SSL** (apex + `*.example.com`), free, auto-renewed | Cloudflare |
| Cloudflare ↔ `cloudflared` | Mutually authenticated TLS (QUIC), always on | Cloudflare |
| `cloudflared` → Service | Plain HTTP inside the cluster; there is no public origin | — |

Zone settings ([tls.tf](../../infra/cloudflare/tls.tf)): SSL mode **Full (strict)**, every request
redirected to HTTPS, minimum TLS 1.2 (same floor as Traefik's `TLSOption`), TLS 1.3, HSTS (6 months,
subdomains included, **no preload**: a one-way door), DNSSEC, WebSockets on. cert-manager + HTTP-01 is
not needed on this path: there is no inbound port, and HTTP-01 could not solve it anyway.

### WAF (sized for the Free plan)
Free plan limits: 5 custom rules, **1** rate limiting rule (counts `ip.src` only; the expression may use
the path and verified-bot fields, not the host), no regex. Free already includes DDoS protection and
Universal SSL. Host-based rate limits and the OWASP Core Ruleset are paid features. **Not verified:** the
shortest window allowed on Free is assumed to be 10 s; if `apply` rejects it, raise `period` and
`mitigation_timeout` together.

| # | Rule ([waf.tf](../../infra/cloudflare/waf.tf)) | Action |
|---|---|---|
| 1 | Path probes: `/.env`, `/.git`, `/wp-admin`, `/wp-login`, `/xmlrpc.php`, `/phpmyadmin`, `/cgi-bin`, `/actuator`… | block |
| 2 | Methods other than GET/HEAD/POST/PUT/PATCH/DELETE/OPTIONS | block |
| 3 | Known scanner user agents (sqlmap, nikto, nmap, nuclei…) | block |
| 4 | Any path on the API host other than `api_allowed_paths` | block |
| — | Rate limit: 100 requests per 10 s per client IP → 10 s block | block |
| — | `www` → apex | redirect |

Rule 4's cost: a new REST path on the API must also be added to `api_allowed_paths`, or the edge
answers 403.

**Bot Fight Mode is deliberately OFF.** It runs outside the rule engine (no Skip rule bypasses it) and
Cloudflare warns it "may challenge API or mobile app traffic"; the symptom of a false positive would be
a mobile client that never connects.

### As code
The Cloudflare side is [infra/cloudflare/](../../infra/cloudflare/) (Terraform, `cloudflare/cloudflare ~> 5`,
local `terraform.tfstate`, gitignored; a note on moving to HCP in `versions.tf`). Credentials live in the
Keychain ([keychain-env.sh](../../infra/cloudflare/keychain-env.sh)); `apply` is manual
(`make cloudflare`); CI only runs `fmt`/`validate` — the same boundary as `infra/proxmox` (ADR-0001).

## Considered and not chosen
- **One tunnel, four hosts.** Fewer pods (~32 MiB), but no dev/prod isolation or separate rotation.
- **Tunnel → Traefik.** Traefik's rate limit with `CF-Connecting-IP` would work (ADR-0022). The Free
  plan's single rule already runs at the edge; not chosen to avoid an extra hop and the WebSocket vs
  `buffering` middleware risk.
- **Keeping dev on Cloudflare behind Access.** Rejected: even behind Access there would be a public
  entry point; on the VPN there is none.
- **Origin CA certificate + Traefik.** No public origin, so no gain.

## Rollout order (live)
1. **Cloudflare API token:** dash.cloudflare.com → My Profile → API Tokens → Create Custom Token. The
   permissions are listed at the top of [providers.tf](../../infra/cloudflare/providers.tf). Scope: this
   account and your zone only.
2. **Keychain** (each one prompts, nothing echoed):
   `security add-generic-password -a "$USER" -s platform-lab/cloudflare-api-token -w` — the same for
   `cloudflare-account-id` and `cloudflare-zone-id` (both in the right column of the domain's Overview page).
3. **State:** local `infra/cloudflare/terraform.tfstate`. It holds the tunnel secrets in plain text:
   never `git add -f` it; back it up.
4. `make cloudflare-plan` → read it → `make cloudflare`.
5. **DNSSEC:** automatic if the domain is on Cloudflare Registrar; otherwise add the `dnssec_ds` output as
   a DS record at your registrar.
6. `make cloudflare-tunnel-secret` (needs cluster access: Tailscale on).
7. Push to `dev`, then open a `dev` → `main` PR. Until prod pods exist the public address returns 502;
   that is expected.
8. **Verify:**
   ```bash
   curl -sI https://example.com | head -3                                   # 200, server: cloudflare
   curl -s -o /dev/null -w '%{http_code}\n' https://example.com/.env        # 403 (rule 1)
   curl -s -o /dev/null -w '%{http_code}\n' https://api.example.com/x       # 403 (rule 4)
   curl -s -o /dev/null -w '%{http_code}\n' https://api.example.com/healthz # 200
   kubectl -n public-tunnel get pod                                         # 1/1 Running
   dig +short dev.example.com              # 10.10.1.200 (private; not routable from the internet)
   ```
   dev: with the VPN **on**, `curl -sI https://dev.example.com` → 200; with the VPN **off** the same
   command must time out.
9. **dev certificate (DNS-01), independent of prod:** create a second, narrow Cloudflare token (*Zone →
   DNS → Edit* on your zone only),
   `security add-generic-password -a "$USER" -s platform-lab/cloudflare-dns01-token -w`, then
   `make cloudflare-dns01-secret`. The Let's Encrypt account email is set in
   `platform/ingress/cluster-issuer.yaml` (`make init EMAIL=...`).

## Consequences
- Addresses do not change; a pod restart does not affect clients (they reconnect).
- dev/test on mobile data only works with Tailscale on the phone. A deliberate cost.
- Cloudflare closes idle WebSockets after 100 s; send a ping more often than that.
- The Free plan rate limit is **zone-wide, path-based**: many phones behind a carrier's CGNAT may share
  one IP and hit the threshold (default 100 per 10 s). Symptom: 429. Tune `rate_limit_requests`.
- Cost: 0 besides the domain (Free plan). Pro adds the OWASP Core Ruleset, host-based rate limits and
  Super Bot Fight Mode.
- The tunnel token is in the Terraform state (a local file, plain text). To rotate: `terraform taint` the
  tunnel resource, `make cloudflare`, `make cloudflare-tunnel-secret`, restart the pod.

## Rollback
For the Cloudflare side: `cd infra/cloudflare && terraform destroy` (removes DNS records, tunnels and
rules; the zone stays). Zone settings (`cloudflare_zone_setting`) cannot be deleted by Terraform; they
stay as they are and are changed back in the dashboard.
