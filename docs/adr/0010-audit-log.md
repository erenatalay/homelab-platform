# ADR-0010 — API server audit log on, alerts from the monitoring stack

**Status:** accepted — **the transport and alert path changed** ([ADR-0014](0014-k3s-and-minimal-idle-ram.md)).
Instead of Promtail/Loki, the audit file goes to VictoriaLogs as a container's stdout through
vlagent, and the alerts are LogsQL queries instead of counters (`platform/monitoring/audit-rules.yaml`).
The "not the Loki ruler" argument below no longer applies: vmalert sends both metric and log rules
to Alertmanager through one path, so no second alert path was opened — and an alert now carries the
log line's fields (user, namespace) as labels. The policy file and "a secret value is never logged"
still hold.

## Context
The cluster had RBAC, admission policies and AppProject restrictions — "who may do what" was
defined. But in k3s the audit log is **off by default**, so "who did what" had no answer.

That is half of authorization missing: we could not prove after the fact that the `oncall` role
used `pods/exec`, that a ClusterRoleBinding was changed by hand, or that a secret was read.

## Decision
kube-apiserver audit logging on, with a filtered policy. The log is written to a file on the node;
a collector ships it to the log store and alerts go through Alertmanager.

## Rationale
**Why a filtered policy, not "log everything".** An unfiltered audit log produces gigabytes a day;
kubelet watches and leader-election leases alone are most of it. Noise buries the signal, the disk
fills, and the audit log itself becomes the cause of an outage.

**Why Metadata for `secrets`, not RequestResponse.** With RequestResponse, secret **values** would
be written to the log in plain text — and that log is shipped, backed up and readable in Grafana.
A record turned on for security would become a new surface that leaks secrets. This is the most
common mistake in audit configuration.

**Why a file, not straight to a collector.** The apiserver can send logs through a webhook, but when
that path clogs, API requests themselves slow down. A file plus a separate reader decouples the
control plane from the log stack.

**Why one alert path.** All alerts already go through Alertmanager. A second path would mean
silences, grouping and routing kept in two places — and during an incident you would have to
remember which one is muted.

## Counter-argument
- **Label cardinality is a risk.** `user` and `namespace` become labels; `uri`, `ip` and object
  names deliberately do not. In a cluster with many ServiceAccounts even `user` may be too much —
  then drop the label and alert on totals.
- **The audit log is kept for a limited time** (the log store's retention). Real compliance asks
  for a year, which means a separate, immutable (WORM) store. Accepted for a lab.
- **Control plane only.** Enough with a single control plane; an HA setup must collect every
  apiserver's log.

## Consequences
- `infra/capi/audit-policy.yaml` — the policy, in its own file so linters and reviewers see it
- `infra/capi/cluster.yaml` — `kube-apiserver-arg`, rotation: 100 MB × 10 = 1 GB ceiling
- `platform/logging/audit-log.yaml` — the reader that turns the file into stdout
- `platform/monitoring/audit-rules.yaml` — 6 alerts
- [Runbook](../runbooks/audit-alert.md)

The sixth alert (`AuditLogNotFlowing`) is different: it does not report an event, it reports that
**the alerts no longer work**. If it stays silent, the other five stay silent too, and there is no
other way to notice.
