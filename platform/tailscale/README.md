# Tailscale — management access over the VPN

Two pieces, two separate jobs:

| Piece | Where | What it does |
|---|---|---|
| **Subnet router** | the Proxmox host (installed by hand) | Announces the LAN and the SDN network to the tailnet |
| **Kubernetes operator** | this directory | Exposes cluster services on the tailnet |

## Why: no inbound ports left

Tailscale works over **outbound** connections: access over the tailnet needs no inbound port. No port
forwarding on the router, the Proxmox UI does not face the internet — the number of ports reachable from
the internet is **zero**.

Full inventory: [docs/security.md](../../docs/security.md).

## Setup — order matters

### 1. Create the keys

The Tailscale admin console needs two SEPARATE identities:

| What | Where | Needs |
|---|---|---|
| Auth key for the nodes | `infra/proxmox/tailscale.tf` creates it | **reusable**, **tagged**, NOT ephemeral |
| OAuth client for the operator | Settings → OAuth clients | `auth_keys` + `devices` scopes, `tag:k8s-operator` |

The auth key **must be reusable** so a recreated VM can join with the same key. It **must be tagged**: an
untagged key is tied to your personal account, the machine runs in your name and drops when your account
leaves.

### 2. Join the Proxmox host to the tailnet

```bash
export TF_VAR_tailscale_oauth_client_id='...'
export TF_VAR_tailscale_oauth_client_secret='...'
make plan && make proxmox
```

### 3. APPROVE the routes — it does not work if you skip this

The announced subnet routes must be approved in the Tailscale admin console: **Terraform does this**
(`infra/proxmox/tailscale.tf`). You do not have to do it by hand — but the Proxmox host must ANNOUNCE the
routes, with SNAT off so the cluster sees the real tailnet source address:
`tailscale set --advertise-routes=192.168.1.0/24,10.10.1.0/24 --snat-subnet-routes=false`

An unapproved route fails **silently**. `tailscale status` looks healthy but you cannot reach the nodes —
the number one surprise of this setup.

The lasting fix is auto-approval in the tailnet policy:

```jsonc
"autoApprovers": {
  "routes": { "10.10.0.0/16": ["tag:server"] }
}
```

### 4. Verify

```bash
tailscale status                       # pve should be listed
ssh root@pve                           # Tailscale SSH
ping 10.10.1.10                        # the control plane, through the route
curl -k https://10.10.1.5:6443/livez   # apiserver
```

If all four work, go on to the next step.

### 5. Make the firewall enforcing

```hcl
# infra/proxmox/terraform.tfvars
firewall_enabled = true
```

```bash
make plan && make proxmox
```

**Do not reverse the order.** If you turn the firewall on first and then try Tailscale with a rule
missing, there is no way into the machine.

### If you lock yourself out

Connect to the VM console from the Proxmox UI (noVNC), or log into the Proxmox host from a physical/IPMI
console and run `tailscale up` again.

If you lose access to the Proxmox host itself: with the firewall enforcing, run `pve-firewall stop` from
the console, then `firewall_enabled = false` + apply (`infra/proxmox/README.md`).

## Cluster services

The Ingresses in `tailnet-ingress.yaml` use `ingressClassName: tailscale`: they **never touch** Traefik.
The operator creates a separate machine on the tailnet for each.

| Service | Address |
|---|---|
| ArgoCD | `https://argocd.<tailnet>.ts.net` |
| Grafana | `https://grafana.<tailnet>.ts.net` |
| Headlamp | `https://headlamp.<tailnet>.ts.net` |
| Your dev services | `https://<host>.<tailnet>.ts.net` (`ingress.className: tailscale` in the env file) |

The alternative was to put them behind Traefik with authentication in front. The tailnet path is simpler:
identity is already settled at the VPN layer and there is no risk of a misconfigured auth rule.

## kube-apiserver on the tailnet too

With `apiServerProxyConfig.mode: "true"` the operator also exposes the API server on the tailnet.

`"true"` was chosen, not `"noauth"`: with the second anyone on the tailnet would get in without
authorisation. In this mode the tailnet identity maps to a Kubernetes user and [RBAC](../rbac/README.md)
stays in force.

## Known limits

- **The Proxmox host is a single point of failure.** The subnet router lives there; if it goes down you
  cannot reach the cluster network from the tailnet. The cluster keeps running. With one physical
  machine anyway, this adds no separate risk.
- **Tailscale depends on a third-party coordination server.** The tailnet control plane (key
  distribution) is at Tailscale. If you want everything on your own infrastructure, Headscale works with
  the same clients.
- **Services outside the cluster cannot be exposed by the operator.** Reach them by IP through the
  subnet router.
