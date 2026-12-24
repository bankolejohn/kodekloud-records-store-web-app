# Runbook: Checkout Latency

**Alert:** `CheckoutLatencyTooHigh` (warning)

**Meaning:** p95 latency of `POST /checkout` has been above 500ms for 10 minutes. Customers can complete checkout but it is slow.

## 1. Confirm (2 min)

```bash
curl -s 'localhost:9090/api/v1/query?query=checkout:request_latency:p95_5m'
```

Compare with the all-routes p95 (`sli:latency:p95`). If only `/checkout` is slow, the problem is in the checkout code path or what it calls. If every route is slow, suspect the database or the host.

## 2. Find where the time goes (5 min)

1. Open Jaeger (http://localhost:16686), service `kodekloud-record-store-api-dev`, operation `POST /checkout`, sort by duration.
2. Open the slowest trace and look at the span breakdown: database span, delay in the route, or the queue publish.
3. Check the database: `docker-compose --env-file .env.dev logs --tail 50 db`.
4. Check saturation: `docker stats --no-stream`.

Known cause in this repo: `routes.py` adds a simulated 0.5 to 2 second delay to about 20% of checkouts (`random.random() < 0.2`). With that delay on, this alert is expected to fire under steady traffic. It is a demo of a latency incident.

## 3. Mitigate

- Slow dependency: restart or scale it.
- Resource saturation: free resources or increase limits.
- Code regression: roll back.

## 4. Verify recovery

`checkout:request_latency:p95_5m` drops below 0.5 and the alert resolves after it stays below for the next evaluation.
