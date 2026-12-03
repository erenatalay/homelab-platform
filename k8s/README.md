# k8s/ — two charts

There is NO project data here. There are two general-purpose charts; projects give them values under
`projects/<name>/`.

| Chart | For | What it produces |
|---|---|---|
| `chart/` | **one service** | Deployment, Service, Ingress + Traefik Middlewares, HPA, PDB, NetworkPolicy, ServiceAccount, ServiceMonitor, migration Job |
| `tenant/` | **one project** | Namespaces, quota, LimitRange, AppProject, RoleBindings, ArgoCD Applications, (optionally) a database |

```
chart/
  templates/
    _podspec.tpl            the pod definition
    deployment.yaml
    ingress.yaml            Ingress (Traefik) + rate limit / body size Middlewares
    serviceaccount.yaml     an identity per workload, no token mounted
    networkpolicy.yaml      default-deny ingress + egress
    ...
tenant/
  templates/
    namespaces.yaml     a namespace per environment + PSA + quota + LimitRange
    appproject.yaml     the project's ArgoCD boundary
    rbac.yaml           bindings for the <team>-developer group
    applications.yaml   an Application per service × environment
    app-secrets.yaml    generated keys + the GHCR pull credential (ExternalSecret)
    database.yaml       a CNPG cluster per environment + NetworkPolicy + password ExternalSecret
    previews.yaml       PR previews (ApplicationSet), if previews.enabled
```

## Why two charts

The service chart knows how **one workload** runs. The tenant chart knows how **one project** exists in
the cluster. Merging them would mean touching namespace and quota templates every time you add a
service.

The tenant chart does not call the service chart directly — it generates ArgoCD `Application`s instead.
So every service syncs separately, rolls back separately and shows up separately in the ArgoCD UI.

## Differences between environments live only in `projects/*/envs/`

There is no `if` on the environment in the chart. If environment differences leak into templates, "why
does it work in dev but not in prod" turns into reading templates.

```bash
diff projects/example/envs/hello/dev.yaml projects/example/envs/hello/prod.yaml
```

| | dev | prod |
|---|---|---|
| PSA | baseline | restricted |
| Admission policies | Warn + Audit | Deny |
| Signature verification (policy-controller) | yes | yes (+ `promote.yml`) |
| Released by | push to `dev` | push to `main` |
| Developer permissions | edit | read-only |

Each project defines its own environments in `tenant.yaml` (a `test` environment works the same way) —
[projects/README.md](../projects/README.md).

## Common commands

```bash
make render SVC=hello ENV=dev     # what gets produced
make tenant-check                 # tenant charts + schema
make versions                     # which version runs in which environment
make lint                         # render everything + validate
```
