# Capacity — measured, not guessed

Every number here was **measured** on the reference cluster (`kubectl top`, node-exporter). Limits and
node sizes change by measurement, never by guess. Your hardware will differ: measure yours with the
commands at the end before you resize anything.

---

## Idle memory budget (ADR-0014)

Capacity is not only a ceiling but also a **floor**: how much RAM does the cluster hold while nobody uses
it? On a 12 GB host Proxmox keeps ~3 GB (~2.0 GB with Ceph/HA/SPICE off, ~2.4 GB with only Ceph off). The
rest goes to one VM ([ADR-0015](adr/0015-single-node.md)).

| VM | Left for the host | Note |
|---|---|---|
| 7 GB | ~1.6 GB | Safe without touching anything |
| **8 GB** | ~1.45 GB | **Ceph must be off** |
| 8.5 GB | ~1.35 GB | Ceph + HA + SPICE off; the practical ceiling |

Leave the host ≥ 1.3 GB: Proxmox' memory fluctuates; when it runs out the kernel kills the VM or the VM's
pages go to swap.

**Measured (kubeadm, lean profile, every module off):** control plane node 2967 Mi / 3203 Mi allocatable
(92 %). `kube-apiserver` alone 1249 Mi.

**Measured (k3s, 4 GB VM, ADR-0015)** — next to the ADR-0014 estimate:

| Layer | Estimate | **Measured** |
|---|---|---|
| `k3s-server` (API, etcd, kubelet, controllers, kube-proxy) | 0.9 GB | **1.14 GB** (live heap 703 MiB) |
| containerd + a shim per container (46 × ~6 MB) | (not counted) | **~0.39 GB** |
| Kernel (slab, page tables) | (not counted) | ~0.23 GB |
| CAPI + CAPMOX + IPAM + cert-manager | 0.3 GB | ~0.23 GB |
| ArgoCD (no dex/notifications) | 0.2 GB | **~0.31 GB** (controller 205–310 Mi) |
| CSI, Traefik, kube-vip, CoreDNS, metrics-server | 0.2 GB | ~0.2 GB |
| VictoriaMetrics + VictoriaLogs + vmalert + exporters | 0.35 GB | **≥ 0.59 GB** |
| **Platform total** | **≤ 1.8 GB** | **~3.1 GB** (with monitoring; ~2.5 GB without) |

So the platform came out ~1.3 GB above the estimate. On a 4 GB VM `available` dropped to 0.85–1.4 GB;
on 8 GB the total (~3.5 GB with a few small apps) is about half full.

## Storage (ADR-0016, ADR-0020)

| Tier | Disk | Size | Use |
|---|---|---|---|
| SSD `local-lvm` (thin) | SSD | 49.3 GB | the VM disk (etcd) |
| HDD `hdd-storage` (thin) | HDD | 931 GB | every PVC |

The SSD pool is shared with etcd's disk; **keep it below 60 %**. A `qm move-disk` once physically wrote
40 GB and pushed the pool to 79.7 %; `fstrim -av` inside the VM brought it back to 27 %.

## Measure

```bash
kubectl top node
kubectl top pods -A --sort-by=memory | head -25
ssh root@10.10.1.10 'cat /proc/pressure/io; free -m'     # IO pressure (full avg300 < 5) and memory
kubectl get --raw /metrics | grep -E '^(process_resident_memory_bytes|go_memstats_heap_alloc_bytes)'
ssh root@<proxmox> 'free -g; lvs pve/data'               # host memory and the SSD thin pool
```
