#!/usr/bin/env bash
# Forward the UIs to localhost. Nothing is exposed to the internet.
# Stop with Ctrl+C. Ports are offset (1xxxx) so they don't clash with the
# docker-compose stack if it is running on the same laptop.
set -euo pipefail

echo "Grafana admin password: $(kubectl -n monitoring get secret grafana-admin -o jsonpath='{.data.admin-password}' | base64 --decode)"
echo
echo "API          http://localhost:18000"
echo "Grafana      http://localhost:13000   (user: admin)"
echo "Prometheus   http://localhost:19090"
echo "Alertmanager http://localhost:19093"
echo "Jaeger       http://localhost:26686"

trap 'kill 0' EXIT
kubectl -n records    port-forward svc/api 18000:8000 >/dev/null &
kubectl -n monitoring port-forward svc/kps-grafana 13000:80 >/dev/null &
kubectl -n monitoring port-forward svc/kps-kube-prometheus-stack-prometheus 19090:9090 >/dev/null &
kubectl -n monitoring port-forward svc/kps-kube-prometheus-stack-alertmanager 19093:9093 >/dev/null &
kubectl -n monitoring port-forward svc/jaeger 26686:16686 >/dev/null &
wait
