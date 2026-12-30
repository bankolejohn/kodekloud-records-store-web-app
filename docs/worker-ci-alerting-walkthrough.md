# Walkthrough: Worker Metrics, Worker Alerts, CI Checks and Alert Delivery

This continues [alerting-fix-walkthrough.md](alerting-fix-walkthrough.md), which ended with three open gaps:

1. The worker was described as "unmonitored".
2. The rule tests didn't run in CI.
3. Alertmanager sent alerts to an address nothing listened on.

For each gap this covers what was wrong, how it was found, how it was fixed, why each decision was made, and the commands to repeat it.

**Outcome:**

- **Worker metrics:** they reach Prometheus. Before, every push failed.
- **Worker alerts:** three alerts cover the worker, and 6 new unit tests check them (21 tests in total).
- **CI:** every pull request that touches monitoring config runs `promtool` and `amtool`. The first run passed in 30 seconds.
- **Alert delivery:** alerts go to a receiver you can watch, with Slack ready to switch on.

All of this is in commit `3594109` on `main`.

---

## Part 1: The worker's metrics never left the container

### What the worker is and why it needs its own monitoring

The worker is the `worker` container, a Celery process. `POST /checkout` writes a job to RabbitMQ and returns 200 straight away. The worker picks up the job, creates the order in Postgres, and sends a confirmation.

The customer gets a success response before the real work happens, so **every failure in the worker is invisible to the API's metrics and alerts.** If the worker dies, the API keeps returning 200 and orders are never processed.

"Monitored" means you can answer four questions from telemetry, without logging into the container:

- Is it running?
- Is it keeping up?
- Are its jobs failing?
- How long do they take?

### How it was found

**Step 1: Check whether the scrape job was the problem.** The worker's scrape job in `prometheus.yml` is commented out. That looked like the gap, but the comment explains why it's off: the worker *pushes* to the Pushgateway instead of being scraped. It has no `/metrics` endpoint. So the commented-out job is correct.

**Step 2: Check whether the pushed metrics arrive.**

```bash
curl -s localhost:9091/metrics | grep celery_          # nothing in the Pushgateway
curl -s 'localhost:9090/api/v1/query?query=celery_tasks_total'   # empty result
```

**Step 3: Read the worker's logs.**

```bash
docker-compose --env-file .env.dev logs --tail 20 worker
```
```
ERROR Failed to push metrics: push_to_gateway() got an unexpected keyword argument 'grouping_keys'
```

This line appeared after every task. The worker caught the exception and logged it, then carried on processing orders. That's why nothing looked broken: orders succeeded, but metrics were silently dropped.

**Step 4: Check the function's real signature** in the installed library version, instead of guessing:

```bash
docker exec kodekloud-record-store-worker python -c \
  "import inspect, prometheus_client as p; print(inspect.signature(p.push_to_gateway))"
```
```
(gateway, job, registry, grouping_key=None, timeout=30, handler=...)
```

This showed two bugs where I had expected one:

| Problem | Effect |
|---|---|
| `grouping_keys=` (plural) | Python rejects the unknown argument, so every push fails |
| No `registry=` | `registry` is a required argument. Fixing only the typo would have failed with a different error. |

### How it was fixed

In `src/api/worker.py`:

```python
push_to_gateway(
    PROMETHEUS_PUSHGATEWAY,
    job='celery_worker',
    registry=REGISTRY,
    grouping_key={'instance': hostname, 'pid': str(os.getpid())}
)
```

### Why the `pid` label was added

Celery's default pool forks child processes, 4 locally and 2 per pod on Kubernetes, and each child has its own copy of the counters. The Pushgateway stores one set of values per grouping key. With only `instance` in the key, each child would overwrite the others:

```
child A pushes celery_tasks_total = 5
child B pushes celery_tasks_total = 3   <- replaces A's value
```

Prometheus would then see a counter jumping backwards and treat it as a reset, so `rate()` and `increase()` would be wrong. Adding `pid` gives each child its own series. Queries combine them with `sum(...)`.

**Verified:** after the fix, the Pushgateway showed one series per child (pids 15, 29, 43), and `sum(celery_tasks_total) by (task_name, status)` matched the 12 orders sent.

### Trade-off worth knowing: Pushgateway and long-running workers

The Pushgateway keeps the **last pushed value forever**, even after the process that pushed it has died. Two consequences follow:

- **Staleness:** a dead worker still looks like it has metrics, so "metrics stopped changing" can't serve as the "worker down" signal.
- **Series growth:** every restart creates new `pid` series, and the old ones stay until someone deletes them.

The Prometheus docs recommend the Pushgateway mainly for short-lived batch jobs. For a long-running worker, the usual approach is to run a small `/metrics` HTTP server inside the worker and scrape it. I kept the push design to make the smallest fix. To make up for the staleness, the liveness signal comes from RabbitMQ (next part), not from the pushed metrics.

---

## Part 2: Worker alerts

### What signals to use

| Question | Signal | Source |
|---|---|---|
| Is anything consuming the queue? | `rabbitmq_detailed_queue_consumers{queue="celery"}` | RabbitMQ, scraped. Reliable even when the worker is dead. |
| Is it keeping up? | `rabbitmq_detailed_queue_messages_ready{queue="celery"}` | RabbitMQ, scraped |
| Are jobs failing? | `celery_tasks_total{status="failed"}` | Worker, pushed |

**Why RabbitMQ for liveness:** the broker is the one component that knows for certain whether a worker is connected and reading. It's scraped, so its data is fresh. When the worker dies, the consumer count drops to 0 within seconds.

### How RabbitMQ metrics were added

The `rabbitmq:3-management` image already has the `rabbitmq_prometheus` plugin enabled on port 15692. It just wasn't scraped. Checked from inside the Docker network:

```bash
docker exec kodekloud-record-store-prometheus wget -qO- http://rabbitmq:15692/metrics | grep -E '^rabbitmq_(consumers|queues) '
```
```
rabbitmq_consumers 3
rabbitmq_queues 6
```

These are **totals across all 6 queues**. Celery creates several internal queues, so a total of 3 consumers says nothing about the `celery` queue. The plugin has a second endpoint with per-queue numbers:

```bash
... wget -qO- 'http://rabbitmq:15692/metrics/detailed?family=queue_coarse_metrics&family=queue_consumer_count'
```
```
rabbitmq_detailed_queue_consumers{vhost="/",queue="celery"} 1
rabbitmq_detailed_queue_messages_ready{vhost="/",queue="celery"} 0
```

New scrape job in `config/monitoring/prometheus.yml`:

```yaml
- job_name: 'rabbitmq'
  metrics_path: '/metrics/detailed'
  params:
    family: ['queue_coarse_metrics', 'queue_consumer_count']
  static_configs:
    - targets: ['rabbitmq:15692']
```

**Why only two metric families:** the detailed endpoint can return a lot of data. Asking for only what the alerts use keeps the number of series low.

### The three alerts (`config/monitoring/alert_rules.yml`, group "Worker Alerts")

| Alert | Expression | `for` | Severity | Why these values |
|---|---|---|---|---|
| `CeleryWorkerNoConsumers` | `rabbitmq_detailed_queue_consumers{queue="celery"} == 0` | 2m | critical | Total outage of order processing. 2 minutes allows a normal pod restart without paging. |
| `CeleryQueueBacklog` | `rabbitmq_detailed_queue_messages_ready{queue="celery"} > 100` | 5m | warning | Slow, not broken. 5 minutes ignores short bursts that drain on their own. |
| `CeleryTaskFailureRate` | `sum(increase(celery_tasks_total{status="failed"}[10m])) / sum(increase(celery_tasks_total[10m])) > 0.05` | 5m | critical | Uses a ratio, not a count, so it works at any traffic level. `sum()` combines the per-`pid` series from Part 1. |

Each alert has a `runbook:` annotation pointing to `docs/runbooks/worker.md`.

**Why the consumer alert filters on `queue="celery"`:** Celery's internal queues often have 0 consumers on purpose. A test checks that an unused queue with 0 consumers does not fire the alert.

**Known limits:**

- The backlog threshold of 100 is a guess, not tied to a customer-facing target. The [backlog postmortem](https://github.com/bankolejohn/kodekloud-records-store-web-app/blob/kubernetes-eks/docs/postmortems/2026-12-30-order-processing-backlog.md) on the `kubernetes-eks` branch proposes an order-processing-time SLO as the better signal.
- If the worker stops pushing completely, `CeleryTaskFailureRate` sees no new data and stays quiet. `CeleryWorkerNoConsumers` covers that case.

### Tests

The same approach as before: each alert has a "fires" test and a "stays quiet" test (`config/monitoring/tests/alert_rules_test.yml`).

| Test | Checks |
|---|---|
| NoConsumers fires when the celery queue loses its consumer | Basic firing |
| NoConsumers ignores unused queues with no consumers | The `queue="celery"` filter works |
| QueueBacklog fires when messages pile up | Basic firing |
| QueueBacklog stays quiet on a small queue | Threshold works |
| TaskFailureRate fires and combines per-process series | Two `pid` series are summed correctly (10% failures) |
| TaskFailureRate stays quiet when tasks succeed | No false alarm |

```bash
./scripts/test_alert_rules.sh     # 19 alert/recording rules, 21 tests, SUCCESS
```

---

## Part 3: Rule checks in CI

### Why

The first walkthrough's bug, alerts querying metrics that didn't exist, happened because nothing checked the rules. A unit test you run by hand only helps when someone remembers to run it. CI runs it on every change.

### What runs (`.github/workflows/monitoring-rules.yaml`)

| Step | Command | Catches |
|---|---|---|
| Rule syntax + unit tests | `./scripts/test_alert_rules.sh` | Bad PromQL, alerts that don't fire or fire wrongly |
| Prometheus config | `promtool check config prometheus.yml` | Broken scrape config, missing rule files |
| Alertmanager configs | `amtool check-config` on both `alertmanager.yml` and the Slack example | Broken routing or receivers |

**Triggers:** pull requests and pushes to `main` that change `config/monitoring/**`, the test script or the workflow itself, plus manual runs. **Why path filters:** a README change shouldn't spend CI minutes on rule tests.

### Decisions

- **The same script locally and in CI.** CI calls `./scripts/test_alert_rules.sh`, the same command you run. If it passes on your laptop, it passes in CI.
- **Promtool from the Prometheus Docker image.** Nothing to install, and the version matches the server.
- **Images pinned by digest** (`prom/prometheus@sha256:e049...`), not `:latest`. **Why:** with `:latest`, a new Prometheus release can break CI on a day when nobody changed anything. A tag like `v3.16.0` would be easier to read, but I couldn't confirm the tag name (the lookup hung), so I pinned the digest of the exact image I'd tested with. To upgrade, change the digest on purpose.
- **A dummy Slack URL in CI.** The Slack config reads its webhook from a file, and `amtool` fails if that file is missing. CI writes a fake URL to a temp file. The real secret never goes near CI.
- **`permissions: contents: read`.** The job only reads the repository, so it gets no write access (least privilege).

**Verified:** run `52717113393` on GitHub, triggered by the push to `main`, passed in 30 seconds.

```bash
gh run list --workflow "Monitoring Rules" --limit 3
```

---

## Part 4: Alerts that reach someone

### What was wrong

`alertmanager.yml` sent to `http://host.docker.internal:5001/webhook`. Nothing listened there, so alerts reached Alertmanager and stopped. An alert that reaches nobody is the same as having no alert.

### What was built and why

**1. A local receiver (`deploy/alert-receiver/receiver.py`)**, run as the `alert-receiver` service in docker-compose. It prints one line per alert:

```
ALERT-RECEIVER path=/webhook/critical status=firing alertname=HighErrorRate severity=critical summary='High 5xx error rate' runbook=...
```

**Why build this instead of going straight to Slack:**

- **No accounts or secrets needed.** Anyone who clones the repo can see alert delivery working.
- **You see what Alertmanager actually sends,** including `send_resolved` notifications and which route (`/webhook` or `/webhook/critical`) each severity takes. That's the same payload Slack or PagerDuty would receive.
- **Safe by design:** Python standard library only, no third-party packages, nothing stored. It's for development only and has no authentication.

`alertmanager.yml` now points at `http://alert-receiver:5001/...`, a container on the same Docker network.

```bash
docker-compose --env-file .env.dev logs -f alert-receiver
```

**Verified in docker-compose:** I stopped the worker at 12:20:58. `CeleryWorkerNoConsumers` was firing by 12:24, and the receiver logged it on the critical route:

```
ALERT-RECEIVER path=/webhook/critical status=firing alertname=CeleryWorkerNoConsumers severity=critical summary='No worker is consuming the celery queue' runbook=docs/runbooks/worker.md
```

After the worker restarted, the `status=resolved` notification arrived within about 4 minutes. Resolved messages wait for Alertmanager's `group_interval` (5m). The same receiver also delivered real incident alerts on Kubernetes (see the `kubernetes-eks` branch).

**2. A Slack config, off by default (`config/monitoring/alertmanager.slack.example.yml`)**

| Choice | Why |
|---|---|
| `slack_api_url_file` instead of putting the URL in the file | Alertmanager doesn't expand environment variables in its config. A Slack webhook URL is a secret: anyone who has it can post to your channel. Reading it from a file keeps it out of git. |
| `config/monitoring/secrets/` added to `.gitignore` | So the secret file can't be committed by accident |
| Critical alerts to `#alerts-critical`, everything else to `#alerts` | Pages and tickets are kept apart, so the critical channel stays quiet enough to trust |
| `send_resolved: true` | The on-call engineer sees when an incident is over |
| Message shows summary, description and runbook | Whoever is paged can act from the notification |

Both configs pass `amtool check-config`, locally and in CI.

### How to switch to Slack

1. In Slack, create an app with an Incoming Webhook for your channel and copy the URL.
2. Save the URL in a file. The `secrets` folder is gitignored, so the file can't be committed:
   ```bash
   mkdir -p config/monitoring/secrets
   printf '%s' 'https://hooks.slack.com/services/XXX/YYY/ZZZ' > config/monitoring/secrets/slack_webhook_url
   ```
3. Replace `alertmanager.yml` with the Slack example:
   ```bash
   cp config/monitoring/alertmanager.slack.example.yml config/monitoring/alertmanager.yml
   ```
4. In `docker-compose.yaml`, add this volume to the `alertmanager` service:
   ```yaml
   - ./config/monitoring/secrets:/etc/alertmanager/secrets:ro
   ```
5. Restart Alertmanager:
   ```bash
   docker-compose --env-file .env.dev up -d alertmanager
   ```
6. Test it: stop the database (`docker-compose --env-file .env.dev stop db`), send traffic, and wait for a message in `#alerts-critical`.

---

## How to reproduce all of it

```bash
# Worker metrics
docker-compose --env-file .env.dev up -d --build worker
for i in $(seq 1 12); do curl -s -o /dev/null -X POST localhost:8000/checkout \
  -H 'Content-Type: application/json' -d '{"product_id":1,"quantity":1}'; done
docker-compose --env-file .env.dev logs --tail 40 worker | grep -c 'Failed to push'   # 0
curl -s localhost:9091/metrics | grep '^celery_tasks_total'                           # one series per pid

# Worker alerts and tests
./scripts/test_alert_rules.sh
docker-compose --env-file .env.dev stop worker      # CeleryWorkerNoConsumers fires in about 3 min (2m 'for' + scrape and evaluation)
curl -s localhost:9090/api/v1/alerts | python3 -m json.tool | grep -E '"(alertname|state)"'
docker-compose --env-file .env.dev logs alert-receiver | grep CeleryWorkerNoConsumers
docker-compose --env-file .env.dev start worker

# CI
gh run list --workflow "Monitoring Rules" --limit 3
```

## Method to reuse on any project

1. **For every asynchronous component (queue workers, cron jobs, consumers), ask: "If this stops, which alert fires?"** If the answer is "none", the API looking healthy will hide the outage.
2. **Take liveness from the system that hands out the work** (the broker's consumer count, the scheduler's last-run time), not from metrics the component reports about itself. A dead process can't report that it's dead.
3. **When an error is caught and logged, check that someone sees it.** A `try/except` that logs and carries on can fail silently for months, as this metrics push did.
4. **Check a library's signature in the installed version** (`inspect.signature`) before fixing a call. There may be more than one thing wrong.
5. **Run the same test command locally and in CI,** and pin tool versions so CI only breaks when you change something.
6. **Prove alert delivery end to end,** not only that the rule fires. Keep secrets out of git by reading them from files or a secret manager.
