# 24 — Monitoring with Amazon CloudWatch

> Lessons 20, 21 and 23 monitored servers and Kubernetes with tools you
> run yourself: Prometheus, Grafana, Zabbix. **Amazon CloudWatch** is the
> monitoring service built into AWS: every AWS service already sends it
> metrics, it stores logs, it evaluates alarms and sends notifications,
> and it has machine-learning features on top (anomaly detection,
> AI-assisted investigations). This lesson connects a server and a
> Kubernetes cluster to it, builds alarms that e-mail you, lets
> CloudWatch learn what "normal" looks like and alert on anything else,
> and puts the CI/CD pipeline of lesson 23 on a dashboard.

> **Verification status:** run end to end on 2026-12-08 (all times UTC)
> in **ap-south-1 (Mumbai)** with Terraform 1.17 and AWS provider 6.x:
> one EC2 server with the CloudWatch agent, an EKS 1.36 cluster with
> Container Insights, 10 alarms (static, log-based, Metrics Insights,
> composite, anomaly detection), SNS e-mail (34 notifications delivered,
> 0 failed), two dashboards. Every alarm was driven into ALARM and back
> to OK on purpose. The **screenshots** are from the AWS console in
> Chrome, signed in with a temporary **read-only** session; the account
> ID and e-mail address are masked. Then **everything was deleted** (§9);
> total lab time ~1 h 15 min, estimated cost well under $1 (§8).
> **Amazon DevOps Guru could not be enabled**: AWS stopped accepting new
> customers on 2026-10-29 (§6.1).

**Contents**

| Part | Sections |
|---|---|
| Concepts | [1 CloudWatch in one page](#1-cloudwatch-in-one-page) · [2 Lab layout and cost](#2-lab-layout-and-cost) |
| Build it | [3 Setup and integration: a server](#3-setup-and-integration-a-server) · [4 Monitoring Kubernetes clusters](#4-monitoring-kubernetes-clusters) |
| Alert | [5 Alerts and notifications](#5-alerts-and-notifications) · [6 AIOps: DevOps Guru and anomaly detection](#6-aiops-devops-guru-and-anomaly-detection) · [7 Monitoring CI/CD](#7-monitoring-cicd) |
| Finish | [8 What it cost](#8-what-it-cost) · [9 Clean up](#9-clean-up) · [If it breaks](#if-it-breaks) |

```text
24-cloudwatch-monitoring/
├── README.md
├── images/                         console screenshots
├── monitoring/                     Terraform stack 1 (§3, §5, §6, §7)
│   ├── versions.tf  variables.tf  terraform.tfvars.example  outputs.tf
│   ├── ec2.tf                      the server: t3.micro, IAM role, SSM, detailed monitoring
│   ├── user-data.sh.tpl            Nginx + CloudWatch agent + stress-ng at boot
│   ├── cwagent-config.json         what the agent collects: memory, disk, swap, Nginx logs
│   ├── logs.tf                     log groups (1-day retention) + a metric filter for 5xx
│   ├── notifications.tf            SNS topic + e-mail subscription
│   ├── alarms.tf                   CPU, memory, 5xx, status check, composite
│   ├── anomaly.tf                  the anomaly-detection alarm
│   ├── cicd.tf                     pipeline-failure alarm + CI/CD dashboard
│   └── dashboard.tf                the overview dashboard
├── eks/                            Terraform stack 2 (§4)
│   ├── versions.tf  cluster.tf  nodes.tf
│   └── observability.tf            Container Insights add-on, log groups, Kubernetes alarms
├── k8s/
│   ├── kustomization.yaml          the weather app (lesson 22's manifests) for EKS
│   ├── load-generator.yaml         steady traffic for the graphs
│   └── crashloop-demo.yaml         a pod that keeps crashing (§5.4)
└── scripts/
    ├── anomaly-demo.py             14 days of history, then a spike (§6.2)
    └── pipeline-metrics.py         GitHub Actions runs -> CloudWatch metrics (§7)
```

---

## 1. CloudWatch in one page

```mermaid
flowchart LR
  subgraph Sources
    aws[AWS services<br/>EC2, EKS, RDS, ALB, Lambda...<br/>metrics automatically]
    agent[CloudWatch agent<br/>memory, disk, log files]
    app[Your code / scripts<br/>PutMetricData]
    otel[OpenTelemetry<br/>traces, app metrics]
  end
  subgraph CloudWatch
    m[(Metrics)]
    l[(Logs)]
    a{{Alarms}}
    d[Dashboards]
    ml[Anomaly detection<br/>investigations]
  end
  aws --> m
  agent --> m
  agent --> l
  app --> m
  otel --> m
  l -->|metric filter| m
  m --> a
  m --> d
  l --> d
  m --> ml --> a
  a -->|SNS| mail([E-mail, Slack,<br/>PagerDuty, Lambda])
  a -->|actions| act([Auto Scaling,<br/>EC2 reboot/recover])
```

| Piece | What it is | Example in this lesson |
|---|---|---|
| **Metric** | a time series: namespace + name + dimensions | `AWS/EC2` `CPUUtilization` `InstanceId=i-...` |
| **Namespace** | a folder of metrics; `AWS/...` are AWS's, the rest are yours | `CWAgent`, `ContainerInsights`, `Ostad/Lesson24`, `Ostad/CICD` |
| **Dimension** | a name/value pair that tells series apart | `ClusterName=ostad-l24-eks`, `Workflow=gitops-build` |
| **Period / statistic** | how data is aggregated for a graph or alarm | 60 s, `Average`, `Sum`, `Maximum`, `p99` |
| **Log group / stream** | logs of one thing / one source inside it | `/ostad-l24/nginx/access`, one stream per instance |
| **Metric filter** | turns matching log lines into a metric | Nginx lines with status `5xx` → `Nginx5xx` |
| **Logs Insights** | a query language over log groups | requests by status code (§3.5) |
| **Alarm** | watches one metric (or a formula, or a query) | CPU > 70 % for 3 minutes |
| **Composite alarm** | a rule over other alarms | CPU high **AND** 5xx errors |
| **SNS topic** | where alarms send notifications; subscribers get them | `ostad-l24-alerts` → e-mail |
| **Dashboard** | graphs, numbers, alarm states and log queries on one page | `ostad-l24-overview` |

How it compares with what you used before:

| | Prometheus + Grafana (lessons 20, 23) | Zabbix (lesson 21) | CloudWatch |
|---|---|---|---|
| Who runs it | you, in the cluster | you, on a server | AWS |
| AWS service metrics | needs exporters | needs templates/scripts | built in, no setup |
| Pull or push | pull (scrape) | both (agent active/passive) | push (everything sends) |
| Cost | your servers | your server | per metric, per GB of logs, per alarm |
| Outside AWS | anywhere | anywhere | possible (agent with keys), but made for AWS |

### Monitoring theory in brief

**Three kinds of telemetry.** Every monitoring tool works with some mix
of these:

| Kind | What it is | Good for | In CloudWatch |
|---|---|---|---|
| **Metrics** | numbers over time, cheap to store | trends, dashboards, alarms | Metrics |
| **Logs** | text events with detail | "what exactly happened at 14:02?" | Logs, Logs Insights |
| **Traces** | one request followed across services | "which service made it slow?" | Application Signals, X-Ray |

**What to measure — two classic checklists.**

- **USE** (for *resources*: CPU, memory, disk, network) — **U**tilization
  (how busy), **S**aturation (how much work is waiting), **E**rrors.
- **RED** (for *services*: an API, a website) — **R**ate (requests per
  second), **E**rrors (failed requests), **D**uration (latency).
- Google's **four golden signals** combine them: latency, traffic,
  errors, saturation.

**Symptoms vs causes.** Users feel *symptoms* (errors, slowness,
downtime). *Causes* (CPU, memory, a full disk) explain them. Alert on
symptoms; keep causes on dashboards for diagnosis (§5.5).

**Resolution and retention.** A 1-minute metric shows a 2-minute spike;
a 5-minute one averages it away. CloudWatch keeps 1-minute data for
15 days, 5-minute data for 63 days and 1-hour data for 15 months — older
data gets coarser automatically. Logs are kept as long as the log
group's retention says (default: forever, and you pay for it).

---

## 2. Lab layout and cost

```mermaid
flowchart TB
  subgraph mumbai[" AWS ap-south-1 (Mumbai), default VPC "]
    subgraph s1[" Terraform stack 1: monitoring/ "]
      ec2[EC2 t3.micro<br/>Nginx + CloudWatch agent]
      sns[SNS topic<br/>ostad-l24-alerts]
      al1[Alarms: CPU, memory, 5xx,<br/>status, composite, anomaly,<br/>pipeline failed]
      db1[Dashboards:<br/>overview, cicd]
    end
    subgraph s2[" Terraform stack 2: eks/ "]
      eks[EKS 1.36, 2 x t3.medium<br/>weather app + load generator]
      addon[CloudWatch Observability add-on<br/>CloudWatch agent + Fluent Bit]
      al2[Alarms: node CPU,<br/>failed nodes, pod restarts]
    end
    cw[(CloudWatch<br/>metrics + logs)]
  end
  ec2 --> cw
  addon --> cw
  cw --> al1 --> sns
  cw --> al2 --> sns
  sns --> mail([Your e-mail])
  laptop([Your laptop<br/>scripts/*.py]) -->|PutMetricData| cw
```

**Why Mumbai, and how this stays under $1:**

- Mumbai has every service used here and is the closest region to
  Bangladesh.
- No NAT gateway, no load balancer: the default VPC's public subnets
  (fine for a lab; production nodes go in private subnets).
- Everything that costs per hour lives for about an hour, then
  `terraform destroy`.
- Log groups have a 1-day retention; custom metrics and alarms are
  billed per hour of existence, so an hour costs a fraction of a cent.

| Resource | Price in Mumbai (on-demand) | Lab time |
|---|---|---|
| EKS control plane | $0.10 / hour (standard support) | ~1 h |
| 2 × t3.medium nodes | 2 × ~$0.045 / hour | ~1 h |
| 1 × t3.micro | ~$0.011 / hour | ~1 h 15 min |
| Custom metrics, alarms | ~$0.30 / metric-month, $0.10 / alarm-month — prorated by the hour | ~1 h |
| Logs | per GB ingested; this lab ingested a few MB | — |

> **Common pitfall: an old Kubernetes version costs 6× more.** EKS
> versions past standard support move to *extended support* at
> **$0.60/hour** for the control plane instead of $0.10. Pick a current
> version (here 1.36) and set `upgrade_policy { support_type = "STANDARD" }`
> (in `eks/cluster.tf`) so the cluster never slides into it.

Prerequisites: Terraform ≥ 1.5, the AWS CLI with a profile that can
create these resources (here `gen-developer`), `kubectl`, Python 3, and
the GitHub CLI (`gh`) for §7.

```bash
export AWS_PROFILE=gen-developer AWS_REGION=ap-south-1
```

---

## 3. Setup and integration: a server

**Theory: what to watch on a server.** Apply USE to each resource:

| Resource | Utilization | Saturation | Errors | Who reports it |
|---|---|---|---|---|
| CPU | `CPUUtilization` % | load average, run queue | — | EC2 (hypervisor) |
| Memory | `mem_used_percent` | swap in use, OOM kills | — | **agent** (inside the OS) |
| Disk | `disk_used_percent` | I/O wait, queue length | read/write errors | **agent** / EBS |
| Network | bytes in/out | dropped packets | — | EC2 |
| The app | requests/min | queue, slow requests | 5xx count | **logs** → metric filter |

The rule of thumb: the hypervisor sees the *outside* of the VM (CPU,
network, status); everything *inside* (memory, disk space, logs, the
app) needs an agent. "Integration" in CloudWatch means exactly this —
installing the agent, giving it an IAM role, and telling it what to
collect.

### 3.1 What EC2 gives you for free, and what it can't see

Every EC2 instance sends `AWS/EC2` metrics with no setup: CPU, network,
disk I/O on instance-store, status checks. Every **5 minutes** by
default; **detailed monitoring** (`monitoring = true` in `ec2.tf`) makes
it every minute — a few cents a day, and alarms react in minutes instead
of a quarter of an hour.

What the hypervisor **cannot** see is inside the operating system:
**memory**, **disk space**, processes, and your log files. For those you
install the **CloudWatch agent**.

### 3.2 The agent and its configuration

`ec2.tf` gives the instance a role with two AWS-managed policies:
`AmazonSSMManagedInstanceCore` (so we can reach it with Session Manager
— no SSH, no open port) and `CloudWatchAgentServerPolicy` (so the agent
may write metrics and logs). `user-data.sh.tpl` installs Nginx, the
agent and `stress-ng`, and starts the agent with
[`cwagent-config.json`](monitoring/cwagent-config.json):

```json
{
  "agent": { "metrics_collection_interval": 60, "run_as_user": "root" },
  "metrics": {
    "namespace": "CWAgent",
    "append_dimensions": { "InstanceId": "${aws:InstanceId}" },
    "metrics_collected": {
      "mem":  { "measurement": ["mem_used_percent"] },
      "disk": { "measurement": ["used_percent"], "resources": ["/"] },
      "swap": { "measurement": ["swap_used_percent"] }
    }
  },
  "logs": {
    "logs_collected": { "files": { "collect_list": [
      { "file_path": "/var/log/nginx/access.log", "log_group_name": "/ostad-l24/nginx/access", "log_stream_name": "{instance_id}" },
      { "file_path": "/var/log/nginx/error.log",  "log_group_name": "/ostad-l24/nginx/error",  "log_stream_name": "{instance_id}" }
    ] } }
  }
}
```

Nginx also gets a route that always fails, `/fail` → `500`, so we can
create errors on purpose.

### 3.3 Apply the stack

```bash
cd 24-cloudwatch-monitoring/monitoring
cp terraform.tfvars.example terraform.tfvars    # set alert_email
terraform init
terraform apply
```

Expect 2–3 minutes.
**Then check your inbox**: SNS sends *"AWS Notification - Subscription
Confirmation"*; until you click **Confirm subscription**, no alarm
e-mail is delivered (§5.1).

A minute after boot, the agent's metrics exist:

```bash
aws cloudwatch list-metrics --namespace CWAgent \
  --query 'Metrics[].[MetricName,Dimensions[?Name==`path`].Value|[0]]' --output text
```

```text
mem_used_percent    None
swap_used_percent   None
disk_used_percent   /
```

> **Common pitfall: the instance never shows up in Systems Manager.**
> Terraform creates the role, the instance profile and the instance
> seconds apart. IAM changes take a moment to reach every AWS service, so
> the SSM agent can start before its new role works, fail to register,
> and back off for a long time — `aws ssm describe-instance-information`
> stays empty. **Reboot the instance once**: it registers within a
> minute. To avoid it, make the instance wait for the role (for example a
> `time_sleep` of 15 s after the instance profile).

### 3.4 Logs, and a metric made from logs

The agent ships both Nginx logs. `logs.tf` creates the log groups
itself, with `retention_in_days = 1` — otherwise the agent creates them
with **Never expire**, and log storage is what quietly grows a
CloudWatch bill.

A **metric filter** counts Nginx answers with a 5xx status. The pattern
names the space-separated fields of Nginx's default log line; `"..."`
and `[...]` count as one field each:

```hcl
resource "aws_cloudwatch_log_metric_filter" "nginx_5xx" {
  name           = "nginx-5xx"
  log_group_name = aws_cloudwatch_log_group.nginx_access.name
  pattern        = "[ip, ident, user, timestamp, request, status=5*, bytes, referrer, agent]"
  metric_transformation {
    namespace     = "Ostad/Lesson24"
    name          = "Nginx5xx"
    value         = "1"
    default_value = "0"
  }
}
```

### 3.5 The dashboard

[`dashboard.tf`](monitoring/dashboard.tf) — alarm states, CPU (built
in), memory and disk (agent), 5xx (from logs), the anomaly band (§6),
and a **Logs Insights** query as a table:

```text
SOURCE '/ostad-l24/nginx/access'
| parse @message '"* * *" * ' as method, path, proto, status
| stats count(*) as requests by status, path
| sort requests desc
```

During the test of §5.5 — two load runs of 6–7 minutes each, the CPU at
100 %, 58 errors a minute:

![CloudWatch dashboard: alarms, CPU, memory/disk, 5xx, anomaly band, Logs Insights table](images/05-dashboard.png)

**How to read it** — this is how you diagnose with a dashboard: look
for widgets that change **at the same time**.

| Widget | What it shows | What we learn |
|---|---|---|
| Alarms (top row) | red = ALARM, green = OK | at a glance: what's wrong right now |
| CPU % | two plateaus at 100 %, crossing the red 70 % line | two load periods; each one long enough to trip `web-cpu-high` |
| Memory and disk % | flat around 25 % | the load was **CPU only** — memory and disk are not the problem |
| Nginx 5xx per minute | ~58 errors/min in the **same** two windows as the CPU | busy **and** failing at once → that's what the composite alarm detects |
| Orders and the anomaly band | grey band follows the daily rhythm; the line stays inside, then jumps above it (red points) | the model expected ~100, got 2–4× more → anomaly |
| Logs Insights table | 1,320 × `200` on `/`, 780 × `500` on `/fail` | the errors come from **one path** — logs tell you *where*, metrics only *how many* |

From metric to log to cause, in one page: CPU high + errors up → the
errors are all `/fail` → look at that code path.

> A dashboard is just JSON. Build it in the console, then **Actions →
> View/edit source** and paste it into Terraform — that's how this one
> was made.

---

## 4. Monitoring Kubernetes clusters

**Theory: four levels to watch.** A Kubernetes problem can live at any
level, and each level has its own signals:

```mermaid
flowchart TB
  cp["Control plane<br/>API server requests, latency, errors;<br/>etcd size; audit log"]
  node["Nodes<br/>CPU, memory, disk, pods per node,<br/>Ready / NotReady"]
  pod["Pods and containers<br/>CPU and memory vs requests and limits,<br/>restarts, OOMKilled, Pending"]
  app["Application<br/>rate, errors, duration (RED),<br/>dependencies"]
  cp --> node --> pod --> app
```

| Signal | Means | Usually caused by |
|---|---|---|
| Container **restarts** going up | the container keeps crashing (CrashLoopBackOff) | a bug, bad config, failing liveness probe, OOM |
| **OOMKilled** | the container used more memory than its limit | limit too low, or a memory leak |
| Pods **Pending** | the scheduler can't place them | not enough CPU/memory **requested** room on any node |
| **CPU throttling** | the container hit its CPU limit and was slowed | CPU limit too low |
| Node **NotReady** | kubelet stopped reporting | node crashed, network, disk full |
| API server **latency/errors** up | the control plane is overloaded | too many clients, big LIST calls |

**Used vs reserved** — the most useful pair in Container Insights:

- **Reserved** = the sum of the pods' **requests**: what the scheduler
  has promised away. A node "full" of reservations accepts no new pods,
  even if its real usage is low.
- **Utilization** = what the pods really use right now.
- Used ≪ reserved → requests are too generous, you pay for idle
  capacity. Used ≫ reserved → requests are too small; under pressure
  those pods are the first to be evicted or killed.

### 4.1 The cluster

[`eks/`](eks/) is a minimal EKS cluster in plain Terraform resources (no
module, so every piece is visible): the cluster role, the cluster
(Kubernetes **1.36**, access mode `API`, the creator as admin), a managed
node group of 2 × t3.medium, and the observability add-on.

```bash
cd 24-cloudwatch-monitoring/eks
terraform init
terraform apply
```

```text
aws_eks_cluster.this: Creation complete after 8m26s
aws_eks_node_group.default: Creation complete after 2m0s
aws_eks_addon.cloudwatch: Creation complete after 45s
Apply complete! Resources: 18 added, 0 changed, 0 destroyed.
```

Expect 10–15 minutes, most of it for the control plane. Connect `kubectl` (the alias makes
`--context l24-eks` work):

```bash
aws eks update-kubeconfig --region ap-south-1 --name ostad-l24-eks --alias l24-eks
kubectl --context l24-eks get nodes
```

```text
NAME                                           STATUS   ROLES    AGE    VERSION
ip-172-31-3-107.ap-south-1.compute.internal    Ready    <none>   2m6s   v1.36.5-eks-9adbfea
ip-172-31-34-152.ap-south-1.compute.internal   Ready    <none>   2m7s   v1.36.5-eks-9adbfea
```

> **Common pitfall: `update-kubeconfig` changed my current cluster.** It
> doesn't only add the cluster — it also makes it the **current
> context**. A plain `kubectl delete ...` afterwards goes to EKS, not to
> the cluster you were working on. Switch back right away with
> `kubectl config use-context <your-usual-context>`, and always name the
> cluster with `--context`.

### 4.2 Container Insights: the CloudWatch Observability add-on

One `aws_eks_addon` resource, `amazon-cloudwatch-observability`,
installs into namespace `amazon-cloudwatch`:

```text
NAMESPACE           NAME                                                              READY   STATUS
amazon-cloudwatch   amazon-cloudwatch-observability-controller-manager-7c84ff8qhdbb   1/1     Running
amazon-cloudwatch   cloudwatch-agent-4zltq                                            1/1     Running
amazon-cloudwatch   cloudwatch-agent-7k4fg                                            1/1     Running
amazon-cloudwatch   fluent-bit-cd9hg                                                  1/1     Running
amazon-cloudwatch   fluent-bit-r8bcp                                                  1/1     Running
```

| Pod | Runs as | Sends |
|---|---|---|
| `cloudwatch-agent` | DaemonSet, one per node | metrics of nodes, pods, containers, services → namespace `ContainerInsights` |
| `fluent-bit` | DaemonSet, one per node | container logs → `/aws/containerinsights/<cluster>/application`, node logs → `.../host`, `.../dataplane` |
| controller-manager | Deployment | manages the agents; injects OpenTelemetry for Application Signals (§4.5) |

Their permission to write to CloudWatch comes from
`CloudWatchAgentServerPolicy` on the **node role** (`nodes.tf`) —
simplest for a lab. In production give it only to their service
accounts, with EKS Pod Identity.

Then the app — the weather app from lesson 22's manifests, with images
from GHCR (lesson 23), Postgres on an `emptyDir` (no EBS volume to pay
for or forget), no Ingress, and a load generator:

```bash
kubectl --context l24-eks create namespace weather
kubectl --context l24-eks -n weather create secret generic postgres-secret \
  --from-literal=POSTGRES_PASSWORD="$(openssl rand -base64 24 | tr -d '/+=')"
kubectl kustomize --load-restrictor LoadRestrictionsNone 24-cloudwatch-monitoring/k8s \
  | kubectl --context l24-eks apply -f -
```

### 4.3 What Container Insights shows

**CloudWatch → Infrastructure Monitoring → Container Insights.** The
overview: cluster health, CPU and memory used vs reserved, pods desired
vs ready, and the control plane (API server requests, latency, stored
objects) — with no Prometheus to run:

![Container Insights overview of the ostad-l24-eks cluster](images/08-container-insights.png)

**How to read it:**

| Part | Value | What we learn |
|---|---|---|
| Green hexagon | the cluster | healthy; it turns orange/red when its alarms fire |
| Clusters CPU | used 5 %, reserved 36 % | requests are ~7× what the pods use → CPU requests could be lowered |
| Clusters Memory | used 27 %, reserved 11 % | pods use **more** memory than they request → raise memory requests, or a busy node could evict them |
| Pods | desired 17, ready 17 | every pod Kubernetes wants is running and Ready |
| Nodes | available 2, unavailable 0 | both nodes healthy |
| Control plane | API requests, latency, stored objects, admission latency | small, steady numbers: the API server is not under pressure |

**View performance dashboards** drills down by cluster, namespace,
node, service, workload, pod and container. The container restarts here
are the crash-loop test of §5.4:

![Container Insights performance dashboard: nodes, restarts, CPU, memory, pods](images/09-ci-performance.png)

**How to read it:** *Nodes status* 2 ready / 0 not ready. *Container
restarts* is 0 now, but the graph shows spikes — the crash-loop pod of
§5.4, visible here before anyone opened a terminal. *Node CPU* about 5 %,
*node memory* about 32 %: plenty of room. *Pod CPU/memory over pod limit*
show each pod's usage as a share of its **limit** — a line climbing to
100 % means throttling (CPU) or an OOM kill (memory) is next. Use the
left menu to drill down: Namespaces → Workloads → Pods → Containers.

### 4.4 Control-plane logs

EKS runs the control plane for you, so its logs aren't on any node.
`enabled_cluster_log_types = ["api", "audit"]` sends them to
`/aws/eks/ostad-l24-eks/cluster`. The **audit** log answers "who deleted
that Deployment, and when?" — query it in Logs Insights:

```text
fields @timestamp, user.username, verb, objectRef.resource, objectRef.name
| filter verb in ["delete", "patch", "update"] and objectRef.namespace = "weather"
| sort @timestamp desc
```

The log groups this lesson creates — note the retention column:

![CloudWatch log groups of the lab, with their retention](images/14-log-groups.png)

**How to read it:** every source has its own log group — Nginx
(`/ostad-l24/...`), the EKS control plane (`/aws/eks/...`), containers
and nodes (`/aws/containerinsights/...`). The **Retention** column is the
one to check on any account: *1 day* is what Terraform set; *Never
expire* (the two Application Signals groups) keeps growing and keeps
costing money until someone deletes it.

### 4.5 A bonus you get by default: Application Signals

The add-on (v8) also **auto-instruments** applications: it injected
OpenTelemetry init containers into every pod, for Java, Node.js, Python
and .NET:

```bash
kubectl --context l24-eks -n weather get pod -l app=backend \
  -o jsonpath='{.items[0].spec.initContainers[*].name}'
```

```text
wait-for-db opentelemetry-auto-instrumentation-java opentelemetry-auto-instrumentation-nodejs opentelemetry-auto-instrumentation-python opentelemetry-auto-instrumentation-dotnet
```

So without a line of code, **Application Signals** knew the `backend`
service, its fault rate, and its dependency — the external weather API:

![Application Signals: the backend service and its dependency api.open-meteo.com](images/10-app-signals.png)

**How to read it** — Application Signals is RED (§1) per service, built
from traces:

| Term | Meaning |
|---|---|
| **Fault** | a 5xx — the service failed (its fault) |
| **Error** | a 4xx — the caller sent a bad request |
| **Fault rate** | faults ÷ requests |
| **Dependency** | something the service calls: another service, a database, an external API |
| **SLI / SLO** | an indicator (e.g. "99.9 % of requests without fault") and the target for it; "No SLO (1)" = one service without a target yet |

Here: `backend` faults on 0.1 % of requests, and its call to
`api.open-meteo.com` fails 0.28 % of the time — the external weather API
is the less reliable part. Without traces you would only see "backend
had some 5xx"; with them you see **which dependency** caused them.

> **Common pitfall: two log groups Terraform doesn't know.** Application
> Signals created `/aws/application-signals/data` and
> `/aws/service-events/backend` with **Never expire** (see the screenshot
> in §4.4). `terraform destroy` leaves them; §9 deletes them by hand.
> To turn auto-instrumentation off, set the add-on's configuration
> (`agent.config` / `manager.autoInstrumentationConfiguration`) or
> annotate the namespaces you don't want instrumented.

---

## 5. Alerts and notifications

**Theory: what makes an alert good.** An alert interrupts a person, so
it has to be worth it:

- **Actionable** — the reader can do something about it *now*.
- **Urgent** — it can't wait for working hours (otherwise: a ticket or
  a dashboard, not a page).
- **Real** — few false alarms. People stop reading noisy alerts
  ("alert fatigue"), and then miss the real one.

| Way to decide "bad" | Use it for | Weakness |
|---|---|---|
| **Static threshold** (CPU > 70 %) | limits that don't move: disk full, error count | needs you to know "normal"; wrong for metrics with a daily rhythm |
| **Anomaly band** (§6.2) | metrics with a rhythm: traffic, orders, latency | needs history; first days are blind |
| **Query over many series** (Metrics Insights) | "any pod in this namespace", fleets that change | one alarm, so one notification for many things |
| **Composite** (AND/OR of alarms) | page only when symptoms combine; suppress noise | only as good as its children |
| **SLO burn rate** | "we're using up our error budget too fast" | needs an SLO first (Application Signals can do it) |

**Severity** decides the route: *critical* → wake someone up (phone,
PagerDuty); *warning* → chat channel; *info* → dashboard only. In
CloudWatch, that's one SNS topic per severity.

### 5.1 One topic, many subscribers

Alarms don't send e-mail themselves: they publish to an **SNS topic**,
and the topic delivers to its subscribers. Add Slack (AWS Chatbot),
PagerDuty or a Lambda later by subscribing them to the same topic —
without touching one alarm.

```hcl
resource "aws_sns_topic" "alerts" {
  name = "${var.name}-alerts"
}

resource "aws_sns_topic_subscription" "email" {
  topic_arn = aws_sns_topic.alerts.arn
  protocol  = "email"
  endpoint  = var.alert_email
}
```

An e-mail subscription stays **PendingConfirmation** until the address
owner clicks the link AWS sends:

```bash
aws sns list-subscriptions-by-topic --topic-arn <topic-arn> \
  --query 'Subscriptions[].SubscriptionArn' --output text
```

```text
PendingConfirmation        <- before the click
arn:aws:sns:ap-south-1:...:ostad-l24-alerts:70ffd2e1-...   <- after
```

![The SNS topic with its confirmed e-mail subscription](images/11-sns-topic.png)

**How to read it:** the topic (by ARN) is the one address every alarm
publishes to. Each row under *Subscriptions* is one delivery target with
its protocol (EMAIL here; also SMS, HTTPS, Lambda, SQS, Chatbot).
**Status: Confirmed** is what matters — *Pending confirmation* means
nothing is delivered yet.

### 5.2 The alarms

| Alarm | Watches | Fires when | Kind |
|---|---|---|---|
| `web-cpu-high` | `AWS/EC2 CPUUtilization` | > 70 % for 3 of 3 minutes | static threshold, built-in metric |
| `web-memory-high` | `CWAgent mem_used_percent` | > 80 % for 3 minutes | agent metric |
| `web-5xx` | `Ostad/Lesson24 Nginx5xx` | ≥ 5 in one minute | metric from logs |
| `web-status-check` | `AWS/EC2 StatusCheckFailed` | 2 minutes failed | built-in |
| `web-degraded` | the CPU **and** 5xx alarms | both in ALARM | **composite** |
| `orders-anomaly` | `Ostad/Lesson24 Orders` | outside the learned band, 2 of 2 × 5 min | **anomaly detection** (§6.2) |
| `pipeline-failed` | `Ostad/CICD RunFailed` | ≥ 1 in an hour | custom metric (§7) |
| `eks-node-cpu-high` | `ContainerInsights node_cpu_utilization` | > 80 % for 5 minutes | Container Insights |
| `eks-failed-nodes` | `ContainerInsights cluster_failed_node_count` | ≥ 1 for 2 minutes | Container Insights |
| `eks-weather-pod-restarts` | a **Metrics Insights** query | any restart in namespace `weather` | SQL over metrics |

Every alarm has `alarm_actions` **and** `ok_actions` → the same topic:
you also get the "it's over" mail.

The pod-restart alarm is different: one alarm for **every** pod in the
namespace, including pods that don't exist yet. Instead of one metric
with fixed dimensions it runs a query:

```hcl
metric_query {
  id          = "restarts"
  period      = 60
  return_data = true
  expression  = "SELECT MAX(pod_number_of_container_restarts) FROM SCHEMA(ContainerInsights, ClusterName, FullPodName, Namespace, PodName) WHERE ClusterName = 'ostad-l24-eks' AND Namespace = 'weather'"
}
```

The composite alarm only pages when the server is busy **and** failing —
CPU at 80 % during a deploy alone is not an incident:

```hcl
resource "aws_cloudwatch_composite_alarm" "web_degraded" {
  alarm_name = "${var.name}-web-degraded"
  alarm_rule = "ALARM(${aws_cloudwatch_metric_alarm.cpu_high.alarm_name}) AND ALARM(${aws_cloudwatch_metric_alarm.nginx_5xx.alarm_name})"
  alarm_actions = local.alarm_actions
  ok_actions    = local.alarm_actions
}
```

### 5.3 How an alarm decides

```mermaid
stateDiagram-v2
  [*] --> INSUFFICIENT_DATA: alarm created
  INSUFFICIENT_DATA --> OK: enough data, below threshold
  OK --> ALARM: M of N datapoints breach
  ALARM --> OK: datapoints back below
  ALARM --> INSUFFICIENT_DATA: data stops (treat_missing_data = missing)
  note right of ALARM: each state change runs its actions<br/>(SNS e-mail, Auto Scaling, EC2 recover)
```

- **Period** — how long one datapoint covers (60 s here).
- **Evaluation periods / datapoints to alarm** — "3 out of 3" = three
  bad minutes in a row; "2 out of 5" tolerates noise.
- **treat_missing_data** — what an empty minute means: `missing`
  (default: no change), `notBreaching` (good), `breaching` (bad — for
  heartbeats), `ignore`.

> **Common pitfall: the 5xx alarm stays in ALARM after the errors
> stopped.** A metric filter publishes only when log lines arrive — its
> `default_value` (0) included. If the errors stop because **all**
> traffic stopped, no new datapoint comes, and the alarm keeps looking
> at the last one, which was bad. As soon as normal requests arrive, the
> filter publishes zeros and the alarm goes OK within a minute. On a
> quiet service, alarm on an error **ratio**, or send a health-check
> request every minute.

### 5.4 Test every alarm: an incident on purpose

Trigger everything at once: CPU load and failing requests on the server
(through Session Manager — no SSH), a spike in `Orders`, and a pod that
crashes every 5 seconds:

```bash
aws ssm send-command --instance-ids <instance-id> --document-name AWS-RunShellScript \
  --parameters 'commands=["(for i in $(seq 1 420); do curl -s -o /dev/null http://localhost/fail; curl -s -o /dev/null http://localhost/; sleep 1; done) & stress-ng --cpu 2 --timeout 420s; wait"]'
python3 24-cloudwatch-monitoring/scripts/anomaly-demo.py spike
kubectl --context l24-eks -n weather apply -f 24-cloudwatch-monitoring/k8s/crashloop-demo.yaml
```

What to expect, and why each alarm takes the time it does:

| Alarm | Goes to ALARM after about | Why |
|---|---|---|
| `orders-anomaly` | under a minute | the script writes the last 15 minutes at once, so 2 bad 5-minute points exist immediately |
| `web-5xx` | 1 minute | one bad minute is enough |
| `eks-weather-pod-restarts` | 3 minutes | the pod restarts after ~1 minute, then the metric (1-minute period) and the query |
| `web-cpu-high`, then `web-degraded` | 5 minutes | 3 full minutes above 70 %, plus the time for EC2 to report them; the composite follows its children at once |

![All alarms: five in ALARM during the test](images/01-alarms.png)

**How to read it:** *State* — In alarm / OK / Insufficient data.
*Actions enabled* — notifications will be sent (an alarm can be muted
during maintenance). *Last state update* — sort by it to see the order
things broke: anomaly first, then 5xx, then pods, then CPU and the
composite together. That order is your incident timeline.

The composite alarm's timeline, and its two children:

![Composite alarm web-degraded with its child alarms](images/03-composite-alarm.png)

**How to read it:** the timeline bar is red only where **both** children
were red at the same time — two short blocks, while each child was red
for longer. *Child alarms* lists what the rule is made of; *Condition*
says "All of the alarms go in Alarm" (AND). That gap between the
children's red and the composite's red is exactly the noise it saves you
from.

The pod-restart alarm and its query result:

![The Metrics Insights alarm on pod restarts in namespace weather](images/06-pod-restart-alarm.png)

**How to read it:** the line is the query result — the highest restart
count of any pod in `weather` per minute. Spikes of 1–2 while the
crash-loop pod existed, back to 0 after it was deleted. The red text is
the threshold (> 0); the timeline below turns red each minute a restart
happened. One alarm covered a pod that didn't exist when the alarm was
created.

Each state change ran the SNS action — **History** shows it, both ways:

![Alarm history: state updates and "Successfully executed action" for SNS](images/04-cpu-alarm-history.png)

**How to read it:** every change of state comes in a pair — *State
update* (e.g. "OK to In alarm") and *Action* ("Successfully executed
action arn:aws:sns:...") — proof that the notification left. Read the
pairs as incidents: In alarm at one time, OK at the next = how long it
lasted. That duration, averaged over incidents, is your **time to
restore** (§7.1).

One e-mail per state change of each alarm — a test like this sends a
few dozen. Check delivery with the SNS metrics
`NumberOfNotificationsDelivered` and `NumberOfNotificationsFailed`.

### 5.5 Good alerting habits

- **Alert on symptoms users feel** (errors, latency, availability), not
  on every cause. CPU at 90 % that hurts nobody is a dashboard, not a
  page.
- **Every alert needs an action.** If the reader can't do anything,
  delete the alarm or make it a dashboard widget.
- **M of N datapoints** against flapping; composite alarms against alert
  storms.
- **Send OK too**, so people know when it's over.
- **Separate severities**: one topic for "wake someone up", one for
  "look tomorrow".
- **Name alarms** `<system>-<component>-<symptom>` and put the runbook
  link in `alarm_description`.
- **Test them.** Every alarm in this lesson was forced into ALARM once
  (§5.4). An alarm that never fired is an assumption.

---

## 6. AIOps: DevOps Guru and anomaly detection

**Theory: what "AIOps" means.** Machine learning applied to operations
data, for jobs that rules do badly:

| Job | Without ML | With ML |
|---|---|---|
| Know what's normal | you pick a threshold | the model learns a baseline per metric, with daily/weekly rhythm |
| Spot the unusual | fires on every crossing | flags values outside the learned range — in both directions |
| Correlate | 20 alarms from one outage | related anomalies grouped into one "insight" or investigation |
| Suggest a cause | you dig through graphs and logs | ranks likely causes (a deploy, a config change, one dependency) |

ML doesn't replace understanding: a model only knows "unusual", not
"bad" — a sale day is unusual and good. Keep static thresholds for hard
limits (disk full) and use ML where "normal" moves.

### 6.1 Amazon DevOps Guru — closed to new customers

DevOps Guru was AWS's "AIOps" service: point it at resources (by
CloudFormation stack or tag), it learns their normal metrics, logs and
events with machine learning, and opens **insights** — related anomalies
grouped together, with a likely cause and a recommendation — without
any rules or thresholds.

It's being retired. Trying to enable it here:

```text
Error: creating AWS DevOps Guru Resource Collection ("AWS_TAGS"): ... StatusCode: 403,
AccessDeniedException: Amazon DevOps Guru is no longer accepting new customer onboarding.
See https://docs.aws.amazon.com/devops-guru/latest/userguide/devops-guru-end-of-support.html
```

![DevOps Guru console: "no longer accepting new customers" banner](images/12-devops-guru.png)

**How to read it:** the blue banner is the end-of-support notice; the
page below still explains how the service worked — *Select coverage*
(which resources) → *Data sources* (CloudWatch metrics, logs, CloudTrail,
Config) → *ML analysis* → *Insights* with recommendations → *Integrations*
(SNS, EventBridge, OpsCenter).

| Date | What happens |
|---|---|
| 2026-10-29 | no new customers (accounts that never used it can't start) |
| until 2027-09-30 | existing customers keep using it; no new features |
| after 2027-09-30 | console, API and the `AWS::DevOpsGuru::*` CloudFormation types stop working |

AWS's own replacements, per the end-of-support page: **CloudWatch**
anomaly detection and alarms for the "learn normal, alert on unusual"
part (§6.2), and **AWS Ops Agent** (formerly *AWS DevOps Agent*) for
investigating and correlating operational issues. Inside CloudWatch, the
**Investigate** button on every alarm page (top right in the alarm
screenshots) starts an AI-assisted **CloudWatch investigation** of that
alarm. This lesson doesn't start one, so the cost stays predictable.

> In an older account where DevOps Guru is still on: set its coverage to
> **None** before September 2027 and remove `AWS::DevOpsGuru::*` from
> your CloudFormation/Terraform, or those stacks will fail to update.

### 6.2 AI-based alerting: CloudWatch anomaly detection

**Theory: how the band is made.**

1. **Training.** CloudWatch fits a model to up to 2 weeks of the
   metric's history, looking for **trend** (going up slowly?) and
   **seasonality** (same shape every day? every week?).
2. **Expected value.** For every moment, the model predicts a value.
3. **Band.** Around the prediction it draws a band **N standard
   deviations** wide — N is the number in `ANOMALY_DETECTION_BAND(m1, N)`.
4. **Alarm.** Above the band, below it, or either — your choice of
   comparison operator — for M out of N datapoints.
5. **Keeps learning.** The model retrains as data arrives; you can
   **exclude** time ranges (an outage, a holiday) so they don't become
   "normal".

| Band width | Effect |
|---|---|
| 1–2 | narrow: catches small deviations, more false alarms |
| 2 (this lesson) | the usual starting point |
| 3–4 | wide: only big anomalies, fewer alerts |

A static threshold needs you to know "normal". For traffic that is high
in the evening and low at night, any single number is wrong half of
the day. **Anomaly detection** learns the metric's pattern — hour of
day, day of week, trend — from up to two weeks of history, and draws a
**band** of expected values. The alarm fires when the metric leaves the
band, in either direction: a spike **or** an outage.

```hcl
resource "aws_cloudwatch_metric_alarm" "orders_anomaly" {
  alarm_name          = "${var.name}-orders-anomaly"
  comparison_operator = "LessThanLowerOrGreaterThanUpperThreshold"
  evaluation_periods  = 2
  datapoints_to_alarm = 2
  threshold_metric_id = "band"
  alarm_actions       = local.alarm_actions
  ok_actions          = local.alarm_actions

  metric_query {
    id          = "band"
    expression  = "ANOMALY_DETECTION_BAND(m1, 2)"   # 2 = width in standard deviations
    return_data = true
  }
  metric_query {
    id          = "m1"
    return_data = true
    metric {
      namespace   = "Ostad/Lesson24"
      metric_name = "Orders"
      period      = 300
      stat        = "Average"
    }
  }
}
```

A model normally needs days of real data. In class we write the history
ourselves: CloudWatch accepts datapoints up to **two weeks old**, so
[`scripts/anomaly-demo.py`](scripts/anomaly-demo.py) publishes 14 days
of a made-up "orders" metric with a daily rhythm (one point every
5 minutes, through the AWS CLI):

```bash
python3 24-cloudwatch-monitoring/scripts/anomaly-demo.py history
```

```text
published 4027 points of Ostad/Lesson24 Orders
```

The model was trained within a few minutes:

```bash
aws cloudwatch describe-anomaly-detectors \
  --query 'AnomalyDetectors[].[SingleMetricAnomalyDetector.MetricName,StateValue]' --output text
```

```text
Orders    TRAINED_INSUFFICIENT_DATA
```

`TRAINED_INSUFFICIENT_DATA` = the model is ready, it's only waiting for
the next datapoint to compare; with new data the alarm went to OK
(`TRAINED` is the state with current data).

Then `anomaly-demo.py spike` — four times normal for 15 minutes — puts
the alarm into ALARM within a minute. The grey band is "expected"; red
points are outside it:

![Anomaly detection alarm: Orders leaves the expected band](images/02-anomaly-alarm.png)

**How to read it:** the blue line is the metric; the grey area is the
band (*Orders (expected)*). The subtitle is the rule in words: "Orders
is outside the band (width: 2) for 2 datapoints within 10 minutes".
Points inside the grey are normal whatever their value; the red points
are the ones that broke the rule. The timeline below shows when the
alarm was OK (green) and In alarm (red). Note there's no threshold
number anywhere — the band moves with the time of day.

> **Common pitfall: the band looks wrong after re-sending data.** With
> the `Sum` statistic, sending a point for a 5-minute slot that already
> has one **adds** them: the graph jumps to double and the model sees a
> "change" that never happened. With `Average`, a re-sent point averages
> instead. Pick the statistic that matches how the data arrives.

Where anomaly detection fits: request counts, latency, queue depth,
sign-ups, revenue per minute — metrics with a rhythm. For "disk 95 %
full" a static threshold is simpler and clearer.

---

## 7. Monitoring CI/CD

### 7.1 What to measure

The pipeline is a production system too: if it's broken or slow,
nothing ships. The four **DORA** metrics are the standard yardstick:

| Metric | Question | From |
|---|---|---|
| Deployment frequency | how often do we ship? | count of successful deploy runs |
| Lead time for changes | commit → production, how long? | run start/end, commit time |
| Change failure rate | what share of deploys go wrong? | failed runs, rollbacks (lesson 23 §8) |
| Time to restore | how fast do we recover? | from ALARM to OK of the app's alarms |

Plus pipeline health itself: run duration (getting slower?), queue time,
flaky steps, and — for GitOps — whether Argo CD is in sync.

### 7.2 GitHub Actions → CloudWatch

[`scripts/pipeline-metrics.py`](scripts/pipeline-metrics.py) reads the
runs of lesson 23's `gitops-build.yml` with the GitHub CLI and publishes
one set of metrics per run, **at the run's own time**:

```bash
python3 24-cloudwatch-monitoring/scripts/pipeline-metrics.py \
  ashikMostofaTonmoy/three-tier-terraform gitops-build.yml 14
```

```text
#5   2026-12-07T14:32:13Z  push              success      40 s
#4   2026-12-07T14:24:29Z  workflow_dispatch success      48 s
#3   2026-12-07T14:19:00Z  workflow_dispatch success      37 s
#2   2026-12-07T14:14:33Z  workflow_dispatch success      43 s
#1   2026-12-07T14:06:20Z  push              success      74 s
published 15 data points for 5 runs to Ostad/CICD
```

| Metric (namespace `Ostad/CICD`, dimension `Workflow`) | Value |
|---|---|
| `RunDuration` | seconds from start to finish |
| `RunSucceeded` | 1 or 0 |
| `RunFailed` | 1 or 0 |

The `ostad-l24-cicd` dashboard (`cicd.tf`) opens on the last 2 days;
the `pipeline-failed` alarm e-mails on any failed run:

![CI/CD dashboard: 5 runs, 0 failed, run duration](images/07-cicd-dashboard.png)

**How to read it:** *Runs (2 days)* — 5 succeeded, 0 failed: deployment
frequency and change failure rate (0 %) at a glance. *Run duration* —
the first run took over a minute, the next ones about 40 s: the build
cache (lesson 23 §5.1) is working; a line creeping upward over weeks
means the pipeline is getting slower. *Deployments per hour* — how
releases cluster in time; a red (failed) series rising is the first sign
of a broken main branch.

### 7.3 In a real pipeline

Publish from the workflow itself, as its last step, so every run counts —
including failed ones (`if: always()`). AWS credentials come from
**OIDC** (lesson 15), never from stored keys. A sketch (not part of this
lesson's run):

```yaml
permissions:
  id-token: write
  contents: read
...
      - uses: aws-actions/configure-aws-credentials@v5
        if: always()
        with:
          role-to-assume: arn:aws:iam::<account>:role/github-metrics   # may only cloudwatch:PutMetricData
          aws-region: ap-south-1
      - name: Report this run to CloudWatch
        if: always()
        run: |
          aws cloudwatch put-metric-data --namespace Ostad/CICD \
            --dimensions Workflow=gitops-build \
            --metric-name RunFailed --value ${{ job.status == 'failure' && 1 || 0 }}
```

### 7.4 Best practices for CI/CD monitoring

- **Alarm on failure of the main branch**, not on every PR run.
- **Watch duration trends**: a build that grows from 40 s to 4 min
  slows everyone; alarm on p90 duration.
- **Mark deploys on the app's graphs** (a metric `Deploy=1` at deploy
  time, or the deploy annotations of your dashboard tool) — "errors
  started right after the 14:32 deploy" is the fastest root cause there
  is.
- **Check after deploying**: lesson 23's canary analysis is CI/CD
  monitoring wired into the release itself.
- **Keep the pipeline's own logs** (build logs, Argo CD history) as long
  as you'd need them for an incident review.
- **Least privilege** for whatever publishes metrics:
  `cloudwatch:PutMetricData`, scoped with a `cloudwatch:namespace`
  condition.

### 7.5 The whole account at a glance

**CloudWatch → Overview** puts every alarm by service and the recent
ones side by side (EC2, EKS, `CWAgent`, and our own namespaces):

![CloudWatch overview: alarms by service and recent alarms](images/13-cloudwatch-overview.png)

**How to read it:** *Alarms by AWS service* groups every alarm by the
namespace it watches — the red share of `Ostad/Lesson24` says "something
in our app is alarming", while EC2, EKS, `CWAgent` and `Ostad/CICD` are
all green. *Recent alarms* shows the last ones to fire with their graphs.
This is the page to open first in an incident: which **area** is
red, before which **metric**.

---

## 8. What it cost

For a run of about an hour and a quarter (both stacks, the tests, then
§9), estimated from list prices — Cost Explorer shows the real figure
about a day later:

| Item | Estimate |
|---|---|
| EKS control plane, ~1 h | ~$0.10 |
| 2 × t3.medium, ~50 min | ~$0.08 |
| t3.micro + detailed monitoring, ~1 h 15 min | ~$0.02 |
| Custom metrics (~25 series), 10 alarms incl. anomaly and composite, ~1 h | < $0.02 |
| Logs ingested (a few MB), PutMetricData (~30 calls), SNS e-mail (34) | < $0.01 |
| EBS (node disks 2 × 20 GB, ~1 h) | < $0.01 |
| **Total** | **~$0.25** |

> The expensive mistakes are the ones you forget: a NAT gateway
> (~$0.056/hour **each**, plus data), a load balancer, extended-support
> EKS, log groups that never expire, and a cluster left running over a
> weekend (~$12 for this one).

---

## 9. Clean up

In this order — the app first, so nothing in the
cluster holds AWS resources, then the cluster, then stack 1, then what
Terraform didn't create:

```bash
export AWS_PROFILE=gen-developer AWS_REGION=ap-south-1

# 1. The app (no PVC, no LoadBalancer here - but in general those leave
#    EBS volumes and load balancers behind if the cluster goes first)
kubectl --context l24-eks delete namespace weather

# 2. The EKS stack (about 10 minutes)
cd 24-cloudwatch-monitoring/eks && terraform destroy

# 3. The monitoring stack
cd ../monitoring && terraform destroy

# 4. What Terraform didn't create, or what came back after it deleted it
aws logs delete-log-group --log-group-name /aws/application-signals/data
aws logs delete-log-group --log-group-name /aws/service-events/backend
#    Fluent Bit can re-create a Container Insights log group in the
#    seconds before the nodes are gone - delete whatever is left:
aws logs describe-log-groups --log-group-name-prefix /aws/containerinsights/ --query 'logGroups[].logGroupName' --output text
aws logs delete-log-group --log-group-name /aws/containerinsights/ostad-l24-eks/dataplane
#    Deleting an anomaly alarm keeps its model (the "anomaly detector"):
aws cloudwatch delete-anomaly-detector --single-metric-anomaly-detector \
  '{"Namespace":"Ostad/Lesson24","MetricName":"Orders","Stat":"Average"}'

# 5. The kubeconfig entries
kubectl config delete-context l24-eks
kubectl config delete-cluster arn:aws:eks:ap-south-1:<account>:cluster/ostad-l24-eks
kubectl config delete-user arn:aws:eks:ap-south-1:<account>:cluster/ostad-l24-eks
```

Verify — every command should print nothing:

```bash
aws eks list-clusters --query 'clusters' --output text
aws ec2 describe-instances --filters Name=tag:Project,Values=ostad-lesson-24 Name=instance-state-name,Values=pending,running,stopping,stopped --query 'Reservations[].Instances[].InstanceId' --output text
aws cloudwatch describe-alarms --alarm-name-prefix ostad-l24 --query 'MetricAlarms[].AlarmName' --output text
aws logs describe-log-groups --query 'logGroups[].logGroupName' --output text
aws cloudwatch describe-anomaly-detectors --query 'AnomalyDetectors[].SingleMetricAnomalyDetector.MetricName' --output text
aws sns list-topics --query 'Topics[].TopicArn' --output text
aws cloudwatch list-dashboards --dashboard-name-prefix ostad-l24 --query 'DashboardEntries[].DashboardName' --output text
```

Metrics can't be deleted: custom metrics with no new data stop being
billed and disappear from the console after two weeks.

---

## If it breaks

| Symptom | Cause | Fix |
|---|---|---|
| No alarm e-mails | subscription still `PendingConfirmation` | click the link in the confirmation mail; check spam (§5.1) |
| No `CWAgent` metrics | agent not running or no permission | `systemctl status amazon-cloudwatch-agent`; role has `CloudWatchAgentServerPolicy` (§3.2) |
| Instance missing in Systems Manager | SSM agent started before the new role worked | reboot once (§3.3 pitfall) |
| Log group exists, no streams | nothing written to the file yet | send a request; the agent creates the stream on the first line |
| 5xx alarm stuck in ALARM | log-based metric gets no new data | normal traffic, or alarm on a ratio (§5.3 pitfall) |
| Alarm stays `INSUFFICIENT_DATA` | wrong dimensions (e.g. disk `device`/`fstype`), or period shorter than the data | `aws cloudwatch list-metrics` and copy the dimensions exactly |
| `PutMetricData`: `must specify a time within the past two weeks` | timestamp at or past the 14-day edge | start a little later (the script keeps a 30-minute margin) |
| Anomaly alarm `INSUFFICIENT_DATA` | model still training, or no current data | `describe-anomaly-detectors` until `TRAINED`; send data |
| DevOps Guru `AccessDeniedException ... no longer accepting new customer onboarding` | service retired for new accounts | anomaly detection, investigations (§6.1) |
| EKS costs $0.60/hour | version in extended support | a current version; `upgrade_policy` STANDARD (§2) |
| `kubectl` hits the wrong cluster after `update-kubeconfig` | it switched the current context | `kubectl config use-context <yours>`; use `--context` (§4.1) |
| Pods show extra `opentelemetry-auto-instrumentation-*` init containers | the add-on's Application Signals auto-instrumentation | expected; opt out per namespace if unwanted (§4.5) |
| Log groups or an anomaly detector left after `terraform destroy` | created by AWS services, re-created by Fluent Bit while the cluster was going, or kept when the alarm was deleted | §9 step 4 |

---

**Next:** this is the last lesson so far. Back to the [course overview](../README.md).
