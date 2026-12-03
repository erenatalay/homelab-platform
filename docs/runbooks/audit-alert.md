# Runbook — audit log alerts

This runbook covers six alerts. None of them says "the system is broken". They all say **"someone did
something; take a look"**.

| Alert | Question |
|---|---|
| `ProdExecUsed` | Break-glass was used — was it an expected event |
| `HumanReadSecret` | A secret was read — who had the permission |
| `RbacChangedByHand` | Permissions changed outside Git — who added what |
| `AnonymousRequest` | An unauthenticated request — where from |
| `ForbiddenRequestSpike` | Constant 403s — misconfiguration or a scan |
| `AuditLogNotFlowing` | **You can no longer see any of the above** |

> Rules: `platform/monitoring/audit-rules.yaml`, pipeline: `platform/logging/audit-log.yaml`.
> The details are in VictoriaLogs.

---

## First: find the event itself

Take the `user` and `namespace` labels from the alert and query VictoriaLogs:
`kubectl -n monitoring port-forward svc/vlsingle-vm 9428` → http://localhost:9428/select/vmui

```logsql
{kubernetes.pod_namespace="monitoring", kubernetes.container_name="audit-log"} user.username:="<user from the alert>"
```

Pick a narrow window rather than the whole last 30 minutes; the audit log is large.

### Ready-made queries per alert

**exec used — into which pod, when:**
```logsql
{kubernetes.pod_namespace="monitoring", kubernetes.container_name="audit-log"} objectRef.subresource:=exec objectRef.namespace:~"-prod$"
  | fields _time, user.username, objectRef.namespace, objectRef.name
```

**secret read — which secret:**
```logsql
{kubernetes.pod_namespace="monitoring", kubernetes.container_name="audit-log"} objectRef.resource:=secrets -user.username:~"^system:"
  | fields _time, user.username, verb, objectRef.namespace, objectRef.name
```
The secret's **value** is not here and must not be: the audit policy logs `secrets` at `Metadata` level
on purpose. The reasoning is at the top of `infra/capi/audit-policy.yaml`.

**RBAC changed — exactly what was added:**
```logsql
{kubernetes.pod_namespace="monitoring", kubernetes.container_name="audit-log"} objectRef.apiGroup:="rbac.authorization.k8s.io"
  verb:in(create, update, patch, delete, deletecollection)
```
These records are at `RequestResponse` level: **the body is there.** `requestObject` shows which role
was bound to whom.

**Unauthenticated request — from where:**
```logsql
{kubernetes.pod_namespace="monitoring", kubernetes.container_name="audit-log"} user.username:="system:anonymous" | fields _time, sourceIPs, requestURI
```
Look at `sourceIPs`. An in-cluster IP means a misconfigured pod; an outside one means check the
firewall rule (`infra/proxmox/firewall.tf`).

---

## Then: is it legitimate

### `ProdExecUsed`

The legitimate case: an incident is ongoing and on-call is responding.

1. Was an alert firing at the time? Check the Alertmanager history.
2. Is `user` really in the `oncall` group?
   ```bash
   kubectl auth can-i create pods/exec -n <project>-prod --as-group=oncall --as=<user>
   ```
3. Does the postmortem mention the exec?

If all three are no: the permission is wider than expected. Check who the `oncall`
ClusterRoleBinding in `platform/rbac/bindings.yaml` covers.

### `HumanReadSecret`

**No human role is allowed to read `secrets`.** If this fired there are three possibilities:

1. The user is in `platform-admin` (`cluster-admin`). Expected — but review `platform-admin`
   membership every quarter.
2. There is an extra RoleBinding somewhere:
   ```bash
   kubectl get rolebindings,clusterrolebindings -A -o json \
     | jq -r '.items[] | select(.subjects[]?.name=="<user>") | .metadata.name'
   ```
3. The user got hold of a ServiceAccount token — then this is an incident, see below.

### `RbacChangedByHand` — severity: critical

The only legitimate way to change RBAC is Git → ArgoCD. This alert says that path was skipped.

ArgoCD's `selfHeal` reverts the change, **but the permission was in effect until then.** In order:

1. Read what was added with the LogsQL query above (the body is there).
2. Is there a matching commit:
   ```bash
   git log -p --since="2 hours ago" -- platform/rbac/
   ```
3. If not: confirm ArgoCD already reverted it.
   ```bash
   kubectl -n argocd get app rbac -o jsonpath='{.status.sync.status}'
   ```
4. Disable the identity that made the change and **treat it as an incident.**

### `ForbiddenRequestSpike`

Almost always a misconfigured controller — a newly installed operator keeps asking for a resource it was
never granted.

```logsql
{kubernetes.pod_namespace="monitoring", kubernetes.container_name="audit-log"} responseStatus.code:=403 user.username:="<user>" | stats by (objectRef.resource) count()
```

If `objectRef.resource` repeats the same resource: missing RBAC, grant it to that operator. If it walks
across different resources: **a scan** — treat it as an incident.

---

## `AuditLogNotFlowing` — different from the others

The other alerts report an event. This one reports that **the alerts no longer work**. If it stays
silent, the five above stay silent too.

In order — each step assumes the previous one:

```bash
# 1. Is the log file growing (on the control plane node)
ssh root@10.10.1.5 'ls -la /var/log/kubernetes/audit/'
# A fixed size means the apiserver is not writing -> step 2

# 2. Are the API server flags there (k3s' config)
ssh root@10.10.1.5 'grep -A8 kube-apiserver-arg /etc/rancher/k3s/config.yaml'
# Missing: the KThreesControlPlane changed (infra/capi/cluster.yaml) or the file was edited by hand.
# The durable fix is in cluster.yaml — a manual edit is lost at the next control plane rollout.

# 3. Is the policy file in place
ssh root@10.10.1.5 'head -3 /etc/rancher/k3s/audit-policy.yaml'
# Without it k3s does NOT start at all: `journalctl -u k3s | grep audit`.
# Check the Secret: kubectl -n cluster-lab get secret lab-audit-policy

# 4. Is the audit-log pod running on the control plane and printing lines
kubectl -n monitoring get pods -o wide -l app.kubernetes.io/name=audit-log
kubectl -n monitoring logs ds/audit-log --tail=3

# 5. Is vlagent shipping, is VictoriaLogs up
kubectl -n monitoring get pods | grep -E "vlagent|vlsingle"
kubectl -n monitoring logs -l app.kubernetes.io/name=vlagent --tail=50 | grep -i -E "error|warn"
```

The two most common causes: **a full disk** (the API server cannot write) and **the audit-log pod
restarted** (`tail -n 0`: the lines in between are lost, the stream resumes by itself; the alert clears
within an hour).

---

## Closing

A legitimate event needs no record. If it was not legitimate:

1. Disable the identity involved.
2. Write it down under `docs/postmortems/` — even if no user was affected, security incidents are a
   class of their own.
3. If the alert fires on the wrong things, tune the threshold; **do not delete the rule.** A deleted rule
   never comes back; a tuned threshold stays visible.
