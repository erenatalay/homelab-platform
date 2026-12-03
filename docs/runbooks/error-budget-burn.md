# Runbook — ErrorBudgetBurnFast / ErrorBudgetBurnSlow

**Alert:** the error budget burns fast (14.4× the SLO over both the 5m and 1h windows).
**Impact:** a measurable share of user requests gets 5xx.

## 1. Confirm (1 min)

Is the alert real, or are the metrics broken?

```
kubectl -n <project>-prod get pods -l app.kubernetes.io/name=<service>
kubectl -n monitoring port-forward svc/vmsingle-vm 8428:8428   # http://localhost:8428/vmui
```

In vmui (PromQL works there too):

```
sum(rate(http_requests_total{status=~"5..", route!=""}[5m]))
  / sum(rate(http_requests_total{route!=""}[5m]))
```

If the denominator is near 0 there is no traffic — the ratio is meaningless and the alert is wrong.

## 2. Which route is broken

```
topk(5,
  sum by (route, status) (rate(http_requests_total{status=~"5.."}[5m]))
)
```

## 3. Read the logs

VictoriaLogs (`kubectl -n monitoring port-forward svc/vlsingle-vm 9428` →
http://localhost:9428/select/vmui):

```
{kubernetes.pod_namespace="<project>-prod"} kubernetes.pod_labels.app.kubernetes.io/name:=<service> level:=error
```

## 4. Did a new deploy trigger it

```
kubectl -n <project>-prod rollout history deployment/<service>
```

If the alert started with the last deploy, **roll back first, investigate later**: run the `promote`
workflow (Actions → promote) with the previous version. That writes the old tag to
`projects/<project>/envs/<service>/prod.yaml` on main and ArgoCD applies it.

A `kubectl rollout undo` is reverted by ArgoCD's `selfHeal` within minutes; Git is the only durable
rollback. Which version were we on? `git log -p projects/<project>/envs/<service>/prod.yaml` or the
Releases tab.

## 5. Common causes

| Symptom | Likely cause |
|---|---|
| 5xx + OOMKilled | memory limit too low → raise it, look for a leak |
| 5xx + failing readiness | a dependency is down (DB/upstream) |
| 5xx only on new pods | bad release → roll back |
| 5xx sudden and total | broken ConfigMap/Secret → `kubectl describe pod` |

## 6. Closing

When it is over: how much budget was spent, and what changes so it does not happen again? Write it
down under `docs/postmortems/`.
