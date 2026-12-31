# Deep Dive: Choosing Kubernetes Resources When Moving from docker-compose

This guide explains **how to decide** which Kubernetes object each part of a docker-compose app should become, and why. Every rule is shown with the real choice made in this repo, so you can check it against working files. The last sections give a step-by-step method and a worksheet for migrating any Compose project.

**Who it's for:** an engineer who knows Docker and docker-compose and has been asked to "move this to Kubernetes".

**Related docs:**
- [REPLICATE.md](REPLICATE.md): run this repo's migration yourself, step by step.
- [kubernetes-migration-walkthrough.md](kubernetes-migration-walkthrough.md): what happened during this repo's migration, including the bugs.
- This file: the reasoning you need to make those decisions on your own.

---

## 1. What docker-compose already does, and what it doesn't

A common belief is that Compose doesn't orchestrate and has no self-healing. That's not quite right, and the difference matters when you explain your choices.

**Compose does orchestrate containers on one machine.** It starts services in dependency order (`depends_on`), creates networks so services find each other by name, manages named volumes, and restarts crashed containers if you ask it to (`restart: always`). That restart policy is a basic form of self-healing.

What Compose can't do comes mostly from being built for **one machine** and for **"start these containers"** rather than **"keep the system in this state"**:

| Need | docker-compose | Kubernetes |
|---|---|---|
| Restart a crashed container | Yes, if `restart:` is set. In this repo, `jaeger`, `loki` and `fluent-bit` have no `restart:`, so if they crash they stay down. | Always, for every workload controller |
| Restart a container that is running but stuck (hung, deadlocked) | No. A Compose `healthcheck` marks it `unhealthy` but does not restart it. | Yes: a failing **liveness probe** restarts it |
| Stop sending traffic to a container that isn't ready | No | Yes: a failing **readiness probe** removes it from its Service |
| Survive the machine dying | No: everything on that machine stops | Pods are rescheduled onto healthy nodes |
| Run across many machines | No | Yes, the scheduler places pods using their resource requests |
| Update with no downtime | No: `up -d` replaces containers in place | Rolling updates with `maxUnavailable` and `maxSurge`, plus rollback |
| Scale out | `--scale worker=3`, on one machine only | `replicas: 3`, spread across nodes, or autoscaled |
| Keep secrets separate from settings | Both live in `.env` files | Separate `ConfigMap` and `Secret` objects with access control |
| Find services by name | Yes, by Compose service name on its network | Yes, through cluster DNS (`api.records.svc`) |
| Storage | Named volumes on the local disk | Volumes requested from the cloud (EBS here) that follow the pod to another node |
| Who may change what | Anyone with access to the Docker daemon (effectively root) | Role-based access control per namespace and resource |

**The real shift is from imperative to declarative.** With Compose you run a command that does something now. With Kubernetes you store a description of the state you want, and controllers keep working until the cluster matches it. Section 2 explains this, and every later section builds on it.

---

## 2. The core idea: desired state and controllers

Everything in Kubernetes follows the same pattern:

1. You `kubectl apply` an object that describes what you want, for example "2 copies of the API running image X".
2. The object is stored in the cluster's database (etcd).
3. A **controller** for that kind of object watches it in a loop: *what is wanted? what actually exists? what action closes the gap?*
4. It keeps doing this forever, not just once.

This loop is where self-healing comes from. When a node died, nobody "restarted" the API. The Deployment's controller saw 1 pod where 2 were wanted and created another one.

**Consequence: you almost never create Pods directly.** A Pod is the smallest unit (one or more containers that share a network address and volumes), but a bare Pod has no controller. If it dies, or its node dies, nothing replaces it. You create a **workload controller** (Deployment, StatefulSet, DaemonSet, Job) that creates and replaces Pods for you. Choosing *which* controller is most of the work in a migration.

```
Deployment ──manages──> ReplicaSet ──manages──> Pods      (api, worker)
StatefulSet ──manages────────────────────────> Pods       (postgres-0, rabbitmq-0)
DaemonSet  ──manages────────────────────────> one Pod per node (fluent-bit)
Job        ──manages────────────────────────> Pods that run to completion
```

---

## 3. The decision questions

For each Compose service, answer these questions in order. Each answer picks one or more Kubernetes objects.

| # | Question | Answer leads to |
|---|---|---|
| 1 | Does it run forever, or do a task and exit? | Exits: **Job** (once) or **CronJob** (on a schedule). Forever: go on. |
| 2 | Must exactly one copy run on **every node**? | Yes: **DaemonSet**. No: go on. |
| 3 | Does each copy need its **own stable name and its own disk**, kept across restarts? | Yes: **StatefulSet**. No: **Deployment**. |
| 4 | Does anything connect **in** to it? | Yes: a **Service** in front of it. No (it only connects out): no Service. |
| 5 | Must it be reachable from **outside** the cluster? | Yes: **Ingress** (HTTP) or a `LoadBalancer` Service. For admins only: `kubectl port-forward`. |
| 6 | What settings does it read? | Plain settings: **ConfigMap**. Passwords, keys, tokens: **Secret**. |
| 7 | Does it write data that must survive a restart? | Yes: **PersistentVolumeClaim** (through a StorageClass). |
| 8 | How do you know it's healthy, and how much CPU and memory does it need? | **Probes** and **resource requests and limits** in the pod spec |
| 9 | Is it third-party software with a maintained Helm chart or Operator? | Yes: install it with **Helm** instead of writing manifests yourself |

The next sections go through each question with this repo's examples.

---

## 4. Workload controllers in detail

### 4.1 Deployment: for stateless, interchangeable copies

**Use it when:** any copy can handle any request, copies can be created and destroyed freely, and none of them needs to keep data on its own disk.

**What it gives you:**
- **A replica count kept true:** pods that die are replaced.
- **Rolling updates:** new pods come up before old ones go, and you can roll back with `kubectl rollout undo`.
- **Random pod names** (`api-644565dffc-dv4l4`). Nothing should depend on a particular pod.

**In this repo:**

| Component | Why a Deployment |
|---|---|
| `api` (2 replicas) | Each request is independent. All state lives in Postgres. Two replicas so a restart or one node failure doesn't cause an outage. |
| `worker` (3 replicas) | Each Celery worker takes jobs from the shared queue; any worker can process any job. Scaling is just changing `replicas`. |
| `alert-receiver`, `traffic` | Stateless helpers |
| Grafana, kube-state-metrics, the Prometheus Operator, Pushgateway, blackbox exporter | Chosen by their Helm charts: all stateless or kept that way |
| `jaeger` (1 replica) | A deliberate compromise, see below |

**A Deployment that isn't really stateless: Jaeger.** Jaeger here keeps traces in memory, so a restart loses them, and with 2 replicas each one would hold only half the traces. It's still a Deployment because nothing *else* about it needs identity, and losing lab traces is acceptable. The honest fix in production is to move its state out: store traces in a database or object storage (Jaeger with Elasticsearch or Cassandra, or Grafana Tempo with S3). Then it becomes truly stateless and can scale. **General rule: make a service stateless by moving its state out, then use a Deployment. Use a StatefulSet only for the component that actually holds the state.**

**Grafana is another example.** In Compose it had a `grafana_data` volume. In Kubernetes the chart's default is no persistent storage (`persistence.enabled: false`). Dashboards come from ConfigMaps, data sources from Helm values, and the admin password from a Secret, so a restart rebuilds the same Grafana. The trade-off: anything someone creates by hand in the Grafana UI disappears on restart. That's intended here, because dashboards belong in git.

**Things that need no Service:** the `worker` only connects **out** to RabbitMQ and Postgres. Nothing connects to it, so it has no Service (question 4). That's a common rookie mistake in reverse: creating a Service for every Deployment.

### 4.2 StatefulSet: for copies that each need an identity and a disk

**Use it when:** each copy has its own data that must stay with it, or the software expects stable names (for example `postgres-0` or `rabbitmq-0` in a cluster of peers).

**What it gives you that a Deployment doesn't:**
- **Stable, ordered names:** `postgres-0`, `postgres-1`. The same name comes back after a restart.
- **One PersistentVolumeClaim per pod** through `volumeClaimTemplates`. `postgres-0` always gets the disk `data-postgres-0`, even if it moves to another node.
- **Ordered start, stop and update:** pod 0 first, then pod 1, and so on.

**In this repo:**

| Component | Why a StatefulSet |
|---|---|
| `postgres` | The database files must survive restarts and follow the pod |
| `rabbitmq` | Queued messages and broker state live on disk |
| Prometheus, Alertmanager | Created as StatefulSets by the Prometheus Operator: metrics and alert state on disk |
| Loki | Created as a StatefulSet by its chart: log data on disk |

**A StatefulSet does not make your database highly available.** This is the most important misunderstanding to avoid. `replicas: 3` on the Postgres StatefulSet would start three **separate, empty** databases, not one replicated database. Replication, failover and backups are the database's job, configured inside the database. The StatefulSet only provides stable names and disks. That's why production usually uses a managed service (RDS here, or Amazon MQ for RabbitMQ), or a database Operator such as CloudNativePG that knows how to run Postgres replication.

**Why not a Deployment plus a PVC for Postgres?** It looks like it works with 1 replica, but:
- **Rollouts go wrong.** A Deployment's rolling update starts the new pod before stopping the old one, so for a moment two pods want the same disk. `ReadWriteOnce` means the volume attaches to **one node**, not one pod. If the new pod lands on another node, it waits forever with a `Multi-Attach error` and the rollout never finishes. If it lands on the same node, both pods mount the disk and two Postgres processes see the same data files, which risks corrupting them. (`ReadWriteOncePod` restricts a volume to one pod, but only some storage drivers support it.)
- **Scaling breaks it.** If someone raises `replicas`, every copy tries to use the same disk.

A StatefulSet stops the old pod first, and gives each pod its own disk.

**Disks and zones.** An EBS volume exists in one availability zone. Once `postgres-0`'s disk is created in `us-east-1a`, that pod can only run on nodes in `us-east-1a`. The `gp3` StorageClass uses `volumeBindingMode: WaitForFirstConsumer`, so the disk is created in whatever zone the scheduler first picks for the pod, instead of a random zone where the pod might not fit.

**Improvement left in this repo:** a StatefulSet's `serviceName` should normally point at a **headless** Service (`clusterIP: None`). That's what creates per-pod DNS names like `postgres-0.postgres.records.svc`. Here `postgres` and `rabbitmq` use normal Services, which works because the app only needs the one shared name, but per-pod DNS doesn't exist. For clustered software (several RabbitMQ nodes finding each other) a headless Service is required.

### 4.3 DaemonSet: exactly one copy on every node

**Use it when:** the software is about **the node itself**: it reads the node's files, measures the node, or provides a service on every node.

**In this repo:**

| Component | Why a DaemonSet |
|---|---|
| Fluent Bit | Every pod's stdout is written to log files on **its own node** (`/var/log/containers/*.log`). To collect all logs, you need a reader on every node. |
| node-exporter | Measures each node's CPU, memory, disk and network. One per node. |
| `aws-node` (VPC CNI), `kube-proxy`, `ebs-csi-node`, `eks-pod-identity-agent` | EKS add-ons: networking, storage attachment and credentials have to work on every node |

**What makes it fit:** when a node joins, the DaemonSet automatically puts a pod there; when the node leaves, its pod goes too. With a Deployment of 3 Fluent Bit replicas, the scheduler might put two on the same node and none on another, and that node's logs would be lost.

**Compare with Compose:** in Compose, `fluent-bit` used the Docker log driver on the one machine. In Kubernetes the pattern changes: the app keeps printing to stdout, and a per-node agent picks the logs up. **The app needs no code change**, which is why "log to stdout" is the standard advice for containers.

### 4.4 Job and CronJob: tasks that finish

**Use them when:** the work has an end: a database migration, a backup, a report, a cleanup.

- **Job:** runs pods until the task succeeds a given number of times, and retries failures (`backoffLimit`).
- **CronJob:** creates a Job on a schedule (`"0 2 * * *"` is 02:00 daily).

**In this repo:** the monitoring chart runs two Jobs (`admission-create`, `admission-patch`) that generate a TLS certificate for the operator's webhook once, then finish.

**A Job this repo should have: database schema setup.** `src/api/main.py` runs `models.Base.metadata.create_all(bind=engine)` every time the API starts. With 2 replicas, both run it at the same moment. `create_all` only creates tables that are missing, and it caused no problems in our runs, but two processes changing a schema at once is a known source of race errors. Real schema changes (with a migration tool such as Alembic) should run **once per release** as a Job before the new API version rolls out, or in an `initContainer`. When you migrate a Compose app, look for "do this at startup" code and ask whether it should run once instead of once per copy.

**Don't use a Deployment for a task.** A Deployment expects its pods to run forever. When the task finishes and exits, the Deployment restarts it, over and over.

### 4.5 Summary: which controller?

```
Does it finish?
├── yes ── on a schedule? ── yes ─> CronJob
│                         └─ no ──> Job
└── no ─── one per node? ─── yes ─> DaemonSet
           └─ no ── own name + own disk per copy? ── yes ─> StatefulSet
                                                   └─ no ──> Deployment
```

---

## 5. Networking: Services, DNS and exposure

### 5.1 Service: a stable address for changing pods

Pods get new IP addresses every time they are recreated. A **Service** gives a group of pods one stable name and virtual IP, and spreads traffic across the pods that are **ready**. It finds its pods by **labels**: `selector: { app: api }` matches every pod labelled `app: api`.

In Compose, the service name was the address (`db:5432`). In Kubernetes, the Service name is the address, through DNS:

| From | Name to use | Example |
|---|---|---|
| Same namespace | `<service>` | `postgres`, `rabbitmq` |
| Another namespace | `<service>.<namespace>.svc` | `jaeger.monitoring.svc:4317` (used by the app for traces) |
| Fully qualified | `<service>.<namespace>.svc.cluster.local` | |

That's why `records-config` sets `POSTGRES_HOST: postgres` but `OTEL_EXPORTER_OTLP_ENDPOINT: http://jaeger.monitoring.svc:4317`: the app and Jaeger are in different namespaces.

**Ports:** `port` is what clients connect to on the Service; `targetPort` is the container's port. In this repo they're the same (`8000`), but they don't have to be.

**Service types:**

| Type | Reachable from | Used here |
|---|---|---|
| `ClusterIP` (default) | Inside the cluster only | Every Service in this repo |
| Headless (`clusterIP: None`) | Inside; DNS returns each pod's IP | Should be used for StatefulSets (section 4.2) |
| `NodePort` | A port on every node | No: rarely the right choice on a cloud |
| `LoadBalancer` | The internet, through a cloud load balancer | No: each one creates a separate paid AWS load balancer |

**Gotcha found in this repo: service-link variables.** Kubernetes injects variables like `POSTGRES_PORT=tcp://172.20.152.120:5432` into every pod, for every Service in the namespace. Our app read `POSTGRES_PORT` expecting a number and crashed. `enableServiceLinks: false` turns this off. It's a leftover from before cluster DNS existed. See [postmortems/2026-12-30-first-eks-deploy.md](postmortems/2026-12-30-first-eks-deploy.md).

### 5.2 Exposing things outside the cluster

Compose's `ports: "8000:8000"` published a port on your laptop. Kubernetes has no single equivalent, because who should reach the service matters:

| Who needs access | Use | Why |
|---|---|---|
| Only you, temporarily | `kubectl port-forward` | No cost, nothing exposed to the internet. Used in this repo (`k8s/port-forward.sh`). |
| Users, over HTTP(S) | **Ingress** (here it would be the AWS Load Balancer Controller), with TLS | One load balancer for many services, routing by host name and path |
| Something that isn't HTTP (for example a TCP protocol) | `LoadBalancer` Service | |

**Rule of thumb:** expose only what users need. In this repo only the API would be public. Grafana, Prometheus and the databases stay internal, reached through port-forward or a VPN.

---

## 6. Configuration and secrets

Compose kept everything in `.env.dev`. Kubernetes separates the two kinds of value:

| Kind | Object | In this repo | Why separate |
|---|---|---|---|
| Settings (host names, log level, endpoints) | **ConfigMap** | `records-config` | Safe to read, review and commit |
| Secrets (passwords, keys, tokens) | **Secret** | `records-db`, `grafana-admin` | Separate access control; encrypted at rest |

**How pods read them:** as environment variables (`envFrom` for a whole ConfigMap, `valueFrom.secretKeyRef` for one key, as in `40-api.yaml`) or as mounted files (the RabbitMQ `enabled_plugins` ConfigMap, the alert-receiver code).

**Secrets are only base64-encoded in the API, not encrypted.** Anyone allowed to read the Secret can decode it. What protects them:
- **Access control:** limit who can `get secrets`.
- **Encryption at rest:** the EKS Terraform module creates a KMS key and encrypts Secrets in etcd with it by default (`create_kms_key = true`, resources `["secrets"]`).
- **Not committing them:** `k8s/deploy.sh` generates passwords with `openssl rand` and creates the Secrets only if they're missing, so re-running never changes a password under a running database.

**In production**, Secrets are usually synced from a secret manager (AWS Secrets Manager with the External Secrets Operator, or the Secrets Store CSI driver), so the source of truth isn't the cluster.

**Changing a ConfigMap doesn't restart pods.** Environment variables are read at start. After editing `records-config`, run `kubectl -n records rollout restart deploy/api deploy/worker`.

---

## 7. Storage

| Compose | Kubernetes | What it means |
|---|---|---|
| Named volume `postgres_data` on the laptop's disk | **PersistentVolumeClaim** (PVC) | A request: "I need 5Gi of storage" |
| | **StorageClass** (`gp3`) | How to make it: "an encrypted gp3 EBS volume" |
| | **PersistentVolume** (PV) | The actual volume, created automatically to satisfy the claim |
| | **CSI driver** (EBS CSI) | The component that calls AWS to create and attach the EBS volume |

This is **dynamic provisioning**: you never create EBS volumes by hand.

**Settings that matter:**
- **`accessModes: ReadWriteOnce`:** EBS attaches to one **node** at a time (pods on that node can share it). That's fine for one database pod, and the reason a Deployment plus PVC goes wrong on rollout (section 4.2).
- **`reclaimPolicy: Delete`:** deleting the PVC deletes the EBS volume. That's what made teardown clean. `Retain` keeps the volume, which is safer for real data but means you clean up by hand.
- **Lifecycle outside Terraform:** Kubernetes created these volumes, so Terraform doesn't know about them. That's why teardown deletes the namespaces before `terraform destroy`.

**Not everything needs storage.** Of Compose's six named volumes, `grafana_data` was dropped on purpose (section 4.1), and the others became PVCs. Ask for each volume: "If this is lost, what breaks?"

---

## 8. Health checks and self-healing

### 8.1 Probes

| Probe | Question it answers | On failure | In this repo |
|---|---|---|---|
| **readiness** | Can this pod serve traffic **right now**? | Removed from the Service; **not** restarted | API: `GET /health` every 5s |
| **liveness** | Is this pod **stuck** beyond recovery? | Container restarted | API: `GET /health`; worker: `celery inspect ping`; Postgres: `pg_isready` |
| **startup** | Has a slow-starting app finished starting? | Liveness and readiness wait until it passes | Not used; consider it for apps that take more than a minute to start |

**The most important probe rule: liveness must check only the process itself, never its dependencies.** `/health` in this app returns a fixed response without touching the database. If it checked the database, a database outage would make every API pod fail liveness and get restarted again and again. That turns a database problem into an API outage, and the restart noise hides the real cause.

**Probes can cause outages too.** The worker's liveness probe uses `celery inspect ping`, which goes through RabbitMQ. When RabbitMQ 4 broke that mechanism, the probe restarted a worker that was otherwise starting fine, which hid the real error (see the first-deploy postmortem). Keep probes simple, and give them generous `timeoutSeconds` and `failureThreshold`.

### 8.2 Start order without `depends_on`

Kubernetes has no `depends_on`. Pods start in any order. Instead:
- The app retries, or crashes and is restarted, until its dependencies are ready.
- Readiness probes keep traffic away from pods that aren't ready.

On the first deploy, the API crash-looped for a few seconds until Postgres was up, then recovered by itself. That's normal Kubernetes behaviour. If an app truly can't start without a dependency, an **initContainer** that waits for it is the clean fix.

### 8.3 What "self-healing" covers in this repo

| Failure | What happens automatically |
|---|---|
| A container crashes | The kubelet restarts it (with increasing delay: `CrashLoopBackOff`) |
| A container hangs | Liveness probe fails, container restarted |
| A pod is deleted | Its controller creates a new one |
| A node dies | Its pods are recreated on other nodes. StatefulSet pods must wait for their EBS disk, in the same zone. |
| A bad release | `maxUnavailable: 0` and readiness: new pods that never become ready don't replace the old ones, so the old version keeps serving |

**What it doesn't cover:** bugs that return wrong answers, a full disk, a slow dependency, or **a component that runs but does nothing**. The worker was `Running` while processing no orders. Monitoring and alerts cover those cases, which is why `CeleryWorkerNoConsumers` exists.

---

## 9. Resources: requests and limits

| Setting | Meaning | Used for |
|---|---|---|
| `requests` | The amount reserved for the pod | **Scheduling:** a pod only goes to a node with that much unreserved capacity |
| `limits.memory` | The most memory it may use | Over the limit: the container is killed (`OOMKilled`) |
| `limits.cpu` | The most CPU it may use | Over the limit: throttled (slowed down), not killed |

**Choices in this repo:**
- **Every container has requests.** Without them, the scheduler can pack too many pods onto a node, and they fight for CPU and memory.
- **Memory limits on everything.** A memory leak kills only its own pod, not its neighbours.
- **No CPU limits.** CPU limits throttle a pod even when the node has idle CPU, which shows up as unexplained latency. Requests already guarantee each pod its share.

**How to size them:** start with a guess, run real traffic, and read actual usage from Prometheus (`container_memory_working_set_bytes`, `container_cpu_usage_seconds_total`). Set requests near typical usage and memory limits comfortably above peak.

---

## 10. Rollouts and scaling

**Rolling update settings** (Deployment `strategy`):
- **`maxSurge: 1`:** at most 1 extra pod during an update.
- **`maxUnavailable: 0`:** never fewer ready pods than `replicas`.

Together they mean a new pod must pass readiness before an old one is removed. Rollback is `kubectl -n records rollout undo deploy/api`.

**Spreading:** `topologySpreadConstraints` on the API tells the scheduler to put the 2 replicas on different nodes, so one node failure doesn't take both.

**Scaling objects this repo doesn't use yet, and when to add them:**

| Object | Use it when | For this repo |
|---|---|---|
| **HorizontalPodAutoscaler** | Load can be measured by CPU, memory or a custom metric | API, on CPU or request rate |
| **KEDA ScaledObject** | Scale on an outside signal such as queue length | Worker, on RabbitMQ queue depth. CPU would never trigger it: worker CPU was 0.09 cores during the backlog. |
| **PodDisruptionBudget** | Keep a minimum number of pods running during voluntary disruptions (node upgrades, `kubectl drain`) | API: `minAvailable: 1` |

---

## 11. Packaging: plain YAML, Kustomize, Helm and Operators

### 11.1 The options

| Tool | What it is | Best for |
|---|---|---|
| Plain YAML + `kubectl apply` | The objects as files | Your own small app, one environment. Easy to read. |
| **Kustomize** (built into kubectl) | Base YAML plus small patches per environment | Your own app across dev, staging and prod |
| **Helm** | A **chart**: templated YAML, a `values.yaml` of settings, and versioned releases | Installing **someone else's** software, or packaging yours for others |
| **Operator** | A controller you install that adds new object types (CRDs) and manages complex software for you | Software that needs ongoing operational knowledge: Prometheus, databases |

### 11.2 Why this repo uses each

**Plain YAML for the app (`k8s/app/`).** It's ours, small, and has one environment. Readable files are easier to learn from and review. The only templating needed is the image tag, done with one `sed` in `deploy.sh`. With several environments, Kustomize overlays would be the next step.

**Helm for the monitoring stack.** `kube-prometheus-stack` alone renders **109 Kubernetes objects**:
- workloads, including a Deployment, a DaemonSet and two Jobs
- 9 ServiceMonitors
- 27 PrometheusRules full of tested Kubernetes alerts
- RBAC, dashboards and webhook configuration

Writing and maintaining that by hand would take weeks and be worse. With Helm you:
- **Configure, not copy:** `k8s/helm-values/kube-prometheus-stack.yaml` is 106 lines of choices, not thousands of lines of objects.
- **Upgrade in one step:** change the chart version and run `helm upgrade`.
- **Track what's installed:** `helm list`, `helm history`, `helm rollback`.
- **Pin versions** (`--version 96.13.1` in `deploy.sh`), so a new release never changes your cluster by surprise.

**Read a chart before trusting its defaults.** Loki's default is a scaled-out setup needing S3 and memory caches of several GB each. That's sized for large clusters, so `k8s/helm-values/loki.yaml` switches to single-binary mode. Useful commands:

```bash
helm show values grafana/loki --version 7.8.0 | less                 # every setting and its default
helm template x grafana/loki --version 7.8.0 -f k8s/helm-values/loki.yaml | less   # exactly what would be created
```

### 11.3 Operators and custom resources

The Prometheus Operator adds new object types (**CRDs**, Custom Resource Definitions):

| Custom resource | Describes | Compose equivalent |
|---|---|---|
| `Prometheus`, `Alertmanager` | "Run Prometheus with these settings" | The `prometheus`, `alertmanager` services |
| `ServiceMonitor` | "Scrape the pods behind this Service" | A `scrape_configs` job in `prometheus.yml` |
| `Probe` | "Have the blackbox exporter check this URL" | The `blackbox-health` job |
| `PrometheusRule` | Alert and recording rules | `rule_files` |

**Why it matters:**
- **Monitoring ships with the app.** A team adds a ServiceMonitor next to its Deployment, and nobody edits one central `prometheus.yml`.
- **The operator manages the StatefulSets.** You describe Prometheus; it creates and updates the StatefulSet, config and rule files. That's why the chart contains no StatefulSet, yet `prometheus-...-0` runs as one.
- **Operators have their own lifecycle.** Their cleanup depends on the operator still running. That's why teardown must delete the `Prometheus` and `Alertmanager` objects **before** uninstalling the operator, or the namespace gets stuck (see [REPLICATE.md §8.1](REPLICATE.md#81-remove-what-runs-in-the-cluster)).

---

## 12. Namespaces and access

| Object | What it does | In this repo |
|---|---|---|
| **Namespace** | A named group of objects; names only need to be unique inside one | `records` for the app, `monitoring` for observability, `kube-system` for EKS add-ons |
| **ServiceAccount** | An identity for pods | One per component, mostly created by the charts |
| **Role / ClusterRole + binding** | What an identity may do | The charts create them: for example, Prometheus may list pods and services so it can discover targets |
| **EKS Pod Identity** | Gives one ServiceAccount an AWS IAM role | Only the EBS CSI driver's ServiceAccount may manage EBS volumes |

**Why separate namespaces:** clearer ownership, permissions and quotas per team, and simpler cleanup (`kubectl delete namespace records`).

**Least privilege for AWS access:** the shortcut is attaching AWS policies to the node's IAM role. Then **every** pod on the node gets those permissions. Pod Identity (or the older IRSA) gives them only to the one ServiceAccount that needs them.

---

## 13. The full mapping for this repo

| Compose service | Kubernetes objects | Decisions (section numbers above) |
|---|---|---|
| `api` | Deployment (2) + Service + ConfigMap + Secret + ServiceMonitor | Stateless (4.1); clients connect in (5.1); readiness and liveness on `/health` (8.1); spread across nodes (10) |
| `worker` | Deployment (3) | Stateless queue consumer (4.1); no Service, nothing connects in (4.1); liveness via `celery inspect ping` (8.1) |
| `db` | StatefulSet (1) + PVC 5Gi + Service | Owns data (4.2); one replica, because a StatefulSet doesn't replicate Postgres (4.2) |
| `rabbitmq` | StatefulSet (1) + PVC 2Gi + Service + ConfigMap (plugins) + ServiceMonitor | Owns queued messages (4.2); metrics port 15692 scraped per queue |
| `prometheus` | `Prometheus` custom resource, made into a StatefulSet by the operator, PVC 20Gi | Operator-managed (11.3); rules from `config/monitoring/*.yml` |
| `alertmanager` | `Alertmanager` custom resource (StatefulSet) | Operator-managed (11.3); routing in Helm values |
| `grafana` | Deployment (Helm) + dashboard ConfigMaps + Secret | Kept stateless: config from git, no PVC (4.1) |
| `loki` | StatefulSet (Helm, single binary) + PVC 10Gi | Owns log data (4.2); chart defaults resized (11.2) |
| `fluent-bit` | **DaemonSet** (Helm) | Must read every node's log files (4.3) |
| `pushgateway` | Deployment (Helm) + ServiceMonitor | Stateless here (metrics are lost on restart, acceptable for this lab) |
| `blackbox-exporter` | Deployment (Helm) + `Probe` custom resource | Stateless prober (4.1, 11.3) |
| `jaeger` | Deployment (1) + Service | Compromise: in-memory state (4.1) |
| `alert-receiver` | Deployment + Service + ConfigMap (code) | Stateless (4.1) |
| *(not in Compose)* | node-exporter DaemonSet, kube-state-metrics Deployment | Cluster-level monitoring that only exists in Kubernetes |
| *(not in Compose)* | `traffic` Deployment | Synthetic load from inside the cluster |
| `ports:` on every service | Nothing, plus `kubectl port-forward` | Nothing exposed publicly (5.2) |
| `depends_on` | Nothing: retries, restarts, readiness | (8.2) |
| `restart: always` | Built into every controller | (2, 8.3) |

---

## 14. A method for migrating any Compose repo

### Step 1: Inventory

List every service in `docker-compose.yaml` and fill in this worksheet. Get the facts from the file and the code, not from memory:

```bash
python3 - <<'EOF'
import yaml
s = yaml.safe_load(open('docker-compose.yaml'))
for name, c in s['services'].items():
    print(name, '| image' if 'image' in c else '| build', '| ports' if c.get('ports') else '',
          '| volumes' if c.get('volumes') else '', '| restart=' + str(c.get('restart', 'none')))
EOF
```

| Service | Finishes or runs forever? | One per node? | Owns data? | Who connects to it? | Public? | Settings / secrets | Health check | Third-party? |
|---|---|---|---|---|---|---|---|---|
| | | | | | | | | |

### Step 2: Choose objects

Use the questions in section 3 and the tree in section 4.5. For each third-party service, look for a maintained Helm chart or Operator first ([Artifact Hub](https://artifacthub.io)). For databases and brokers, decide whether a managed cloud service is better than running it in the cluster.

### Step 3: Check the app for platform assumptions

These all caused or could cause problems in this repo:
- **Hardcoded host names** (`jaeger:4317` in `telemetry.py`): read them from configuration.
- **Variable names that clash with Kubernetes** (`POSTGRES_PORT`): set `enableServiceLinks: false`.
- **Startup work that should run once** (`create_all` on every API start): move it to a Job or initContainer.
- **Writing to local files** instead of stdout: log collection expects stdout.
- **Unpinned images** (`:latest`): pin them. `jaeger:latest` broke Grafana in this repo.
- **Different versions from Compose** (RabbitMQ 4 vs 3): keep the versions you tested, and upgrade separately.

### Step 4: Write the manifests in dependency order

Namespace and StorageClass, then ConfigMaps and Secrets, then stateful services, then stateless services, then monitoring objects. Number the files (`00-`, `10-`, `20-`) so the order is visible.

`kompose convert` can generate a first draft from a Compose file. Treat it only as a draft: it can't know which services own data, which should be DaemonSets, or what the probes should check. Those decisions are the point of this guide.

### Step 5: Deploy and debug in a fixed order

```bash
kubectl get pods -n <ns>                    # status
kubectl logs deploy/<name> --tail 50        # what the app said
kubectl describe pod <pod>                  # what Kubernetes did (Events)
kubectl exec deploy/<name> -- env           # what the pod actually sees
```

### Step 6: Prove it works

"Running" proves nothing. Check every signal end to end with real traffic, then break things on purpose and watch the right alert fire (see [REPLICATE.md](REPLICATE.md) Parts 6 and 7).

---

## 15. Common rookie mistakes

| Mistake | Why it hurts | Do instead |
|---|---|---|
| Creating bare Pods | Nothing replaces them when they die | Use a Deployment, StatefulSet, DaemonSet or Job |
| Deployment + `ReadWriteOnce` PVC for a database | Rollouts hang (`Multi-Attach error`) or two database processes share one disk; scaling makes it worse | StatefulSet, or a managed database |
| Expecting `replicas: 3` on a database StatefulSet to give high availability | Three separate, empty databases | Database-level replication, an Operator, or a managed service |
| Liveness probe that checks the database | A database outage restarts every app pod | Liveness checks the process only; readiness may check dependencies |
| No resource requests | Pods packed onto nodes until they starve each other | Requests on every container |
| `:latest` image tags | You can't tell what's running or roll back to it | Tag with the git commit; pin third-party versions |
| Passwords in ConfigMaps or in git | Readable by anyone with access | Secrets, generated or synced from a secret manager |
| A `LoadBalancer` Service for every component | Each one is a paid, public load balancer | One Ingress for HTTP; internal Services for the rest |
| A Service for a component nothing connects to | Clutter, false impression of an entry point | Services only where something connects in |
| Running a log collector as a Deployment | Some nodes get no collector; their logs are lost | DaemonSet |
| Copying Helm chart defaults blindly | Oversized components, surprise costs | Read `helm show values`, render with `helm template` |
| Assuming "Running" means "working" | Silent failures (the worker in this repo) | Alerts on what the component is supposed to achieve |

---

## 16. Exercises

Each one uses this repo. Answers are in the sections given.

1. **Change a controller and watch it break.** On a test cluster, change Postgres from a StatefulSet to a Deployment with the same PVC, then change the image tag to trigger a rollout. What happens to the new pod, and why? (4.2)
2. **Scale the wrong thing.** Set the Postgres StatefulSet to `replicas: 2` and connect to `postgres-1` with `kubectl exec ... psql`. Are the products from `postgres-0` there? What does that tell you about StatefulSets? (4.2)
3. **Probe design.** Change the API's liveness probe to an endpoint that queries the database, then stop Postgres. Count API restarts with `kubectl get pods -w`. Change it back. (8.1)
4. **Write a Job.** Move schema creation out of `main.py` into a Job that runs `python -c "from api.database import engine; from api import models; models.Base.metadata.create_all(bind=engine)"` with the same ConfigMap and Secret. Run it before the API rolls out. (4.4)
5. **Add a PodDisruptionBudget** for the API with `minAvailable: 1`, then `kubectl drain` a node running an API pod. What does the drain wait for? (10)
6. **Make the StatefulSet Service headless.** Add a `postgres-headless` Service with `clusterIP: None`. A StatefulSet's `serviceName` can't be changed after creation, so delete the StatefulSet without deleting its pod or disk (`kubectl -n records delete statefulset postgres --cascade=orphan`), set `serviceName: postgres-headless` in the manifest, and apply it again. Then resolve `postgres-0.postgres-headless.records.svc` from another pod. (4.2)
7. **Fill in the worksheet** (section 14) for a different Compose project you know, and justify every choice in one sentence.
