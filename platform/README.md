# platform/ — the components in the cluster

Everything the cluster needs before apps can run. ArgoCD installs all of it (`argocd/apps/*.yaml`,
app-of-apps: `argocd/root-app.yaml`).

The install order comes from each app's `sync-wave`; every component depends on the ones before it.

| Wave | App → directory | What it does | Why in this order |
|---|---|---|---|
| -23 | `csi-driver` | Proxmox CSI | Before anything that opens a PVC |
| -22 | `storage` → [storage/](storage/) | StorageClasses (HDD default, SSD) | A class is useless without the driver |
| -21 | `dns` → [dns/](dns/) | CoreDNS plugin + VPC DNS (`lab.internal`) | Components find their dependencies by name |
| -20 | `autoscaling` → [autoscaling/](autoscaling/) | PriorityClasses (prod / nonprod) | Namespace quotas and pods refer to them by name |
| -19 | `rbac` → [rbac/](rbac/) | Cluster-wide roles (on-call, admin) | Project bindings live in the tenant chart |
| -17 | `policies` → [policy/](policy/) | Admission policies (ValidatingAdmissionPolicy) | Before the apps; inside the API server |
| -16 | `external-secrets`, `image-verification`, `cluster-autoscaler` | ESO operator, sigstore policy-controller, the optional node autoscaler (ADR-0029) | Their CRDs and webhook before the rest |
| -15 | `secret-store` → [secrets/](secrets/), `image-policies` → [image-policies/](image-policies/) | The `secrets` namespace + ClusterSecretStore `vault`; the signature policy | The operators must be up |
| -12 | `cert-issuers` → [ingress/](ingress/) | Traefik settings (HelmChartConfig) + ClusterIssuers | k3s installs Traefik, clusterctl installs cert-manager |
| -10 | `cnpg-operator`, `monitoring`, `headlamp` | CloudNativePG, the VictoriaMetrics/VictoriaLogs stack, the Headlamp UI | Their CRDs first |
| -9 | `monitoring-rules` → [monitoring/](monitoring/) | SLO + audit alerts, dashboards | Needs the monitoring CRDs |
| -4 | `tailscale` | Tailscale operator | The OAuth client is written by `make platform` |
| -2 | `tailnet-services` → [tailscale/](tailscale/) | Tailnet addresses for ArgoCD/Grafana/Headlamp | Needs the operator's IngressClass |
| -1 | `egress-policies` → [egress/](egress/) | Egress allowlists in the platform namespaces (staged) | The target namespaces must exist |
| 0 | `logging` → [logging/](logging/) | Audit log → VictoriaLogs | — |
| 0 | `public-tunnel` → [public-tunnel/](public-tunnel/) | Optional public entry: a prod-only named Cloudflare tunnel for your domain (dev/test VPN-only, ADR-0028) | — |
| 0 | `tenants` | **Projects** — `projects/*` (tenant chart) | Everything must be ready |

PR previews come with the project: for every project with `previews.enabled: true` the tenant chart
generates an ApplicationSet (`k8s/tenant/templates/previews.yaml`).

## Projects are not here

The `platform/` layer **knows nothing about projects**. Projects live under `projects/<name>/` and the
tenant chart (`k8s/tenant`) opens them in the cluster: namespaces, quota, RBAC, ArgoCD Applications,
database, PR previews.

Adding a new project or service touches no file in this directory: admission policies match namespace
LABELS, not names; RBAC has only cluster-wide roles; SLO alerts look at the namespace pattern
(`<project>-dev|test|prod`). Details: [projects/README.md](../projects/README.md).

## Scaling: pod count in the HPA, node count one

| Layer | How | Where |
|---|---|---|
| Pod count | HPA (CPU), if turned on in the env file | `k8s/chart/templates/hpa.yaml` |
| Node count | **one node**, 8 GB ([ADR-0015](../docs/adr/0015-single-node.md)); optionally a prod worker pool with autoscaler ([ADR-0029](../docs/adr/0029-prod-worker-pool.md)) | `infra/capi/cluster.yaml`, `infra/capi/workers.yaml` |

```
load grows → HPA adds pods → no room on the node → pod Pending
          → prod: ProdPodsUnschedulable fires after 5 min
          → you: stop nonprod, give the VM more memory in Proxmox, or add workers
```

**When there is no room, prod wins.** Its pods run at `platform-prod` (1000) priority; nonprod runs at
`platform-nonprod` (−100): on a full node prod evicts nonprod pods. ResourceQuota stops pods with another
class in a nonprod namespace and PodNodeSelector stops them from moving to another node — both come from
the tenant chart, independent of the app's values file. Details:
[autoscaling/priorityclasses.yaml](autoscaling/priorityclasses.yaml).

Alerts: `ProdPodsUnschedulable`, `NonprodCapacityFull` (info), `NodeMemoryLow`, `DiskIoPressure`.

## Applied by hand — and why

GitOps claims "everything from Git", but there are a few exceptions, all for the same reason: **the
mechanism that would install them does not exist yet.** `make platform` (`infra/capi/platform.sh`)
applies all of them; run it again if you change them.

| What | Why by hand |
|---|---|
| ArgoCD itself (`argocd/install`) | There is no ArgoCD to install it |
| `argocd/projects.yaml` | ArgoCD does not accept an Application without its project |
| `argocd/root-app.yaml` | The app that installs everything else |
| Repo / PR read identity (GitHub App), Proxmox CSI identity, Tailscale OAuth | Secrets; they cannot go into Git and ESO is not installed yet to distribute them |

The other secrets you provide (GHCR token, database passwords) are written to the `secrets` namespace
after ESO is up: `make secrets`.
