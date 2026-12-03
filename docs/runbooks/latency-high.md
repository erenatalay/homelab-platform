# Runbook — LatencyHigh

p99 > 300 ms for 10 minutes.

```
# Which route is slow
topk(5, histogram_quantile(0.99,
  sum by (route, le) (rate(http_request_duration_seconds_bucket[5m]))))

# Any CPU throttling  (no CPU limits by design, ADR-0002; check anyway)
rate(container_cpu_cfs_throttled_seconds_total{container="app"}[5m])

# What the HPA is doing
kubectl -n <project>-prod get hpa <service>
```

Check in this order:

1. **Did traffic grow?** `rate(http_requests_total[5m])` — if yes it is capacity; is the HPA working?
2. **Are replicas at the ceiling?** If `HpaAtMax` fired too, maxReplicas is not enough.
3. **Is one pod slow?** Break it down `by (pod)` — if yes, a noisy neighbour on that node.
4. **Is a downstream slow?** If app latency is flat and dependency latency is high, it is not you.
