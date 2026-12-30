# Walkthrough: Fixing Alerts That Could Never Fire

This is a record of a real debugging session, written so you can repeat the method on any Prometheus setup. It covers what was wrong, how it was found, how it was fixed, and why each decision was made.

**Outcome:** Before, no real alert could fire. After, 15 `promtool` unit tests pass and the alerts were proven to fire against the live stack when the database was stopped.

---

## 1. The problem

Prometheus showed only two alerts firing: `DemoAlert` and `CriticalDemoAlert`. Both fired on healthy targets because they were written to always fire. Every real alert (`HighErrorRate`, `Checkout*`) was silent, even though the app was healthy and nobody had tested whether they would work when it wasn't.

This is a common production failure: **an alert that has never been seen firing is an alert you don't know works.**

## 2. How it was found

### Step 1: Compare what the rules query with what the app exposes

```bash
curl -s localhost:8000/metrics | grep http_requests_total
```
```
kodekloud_http_requests_total{method="GET",route="/health",status_code="200"} 908.0
```

Then compare with the rule: `http_requests_total{endpoint="/checkout", status_code=~"4xx|5xx"}`.

| Rule queried | App exposes | Effect |
|---|---|---|
| `http_requests_total` | `kodekloud_http_requests_total` | metric not found |
| label `endpoint` | label `route` | label not found |
| `status_code=~"4xx\|5xx"` | `status_code="500"` (numeric) | regex never matches |
| `job="blackbox"` | `job="blackbox-health"` | no series match |
| `http_request_errors_total` | `kodekloud_http_errors_total` | metric not found |

**Why this goes unnoticed:** PromQL returns an empty result for a metric that doesn't exist. It's not an error, so Prometheus shows the rule as `ok` and the alert never fires. Confirm this yourself:

```bash
curl -s 'localhost:9090/api/v1/query?query=count(http_requests_total)'   # empty result
```

### Step 2: Write tests that fail on the broken rules (test-first)

`promtool test rules` feeds fake time series into the rules and checks which alerts fire. I wrote the tests first and ran them against the original rules. Seven "alert should fire" tests failed. That proved the bug was real before I changed anything.

Note that the "alert should stay quiet" tests passed on the broken rules, because a rule that never fires always stays quiet. **Every alert needs both a "fires" test and a "stays quiet" test.** The first proves it works. The second proves it doesn't page on noise.

### Step 3: Fix the rules, then test against the live stack

With the rules fixed and unit tests green, I stopped the database to cause real 500s. The error alerts still didn't fire, which exposed a second bug in the application (section 4). Unit tests alone would not have found it.

## 3. What was changed in the rules

Files: `config/monitoring/alert_rules.yml`, `config/monitoring/sli_rules.yml`.

| Change | Why |
|---|---|
| Use real metric and label names | The root cause (section 2). |
| Count **5xx only** as errors | 4xx are client errors, such as a 404 for an unknown product. They are not a reliability failure and must not burn error budget. |
| Exclude `/health` and `/metrics` from ratios | Probe traffic is not user traffic. It inflates the denominator and hides real error rates. |
| `(... or vector(0))` on the error count | With no 5xx responses there is no error series, so `errors / total` returns "no data" instead of 0. `or vector(0)` returns 0. |
| Removed `DemoAlert` and `CriticalDemoAlert` | They fired constantly, so they taught people to ignore alerts. |
| Added `TargetDown` (`up == 0`) | The most basic alert. The original rules had no alert for a dead scrape target. |
| Added `HealthProbeFailing` | The original black-box alert only covered latency, not the probe failing outright. |
| Replaced single-window burn alerts with multi-window multi-burn-rate | See below. |
| Replaced dead `wiki.kodekloud-records.com` links with `docs/runbooks/` paths | The links pointed at a site that doesn't exist. |

### Multi-window, multi-burn-rate alerts

The SLO is 99.9% of checkout requests succeed over 30 days. That leaves an **error budget of 0.1%**.

**Burn rate** = observed error ratio / error budget. A burn rate of 1 uses the budget in exactly 30 days. A burn rate of 14.4 uses it in about 2 days.

| Alert | Burn rate | Windows (long AND short) | Threshold | Budget gone in | Severity |
|---|---|---|---|---|---|
| `CheckoutErrorBudgetBurnFast` | 14.4x | 1h and 5m | 1.44% | ~2 days | critical (page) |
| `CheckoutErrorBudgetBurnMedium` | 6x | 6h and 30m | 0.6% | ~5 days | warning |
| `CheckoutErrorBudgetBurnSlow` | 3x | 1d and 2h | 0.3% | ~10 days | info (ticket) |

**Why two windows per alert:**
- The **long window** makes sure the problem is large enough to matter and filters out brief spikes.
- The **short window** makes sure the problem is still happening, so the alert resets within minutes of a fix. With only a long window, an alert stays firing for up to an hour after the incident ends.

**Why the original was wrong:** it used one 5m window with thresholds (10%, 2%, 0.5%) whose descriptions claimed burn rates (10x, 2x, 5x) that did not match the numbers. A 10% error ratio is 100x the budget, not 10x.

**Caveat for low traffic:** with few requests, one failure can exceed a 1.44% ratio. Real systems often add a minimum-traffic condition. This repo's traffic is synthetic, so it's left out for clarity.

## 4. The second bug: crashed requests weren't counted

After fixing the rules I stopped the database and sent about 160 requests. All returned HTTP 500, but no error alert fired. Prometheus showed:

```
kodekloud_http_requests_total{route="/checkout",status_code="200"} 21
```

There were no `500` series at all. In `src/api/main.py`, the metrics middleware only incremented `http_requests_total`, the latency histogram, and `http_errors_total` on the success path (after `call_next` returned a response). When a route raised an exception, execution went to the `except` block. That block incremented `application_errors_total` and logged the error, but skipped the three golden-signal metrics.

**Why it matters:** the failures you most need to see (crashes) were missing from traffic, latency and error metrics. Dashboards and alerts built on those metrics showed a healthy service during a total outage.

**Fix:** in the `except` block, record the request with `status_code=500`, observe the duration, and increment `http_errors_total` with `error_code="5xx"`, then re-raise. Starlette's outer error middleware turns the re-raised exception into the 500 response.

**General lesson:** instrument the failure path as carefully as the success path, and test with a real failure.

## 5. How to reproduce the verification

```bash
# 1. Validate syntax and run unit tests (uses the promtool in the Prometheus image)
./scripts/test_alert_rules.sh

# 2. Reload rules into the running Prometheus
docker-compose --env-file .env.dev restart prometheus
curl -s localhost:9090/api/v1/rules | python3 -m json.tool | grep -E '"(name|health|lastError)"'
#    every rule should show "health": "ok"

# 3. Cause a real outage
docker-compose --env-file .env.dev stop db
for i in $(seq 1 200); do
  curl -s -o /dev/null -X POST localhost:8000/checkout \
    -H 'Content-Type: application/json' -d '{"product_id":1,"quantity":1}'
  curl -s -o /dev/null localhost:8000/products
  sleep 1
done

# 4. Watch the alerts (pending first, firing after the "for:" duration)
curl -s localhost:9090/api/v1/alerts | python3 -m json.tool | grep -E '"(alertname|state)"'
curl -s localhost:9093/api/v2/alerts | python3 -m json.tool | grep alertname   # reached Alertmanager

# 5. Recover
docker-compose --env-file .env.dev start db
```

Expected after about 3 minutes of failing traffic: `HighErrorRate` and `CheckoutErrorBudgetBurnFast` firing, `CheckoutErrorBudgetBurnMedium` and `Slow` pending.

## 6. Method to reuse on any project

1. **List the alerts, then check each one can fire.** Query the metric in the Prometheus UI. If it returns nothing, the alert is dead.
2. **Write unit tests first** with `promtool test rules`: one "fires" and one "stays quiet" test per alert.
3. **Alert on the SLO burn rate**, with a long and a short window, instead of fixed error percentages.
4. **Test the failure path** by breaking the system on purpose and watching the alert fire end to end, including delivery to Alertmanager.
5. **Link every alert to a runbook** that says what to check first.
6. **Run the tests in CI** so a rename in the app can't silently disable an alert again.

## 7. Known limitations and next steps

- ~~Alertmanager delivers to an address nothing listens on.~~ Fixed: local `alert-receiver` plus an opt-in Slack config.
- ~~The `promtool` tests are not part of CI.~~ Fixed: `.github/workflows/monitoring-rules.yaml`.
- ~~No alerts for the worker or the queue.~~ Fixed. The real cause was that the worker's metrics push failed on every call; the scrape job is off on purpose.

All three are explained in [worker-ci-alerting-walkthrough.md](worker-ci-alerting-walkthrough.md).
- The 3-day window of the original SRE Workbook table is omitted for simplicity.
