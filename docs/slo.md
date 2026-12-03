# SLO and error budget

## Definition

| | |
|---|---|
| **SLI** | The share of HTTP requests that succeed and finish under 300 ms |
| **SLO** | 99.5 % over a 30-day window |
| **Error budget** | 0.5 % → about 3 h 39 min of full outage per month |

A 100 % SLO makes no sense: every deploy and every node maintenance spends budget. The budget is the
numeric answer to "how much risk can we take".

## Burn-rate math

Burn rate = observed error rate ÷ error budget rate.

With a 0.5 % budget and a 0.5 % error rate the rate is **1x** — the budget lasts exactly 30 days. At
**14.4x** the budget is gone in 30/14.4 ≈ **2 days**.

| Rate | Budget gone in | What to do | Alert |
|---|---|---|---|
| 14.4x | ~2 days | Act now | `critical` — page |
| 6x | ~5 days | Look during work hours | `warning` — ticket |
| 1x | 30 days | Normal | none |

## Why two windows are ANDed

A single window has two problems:

- **The short window (5m) alone**: a momentary blip wakes you up at night. After a few of those people
  silence the alert — the real danger.
- **The long window (1h) alone**: reports a real incident 40 minutes late.

`5m AND 1h` combines them: it fires when the problem exists **right now** and has lasted **for a
while**. When the incident ends the short window drops fast, so the alert clears by itself.

## When the budget runs out

It is not a punishment, it is a decision rule: feature releases stop and the work turns to reliability.
The SLO's real job is to take that trade-off out of the argument.

The rules live in `platform/monitoring/slo-rules.yaml`, the dashboard in
`platform/monitoring/dashboards/slo-dashboard.json`. An app only feeds the SLO if it exports
`http_requests_total` and `http_request_duration_seconds` and turns on `serviceMonitor` in its env file.
