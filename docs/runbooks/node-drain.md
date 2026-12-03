# Runbook — Planned node maintenance

Kernel updates, node replacement and the like. Goal: empty the node without an outage.

```
kubectl cordon <node>                 # no new pods
kubectl drain <node> --ignore-daemonsets --delete-emptydir-data --timeout=300s
# ... maintenance ...
kubectl uncordon <node>
```

## Why PDBs matter

`drain` removes pods through the **eviction API** and respects PodDisruptionBudgets. Without a PDB every
replica on a node can be evicted at once — an outage.

Our PDB is `maxUnavailable: 1`: drain evicts pods one at a time and does not move on before the
replacement is ready.

## If the drain hangs

```
kubectl get pdb -A
kubectl describe pdb -n <project>-prod <service>
```

`ALLOWED DISRUPTIONS: 0` means the drain waits forever. The usual reason: the replica count equals the
floor the PDB allows. Workaround: raise the replicas temporarily. **Do not delete the PDB** — the
protection goes with it. On a single-node cluster there is nowhere to drain to; expect downtime.
