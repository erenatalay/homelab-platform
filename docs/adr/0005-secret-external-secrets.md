# ADR-0005 — Secrets live in a vault and reach the cluster through External Secrets

**Status:** accepted. The vault part is superseded by [ADR-0019](0019-security-hardening.md): the
vault is now the `secrets` namespace read through the External Secrets Kubernetes provider
(`platform/secrets`), not HashiCorp Vault.

## Context
GitOps claims "everything in the cluster has a counterpart in Git". Secrets break that claim: a
plain `Secret` is only base64, not encrypted; it cannot go into Git.

Three options: plain Secrets (applied by hand), Sealed Secrets (the encrypted form goes into Git),
External Secrets (only the address goes into Git).

## Decision
External Secrets Operator in front of a secret store.

## Rationale
- **No secret in Git, only an address.** An `ExternalSecret` says "this key, at this path in the
  store". If the repo leaks, no secret leaks.
- **Rotation happens by itself.** `refreshInterval: 1h` — when the value changes in the store, the
  Kubernetes Secret follows. With Sealed Secrets rotation means re-encrypting and committing; in
  practice nobody does it.
- **No static token.** The operator authenticates with a Kubernetes ServiceAccount token that is
  short-lived and requested per sync.

## Counter-argument
Sealed Secrets is much simpler: one controller, nothing extra to run. For a small team it may well
be the right answer. External Secrets in front of a real Vault also means running that Vault, which
can become a single point of failure — one reason ADR-0019 moved the store into the cluster.

## Consequences
Database passwords are set by a person (`make db-password`) or generated in the cluster; they never
enter Git. Random app keys are generated per environment by the ESO password generator.
