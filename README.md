# homelab-platform

**A production-style Kubernetes platform for one home server — from bare metal to GitOps.**

One physical machine runs Proxmox VE. On top of it: a k3s cluster created by Cluster API, the
infrastructure in Terraform, every deployment through ArgoCD, signed and scanned images, per-environment
databases, metrics, logs and alerts. A tiny example service (`hello`) shows the whole path from
`git push` to a running pod.

Nothing is opened on your router: you manage everything over Tailscale, and if you want prod on the
internet, a Cloudflare tunnel connects outwards.

> **New here? Start with [docs/getting-started.md](docs/getting-started.md)** — a step-by-step guide from
> an empty computer to `https://hello-dev.<your-tailnet>.ts.net`.

---

## What you get

| | |
|---|---|
| Hypervisor | Proxmox VE, managed with Terraform: an SDN "VPC", firewall security groups, scoped API identities |
| Kubernetes | k3s 1.35, created by Cluster API (CAPMOX) from an air-gapped VM template; Cilium networking |
| Delivery | GitHub Actions → signed image in GHCR → Git → ArgoCD. CI never touches the cluster |
| Environments | One Git branch per environment: `dev` → `<project>-dev`, `main` → `<project>-prod` |
| Projects | Two reusable Helm charts; a project is one `tenant.yaml`, a service a few lines |
| Supply chain | cosign keyless signing, deploy by digest, Trivy gate, admission policies, signature verification in the cluster |
| Secrets | External Secrets; nothing secret in Git; app keys generated in-cluster |
| Data | PostgreSQL per environment with CloudNativePG (optional) |
| Observability | VictoriaMetrics, VictoriaLogs, Alertmanager, Grafana, Headlamp; SLO burn-rate and audit-log alerts |
| Access | Tailscale for everything internal; optional Cloudflare tunnel + WAF for prod |
| Decisions | Architecture Decision Records for every choice, a runbook for every alert |

**Minimum hardware:** an x86_64 machine with 12 GB RAM and an SSD (16 GB+ is comfortable). Details in
[getting-started.md](docs/getting-started.md#0-what-you-need).

---

## Architecture

```mermaid
flowchart TB
    dev["git push (dev / main)"] --> gh["GitHub Actions<br/>test · Trivy · SBOM · build · cosign"]
    gh -->|signed image| reg[("GHCR")]
    gh -->|tag + digest in env file| git[("Git — single source of truth")]
    git -->|watched by| argo["ArgoCD"]

    you["you (laptop / phone)"] -->|Tailscale| pve
    users["internet users (optional)"] -->|https| cf["Cloudflare<br/>WAF · rate limit · TLS"]

    subgraph host["Home server — Proxmox VE (Terraform)"]
      pve["Proxmox API · SDN · firewall<br/>Tailscale subnet router"]
      subgraph k8s["k3s cluster (Cluster API)"]
        argo --> apps
        cft["cloudflared (prod only)"] --> svc
        subgraph apps["example-dev / example-prod"]
          svc["hello"] -.-> db[("PostgreSQL<br/>CloudNativePG, optional")]
        end
        eso["External Secrets"] -.-> apps
        pol["admission policies +<br/>sigstore policy-controller"] -.->|verify| apps
        mon["VictoriaMetrics · VictoriaLogs<br/>Alertmanager · Grafana · Headlamp"]
        capi["Cluster API"] -.->|creates VMs| pve
      end
    end
    cf --> cft
```

How each piece works, following a request, a deploy, a log line and a metric end to end:
[docs/how-it-works.md](docs/how-it-works.md).

---

## Quick start

The full walk-through with checks after every step is [docs/getting-started.md](docs/getting-started.md).
The short version:

```bash
# 1. Proxmox installed, the host on your tailnet as a subnet router (getting-started §1–2)
# 2. Make the repo yours and push both branches
make init OWNER=<github-user> TAILNET=<tailnet>.ts.net EMAIL=<you@example.com>
# 3. Network, firewall, identities (credentials from your Keychain)
make plan && make proxmox
# 4. VM template + cluster
make up && make kubeconfig
# 5. ArgoCD + platform, then the secrets a person provides
make platform GITHUB_APP_ID=<id> GITHUB_APP_INSTALLATION_ID=<n> GITHUB_APP_KEY=<key>.pem
make secrets
# 6. Push to dev → https://hello-dev.<tailnet>.ts.net
```

---

## Repository layout

```
app/example/hello/   the example service: probes, JSON logs, clean shutdown — replace it with yours
projects/example/    the example project: environments, quotas, services (tenant.yaml + envs/)
k8s/chart/           generic chart for one service
k8s/tenant/          generic chart for one project
platform/            everything in the cluster, each folder an ArgoCD Application
infra/proxmox/       Terraform: SDN network, firewall, Tailscale, identities
infra/capi/          Cluster API: VM template, cluster, worker pool, bootstrap scripts
infra/cloudflare/    Terraform (optional): tunnel, DNS, TLS, WAF for your domain
docs/                getting started, how it works, security, SLOs, capacity
docs/adr/            architecture decision records
docs/runbooks/       what to do when an alert fires
.github/workflows/   CI: checks, build, sign, scan, release, PR previews, promote
```

Adding your own project touches no platform, chart or workflow file: copy `projects/example`, point
`path:` at your code, push. See [projects/README.md](projects/README.md).

---

## Everyday commands

| Command | What |
|---|---|
| `make help` | Every target with a one-line description |
| `make tools` | Which CLI tools are missing |
| `make dev` / `make test` | Run / test the example service locally |
| `make lint tenant-check policy-test` | Validate charts, tenants and policies before you push |
| `make network-check capi-check` | Address plan and cluster definition checks |
| `make render SVC=hello ENV=dev` | What the chart produces for one service |
| `make versions` | Which version runs in which project, service and environment |
| `make rbac-test PROJECT=example` | Are permissions really restricted |
| `make headlamp-token` / `make grafana` | Open the cluster UIs |
| `make monitoring STOP=1` | Put metrics/logs to sleep to free ~1 GB |

---

## Design decisions (a few of the ADRs)

| Decision | Why |
|---|---|
| Proxmox + Cluster API instead of a managed cloud | Learn the layers a cloud hides: VPC, firewall, VM lifecycle, node scaling |
| k3s instead of kubeadm | Measured idle RAM; k3s leaves room for the actual workloads ([ADR-0014](docs/adr/0014-k3s-and-minimal-idle-ram.md)) |
| etcd on SSD, volumes on HDD | etcd on a spinning disk caused an I/O-wait storm ([ADR-0015](docs/adr/0015-single-node.md)) |
| CPU requests, no CPU limits; memory limits always | CFS throttling hurts tail latency; memory is not compressible ([ADR-0002](docs/adr/0002-no-cpu-limits.md)) |
| Logs to stdout only | In-process buffers die with an OOMKill ([ADR-0003](docs/adr/0003-logs-via-stdout.md)) |
| One branch per environment | `dev` and `main` map directly to what runs; rollback is a revert ([ADR-0027](docs/adr/0027-branch-per-environment.md)) |
| Tailscale for admin, Cloudflare tunnel for the public | Zero open ports at home ([ADR-0028](docs/adr/0028-public-domain-cloudflare-tunnel.md)) |
| Everything pinned (charts and images by digest) | The same commit gives the same result next month |

All of them, with the counter-arguments: [docs/README.md](docs/README.md#decisions-adr).

---

## Known gaps (on purpose, written down)

- **One physical host**: losing the machine is an outage. The optional prod worker pool spreads pods
  across VMs, not across hardware.
- **No off-site backups by default**: CloudNativePG backups need S3-compatible storage outside the
  cluster (e.g. Cloudflare R2).
- **The secret vault lives inside the cluster** (a `secrets` namespace read by External Secrets).
- **The example service exports no metrics**: the RED/SLO rules exist but stay silent until your app
  exports `http_requests_total`.

The full threat model and accepted gaps: [docs/security.md](docs/security.md).

---

## Tech

Proxmox VE · Terraform · Cluster API (CAPMOX) · k3s · Cilium · Helm · ArgoCD · GitHub Actions ·
cosign / sigstore · Trivy · External Secrets · CloudNativePG · Traefik · Tailscale · Cloudflare Tunnel ·
VictoriaMetrics · VictoriaLogs · Alertmanager · Grafana · Headlamp

## License

[MIT](LICENSE)
