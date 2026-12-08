# three-tier-terraform

Infrastructure as Code for the "Master in DevOps" course: Terraform fundamentals, the production 3-tier VPC as code, Auto Scaling, CI/CD to Auto Scaling Groups, containerizing the app with Docker and Docker Compose, and migrating it to Kubernetes.
This repo recreates the exact architecture built by hand with AWS CLI
shell scripts in [`three-tier-deployment`](https://github.com/ashikMostofaTonmoy/three-tier-deployment),
this time as Terraform: the same Weather Board three-tier app, the same
custom VPC, the same production-ready private/ALB topology — expressed
declaratively instead of as imperative scripts, so the two can be studied
side by side.

Structured after [`terraform-iac-foundations-to-3tier`](https://github.com/sarowar-alam/terraform-iac-foundations-to-3tier):
**one self-contained folder per lesson**, each with its own README, rather
than one giant document — Terraform earns the extra structure.

## Start here (new students)

1. **Find today's topic** in [Lessons](#lessons) below. Each topic lists
   its lesson folders, and its **syllabus map** shows exactly which folder
   and section covers each item of the class outline.
2. **Check the prerequisites** below once, and create the shared Terraform
   state bucket once: [`04-remote-state-s3/bootstrap`](04-remote-state-s3/)
   (every lesson from `04` on stores its state there).
3. **Work one lesson folder at a time**, in number order. Each folder is
   self-contained: `cd` in, read its `README.md`, then
   `terraform init` → `plan` → `apply`. Every README shows the real output
   to expect and has an **"If it breaks"** section at the end.
4. **Some lessons depend on an earlier one still being applied** — the
   README says so at the top of its "Run it" section. The only ones:
   `13`-`16` need lesson `12`'s AMI. The Docker lessons `17`-`18` need
   only the state bucket from `04`. Lesson `19` (Kubernetes) uses no AWS
   or Terraform at all, just a cluster you can reach with `kubectl`.
5. **Clean up at the end of every session** — see
   [Cleaning up after every class](#cleaning-up-after-every-class). One
   command does it: `bash scripts/cleanup-everything.sh --yes`.

Every command in every README was run against a real AWS account; where
something could *not* be verified, the README says so in a
**Verification status** box at the top.

## Prerequisites

- Terraform >= 1.5.0
- AWS CLI, configured with a profile that can create VPCs/EC2/RDS/IAM/S3/
  Secrets Manager/ELB resources in `ap-southeast-1` (every lesson defaults
  to profile `ostad` — override via `terraform.tfvars`)
- Node.js + npm (lessons 05 and 08-14 build the frontend locally)
- An SSH client (lesson 10 uses it for real)
- For the CI/CD lessons: your own **fork** of this repo on GitHub, and the
  [GitHub CLI](https://cli.github.com/) (`gh`) logged in
- For the Docker lessons (`17`-`18`): [Docker Desktop](https://www.docker.com/products/docker-desktop/)
  (Windows/macOS) or Docker Engine (Linux), and the
  [Session Manager plugin](https://docs.aws.amazon.com/systems-manager/latest/userguide/session-manager-working-with-install-plugin.html)
  for the AWS CLI (lesson 18's Grafana tunnel)
- For the Kubernetes lesson (`19`): [kubectl](https://kubernetes.io/docs/tasks/tools/),
  access to a cluster (the lesson uses the context `k3s-dev`), and Docker

## Cost and cleanup — read this first

**Every lesson ends with `terraform destroy`.** Lessons from `06` onward
provision a NAT Gateway (~$0.05/hr), and lessons `08`+ add RDS (~$0.017/hr
for `db.t3.micro`) and an ALB (~$0.0225/hr) — none of it expensive for the
time it takes to work through one lesson, but none of it free either.
**Never leave a lesson applied longer than you're actively using it.**

`04-remote-state-s3/bootstrap/` is the one exception — an S3 bucket and
DynamoDB table shared by every lesson from `04` onward. Create it once,
keep it until every other lesson is destroyed, then tear it down last (see
[lesson 11's README](11-complete-production-deployment/README.md#5-clean-up--including-the-bootstrap-for-the-first-time)).

Lessons `12` and `13` add one more ordering rule: lesson 13 launches every
instance from the AMI lesson 12 bakes, so destroy **13, then 12, then the
bootstrap**. Lesson 13 runs ~US$0.16/hour (NAT, RDS, ALB, four instances).

## Cleaning up after every class

Do this at the end of **every** session — a forgotten NAT Gateway + RDS +
ALB is ~US$4/day, every day, until someone notices.

### 1. The normal way — `terraform destroy`, newest lesson first

```bash
cd 18-docker-compose              && terraform destroy   # whichever lessons you applied,
cd ../17-docker-fundamentals      && terraform destroy   # newest first
cd ../15-github-actions-asg       && terraform destroy
cd ../14-cicd-codepipeline        && terraform destroy
cd ../13-auto-scaling-groups      && terraform destroy
cd ../12-golden-ami               && terraform destroy   # after 13/14/15 — they launch from its AMI
cd ../14-cicd-codepipeline/github-connection && terraform destroy   # optional: keeps you from re-approving next time
cd ../../04-remote-state-s3/bootstrap && terraform destroy  # ALWAYS LAST — see below
```

Order matters for two reasons:

- **Dependencies across lessons.** Lessons 13-15 launch instances from
  lesson 12's AMI — destroy them first.
- **The state bucket goes last, always.** Every lesson from 04 on keeps its
  Terraform state in `three-tier-terraform-state-<account-id>`. Delete that
  bucket while resources still exist and Terraform loses track of them:
  `terraform destroy` can no longer remove what it no longer knows about,
  and they keep billing. (This happened during the CI/CD lessons — the
  bucket was emptied and deleted from the console with a full stack still
  running. Step 2 is how it was cleaned up.)

The bootstrap bucket is versioned, so `terraform destroy` on it fails
until every object version is gone — see
[lesson 11 §5](11-complete-production-deployment/README.md#5-clean-up--including-the-bootstrap-for-the-first-time),
or just use step 2.

### 2. The safety net — one script, no state needed

[`scripts/cleanup-everything.sh`](scripts/cleanup-everything.sh) finds
every resource this course creates **by name/tag** (`three-tier-terraform*`
/ `three-tier-tf*`) and deletes it in dependency order — Auto Scaling
groups first (or they'd relaunch what you terminate), then load balancers,
RDS, instances, NAT Gateways, then target groups, launch templates,
security groups (rules revoked first, so chained groups don't block each
other), VPCs, AMIs + snapshots, secrets, ECR repositories (with their images), alarms, IAM roles, the GitHub
connection, CloudWatch dashboards, S3 buckets (every version emptied), and the lock table.

```bash
bash scripts/cleanup-everything.sh            # DRY RUN — lists what it would delete, deletes nothing
bash scripts/cleanup-everything.sh --yes      # delete it all
# also delete the CI/CD lessons' GitHub repo variables (15, 16, 18) and the account-wide GitHub OIDC provider:
bash scripts/cleanup-everything.sh --yes --github-repo your-user/three-tier-terraform --include-github-oidc
bash scripts/cleanup-everything.sh            # run the dry run again: it should list nothing
```

Kubernetes resources are not AWS resources, so the script doesn't touch them.
For lesson 19: `kubectl --context k3s-dev delete namespace weather`.

Use it when:

- you're not sure which lessons are still applied,
- Terraform state is gone or broken (deleted bucket, lost laptop, half-failed destroy),
- you just want **one command at the end of class**.

`--include-github-oidc` is opt-in because an AWS account can hold only one
GitHub OIDC provider, and other projects in the same account may rely on it.
Uses `AWS_PROFILE` (default `ostad`) and `AWS_REGION` (default
`ap-southeast-1`); run it from Git Bash on Windows or any Linux/macOS shell.

### 3. Verify — trust the account, not the tool

```bash
aws autoscaling describe-auto-scaling-groups --query 'length(AutoScalingGroups)'
aws ec2 describe-nat-gateways --filter Name=state,Values=available --query 'length(NatGateways)'
aws rds describe-db-instances --query 'length(DBInstances)'
aws elbv2 describe-load-balancers --query 'length(LoadBalancers)'
aws ec2 describe-instances --filters Name=instance-state-name,Values=running,stopped --query 'length(Reservations)'
```

All `0` (assuming nothing else lives in the account) means nothing is billing.

## Lessons

### Terraform Fundamentals

| # | Lesson | What it covers |
|---|---|---|
| [01](01-terraform-fundamentals/) | Terraform Fundamentals | IaC vs. shell scripts, the init/plan/apply/destroy workflow, your first EC2 instance |
| [02](02-github-copilot-for-terraform/) | Writing Terraform with GitHub Copilot | A real before/after session — what Copilot gets wrong by default (security groups open to the world) and a review checklist |
| [03](03-modules-and-security/) | Terraform Modules & Security | Local modules, the `sensitive` flag and its real limits, a least-privilege IAM policy for whoever runs `terraform apply` |
| [04](04-remote-state-s3/) | Remote State Management | S3 backend + DynamoDB locking, bootstrapped once, proven with a real concurrent-apply lock conflict |
| [05](05-complete-infra-provisioning/) | Complete Infrastructure Provisioning | **Fundamentals capstone** — the full single-VM three-tier app (Secrets Manager, `user_data`, S3-staged build artifacts), recreating `three-tier-deployment` Part 2 |

**Syllabus map — Terraform Fundamentals**

| Topic | Where it's taught |
|---|---|
| Introduction to Infrastructure as Code (IaC) | [01](01-terraform-fundamentals/) §1 |
| Introduction to Terraform and setup | [01](01-terraform-fundamentals/) §2 |
| Terraform Architecture and Workflow | [01](01-terraform-fundamentals/) §3 |
| First EC2 Instance with Terraform | [01](01-terraform-fundamentals/) §4 |
| Write Terraform scripts using GitHub Copilot | [02](02-github-copilot-for-terraform/) |
| Terraform Modules & Security | [03](03-modules-and-security/) |
| Remote State Management (S3) | [04](04-remote-state-s3/) |
| Complete Infrastructure Provisioning with Terraform | [05](05-complete-infra-provisioning/) |

### Recreate the Production-Ready 3-Tier VPC with Terraform

| # | Lesson | What it covers |
|---|---|---|
| [06](06-vpc-networking/) | VPC Networking | 6 subnets, 2 AZs, 3 tiers, one NAT Gateway — Terraform's version of `three-tier-deployment`'s Part 5/6 VPC |
| [07](07-security-groups-as-code/) | Security Groups as Code | The alb→frontend→backend→db chain, and why it destroys cleanly where the original shell-script version needed a manual workaround |
| [08](08-three-tier-deployment/) | Three-Tier Deployment | Frontend + backend on separate instances, Postgres replaced by RDS, across the custom VPC |
| [09](09-load-balancer-target-groups/) | Load Balancer and Target Groups | The frontend goes fully private; the ALB becomes the only public entry point |
| [10](10-bastion-host/) | Bastion Host | A real Terraform-generated SSH key pair, `ProxyJump` to private instances, proven alongside (not instead of) SSM |
| [11](11-complete-production-deployment/) | Complete Production Deployment | **Production VPC capstone** — everything from 06-10 in one `apply`, full state/outputs walkthrough, final teardown including the bootstrap |

**Syllabus map — Production-Ready 3-Tier VPC with Terraform**

| Topic | Where it's taught |
|---|---|
| Using Terraform modules for deploying multiple resources | [08](08-three-tier-deployment/) (vpc, rds, secrets, iam, ec2 modules together), [11](11-complete-production-deployment/) §1 |
| Creating VPC, Subnets, and Networking with Terraform | [06](06-vpc-networking/) |
| Deploying the Three-Tier Application with Terraform | [08](08-three-tier-deployment/) |
| Load Balancer and Target Groups with Terraform | [09](09-load-balancer-target-groups/) |
| Security Groups as Code | [07](07-security-groups-as-code/) |
| Bastion Host for secure SSH access | [10](10-bastion-host/) |
| Managing Terraform State and Outputs | [04](04-remote-state-s3/) (remote state), [11](11-complete-production-deployment/) §3 (state list / outputs walkthrough) |

### Auto Scaling for 3-Tier Applications (High Availability & Self-Healing)

| # | Lesson | What it covers |
|---|---|---|
| [12](12-golden-ami/) | Golden AMI from an Existing Instance | Builder EC2 → wait for it to power off → `aws_ami_from_instance`. Runtime-only image (Node, PM2, Nginx, AWS CLI, CodeDeploy agent), and why not to bake app code in |
| [13](13-auto-scaling-groups/) | Auto Scaling Groups | Launch templates, backend + frontend ASGs across 2 AZs, ALB path routing, ELB health checks, self-healing (instance killed / app killed), target tracking vs. step scaling under real load, instance refresh to roll a new AMI with zero failed requests |

**Syllabus map — Auto Scaling for 3-Tier Applications**

| Topic | Where it's taught |
|---|---|
| Why Auto Scaling is Mandatory in Production | [13](13-auto-scaling-groups/) §1 |
| Auto Scaling Architecture for the Three-Tier App | [13](13-auto-scaling-groups/) §2 |
| Creating AMI from Existing Application | [12](12-golden-ami/) (all) |
| Launch Templates Configuration | [13](13-auto-scaling-groups/) §3 |
| Convert Backend EC2 into Auto Scaling Group | [13](13-auto-scaling-groups/) §3 ("Converting the backend…" table) |
| Health Checks & Self-Healing Mechanisms | [13](13-auto-scaling-groups/) §5 |
| Scaling Policies (Target Tracking, Step Scaling) | [13](13-auto-scaling-groups/) §6 |
| (Optional) Frontend Auto Scaling Group | [13](13-auto-scaling-groups/) §3 + §6.2 — skip by deleting `module "frontend_asg"` and keeping a single frontend as in [11](11-complete-production-deployment/) |
| Load Balancer Integration with Auto Scaling | [13](13-auto-scaling-groups/) §2 (path routing, `target_group_arns`) |
| Update Terraform Code for Auto Scaling Groups | [13](13-auto-scaling-groups/) §3 (`modules/asg`) |
| Managing Auto Scaling with Infrastructure as Code | [13](13-auto-scaling-groups/) §6.3 (`ignore_changes`) + §7 (instance refresh) |

### CI/CD with AWS CodePipeline — Deploying to Auto Scaling Groups

| # | Lesson | What it covers |
|---|---|---|
| [14](14-cicd-codepipeline/) | CI/CD with AWS CodePipeline | GitHub → CodePipeline → CodeBuild → CodeDeploy into both ASGs, all as Terraform. One-at-a-time in-place deploys with traffic control, automatic deploy to new ASG instances, automatic rollback of a deliberately broken release. *Verification status: CodeDeploy side verified live; CodeBuild stage blocked by an AWS account limit — see its README §3.* |
| [15](15-github-actions-asg/) | Deploy with GitHub Actions only | No AWS CI/CD services: GitHub Actions + OIDC (no stored keys) → S3 releases → ASG instance refresh, launch-before-terminate. Rollback by re-pointing to an older release |
| [16](16-blue-green-deployment/) | Blue/Green Deployment with GitHub Actions | Theory of deployment strategies, then two backend fleets behind weighted ALB rules: deploy to the idle color, test it through a header "test door", switch all users in one call (measured: one clean cutover, no mixed versions), roll back in 34 s. Canary as an exercise |

**Syllabus map — CI/CD with AWS CodePipeline**

| Topic | Where it's taught |
|---|---|
| CI/CD Challenges with Auto Scaling Groups | [14](14-cicd-codepipeline/) §1 |
| CI/CD Architecture for the Three-Tier App | [14](14-cicd-codepipeline/) §2 |
| Create CI/CD Pipeline for Backend Auto Scaling Group | [14](14-cicd-codepipeline/) §3 (`pipeline.tf`, `deploy/`) + §4 |
| Blue/Green Deployment Strategy | [16](16-blue-green-deployment/) — theory §1-2 and §6, hands-on §9 (why it's needed: [14](14-cicd-codepipeline/) §5.3) |
| Auto-Deploy to New Instances in Auto Scaling Group | [14](14-cicd-codepipeline/) §5.2 (CodeDeploy lifecycle hook); [15](15-github-actions-asg/) §2 (boot `current/`) |
| CI/CD for Frontend Auto Scaling Group | [14](14-cicd-codepipeline/) §3 (frontend deployment group) |
| Zero-Downtime Deployment Techniques | [14](14-cicd-codepipeline/) §6 (traffic control, draining, one-at-a-time); [15](15-github-actions-asg/) §4-5 (launch-before-terminate); [16](16-blue-green-deployment/) §1 (strategies compared) + §9 (cutover measured) |
| Testing Auto-Scaling Behavior | [14](14-cicd-codepipeline/) §5 (every test is a reproducible exercise, incl. breaking a release on purpose) |
| Automating CI/CD Pipeline Creation with Terraform | [14](14-cicd-codepipeline/) §3; [15](15-github-actions-asg/) §3 (`github.tf`) |
| *Extra:* deploy with GitHub CI/CD only | [15](15-github-actions-asg/) |

### Docker Fundamentals & Containerizing the Three-Tier App

| # | Lesson | What it covers |
|---|---|---|
| [17](17-docker-fundamentals/) | Docker Fundamentals | Why containers; namespaces, cgroups and layers shown live on EC2; Docker architecture; containers vs VMs (measured); installing Docker on EC2; images vs containers; **Docker networking in depth** (bridge internals: veth, Linux bridge, iptables NAT; DNS; drivers; pitfalls); Dockerfile best practices; Dockerfiles for backend and frontend (multi-stage: 223 MB → 63.6 MB); local testing; Docker Hub; ECR with scanning (135 findings → 0) |

**Syllabus map — Docker Fundamentals & Containerizing**

| Topic | Where it's taught |
|---|---|
| Introduction to Containerization — Why Move from VMs to Containers? | [17](17-docker-fundamentals/) §1 |
| What is Docker and Docker Architecture | [17](17-docker-fundamentals/) §2 (what a container is), §3 (architecture) |
| Docker vs Virtual Machines — Performance & Resource Comparison | [17](17-docker-fundamentals/) §4 |
| Benefits of Containerization for Our Three-Tier Application | [17](17-docker-fundamentals/) §5 |
| Installing Docker on EC2 Instance | [17](17-docker-fundamentals/) §6 |
| Docker Images vs Containers | [17](17-docker-fundamentals/) §7 |
| *Extra:* Docker networking (theory + internals) | [17](17-docker-fundamentals/) §8 |
| Writing Dockerfile Best Practices | [17](17-docker-fundamentals/) §9 |
| Analyzing the Backend for Containerization | [17](17-docker-fundamentals/) §10 |
| Creating Dockerfile for the Backend Application | [17](17-docker-fundamentals/) §11 |
| Analyzing the Frontend for Containerization | [17](17-docker-fundamentals/) §12 |
| Creating Dockerfile for the Frontend Application | [17](17-docker-fundamentals/) §13 |
| Multi-stage Builds for Optimization | [17](17-docker-fundamentals/) §13 |
| Building Images for the Application | [17](17-docker-fundamentals/) §14 |
| Testing Containers Locally | [17](17-docker-fundamentals/) §15 |
| Pushing Images to DockerHub | [17](17-docker-fundamentals/) §16 |
| AWS Elastic Container Registry (ECR) Setup | [17](17-docker-fundamentals/) §17.1 |
| Pushing Images to AWS ECR | [17](17-docker-fundamentals/) §17.2-17.4 |

### Docker Compose & Migrating Deployment from VMs to Containers

| # | Lesson | What it covers |
|---|---|---|
| [18](18-docker-compose/) | Docker Compose | The whole stack in one `compose.yaml`: Postgres in a container (replacing RDS) with a volume and a migration job, three segmented networks, health-check-ordered start-up, profiles; Prometheus + Grafana + Loki + Grafana Alloy + cAdvisor; one EC2 Docker host; GitHub Actions → ECR → SSM deploy; measured deploys (~8 s gap), 19 s rollback; VM vs Docker compared |

**Syllabus map — Docker Compose & Migrating to Containers**

| Topic | Where it's taught |
|---|---|
| Introduction to Docker Compose | [18](18-docker-compose/) §1 |
| Writing docker-compose.yml for the Three-Tier Application | [18](18-docker-compose/) §2 |
| Migrating Database to Docker Container | [18](18-docker-compose/) §3 |
| Managing Multi-Container Applications | [18](18-docker-compose/) §4 |
| Docker Networks and Volumes | [18](18-docker-compose/) §5 (networking theory: [17](17-docker-fundamentals/) §8) |
| Environment Variables Management | [18](18-docker-compose/) §6 |
| Deploying the Full Application Stack with Docker Compose | [18](18-docker-compose/) §7 |
| Health Checks and Container Monitoring | [18](18-docker-compose/) §8 |
| Comparing: Traditional VM Deployment vs Docker Deployment | [18](18-docker-compose/) §14 (measured), [17](17-docker-fundamentals/) §4-5 |
| Migrating GitHub Actions CI/CD from VMs to Docker | [18](18-docker-compose/) §12.1 |
| Automating Docker Image Build and Push in CI/CD Pipeline | [18](18-docker-compose/) §12.2-12.4 (`docker-deploy.yml`) |
| Deploying Containers on AWS EC2 | [18](18-docker-compose/) §11, §13 |
| Configuring Loki to Collect Docker Container Logs | [18](18-docker-compose/) §9.1-9.2 (Grafana Alloy) |
| Logging with Loki | [18](18-docker-compose/) §9.3 |
| Monitoring the Dockerized Application with Prometheus & Grafana | [18](18-docker-compose/) §10 |

### Database & Backend Migration to Kubernetes

| # | Lesson | What it covers |
|---|---|---|
| [19](19-kubernetes-database-backend/) | Database & Backend on Kubernetes | Compose → Kubernetes strategy and object mapping; PostgreSQL as a StatefulSet with a PVC; ConfigMaps and Secrets; a migration Job; the backend as a Deployment behind a ClusterIP Service; service discovery; tested: data survives pod and StatefulSet deletion, database restart (~10 s of errors, recovers alone), backend pod killed (120/120 requests OK) |

**Syllabus map — Database & Backend Migration to Kubernetes**

| Topic | Where it's taught |
|---|---|
| Migration Strategy: From Docker Compose to Kubernetes | [19](19-kubernetes-database-backend/) §1 |
| Architecture Planning for the Three-Tier App on Kubernetes | [19](19-kubernetes-database-backend/) §2 |
| Using Your Docker Images in Kubernetes | [19](19-kubernetes-database-backend/) §4 (images built in [17](17-docker-fundamentals/) §11) |
| Deploying PostgreSQL Database on Kubernetes | [19](19-kubernetes-database-backend/) §8 |
| Persistent Volumes (PV) and Persistent Volume Claims (PVC) | [19](19-kubernetes-database-backend/) §5 |
| StatefulSets for Stateful Applications | [19](19-kubernetes-database-backend/) §6 |
| Database Configuration with ConfigMaps and Secrets | [19](19-kubernetes-database-backend/) §7 |
| Migrating the Backend from Docker to Kubernetes | [19](19-kubernetes-database-backend/) §10.1 |
| Creating Backend Deployment YAML | [19](19-kubernetes-database-backend/) §10.2-10.3 |
| Backend Service Configuration (ClusterIP) | [19](19-kubernetes-database-backend/) §11 |
| Connecting Backend to Database using Service Discovery | [19](19-kubernetes-database-backend/) §12 |
| Environment Variable Management for the Backend | [19](19-kubernetes-database-backend/) §13 |
| Database Migration and Initialization Strategies | [19](19-kubernetes-database-backend/) §9 |
| Testing Backend Connectivity and Database Operations | [19](19-kubernetes-database-backend/) §14 |

### Frontend Migration, Ingress, Gateway API & Production-Ready Kubernetes

| # | Lesson | What it covers |
|---|---|---|
| [20](20-kubernetes-frontend-ingress/) | Frontend, Ingress, Gateway API & production-ready Kubernetes | The frontend as a Deployment + Service; Ingress theory; ingress-nginx (retired project, last release) and k3s's Traefik serving the same Ingress; LoadBalancer Services and k3s servicelb; Gateway API with NGINX Gateway Fabric (matching the cluster's CRD version); probes, requests/limits, QoS; Loki + Alloy logs; kube-prometheus-stack, ServiceMonitors, a dashboard as a ConfigMap; HPA; CI/CD and blue/green + canary on Kubernetes |

**Syllabus map — Frontend Migration, Ingress, Gateway API & Production-Ready Kubernetes**

| Topic | Where it's taught |
|---|---|
| Migrating the App's Frontend from Docker to Kubernetes | [20](20-kubernetes-frontend-ingress/) §3.1-3.2 |
| Creating Frontend Deployment YAML for the App | [20](20-kubernetes-frontend-ingress/) §3.3 |
| Frontend Service Configuration | [20](20-kubernetes-frontend-ingress/) §4 |
| Introduction to Kubernetes Ingress | [20](20-kubernetes-frontend-ingress/) §5 |
| Installing and Configuring Ingress Controller (Nginx Ingress) | [20](20-kubernetes-frontend-ingress/) §6 |
| Setting Up Ingress Rules for the Application Routing | [20](20-kubernetes-frontend-ingress/) §7 |
| *Extra:* Gateway API | [20](20-kubernetes-frontend-ingress/) §9 |
| Exposing the Three-Tier Application through LoadBalancer | [20](20-kubernetes-frontend-ingress/) §8 |
| End-to-End Testing of the Complete Application on Kubernetes | [20](20-kubernetes-frontend-ingress/) §15 |
| Comparing: Docker Compose Deployment vs Kubernetes Deployment | [20](20-kubernetes-frontend-ingress/) §16 |
| Implementing Horizontal Pod Autoscaler (HPA) for the App | [20](20-kubernetes-frontend-ingress/) §14 |
| Resource Requests and Limits Best Practices | [20](20-kubernetes-frontend-ingress/) §11 |
| Liveness and Readiness Probes Configuration for the App's Components | [20](20-kubernetes-frontend-ingress/) §10 |
| Integrating Kubernetes Logs with Loki and Grafana | [20](20-kubernetes-frontend-ingress/) §12 |
| Monitoring the Kubernetes Deployment with Prometheus and Grafana | [20](20-kubernetes-frontend-ingress/) §13 |
| Migrating CI/CD Pipeline from Docker to Kubernetes Deployments | [20](20-kubernetes-frontend-ingress/) §17 |
| Blue/Green and Canary Deployment Strategies in Kubernetes | [20](20-kubernetes-frontend-ingress/) §18 |

### Zabbix Monitoring System

| # | Lesson | What it covers |
|---|---|---|
| [21](21-zabbix-monitoring/) | Zabbix server, proxy, agents & zabbix_sender | Zabbix architecture (server, database, frontend, proxy, agent) and active vs passive checks; Zabbix 8.0 LTS server with PostgreSQL and Nginx from packages; two active proxies as two sites (SQLite on the VM; Docker Desktop on a Windows laptop behind NAT, PSK-encrypted); agent 2 on Linux and Windows, each through its site's proxy; trapper items, Zabbix 8's `{$TRAPPER.ALLOWED_HOSTS}`, and `zabbix_sender` from both, by hand, from an input list (`-i`), and on a schedule; a dashboard; clean-up steps |

**Syllabus map — Zabbix Monitoring System**

| Topic | Where it's taught |
|---|---|
| Installing Zabbix Server, browse with web console | [21](21-zabbix-monitoring/) §3-4 |
| Installing Zabbix proxy and connect to Zabbix server | [21](21-zabbix-monitoring/) §5 |
| Installing & configuring Zabbix agent in Linux & Windows, get the data in dashboard with proxy | [21](21-zabbix-monitoring/) §6, §7, §9 |
| Configure and get / receive data from Windows & Linux with Zabbix sender with custom metrics | [21](21-zabbix-monitoring/) §8 |
| *Extra:* cleaning up a Zabbix install | [21](21-zabbix-monitoring/) §10 |

### Jenkins CI/CD

| # | Lesson | What it covers |
|---|---|---|
| [22](22-jenkins-cicd/) | Jenkins on Linux and Windows, three pipelines | Jenkins LTS from packages (Java 21) behind Traefik with Let's Encrypt, and in Docker Desktop on Windows; declarative Jenkinsfiles from Git; credentials; a pipeline that collects server info over SSH; a pipeline that builds the three-tier app with rootless Podman, imports the images into k3s and deploys everything with a namespace-only account (zero-downtime re-deploy measured); a Windows agent over WebSocket and a pipeline running Bash and PowerShell in parallel; full clean-up steps |

**Syllabus map — Jenkins CI/CD**

| Topic | Where it's taught |
|---|---|
| Installing Jenkins server in Linux & Windows, browse with web console | [22](22-jenkins-cicd/) §3, §4 |
| Create basic pipeline to get information from production servers | [22](22-jenkins-cicd/) §5, §6 |
| Create pipeline from Git and deploy 3-tier application in a production server | [22](22-jenkins-cicd/) §7 |
| Create pipeline to execute scripts in Windows / Linux | [22](22-jenkins-cicd/) §8 |
| Create pipeline to deploy AWS resources with Terraform | replaced, as decided for this batch: §7 builds and deploys to Kubernetes instead (Terraform itself is lessons 01-16) |

### CI/CD with GitOps

| # | Lesson | What it covers |
|---|---|---|
| [23](23-argocd-gitops/) | Argo CD, Argo Rollouts, server monitoring | CI vs continuous delivery vs deployment; push vs pull (GitOps); where Terraform fits next to Argo CD; Argo CD v3.6 on k3s behind Traefik; GitHub Actions that builds to GHCR and commits the new tag (no secrets); the app of apps; sync waves and a migration hook; auto-sync, prune and self-heal (drift undone in 1 s); rollback with `git revert`; kube-prometheus-stack and Argo Rollouts installed by Argo CD from Helm charts; the backend as a canary checked by a Prometheus analysis, with promote, abort and retry; screenshots; clean-up steps |

**Syllabus map — CI/CD pipelines (GitOps)**

| Topic | Where it's taught |
|---|---|
| Overview of CI/CD Pipelines | [23](23-argocd-gitops/) §1, §5, §7.3 |
| Updating Pipeline Configurations | [23](23-argocd-gitops/) §7 |
| Introduction to Kubernetes Deployment with Terraform | [23](23-argocd-gitops/) §2 (where Terraform fits); in-cluster deployment is done with Argo CD instead, as decided for this batch (§4, §6) |
| Basic Server Monitoring Setup | [23](23-argocd-gitops/) §9 |
| *Extra:* progressive delivery with Argo Rollouts | [23](23-argocd-gitops/) §10 |

### Monitoring with Amazon CloudWatch

| # | Lesson | What it covers |
|---|---|---|
| [24](24-cloudwatch-monitoring/) | CloudWatch for servers, EKS and CI/CD | CloudWatch concepts; an EC2 server with the CloudWatch agent (memory, disk, Nginx logs, a metric filter); EKS 1.36 with the CloudWatch Observability add-on (Container Insights, control-plane logs, Application Signals); SNS e-mail alerts; static, log-based, Metrics Insights, composite and anomaly-detection alarms, all forced into ALARM and back; DevOps Guru's end of support and its replacements; CI/CD metrics from GitHub Actions; console screenshots; everything in Terraform in Mumbai, run and deleted for ~$0.25 |

**Syllabus map — Monitoring with CloudWatch**

| Topic | Where it's taught |
|---|---|
| AWS CloudWatch setup and integration | [24](24-cloudwatch-monitoring/) §1, §3 |
| Monitoring Kubernetes clusters | [24](24-cloudwatch-monitoring/) §4 |
| Alerts and notifications configuration | [24](24-cloudwatch-monitoring/) §5 |
| AWS DevOps Guru (built-in AIOps tool) | [24](24-cloudwatch-monitoring/) §6.1 — closed to new customers since 2026-10-29; concepts, the end-of-support notice and AWS's replacements |
| AI-based alerting with CloudWatch Anomaly Detection | [24](24-cloudwatch-monitoring/) §6.2 |
| Best practices for CI/CD monitoring | [24](24-cloudwatch-monitoring/) §7 |

## Repo layout

```sh
three-tier-terraform/
├── frontend/, backend/, database/    # the same Weather Board app as three-tier-deployment
│                                      (+ a Dockerfile in frontend/ and backend/, lesson 17)
├── modules/                          # shared source-of-truth library (vpc, security-group,
│                                      ec2, rds, secrets, iam, alb, alb-path-routing, asg)
├── scripts/cleanup-everything.sh     # delete every course resource in the AWS account
├── scripts/probe.sh                  # "users": request traffic + what answered (lessons 13-16)
├── scripts/cpu-load.sh               # CPU load on an Auto Scaling group via SSM (lesson 13)
├── .github/workflows/                # lesson 15 (asg-deploy.yml), 16 (blue-green-deploy.yml),
│                                      18 (docker-deploy.yml) — manual trigger;
│                                      23 (gitops-build.yml) — on push to frontend/, backend/
├── 01-terraform-fundamentals/ .. 24-cloudwatch-monitoring/   (19-20: Kubernetes manifests + Helm values; 21: Zabbix on a VM; 22: Jenkinsfiles; 23: Argo CD Applications; 24: Terraform again, CloudWatch + EKS)
│   └── modules/                      each lesson's own COPY of whichever modules it needs —
│                                      cd in, terraform init, and it works with nothing
│                                      outside that folder
```

Every lesson folder is self-contained on purpose: its own `main.tf`,
`variables.tf`, `outputs.tf`, `terraform.tfvars.example`, and (from lesson
04 on) `backend.hcl.example`. Module copies are point-in-time snapshots
from `modules/`, not symlinks — a student in lesson 06 shouldn't need to
understand the whole library to run one lesson.

## Every command in every lesson's README was actually run

Same standard as `three-tier-deployment`: every `terraform plan`/`apply`/
`destroy` output shown is real, captured against AWS profile `ostad` in
`ap-southeast-1`, cross-checked with raw `aws` CLI calls (not just trusted
from Terraform's own exit code), and torn down afterward.

**Common pitfall** boxes in the lessons show mistakes that are easy to
make with this kind of code — each with the exact error you'll see, why it
happens, and how the lesson's code avoids it. The code you're running
already avoids every one of them; the error messages are real, captured
live, so you can recognise them when you meet them in your own projects.
