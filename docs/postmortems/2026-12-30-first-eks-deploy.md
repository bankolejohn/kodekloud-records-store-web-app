# Postmortem: First EKS Deployment, API Crash Loop and Silent Worker Failure

**Date:** 2026-12-30
**Environment:** EKS lab cluster (`kodekloud-records`), first deploy of the app to Kubernetes
**Severity:** SEV-2 (would have been, in production: checkout down, then orders silently not processed)
**Status:** Resolved
**Detected by:** `TargetDown`, `HealthProbeFailing`, `CeleryWorkerNoConsumers`, `HighErrorRate`, `CheckoutErrorBudgetBurnFast`
**Format:** blameless

## Summary

The app worked in docker-compose but failed in three different ways on its first Kubernetes deploy. None of them came from a code change. All came from differences between the two environments:

1. The API crash-looped because Kubernetes injected `POSTGRES_PORT=tcp://172.20.152.120:5432` into every pod, overriding the port number the app expected.
2. The worker started but never consumed jobs, because RabbitMQ 4.4 rejects the temporary queues Celery 5.3 creates. Orders were accepted and never processed.
3. Traces didn't reach Jaeger, because the collector address was hardcoded as `jaeger:4317` and only worked where the service happened to be named `jaeger`.

## Impact

- 11:12–11:15: API down (both pods crash-looping). All requests failed.
- 11:12–11:22: no worker consuming orders. The worker pod showed `Running`, and its liveness probe restarted it every few minutes.
- 11:20–11:22: checkout returned 500s while RabbitMQ was being recreated.
- 30 test orders queued on the RabbitMQ 4 broker were lost when its volume was deleted to downgrade.
- Before the tracing fix, no traces were recorded.

## Timeline (local time, UTC+1)

| Time | Event |
|---|---|
| ~11:10 | `k8s/deploy.sh` applies the API and worker. API rollout times out after 5 min. |
| 11:12 | `TargetDown` (both API pods) and `HealthProbeFailing` fire. `CeleryWorkerNoConsumers` fires. |
| 11:13 | API logs: `ValueError: invalid literal for int() with base 10: 'tcp:'` in `create_engine`. `env` in the pod shows `POSTGRES_PORT=tcp://...`. |
| 11:14 | Fix 1: `enableServiceLinks: false` on api and worker. API rolls out, `TargetDown` resolves at 11:15. |
| 11:16 | Orders stay `pending`, `rabbitmq_detailed_queue_consumers{queue="celery"} = 0`, no `celery_tasks_total` series. |
| 11:18 | Worker events: liveness probe (`celery inspect ping`) timing out. Logs stop at `mingle: searching for neighbors`. |
| 11:21 | Worker log: `Queue.declare: (541) INTERNAL_ERROR - Feature transient_nonexcl_queues is deprecated`. Fix 2: RabbitMQ 3.13 (matches docker-compose). Checkout 500s during the swap fire `HighErrorRate` and `CheckoutErrorBudgetBurnFast`. |
| 11:22 | Worker ready in 1 s, queue consumed, all worker alerts resolve. |
| 11:30 | Worker logs: OTLP export to `jaeger:4317` failing. Fix 3: read `OTEL_EXPORTER_OTLP_ENDPOINT` in `telemetry.py`. New image `08bbcab` deployed. |
| 11:45 | Traces visible, each with spans from both api and worker. Grafana's Jaeger data source still fails (404); Jaeger pinned to 2.20.0. |

## Root causes and fixes

### 1. Kubernetes service-link environment variables

For each Service, Kubernetes injects `<NAME>_PORT=tcp://<ip>:<port>` (and similar) into every pod in the namespace. This is a legacy feature from before cluster DNS. Our Service named `postgres` produced `POSTGRES_PORT`, the same variable name the app reads for the database port.

**Fix:** `enableServiceLinks: false` in both pod specs. Pods find Services by DNS name (`postgres`, `postgres.records.svc`).

**Lesson:** environment variable names that match `<SERVICE>_PORT` or `<SERVICE>_SERVICE_HOST` collide with Kubernetes. Either disable service links or avoid naming Services after your config prefixes.

### 2. RabbitMQ major version not tested with Celery

The manifest used `rabbitmq:4.4-management`. docker-compose uses `rabbitmq:3-management`. RabbitMQ 4 disables transient non-exclusive queues, which Celery 5.3 uses for worker discovery (mingle) and remote control (`inspect ping`). The worker hung at startup and the liveness probe, which uses the same mechanism, timed out.

**Fix:** `rabbitmq:3.13-management`, the version family already tested in docker-compose. Upgrading RabbitMQ to 4.x needs a Celery upgrade and its own test.

**Lesson:** don't change a dependency's major version in the same step as moving platforms. Change one thing at a time.

### 3. Configuration that was read but not used

`OTEL_EXPORTER_OTLP_ENDPOINT` was set in `.env.dev`, but `telemetry.py` hardcoded `endpoint="jaeger:4317"`. It worked in docker-compose only because the service name matched.

**Fix:** read the variable, default to `http://jaeger:4317` so docker-compose behaves the same.

### Also found: Jaeger 2.23 and Grafana

Jaeger 2.23.0 returns 404 on the legacy `/api/*` HTTP query endpoints that Grafana's Jaeger data source uses (its `/api/v3/*` endpoints work). Pinned to 2.20.0.

## What went well

- Alerts fired for every failure, with the right severity, and resolved after each fix. This confirmed both the problem and the fix.
- `CeleryWorkerNoConsumers` caught a failure where the pod was `Running` but doing nothing. Without it, the only symptom would have been customer complaints about orders.

## What went wrong

- The worker's first symptom was a liveness restart loop, which hid the real error until the logs were read.
- The RabbitMQ downgrade required deleting its volume, losing queued test orders.
- The docker-compose setup hid two of the bugs because its service names happened to match the defaults.

## Action items

| # | Action | Status |
|---|---|---|
| 1 | `enableServiceLinks: false` in api and worker | Done |
| 2 | Pin RabbitMQ to 3.13, matching docker-compose | Done |
| 3 | Read `OTEL_EXPORTER_OTLP_ENDPOINT` in `telemetry.py` | Done |
| 4 | Pin Jaeger 2.20.0 until Grafana supports Jaeger's v3 API | Done |
| 5 | Add a CI step that deploys to a `kind` cluster and runs a smoke test (create product, checkout, order processed) before EKS | Open |
| 6 | Upgrade Celery and test against RabbitMQ 4 as a separate change | Open |
