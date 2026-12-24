#!/usr/bin/env bash
# Validate and unit-test the Prometheus rule files using promtool.
# Runs promtool from the official Prometheus image, so nothing needs installing.
#
# Usage (from anywhere): ./scripts/test_alert_rules.sh
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
IMAGE="${PROMETHEUS_IMAGE:-prom/prometheus:latest}"

promtool() {
  docker run --rm --entrypoint promtool \
    -v "${REPO_ROOT}/config/monitoring:/m:ro" \
    "${IMAGE}" "$@"
}

echo "==> Checking rule syntax"
promtool check rules /m/alert_rules.yml /m/sli_rules.yml

echo "==> Running rule unit tests"
promtool test rules /m/tests/alert_rules_test.yml
