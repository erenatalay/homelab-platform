# ADR-0013 — Node scaling: Cluster API + CAPMOX + cluster-autoscaler

**Status:** partly superseded — node **scaling** was removed by [ADR-0015](0015-single-node.md)
(single node, no workers, no autoscaler) and brought back for prod by [ADR-0029](0029-prod-worker-pool.md).
"CAPI, not Terraform, creates the VMs" still holds. The bootstrap/control plane provider moved from
kubeadm to k3s ([ADR-0014](0014-k3s-and-minimal-idle-ram.md)). The model (MachineDeployment +
autoscaler + priority threshold) is the same.

## Context
Pod scaling was automatic (HPA), node scaling was not: when room ran out pods stayed Pending, an
alert fired, and you added a worker to Terraform by hand. Two wishes:

1. Under load, **pods first, then nodes** — the standard chain.
2. **feature and test environments must not be able to trigger new nodes.** Only prod may grow
   capacity.

cluster-autoscaler has no built-in Proxmox provider.

## Options

| Option | Pro | Con |
|---|---|---|
| By hand | Zero components | Not automatic |
| Own script (watch Pending → `qm start`) | Small | An untested controller nobody knows |
| CA + externalgrpc provider | Standard CA | You write and build the gRPC server (Go toolchain) |
| **CAPI + CAPMOX + CA (clusterapi)** | CA's official provider; the same "node group" model as EKS/AKS | ~500 MB management overhead; a pivot step |

## Decision
**Cluster API + CAPMOX + cluster-autoscaler (clusterapi provider)**, with the cluster managing itself
(`clusterctl move`).

- Node groups are MachineDeployments; min/max live in annotations. A priority expander decides
  which group grows first.
- feature/test cannot trigger nodes: **PriorityClass** `platform-nonprod` (−100). cluster-autoscaler
  ignores pods below −10.
- To keep that boundary, the tenant chart puts two rules on nonprod namespaces, both native
  Kubernetes:
  - `ResourceQuota` + `scopeSelector`: quota 0 for pods outside `platform-nonprod`
  - the `PodNodeSelector` admission plugin: pods only on `nonprod=true` nodes
- Terraform only does the Proxmox side: network, firewall, CAPMOX's restricted token (pool + ACL).
  CAPI is the only owner of the VMs.

## Rationale
- **One owner.** If both Terraform and the autoscaler managed VMs, the next `apply` would delete the
  node the autoscaler created as "drift".
- **The standard model.** MachineDeployment + min/max annotations + expander is the node group of
  the cloud providers. Only CAPMOX is Proxmox-specific.
- **Independent of the app.** The rules come from the environment's `tier`; an app whose values file
  forgets affinity or priority still cannot make feature/test create nodes.

## Counter-argument
- **~500 MB management overhead.** CAPI, CAPMOX, IPAM, cert-manager and the autoscaler run on the
  control plane.
- **A self-managing cluster is fragile.** If the control plane dies, the component that would
  repair it dies with it. A single control plane without an etcd backup is the biggest gap.
- **A fixed physical ceiling.** Proxmox allows RAM overcommit, so the ceiling is the
  MachineDeployment limits; raise them when you add RAM.
- **Minutes to start.** Clone + boot + join takes ~1–10 minutes. HPA headroom on the existing nodes
  has to absorb a sudden spike.
- **nonprod pods are not protected on scale-down.** They are expendable, so the autoscaler may
  remove a node that only carries them; they stay Pending until they find room. By design.

## Consequences
- `infra/capi/` — cluster definition, audit policy, bootstrap script
- `infra/proxmox/capmox.tf` — the CAPMOX identity
- `platform/autoscaling/` — PriorityClasses
- `platform/argocd/apps/autoscaling.yaml` — the autoscaler
- `k8s/tenant/` — a `tier` per environment; namespace quota + node selector
- cert-manager is installed by clusterctl (CAPI's webhooks need it)
