# Replicate It: From docker-compose to EKS and Back, Start to Finish

One path, in order, for someone starting with a fresh laptop. Each step gives the command, what you should see, and why the step exists. The detailed reasoning lives in the linked docs; you don't need them to follow this guide.

> **Status of this guide:** every step below was done for real on 2026-12-30, and the expected output comes from that run. But the steps were done across several attempts while bugs were being fixed. **The final files have not yet been run in one clean pass from an empty AWS account.** If a step fails, check [kubernetes-eks-guide.md §7 "Gotchas"](kubernetes-eks-guide.md#7-gotchas-found-while-building-this) first.

| Part | What you do | Time | AWS cost |
|---|---|---|---|
| 0 | Install tools, check AWS access | 15–30 min | none |
| 1 | Run everything locally with docker-compose | 15 min | none |
| 2 | Prove the alerts work (break things locally) | 20 min | none |
| 3 | Create the EKS cluster with Terraform | 20 min | starts billing |
| 4 | Build and push the app image | 10 min | |
| 5 | Deploy the app and monitoring stack | 15 min | |
| 6 | Check metrics, logs, traces and alerts | 15 min | |
| 7 | Incident exercise | 30 min | |
| 8 | **Destroy everything** and check nothing is left | 20 min | stops billing |

**EKS cost:** about $0.40/hour while the cluster exists (parts 3–8), so about $1.50 for a 3–4 hour run. Don't leave it running overnight.

**Use the `kubernetes-eks` branch.** It contains everything on `main` plus the Kubernetes work.

---

## Part 0: Prerequisites

### Tools

| Tool | Version used | Minimum / note | Check |
|---|---|---|---|
| git | 2.39 | any | `git --version` |
| Docker Desktop (with Compose v2) | Docker 27.3, Compose 2.30 | Compose 2.24+ | `docker version`, `docker-compose version` |
| Python 3 + PyYAML | 3.13, PyYAML 6.0 | 3.8+ | `python3 -c "import yaml"` |
| AWS CLI | 2.23 | v2 | `aws --version` |
| Terraform | 1.15.7 | 1.6+ | `terraform version` |
| kubectl | 1.30.5 | **Use 1.36–1.38.** Kubernetes supports a client within one minor version of the cluster (1.37). 1.30 worked here, but that's outside the supported range. | `kubectl version --client` |
| Helm | 3.18 | 3.8+ | `helm version` |
| curl, openssl | macOS defaults | | |

On macOS with Homebrew: `brew install awscli terraform kubernetes-cli helm python`. Install Docker Desktop from docker.com and `pip3 install pyyaml`.

**Laptop architecture:** the commands build an `linux/amd64` image for x86 nodes. On an Apple Silicon Mac, Docker Desktop builds amd64 through emulation (slower but works).

### AWS access

```bash
aws sts get-caller-identity        # must show your account and user
aws configure get region           # this guide uses us-east-1
```

**Permissions needed:** Terraform creates EC2 networking (VPC, subnets, NAT gateway, security groups), EKS, IAM roles, ECR, KMS and CloudWatch Logs. The simplest option is `AdministratorAccess` on a **personal or sandbox account**. Never use a production account for this lab.

**Quota:** the 3 nodes need 6 vCPUs. Check your on-demand quota is at least that:

```bash
aws service-quotas get-service-quota --service-code ec2 --quota-code L-1216C47A --query Quota.Value
```

### Get the code

```bash
git clone https://github.com/bankolejohn/kodekloud-records-store-web-app.git
cd kodekloud-records-store-web-app
git checkout kubernetes-eks
```

---

## Part 1: Run it locally with docker-compose

**Why start here:** you need a version that works before moving it. Every later comparison ("does EKS behave the same?") uses this as the baseline.

### 1.1 Environment file

The repo ships a root `.env.dev` with throwaway development passwords (database `dev_password_123`, Grafana `admin` / `dev_admin_123`). Use it as it is.

> `deploy/environments/setup-local-env.sh` creates a *different* file, `deploy/environments/.env.dev`, from the template. Either works. If you use that one, pass `--env-file deploy/environments/.env.dev` instead. Never put real passwords in either file.

### 1.2 Start the stack

```bash
docker-compose --env-file .env.dev up -d --build
docker-compose --env-file .env.dev ps
```

**Expect:** 13 services `Up`, including api, worker, db, rabbitmq, prometheus, grafana, alertmanager, alert-receiver, loki, fluent-bit, jaeger, pushgateway and blackbox-exporter.

**Put `--env-file .env.dev` on every compose command,** including `ps`, `logs` and `down`. Without it you get `The "POSTGRES_HOST" variable is not set` warnings. See [TROUBLESHOOTING.md](../TROUBLESHOOTING.md).

### 1.3 Use the app

```bash
curl -s -X POST localhost:8000/products -H 'Content-Type: application/json' \
  -d '{"name": "Abbey Road", "price": 25.99}'
for i in $(seq 1 10); do
  curl -s -o /dev/null -X POST localhost:8000/checkout \
    -H 'Content-Type: application/json' -d '{"product_id":1,"quantity":1}'
done
sleep 30
curl -s localhost:8000/orders | python3 -m json.tool | grep -c processed
```

**Expect:** `{"price":25.99,"id":1,"name":"Abbey Road"}`, then a count of about 10. Orders start as `pending`, and the worker turns them `processed` in the background, about 3 seconds each.

### 1.4 Open the tools

| Tool | URL | What to look at |
|---|---|---|
| Grafana | http://localhost:3000 (admin / dev_admin_123) | Dashboards: SLOs, Engineer, End-to-End Purchase Journey |
| Prometheus | http://localhost:9090/alerts | Rules load, nothing firing |
| Jaeger | http://localhost:16686 | Service `kodekloud-record-store-api-dev`, a `POST /checkout` trace |

### 1.5 Run the alert rule tests

```bash
./scripts/test_alert_rules.sh
```

**Expect:** `SUCCESS: 19 rules found`, `SUCCESS: 9 rules found`, then `SUCCESS` for the unit tests (21 tests). The same check runs in GitHub Actions on every change to `config/monitoring/`.

**Why:** a rule that queries a metric that doesn't exist never errors; it just never fires. These tests are what caught that. Background: [alerting-fix-walkthrough.md](alerting-fix-walkthrough.md).

---

## Part 2: Prove the alerts work locally

**Why:** an alert you've never seen fire is an alert you don't know works. Break two things and watch.

Watch delivered alerts in a second terminal:

```bash
docker-compose --env-file .env.dev logs -f alert-receiver
```

### 2.1 Worker down

```bash
docker-compose --env-file .env.dev stop worker
# wait about 3 minutes
```

**Expect** in the receiver:

```
ALERT-RECEIVER path=/webhook/critical status=firing alertname=CeleryWorkerNoConsumers severity=critical ...
```

Then restart the worker and wait for `status=resolved`, which comes about 4 minutes later:

```bash
docker-compose --env-file .env.dev start worker
```

**Why this alert matters:** checkout still returns 200 while the worker is down. No API alert can catch it. Background: [worker-ci-alerting-walkthrough.md](worker-ci-alerting-walkthrough.md).

### 2.2 Database down

```bash
docker-compose --env-file .env.dev stop db
for i in $(seq 1 200); do
  curl -s -o /dev/null -X POST localhost:8000/checkout \
    -H 'Content-Type: application/json' -d '{"product_id":1,"quantity":1}'
  curl -s -o /dev/null localhost:8000/products
  sleep 1
done
docker-compose --env-file .env.dev start db
```

**Expect:** `HighErrorRate` and `CheckoutErrorBudgetBurnFast` firing (critical), and `CheckoutErrorBudgetBurnMedium` and `Slow` pending, about 3 minutes in.

### 2.3 Stop the local stack (optional)

It doesn't conflict with the EKS part (port-forwards use different ports), but it uses memory.

```bash
docker-compose --env-file .env.dev down
```

---

## Part 3: Create the EKS cluster with Terraform

**What gets created:** a VPC (2 AZs, 1 NAT gateway), EKS 1.37, 3 × `t3.large` nodes, the EBS storage driver, and an ECR repository. That's 60 resources.

**Why each choice:** [kubernetes-migration-walkthrough.md, Step 1](kubernetes-migration-walkthrough.md#step-1-infrastructure-with-terraform).

```bash
cd infra/terraform

# Only your IP may reach the cluster API.
echo "allowed_api_cidrs = [\"$(curl -s https://checkip.amazonaws.com)/32\"]" > terraform.tfvars
cat terraform.tfvars

# Forces provider download from the registry. Needed if ~/.terraform.d/plugins
# has old providers (harmless if it doesn't).
export TF_CLI_CONFIG_FILE="$PWD/terraform.rc"

terraform init
terraform plan -out=eks.tfplan
```

**Expect:** `Plan: 60 to add, 0 to change, 0 to destroy.` Read the plan summary before applying. This is the habit that stops accidents.

```bash
terraform apply eks.tfplan          # about 15 minutes; billing starts now
```

**Expect** at the end:

```
Apply complete! Resources: 60 added, 0 changed, 0 destroyed.
cluster_name       = "kodekloud-records"
ecr_repository_url = "<account>.dkr.ecr.us-east-1.amazonaws.com/kodekloud-records"
```

Connect kubectl:

```bash
aws eks update-kubeconfig --region us-east-1 --name kodekloud-records
kubectl get nodes
cd ../..
```

**Expect:** 3 nodes, `Ready`, version `v1.37.x`.

**If `terraform init` says `no available releases match ... >= 6.59`:** you forgot the `TF_CLI_CONFIG_FILE` export.

---

## Part 4: Build and push the app image

**Why tag with the git commit:** `kubectl` can then tell you exactly which code is running, and rollbacks have a real target.

```bash
REPO=$(terraform -chdir=infra/terraform output -raw ecr_repository_url)
TAG=$(git rev-parse --short HEAD)
aws ecr get-login-password --region us-east-1 | docker login -u AWS --password-stdin "${REPO%%/*}"
docker build --platform linux/amd64 --provenance=false --sbom=false -t "$REPO:$TAG" .
docker push "$REPO:$TAG"
```

**Check that the right thing was pushed** (about 90 MB, not about 1 KB):

```bash
aws ecr describe-images --repository-name kodekloud-records --image-ids imageTag=$TAG \
  --query 'imageDetails[0].imageSizeInBytes'
```

**Why `--provenance=false --sbom=false`:** without them, Docker pushes a small attestation manifest first. It takes the tag, and because the repository's tags are immutable, the real image is rejected with `400 Bad Request`.

---

## Part 5: Deploy the app and the monitoring stack

```bash
APP_IMAGE="$REPO:$TAG" ./k8s/deploy.sh      # about 10–15 minutes
```

**What it does, in order:**

1. Namespaces `records` and `monitoring`, and a gp3 StorageClass.
2. Secrets with random passwords. These are never in git.
3. Helm charts: kube-prometheus-stack, Loki, Fluent Bit, Pushgateway and the blackbox exporter.
4. Jaeger and the alert receiver.
5. Your alert rules, as a PrometheusRule generated from `config/monitoring/*.yml`.
6. Your Grafana dashboards, as ConfigMaps.
7. Postgres, then RabbitMQ (each waited on until ready).
8. The API (2 replicas), the worker (3 replicas), and the ServiceMonitors and Probe.

**Expect** the last line: `==> Done. Open the UIs with: ./k8s/port-forward.sh`.

**If it fails part-way** (for example, `503 Service Unavailable` downloading a chart), run it again. Every step is safe to repeat.

**Check:**

```bash
kubectl get pods -n records
kubectl get pods -n monitoring
```

**Expect:** everything `Running` and ready (`1/1`, `2/2`, `3/3`). In `records`: `api` ×2, `worker` ×3, `postgres-0`, `rabbitmq-0`.

**How the Compose pieces map to Kubernetes:** [kubernetes-eks-guide.md §4](kubernetes-eks-guide.md#4-how-it-maps-from-docker-compose). **Why it's built this way:** [kubernetes-migration-walkthrough.md, Steps 3–4](kubernetes-migration-walkthrough.md#step-3-translate-the-app-to-kubernetes-objects).

---

## Part 6: Check every signal end to end

**Why:** "the pods are Running" proves nothing about monitoring. The worker showed `Running` while processing nothing during the first deploy.

Open the UIs (keep this terminal open; it prints the Grafana password):

```bash
./k8s/port-forward.sh
```

In another terminal, start steady traffic from inside the cluster:

```bash
kubectl apply -f k8s/chaos/traffic.yaml
```

Wait 2 minutes, then check each signal:

| Signal | How to check | Expect |
|---|---|---|
| API works | `curl -s localhost:18000/orders \| head -c 200` | JSON orders, many `processed` |
| Scrape targets | http://localhost:19090/targets | `kodekloud-record-store-api` (2), `rabbitmq`, `blackbox-health`, pushgateway: all UP |
| App metrics | Prometheus: `sum(rate(kodekloud_http_requests_total{route="/checkout"}[1m]))` | About 1.3 |
| Worker metrics | `sum(celery_tasks_total) by (task_name, status)` | `success` counts growing |
| Queue | `rabbitmq_detailed_queue_consumers{queue="celery"}` | `3` |
| Rules | http://localhost:19090/rules | Groups `Cause Alerts`, `Worker Alerts`, `KodeKloud_Records_Checkout_SLOs`, `SLI_*`, all OK |
| Dashboards | http://localhost:13000, folder "KodeKloud Records" | 7 dashboards. (On 2026-12-30 they were confirmed to load; not every panel was checked for data. A panel showing "No data" usually means a metric or label name mismatch: see [TROUBLESHOOTING.md](../TROUBLESHOOTING.md).) |
| Logs | Grafana, Explore, Loki: `{namespace="records", app="api"} \|= "request_processed"` | JSON lines containing `trace_id` |
| Log to trace | Open a log line, click the **TraceID** link | Opens the trace in Jaeger |
| Traces | http://localhost:26686, service `kodekloud-record-store-api`, operation `POST /checkout` | Each trace has spans from **both** api and worker |
| Alert delivery | `kubectl -n monitoring logs deploy/alert-receiver` | `listening on :5001` (alerts appear in Part 7) |

**Always firing, by design:** `Watchdog` and `InfoInhibitor`. They are built-in heartbeat alerts, routed to a `null` receiver. `CheckoutLatencyTooHigh` also fires under this traffic, because the app adds a 0.5–2 s delay to 20% of checkouts on purpose.

**If a port-forward stops answering** (after a rollout or a network drop), stop `port-forward.sh` with Ctrl+C and start it again.

**If `kubectl` starts timing out:** your public IP has probably changed. See Part 8.4.

---

## Part 7: Incident exercise

**Why:** this is the part that trains you for on-call. You'll see an alert fire for a real reason, diagnose it from telemetry alone, fix it, and write it up.

### 7.1 Cause it

```bash
kubectl -n records scale deploy/worker --replicas=1
```

With 1 worker and the traffic generator running, orders arrive at about 1.3/s but only about 0.6/s get processed.

### 7.2 Detect

Watch for `CeleryQueueBacklog` (warning) at http://localhost:19090/alerts and in `kubectl -n monitoring logs -f deploy/alert-receiver`. It goes pending when the queue passes 100, then fires 5 minutes later. That's about 7 minutes in total.

### 7.3 Diagnose using only telemetry

Follow [runbooks/worker.md §4](runbooks/worker.md#4-backlog). In Prometheus:

```promql
sum(rate(kodekloud_http_requests_total{route="/checkout"}[5m]))        # arriving
sum(rate(celery_tasks_total{task_name="process_order"}[5m]))            # processed
rabbitmq_detailed_queue_messages_ready{queue="celery"}                  # backlog
sum(rate(container_cpu_usage_seconds_total{namespace="records",container="worker"}[5m]))  # CPU
```

**Expect (from the 2026-12-30 run):** 1.28 arriving, 0.63 processed, the backlog growing by about 75 per minute, worker CPU 0.09 cores. Arrivals are higher than processing and CPU is low, so the limit is parallelism, not CPU.

**Customer impact from traces:** in Jaeger, open a recent worker trace and compare the start of `POST /checkout` with the start of `process_order_task`. In the 2026-12-30 run the gap was 246–279 s.

### 7.4 Mitigate

```bash
kubectl -n records scale deploy/worker --replicas=3
```

**Expect:** processing about 1.9/s within a minute, the backlog falling, the alert resolved after about 10 minutes, and a `status=resolved` message in the receiver.

### 7.5 Write the postmortem

Use [postmortems/2026-12-30-order-processing-backlog.md](postmortems/2026-12-30-order-processing-backlog.md) as the template: summary, impact, timeline, root cause, what went well and badly, action items. Use **your** timestamps and numbers.

More exercises (worker down, database down, node drain, bad deploy): [kubernetes-eks-guide.md §8](kubernetes-eks-guide.md#8-practice-exercises).

---

## Part 8: Destroy everything

**Why the order matters:** Kubernetes created EBS disks for Prometheus, Loki, Postgres and RabbitMQ (37 GB in total). Terraform didn't create them, so `terraform destroy` doesn't know about them. If the cluster goes first, the disks are left behind and keep billing. Delete them through Kubernetes while the storage driver is still running.

### 8.1 Remove what runs in the cluster

Stop `port-forward.sh` with Ctrl+C, then:

```bash
kubectl delete -f k8s/chaos/traffic.yaml --ignore-not-found
helm -n monitoring uninstall kps loki fluent-bit pushgateway blackbox
kubectl delete namespace records monitoring
```

**Why `helm uninstall` first:** the Prometheus and Alertmanager objects carry a finalizer that only the Prometheus Operator removes. Deleting the namespace first removes the operator, and the namespace gets stuck in `Terminating`. If that happens anyway, it doesn't block the next steps.

### 8.2 Check the disks are gone

```bash
aws ec2 describe-volumes --filters Name=tag-key,Values=kubernetes.io/created-for/pvc/name \
  --query 'Volumes[].VolumeId'
```

**Expect:** `[]`. It can take a minute or two; repeat until it is empty. **Do not run `terraform destroy` until it is.**

### 8.3 Destroy the infrastructure

```bash
cd infra/terraform
export TF_CLI_CONFIG_FILE="$PWD/terraform.rc"
terraform plan -destroy -out=destroy.tfplan     # expect: 60 to destroy
terraform apply destroy.tfplan                  # about 13 minutes
terraform state list | wc -l                    # expect: 0
cd ../..
```

**Expect:** `Apply complete! Resources: 0 added, 0 changed, 60 destroyed.` The node group takes the longest (about 8 minutes).

### 8.4 If `kubectl` or Terraform can't reach the cluster

The cluster API only accepts the IP addresses in `terraform.tfvars`. If your IP changed (it did during the 2026-12-30 run, after a network drop), add the new one:

```bash
cd infra/terraform
echo "allowed_api_cidrs = [\"<old-ip>/32\", \"$(curl -s https://checkip.amazonaws.com)/32\"]" > terraform.tfvars
terraform apply -target='module.eks.aws_eks_cluster.this[0]'
```

**Why `-target`:** a full plan also lists the add-ons as changing (the module looks up the latest version every time). Targeting only the cluster changes only the IP list.

### 8.5 Check nothing is left

```bash
aws eks list-clusters --query clusters
aws ec2 describe-instances --filters Name=tag:eks:cluster-name,Values=kodekloud-records \
  Name=instance-state-name,Values=pending,running,stopping,stopped --query 'Reservations[].Instances[].InstanceId'
aws ec2 describe-nat-gateways --filter Name=tag:Project,Values=kodekloud-records \
  Name=state,Values=pending,available --query 'NatGateways[].NatGatewayId'
aws ec2 describe-addresses --filters Name=tag:Project,Values=kodekloud-records --query 'Addresses[].AllocationId'
aws ec2 describe-vpcs --filters Name=tag:Project,Values=kodekloud-records --query 'Vpcs[].VpcId'
aws ec2 describe-volumes --filters Name=tag-key,Values=kubernetes.io/created-for/pvc/name --query 'Volumes[].VolumeId'
aws elbv2 describe-load-balancers --query 'LoadBalancers[].LoadBalancerName'
aws ecr describe-repositories --repository-names kodekloud-records    # expect RepositoryNotFoundException
```

**Expect:** every command returns `[]`, except the last, which returns an error that the repository doesn't exist.

**Left on purpose:** the cluster's KMS key is scheduled for deletion, not deleted at once. That's how AWS deletes KMS keys, and a key waiting to be deleted isn't billed. Your `~/.kube/config` still has an entry for the deleted cluster; remove it with `kubectl config delete-context <name>` if you like.

---

## What to read next

| If you want | Read |
|---|---|
| Why the alerts were rewritten, and SLO burn-rate alerts | [alerting-fix-walkthrough.md](alerting-fix-walkthrough.md) |
| Worker monitoring, CI, alert delivery, Slack setup | [worker-ci-alerting-walkthrough.md](worker-ci-alerting-walkthrough.md) |
| Why each Kubernetes and Terraform choice was made, and how problems were debugged | [kubernetes-migration-walkthrough.md](kubernetes-migration-walkthrough.md) |
| Reference: file layout, design trade-offs, gotchas, more exercises | [kubernetes-eks-guide.md](kubernetes-eks-guide.md) |
| What went wrong on the first deploy | [postmortems/2026-12-30-first-eks-deploy.md](postmortems/2026-12-30-first-eks-deploy.md) |
| How to respond to each alert | [runbooks/](runbooks/) |
