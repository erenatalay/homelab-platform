# Docs

Each document answers one question. The question is written here so you do not have to guess from file
names.

## Where to start

| Situation | Read |
|---|---|
| Installing it on your own server | [getting-started.md](getting-started.md) — step by step, from bare metal to a running app |
| First look at the repo | [Root README](../README.md) → [how it works](how-it-works.md) |
| Understanding one mechanism | [how-it-works.md](how-it-works.md) — follows four threads end to end |
| An alert paged you | [runbooks/](#runbooks) — the alert's `runbook_url` points at the right file |
| "Why is it built this way" | [adr/](#decisions-adr) |
| How security is designed | [security.md](security.md) |

## Decisions (ADR)

Architecture decisions, **with their rationale and the counter-argument**. If an ADR's
"Counter-argument" is empty, the decision was not thought through. Gaps in the numbering are decisions
that were superseded and removed, or that were specific to the original product.

| # | Decision |
|---|---|
| [0001](adr/0001-gitops-argocd.md) | Deploy with GitOps; CI never touches the cluster |
| [0002](adr/0002-no-cpu-limits.md) | CPU requests, no CPU limits |
| [0003](adr/0003-logs-via-stdout.md) | Logs to stdout, not files |
| [0005](adr/0005-secret-external-secrets.md) | Secrets in a vault (ESO), only the address in Git (vault: 0019) |
| [0010](adr/0010-audit-log.md) | Audit log on, alerts from log queries (VictoriaLogs since 0014) |
| [0012](adr/0012-cloudstack-to-proxmox.md) | Proxmox instead of CloudStack (kubeadm later became k3s, 0014) |
| [0013](adr/0013-node-scaling-cluster-api.md) | Node scaling: Cluster API + cluster-autoscaler |
| [0014](adr/0014-k3s-and-minimal-idle-ram.md) | k3s and minimum idle RAM: light components instead of heavy ones |
| [0015](adr/0015-single-node.md) | Single node (8 GB), etcd on the SSD, limits by measurement |
| [0016](adr/0016-storage-tiers.md) | Storage tiers: HDD for everything, an SSD budget for prod |
| [0018](adr/0018-test-and-prod-back.md) | Environments: dev → test → prod, manual promotion (later 0027) |
| [0019](adr/0019-security-hardening.md) | Security: ESO secrets, signature verification in the cluster, Trivy gate, HCP state, node firewall |
| [0020](adr/0020-all-pvcs-on-hdd.md) | Every PVC on the HDD; the SSD is only for the node's own disk |
| [0021](adr/0021-feature-previews-back.md) | Feature previews: an address per PR number (opt-in label) |
| [0022](adr/0022-prod-two-replicas-and-traefik.md) | Two prod web replicas; outside traffic through Traefik |
| [0023](adr/0023-postgres-and-prisma.md) | A PostgreSQL per environment (CloudNativePG), Prisma migrations |
| [0024](adr/0024-network-standards.md) | Network standards: address plan as code, in-VPC DNS `lab.internal`, staged egress allowlists, flow logs, protected `main` |
| [0025](adr/0025-cilium-and-flow-logs.md) | Cilium instead of flannel + pod-level flow logs with Hubble |
| [0027](adr/0027-branch-per-environment.md) | One environment per branch: `dev` → dev, `main` → prod |
| [0028](adr/0028-public-domain-cloudflare-tunnel.md) | Your domain: only prod on the internet (named Cloudflare tunnel, Universal SSL, Free-plan WAF); dev/test VPN-only |
| [0029](adr/0029-prod-worker-pool.md) | A separate prod worker pool (2..3 nodes) with cluster-autoscaler (optional) |

## Runbooks

Response steps per alert. Each is written to be followed **in order**; skipping steps makes the
diagnosis longer.

| Runbook | When |
|---|---|
| [site-unreachable](runbooks/site-unreachable.md) | The site is unreachable from outside |
| [latency-high](runbooks/latency-high.md) | p99 latency above the SLO |
| [error-budget-burn](runbooks/error-budget-burn.md) | The error budget burns fast |
| [crashloop](runbooks/crashloop.md) | A pod keeps restarting |
| [node-drain](runbooks/node-drain.md) | Planned node maintenance |
| [audit-alert](runbooks/audit-alert.md) | exec / secret read / RBAC change / 403 spike |
| [prod-nodes](runbooks/prod-nodes.md) | Bringing up the prod worker pool (ADR-0029) |
| [cni-migration](runbooks/cni-migration.md) | Moving an existing flannel cluster to Cilium in place |

## Measurement and targets

| Document | Content |
|---|---|
| [slo.md](slo.md) | Targets, error budget and burn-rate math |
| [capacity.md](capacity.md) | **Measured** capacity: where the ceiling is, what breaks |

## Incidents

Postmortems go under `docs/postmortems/`, blameless and **with numbers**: not "it got slow" but "p95
went from 154 ms to 570 ms".

## Overview

| Document | Content |
|---|---|
| [getting-started.md](getting-started.md) | **Install guide** for your own home server |
| [how-it-works.md](how-it-works.md) | **The architecture reference.** Layers, four threads (request/deploy/log/metric), mental models for Terraform·Kubernetes·ArgoCD |
| [security.md](security.md) | Threat model, port inventory, accepted gaps |
