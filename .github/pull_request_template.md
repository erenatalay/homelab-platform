## What changes, and why

<!-- One or two sentences. If it records a decision, link the ADR: docs/adr/00NN-*.md -->

## How I verified it

- [ ] `make lint` is green (includes the address plan check: `make network-check`)
- [ ] I looked at `make render SVC=… ENV=…` for the changed service/environment

## If infrastructure changes (`infra/`, `platform/`, firewall, network)

- [ ] If `infra/proxmox` changed, the `make plan` output is below. CI only validates/lints; a real
      plan needs access to Proxmox over the tailnet and the state is not remote yet.
- [ ] The plan has no `destroy` or `must be replaced` — or the reason is explained
- [ ] If the change can cut access (firewall, egress, DNS), the way back is written down
- [ ] Memory: for a new component, the estimated/measured memory and `kubectl top node`

<details><summary>make plan output</summary>

```
(paste here)
```

</details>
