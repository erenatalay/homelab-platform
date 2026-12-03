# ADR-0018 — test and prod are back: dev → test → prod, manual promotion to prod

**Status:** accepted, later changed by [ADR-0027](0027-branch-per-environment.md) (one environment per
branch, no test). Replaced a one-day "dev only" decision (the old ADR-0017, removed); PR previews
stayed off.

## Context
ADR-0017 had removed test and prod because they had never run. Once CI produced a real version
end-to-end, a rehearsal environment and a separate prod were wanted. The cluster was still a single
node ([ADR-0015](0015-single-node.md)); measured: ~4.9 GB in use, ~1.3 GB free.

## Decision

| | dev | test | prod |
|---|---|---|---|
| Namespace | `<project>-dev` | `<project>-test` | `<project>-prod` |
| Address (tailnet only) | `<svc>-dev.<tailnet>.ts.net` | `<svc>-test.<tailnet>.ts.net` | `<svc>.<tailnet>.ts.net` |
| How a version arrives | push to `main` → CI | push to `main` → CI (same as dev) | **by hand**: Actions → `promote` |
| Tier / PSA / policy | nonprod / baseline / audit | nonprod / restricted / enforce | prod / restricted / enforce |

- **The promotion gate is `promote.yml`.** It checks that the image is in the registry and was
  signed by `ci.yml@main` (`cosign verify`), then changes only the tag in `prod.yaml`. ArgoCD autoSync
  is **on** in prod: the workflow already is the gate; a second manual Sync would be a second button
  to forget. Rollback: run `promote` again with the earlier version.
- **Sized like dev, not like a real prod.** One replica per service, no HPA (on one node it only
  stacks pods on the same machine). Measure the extra load: `kubectl top pods -A`.
- **Private GHCR packages:** the kubelet pulls with the `ghcr-pull` Secret (chart:
  `image.pullSecrets`). The Secret is not in Git; `make ghcr-secret` reads a `read:packages` token
  from a hidden prompt and External Secrets copies it to every project namespace.
- **Cleanup protects prod:** `ci.yml` keeps the last 5 images per service; the tag prod is running
  right now is read from `prod.yaml` and always kept.

## Consequences
- If the node fills up, nonprod waits first (PriorityClass), not prod.
- prod is also reachable from the tailnet only; going public is a separate decision (domain,
  certificate, authentication — later ADR-0028).
- When the token expires, pods that restart get `ImagePullBackOff` (401): run `make ghcr-secret`
  again with a new token.
