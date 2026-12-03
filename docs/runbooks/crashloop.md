# Runbook — PodCrashLooping

```
kubectl -n <project>-prod describe pod -l app.kubernetes.io/name=<service> | sed -n '/Last State/,/Ready/p'
kubectl -n <project>-prod logs -l app.kubernetes.io/name=<service> --previous --tail=100
```

`--previous` matters: you want the log of the container that crashed, not the new one's.

| `Last State` | Meaning | First step |
|---|---|---|
| `OOMKilled` | the memory limit was exceeded | raise the limit, measure the heap |
| `Error` + exit 1 | the app dies on startup | look for a config error in the log |
| `Completed` + restart | the process exits on its own | the SIGTERM handler may exit too early |
| Empty, only restarts | liveness is killing it | probe too strict → raise `failureThreshold` |

**Common mistake:** a liveness probe that checks dependencies. When the database goes down liveness
fails, Kubernetes kills the pod, the new one dies for the same reason — an endless loop. Liveness should
only ask "is the process alive".
