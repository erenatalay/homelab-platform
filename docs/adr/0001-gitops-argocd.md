# ADR-0001 — Deploy with GitOps, through ArgoCD

**Status:** accepted

## Context
Who applies a change to the cluster? Two options: CI runs `kubectl apply` itself (push), or a
controller in the cluster watches Git and applies it (pull).

## Decision
Pull-based GitOps with ArgoCD. CI only builds images and updates the tag in Git; it never touches
the cluster.

## Rationale
- **Auditability:** everything running in the cluster maps to a commit. "Who changed this, when,
  why" is answered by `git log`.
- **Drift protection:** if someone runs `kubectl edit` by hand, `selfHeal` reverts it. In a push
  model that change stays invisible until the next deploy.
- **Credential surface:** CI does not need cluster credentials. In a push model, owning the CI
  system means owning the cluster.

## Counter-argument
Pull slows deploys down (up to one sync interval) and ArgoCD itself is a component to maintain.
For a small team `kubectl apply` looks simpler — until three people apply different things at once.

## Consequences
`selfHeal` stays on everywhere, so manual changes are reverted. Whether prod syncs automatically
is set per environment in `projects/<project>/tenant.yaml` (`autoSync`).
