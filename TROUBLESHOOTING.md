# Troubleshooting Guide

Known issues when running the KodeKloud Records Store locally, and how to fix them.

## "The ... variable is not set. Defaulting to a blank string."

**Symptom**

Running a compose command prints warnings like:

```
WARN[0000] The "POSTGRES_HOST" variable is not set. Defaulting to a blank string.
WARN[0000] The "POSTGRES_PASSWORD" variable is not set. Defaulting to a blank string.
```

**Cause**

`docker-compose.yaml` reads its `${VAR}` values from `.env.dev`, but Compose only loads that file when you pass `--env-file .env.dev`. Compose reads the compose file on every command, including `ps`, `logs` and `down`, so any command without the flag prints these warnings.

If the warnings only appear on `ps` or `logs`, your running containers are fine. If they appear on `up`, the containers started with empty credentials and hostnames.

**Fix**

Pass the flag on every compose command, before the subcommand:

```bash
docker-compose --env-file .env.dev up -d
docker-compose --env-file .env.dev ps
docker-compose --env-file .env.dev logs -f api
```

Or set it once per shell (Compose v2.24+):

```bash
export COMPOSE_ENV_FILES=.env.dev
docker-compose ps
```

To check which values a container actually received:

```bash
docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' kodekloud-record-store-api | grep POSTGRES_HOST
```

If `up` ran without the env file, recreate the containers:

```bash
docker-compose --env-file .env.dev up -d --force-recreate
```

## `POST /products` returns 500 Internal Server Error

**Symptom**

`/health` and `/metrics` work, but routes such as `/products` return 500. The API logs show:

```
File ".../opentelemetry/instrumentation/fastapi/__init__.py", line 345, in _get_route_details
    route = starlette_route.path
AttributeError: '_IncludedRouter' object has no attribute 'path'
```

**Cause**

FastAPI 0.137.0 and later add routers registered with `app.include_router(...)` to `app.routes` as `_IncludedRouter` objects, which have no `.path` attribute. `opentelemetry-instrumentation-fastapi==0.42b0` reads `.path` on every matching route, so every request to an included route crashes. `/health` and `/metrics` keep working because they are defined directly on `app`.

**Fix**

`src/requirements.txt` caps FastAPI below 0.137:

```
fastapi>=0.110.0,<0.137.0
```

If you built the image before this change, rebuild the API:

```bash
docker-compose --env-file .env.dev up -d --build api
docker exec kodekloud-record-store-api pip show fastapi | grep Version   # expect 0.136.x or lower
```

Then verify:

```bash
curl -X POST http://localhost:8000/products \
  -H "Content-Type: application/json" \
  -d '{"name": "Abbey Road", "price": 25.99}'
```

To remove the cap, upgrade all `opentelemetry-*` packages together to a release that supports FastAPI 0.137+, then test `/products` again.

## An alert never fires, or a dashboard panel shows "No data"

**Cause**

PromQL returns an empty result for a metric or label that doesn't exist. It is not an error, so rules show as `ok` and never fire. The usual causes are a wrong metric name (the app prefixes everything with `kodekloud_`), a wrong label (`route`, not `endpoint`), or a regex on `status_code` that doesn't match numeric values like `"500"`.

**Check**

```bash
# What the app really exposes
curl -s localhost:8000/metrics | grep kodekloud_http

# Does the rule's metric exist in Prometheus? An empty result means a dead alert.
curl -s 'localhost:9090/api/v1/query?query=count(kodekloud_http_requests_total)'
```

**Fix and prevent**

Correct the names in `config/monitoring/*.yml`, then run the unit tests:

```bash
./scripts/test_alert_rules.sh
```

See [docs/alerting-fix-walkthrough.md](docs/alerting-fix-walkthrough.md) for the full method.
