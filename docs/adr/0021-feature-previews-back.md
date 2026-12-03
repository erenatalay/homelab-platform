# ADR-0021 — Feature previews are back: an address per PR number

**Status:** accepted. Reverses "PR previews off" (the old ADR-0017, removed). Off by default per
project (`previews.enabled` in `tenant.yaml`).

## Decision
Every PR **labelled `preview`** gets its own environment:

    PR #12 gets the `preview` label → namespace <project>-pr-12 (quota, secrets, 1 Gi disk on the HDD)
                   → the project's services, image pr-12-sha-<head sha>
                   → https://<previewHost>-12.<tailnet>.ts.net   (tailnet only)
    new push       → the image tag changes → redeploy
    PR closed      → the Applications, namespace and disk are deleted

- **`pr.yml`** only builds the image (with the Trivy gate) and comments the link on the PR. It never
  touches the cluster.
- **ArgoCD** discovers PRs through the GitHub App (written by `make platform`; the same App as repo
  access: this repo only, read-only). The tenant chart renders the ApplicationSet:
  `k8s/tenant/templates/previews.yaml`.
- **Security:** sources are pinned to the default branch, not the PR's branch (a PR's chart cannot
  write resources into the cluster); images are only built for PRs from this repo, fork PRs get none.
- **Secrets** are generated with External Secrets like any other environment (ADR-0019); `ghcr-pull` too.

## Deliberate trade-offs
- **No signature verification in preview namespaces.** The images are unsigned (throwaway) and their
  tags change on every push; policy-controller would rewrite the tag to a digest and ArgoCD would revert
  it forever. Protection: only PRs from the same repo build images, and the Trivy gate applies.
- **Opt-in by label, not automatic.** The first version gave every open PR an environment; with 14 open
  PRs it asked for ~2 GB in a minute and node memory went to 105 % (the point where the VM's processes
  get killed). The root cause was the "every PR" design. Now both the image build in `pr.yml` and the
  ApplicationSet only handle PRs labelled `preview`. Each preview costs ~150 MB (app + Tailscale proxy
  ~50); more than 2–3 at a time is not recommended on one node. Images are also only built for labelled
  PRs (the GHCR 500 MB quota).
- **Chart/values changes are not previewed** (sources are pinned); only application code.
- **Image cleanup:** `pr-*` images are outside the "newest 5" count and deleted after 14 days
  (`ci.yml` `cleanup`). Otherwise PR images would push dev's image out of the top 5.
- Previews start with empty data; no prod data is copied.
