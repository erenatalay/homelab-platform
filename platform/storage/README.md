# Persistent storage — Proxmox CSI

The `csi.proxmox.sinextra.dev` driver turns PVCs into Proxmox disks and attaches them to the VM the pod
is scheduled on.

## Why it is needed

k3s' own `local-path` class is off (`cluster.yaml` → `disableComponents`), so the cluster comes **with
no StorageClass**. Everything that opens a PVC would stay Pending: the CNPG database, VictoriaMetrics,
VictoriaLogs.

The alternative was `local-path-provisioner`: it opens the disk on the node's local file system. Simple,
but it nails the disk to the node — if the node dies the data goes with it and the pod cannot move to
another node. On a single-node lab the difference is small; the day a second node joins, running
PostgreSQL with replicas stops making sense.

With Proxmox CSI the disk is a separate resource at the hypervisor level: it survives the VM and can be
attached to another VM.

## Install order

1. Terraform creates CSI's Proxmox identity (below).
2. `make platform` writes the CSI secret (`csi-secret.example.yaml` shows its shape).
3. ArgoCD installs the driver (sync-wave -23).
4. This directory is applied and two classes appear: `proxmox-disk` (HDD) and `proxmox-ssd` (-22).

## Two tiers: HDD and SSD ([ADR-0016](../../docs/adr/0016-storage-tiers.md))

| Class | Disk | Who | Default |
|---|---|---|---|
| `proxmox-disk` | HDD (`hdd-storage`) | dev, test, previews, monitoring | **yes** |
| `proxmox-ssd` | SSD (`local-lvm` thin pool) | prod only, within a budget | no |

Rename the storage IDs (`hdd-storage`, `local-lvm`) in `classes/` if your Proxmox datastores are named
differently (`pvesm status`). With a single disk, point both classes at the same datastore.

The SSD pool is **small and shared with the control plane's disk (etcd)**: at 100 % the whole cluster
gets I/O errors. So three things limit entry to the SSD:
1. It is not the default; a PVC has to ask for it by name.
2. Every namespace has a class-specific `ResourceQuota`: nonprod **0**, prod
   `tenant.yaml` → `quota.ssdStorage`.
3. `make lint` (`check-storage.sh`) rejects every PVC that exceeds the budget or puts nonprod on the
   SSD. **The "if it does not fit on the SSD, use the HDD" decision is made here**: Kubernetes has no
   automatic fallback between classes; a PVC on a full SSD stays `Pending`.

The pool's real usage is not visible from inside the cluster; check it on Proxmox (`data` should stay
< 60 %):
```bash
ssh root@pve 'lvs -o lv_name,lv_size,data_percent pve'
```
If it grows, give unused blocks back from inside the VM (the disk has `discard=on`; Ubuntu does it
weekly anyway):
```bash
ssh root@10.10.1.10 'fstrim -av'
```

Adding a new class (a third tier): one file under `classes/`, one line in `kustomization.yaml`.

### Token

The user (`kubernetes-csi@pve`), role (`CSI`) and token are in
[infra/proxmox/csi.tf](../../infra/proxmox/csi.tf); `make plan && make proxmox` creates them.

A separate identity because this token lives inside the cluster. Its role only allows disk operations; it
**cannot** create or delete VMs, or touch users and the network. Putting Terraform's admin token here
would hand the hypervisor to a compromised pod.

## Verification

```bash
kubectl get storageclass            # proxmox-disk (default)
kubectl get csidrivers              # csi.proxmox.sinextra.dev
kubectl -n csi-proxmox get pods
```

If a PVC stays Pending, look at its events first — the error is almost always there:

```bash
kubectl describe pvc <name> | tail -20
```

The two common causes: the token lacks a permission, or `parameters.storage` does not match the
datastore name in Proxmox (`pvesm status`).

## Known limit

Proxmox CSI needs to know which Proxmox host a node is on, so it REQUIRES the node labels
`topology.kubernetes.io/region` (= `lab`, the region in the CSI secret) and
`topology.kubernetes.io/zone` (= the Proxmox node name, `pve`); without them the node plugin crashes with
`Failed to get region or zone`. `infra/capi/cluster.yaml` sets them through kubelet `node-labels`; for a
node installed by hand: `kubectl label node <name> topology.kubernetes.io/region=lab topology.kubernetes.io/zone=pve`.
