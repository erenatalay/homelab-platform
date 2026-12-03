# Runbook — CNI migration: flannel → Cilium (in place)

ADR-0025. **Only for an existing cluster that still runs flannel.** A cluster created from this repo
already gets Cilium (`infra/capi/cluster.yaml`).

Swaps the network plugin of a single-node k3s cluster **without rebuilding it**: etcd, PVCs and secrets
stay. Outage: about 5–10 minutes for the apps.

**The rule up front:** if it goes wrong, the cluster network is cut. So every step has a check and a
rollback. Stop at a step whose check fails. Every command runs in the Proxmox host's shell
(`ssh root@pve`); no SSH into the VM is needed, `qm guest exec` (QEMU guest agent) is used. `<vmid>` is
the control plane VM's ID (`qm list`).

## 0. Measured in the rehearsal (laptop, `make cilium-rehearsal MODE=kubeproxy`)
Cilium next to kube-proxy, with the same values file and the same NetworkPolicy pattern: **11/11**.
`podSelector` egress rules through a Service work, the API server (`ipBlock` ClusterIP) and the node IP
(`policyCIDRMatchMode: nodes`) are reachable, everything outside the allowlist is blocked, Hubble writes
`POLICY_DENIED` flows to stdout. **The rehearsal cannot prove:** k3s' CNI directories (kind differs), the
interaction with kube-vip, real memory use. The pre-checks below measure those.

## 1. Prerequisites (do not start without all of them)

| # | Prerequisite | How to check |
|---|---|---|
| 1 | ≥ 700 MiB free memory (Cilium wants ~300–500 MiB). Grafana off: `make grafana STOP=1` | `kubectl top node` → memory ≤ 88 % |
| 2 | Tailscale on, `kubectl get nodes` works | `kubectl get nodes` |
| 3 | **Backups:** etcd snapshot + PostgreSQL dumps | Section 2 |
| 4 | **CNI directories verified** | Section 3 |
| 5 | ArgoCD apps `Synced`, `Healthy` | `kubectl -n argocd get applications` |
| 6 | A fallback access path: Proxmox UI (`https://<proxmox-lan-ip>:8006`) → the VM → Console | Open it in a browser; does the console open |
| 7 | You are on the home LAN or can reach the console (to get into the VM if the tailnet drops) | — |

## 2. Backups

```bash
# etcd snapshot (on the node, with k3s' own tool)
qm guest exec <vmid> -- k3s etcd-snapshot save --name before-cilium
qm guest exec <vmid> -- k3s etcd-snapshot ls
```

PostgreSQL dumps (on your laptop; they may contain personal data — never share them, never commit them):

```bash
mkdir -p ~/platform-lab-backup/$(date +%F) && cd ~/platform-lab-backup/$(date +%F)
kubectl -n <project>-dev exec <project>-db-1 -c postgres -- pg_dump -Fc -U <project> <project> > db-dev.dump
ls -la
```

Every file must be larger than zero. User and database default to the project name
(`k8s/tenant/templates/database.yaml`: `dbOwner`, `dbName`).

## 3. Verify the CNI directories (read-only)

k3s hands containerd its CNI config and binary directories from its own paths. Where Cilium writes must
be **the same**, or pods end up without a network. The rehearsal cannot check this.

```bash
qm guest exec <vmid> -- grep -E 'bin_dir|conf_dir' /var/lib/rancher/k3s/agent/etc/containerd/config.toml
qm guest exec <vmid> -- ls /etc/cni/net.d /var/lib/rancher/k3s/agent/etc/cni/net.d
```

Decision:
- `conf_dir = "/etc/cni/net.d"` and `bin_dir = "/opt/cni/bin"`: **change nothing**.
- Any other path (e.g. `/var/lib/rancher/k3s/agent/etc/cni/net.d`, `/var/lib/rancher/k3s/data/cni`): add
  it as `cni.confPath` and `cni.binPath` to `platform/cilium/helmchart.yaml`, update the copy in
  `cluster.yaml` (`make network-check` checks they match), push, **and migrate only after that fix**.

## 4. The switch (maintenance window)

Before the window: open a page in dev, note prod's `/readyz` (200). `platform/cilium/` is not an ArgoCD
app yet.

**4.1 Write the k3s flags** (flannel and the embedded NetworkPolicy controller off; not applied yet):

```bash
qm guest exec <vmid> -- bash -c 'mkdir -p /etc/rancher/k3s/config.yaml.d && printf "flannel-backend: none\ndisable-network-policy: true\n" > /etc/rancher/k3s/config.yaml.d/10-cilium.yaml && cat /etc/rancher/k3s/config.yaml.d/10-cilium.yaml'
```

**4.2 Hand Cilium over as a HelmChart object** (on your laptop; k3s' helm-controller installs it):

```bash
kubectl apply -f platform/cilium/helmchart.yaml
```

**4.3 Restart k3s** (the flags take effect now; the node is `NotReady` for a few minutes):

```bash
qm guest exec <vmid> -- systemctl restart k3s
```

**4.4 Wait for Cilium** (kubectl may not answer for 1–2 minutes; retry):

```bash
kubectl -n kube-system get pods -l k8s-app=cilium -w
```

Continue once `cilium-...` is `1/1 Running` and `cilium-operator` and `hubble-relay` are `Running`.
**If it does not come up within 10 minutes, stop:** rollback in section 6. Why:
`kubectl -n kube-system logs ds/cilium -c cilium-agent | tail -30`.

**4.5 Reboot the node** (every pod is recreated on the new network; old flannel pods are cleaned up):

```bash
qm reboot <vmid>
```

**4.6 Wait and check** (5–8 minutes):

```bash
kubectl get nodes
kubectl get pods -A | grep -vE 'Running|Completed'
```

## 5. Verification

| Check | Command | Expected |
|---|---|---|
| Node | `kubectl get nodes` | `Ready` |
| Cilium | `kubectl -n kube-system get pods -l k8s-app=cilium` | `Running`, few restarts |
| Apps | your service's `/readyz` | 200 |
| ArgoCD | `kubectl -n argocd get applications` | same as before |
| Egress policies | `kubectl get networkpolicy -A \| grep egress` | the platform + app policies are in place |
| Tunnel | `kubectl -n public-tunnel get pods` | `Running` |
| ESO | `kubectl get externalsecret -A` | all `SecretSynced` |
| Monitoring | the `up` query | every target up |
| DNS | `dig +short api.lab.internal @10.10.1.53` | `10.10.1.5` |
| Hubble | `kubectl -n kube-system logs ds/cilium -c cilium-agent \| grep '"flow"' \| tail -3` | flow lines |
| Memory | `kubectl -n kube-system top pod -l k8s-app=cilium`, `kubectl top node` | agent under its limit; node < 95 % |

If a policy stops a component from talking, the symptom is a timeout; **now the reason is visible**:

```bash
kubectl -n kube-system logs ds/cilium -c cilium-agent --tail=2000 | grep '"verdict":"DROPPED"' | tail -5
```

`source.pod_name`, `destination.pod_name` and `drop_reason_desc` tell which rule is missing.

## 6. Rollback

**Cilium came up but misbehaves (during 4.4–4.6):**

```bash
kubectl delete -f platform/cilium/helmchart.yaml     # helm-controller removes Cilium
qm guest exec <vmid> -- rm /etc/rancher/k3s/config.yaml.d/10-cilium.yaml
qm guest exec <vmid> -- bash -c 'ip link delete cilium_host; ip link delete cilium_net; ip link delete cilium_vxlan; iptables-save | grep -iv cilium | iptables-restore; ip6tables-save | grep -iv cilium | ip6tables-restore'
qm guest exec <vmid> -- bash -c 'for f in /etc/cni/net.d/*.cilium_bak; do mv "$f" "${f%.cilium_bak}"; done'
qm reboot <vmid>
```

(Stopping k3s before the Cilium interfaces are deleted can cut the node's network; a warning from the k3s
docs.) Flannel comes back.

**If nothing works (last resort):** restore from the etcd snapshot:
`qm guest exec <vmid> -- k3s server --cluster-reset --cluster-reset-restore-path=/var/lib/rancher/k3s/server/db/snapshots/<before-cilium...>`
(`systemctl stop k3s` first). The PostgreSQL dumps (`pg_restore`) are the final safety net.

## 7. Hand it to ArgoCD (after a successful switch and a quiet day)

```bash
git mv platform/cilium/application.yaml platform/argocd/apps/cilium.yaml
```

Push. ArgoCD now keeps the `HelmChart` object in line with Git (no pruning). Also:
- The egress stage files need no change (they worked unchanged in the rehearsal).
- If you add nodes later, `cluster.yaml` already includes Cilium; open **4240/tcp** (Cilium health) and
  **4244/tcp** (Hubble peers) between nodes in the Proxmox firewall. Not needed on one node.

## 8. Known limits
- **Node addresses / management access are unaffected:** kube-vip, Tailscale and the Proxmox firewall do
  not depend on the network plugin.
- **`cluster.yaml` and the live object differ.** The repo file includes Cilium, the live
  `KThreesControlPlane` stays as it was (changing it makes CAPI create a second VM). The live object
  catches up at the next planned VM replacement (e.g. a RAM upgrade).

## 9. In the same window: the Proxmox memory balloon (while the VM is fully off)

The Proxmox UI may show the VM at ~99 % memory all the time (`balloon: 0`). That is not real usage:
without the balloon driver Proxmox looks at the QEMU process size on the host, and Linux does not give back
pages it touched. The real picture inside the VM is `free -m` → `available` and `kubectl top node`.

If the VM is fully shut down anyway (a RAM upgrade, a planned restart), turn it on once:

```bash
# In the Proxmox shell. Value = the VM's memory (min = max): the host must not shrink the VM under pressure.
qm config <vmid> | grep -E '^(memory|balloon)'
qm set <vmid> --balloon <same number as memory>
qm shutdown <vmid> && qm start <vmid>            # a reboot is not enough, it needs a full stop
```

Afterwards the UI's "Memory usage" drops to the in-VM usage. `lsmod | grep virtio_balloon` should list it.

- **`balloon` must NEVER be smaller than `memory`.** Otherwise the host reclaims the VM's memory under
  pressure and k3s goes OOM.
- It is not in the template (`build-template.sh`): the template starts with `--memory 1024`; if clones
  inherited the balloon, an 8 GB VM could be squeezed down to 1 GB. Set it after the VM is up, by hand or
  through CAPMOX with the same value as `memoryMiB`.
