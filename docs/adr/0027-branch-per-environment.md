# ADR-0027 — One environment per branch: `dev` branch → dev, `main` → prod

**Status:** accepted. Replaces ADR-0018's "main → dev/test, promote → prod" flow.

## Context
Until now every push to main built the images and updated **dev**; prod moved with a manually run
`promote.yml`. The wish: development happens on a `dev` branch and a push there only touches the dev
environment; a push to main creates and updates prod.

## Decision
- **Two long-lived branches.** `dev` branches off main. Daily work happens on `dev`; when ready, `dev` is
  merged into `main` (PR or merge).
- **An environment says which branch it tracks in `tenant.yaml`** (`environments.<env>.targetRevision`).
  Example project: `dev` → `dev`, `prod` → `main`. That environment's ArgoCD Applications read their
  values files (`envs/<service>/<env>.yaml`) from that branch, so a bot commit on dev can never move prod.
- **CI (`ci.yml`) runs on both branches** and bumps only the files of the environments tracking its own
  branch: `dev.yaml` on dev, `prod.yaml` on main. `.github/scripts/services.sh --revision <file>` reads
  from `tenant.yaml` which branch a file belongs to; no environment name is hard-coded in the workflow.
- **Only on main:** the `v<version>` Git tag, the GitHub Release and the chart `appVersion`. Writing
  `appVersion` on both branches would conflict on every dev → main merge.
- **The signature policy** (`platform/image-policies/ci-signed.yaml`) accepts both `ci.yml@main` **and**
  `ci.yml@dev` signatures. In sigstore every ClusterImagePolicy matching an image must pass, so a separate,
  narrower policy for prod is not possible. That prod only runs main images is guaranteed by Git:
  only `ci.yml` on main writes `prod.yaml`, and the rollback tool `promote.yml` verifies the
  `ci.yml@main` identity itself.
- **`promote.yml` is now the rollback tool:** it moves prod back to a version built earlier on main.
  The next push to main moves prod forward again.
- **Registry cleanup** keeps the tag each environment runs right now (the env files of both branches are
  read), so a few pushes on one branch cannot delete the image the other branch runs.
- **PRs** can target both `main` and `dev`; the shared checks run on both.

## Consequences
- Order matters: a prod database needs its password in the vault **before** it is first created
  (`make db-password ENV=prod PROJECT=<project>`). Then push main, then push `dev`. While the `dev` branch
  does not exist on GitHub, the dev Applications fail with "unable to resolve dev".
- Every push to main changes prod; prefer a `dev` → `main` PR over pushing main directly (required once
  `.github/rulesets/main.json` is applied).
- dev and prod images build the same code separately (the merge commit differs). We chose this over
  "build once, promote everywhere": the prod image's identity is always `ci.yml@main`.
