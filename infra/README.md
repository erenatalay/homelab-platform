# infra/ — everything below Kubernetes

```
proxmox/     Terraform: SDN (VPC), firewall, Tailscale, CAPMOX's Proxmox identity
capi/        Cluster API: the cluster and node groups — it creates and deletes the VMs
cloudflare/  Terraform, optional: your domain, the prod tunnel, TLS and WAF (ADR-0028)
```

Two tools, two lifecycles: the Proxmox side rarely changes (Terraform, `apply` by hand); nodes come and
go with load (Cluster API, from inside the cluster). If two tools managed the same VM, one would undo
the other's changes.

## The layer chain

| Layer | Where | What it does | Tool |
|---|---|---|---|
| 0 | by hand | Hardware → Proxmox VE → Tailscale → k3s template (`make template`) | [prerequisites](capi/README.md#prerequisites-once) |
| 1 | `proxmox/` | SDN (VPC), firewall, CAPMOX token + ACL | Terraform |
| 1b | `capi/` | One VM (8 GB, SSD), k3s; optional prod workers | Cluster API (k3s provider) |
| 2 | `../platform/` | Platform components in the cluster | ArgoCD |
| 3 | `../projects/` | Projects and their apps | ArgoCD + Helm |

Layer 0 is manual because Proxmox cannot install itself. Layer 1 starts there: as soon as you have a
Proxmox API endpoint, Terraform takes over. The full walk-through is
[docs/getting-started.md](../docs/getting-started.md).

## Network

```
Your PC
   │ Tailscale
   ▼
Proxmox host  100.x.y.z (tailnet) / 192.168.1.10 (LAN)
   │  subnet router: 192.168.1.0/24 + 10.10.1.0/24
   │
   └── SDN zone "lab" → vnet "k8s" → 10.10.1.0/24 (SNAT)
         ├── 10.10.1.1      VNet gateway = Proxmox API (CAPMOX, CSI)
         ├── 10.10.1.5      kube-vip: kube-apiserver's fixed address
         ├── 10.10.1.10-30  nodes (CAPI IPAM pool)
         └── 10.10.1.200    kube-vip: ingress (Traefik) address
```

Change `192.168.1.0/24` and `192.168.1.10` to your own LAN (`infra/proxmox/terraform.tfvars`);
`make network-check` verifies the plan has no overlaps.

**No** port forwarding on the router. The Proxmox UI, SSH and kube-apiserver are reachable only from the
tailnet.

## Commands

```bash
make plan            # what would change on the Proxmox side
make proxmox         # apply it (terraform apply of the saved plan)
make cluster         # create the cluster with Cluster API (capi/README.md)
make kubeconfig      # download the kubeconfig (10.10.1.5)
make destroy         # delete — the cluster first, see capi/README.md
```

Credentials come from environment variables, which `infra/proxmox/keychain-env.sh` fills from the macOS
Keychain (or export them yourself):

```bash
export TF_VAR_pve_api_token='terraform@pve!tf=...'
export TF_VAR_tailscale_oauth_client_id='...'
export TF_VAR_tailscale_oauth_client_secret='...'
```

## Why not CloudStack

An earlier version ran CloudStack + k3s. Proxmox is simpler for a home server, so that layer was
dropped — the reasoning is in [ADR-0012](../docs/adr/0012-cloudstack-to-proxmox.md). kubeadm was tried
next and its control plane alone ate most of a 12 GB host, so the distribution went back to k3s while
Proxmox and Cluster API stayed — [ADR-0014](../docs/adr/0014-k3s-and-minimal-idle-ram.md).
