# ADR-0015 — Single node, etcd on the SSD, and memory limits set by measurement

**Status:** accepted — replaces the node-scaling part of [ADR-0013](0013-node-scaling-cluster-api.md);
corrects the memory estimates of [ADR-0014](0014-k3s-and-minimal-idle-ram.md) by measurement.
Workers came back for prod in [ADR-0029](0029-prod-worker-pool.md).

## Context
ADR-0014 moved to k3s with one idle VM as the goal. The first live measurement showed the goal was
missed and uncovered a **crash loop**. Findings:

### What was measured

| Observation | Measurement |
|---|---|
| VM (4 GB) | `used` 2.5–3.0 GB, `available` 0.85–1.4 GB; node CPU 97 %, load 12–22 |
| k3s process, at ~11 API requests/s | **3.57 cores**, RSS 1.15 GB, live Go heap 703 MiB |
| GC | **3.85 cycles per second**; heap 915 MiB, `GOMEMLIMIT` 900 MiB |
| Disk pressure (PSI) | **75 %** of processes (`full avg300`) waiting on disk; 85 % of CPU in `wa` |
| etcd | **16,153** "apply request took too long" per hour (even reads 170–400 ms) |
| k3s | restarted 159 times (by `systemd`) |
| Proxmox | the VM disk was on the **HDD**; the SSD (`local-lvm`, 49 GB) was empty |
| VM | read **539 GB** from disk in 30 hours (wrote 106 GB) |
| OOM | `vmagent` 224, `vmsingle` 192 times `OOMKilled` (limits 192/384 Mi) |
| Traefik | install failed **311 times** (two separate bugs, below) |

After moving the VM disk to the SSD (`qm move-disk <vmid> scsi0 local-lvm`): host IO wait
**43 % → 1.5 %**, VM CPU **97 % → 8.8 %**.

### Where the memory goes (inside the VM, 3915 MB)

| Item | Memory |
|---|---|
| `k3s-server` (API + etcd + kubelet + controllers) | 1136 MB |
| 36 pods / 46 containers | 1155 MB |
| containerd + a shim per container (~6 MB × 46) | ~390 MB |
| Kernel (slab, page tables) | ~230 MB |
| Page cache | 627 MB (reclaimable) |

Inside the pods: monitoring stack ≥ 590 MB (estimated 350 MB), ArgoCD ~310 MB (200), CAPI +
cert-manager ~230 MB (300), CSI ~95 MB (110).

### Estimates that turned out wrong
1. **k3s ~0.9 GB** was estimated; it is 1.14 GB. ADR-0014's "idle platform ≤ 1.8 GB" did not hold:
   measured ~2.5 GB (without monitoring).
2. **`GOMEMLIMIT` was set below live usage** (k3s 900 MiB vs 703 MiB heap, ArgoCD controller
   200 MiB vs 205–310 MiB). Go runs GC back to back trying to get under the limit.
3. **Monitoring limits were guessed** (`vmagent` 192, `vmsingle` 384 Mi); both went into OOM loops
   and re-read the disk on every start, adding pressure.
4. **Two Traefik bugs:** (a) `ports.web.redirections` / `ports.websecure.middlewares` moved one
   level down (`…http.…`) in the chart 40.x schema — `helm template` rejects it; (b) `env: GOMEMLIMIT`
   collides with the one the chart sets itself — only the API server rejects it ("duplicate
   entries"); `helm template` and `kubeconform` do not see it. That is why `make lint` was green.

## Decision
1. **Single node: an 8 GB control plane VM, no workers.** On a 12 GB host Proxmox keeps ~3 GB.
   Splitting into 4 + 2 + 2 GB left the control plane (platform ~2.5 GB) tight, and every extra node
   costs ~0.3 GB (k3s agent + DaemonSets) for ~1.2 GB of usable room. One 8 GB VM gives more usable
   memory than three.
   - **Leave the host ≥ 1.4 GB.** Proxmox memory fluctuates; if the host runs out, the kernel kills
     the VM (the cluster) or its pages go to swap.
2. **Node scaling removed:** worker MachineDeployments, the worker template, `MachineHealthCheck` and
   the `cluster-autoscaler` app. Two alerts tied to autoscaler metrics were removed because they
   would **stay silently dead**; `NodeMemoryLow`, `DiskIoPressure` and `NodeMetricsMissing` replaced them.
3. **The control plane disk is on the SSD** (`local-lvm`), and so is the template (`make template`
   writes there). etcd fsyncs on every write; on a spinning disk the cluster falls over.
   Monitoring PVCs (HDD) can stay; their writes are sequential.
4. **`GOMEMLIMIT` removed from k3s.** The rule for every Go component in the repo:
   **`GOMEMLIMIT` ≈ 75 % of the container limit and ≥ 1.5× the measured live usage.**
5. **Monitoring limits from measurement:** `vmagent` 384 Mi, `vmsingle` 768 Mi
   (`memory.allowedPercent` 40), `vlsingle` 512 Mi, `vlagent` 192 Mi. Re-tune with `kubectl top`
   on your own hardware.
6. **Traefik fixed**, and `platform/ingress/check-traefik.sh` added to `make lint` so the bug cannot
   come back: it renders the HelmChartConfig values against the real chart and looks for duplicate
   `env` keys. Both bugs were put back on purpose and both were caught.

## Consequences
- **Lost:** automatic node scaling, and the *physical* meaning of the prod/nonprod node split.
  `PriorityClass`, `ResourceQuota` and `PodNodeSelector` stay and are harmless; under load prod still
  preempts nonprod. If the single node goes down, everything goes down.
- **Gained:** platform + monitoring + apps (~3.5 GB) fill about half of 8 GB; no ~0.3 GB per worker
  and no 3–4 minute wait for a new node.
- **Unknowns (an honest list):**
  - Why k3s has a 703 MiB live heap is unknown; `pprof` was off, so no profile was taken.
  - "`GOMEMLIMIT` causes a GC loop" was **observed** in metrics (3.85 cycles/s, heap at the limit)
    but not proven with an isolated A/B test: the test itself restarted k3s, reset the caches and the
    IO storm polluted the measurement.
  - Unused Proxmox services (Ceph, HA, SPICE: ~1 GB) are host settings, not in this repo.

## Verification
```bash
ssh root@10.10.1.10 'cat /proc/pressure/io; free -m'     # PSI full avg300 < 5
kubectl top nodes; kubectl top pods -A --sort-by=memory | head -25
kubectl get --raw /metrics | grep -E '^(process_cpu_seconds_total|go_gc_duration_seconds_count)'
```
Targets: IO pressure `full avg300` < 5 %, a few hundred etcd warnings an hour at most, the k3s
restart count not growing, `available` memory > 3 GB, no pod `OOMKilled`.
