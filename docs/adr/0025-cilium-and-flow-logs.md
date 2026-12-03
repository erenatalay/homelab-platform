# ADR-0025 — CNI: Cilium instead of flannel, and pod-level flow logs (Hubble)

**Status:** accepted. New clusters get Cilium from the start (`infra/capi/cluster.yaml` embeds it); an
existing flannel cluster moves with the [runbook](../runbooks/cni-migration.md) in a maintenance window.

## Context
ADR-0024 brought the network close to industry standard but one gap remained: **no pod ↔ pod and
pod → outside flow log.** When the egress allowlists (8 platform namespaces + apps) denied a packet it
was dropped silently: "we block it but we cannot see it". The cloud equivalent is VPC Flow Logs. k3s'
default network stack (flannel + the embedded kube-router NetworkPolicy controller) produces no flow log.

## Decision
Switch the CNI to **Cilium**, take flow logs with **Hubble**, and write the flows to stdout (the existing
`vlagent` ships them to VictoriaLogs; no extra component).

| Setting | Choice | Why |
|---|---|---|
| Install path | k3s `HelmChart` object (`bootstrap: true`), not ArgoCD | The CNI must exist before ArgoCD |
| IPAM | `kubernetes` | Keeps the `10.244.0.0/16` k3s hands out; the address plan does not change |
| kube-proxy | **stays** (`kubeProxyReplacement: false`) | Rehearsal: 11/11 passed; least change |
| `policyCIDRMatchMode` | `nodes` | Without it every platform policy using `ipBlock` towards the API server/node silently breaks |
| Envoy / L7 | off | No L7 policies; memory |
| LB IPAM | off | kube-vip hands out LoadBalancer addresses |
| Hubble export | `stdout` + filter | To VictoriaLogs through `vlagent`; the filter caps the volume |
| Hubble UI | off | ~50 MiB; `hubble observe` and VictoriaLogs are enough |

## Measured in the rehearsal (laptop, `kind`, `make cilium-rehearsal`)
The real chart, the real values file, our NetworkPolicy pattern: **11/11**:
1. `web → backend` (through the Service, `podSelector` egress): works. With Cilium plus kube-proxy this
   rule could have broken on the Service ClusterIP; **it did not**.
2. `backend → db`, `platform → API (ClusterIP)`, `platform → node IP:10250`, `platform → internet 443`: work.
3. Destinations outside the allowlist (`web → db`, `web → internet`, `platform → db`): blocked.
4. The flow log on stdout: `web → db · EGRESS · DROPPED · POLICY_DENIED` (with pod and namespace names).
5. `kube-system ↔ kube-system` noise is filtered.

What the rehearsal **cannot prove:** k3s' CNI directories (kind differs), the kube-vip interaction, live
memory use. The runbook measures those as pre-checks.

## Why "in place", not "reinstall"
The first plan was to rebuild the cluster with Cluster API. Dropped: changing the live
`KThreesControlPlane` makes CAPI replace the node with a new VM, and a small host has no room for a
second big VM. On a single-node k3s the CNI can be swapped in place, keeping etcd, PVCs and secrets;
no data migration or DB restore risk. The cost: `cluster.yaml` (Cilium, for new nodes) and the live
object differ for a while; they converge at the next planned VM replacement.

## Risks and mitigations

| Risk | Mitigation |
|---|---|
| The network goes down during the switch (5–10 min) | Maintenance window; rollback steps in the runbook; Proxmox console as the fallback |
| Memory on a full node | Pre-condition: Grafana off (~400 MiB), measure first |
| Pods without network if the CNI directories differ | Pre-check: read the `containerd` config |
| Data loss | The switch does not touch etcd/PVCs; still take an etcd snapshot + `pg_dump` first |
| NetworkPolicy semantics differ | Rehearsal 11/11; after the switch Hubble `DROPPED` logs show any missing rule |

## Consequences
- When a pod hits an allowlist there is now a record: source, destination, direction, reason. An alert
  on the `DROPPED` rate can be added with `vmalert` (separate work).
- Flow log volume was not measured; watch `vlsingle` growth on day one and tighten
  `allowList`/`denyList` in `platform/cilium/helmchart.yaml`.
- `make network-check` verifies the Cilium values match the address plan and that the copy in
  `cluster.yaml` is identical to `platform/cilium/helmchart.yaml`.
