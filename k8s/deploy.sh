#!/usr/bin/env bash
# Deploy the monitoring stack and the app to the current kubectl context.
# Safe to re-run: every step is an install-or-upgrade / apply.
#
# Usage: APP_IMAGE=<ecr-repo>:<tag> ./k8s/deploy.sh
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
K8S="$ROOT/k8s"
: "${APP_IMAGE:?Set APP_IMAGE, e.g. APP_IMAGE=123.dkr.ecr.us-east-1.amazonaws.com/kodekloud-records:abc123}"

# Pinned chart versions: upgrades should be deliberate, not a side effect.
KPS_VERSION=96.13.1
LOKI_VERSION=7.8.0
FLUENTBIT_VERSION=0.59.1
PUSHGATEWAY_VERSION=3.11.2
BLACKBOX_VERSION=13.0.1

echo "==> Context: $(kubectl config current-context)"

helm repo add prometheus-community https://prometheus-community.github.io/helm-charts >/dev/null
helm repo add grafana https://grafana.github.io/helm-charts >/dev/null
helm repo add fluent https://fluent.github.io/helm-charts >/dev/null
helm repo update >/dev/null

echo "==> Namespaces and storage class"
kubectl apply -f "$K8S/app/00-namespace.yaml"
kubectl create namespace monitoring --dry-run=client -o yaml | kubectl apply -f -

# Secrets are generated once and kept: re-running must not change the DB
# password under a running Postgres.
create_secret_once() { # namespace name key=value...
  local ns=$1 name=$2; shift 2
  if ! kubectl -n "$ns" get secret "$name" >/dev/null 2>&1; then
    kubectl -n "$ns" create secret generic "$name" "${@/#/--from-literal=}"
    echo "    created secret $ns/$name"
  fi
}
echo "==> Secrets"
create_secret_once records records-db POSTGRES_USER=records "POSTGRES_PASSWORD=$(openssl rand -hex 16)"
create_secret_once monitoring grafana-admin admin-user=admin "admin-password=$(openssl rand -hex 12)"

echo "==> kube-prometheus-stack (Prometheus, Alertmanager, Grafana)"
helm upgrade --install kps prometheus-community/kube-prometheus-stack \
  --version "$KPS_VERSION" -n monitoring \
  -f "$K8S/helm-values/kube-prometheus-stack.yaml" --wait --timeout 15m

echo "==> Loki, Fluent Bit, Pushgateway, Blackbox exporter"
helm upgrade --install loki grafana/loki --version "$LOKI_VERSION" -n monitoring \
  -f "$K8S/helm-values/loki.yaml" --wait --timeout 10m
helm upgrade --install fluent-bit fluent/fluent-bit --version "$FLUENTBIT_VERSION" -n monitoring \
  -f "$K8S/helm-values/fluent-bit.yaml" --wait
helm upgrade --install pushgateway prometheus-community/prometheus-pushgateway \
  --version "$PUSHGATEWAY_VERSION" -n monitoring -f "$K8S/helm-values/pushgateway.yaml" --wait
helm upgrade --install blackbox prometheus-community/prometheus-blackbox-exporter \
  --version "$BLACKBOX_VERSION" -n monitoring -f "$K8S/helm-values/blackbox-exporter.yaml" --wait

echo "==> Jaeger and alert receiver"
kubectl apply -f "$K8S/monitoring/jaeger.yaml"
kubectl -n monitoring create configmap alert-receiver-code \
  --from-file=receiver.py="$ROOT/deploy/alert-receiver/receiver.py" \
  --dry-run=client -o yaml | kubectl apply -f -
kubectl apply -f "$K8S/monitoring/alert-receiver.yaml"

echo "==> Alert and recording rules (from config/monitoring/*.yml)"
python3 "$ROOT/scripts/render_k8s_rules.py" | kubectl apply -f -

echo "==> Grafana dashboards (from config/monitoring/grafana-provisioning/dashboards)"
for f in "$ROOT"/config/monitoring/grafana-provisioning/dashboards/*.json; do
  name="dashboard-$(basename "$f" .json)"
  # Server-side apply: the large SLO dashboard is too big for the
  # last-applied-configuration annotation used by client-side apply.
  kubectl -n monitoring create configmap "$name" --from-file="$f" --dry-run=client -o yaml \
    | kubectl label --local -f - grafana_dashboard=1 -o yaml \
    | kubectl annotate --local -f - "grafana_folder=KodeKloud Records" -o yaml \
    | kubectl apply --server-side --force-conflicts -f -
done

echo "==> App: Postgres, RabbitMQ, API, worker"
kubectl apply -f "$K8S/app/10-config.yaml" -f "$K8S/app/20-postgres.yaml" -f "$K8S/app/30-rabbitmq.yaml"
kubectl -n records rollout status statefulset/postgres --timeout 5m
kubectl -n records rollout status statefulset/rabbitmq --timeout 5m
for f in "$K8S/app/40-api.yaml" "$K8S/app/50-worker.yaml"; do
  sed "s#APP_IMAGE#${APP_IMAGE}#g" "$f" | kubectl apply -f -
done
kubectl apply -f "$K8S/monitoring/servicemonitors.yaml"
kubectl -n records rollout status deployment/api --timeout 5m
kubectl -n records rollout status deployment/worker --timeout 5m

echo "==> Done. Open the UIs with: ./k8s/port-forward.sh"
