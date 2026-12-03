# Access control (RBAC)

This directory answers "who can do what in the cluster". The Kubernetes default is too generous: anyone
who passes authentication can run pods with the `default` ServiceAccount, with no restriction at all.

## Model

There are three roles, all bound through **groups** — not users. Reason: when someone leaves, you do not
have to hunt down RoleBindings one by one.

| Role | dev | test | prod | Can read secrets |
|---|---|---|---|---|
| `<project>-developer` | edit | read-only | read-only | **no** |
| `oncall` | edit | edit | edit + exec | no |
| `platform-admin` | full | full | full | yes |

Even a developer is read-only in prod. Changes go through Git
([ADR-0001](../../docs/adr/0001-gitops-argocd.md)); ArgoCD's `selfHeal` undoes a `kubectl edit` anyway.
Granting the permission would only grant the right to make a change that gets rolled back.

The cluster-wide roles (`oncall`, `platform-admin`) live here; the per-project `<project>-developer`
bindings come from the tenant chart (`k8s/tenant/templates/rbac.yaml`).

## Why three permissions are kept apart

**No `secrets` read.** Whoever can read the secrets in a namespace owns everything in it — the database
password, API keys, tokens. Including secrets in a "read-only" role makes it no longer read-only.

**`pods/exec` is separate.** Exec does not write to the audit log what you ran inside the container; it
is also the easiest way to read secrets from environment variables. So only `oncall` has it, on purpose.

**`pods/portforward` is separate.** It bypasses NetworkPolicy entirely: it opens a tunnel straight to the
database. Needed in development, not in prod.

## Where identity comes from

k3s has no user management; identity is read from the client certificate. The certificate's `O`
(organization) field becomes the **group**, `CN` the user name.

```bash
# Issue a certificate for a developer (group: example-developer)
openssl req -new -key alice.key -out alice.csr -subj "/CN=alice/O=example-developer"
```

A real organisation connects OIDC instead (Keycloak, Google, Okta) and the group comes from the token's
`groups` claim. The known weakness of the certificate path: **it cannot be revoked.** It stays valid until
it expires, so issue short-lived ones.

## Verification — "is it really restricted"

Writing permissions is not enough, you have to try them:

```bash
# Can a developer read secrets in prod? Expect "no".
kubectl auth can-i get secrets -n example-prod --as-group=example-developer --as=alice

# Can they change a deployment in prod? Expect "no".
kubectl auth can-i update deployments -n example-prod --as-group=example-developer --as=alice

# In dev? Expect "yes".
kubectl auth can-i update deployments -n example-dev --as-group=example-developer --as=alice

# Can on-call exec in prod? Expect "yes".
kubectl auth can-i create pods/exec -n example-prod --as-group=oncall --as=alice
```

These checks are in `make rbac-test PROJECT=example`; run it whenever RBAC changes.

## What is DELIBERATELY not here

**No ServiceAccount for CI.** CI never touches the cluster — no `kubectl`, no kubeconfig, no cluster
credential. ArgoCD is the only thing that applies. That means a compromised GitHub Actions run does not
turn into direct cluster access. Reasoning: [ADR-0001](../../docs/adr/0001-gitops-argocd.md).
