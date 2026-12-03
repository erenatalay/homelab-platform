# ADR-0002 — CPU requests, no CPU limits

**Status:** accepted

## Context
In Kubernetes a CPU limit is enforced with the Linux CFS quota: when a container uses up its quota
within a 100 ms period, it is **stopped** until the period ends.

## Decision
CPU has `requests` and no `limits`. Memory has both a request and a limit.

## Rationale
- CFS quota can throttle even when average usage is far below the limit: short bursts fill the
  period. In single-threaded Node.js that shows up directly as p99 latency.
- `requests` is already enough for the scheduler to place pods and for a proportional CPU share
  on the node. When the node is busy, CPU is shared in proportion to the requests.
- Memory cannot be compressed: a pod without a limit drags its neighbours down with it. There the
  limit is not negotiable.

## Counter-argument
Without a limit one pod can use all idle CPU on the node ("noisy neighbour"). In a multi-tenant
cluster that may be unacceptable; then the answer is a separate node pool or a ResourceQuota, not
a CPU limit.

## Consequences
QoS class `Burstable`. If `Guaranteed` is ever needed, add a CPU limit — but measure the latency
cost first. The admission policy `require-memory-limits` enforces the memory half.
