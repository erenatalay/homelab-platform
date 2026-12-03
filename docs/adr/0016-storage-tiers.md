# ADR-0016 — Storage tiers: feature/test on HDD, prod on SSD (with a budget), HDD if it does not fit

**Status:** accepted — completes the "etcd on the SSD" decision of [ADR-0015](0015-single-node.md).
With [ADR-0020](0020-all-pvcs-on-hdd.md) every PVC moved to the HDD: **no namespace uses the SSD tier**
(the `proxmox-ssd` class, the quota mechanism and `check-storage.sh` stay, ready if needed).

## Context
The reference server has two very different disks:

| Storage (`pvesm`) | Disk | Size | Note |
|---|---|---|---|
| `local-lvm` | **SSD** | thin pool **49.3 GB** | the control plane VM's disk (etcd) **lives here** |
| `hdd-storage` | **HDD** | 931 GB | where PVCs always went |

The wish: feature and test on the HDD, prod on the SSD; on the HDD when the SSD is full.

### The SSD's size is a risk — the measurement
Moving the VM disk to the SSD with `qm move-disk` filled the pool to **79.7 %** (41.2 / 49.3 GB):
the move physically wrote all 40 GB (it did not skip empty blocks), so the VM disk looked 98.3 %
full while the filesystem used only 12 of its 38 GB. With `discard=on` on the disk, `fstrim -av`
inside the VM brought **the pool from 79.7 % to 27.2 %** without touching data. Ubuntu's
`fstrim.timer` runs weekly, so it should not inflate again.

Lesson: **the SSD pool is thin-provisioned and shared with etcd's disk.** At 100 % the VM disk and
every volume on it get I/O errors — not one app's outage but the whole cluster's. Putting PVCs on
the SSD turns that pool into a shared resource any PVC can drain.

## Decision
1. **Two StorageClasses, both under `platform/storage/classes/`:**
   - `proxmox-disk` — **HDD, the default.** Any PVC without a class lands here (monitoring data,
     feature, test, previews). Not renamed to `-hdd` so existing PVCs and the CNPG default keep working.
   - `proxmox-ssd` — **SSD, NOT the default.** A PVC only gets there by naming it.
2. **A per-class `ResourceQuota`** (`k8s/tenant/templates/namespaces.yaml`):
   `proxmox-ssd.storageclass.storage.k8s.io/requests.storage`.
   - feature/test: **0 bytes.** A PVC naming the SSD is rejected at creation. A budget written for
     nonprod in `tenant.yaml` fails the chart render.
   - prod: `tenant.yaml` → `quota.ssdStorage`, sized so the pool never passes ~60 %.
3. **"SSD if it fits, otherwise HDD" is decided at design time.** Kubernetes has no automatic
   fallback between classes: a PVC on a full SSD stays `Pending`. So
   `platform/storage/check-storage.sh` (part of `make lint`) renders the real charts and checks that
   (a) every PVC uses a class that exists, (b) feature/test do not use the SSD, (c) a namespace's SSD
   PVCs stay within its budget. A volume that does not fit fails lint and moves to `proxmox-disk`.
4. **Alert:** `SsdBudgetFilling` fires above 80 % of the budget (from `kube_resourcequota`).

## Consequences
- **No CSI permission change:** the CSI role in Terraform is on `/` (all storages), so `local-lvm`
  needs no extra ACL.
- **StorageClass parameters are immutable** (the class is recreated). Existing PVCs stay where they are.
- **Unknowns:** (1) the pool's fill level is not visible from inside the cluster; check it with `lvs`
  or rely on the budget. (2) `check-storage.sh` does not yet check CNPG database storage
  (`database.storageClass`, default `proxmox-disk`).
- **A database is the natural SSD user:** it is the only latency-sensitive load.
  `database.storageClass: proxmox-ssd` + `storageSize` ≤ budget.
