# ADR-0014 — Moving to k3s, and the "minimum RAM when idle" design

**Status:** accepted — replaces the kubeadm providers of ADR-0013. Removes canary releases
(argo-rollouts). **The memory estimates were corrected by measurement in [ADR-0015](0015-single-node.md)**
(estimated platform ≤ 1.8 GB, measured ~3.1 GB); the autoscaler and worker groups were removed there too.

## Context
The Proxmox host had 12 GB of RAM; ~3 GB goes to Proxmox itself. Even with monitoring, logging,
Kyverno, argo-rollouts and CNPG off, the kubeadm cluster's control plane measured (`kubectl top`):

| Component | RAM |
|---|---|
| kube-apiserver | 1249 Mi |
| etcd + controller-manager + scheduler | ~195 Mi |
| Calico + kube-proxy + coredns | ~300 Mi |
| CAPI + CAPMOX + IPAM + cert-manager | ~290 Mi |
| ArgoCD | ~270 Mi |
| **Node total** | **2967 Mi / 3203 Mi allocatable (92 %)** |

The modules that were off (2–3 GB) fit on no node. And the nonprod worker group had min 1: two VMs
ran even when idle.

## Decision
1. **Distribution: k3s** (cluster-api-k3s bootstrap + control plane providers). API server,
   controller-manager, scheduler, kubelet, kube-proxy and the network policy controller in one
   process; embedded etcd. The Kubernetes API is the same — manifests, Helm charts, kubectl unchanged.
2. **One VM when idle.** The control plane is untainted and labelled `nonprod=true`; worker groups
   have `min 0`. A worker exists only when something does not fit.
3. **Heavy components go, or are swapped for what k3s ships:**

   | Old | New | Idle saving |
   |---|---|---|
   | kubeadm core + Calico | k3s (embedded etcd) | ~0.7–0.9 GB |
   | ingress-nginx ×2 (EOL March 2026) | Traefik ×1 (bundled with k3s) | ~200 MB |
   | MetalLB | kube-vip `svc_enable` (already running for the API VIP) | ~130 MB + per node |
   | metrics-server chart | bundled with k3s | — |
   | Kyverno | ValidatingAdmissionPolicy (inside the API server) | ~600 MB |
   | argo-rollouts | none (canary removed) | ~100 MB |
   | kube-prometheus-stack + Loki | VictoriaMetrics + VictoriaLogs | ~2 GB |

4. **`GOMEMLIMIT` on every Go process.** k3s (900 MiB), CAPI controllers (96 MiB). A soft limit: the
   process is not killed, GC runs more often near the limit. kubeadm's 1.25 GB API server was exactly
   the lack of this limit.
5. **An air-gapped template.** The k3s binary and images are in the VM template; a new node joins in
   ~1–2 minutes without going to the internet.

## Consequences
- **Lost:** kubeadm practice (`kubeadm init/join`, static pod manifests). The Kubernetes concepts and
  API are the same; a separate `kind` cluster is enough for kubeadm.
- **CAPI version pinned.** cluster-api-k3s still implements the v1beta1 provider contract, which
  newer CAPI releases drop. Do not upgrade CAPI before cluster-api-k3s moves to v1beta2.
- **The control plane does not show its own memory to pods.** k3s is not a pod; without
  `system-reserved: memory=1Gi` the scheduler places pods into k3s' memory and the kernel kills the
  whole control plane at once.
- **Image signatures are verified in CI, not only in the cluster.** VAP cannot verify signatures;
  `promote.yml` runs `cosign verify` before a deploy (the sigstore policy-controller was added later,
  ADR-0019).
- **Single control plane, single etcd** (unchanged). k3s takes an etcd snapshot every 12 hours.
