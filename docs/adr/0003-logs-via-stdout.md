# ADR-0003 — Logs go to stdout; the app knows nothing about the log stack

**Status:** accepted

## Context
Where should an app write its logs? Three common options: a file, straight to a collector
(HTTP/queue), or stdout.

## Decision
The app writes one line of JSON per event to stdout. The collector on the node does the shipping
(first Promtail, since ADR-0014 vlagent — not one line of app code changed).

## Rationale
- **Loss:** if the app buffers logs and ships them in batches, the buffer dies with the pod on an
  OOMKill. The lost lines are the last seconds before the incident — the ones you need most.
- **Direction of dependency:** with stdout the app does not know the log backend. Moving from Loki
  to something else does not touch the app.
- **Back-pressure:** when the log backend slows down, an in-process queue grows and hurts the
  request path. A collector on the node takes that risk out of the app.

## Counter-argument
Carrying structured context (trace id etc.) over stdout takes discipline, and at very high volume
kubelet log rotation can drop lines. The fix then is tuning the collector, not changing the app.

## Consequences
Apps only use `process.stdout.write` (see `app/example/hello/server.mjs`). Queue/HTTP shipping
never enters the code base.
