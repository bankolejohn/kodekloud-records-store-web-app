# Runbook: Checkout Errors

**Alerts:** `CheckoutErrorBudgetBurnFast` (page), `CheckoutErrorBudgetBurnMedium` (warning), `CheckoutErrorBudgetBurnSlow` (ticket), `HighErrorRate`

**Meaning:** `POST /checkout` is returning 5xx responses faster than the 99.9% SLO allows. Customers cannot buy.

## 1. Confirm and size the problem (2 min)

```bash
# Current 5xx ratio per window
curl -s 'localhost:9090/api/v1/query?query=checkout:request_failures:ratio_5m'
curl -s 'localhost:9090/api/v1/query?query=checkout:request_failures:ratio_1h'
```

Grafana: open the SLO dashboard (http://localhost:3000). A high 5m ratio means it is happening now. A high 1h ratio with a 5m ratio near zero means it already recovered.

## 2. Find what is failing (5 min)

```bash
docker-compose --env-file .env.dev ps                      # any container down or restarting?
docker-compose --env-file .env.dev logs --tail 100 api     # look for "request_failed" and error_type
```

Common causes, in order of likelihood:

| Symptom in logs | Likely cause | Check |
|---|---|---|
| `OperationalError`, connection refused | Database down or unreachable | `docker-compose ps db`, `docker-compose logs db` |
| `AttributeError`, `ImportError` right after a deploy | Bad release or dependency version | `git log -3`, `docker exec kodekloud-record-store-api pip list` |
| `AMQPConnectionError` | RabbitMQ down | `docker-compose ps rabbitmq` |

Use the `trace_id` from a `request_failed` log line to open the trace in Jaeger (http://localhost:16686) and see which span failed.

## 3. Mitigate

- Dependency down: restart it (`docker-compose --env-file .env.dev start <service>`).
- Bad release: roll back to the previous image or commit, then rebuild.

## 4. Verify recovery

The 5m ratio drops first and `CheckoutErrorBudgetBurnFast` resolves within a few minutes. The 1h and 6h ratios fall slowly. That is expected.

## 5. After the incident

Write a postmortem (timeline, impact, root cause, action items).
