# ADR-0029 — A separate worker pool for prod (2..3 nodes) and node scaling

**Status:** accepted; **optional** — a single node works until you run `make workers`. Reverses the
"single node" decision of [ADR-0015](0015-single-node.md) for workers and brings back the model of
[ADR-0013](0013-node-scaling-cluster-api.md) (MachineDeployment + cluster-autoscaler) for the **prod pool
only**. ADR-0015 still holds for the control plane.

## Context
ADR-0015 chose one 8 GB VM while the host had 12 GB: three small VMs had less usable memory than one.
After a RAM upgrade (the reference host went to 28 GB), the goals are: more power for prod, dev unable to
affect prod, and pods-then-nodes scaling when needed.

Two constraints shape the design:
1. **There is one physical machine.** Adding nodes slices the RAM; it does not add CPU (a 4-thread CPU
   stays 4 threads). The Proxmox host's RAM and CPU bound the node count.
2. **A stateful service does not scale horizontally.** A service that keeps state in process memory (for
   example a WebSocket relay holding connected clients) cannot run two replicas: a client on replica A
   cannot reach one on B. New nodes do not make it faster or HA; they help stateless services and the
   database.

## Decision
**Nodes** (host 28 GB, Proxmox ~3.5 GB):

| VM | RAM | Runs | Note |
|---|---|---|---|
| `lab-control-plane` | ~8 GB (unchanged) | etcd, platform, **dev** | SSD, single, label `nonprod=true` |
| `lab-prod` × 2..3 | 4 GB, 2 vCPU | **prod** | label `nonprod=false`, MachineDeployment min 2 / max 3 |

- **Floor 19.5 GB, ceiling 23.5 GB**; ≥ 4.5 GB free in every case (page cache, headroom). The ceiling is
  the MachineDeployment's `max-size` annotation: the autoscaler cannot pass it, which protects the host.
- **Min 2, not zero.** A node takes minutes to boot; prod should not wait for one under a spike. With two
  warm nodes a drain (k3s upgrade, VM restart) always leaves somewhere for pods to go, and PDBs mean
  something.
- **The chain:** HPA adds pods → no room on the two workers → pod Pending → cluster-autoscaler waits
  60 s → grows `lab-prod` by one → CAPMOX clones template 9001 → the k3s agent joins. Scale-down waits for
  10 calm minutes.
- **Only prod can create nodes.** dev pods have priority −100 (the autoscaler ignores anything below −10)
  and the dev namespace is pinned to `nonprod=true` nodes; the pool's nodes are `nonprod=false`.
- **Isolation by the namespace's PodNodeSelector, not taints.** `environments.prod.dedicatedNodes: true`
  pins **every** pod in `<project>-prod` (apps, the CNPG database and its jobs) to the worker pool. A taint
  would need a toleration on every DaemonSet (CSI node, node-exporter, log agent, Cilium) and would give
  nothing the selector does not. The flag ships **off**: turning it on with no worker leaves all of prod
  Pending.
- **Workers live in their own file:** `infra/capi/workers.yaml` + `make workers`. Touching the
  `KThreesControlPlane` in `cluster.yaml` would make CAPI move the control plane to a second VM (no RAM for
  that), so workers are not in that file.
- **Prod workloads (the example):** `hello` runs 2 replicas, HPA 2..4 (CPU 70 %), PDB `maxUnavailable: 1`.
  A stateful single-replica service keeps HPA/PDB off; during a node drain it is gone for a few seconds.
  A database can run `overrides.prod.instances: 2`: CNPG's default *preferred* anti-affinity puts the two
  instances on different workers, and the replica is promoted when a node dies.
- **The public entry (`cloudflared-prod`, namespace `public-tunnel`):** not in `<project>-prod`, so
  `dedicatedNodes` does not cover it. It runs **2 replicas** (a second connector on the same tunnel is
  free, ~+30 Mi), `priorityClassName: platform-prod`, spread across nodes (preferred), PDB
  `maxUnavailable: 1`. In **STEP 2** uncomment `nodeSelector: nonprod=false` in `tunnel.yaml` (with no
  workers the pods would stay Pending).
- **Autoscaler:** the cluster-autoscaler chart matching the k3s minor, managing `lab-prod` only, pinned
  to the control plane.

## Rationale
- **Prod power = resources owned by prod + isolation from dev.** An OOM or CPU storm in dev cannot evict
  prod; prod nodes restart and upgrade independently of dev.
- **No fake HA.** Three etcd/control planes on one physical machine would be pretend HA and cost ~6 GB; a
  separate prod cluster would mean a second ArgoCD + monitoring. Neither was chosen.
- **ADR-0013's chain is the industry standard** (node group + autoscaler); it came back trimmed down (one
  group, no expander).

## Counter-argument / risks
- **More nodes do not add CPU.** Three VMs share the same threads. For a CPU-bound load `max-size: 3`
  does not help; set HPA maximums from real core counts.
- **One physical host.** Disk, power or RAM failure and host crashes are outside this design. A CNPG
  replica **is not a backup**; set up an off-site backup (e.g. R2) before relying on prod data.
- **Non-ECC, mixed RAM:** run MemTest86 overnight before putting prod on it.
- **The SSD thin pool is small and shared with etcd's disk.** A worker disk is 30 GB but thin (~5 GB
  written). Whether `qm clone` skips zeroes on a full clone is **unverified**. After the first worker check
  `lvs`; above 70 % move workers to `storage: hdd-storage` (+ an ACL in `capmox.tf`).
- **Moving pods between nodes moves disks.** The database's Proxmox CSI disk gets attached to another VM;
  expected, but do it in a maintenance window, with a backup first.
- **A CNPG PDB can block draining the primary's node.** Switch over first (runbook).
- **No autoscaler metrics/alerts yet.** "Pool at max" / "pods Pending" alerts are separate work.
- **Order with the Cilium migration (ADR-0025).** An in-place CNI swap is simplest on one node. If you
  migrate an existing flannel cluster, do that **first**, then add workers.

## Consequences
- `infra/capi/workers.yaml`, `infra/capi/workers.sh` (`make workers`, `CHECK=1` for a dry run),
  `platform/argocd/apps/autoscaling.yaml`, `docs/runbooks/prod-nodes.md`.
- `k8s/tenant` has `dedicatedNodes` and a database `instances` override.
- **Rollout order** is in the runbook: backup → host check → `make workers` → push → (maintenance window)
  turn on the two flags.

## Rollback
`dedicatedNodes: false`, `instances: 1`; remove the autoscaler app (**careful:** platform Applications
have no finalizer, so the Deployment is orphaned; find it with
`kubectl -n kube-system get deploy | grep autoscaler` and delete it by hand); drain the workers one by one,
then `kubectl -n cluster-lab delete machinedeployment lab-prod`.
