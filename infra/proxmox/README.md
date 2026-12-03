# infra/proxmox — the Proxmox side under the cluster

Terraform **creates no VMs** here. It builds the ground the cluster lives on: a network isolated with
SDN (a VPC), the firewall, Tailscale and the restricted identity Cluster API (CAPMOX) uses in Proxmox.
The VMs are created and deleted by [infra/capi/](../capi/README.md).

```
Your PC (terraform, kubectl)
   │ Tailscale
   ▼
Proxmox host  100.x.y.z (tailnet) / 192.168.1.10 (LAN)
   │  subnet router: announces 192.168.1.0/24 + 10.10.1.0/24
   │
   └── SDN zone "lab" → vnet "k8s" → 10.10.1.0/24 (SNAT)
         ├── 10.10.1.1      VNet gateway = Proxmox API (CAPMOX and CSI come in here)
         ├── 10.10.1.5      kube-vip: kube-apiserver
         ├── 10.10.1.10-30  node addresses — opened by CAPI
         ├── 10.10.1.53     kube-vip: VPC DNS (lab.internal)
         └── 10.10.1.200    kube-vip: Traefik

   Full address plan and consistency check: make address-plan / make network-check
```

**Once by hand on the host (not in Terraform):** `tailscale set --snat-subnet-routes=false` — so the real
address of tailnet clients reaches the nodes, without double NAT (ADR-0024, "Node firewall and Tailscale
NAT").

**No port forwarding** on the router. The Proxmox UI, SSH and kube-apiserver — all three are reachable
only from the tailnet.

## Why this design

| Decision | Reason |
|---|---|
| **SDN (VPC)**, not a flat `vmbr0` | On a flat bridge the cluster network shares a broadcast domain with your TV. Zone/VNet/Subnet ≈ VPC/subnet/NAT gateway in AWS |
| **Proxmox firewall** with security groups | Rules are written once on a group and the group is attached, instead of copying them to every VM |
| **Terraform manages Tailscale** | Route approval, key expiry and ACLs stop being clicks in a dashboard |
| **k3s**, not kubeadm | On a 12 GB host the kubeadm control plane held ~1.5 GB at idle; k3s is one process — [ADR-0014](../../docs/adr/0014-k3s-and-minimal-idle-ram.md) |
| **The VMs are not in Terraform** | Nodes come and go; Terraform's state would go stale on every scale. One owner: Cluster API |
| **A separate, narrow token for CAPMOX** | Pool (`capi`) + ACL: only its own VMs, read the template, one datastore, one VNet (`capmox.tf`) |

## Prerequisites — what Terraform does not do

These happen once, by hand. They are not given to Terraform because they are either one-off or cannot
create themselves.

### 1. Proxmox installed, on a fixed IP

Install Proxmox VE on the machine and give it a fixed LAN address (DHCP reservation or static). Set your
values in `terraform.tfvars`: `pve_lan_cidr` (your LAN, e.g. `192.168.1.0/24`) and `pve_node` (the node
name, `pvesh get /nodes`).

Disable the enterprise repo, add no-subscription, `apt full-upgrade`.

### 2. Tailscale on the host as a subnet router

```bash
curl -fsSL https://tailscale.com/install.sh | sh
echo 'net.ipv4.ip_forward = 1'          | tee /etc/sysctl.d/99-tailscale.conf
echo 'net.ipv6.conf.all.forwarding = 1' | tee -a /etc/sysctl.d/99-tailscale.conf
sysctl -p /etc/sysctl.d/99-tailscale.conf

# TWO networks at once: the home LAN AND the cluster VPC.
# Without the second, kind (bootstrap) and kubectl never reach the cluster network.
tailscale up --advertise-routes=192.168.1.0/24,10.10.1.0/24 --ssh
tailscale set --snat-subnet-routes=false
```

**Terraform approves the routes** (`tailscale.tf`) — no clicks in the dashboard. But a route that is not
announced cannot be approved, so the command above is required.

### 3. VM template

A template with the k3s binary and images baked in — CAPMOX clones it, cloud-init installs k3s without
going to the internet (air-gapped). `make template` builds it on the Proxmox host from the Ubuntu cloud
image in ~3 minutes; steps in [infra/capi/README.md](../capi/README.md).

### 4. ISO content enabled on the `local` datastore

`Datacenter → Storage → local → Edit → Content → ISO image`

CAPMOX uploads each VM's cloud-init data here as a small ISO and attaches it to the VM.

### 5. A Proxmox API token

```bash
pveum user add terraform@pve
pveum aclmod / -user terraform@pve -role Administrator
pveum user token add terraform@pve tf --privsep 0
```

`Administrator` is broad — it is needed to write SDN and the firewall. To narrow it, define a custom role
with `SDN.Allocate`, `Sys.Modify`, `VM.*`; overkill for a lab.

### 6. A Tailscale OAuth client

Tailscale admin console → Settings → OAuth clients. Scopes (least privilege): `devices:core` (write) and
`devices:routes` (write). `policy_file` (write) only if you set `manage_tailscale_acl = true`.

An OAuth client, NOT an API key: API keys expire after 90 days, the OAuth client does not.

### 7. A valid TLS certificate on Proxmox

Terraform **verifies** Proxmox' certificate (`insecure = false`); it will not connect to a self-signed
one. Tailscale provides the certificate: a Let's Encrypt certificate for Proxmox' MagicDNS name
(`pve.<tailnet>.ts.net`). No domain and no open port on the router are needed; Tailscale validates over
DNS.

First turn on Tailscale admin → **DNS** → **MagicDNS** and **HTTPS Certificates**. Then from your own
computer. Thanks to `--ssh` in step 2, Tailscale SSH handles this connection; no root password or key,
your tailnet identity grants access:

```bash
scp host/pve-tailscale-cert.sh root@pve:/usr/local/sbin/pve-tailscale-cert
scp host/pve-tailscale-cert.service host/pve-tailscale-cert.timer root@pve:/etc/systemd/system/
```

On Proxmox (`pve.<tailnet>.ts.net` with your own tailnet name):

```bash
chmod 755 /usr/local/sbin/pve-tailscale-cert
echo 'PVE_FQDN=pve.<tailnet>.ts.net' > /etc/default/pve-tailscale-cert
systemctl daemon-reload
systemctl enable --now pve-tailscale-cert.timer
systemctl start pve-tailscale-cert.service     # get the first certificate now
journalctl -u pve-tailscale-cert -n 5          # "installed new certificate ..."
```

The timer checks daily. `tailscale cert` renews the certificate itself when it nears expiry, and it is
installed into Proxmox only when it changed. Verify from your computer (`curl` verifies certificates by
default):

```bash
curl -sS -o /dev/null https://pve.<tailnet>.ts.net:8006/ && echo "TLS valid"
```

Clients from inside the cluster (CAPMOX, CSI) connect to Proxmox at `10.10.1.1`. The certificate is
issued for a name, not an IP, so they cannot verify it — a known limit. The cluster nodes are not on the
tailnet, so they cannot resolve the MagicDNS name.

## Run

From your machine, connected to the tailnet. Terraform logs into Proxmox only with the API token: no root
password, no SSH.

The tokens never sit on disk or in shell history; they are kept in the macOS Keychain and loaded from
there on every run ([keychain-env.sh](keychain-env.sh)). Save them once (it prompts for the value, does
not echo it):

```bash
security add-generic-password -a "$USER" -s platform-lab/pve-api-token -w
security add-generic-password -a "$USER" -s platform-lab/tailscale-oauth-client-id -w
security add-generic-password -a "$USER" -s platform-lab/tailscale-oauth-client-secret -w
```

Not on macOS? Export `TF_VAR_pve_api_token`, `TF_VAR_tailscale_oauth_client_id` and
`TF_VAR_tailscale_oauth_client_secret` from your own secret store instead.

Then, from the repo root. `make plan` and `make proxmox` load the tokens from the Keychain themselves; no
`source` needed:

```bash
cp infra/proxmox/terraform.tfvars.example infra/proxmox/terraform.tfvars   # first time; fill in pve_endpoint_host
make plan       # saves the plan to proxmox.tfplan — READ THE OUTPUT, especially SDN and firewall
make proxmox    # applies exactly the plan you read
```

If the VM template does not exist yet, leave `capi_template_vm_id` unset: the network, firewall groups and
the CAPMOX/CSI identities are created anyway. Once the template exists, write its ID and run
`make plan && make proxmox` again.

Then put the template into the pool CAPMOX can read (the template is built outside Terraform, so its pool
membership is manual too):

```bash
pvesh set /pools/templates -vms 9001
```

The CAPMOX and CSI tokens can only be read when they are created:
`terraform output -raw capmox_token_secret`, `terraform output -raw csi_token_secret`. If lost:
`terraform apply -replace=proxmox_user_token.capmox` (or `.csi`).

Cluster setup: [infra/capi/README.md](../capi/README.md).

## State — HCP Terraform (ADR-0019)

State does not live on your machine but in HCP Terraform (free tier): encrypted, locked on every
plan/apply, every version restorable. Runs still happen locally (Proxmox is only reachable from the
tailnet).

First-time setup, once:

1. https://app.terraform.io → account → create an organisation.
2. Organisation → Settings → General → **Default Execution Mode: Local**. (`init` creates the workspace
   and it inherits this default. If it stays Remote, plans run in HCP and cannot reach Proxmox.)
3. Save the organisation name in the Keychain and log in to HCP:
   ```bash
   security add-generic-password -a "$USER" -s platform-lab/tfc-organization -w
   terraform login
   ```
4. `make plan` — the first `init` creates the workspace.

**Prefer local state?** Delete the `cloud { … }` block in `versions.tf`. The state file then holds the
tokens in plain text; it is gitignored, keep it that way and back it up somewhere safe.

## Firewall — two stages, on purpose

`firewall_enabled` defaults to `false`. The rules are created but **not enforced**.

Reason: the datacenter input policy is `DROP`. If a rule is missing you lose the Proxmox UI and SSH — on a
headless home server that means finding a monitor and a keyboard.

```
1. make plan && make proxmox            the rules are created
2. Proxmox UI → Datacenter → Firewall → check by eye
3. firewall_enabled = true → apply      enforcing
```

If you lock yourself out: log into the Proxmox console (physical or iDRAC/IPMI), run
`pve-firewall stop`, then `firewall_enabled = false` + apply.

The node (VM) firewall is a separate step, because CAPMOX cannot write `firewall=1` on the NIC and without
that flag the VM rules filter nothing:

```bash
make node-firewall          # turns it on for the nodes; tests access before/after, rolls back by itself if broken
```

## Verify

```bash
terraform -chdir=infra/proxmox output
pveum user permissions capmox@pve          # only the expected paths?
pvesh get /pools/capi                      # the VMs CAPI created are here
```

## Troubleshooting

| Symptom | Cause | Look at |
|---|---|---|
| CAPMOX "permission denied" | ACL missing or the template is not in the pool | `pveum user permissions capmox@pve`, prerequisite 3 |
| cloud-init ISO does not upload | ISO content is off on the `local` datastore | Prerequisite 4 |
| VM booted, no SSH, no network | SDN not applied | Proxmox → Datacenter → SDN → `Status`. Did `proxmox_sdn_applier` run |
| VM answers ping, no internet | `snat` off on the subnet | `network.tf` |
| No access to the Proxmox API from inside the cluster | The `cluster-net` → 8006 rule in the `pve-host` group | `firewall.tf` |
| No access to `10.10.1.5` (API) from the tailnet | Route not announced | `tailscale status` on the host; does `--advertise-routes` include both networks |
| Route approved but no access | Route acceptance on your PC | On Linux: `tailscale up --accept-routes` |

Node-side problems (k3s install, joining, kube-vip): [infra/capi/README.md](../capi/README.md#common-problems).

## Local validation

```bash
terraform -chdir=infra/proxmox validate
make capi-check         # validates the cluster definition against the CAPI/CAPMOX schemas
```

## The platform-layer counterparts

| Layer | Component | Where |
|---|---|---|
| LoadBalancer | kube-vip (`svc_enable`, L2/ARP) — k3s' servicelb is off | `infra/capi/cluster.yaml`, `platform/ingress/traefik.yaml` |
| Persistent disks | Proxmox CSI | [platform/storage/](../../platform/storage/README.md) |
| HPA metrics | metrics-server (ships with k3s) | — |

## Not done yet

| What | Effect |
|---|---|
| **Off-site backup target** | CNPG backups need S3-compatible storage outside the cluster (e.g. Cloudflare R2); off by default |
| **The Proxmox API is reachable from the cluster** | The CAPMOX and CSI tokens live in the cluster. The limit is their ACL: CAPMOX can only manage VMs in the `capi` pool; a compromised node could still delete VMs in that pool |
| **One VNet** | No mgmt/nodes/data split; VMs in the same VNet see each other on every port |
