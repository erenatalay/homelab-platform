# ADR-0023 — A PostgreSQL per environment (CloudNativePG), Prisma migrations in an init container

**Status:** accepted. Removes the "backend stays at one replica" constraint of
[ADR-0022](0022-prod-two-replicas-and-traefik.md) for apps whose state moves into the database.
In the boilerplate the database is **off** in the example project (`database.enabled: false` in
`projects/example/tenant.yaml`).

## Context
A backend kept its state in memory and wrote it to a single `state.json`. Two replicas each keep their
own memory, and the last writer wipes the other's data: so the backend had one replica and a restart
meant an outage.

## Decision
- **Every environment has its own PostgreSQL:** dev, prod and every PR preview (`<project>-db` in its
  own namespace). Deleting a preview deletes its data. No schema/data sharing between environments.
- **CloudNativePG**, **1 instance**, **no PgBouncer** (not needed: an app replica opens at most a few
  connections, `max_connections` 30 is plenty). Disk on `proxmox-disk` (HDD, ADR-0020).
- **Prisma** (pure-JS query compiler + the `pg` driver adapter, no Rust engine) for apps that use it.
  Migrations live in `prisma/migrations`, reviewed in Git.
- **Migrations run in the pod's init container** (`prisma migrate deploy`), not in the app: the CLI
  peaks at ~200 MB, which would sit on top of the app's memory limit. It retries until the database is
  ready; Prisma's advisory lock protects concurrent starts. The chart's `database.migrate` values turn
  this on (`k8s/chart/templates/_podspec.tpl`).
- **You set the password** (dev, prod): `make db-password ENV=<env>` asks with a hidden prompt and
  writes it to the vault (`secrets/db-<project>-<env>`); External Secrets copies it into the
  environment's namespace as `<project>-db-credentials` (basic-auth), CNPG uses it when it first creates
  the database (`bootstrap.initdb.secret`), and the app reads it on every start. The password never
  enters Git, a chat or shell history. PR previews are throwaway and use CNPG's random password.
- **The password is never embedded in a URL:** the chart passes `DB_USER`, `DB_PASSWORD`, `DB_HOST`…
  as separate variables; the app builds the connection itself and percent-encodes each part, so the
  password may contain any character. `DATABASE_URL` is still supported for local runs and tests.
- **Network:** in each namespace only the client pods listed in `database.clients` and `cnpg-system`
  reach the database (`<cluster>-allow` NetworkPolicy).
- **Admission policy:** `ghcr.io/cloudnative-pg/` is in `restrict-registries`. CNPG's bootstrap Job runs
  those images, and Jobs are checked.

## Setting the password yourself
Order matters, because CNPG reads the password only when it **first creates** the database:
1. `make db-password ENV=dev` (and `ENV=prod`), once, **before** the push that enables the database.
2. ArgoCD creates the database; without the Secret the `ExternalSecret` errors and the cluster is not
   created (the same as `ghcr-pull`: write to the vault first, it retries).
3. To move an **already created** database to your password, the cluster and its disk must be recreated
   (bootstrap cannot change later): `kubectl -n <project>-<env> delete cluster <project>-db` and
   `kubectl -n <project>-<env> delete pvc -l cnpg.io/cluster=<project>-db`. **Back up first if it has data.**
4. Changing it later: run `make db-password` again; the vault value changes and the `ExternalSecret`
   copies it. **CNPG keeps the role's bootstrap password**, so also run
   `ALTER ROLE <user> WITH PASSWORD '...'` inside the database, then check the app connects.

## Costs (measured)
- **Memory:** Prisma adds ~+50 MB RSS per app replica over raw `pg` (most of it the WASM compiler
  loaded on the first query). A database pod ~100–150 MB, the operator ~50 MB.
- **Image size:** the Prisma CLI (~44 MB) stays in the runtime image (the init container uses it).
- **One disk:** database and media on the HDD.

## What is not protected
**No backups by default.** CNPG's WAL archive and daily backup need an S3-compatible store that lives
OUTSIDE the cluster (`k8s/tenant/values.yaml`, `database.backup`). Until you add one, prod data is a
single PostgreSQL on a single disk. Cloudflare R2's free 10 GB is the shortest path.

## A bug found on the first sync: image webhook vs operator loop
The admission webhook that verifies signatures (ADR-0019) rewrites every image in labelled namespaces
to `tag@sha256:…`. CloudNativePG creates its pod with `postgresql:16.x`, the webhook adds
`…@sha256:`, the operator sees "a different image", deletes the pod and recreates it: an endless loop
(15 times in 10 minutes). Fix: the database image (`k8s/tenant/templates/database.yaml`) and the
operator's own image (`cnpg-operator.yaml`, injected into pods as `bootstrap-controller`) are **pinned
by digest**; with a digest already there, the webhook changes nothing. Take the new tag's digest when
upgrading. The same rule applies to any other operator-managed workload in these namespaces.
