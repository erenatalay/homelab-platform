# JSON schemas for `make capi-check`

The public CRD catalog kubeconform reads doesn't have the cluster-api-k3s kinds,
so their schemas are generated from the provider's own CRDs (release
`CAPI_K3S_VERSION` in `../bootstrap.sh`) and kept here. Every object gets
`additionalProperties: false`, so a mistyped field fails the check the same way
`kubeconform -strict` does for built-in kinds.

Regenerate after bumping the provider: take `openAPIV3Schema` of the `v1beta2`
version of `KThreesControlPlane` and `KThreesConfigTemplate` from
`bootstrap-components.yaml` / `control-plane-components.yaml` of that release.
