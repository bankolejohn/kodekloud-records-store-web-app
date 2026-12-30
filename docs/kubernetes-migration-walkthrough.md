# Walkthrough: Moving the App and Its Observability Stack from docker-compose to EKS

This is a record of the move, step by step, in the order it happened. For each step it covers what was done, how, why it was done that way, and how it was checked. Use it to learn the reasoning and to repeat the move on another project.

- **Commands to run the result:** [kubernetes-eks-guide.md](kubernetes-eks-guide.md)
- **The two incidents along the way:** [postmortems/](postmortems/)

**Starting point:**

- The app runs in docker-compose: API, worker, Postgres, RabbitMQ, Prometheus, Grafana, Loki, Fluent Bit, Jaeger, Alertmanager.
- Alert rules are tested with `promtool`.

**End point:**

- The same app runs on EKS 1.37, with the monitoring stack most companies use on Kubernetes.
- The same alert rules and dashboards are reused, not rewritten.
- Metrics, logs and traces were each checked end to end.
- Alerts were proven on real incidents.

---

## Step 0: Decide what changes and what stays

**What:** before writing anything, I decided which parts of the Compose setup to keep and which to replace with the Kubernetes equivalent.

| Keep (same files, same behaviour) | Replace (Kubernetes way) |
|---|---|
| App code and Docker image | `docker-compose.yaml` becomes Deployments, StatefulSets and Services |
| `alert_rules.yml`, `sli_rules.yml` and their tests | `prometheus.yml` scrape jobs become ServiceMonitor and Probe objects |
| Grafana dashboard JSON | Grafana provisioning folder becomes labelled ConfigMaps |
| Alert routing logic | Hand-run Prometheus/Grafana/Alertmanager become `kube-prometheus-stack` |
| Alert receiver code | `.env.dev` becomes a ConfigMap plus a Secret |

**Why:** a migration should change the platform, not the behaviour. If the rules and dashboards are rewritten during the move, it's impossible to tell whether a difference comes from the platform or from the rewrite. Keeping them gives a baseline: the same alerts should fire for the same failures.

**Lesson learned the hard way:** I broke this principle once by also upgrading RabbitMQ from 3 to 4 during the move, and it caused the worst bug of the day (Step 6).

---

## Step 1: Infrastructure with Terraform

**What:** `infra/terraform/` creates a VPC, an EKS cluster with 3 nodes, the EBS storage driver and an ECR registry. That's 60 AWS resources.

**How:**

1. Checked the account first:
   - no existing EKS clusters
   - a vCPU quota of 16, which allows 3 × 2 vCPU nodes
   - an x86 laptop, so the images build for the nodes' architecture without cross-building
2. Looked up the current versions instead of using remembered ones: EKS module 21.31, VPC module 6.9, Kubernetes 1.37 (the EKS default).
   ```bash
   curl -s https://registry.terraform.io/v1/modules/terraform-aws-modules/eks/aws | python3 -c "import json,sys; print(json.load(sys.stdin)['version'])"
   aws eks describe-cluster-versions --query 'clusterVersions[].[clusterVersion,defaultVersion]' --output text
   ```
3. Downloaded the module source and read its `variables.tf`. Version 21 renamed inputs (`name` instead of `cluster_name`, `kubernetes_version` instead of `cluster_version`), and most online examples still use the old names.
4. `terraform plan` before `apply`, and checked the summary: `60 to add, 0 to change, 0 to destroy`.

**Why each choice:**

| Choice | Why | Production difference |
|---|---|---|
| Official `terraform-aws-modules` | Widely used and maintained; saves writing about 60 resources by hand | Same |
| Nodes in private subnets, 2 AZs | Nodes get no public IPs | 3 AZs |
| One NAT gateway | About $32/month per gateway | One per AZ, so one AZ failing doesn't cut off the others |
| API endpoint public but limited to my IP (`/32`) | `kubectl` works from the laptop without a VPN, and the API isn't open to the internet | Private endpoint plus VPN or bastion |
| `enable_cluster_creator_admin_permissions` | The IAM user running Terraform becomes cluster admin through an EKS access entry, not the old `aws-auth` ConfigMap | Access entries per team or role |
| EBS CSI driver with **Pod Identity** | Only the driver's service account gets EBS permissions. The quick alternative, attaching the policy to the node role, would give every pod on the node EBS rights. | Same |
| 3 × `t3.large` | The monitoring stack alone needs about 4 GB of memory, and small instances hit per-node pod limits (they have few IP addresses for pods) | Sized from load tests |
| ECR with immutable tags | A tag always means the same image, so `:08bbcab` can't be overwritten | Same, plus lifecycle rules |
| Local state file | One person, short-lived lab | S3 backend with locking |

**Problem met: `terraform init` couldn't find the AWS provider.**

```
no available releases match the given constraints >= 6.0.0, >= 6.28.0, >= 6.59.0
```

- **First guess (wrong):** a network problem. The first attempts did time out, and retrying didn't help.
- **How it was found:**
  1. Asked the registry directly. It listed versions up to 6.75, so the versions existed.
  2. Ran `TF_LOG=TRACE terraform init`. The trace showed Terraform requesting versions of every provider except `aws`.
  3. The debug log mentioned `~/.terraform.d/plugins`. It contained an old `aws/5.30.0`.
- **Cause:** when a provider exists in that folder, Terraform treats the folder as the *only* source for that provider (an "implied local mirror"). It never asks the registry, and 5.30 doesn't satisfy `>= 6.59`.
- **Fix:** a project-level `infra/terraform/terraform.rc` with `provider_installation { direct {} }`, used through `export TF_CLI_CONFIG_FILE=...`. It doesn't touch your global setup, which other projects may rely on.
- **Lesson:** when a tool says something doesn't exist but you can see it, look for local configuration or caches that override the normal lookup.

**Checked:** `kubectl get nodes` showed 3 nodes `Ready` on `v1.37.4`, and the system add-ons were running, including the EBS CSI driver.

---

## Step 2: Build and push the image

**What:** one image for both API and worker, tagged with the git commit (`3594109`, later `08bbcab`).

**Why tag with the commit:** at any time, `kubectl get deploy -o wide` tells you exactly which code is running. `:latest` can't do that, and you can't roll back to "the previous latest".

**Problem met:** `docker push` failed with `400 Bad Request` on the manifest, but ECR showed an image of 1,418 bytes under the tag.

- **How it was found:** `docker manifest inspect` showed the tag pointed at a manifest with about 1 KB of layers. That was a build-provenance attestation, not the app.
- **Cause:** recent Docker builds attach provenance and SBOM manifests. The attestation was pushed first and took the tag, and because the tag is immutable, the real image's manifest was then rejected.
- **Fix:** delete the broken entry (it was mine, minutes old), then build with `--provenance=false --sbom=false`. The final image is about 90 MB.
- **Lesson:** "the push failed" and "the image exists" can both be true. Check what the tag actually points to.

---

## Step 3: Translate the app to Kubernetes objects

**What:** `k8s/app/*.yaml`, one file per component, numbered in apply order.

| Compose idea | Kubernetes object | Why that object |
|---|---|---|
| `api` service | Deployment (2 replicas) + Service | Stateless, so any pod can serve any request. 2 replicas so a restart or node loss doesn't take it down. |
| `worker` | Deployment | Stateless; scale by adding replicas |
| `db`, `rabbitmq` | StatefulSet + PersistentVolumeClaim | Stable name (`postgres-0`) and a disk that follows the pod when it moves |
| `.env.dev` settings | ConfigMap `records-config` | Plain settings, visible to anyone with read access |
| `.env.dev` passwords | Secret `records-db`, generated by `deploy.sh` with `openssl rand` | Never in git, and different on every cluster |
| `depends_on` | Nothing. Restarts and readiness probes instead. | Kubernetes has no start order. The API crash-loops until Postgres is up, then recovers by itself. |

**Design decisions in the manifests, and why:**

- **API readiness and liveness probes both use `/health`**, which I checked doesn't touch the database (`main.py`: it returns a fixed response). **Why it matters:** if liveness checked the database, a database outage would make Kubernetes restart every API pod over and over. That turns a database problem into an API outage and hides the real cause.
- **Worker liveness probe uses `celery inspect ping`**, because Celery has no HTTP endpoint. It asks the worker, through the broker, whether it is alive.
- **`maxUnavailable: 0` on the API rollout:** a new pod must be ready before an old one is removed, so a deploy never reduces capacity.
- **`topologySpreadConstraints`:** spread API pods across nodes, so one node failure doesn't take both.
- **Memory limits but no CPU limits:**
  - **Memory:** a pod that leaks memory is stopped before it starves its neighbours.
  - **CPU:** limits throttle a pod even when the node has spare CPU, which shows up as unexplained latency.
- **`allowPrivilegeEscalation: false`:** a basic hardening step that costs nothing.
- **A `gp3` StorageClass marked default:** new EKS clusters mark no StorageClass as default, so PVCs without a class stay `Pending` forever. gp3 is also cheaper and faster than gp2.
- **`PGDATA` set to a subdirectory:** a new EBS volume contains `lost+found`, and Postgres refuses to start in a directory that isn't empty.

---

## Step 4: The monitoring stack

### Why `kube-prometheus-stack` and not the Compose containers as they are

It's the standard. One Helm chart installs:

- the **Prometheus Operator**
- Prometheus and Alertmanager
- Grafana with about 25 Kubernetes dashboards
- **node-exporter**, for node CPU, memory and disk
- **kube-state-metrics**, for pod restarts, rollout status and Pending pods
- about 30 groups of tested alerts for the cluster itself

Writing all of that by hand would take weeks and be worse.

### The key idea: the Operator

In Compose, you edit `prometheus.yml` to add a scrape target. In Kubernetes with the Operator, you create **Kubernetes objects** that describe what to monitor, and the Operator writes Prometheus's config from them:

| Object | Describes | Replaces |
|---|---|---|
| `ServiceMonitor` | "Scrape the pods behind this Service on this port and path" | A `scrape_configs` job |
| `Probe` | "Have the blackbox exporter check this URL" | The `blackbox-health` job |
| `PrometheusRule` | Alert and recording rules | `rule_files` |

**Why this is better:** each team ships its ServiceMonitor next to its Deployment. Monitoring becomes part of the app's manifests, and nobody edits a central config file.

**A setting that catches everyone:** by default the Operator only picks up ServiceMonitors and rules that carry the Helm release's labels. I set `serviceMonitorSelectorNilUsesHelmValues: false` (and the same for rules, probes and pod monitors) so it picks up all of them. Without that, our ServiceMonitors would be silently ignored.

### Reusing the existing rules without copying them

`scripts/render_k8s_rules.py` reads `config/monitoring/alert_rules.yml` and `sli_rules.yml` and wraps their groups in a `PrometheusRule` object.

**Why not copy the rules into a YAML file under `k8s/`:**

- Two copies drift apart. The first walkthrough was about exactly that kind of silent mismatch.
- With one source, the `promtool` tests and CI keep checking the rules that actually run in Kubernetes.

**Keeping label values the same:** the rules and dashboards use `job="kodekloud-record-store-api"`, `job="blackbox-health"` and `job="rabbitmq"`. A ServiceMonitor would normally set `job` to the Service name (`api`), which would break those rules silently. So each ServiceMonitor relabels `job` to the old value, and the Probe sets `jobName: blackbox-health` and adds `endpoint: /health`, which the availability SLI uses.

### Logs, traces and the rest

| Piece | Choice | Why |
|---|---|---|
| Loki | Helm chart in **SingleBinary** mode, logs on a 10Gi disk, memory caches off | The chart's default is a scaled-out setup with S3 and caches requesting several GB each. That's sized for large clusters. |
| Fluent Bit | DaemonSet, one pod per node, tailing `/var/log/containers/*.log` | Every pod's stdout lands in that folder on its node, so one agent per node collects everything without changing the app |
| Loki labels | `namespace`, `app`, `container` only | Each unique label combination is a separate stream in Loki. Pod names or trace IDs as labels would create millions. Trace IDs stay inside the log line and are searchable. |
| Jaeger | v2 all-in-one, traces in memory | Smallest working setup. Production would use Tempo or Jaeger with real storage. |
| Pushgateway | Helm chart, `honorLabels: true` | Keeps the `job`, `instance` and `pid` labels the worker pushes, instead of replacing them with the Pushgateway's |
| Alertmanager config | In Helm values, same routes, receivers pointing at the in-cluster `alert-receiver` | `Watchdog` and `InfoInhibitor` (built-in, always firing on purpose) go to a `null` receiver so they don't spam |
| Disabled scrapes | `kubeControllerManager`, `kubeScheduler`, `kubeEtcd`, `kubeProxy` | EKS runs the control plane, so these can't be scraped. Left on, they'd create permanently firing "target down" alerts. |
| Grafana data sources | Loki and Jaeger added; Loki has a **derived field** that turns `"trace_id":"..."` in a log line into a link to the trace | This is the log-to-trace correlation, configured once |
| Dashboards | Each JSON file becomes a ConfigMap with label `grafana_dashboard=1`, applied **server-side** | Grafana's sidecar watches for that label. Server-side apply because the SLO dashboard (52 KB) is too big for the annotation client-side apply stores. |

### Pinned versions

Every chart version is pinned in `deploy.sh`:

| Chart | Version |
|---|---|
| `kube-prometheus-stack` | 96.13.1 |
| `loki` | 7.8.0 |
| `fluent-bit` | 0.59.1 |
| `prometheus-pushgateway` | 3.11.2 |
| `prometheus-blackbox-exporter` | 13.0.1 |

**Why:** an unpinned chart can change on the next install without anyone changing anything.

### `deploy.sh` is safe to re-run

It uses `helm upgrade --install` and `kubectl apply`, and creates secrets only if they're missing. **Why it mattered:** the first run failed at the Loki chart download with a temporary GitHub `503`. I re-ran it and it carried on from where it stopped. A script that only works once can't be relied on to fix a broken environment.

---

## Step 5: The first deploy failed, and how it was debugged

The full story is in [postmortems/2026-12-30-first-eks-deploy.md](postmortems/2026-12-30-first-eks-deploy.md). Here is the method, which applies to any failing pod:

```bash
kubectl -n records get pods                       # 1. what state? (CrashLoopBackOff, Pending, Running but 0/1)
kubectl -n records logs deploy/api --tail 30      # 2. what did the app say?
kubectl -n records describe pod -l app=worker     # 3. what did Kubernetes do? (Events: probe failures, OOMKilled)
kubectl -n records exec deploy/worker -- env      # 4. what does the pod actually see?
```

| Symptom | Found by | Cause | Fix |
|---|---|---|---|
| API `CrashLoopBackOff`, `invalid literal for int() ... 'tcp:'` | Step 2 (logs), then step 4 (`env`) showed `POSTGRES_PORT=tcp://172.20.152.120:5432` | Kubernetes injects `<SERVICE>_PORT` variables for every Service. Ours was called `postgres`. | `enableServiceLinks: false` |
| Worker `Running` but restarting; orders stay `pending` | Step 3: liveness probe timing out. Step 2: logs stuck at `mingle`, then `transient_nonexcl_queues is deprecated` | RabbitMQ 4.4 rejects Celery 5.3's temporary queues | RabbitMQ 3.13, the version Compose uses |
| No traces | Worker logs: export to `jaeger:4317` failing | `telemetry.py` ignored `OTEL_EXPORTER_OTLP_ENDPOINT` | Read the variable (code change, new image) |

**Why the worker bug is the important one:** the pod said `Running`. Without the `CeleryWorkerNoConsumers` alert, the only symptom would have been customers asking where their orders were. It fired at 11:12 and resolved at 11:22 when the fix landed.

**Why the tracing bug hid in Compose:** the hardcoded name `jaeger` happened to match the Compose service name. Moving platforms exposes assumptions like this. Treat the first deploy on a new platform as a test.

---

## Step 6: Check every signal end to end

**What:** for each signal, I sent traffic and found that traffic in the tool, instead of trusting that the pods were "Running".

| Signal | Check | Result |
|---|---|---|
| Metrics | Query `up` for each job, then `sum(kodekloud_http_requests_total) by (job)` | All targets `1`; requests counted |
| Worker metrics | `sum(celery_tasks_total) by (task_name, status)` and `rabbitmq_detailed_queue_consumers{queue="celery"}` | 15 orders processed, 1 consumer |
| Blackbox | `probe_success{job="blackbox-health"}` | `1` |
| Logs | Loki query `{namespace="records", app="api"} \|= "request_processed"` through Grafana | JSON lines with `trace_id` |
| Traces | Jaeger search for `POST /checkout` | Each trace contains spans from **both** the API and the worker. The trace context travels with the Celery task across RabbitMQ. |
| Grafana | Health of each data source, list of dashboards | Prometheus OK, Loki OK, Jaeger failed (below); 7 app dashboards in the "KodeKloud Records" folder |
| Rules | `/api/v1/rules`, our groups only | 7 groups, 28 rules, 0 unhealthy |
| Alert delivery | `kubectl -n monitoring logs deploy/alert-receiver` | Firing and resolved messages for the incidents in Step 5 |

**Problem met: Grafana's Jaeger data source returned 404.**

- **How it was found:** `curl localhost:26686/api/services` returned 404, but `/api/v3/services` worked.
- **Cause:** Jaeger 2.23 no longer serves the old `/api/*` query endpoints, which Grafana's Jaeger plugin still uses.
- **Fix:** I tried older versions until one served both APIs. 2.20.0 did, so it's pinned.
- **Lesson:** "the service is up" doesn't mean "its clients can use it". Check the integration, not only the component.

**Problems met while checking (network, not the cluster):**

- **`kubectl` started timing out after the laptop's network dropped.** My public IP had changed from `102.93.57.227` to `102.89.83.81`, and the cluster API only accepted the old one. I added the new IP to `terraform.tfvars` and applied with `-target='module.eks.aws_eks_cluster.this[0]'`.
  - **Why target the cluster only:** the full plan also wanted to update all 5 add-ons, because the module looks up the latest add-on version on every plan. Applying that untargeted could have upgraded add-ons by accident.
- **A port-forward to a Service stopped working after a rollout.** `port-forward svc/x` picks one pod when it starts. When that pod is replaced, the forward breaks. Restart it after rollouts.
- **The Kubernetes API proxy (`kubectl get --raw .../proxy/...`) kept timing out on a weak network.** Querying Loki through Grafana's data source proxy worked instead.

---

## Step 7: The incident exercise

**What:** run steady synthetic traffic from inside the cluster (`k8s/chaos/traffic.yaml`), so the test doesn't depend on the laptop's network.

**What happened:** the traffic itself caused a real incident.

1. **Detected:** the queue grew by about 75 messages per minute, and `CeleryQueueBacklog` fired at 11:57.
2. **Diagnosed** in about 1 minute with the runbook:
   - 1.28 checkouts arriving per second, but only 0.63 orders processed
   - 1 consumer and 0 failures, so the worker was healthy, just too slow
   - worker CPU at 0.09 cores, so the limit was how many tasks run in parallel, not CPU
3. **Measured the customer impact from traces:** 246–279 seconds between checkout and the worker starting on the order.
4. **Mitigated** by scaling the worker to 3 replicas. Throughput went to 1.87 orders per second, and the alert resolved at 12:09:50.

**Why it's in the walkthrough:**

- **CPU-based autoscaling would never have helped,** because the worker's CPU stayed near zero. Before autoscaling anything, find the real bottleneck. Here, autoscaling on queue depth (KEDA) is the right tool.
- **Traces turned "the queue is long" into "customers wait 4.5 minutes".** That's how you explain impact to people who don't read graphs.

Full write-up: [postmortems/2026-12-30-order-processing-backlog.md](postmortems/2026-12-30-order-processing-backlog.md).

---

## Method to reuse on any migration to Kubernetes

1. **Change the platform, not the behaviour.** Keep the same versions, rules and dashboards, and upgrade separately later.
2. **Look up current versions and read the module or chart source** before writing config. Examples online are often for older major versions.
3. **Keep one source of truth** for alert rules and dashboards, and generate the Kubernetes objects from it.
4. **Probe design:** liveness only checks the process itself; it never depends on downstream services.
5. **Debug pods in a fixed order:** status, then logs, then events (`describe`), then what the pod actually sees (`env`, `exec`).
6. **Check each signal end to end with real traffic**, including the integrations (data sources, log-to-trace links, alert delivery).
7. **Make scripts safe to re-run** and pin every version.
8. **Generate load and watch what breaks first.** It's usually not what you expected.
9. **Plan the teardown before the build,** and know which resources Terraform doesn't own (EBS volumes behind PVCs).
