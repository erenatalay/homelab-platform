# ADR-0012 — Proxmox + kubeadm instead of CloudStack + k3s

**Status:** accepted — replaces ADR-0007, 0008 and 0011 (those files were removed). VMs in Terraform
was changed by [ADR-0013](0013-node-scaling-cluster-api.md); kubeadm by [ADR-0014](0014-k3s-and-minimal-idle-ram.md).

## Decisions it replaces

| Old | What it was | Why it was dropped |
|---|---|---|
| 0007 | k3s on CloudStack, raw VMs instead of CKS | CloudStack was never installed; the goal was the CKA, which is kubeadm-based |
| 0008 | The CCM, not Terraform, owns load balancers | "One owner" still holds — the implementation became MetalLB (later kube-vip) |
| 0011 | From an isolated network to a VPC: three tiers, ACLs, bastion | The VPC idea stays (SDN); the tiers became one VNet, Tailscale replaced the bastion |

## Context
The repo was written for CloudStack, and CloudStack was never installed: layer 0 (hardware → KVM →
CloudStack) stayed an 18-step plan nobody ran.

Meanwhile two things became clear:

1. **The home server already runs Proxmox.** Installing CloudStack meant tearing down a working
   hypervisor to put a more complex one in its place.
2. **The goal was the CKA**, which is built around **kubeadm**. k3s hides the control plane behind
   one binary — the parts you need to see separately in the exam and in a real incident.

## Decision
Infrastructure: **Proxmox VE + Terraform (bpg/proxmox) + kubeadm**. The CloudStack layer was removed.

## Rationale
- **Fit the hardware that exists.** Infrastructure code for a cloud that was never installed is
  unverified code. On Proxmox, `terraform apply` runs today.
- **kubeadm is the CKA.** 25 % of the curriculum is "Cluster Architecture, Installation &
  Configuration", all of it around kubeadm.
- **A visible control plane.** kube-apiserver, controller-manager, scheduler and etcd as separate
  static pods. In k3s they are one process.
- **A pinnable version.** Practice on the exam's version.

## Where the concepts went

| CloudStack | Proxmox equivalent | Note |
|---|---|---|
| Isolated network / VPC + tier | **SDN**: zone + vnet + subnet | Same idea; `snat` ≈ NAT gateway |
| Network ACL | **Firewall + security groups** | Datacenter/node/VM levels |
| CCM → `type: LoadBalancer` | **MetalLB** (L2), later kube-vip | Proxmox offers no cloud API |
| CloudStack CSI | **Proxmox CSI** | Disks at the hypervisor level |
| Bastion VM + ProxyJump | **Tailscale subnet router** | No bastion needed |
| VPC DNS (virtual router) | **none** at first | Later CoreDNS on a VIP (`platform/dns`) |

## Counter-argument
- **CloudStack taught more "cloud".** Zones/pods/clusters, system VMs, the account and project
  model have no Proxmox equivalent. A real loss — but nothing is learned from something not installed.
- **Traffic inside a tier is not filtered.** The SDN `simple` zone has one VNet; ACLs work at the
  VNet edge. The three tiers (mgmt/nodes/data) became one.
- **Single node, single control plane.** etcd lives in one place. A lab decision.

## Consequences
- `infra/proxmox/` — SDN, firewall, Tailscale (nodes: `infra/capi/`, ADR-0013)
- `platform/storage/` — Proxmox CSI (`proxmox-disk` StorageClass)
- Access is over the tailnet: no bastion, tunnels or `ssh_config` output
