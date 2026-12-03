# Runbook — SiteUnreachable

**Alert:** the blackbox probe cannot reach the site from outside.
**Impact:** users cannot reach the site. In-cluster dashboards are most likely **green**.

That is exactly the value of this alert: every other measurement is taken from inside the cluster and
cannot see the outside path. When this one is red, the problem is almost never the app.

## Follow the path end to end — in order

Each step assumes the previous one; do not skip.

### 1. Does DNS point at the right place (10 s)

```
dig +short <service>.<tailnet>.ts.net
make lb-ip                         # the LoadBalancer IP of the Traefik Service
```

For the Traefik path both must be `10.10.1.200`. The address is fixed in the Traefik Service's
`kube-vip.io/loadbalancerIPs` annotation (`platform/ingress/traefik.yaml`). If they differ, the DNS
record is wrong. For the public domain, the path is the Cloudflare tunnel: check
`kubectl -n public-tunnel get pod` and the tunnel's status in the Cloudflare dashboard.

### 2. Did the Service get an IP

If `EXTERNAL-IP` is `<pending>`, the problem is before the ingress, in kube-vip:

```
kubectl -n kube-system get svc traefik
kubectl -n kube-system get pods -l app.kubernetes.io/name=kube-vip -o wide
kubectl -n kube-system logs ds/kube-vip --tail=50 | grep -i -E "service|10.10.1.200"
```

Two common causes:
- **The annotation is missing or wrong.** k3s' servicelb is off and there is no IP pool controller:
  only the annotation names the IP.
  `kubectl -n kube-system get svc traefik -o jsonpath='{.metadata.annotations}'`
- **kube-vip is not running.** The DaemonSet runs on the control plane only. The same pod holds the API
  VIP (10.10.1.5); if that is gone too, `kubectl` does not answer either — from the Proxmox host:
  `ssh root@<node-IP> crictl ps | grep kube-vip`.

### 3. Is the IP really announced on the network

From the Proxmox host (the VMs' gateway):

```
ip neigh show 10.10.1.200        # the control plane VM's MAC should show up
ping -c2 10.10.1.200
```

No MAC means kube-vip does not answer ARP (look for `svc_enable`, `vip_arp` in its log).

If you cannot reach it from the tailnet the problem may not be kube-vip — check the route:

```
tailscale status | grep pve      # is the subnet router there
# on the Proxmox host:
tailscale status --json | jq '.Self.PrimaryRoutes'
```

### 4. Does the client IP arrive intact

No PROXY protocol; kube-vip L2 + `externalTrafficPolicy: Local` keeps the client IP. If every request
in the access log comes from the same IP:

```
kubectl -n kube-system get svc traefik -o jsonpath='{.spec.externalTrafficPolicy}{"\n"}'
# Must be `Local`. With `Cluster`, kube-proxy SNATs and destroys the IP —
# and the rate limit counts everyone as one client.
```

Source: `platform/ingress/traefik.yaml`.

### 5. Is the TLS certificate valid

```
kubectl -n <project>-<env> get certificate
kubectl -n <project>-<env> describe certificate <name> | tail -20
echo | openssl s_client -connect <host>:443 -servername <host> 2>/dev/null | openssl x509 -noout -dates
```

`Ready: False` means cert-manager could not finish validation. The usual cause for HTTP-01: the
temporary Ingress for the challenge is not reachable from outside — so one of steps 1–4 is already
broken. For DNS-01 check the `cert-manager/cloudflare-dns01-token` Secret.

### 6. Is there an Ingress rule

```
kubectl -n <project>-<env> get ingress
kubectl -n <project>-<env> describe ingress <service> | tail -15
```

An empty `Address` means no controller picked the Ingress up: `ingressClassName` may be wrong.

### 7. Is the app really up

If you got this far the problem is probably not the app, but still:

```
kubectl -n <project>-prod get pods
kubectl -n <project>-prod port-forward svc/<service> 8080:80 &
curl -s localhost:8080/healthz
```

If that works the app is fine; the problem is definitely on the outside path.

## Quick workaround

If the root cause takes long and the outage continues: the nodes' own addresses are closed to the
outside, so pointing DNS at them is **not** a fix. Try, in order:

```
# 1) Restart Traefik
kubectl -n kube-system rollout restart deploy traefik

# 2) Restart kube-vip — triggers a fresh ARP announcement.
#    CAREFUL: the same pod holds the API VIP (10.10.1.5); kubectl will not answer for a few
#    seconds. Both come back together once leader election finishes.
kubectl -n kube-system rollout restart ds kube-vip
```

Deleting and recreating the Service does not change the IP here (the address is fixed in the
annotation), so it is not a "last resort" either: k3s' helm-controller manages the Traefik Service and
recreates it anyway.

## Closing

Write down which step broke under `docs/postmortems/`. Update the order of this runbook from real
incidents.
