# ADR-0020 — Every PVC on the HDD; the SSD is reserved for the node's own disk

**Status:** accepted. Reverses the "prod on SSD" part of [ADR-0016](0016-storage-tiers.md); the
class and quota mechanism stay.

## Context
The SSD (120 GB) in the reference build is split like this: the Proxmox system ~36 GB, the thin
pool `local-lvm` ~53 GB, ~15 GB unallocated. The pool carries **the control plane VM's disk (etcd)
and the SSD PVCs together**; at 100 % the whole cluster gets I/O errors (ADR-0016 measured a
`move-disk` inflating the pool to 79.7 %). Prod had one SSD volume, a 5 Gi app data disk.

## Decision
- Every PVC uses `proxmox-disk` (HDD). The prod data PVC moved from SSD to HDD.
- Prod's SSD budget (`quota.ssdStorage`) was removed: no PVC can be created on the SSD.
- **The VM's own disk STAYS on the SSD.** etcd fsyncs on every write; on a spinning disk k3s went
  through an I/O-wait storm (PSI full 75 %, 159 restarts, ADR-0015).

## Consequences
- No PVC can ever fill etcd's disk; only the cluster itself uses the SSD.
- Lost: SSD speed for prod media. Large, sequential files are fine on an HDD.
- The `proxmox-ssd` class and the `quota.ssdStorage` mechanism remain; if a small, latency-sensitive
  volume (a database) needs it, write a budget and use it — `make lint` checks the total.
- Migration: a PVC's `storageClassName` is immutable, so the PVC was deleted, recreated and its
  data restored from a backup.

## For your build
If your SSD is large (500 GB+), keeping a database on `proxmox-ssd` with a budget is reasonable.
Keep an eye on the thin pool: `lvs -o lv_name,data_percent pve` on the Proxmox host.
