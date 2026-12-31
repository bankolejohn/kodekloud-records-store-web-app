# Running KodeKloud Records Store on EKS

How the app and its observability stack run on Amazon EKS, how to build it from nothing, and why each piece is the way it is.

> **Cost warning.** The cluster costs about $0.40/hour (about $10/day) while it exists: EKS control plane $0.10/h, 3 x t3.large about $0.25/h, NAT gateway about $0.045/h, plus disks. **Destroy it when you're done** (section 6).

## 1. What runs where

```
AWS account
└── VPC 10.0.0.0/16 (2 AZs, 1 NAT gateway)
    └── EKS 1.37, 3 x t3.large nodes in private subnets
        ├── namespace records
        │   ├── api        Deployment x2   FastAPI, /metrics, /health
        │   ├── worker     Deployment x3   Celery, pushes metrics to Pushgateway
        │   ├── postgres   StatefulSet     5Gi gp3 volume
        │   ├── rabbitmq   StatefulSet     3.13, metrics on :15692
        │   └── traffic    Deployment      synthetic load (optional)
        └── namespace monitoring
            ├── kube-prometheus-stack     Prometheus, Alertmanager, Grafana, Operator,
            │                             node-exporter, kube-state-metrics
            ├── loki                      single binary, 10Gi volume
            ├── fluent-bit                DaemonSet, ships all container logs to Loki
            ├── pushgateway               receives worker metrics
            ├── blackbox exporter         probes the API from inside the cluster
            ├── jaeger                    traces (in memory)
            └── alert-receiver            prints delivered alerts
ECR repository kodekloud-records          app image (api and worker use the same image)
```

| File | What it is |
|---|---|
| `infra/terraform/` | VPC, EKS, node group, EBS CSI driver, ECR |
| `k8s/app/` | Namespace, StorageClass, ConfigMap, Postgres, RabbitMQ, API, worker |
| `k8s/helm-values/` | Values for each Helm chart |
| `k8s/monitoring/` | Jaeger, alert receiver, ServiceMonitors and Probe |
| `k8s/chaos/traffic.yaml` | Traffic generator |
| `k8s/deploy.sh` | Installs everything in order. Safe to re-run. |
| `k8s/port-forward.sh` | Opens the UIs on localhost |
| `scripts/render_k8s_rules.py` | Turns `config/monitoring/*_rules.yml` into a PrometheusRule |

## 2. Prerequisites

`aws` (configured), `terraform` 1.6+, `kubectl`, `helm` 3, `docker`, `python3` with PyYAML.

## 3. Build it

```bash
# 1. Infrastructure (about 15 min)
cd infra/terraform
echo "allowed_api_cidrs = [\"$(curl -s https://checkip.amazonaws.com)/32\"]" > terraform.tfvars
export TF_CLI_CONFIG_FILE="$PWD/terraform.rc"   # see "Gotchas" below
terraform init
terraform apply
aws eks update-kubeconfig --region us-east-1 --name kodekloud-records
kubectl get nodes                                 # 3 nodes Ready
cd ../..

# 2. App image (tag = git commit, so every image maps to the exact code)
REPO=$(terraform -chdir=infra/terraform output -raw ecr_repository_url)
TAG=$(git rev-parse --short HEAD)
aws ecr get-login-password --region us-east-1 | docker login -u AWS --password-stdin "${REPO%%/*}"
docker build --platform linux/amd64 --provenance=false --sbom=false -t "$REPO:$TAG" .
docker push "$REPO:$TAG"

# 3. Everything else (about 10 min)
APP_IMAGE="$REPO:$TAG" ./k8s/deploy.sh

# 4. Optional: steady traffic so the dashboards have data
kubectl apply -f k8s/chaos/traffic.yaml

# 5. Open the UIs (keep this running in its own terminal)
./k8s/port-forward.sh
```

| UI | URL |
|---|---|
| API | http://localhost:18000 |
| Grafana | http://localhost:13000 (user `admin`, password printed by the script) |
| Prometheus | http://localhost:19090 |
| Alertmanager | http://localhost:19093 |
| Jaeger | http://localhost:26686 |

Ports are offset so they don't clash with the docker-compose stack.

Delivered alerts: `kubectl -n monitoring logs -f deploy/alert-receiver`.

## 4. How it maps from docker-compose

| docker-compose | Kubernetes | Why |
|---|---|---|
| `prometheus.yml` scrape_configs | `ServiceMonitor` / `Probe` objects | The Prometheus Operator generates the scrape config from these. Each team ships its own ServiceMonitor with its app. |
| `alert_rules.yml`, `sli_rules.yml` | `PrometheusRule` rendered by `scripts/render_k8s_rules.py` | One source of truth. The promtool tests still run against the same files. |
| `alertmanager.yml` | `alertmanager.config` in Helm values | Same routing; receivers point at the in-cluster alert-receiver. |
| Grafana provisioning folder | ConfigMaps labelled `grafana_dashboard=1` | Grafana's sidecar loads dashboards from any namespace. |
| `.env.dev` | ConfigMap `records-config` + Secret `records-db` | Settings and secrets are separate. `deploy.sh` generates the passwords; none are committed. |
| `depends_on` | Readiness probes and restarts | Kubernetes has no start order. The API crash-loops until Postgres is up, then recovers. |
| Fluent Bit on a Docker log driver | Fluent Bit DaemonSet tailing `/var/log/containers` | One log agent per node collects every pod's logs. |

## 5. Design choices and trade-offs

- **Terraform modules (`terraform-aws-modules/vpc`, `/eks`)**: what most companies use, instead of hand-writing about 60 resources.
- **API endpoint restricted to your IP.** If your IP changes (it did during setup), `kubectl` times out. Add the new IP to `terraform.tfvars` and run `terraform apply -target='module.eks.aws_eks_cluster.this[0]'`.
- **One NAT gateway** instead of one per AZ: saves about $32/month (one gateway at $0.045/hour). Production uses one per AZ so a single AZ failure doesn't cut off outbound traffic for the others.
- **EBS CSI driver with EKS Pod Identity**: only the driver's service account gets EBS permissions, not every pod on the node.
- **Postgres and RabbitMQ in the cluster**: cheap and quick. Production normally uses RDS and Amazon MQ for backups, failover and patching.
- **Loki single binary on a disk, Jaeger in memory**: smallest working setup. Production uses S3-backed Loki and Tempo (or Jaeger with a real database).
- **No public load balancer**: port-forward only, so nothing is exposed. The next step would be the AWS Load Balancer Controller plus an Ingress with TLS.
- **Local Terraform state**: simple for one person. A team needs a remote backend (S3) with locking.
- **Built-in alerts**: kube-prometheus-stack adds about 30 rule groups (node, pod, kubelet, etc.). Its `TargetDown` alert has the same name as ours; both can fire for the same target.

## 6. Tear it down

```bash
kubectl delete -f k8s/chaos/traffic.yaml --ignore-not-found
kubectl -n monitoring delete prometheus,alertmanager --all --wait   # while the operator still runs
helm -n monitoring uninstall kps loki fluent-bit pushgateway blackbox
kubectl delete namespace records monitoring    # also deletes the PVCs and their EBS volumes
cd infra/terraform
export TF_CLI_CONFIG_FILE="$PWD/terraform.rc"
terraform destroy
```

Delete the namespaces **before** `terraform destroy`. The EBS volumes behind PVCs are created by Kubernetes, not Terraform, so Terraform doesn't know about them. If the cluster goes first, they stay behind and keep costing money. Check afterwards:

```bash
aws ec2 describe-volumes --filters Name=tag-key,Values=kubernetes.io/created-for/pvc/name --query 'Volumes[].VolumeId'
aws eks list-clusters
```

Both should return empty lists.

**Teardown record (2026-12-30):**

1. Deleting the namespaces removed the 4 Kubernetes-created EBS volumes (Prometheus 20Gi, Loki 10Gi, Postgres 5Gi, RabbitMQ 2Gi). The PVs had reclaim policy `Delete`, so the EBS CSI driver deleted the disks while it was still running.
2. `terraform destroy` removed 60 resources, and the state was empty afterwards.
3. Checked afterwards, all empty: EKS clusters, EC2 instances, EBS volumes, NAT gateways, Elastic IPs, the VPC, the ECR repo, load balancers, the CloudWatch log group, the KMS alias and the IAM roles.

No load balancers existed (port-forward only), so nothing blocked the VPC deletion. With an Ingress or a `LoadBalancer` Service, delete those first: the load balancers they create keep the VPC's subnets in use and `terraform destroy` fails on the VPC.

## 7. Gotchas found while building this

| Symptom | Cause | Fix |
|---|---|---|
| `terraform init`: no available releases match `>= 6.59` | An old AWS provider in `~/.terraform.d/plugins` makes Terraform use that folder as the only source ("implied local mirror") | `export TF_CLI_CONFIG_FILE=infra/terraform/terraform.rc` (forces direct download) |
| `docker push` to ECR: `400 Bad Request` on the manifest | Docker attached a provenance manifest that took the tag first; the repo has immutable tags | `--provenance=false --sbom=false` |
| API `ValueError: invalid literal for int() ... 'tcp:'` | Kubernetes injected `POSTGRES_PORT=tcp://...` for the `postgres` Service | `enableServiceLinks: false` |
| Worker stuck at `mingle: searching for neighbors` | RabbitMQ 4 rejects Celery 5.3's transient queues | RabbitMQ 3.13 |
| No traces | OTLP endpoint hardcoded to `jaeger:4317` | Read `OTEL_EXPORTER_OTLP_ENDPOINT` |
| Grafana Jaeger data source: 404 | Jaeger 2.23 dropped the legacy `/api/*` endpoints | Jaeger 2.20.0 |
| `kubectl` times out after a network drop | Your public IP changed | Section 5, "API endpoint" |
| Namespace stuck in `Terminating` during teardown | `Prometheus` and `Alertmanager` objects carry a finalizer that only the Prometheus Operator removes. `helm uninstall` deletes the operator at the same moment as those objects, so it never cleans up. (Running `helm uninstall` first is **not** enough: tested 2026-12-31.) | Delete `prometheus,alertmanager` before `helm uninstall` (section 6). If already stuck: patch their `finalizers` to `null` ([REPLICATE.md §8.1](REPLICATE.md#81-remove-what-runs-in-the-cluster)). |
| Port-forward stops working after a rollout | `port-forward svc/x` connects to one pod, which was replaced | Restart `k8s/port-forward.sh` |

The full story of the first three is in [postmortems/2026-12-30-first-eks-deploy.md](postmortems/2026-12-30-first-eks-deploy.md).

## 8. Practice exercises

Each one: break something, let the alert fire, follow the runbook, write a postmortem with `docs/postmortems/` as examples.

| Exercise | Break it with | Expect |
|---|---|---|
| Worker capacity | `kubectl -n records scale deploy/worker --replicas=1` (with traffic running) | `CeleryQueueBacklog` in about 7 min. Worked example: [postmortems/2026-12-30-order-processing-backlog.md](postmortems/2026-12-30-order-processing-backlog.md) |
| Worker down | `kubectl -n records scale deploy/worker --replicas=0` | `CeleryWorkerNoConsumers` in 2 min |
| Database outage | `kubectl -n records scale statefulset/postgres --replicas=0` | `HighErrorRate`, `CheckoutErrorBudgetBurnFast` |
| Node failure | `kubectl drain <node> --ignore-daemonsets --delete-emptydir-data` | Pods reschedule. Watch which alerts fire and whether the API stays up with 2 replicas. |
| Bad deploy | `kubectl -n records set image deploy/api api=nginx` | Readiness fails, rollout stalls, old pods keep serving. Roll back with `kubectl -n records rollout undo deploy/api`. |
