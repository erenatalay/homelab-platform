# ADR-0022 — Two prod web replicas; outside traffic goes through the load balancer (Traefik)

**Status:** accepted. The public entry later became a named Cloudflare tunnel
([ADR-0028](0028-public-domain-cloudflare-tunnel.md)); the Traefik path (`ingress.public`) stays in the chart.

## Context
In prod every service had one replica and a Cloudflare tunnel connected straight to the `web`
Service: kube-vip + Traefik (`10.10.1.200`) were installed but carried no traffic, and no rate limit
was applied anywhere.

## Decision
- **prod `web`: 2 replicas**, `maxUnavailable: 0 / maxSurge: 1` (the old pod does not stop before the
  new one is ready), `PodDisruptionBudget` on. Restarts and upgrades cause no outage.
- **A stateful backend stays at 1 replica** until its state lives in a database
  ([ADR-0023](0023-postgres-and-prisma.md)): two writers to one state file overwrite each other.
- **A second Ingress in the chart** (`ingress.public`, `templates/ingress-public.yaml`): class
  `traefik`, a body size limit (30 MiB) and a per-client rate limit (20 req/s, 5× burst, 20 concurrent).
  The tailnet Ingress stays as it is.
- **The rate limit key is `CF-Connecting-IP`.** Behind a tunnel every request comes from the
  cloudflared pod; counting by source address would make everyone one client and cut the site off in
  the first busy minute. Cloudflare writes this header with the visitor's real address and overwrites
  any value the client sends.
- **The tunnel connects to `https://traefik.kube-system:443`** (`--no-tls-verify`: in-cluster,
  Traefik's default certificate). 443, not 80, because Traefik redirects HTTP to HTTPS. The tunnel
  namespace is not in the app's NetworkPolicy list, so the tunnel cannot reach the Service directly and
  skip the limits.

## Consequences
- Extra memory ~60 MB (the second web pod).
- Two replicas on the same node do not protect against a node failure; that needs a second machine
  (ADR-0029).
- The tailnet address does not go through Traefik, so the limits do not apply there.
