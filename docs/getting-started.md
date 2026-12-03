# Getting started — from a bare machine to a running app

This guide takes you from an empty computer to a k3s cluster on Proxmox that deploys the example `hello`
service through GitOps, reachable at `https://hello-dev.<your-tailnet>.ts.net`. Plan an afternoon for
the first run; most of the time is waiting for downloads and VMs.

Every step says **where** it runs:

| Tag | Where |
|---|---|
| 🖥 **laptop** | your own computer, in a clone of your repo |
| 🗄 **host** | a root shell on the Proxmox machine (`ssh root@pve` once Tailscale is up) |
| 🌐 **web** | a browser: GitHub, Tailscale, Proxmox UI |

Do the steps in order. Each one ends with a check; do not go on while a check fails.

---

## 0. What you need

**Hardware — one machine:**

| | Minimum | Comfortable |
|---|---|---|
| CPU | x86_64 with virtualisation (VT-x / AMD-V) on in the BIOS, 4 threads | more threads |
| RAM | 12 GB (Proxmox ~3 GB + one 8 GB VM) | 16–32 GB (room for the optional prod workers) |
| Disk | one SSD ≥ 120 GB | SSD for VM disks + a separate HDD for volumes |
| Network | wired Ethernet, a fixed LAN address | — |

The control plane VM **must** be on an SSD: etcd fsyncs on every write and stalls on a spinning disk
([ADR-0015](adr/0015-single-node.md)).

**Accounts (all have a free tier):**

- **GitHub** — the repo, Actions, the image registry (GHCR).
- **Tailscale** — the VPN; nothing is ever opened on your router.
- **HCP Terraform** — encrypted Terraform state. Optional: you can keep state locally
  ([infra/proxmox/README.md](../infra/proxmox/README.md#state--hcp-terraform-adr-0019)).
- *Optional:* **Cloudflare** + a domain, only if prod should be public (step 12).

**Your laptop:** macOS or Linux. The helper scripts read tokens from the macOS Keychain; on Linux,
export the same values as environment variables instead (each script says which). Then:

```bash
brew install terraform helm yamllint kubeconform kyverno prometheus kubectl kind jq yq gh
```

🖥 `make tools` lists anything still missing. You also need Docker (Docker Desktop, OrbStack or Colima)
while the cluster is being created.

---

## 1. Install Proxmox VE

1. 🌐 Download the Proxmox VE ISO, write it to a USB stick, boot the machine from it and install onto the
   **SSD**. Give it a fixed address on your LAN (e.g. `192.168.1.10`) and the hostname `pve`.
2. 🌐 Open `https://<lan-ip>:8006`, log in as `root`.
3. 🗄 Switch to the free repositories and update:
   ```bash
   sed -i 's/^deb/#deb/' /etc/apt/sources.list.d/pve-enterprise.list
   echo "deb http://download.proxmox.com/debian/pve $(. /etc/os-release; echo $VERSION_CODENAME) pve-no-subscription" \
     > /etc/apt/sources.list.d/pve-no-subscription.list
   apt update && apt full-upgrade -y
   ```
4. 🌐 `Datacenter → Storage → local → Edit → Content`: tick **ISO image** (Cluster API uploads each VM's
   cloud-init data there).
5. **Volume storage.** With a second (HDD) disk: `Datacenter → Storage → Add → LVM-Thin` on it, ID
   **`hdd-storage`**. With a single SSD: open `platform/storage/classes/hdd.yaml` and change
   `storage: hdd-storage` to `storage: local-lvm`.

**Check:** 🗄 `pvesm status` lists `local`, `local-lvm` (and `hdd-storage`), all `active`.

---

## 2. Put the host on Tailscale

The Proxmox host becomes a **subnet router**: it announces your LAN and the cluster network
(`10.10.1.0/24`, created later) to your tailnet. That is how your laptop reaches the cluster from
anywhere, with zero open ports.

🗄 On the host:

```bash
curl -fsSL https://tailscale.com/install.sh | sh
echo 'net.ipv4.ip_forward = 1'          | tee /etc/sysctl.d/99-tailscale.conf
echo 'net.ipv6.conf.all.forwarding = 1' | tee -a /etc/sysctl.d/99-tailscale.conf
sysctl -p /etc/sysctl.d/99-tailscale.conf
tailscale up --advertise-routes=192.168.1.0/24,10.10.1.0/24 --ssh   # use YOUR LAN instead of 192.168.1.0/24
tailscale set --snat-subnet-routes=false
```

🌐 In the Tailscale admin console:

- **DNS** → turn on **MagicDNS** and **HTTPS Certificates**. Note your tailnet name
  (`something.ts.net`) — you need it below.
- **Machines** → `pve` → *Edit route settings* → approve both routes (Terraform approves them on later
  runs).

🖥 Install Tailscale on your laptop and log in. On Linux: `tailscale up --accept-routes`.

Then give Proxmox a real TLS certificate (Terraform refuses self-signed ones): follow
[infra/proxmox/README.md → step 7](../infra/proxmox/README.md#7-a-valid-tls-certificate-on-proxmox).

**Check:** 🖥 `ssh root@pve hostname` works, and
`curl -sS -o /dev/null https://pve.<tailnet>.ts.net:8006/ && echo ok` prints `ok`.

---

## 3. Make the repo yours

1. 🌐 Create an **empty** GitHub repository (e.g. `homelab-platform`). Public is fine: no secret ever
   goes into Git.
2. 🖥 Unpack this project, then replace the placeholders with your own values:
   ```bash
   cd homelab-platform
   make init OWNER=<github-user> REPO=homelab-platform TAILNET=<something.ts.net> EMAIL=<you@example.com>
   ```
   `OWNER`/`REPO` are used in image names, the ArgoCD repo URL and the signature policy; `TAILNET` in
   host names; `EMAIL` for Let's Encrypt. Add `DOMAIN=<your-domain>` only if you will do step 12.
3. 🖥 Push both branches — `dev` deploys to the dev environment, `main` to prod
   ([ADR-0027](adr/0027-branch-per-environment.md)):
   ```bash
   git init -b main && git add -A && git commit -m "Initial import"
   git remote add origin git@github.com:<github-user>/homelab-platform.git
   git push -u origin main
   git switch -c dev && git push -u origin dev
   ```
4. 🌐 Repo → Settings → Actions → General → **Workflow permissions: Read and write** (CI commits the
   new image tag back to the branch).
5. *Optional:* 🖥 `make github-ruleset` protects `main` (PRs + green checks).

The first pushes run CI. Builds may fail until the cluster exists — that is fine; nothing depends on it
yet.

**Check:** 🖥 `grep -rn your-github-user . --exclude-dir=.git --exclude=Makefile | head` prints nothing.

---

## 4. Credentials

Secrets never go into files in the repo. They live in your Keychain and go straight into Terraform or
the cluster.

1. 🗄 **Proxmox API token** for Terraform:
   ```bash
   pveum user add terraform@pve
   pveum aclmod / -user terraform@pve -role Administrator
   pveum user token add terraform@pve tf --privsep 0     # copy the "value" — shown only once
   ```
2. 🌐 **Tailscale OAuth client for Terraform**: Tailscale admin → Settings → OAuth clients → scopes
   `devices:core` (write), `devices:routes` (write), and `policy_file` (write) if you let Terraform
   manage the tailnet policy (recommended: `manage_tailscale_acl = true`, it adds the tags the
   Kubernetes operator needs).
3. 🌐 **A second OAuth client for the Kubernetes operator**: scopes `devices:core` (write) and
   `auth_keys` (write), tag `tag:k8s-operator`.
4. 🖥 Save all of them in the Keychain (each command prompts; nothing is echoed or stored in history):
   ```bash
   security add-generic-password -a "$USER" -s platform-lab/pve-api-token -w                       # terraform@pve!tf=<value>
   security add-generic-password -a "$USER" -s platform-lab/tailscale-oauth-client-id -w
   security add-generic-password -a "$USER" -s platform-lab/tailscale-oauth-client-secret -w
   security add-generic-password -a "$USER" -s platform-lab/tailscale-operator-client-id -w
   security add-generic-password -a "$USER" -s platform-lab/tailscale-operator-client-secret -w
   ```
5. 🌐 **HCP Terraform** (or remove the `cloud {}` block in `infra/proxmox/versions.tf` for local
   state): create an organisation, set *Default Execution Mode* to **Local**, then 🖥
   ```bash
   security add-generic-password -a "$USER" -s platform-lab/tfc-organization -w
   terraform login
   ```

---

## 5. The network and firewall (Terraform)

🖥

```bash
cp infra/proxmox/terraform.tfvars.example infra/proxmox/terraform.tfvars
```

Edit `infra/proxmox/terraform.tfvars`: `pve_endpoint_host = "pve.<tailnet>.ts.net"`, and if they differ
from the defaults, `pve_node`, `pve_lan_cidr`, `node_datastore`. Set `manage_tailscale_acl = true` if you
chose it in step 4. If your LAN is not `192.168.1.0/24`, run `make network-check` — it names every file
that repeats an address.

```bash
make plan       # read the output: an SDN zone, a VNet, firewall groups, CAPMOX + CSI identities
make proxmox    # applies exactly that plan
```

The firewall rules now exist but are **not enforced** yet (`firewall_enabled = false`) — on purpose,
so a missing rule cannot lock you out. Step 11 turns them on.

**Check:** 🌐 Proxmox UI → Datacenter → SDN shows zone `lab` / vnet `k8s` as `available`.

---

## 6. The VM template and the cluster

```bash
make template                                   # ~3 min: Ubuntu 24.04 + k3s baked into template VM 9001
make plan && make proxmox                       # attaches the firewall group to the new template
make cluster                                    # 10–15 min: kind → real cluster → clusterctl move
make kubeconfig
export KUBECONFIG=~/.kube/proxmox-lab.yaml      # add this to your shell profile
```

`make template` also puts the template into the `templates` pool CAPMOX clones from and writes
`capi_template_vm_id = 9001` into `terraform.tfvars`. (`make up` runs template + cluster in one go.)

**Check:** `kubectl get nodes` shows `lab-control-plane-…` as `Ready`. If not:
[infra/capi/README.md → Common problems](../infra/capi/README.md#common-problems).

---

## 7. ArgoCD and the platform

ArgoCD reads your repo with a GitHub App (read-only, installed on this one repo).

1. 🌐 GitHub → Settings → Developer settings → GitHub Apps → **New GitHub App**:
   - Homepage URL: your repo URL. **Webhook: off.**
   - Repository permissions: **Contents: Read-only**, **Pull requests: Read-only** (Metadata is added
     automatically).
   - Create it, note the **App ID**, then *Generate a private key* (a `.pem` downloads).
   - *Install App* → only this repository. The number at the end of the installation page's URL is the
     **installation ID**.
2. 🖥 Install the platform (or put the three values into a `.env` file at the repo root, gitignored):
   ```bash
   make platform GITHUB_APP_ID=<id> GITHUB_APP_INSTALLATION_ID=<number> GITHUB_APP_KEY=~/Downloads/<key>.pem
   ```
   It installs ArgoCD, writes the repo/CSI/Tailscale credentials into the cluster, applies the root app
   and prints how to log in to ArgoCD.
3. Wait for the sync. The platform comes up in waves ([platform/README.md](../platform/README.md));
   10–20 minutes on the first run.
   ```bash
   kubectl -n argocd get applications -w
   ```

**Check:** all applications `Synced` / `Healthy`, except the `example-*` ones (no image yet), and
`https://argocd.<tailnet>.ts.net` opens.

---

## 8. Secrets a person provides

The cluster pulls images from GHCR with a token you create:

1. 🌐 GitHub → Settings → Developer settings → Personal access tokens → **Tokens (classic)** → scope
   **`read:packages` only**.
2. 🖥 `make secrets` — asks for anything missing (the token at a hidden prompt) and writes it into the
   cluster's `secrets` vault; External Secrets copies it to every project namespace.

---

## 9. First deploy

🖥 Change something in the example and push to `dev`:

```bash
sed -i.bak 's/Hello from dev/Hello from my homelab/' projects/example/envs/hello/dev.yaml && rm projects/example/envs/hello/dev.yaml.bak
git commit -am "Say hello" && git push
```

What happens ([how-it-works.md → A deploy](how-it-works.md#2-a-deploy)):

1. GitHub Actions tests, scans and builds `app/example/hello`, signs the image with cosign and pushes it
   to `ghcr.io/<github-user>/homelab-platform/hello`.
2. CI writes the new tag + digest into `projects/example/envs/hello/dev.yaml` and commits it.
3. ArgoCD sees the commit and rolls the Deployment out; the admission policies and the signature check
   let it in.

**Check:**

```bash
kubectl -n example-dev get pods
curl https://hello-dev.<tailnet>.ts.net/
```

For prod, merge `dev` into `main` (a PR if you protected `main`); prod answers at
`https://hello.<tailnet>.ts.net`.

---

## 10. Look around

| What | Where |
|---|---|
| Deployments, sync state | `https://argocd.<tailnet>.ts.net` |
| Live nodes, pods, logs, events (read-only) | `https://headlamp.<tailnet>.ts.net` — `make headlamp-token` |
| Dashboards | `make grafana` → `http://localhost:3000` |
| Logs (LogsQL) and metrics | vmui, see [how-it-works.md](how-it-works.md#3-a-log-line) |
| Which version runs where | `make versions` |

Then try the "break it on purpose" exercises in
[how-it-works.md](how-it-works.md#exploring-on-your-own).

---

## 11. Enforce the firewall

Once everything works over Tailscale:

1. 🌐 Proxmox UI → Datacenter → Firewall: read the generated rules.
2. 🖥 Set `firewall_enabled = true` in `terraform.tfvars`, then `make plan && make proxmox`.
3. 🖥 `make node-firewall` — turns the VM firewall on for the nodes; it tests access before and after
   and rolls back by itself if something breaks.

If you ever lock yourself out: on the host's physical console run `pve-firewall stop`.

---

## 12. Optional extras

| Want | Do |
|---|---|
| **Prod on the internet** at your own domain, still no open port | Cloudflare tunnel + WAF: [infra/cloudflare/README.md](../infra/cloudflare/README.md), [ADR-0028](adr/0028-public-domain-cloudflare-tunnel.md) |
| **Separate prod nodes** with autoscaling (needs ~20 GB RAM) | [runbooks/prod-nodes.md](runbooks/prod-nodes.md), [ADR-0029](adr/0029-prod-worker-pool.md) |
| **A database** for your service | `database.enabled: true` in `tenant.yaml`, [ADR-0023](adr/0023-postgres-and-prisma.md) |
| **PR previews** | `previews.enabled: true` + `previewHost` on the service; set the repo variable `TAILNET_DOMAIN` for the PR comment link |
| **Save RAM** when idle | `make monitoring STOP=1` (~1 GB freed) |

---

## 13. Your own project

Copy `projects/example` and `app/example/hello`, rename, push — no workflow, platform or chart file
changes. Step by step: [projects/README.md](../projects/README.md#adding-a-new-project).

---

## When something goes wrong

| Symptom | First look |
|---|---|
| `kubectl` hangs | Tailscale on? `tailscale status`, route `10.10.1.0/24` approved and accepted |
| `make plan` fails on TLS | Step 2's certificate: `curl https://pve.<tailnet>.ts.net:8006/` |
| A VM never becomes a node | [infra/capi/README.md → Common problems](../infra/capi/README.md#common-problems) |
| An ArgoCD app stays OutOfSync | `kubectl -n argocd describe app <name> \| tail -30` |
| Pod in `ImagePullBackOff` | No image yet (CI not run) or `make secrets` not done: `kubectl -n <ns> describe pod <pod>` |
| Pod rejected at admission | The message names the policy: [platform/policy/README.md](../platform/policy/README.md) |
| PVC `Pending` | [platform/storage/README.md](../platform/storage/README.md#verification) |
| The site is unreachable | [runbooks/site-unreachable.md](runbooks/site-unreachable.md) |

Starting over: [infra/capi/README.md → Deleting the cluster](../infra/capi/README.md#deleting-the-cluster),
then `make destroy`.
