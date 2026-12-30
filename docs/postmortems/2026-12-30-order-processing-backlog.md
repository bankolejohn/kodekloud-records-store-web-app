# Postmortem: Order Processing Backlog

**Date:** 2026-12-30
**Environment:** EKS lab cluster (`kodekloud-records`, namespace `records`)
**Severity:** SEV-3 (degraded: orders delayed, none lost)
**Status:** Resolved
**Detected by:** `CeleryQueueBacklog` alert
**Format:** blameless. The goal is to fix the system, not to find someone to blame.

## Summary

Checkout traffic arrived at about 1.28 orders per second, but the single Celery worker pod could process only about 0.63 per second. The task queue grew by about 75 messages per minute. Customers received a successful checkout response immediately, but their orders were processed about 4.5 minutes later, and the delay was growing. Scaling the worker from 1 to 3 replicas raised throughput to about 1.87 orders per second and drained the backlog.

## Impact

- **Who:** every customer who checked out between 11:51 and 12:09 (local time, UTC+1).
- **What:** orders stayed `pending` for up to about 4.6 minutes (measured from traces: checkout request to worker start, 246–279 s at 11:59). Order confirmations were delayed by the same amount.
- **Not affected:** API availability and errors. `POST /checkout` kept returning 200 with 0% errors. No orders were lost.

The API's error and availability alerts could never have caught this incident: from the API's point of view, everything succeeded.

## Timeline (local time, UTC+1)

| Time | Event |
|---|---|
| 11:50 | Synthetic traffic generator started (about 1.3 checkouts/s). Queue at 0. |
| 11:52 | Queue passes 100 messages. `CeleryQueueBacklog` goes **pending**. |
| 11:57 | `CeleryQueueBacklog` **fires** (above 100 for 5 min). Alertmanager delivers it with the runbook link. Queue at 562. |
| 11:58 | Followed `docs/runbooks/worker.md` section 4. Arrival rate 1.28/s, processing 0.63/s, 1 consumer, 0 task failures, worker CPU 0.09 cores. |
| 11:59 | Traces show 246–279 s between checkout and worker start. Impact confirmed. |
| 12:00 | **Mitigation:** `kubectl -n records scale deploy/worker --replicas=3`. Queue peaks at 772. |
| 12:01 | Throughput 1.87 orders/s with 3 consumers. Queue starts falling (about 75/min). |
| 12:09 | Queue at 58. `CeleryQueueBacklog` stops firing at 12:09:50. |
| 12:13 | Alertmanager delivers the **resolved** notification (sent at the next group interval). |

**Time to detect:** 6 minutes from first backlog (alert `for: 5m`). **Time to mitigate:** 3 minutes after the alert fired. **Time to resolve:** 12 minutes after the alert fired (11:57:35 to 12:09:50).

## Root cause

A capacity mismatch, with no autoscaling:

- Each checkout creates two tasks: `process_order` (median 3.5 s, including a fixed `sleep(2)`) and `send_order_confirmation` (median 1.5 s). That is about 5 worker-seconds per order. *(The runbook's estimate of 3 s was based on the sleeps alone and was too low; real durations come from `celery_task_duration_seconds`.)*
- One worker pod runs `--concurrency=2`, so its capacity is roughly 2 / 3 to 2 / 5 orders per second. The measured value was 0.63.
- Arrivals were 1.28 per second, about double the capacity. A queue whose arrivals exceed its service rate grows without limit.

**Why CPU was not the signal:** the worker used 0.09 CPU cores. The tasks spend their time waiting (sleeps, database round trips), so the limit is the number of tasks running in parallel, not CPU. A CPU-based HorizontalPodAutoscaler would never have scaled this worker.

## What went well

- The alert fired on the real symptom (backlog) with the right severity and a runbook link. It is one of the alerts added earlier today. Before that, this incident would have been invisible.
- The runbook led straight to the diagnosis in about 1 minute.
- Traces linked the API request to the background task across the queue, which turned "the queue is long" into "customers wait 4.5 minutes".

## What went wrong

- Nothing scaled automatically. The worker had a fixed single replica.
- The runbook's capacity estimate was too low (3 s per order instead of about 5 s).
- There is no SLO for order processing time, so "how late is too late" isn't defined. The backlog alert uses a message count, which is only a proxy for customer impact.

## Action items

| # | Action | Type | Status |
|---|---|---|---|
| 1 | Set worker replicas to 3 in `k8s/app/50-worker.yaml` | Mitigate | Done |
| 2 | Correct the capacity estimate in `docs/runbooks/worker.md` (about 5 s per order) | Fix docs | Done |
| 3 | Autoscale the worker on queue depth with KEDA (RabbitMQ scaler), not CPU | Prevent | Open |
| 4 | Define an order-processing SLO (for example, 99% of orders processed within 60 s) and alert on it. This needs a "queued at" timestamp or a time-to-process histogram from the worker. | Detect | Open |
| 5 | Load-test before changing traffic levels to find worker capacity | Prevent | Open |

## How to reproduce

```bash
kubectl -n records scale deploy/worker --replicas=1
kubectl apply -f k8s/chaos/traffic.yaml
# wait about 7 minutes for CeleryQueueBacklog to fire, then follow docs/runbooks/worker.md
```
