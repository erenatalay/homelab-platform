# Admission control — ValidatingAdmissionPolicy

Every workload that enters the cluster passes the rules here before it is written to `etcd`. An object
that breaks them **cannot be created** — not a warning afterwards, a rejection up front.

The rules use Kubernetes' own **ValidatingAdmissionPolicy** (VAP) API, written in CEL. The API server
evaluates them itself: no separate controller, webhook or pod. That is why Kyverno was dropped
([ADR-0014](../../docs/adr/0014-k3s-and-minimal-idle-ram.md)): the same rules, ~600 MB less at idle.

## Division of labour with Pod Security Admission

The two work together and **deliberately do not overlap**:

| | What it checks | Defined in |
|---|---|---|
| **PSA** | The pod's security context: root, privileged, hostPath, capabilities, seccomp | the namespace label the tenant chart sets |
| **VAP** | Supply chain and operational hygiene: image source, tag, probes, resource requests, identity | this directory |

PSA only looks at `securityContext`. It cannot ask "where did this image come from" or "is there a
readiness probe"; VAP fills that gap. Nothing PSA can do is repeated here: a rule that lives in two
places gets loosened in one and forgotten in the other.

## Rules

| Policy | What it blocks | Why |
|---|---|---|
| `disallow-latest-tag` | `:latest` and untagged images | If you do not know which version runs, you cannot roll back either |
| `restrict-registries` | Unapproved registries | Typosquatted images and dependencies that slipped through |
| `require-probes` | Containers without readiness/liveness probes | A pod without probes takes traffic before it is ready; a rolling update turns into an outage |
| `require-memory-limits` | Containers without a memory request/limit | A pod without a limit drives the node into OOM and takes its neighbours down |
| `require-owner-labels` | Workloads without an owner | At 3 a.m. "what is this, who deployed it" needs an answer |
| `disallow-default-serviceaccount` | Using the `default` ServiceAccount | A shared identity breaks both the audit log and authorisation |

**Signature verification is not here.** CEL cannot reach the network or download a signature. The
Sigstore policy-controller does it ([platform/image-policies](../image-policies/),
[ADR-0019](../../docs/adr/0019-security-hardening.md)): in every project namespace (dev included) an
image is rejected at admission unless it carries the signature `ci.yml` made on the `dev` or `main`
branch of your repo. `promote.yml` verifies the same identity once more before prod.

## The workload itself is checked

Kyverno copied Pod rules to Deployments by itself (`autogen`). VAP has nothing like that; so every policy
matches **Deployment, StatefulSet, DaemonSet, Job, CronJob** directly and reads the pod template through
`variables.podSpec`. The gain: a broken Deployment is rejected, with its message, at `kubectl apply` /
ArgoCD sync time — not minutes later in a ReplicaSet event.

Pods created by a controller (`ownerReferences` set) are skipped: their owner was already checked. Only
bare Pods are checked as Pods.

## Audit first, then Deny

Every policy has **two bindings**; the namespace label (set by the tenant chart) picks which one applies:

| Namespace label | Action |
|---|---|
| `platform-lab.io/managed=true` | **Deny** |
| `platform-lab.io/managed=true` + `platform-lab.io/policy=audit` | **Warn + Audit** — does not reject; a warning in kubectl/ArgoCD, a trace in the audit log |

dev and PR previews run `audit`, staging and prod `enforce`. Reason: switching a new policy straight to
enforcing turns an existing violation you did not know about into an outage at deploy time.

```bash
# Violations in audit mode are in the audit log
#   annotations."validation.policy.admission.k8s.io/validation_failure"
# In VictoriaLogs (vmui):
#   {kubernetes.container_name="audit-log"} "validation_failure"
kubectl get validatingadmissionpolicy,validatingadmissionpolicybinding
```

## Disabling a policy temporarily

If a policy is in the way during an incident, do not delete the rule — **put the namespace into audit**:

```bash
kubectl label ns example-dev platform-lab.io/policy=audit --overwrite
```

ArgoCD (the tenant chart) puts the label back on the next sync; if a lasting exemption is needed, write
`policyMode: audit` in `tenant.yaml` and explain why in the postmortem. A deleted rule never comes back;
an exemption stays visible.

## Test

```bash
make policy-test
```

The Kyverno **CLI** (not in the cluster, only on your machine/CI) can evaluate VAPs and their bindings
offline. The test asks two questions: do our own charts pass, and does a deliberately broken Deployment
trip all 6 rules. If only the first were tested, a policy that catches nothing would pass too.

## Known cost

`failurePolicy: Fail`: if a CEL expression errors at runtime the request is rejected. The alternative
would be `Ignore` — **a security check that is silently off is worse than none**. Kyverno's "what if the
webhook goes down" risk is gone: the policy lives inside the API server; if the API server is up, so is
the policy.
