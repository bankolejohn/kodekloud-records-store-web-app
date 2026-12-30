# Runbook: Background Worker (Celery)

**Alerts:** `CeleryWorkerNoConsumers` (critical), `CeleryTaskFailureRate` (critical), `CeleryQueueBacklog` (warning)

**Why it matters:** `POST /checkout` returns 200 as soon as the order is queued. The worker creates the order and sends the confirmation later. If the worker is down, failing or too slow, customers see a successful checkout but their order is never processed or is processed late. API error and latency alerts stay green.

Commands assume Kubernetes (`records` namespace). For docker-compose, use `docker-compose --env-file .env.dev logs worker` and the RabbitMQ UI at http://localhost:15672.

## 1. Which alert is it? (1 min)

| Alert | Meaning | Go to |
|---|---|---|
| `CeleryWorkerNoConsumers` | Nothing is reading the queue | Section 2 |
| `CeleryTaskFailureRate` | Worker runs but tasks fail | Section 3 |
| `CeleryQueueBacklog` | Worker runs but can't keep up | Section 4 |

## 2. No consumers

```bash
kubectl -n records get pods -l app=worker          # running? restarting?
kubectl -n records describe pod -l app=worker | tail -20   # probe failures, OOMKilled
kubectl -n records logs deploy/worker --tail 50
```

| Log or event | Cause |
|---|---|
| Stuck at `mingle: searching for neighbors`, or `transient_nonexcl_queues is deprecated` | RabbitMQ 4.x is incompatible with this Celery version. Use RabbitMQ 3.13. |
| `Liveness probe failed` then restart, in a loop | Worker can't reach the broker, so `inspect ping` fails |
| `OOMKilled` | Memory limit too low for the concurrency |
| Pod `Pending` | No node capacity: `kubectl describe pod` shows why |

## 3. Tasks failing

```bash
kubectl -n records logs deploy/worker --tail 200 | grep -E 'ERROR|Error processing'
```

In Grafana Explore, Loki: `{namespace="records", app="worker"} |= "ERROR"`. Most failures in this app are database errors (`OperationalError`): check `kubectl -n records get pods -l app=postgres`.

## 4. Backlog

Find out whether work is arriving faster than the worker can finish it:

```promql
sum(rate(kodekloud_http_requests_total{route="/checkout"}[5m]))     # orders arriving per second
sum(rate(celery_tasks_total{task_name="process_order"}[5m]))         # orders processed per second
rabbitmq_detailed_queue_messages_ready{queue="celery"}                # backlog, growing?
```

If arrivals are higher than processing and the worker is healthy, it is a capacity problem.

**Rough capacity:** each checkout creates `process_order` (median about 3.5s) and `send_order_confirmation` (median about 1.5s), so about 5 worker-seconds per order. One worker pod with `--concurrency=2` handled about 0.63 orders per second when measured. Check current task durations with:

```promql
histogram_quantile(0.5, sum(rate(celery_task_duration_seconds_bucket[5m])) by (le, task_name))
```

CPU is not a useful signal here: tasks mostly wait, so a busy worker can use almost no CPU.

**Mitigate:** add workers. Each replica adds about 0.6 orders per second.

```bash
kubectl -n records scale deploy/worker --replicas=3
```

Then watch the backlog fall. If it does not fall, the bottleneck is elsewhere (database, broker): check their CPU with `kubectl top pods -n records`.

## 5. Verify recovery

- `rabbitmq_detailed_queue_messages_ready{queue="celery"}` is falling toward 0.
- Orders move from `pending` to `processed`: `curl localhost:18000/orders`.
- The alert resolves.

## 6. Follow-up

Make the replica change permanent in `k8s/app/50-worker.yaml` (or add autoscaling on queue depth with KEDA) and write a postmortem.
