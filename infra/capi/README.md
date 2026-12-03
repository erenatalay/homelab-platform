# infra/capi — cluster and node lifecycle

The VMs are created by **Cluster API**, not Terraform. Terraform only sets up the Proxmox side (network,
firewall, CAPMOX's restricted identity — `infra/proxmox/`).

| File | What |
|---|---|
| `cluster.yaml` | The whole cluster: one k3s control plane (`KThreesControlPlane`, 8 GB, SSD), kube-vip, Cilium |
| `workers.yaml` | Optional prod worker pool + autoscaler bounds ([ADR-0029](../../docs/adr/0029-prod-worker-pool.md)) |
| `audit-policy.yaml` | The API server audit policy (ADR-0010) |
| `bootstrap.sh` | Install from scratch: kind → cluster → `clusterctl move` → kind deleted |
| `build-template.sh` | Ubuntu cloud image + k3s (air-gapped) → VM template 9001 |
| `platform.sh` | ArgoCD + the hand-applied pieces + secrets (`make platform`) |
| `clusterctl.yaml` | Download URLs of the k3s providers |
| `schemas/` | k3s CRD schemas for `make capi-check` |
| `versions.env` | The k3s version — the template and the cluster read it from here |

```
               ┌──────────── Proxmox (pve) ─────────────┐
kubectl ──────►│ lab-control-plane  8 GB  SSD (local-lvm) │ nonprod=true
 (tailnet)     └──────────────────────────────────────────┘
   One node; it has no taint, so the platform and every environment run on it.
   CAPI + CAPMOX live there too (the VM's lifecycle). Why one node: ADR-0015.
   Optional: `make workers` adds a prod pool (2..3 × 4 GB, nonprod=false).
```

> **Why one node.** On a 12 GB host Proxmox takes ~3 GB. Splitting the rest into 4 + 2 + 2 GB left the
> control plane (platform ~2.5 GB) cramped and each worker added ~0.3 GB of overhead. One 8 GB VM gives
> more usable room than the three together. Measurements: [ADR-0015](../../docs/adr/0015-single-node.md).
>
> **Size the VM to your host** (`memoryMiB` in `cluster.yaml`): leave the host ≥ 1.4 GB, or the kernel
> kills the VM. Measure first: [docs/capacity.md](../../docs/capacity.md).
>
> **The VM disk always goes on an SSD** (`storage: local-lvm`): etcd fsyncs on every write; on an HDD the
> cluster fell into an IO-wait storm.

## Prerequisites (once)

Proxmox installed, the host on the tailnet as a subnet router, an API token for Terraform and `make
proxmox` applied — all in [infra/proxmox/README.md](../proxmox/README.md#prerequisites--what-terraform-does-not-do)
and step by step in [docs/getting-started.md](../../docs/getting-started.md). On your machine: Tailscale
on (the `10.10.1.0/24` route accepted) and Docker Desktop, OrbStack or Colima running (only while
`make cluster` runs; the kind cluster is deleted at the end).

## When capacity runs out

```
load ↑ → HPA adds pods → no room on the node → pod Pending
       → after 5 min `ProdPodsUnschedulable` fires (for prod)
       → you: put nonprod to sleep, give the VM more memory, or add workers
```

Without workers there is no automatic node creation. When there is no room, **prod wins**:

| | prod | dev / test / PR previews |
|---|---|---|
| PriorityClass | `platform-prod` (1000) | `platform-nonprod` (−100) |
| No room | evicts nonprod pods | stays Pending (`NonprodCapacityFull`, info) |

These rules do not depend on the app's values file. The tenant chart writes them into the namespace from
the environment's `tier` (`k8s/tenant/templates/namespaces.yaml`): ResourceQuota rejects a pod with
another priority class in a nonprod namespace, and the API server forces the node selector.

## Install — three commands

Order: `make proxmox` (network, firewall, identities) → template → cluster → platform.

```bash
make up
```

`make up` runs `make template`, `make cluster` and `make nodes` in order; no manual exports or tokens:

| Step | What it does | Time |
|---|---|---|
| `make template` | On the Proxmox host: downloads the Ubuntu 24.04 cloud image and k3s (`versions.env`, sha256-checked), bakes qemu-guest-agent + k3s into the image with `virt-customize`, produces template **VM 9001**. Skipped if the template exists | ~3 min |
| `make cluster` | kind → the real cluster on Proxmox → `clusterctl move` → kind deleted. Downloads the `clusterctl` that matches the CAPI version; takes the CAPMOX token from Terraform's output and the SSH key from `~/.ssh` | 10–15 min |
| `make nodes` | `kubectl get nodes -o wide` | instant |

The k3s version lives in one place: [versions.env](versions.env).

Then the platform layer and the apps:

```bash
make platform GITHUB_APP_ID=<id> GITHUB_APP_INSTALLATION_ID=<number> GITHUB_APP_KEY=~/Downloads/<key>.pem
```

So that ArgoCD can read your repo (and private PRs), it uses a GitHub App (Contents + Pull requests:
Read-only, installed only on this repo). The script installs ArgoCD, writes the repo access and the
Proxmox CSI identity (from Terraform's output) as secrets, applies `projects.yaml` and `root-app.yaml`,
and generates the app secrets once ArgoCD has created the namespaces. **ArgoCD reads only what is on
GitHub:** commit and push your changes (`main` and `dev`) before running it. You can also put the three
`GITHUB_APP_*` values into a gitignored `.env` at the repo root.

The priority classes come through ArgoCD (`platform/autoscaling/`).

## Verify

```bash
kubectl -n cluster-lab get cluster,machines
kubectl top node
```

Memory and disk health (the criteria in ADR-0015):

```bash
ssh root@10.10.1.10 'cat /proc/pressure/io; free -m'     # IO: full avg300 < 5, available > 3000 MB
kubectl get pods -A | grep -vE 'Running|Completed'        # any OOMKilled / CrashLoop
```

Under load: `kubectl top pods -A --sort-by=memory`. If a nonprod pod stays Pending that may be expected;
check its priority (it should be −100):

```bash
kubectl -n example-dev get pods -o custom-columns=NAME:.metadata.name,PRIORITY:.spec.priority,STATUS:.status.phase
```

## Common problems

| Symptom | Cause | Look at |
|---|---|---|
| Machine stuck in `Provisioning` | Clone/boot failed | `kubectl -n capmox-system logs deploy/capmox-controller-manager` |
| VM booted, no node appears | k3s install | in the VM: `/var/log/cloud-init-output.log`, `journalctl -u k3s` |
| k3s keeps restarting | etcd on a slow disk | `cat /proc/pressure/io`, `journalctl -u k3s \| grep -c "took too long"`, `qm config <vmid> \| grep scsi0` → must be `local-lvm` |
| Pods loop in `OOMKilled` | the limit is below measured use | `kubectl get pod -A -o wide`, `kubectl top pod`; rule: ADR-0015 |
| Node keeps the `uninitialized` taint | k3s' CCM is off | `cluster.yaml` → `disableCloudController: false` |
| `10.10.1.200` does not answer | kube-vip service VIP | `kubectl -n kube-system logs ds/kube-vip`, `kube-vip.io/loadbalancerIPs` on the Traefik Service |
| Pod Pending | No room on the node | `kubectl describe node` → Allocated resources, `kubectl describe pod` |

## Deleting the cluster

The cluster manages itself; deleting itself would also delete its own controllers. Move management back
to a temporary cluster first:

```bash
kind create cluster --name capi-bootstrap
```

Install the providers with **the same versions** as `bootstrap.sh` (the `PROXMOX_*` variables must be in
the environment):

```bash
~/.cache/platform-lab/bin/clusterctl-v1.12.11 --config infra/capi/clusterctl.yaml init --core cluster-api:v1.12.11 --bootstrap k3s:v0.4.0 --control-plane k3s:v0.4.0 --infrastructure proxmox:v0.9.1 --ipam in-cluster:v1.1.1
```

```bash
clusterctl move -n cluster-lab --kubeconfig ~/.kube/proxmox-lab.yaml --to-kubeconfig ~/.kube/config
```

```bash
kubectl --context kind-capi-bootstrap -n cluster-lab delete cluster lab
```

Then `make destroy` — Proxmox refuses to delete the pool if VMs are left in the `capi` pool.

### Shortcut: nothing worth keeping inside

The path above lets CAPI delete the VMs properly. If the cluster is going to be rebuilt anyway, deleting
the VMs directly in Proxmox is enough. The management data lives in the cluster itself, so it goes with
it:

```bash
ssh root@pve 'for id in $(pvesh get /pools/capi --output-format json | jq -r ".members[] | select(.type==\"qemu\") | .vmid"); do qm stop $id; qm destroy $id --purge; done'
```

Then `ssh root@pve qm destroy 9001 --purge` (the old template) → `make up`.
