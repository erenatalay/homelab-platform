# infra/cloudflare — the Cloudflare side of your domain (optional)

Skip this directory if everything stays on the tailnet. Use it when prod should be reachable from the
internet at `example.com` without opening a single port at home.

Terraform manages everything about the domain on Cloudflare as code: **a named tunnel for prod**, the DNS
records that point at it, SSL/TLS settings (Full strict, TLS ≥ 1.2, HSTS, DNSSEC) and WAF rules. Why it
is built this way, what each rule blocks and the Free plan's limits:
[ADR-0028](../../docs/adr/0028-public-domain-cloudflare-tunnel.md).

```
Phone / browser ──► Cloudflare edge (Universal SSL, WAF, rate limit)
                        │  tunnel (outbound, QUIC)
                        ▼
           cloudflared pod (platform/public-tunnel, in the k3s VM on Proxmox)
                        │  in-cluster HTTP
                        ▼
           hello:80   (example-prod)
```

| Host | Goes to |
|---|---|
| `example.com`, `www` (→ apex) | prod site (the example points it at `hello`) |
| `api.example.com` | prod API (the same service in the example; your backend in a real project) |

Change the targets in [tunnel.tf](tunnel.tf) (`local.environments`) and the domain with
`make init DOMAIN=...`.

**dev/test are not on the tunnel, on purpose:** `dev.example.com` and `api-dev.example.com` are
unproxied (DNS-only) records that point at the private Traefik address (`10.10.1.200`), reachable only
over the VPN ([dns-private.tf](dns-private.tf)). The `check` in `tunnel.tf` warns if an environment
other than `prod` is added to the tunnel.

## Usage

```bash
# Once: put the credentials into the Keychain (the commands are at the top of keychain-env.sh).
# State is a local file.
make cloudflare-plan              # what would change? (the plan is saved to cloudflare.tfplan)
make cloudflare                   # apply exactly that plan
make cloudflare-tunnel-secret     # write the tunnel tokens into the cluster (never into Git or chat)
```

The full first-time order and the verification commands are in ADR-0028, section "Rollout order".

A change made in the dashboard is overwritten by the next `apply`: edit the rules only here. Local
validation (without contacting Cloudflare): `terraform init -backend=false && terraform validate`.
