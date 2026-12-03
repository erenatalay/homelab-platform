# ADR-0019 — Security hardening: secrets through ESO, signature verification in the cluster, a security gate, remote state, node firewall

**Status:** accepted. Brings back the External Secrets decision of [ADR-0005](0005-secret-external-secrets.md)
in a single-node-friendly form.

## Context
With three environments up (ADR-0018), the honest answer to "is this industry standard?" left five
gaps: secrets were made by hand with `kubectl create secret`; signatures were verified only in
`promote.yml`, not in the cluster; Trivy stopped nothing; the Terraform state was a plain file on a
laptop (with Proxmox tokens inside); the Proxmox firewall was off and the node rules had never been
active. The constraint: one node, memory ~88 % full.

## Decision

### 1. Secrets: External Secrets Operator, an in-cluster vault
- Each environment's Secrets live in Git as **definitions** (`k8s/tenant/templates/app-secrets.yaml`);
  their values are not in Git.
- **Random keys** (cookie secrets, internal keys) are generated **once** per environment by ESO's
  `Password` generator (`refreshPolicy: CreatedOnce`). Nobody types them, nobody sees them.
- **The one value that comes from outside**, the GHCR token, lives in one place, the `secrets`
  namespace; `ClusterSecretStore vault` (Kubernetes provider) copies it to every environment as
  `ghcr-pull`. Rotation is one command: `make ghcr-secret`.
- The vault is open only to namespaces labelled `platform-lab.io/managed=true`; the reader account
  can only `get/list` in `secrets`, with a short-lived token (TokenRequest).
- **Why not Vault:** ~150 MB on a single node and an unseal on every restart. The vault backend is
  defined only in `platform/secrets/store.yaml`; moving to Vault or a cloud secret manager changes that
  one file, not a single ExternalSecret.
- ESO runs without its webhook (~60 MB saved); `make lint` does the schema validation before a commit.

### 2. Signature verification at admission: Sigstore policy-controller
- In every project namespace (dev included), `ghcr.io/your-github-user/homelab-platform/**` images
  are **rejected** unless they carry the keyless signature `ci.yml` makes on `main`/`dev`
  (`platform/image-policies`).
- **Images are deployed by digest** (`repo:1.0.50@sha256:…`). CI and `promote.yml` read the digest from
  the registry and write it next to the tag. Two wins: what runs is exactly what was signed; and the
  policy-controller's tag→digest mutation becomes a no-op — otherwise ArgoCD would see a diff on every
  sync and loop forever.
- **Why not Kyverno:** ~150–250 MB for the same job; policy-controller is ~50 MB.

### 3. Security gate
- **Image:** a fixable CRITICAL vulnerability fails the build → `release` does not run → the version
  goes to no environment, no Git tag is created, `promote.yml` rejects the untagged version.
- **Repo:** a leaked secret or a fixable CRITICAL dependency vulnerability fails `checks`.
- HIGH findings and misconfigurations are only reported. An accepted finding goes into `.trivyignore`
  **with an expiry date** (`exp:`).

### 4. Terraform state: HCP Terraform
Encrypted, locked, versioned state; runs stay on your machine (**Execution Mode: Local**), because
Proxmox is only reachable over the tailnet. The organization name comes from the Keychain
(`TF_CLOUD_ORGANIZATION`).

### 5. Firewall
- **Host:** enforced (`firewall_enabled = true`).
- **Nodes:** the rules were fixed. Three bugs: tailnet traffic is SNATed at the subnet router and
  arrives from `10.10.1.1`, so "source tailnet" rules never matched; there was no rule for the Traefik
  VIP (80/443); `ipfilter` dropped kube-vip's extra addresses (`.5`, `.200`). Now the management
  source is `vnet-gw`, node-to-node traffic is the `+cluster-nodes` ipset (gateway excluded), and
  `ipfilter` is off.
- **The CAPMOX gap:** CAPMOX cannot set `firewall=1` on the NIC; without that flag VM rules filter
  nothing. `make node-firewall` turns it on for running nodes, tests access before and after, and rolls
  back on failure. Run it again after CAPI creates a new node.

## Consequences
- The admission webhook has `failurePolicy: Fail`: if policy-controller is down, no new pod starts in
  project namespaces (running ones are unaffected). When the node restarts, apps come up after the
  webhook. In an emergency set `mode: warn` in `ci-signed.yaml` (one commit).
- A new environment's secrets arrive with its namespace; no manual step.
- Extra memory ~110 MB (ESO ~60, policy-controller ~50).
- Still open: the Tailscale ACL is not managed by Terraform by default (`manage_tailscale_acl = false`;
  it would overwrite your policy). Whoever is on the tailnet can reach the VNet; the ACL decides who
  gets on it.
