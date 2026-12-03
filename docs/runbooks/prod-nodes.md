# Runbook — Bringing up and running the prod worker pool (ADR-0029)

Who does what: **Proxmox host work (RAM, VM size, `lvs`, MemTest) and `git commit/push` are yours;**
the manifests are ready in the repo. Commands use `~/.kube/proxmox-lab.yaml`. Do not move on before a
step is verified.

## 0. Prerequisites (host)
1. The host sees enough RAM: `free -g` on Proxmox. The default pool needs ~20 GB in total
   (control plane 8 GB + 2–3 × 4 GB workers + Proxmox).
2. **MemTest86 overnight** if the RAM is mixed or non-ECC. Stop on any error.
3. After hardware changes: a new NIC means a new interface name. Is `bridge-ports` in
   `/etc/network/interfaces` right, do SSH/Tailscale come back after a reboot?
4. **Backups (more important than RAM):**
   ```bash
   ssh root@10.10.1.10 'k3s etcd-snapshot save --name pre-workers'
   kubectl -n <project>-prod exec <project>-db-1 -c postgres -- pg_dump -U postgres -Fc <db> > <project>-prod-$(date +%F).dump
   ```
   Copy the dump off your laptop too. An off-site backup (CNPG barman → R2) is not set up by default.

## 1. Create the workers
```bash
make capi-check                 # does workers.yaml match the schema
make workers CHECK=1            # server-side dry run, nothing changes
make workers                    # confirm with "y": 2 VMs (4 GB / 2 vCPU)
kubectl -n cluster-lab get machinedeployment,machines -w
kubectl get nodes -L platform-lab.io/nonprod       # 3 nodes: 1× true (control plane), 2× false (workers)
```
Each worker takes ~3–5 min (clone + boot + k3s join). Problems: [infra/capi/README.md](../../infra/capi/README.md)
"Common problems".

**Once the first worker is Ready, on the host (SSD thin pool):**
```bash
lvs pve/data            # Data% — how much did it grow since before the first worker?
```
~5 GB growth is expected. If the pool passes **70 %** (or grew ~30 GB: the clone does not skip zeroes),
hold the second worker; set `storage: hdd-storage` in `workers.yaml` and add an ACL for that datastore
in `infra/proxmox/capmox.tf`. etcd's disk lives in this pool; if it fills, the cluster goes down.

Host RAM: `free -g` → used ≈ 19–20 GB, free ≥ 8 GB.

## 2. ArgoCD side (hand-applied, BEFORE the push)
`platform/argocd/projects.yaml` is applied by hand; only then is the new chart repo allowed:
```bash
kubectl apply -f platform/argocd/projects.yaml
```
Then ship the changes `dev` → `main` (prod tracks `main`; `tenant.yaml` changes are read from there too).
```bash
kubectl -n argocd get applications | grep -E 'autoscaler|<project>'
kubectl -n kube-system logs deploy/cluster-autoscaler-clusterapi-cluster-autoscaler --tail=30   # the name depends on the chart
kubectl -n <project>-prod get hpa,pdb,pods -o wide
```
Expected for the example: `hello` 2 replicas, `HPA 2..4`, a PDB. Pods may still land on any node
(`dedicatedNodes` is off).

## 3. STEP 2 — pin prod to the workers (maintenance window, ~10 min, a short outage is possible)
Only if section 1 is done (two workers `Ready`, `nonprod=false`) and the backup is fresh.

Changes, in one commit:
- `projects/<project>/tenant.yaml`: `environments.prod.dedicatedNodes: true`
- if the project has a database: uncomment `instances: 2` under `database.overrides.prod`
- `platform/public-tunnel/tunnel.yaml`: uncomment the `nodeSelector: platform-lab.io/nonprod: "false"`
  block (prod's public entry `cloudflared-prod` moves to the workers too; two replicas already run, one
  carries traffic while the other moves).

Push to `main`, then watch:
```bash
kubectl -n <project>-prod get pods -o wide -w     # all on worker nodes? does the 2nd DB instance come up?
kubectl -n <project>-prod get cluster.postgresql.cnpg.io <project>-db
```
Watch out: the existing DB pod is recreated and its disk is attached to another VM. If it gets stuck
(`ContainerCreating`, an `AttachVolume` error), check `kubectl -n <project>-prod describe pod <project>-db-1`
and the CSI logs; be ready to restore from backup. When done, the two DB instances must be on
**different** workers.

Verify:
```bash
curl -s https://api.example.com/readyz           # your public API, if you have one
kubectl -n <project>-prod get pods -o wide       # NODE column: none on lab-control-plane
kubectl -n <project>-dev  get pods -o wide       # NODE: lab-control-plane only
kubectl -n public-tunnel get pods -o wide        # 2× cloudflared-prod, both on workers, different nodes
```

## 4. Drills (before trusting prod to it)
**Drain:** empty a worker, then bring it back.
```bash
kubectl drain <worker> --ignore-daemonsets --delete-emptydir-data
# The CNPG PDB may refuse to evict the primary: promote the replica first
# (cnpg kubectl plugin: kubectl cnpg promote <project>-db <project>-db-2 -n <project>-prod) and retry.
kubectl uncordon <worker>
```
Expected: stateless services without interruption (2 replicas), a single-replica service gone for a few
seconds, the DB replica takes over.

**HPA / scaling:**
```bash
kubectl -n <project>-prod get hpa -w
kubectl top pod -n <project>-prod
```
Watch `TARGETS` under real traffic (or a load tool): CPU requests are guesses until measured. If 4
replicas do not fit on two workers, a pod stays Pending and after ~60 s the autoscaler grows `lab-prod`
to 3:
```bash
kubectl -n cluster-lab get machinedeployment lab-prod
kubectl get nodes -L platform-lab.io/nonprod
```
Scale-down waits for at least 10 calm minutes. `max-size: 3` is never exceeded (it protects host RAM).

## 5. Operations
- **Host health:** free RAM ≥ 4.5 GB (with 3 workers). `ssh root@<proxmox> 'free -g; lvs pve/data'`.
- **Node upgrades:** drain workers **one at a time**; at least one worker always stays up.
- **Pool limits:** the `workers.yaml` annotations (`min-size`, `max-size`) → `make workers`. Never write
  `replicas` by hand: it resets the autoscaler's count.
- **A broken worker:** the MachineHealthCheck deletes a NotReady node after 5 min and CAPMOX creates a
  new one.

## Rollback
1. `tenant.yaml`: `dedicatedNodes: false`, DB `instances: 1` → push. Pods spread over every node again.
2. Drain the workers one by one, then `kubectl -n cluster-lab delete machinedeployment lab-prod`.
3. Remove the autoscaler app from Git and delete the orphaned Deployment in `kube-system` by hand
   (platform Applications have no finalizer).
