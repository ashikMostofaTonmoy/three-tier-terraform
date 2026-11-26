# 19 — Database & Backend Migration to Kubernetes

> [Lesson 18](../18-docker-compose/) ran the whole app with Docker Compose
> on one host. This lesson moves its two lower tiers, **PostgreSQL** and
> the **backend API**, to Kubernetes: a StatefulSet with a persistent
> volume, a Deployment with two replicas, ConfigMaps and Secrets for
> configuration, and Services so they find each other by name. The
> frontend is not migrated here.

> **Verification status:** everything below was run on a real k3s cluster
> (v1.36.2, one node), including a rebuild from an empty namespace. All
> times are UTC. Not run: the **private** registry variant (§4.3; this
> lesson's image is public), and the Compose end of the data move (§9.4:
> the same dump and load was tested between two databases in the pod).

**Contents**

| Part | Sections |
|---|---|
| Plan | [1 Migration strategy](#1-migration-strategy-from-docker-compose-to-kubernetes) · [2 Architecture](#2-architecture-planning) · [3 The cluster](#3-the-cluster-and-your-kubectl-context) |
| Image | [4 Docker images in Kubernetes](#4-using-your-docker-images-in-kubernetes) |
| Database | [5 PV & PVC](#5-persistent-volumes-pv-and-persistent-volume-claims-pvc) · [6 StatefulSets](#6-statefulsets-for-stateful-applications) · [7 ConfigMaps & Secrets](#7-database-configuration-with-configmaps-and-secrets) · [8 Deploy PostgreSQL](#8-deploying-postgresql) · [9 Migrations](#9-database-migration-and-initialization-strategies) |
| Backend | [10 Compose → Deployment](#10-migrating-the-backend-from-docker-to-kubernetes) · [11 ClusterIP Service](#11-backend-service-clusterip) · [12 Service discovery](#12-connecting-the-backend-to-the-database-service-discovery) · [13 Environment variables](#13-environment-variable-management) |
| Prove it | [14 Testing](#14-testing-connectivity-and-database-operations) · [15 Clean up](#15-clean-up) · [If it breaks](#if-it-breaks) |

```text
19-kubernetes-database-backend/k8s/
├── namespace.yaml                  the "weather" namespace
├── kustomization.yaml              applies everything below; sets namespace + image
├── postgres/
│   ├── configmap.yaml              database name and user
│   ├── secret.example.yaml         what the Secret looks like (never applied)
│   ├── service.yaml                headless Service
│   ├── statefulset.yaml            PostgreSQL + its volume claim
│   └── migrate-job.yaml            applies database/migrations/*.sql
└── backend/
    ├── configmap.yaml              backend settings
    ├── deployment.yaml             2 replicas, probes, init container
    └── service.yaml                ClusterIP Service
```

**In a hurry?** The whole deployment is [§3.2](#32-set-up-your-shell) (shell
setup), then [§8](#8-deploying-postgresql), [§9.2](#92-run-the-job) and
[§10.3](#103-deploy-it). Everything else explains it.

---

## 1. Migration strategy: from Docker Compose to Kubernetes

### 1.1 Why move at all?

Compose runs containers on **one host**. Lesson 18 measured what that
costs: ~8 seconds without answers on every deploy, and if the host dies,
everything is down. Kubernetes is an **orchestrator**: you declare what
should be running, and its controllers keep making reality match.

| | Docker Compose (lesson 18) | Kubernetes |
|---|---|---|
| Hosts | one | one or many, same YAML |
| A container crashes | restarted | restarted |
| A container is deleted, or its node dies | stays gone | replaced (on another node, if there is one) |
| Unhealthy container | reported only | restarted; removed from traffic until ready |
| Deploying a new version | stop old, start new | rolling update: start new, wait until ready, stop old |
| Load balancing across replicas | Nginx kept old DNS answers (lesson 18 §8.4) | built into every Service |
| Config and passwords | `.env` file on the host | ConfigMap and Secret objects |

### 1.2 What each Compose idea becomes

| `compose.yaml` | Kubernetes | Where |
|---|---|---|
| project (`name: weather`) | **Namespace** | `namespace.yaml` |
| stateless service (`backend`) | **Deployment** + **Service** | §10, §11 |
| stateful service (`db`) | **StatefulSet** + headless **Service** | §6, §8 |
| named volume (`db-data`) | **PersistentVolumeClaim** | §5 |
| one-shot service (`migrate`) | **Job** | §9 |
| `environment:` / `.env` | **ConfigMap** + **Secret** | §7, §13 |
| `depends_on: service_healthy` | **init container** + readiness probe | §10 |
| `healthcheck:` | **startup / readiness / liveness probes** | §10 |
| service name as DNS name | **Service** name as DNS name | §12 |
| `--scale backend=3` | `replicas: 3` | §10 |
| `build:` | nothing: Kubernetes **never builds**, it only pulls images | §4 |
| `networks:` (segmentation) | NetworkPolicy (by default every pod can reach every pod) | §2 |

The tool `kompose convert` can generate YAML from a Compose file. It's a
useful first draft, but it doesn't know that a database should be a
StatefulSet or that passwords belong in a Secret. We write it by hand.

### 1.3 The order to migrate in

Bottom tier first, proving each step before the next:

1. **Image**: push the backend image to a registry the cluster can reach.
2. **Configuration**: ConfigMaps and Secrets.
3. **Database**: storage, then PostgreSQL, then the schema.
4. **Backend**: it needs the database.
5. **Frontend and public access**: last, because it needs the backend.

Steps 1-4 are this lesson. With real data there is one more step between 3
and 4: copy the data (§9.4).

## 2. Architecture planning

```mermaid
flowchart TB
    you(("your laptop")) -.->|"kubectl port-forward<br/>(testing only)"| besvc
    subgraph ns["namespace: weather"]
        besvc["Service backend<br/>ClusterIP :3000"] --> be1["Pod backend-…"]
        besvc --> be2["Pod backend-…"]
        dep["Deployment backend<br/>replicas: 2"] -.manages.-> be1
        dep -.manages.-> be2
        be1 -->|"postgres:5432"| pgsvc["Service postgres<br/>headless"]
        be2 -->|"postgres:5432"| pgsvc
        pgsvc --> pg["Pod postgres-0"]
        sts["StatefulSet postgres<br/>replicas: 1"] -.manages.-> pg
        pg --- pvc["PVC data-postgres-0<br/>1 Gi"]
        job["Job db-migrate<br/>(runs once)"] -->|"psql"| pgsvc
        cm["ConfigMaps"] -.-> be1
        sec["Secret postgres-secret"] -.-> pg
    end
    pvc --- pv[("PersistentVolume<br/>a folder on the node")]
    be1 -->|"internet"| om["Open-Meteo API"]
```

| Decision | Choice | Why |
|---|---|---|
| Database controller | StatefulSet | stable name and its own storage (§6) |
| Database replicas | **1** | two Postgres pods on separate volumes would be two unrelated databases, not a replica pair |
| Backend controller | Deployment, 2 replicas | stateless: any pod can answer any request |
| Backend exposure | ClusterIP | internal only; nothing is open to the internet |
| Database exposure | headless Service | clients need the pod itself, not load balancing |
| Password | Secret created from the command line | never in Git |
| Schema | Job | runs to completion, visible success or failure |

> **Common pitfall: assuming a namespace is a firewall.** It isn't. By
> default any pod in any namespace can open a connection to
> `postgres.weather.svc.cluster.local:5432`, and only the password stops
> it. Compose's `internal: true` network (lesson 18 §5) has no automatic
> equivalent; in production add a **NetworkPolicy** that admits only
> backend pods.

## 3. The cluster, and your kubectl context

### 3.1 What we use

An existing **k3s** cluster, reached through the kubectl context
`k3s-dev`. [k3s](https://k3s.io) is a small, fully conformant Kubernetes,
so the YAML here works on any cluster. It ships with what we need:

| Included in k3s | Used for |
|---|---|
| `local-path` storage (default StorageClass) | the database volume (§5) |
| CoreDNS | service discovery (§12) |
| Traefik (Ingress controller) | not used in this lesson |

```console
$ kubectl --context k3s-dev get nodes
NAME          STATUS   ROLES           AGE    VERSION
lucky-heron   Ready    control-plane   131d   v1.36.2+k3s1

$ kubectl --context k3s-dev get storageclass
NAME                   PROVISIONER             RECLAIMPOLICY   VOLUMEBINDINGMODE      ALLOWVOLUMEEXPANSION
local-path (default)   rancher.io/local-path   Delete          WaitForFirstConsumer   false
```

### 3.2 Set up your shell

A **context** is a saved cluster + user + namespace. `kubectl` without
`--context` talks to whichever one is *current*, and that may not be the
one you think.

```bash
kubectl config get-contexts           # the * marks the current one

# Use these two shortcuts for the whole lesson. They name the cluster
# explicitly, so a command can never land on another cluster by accident.
KC="kubectl --context k3s-dev"
K="$KC -n weather"

$KC get nodes                         # must answer "Ready"
```

All commands run in **Bash** (Git Bash on Windows), from the repo root,
in the same terminal (a new terminal needs `KC=` and `K=` again).

> **Common pitfall: the right command on the wrong cluster.** With several
> clusters configured, a forgotten context switch means `kubectl delete`
> runs somewhere real. Pass `--context` (as above), or check
> `kubectl config current-context` before anything that changes state.

> **Sharing one cluster with the class?** Give each student a namespace:
> change `namespace: weather` in `k8s/kustomization.yaml` to, for example,
> `weather-alice`, create it with `$KC create namespace weather-alice`
> (instead of applying `namespace.yaml`), and set `K="$KC -n weather-alice"`.
> No other file mentions the namespace.

> **See it without the command line:** [Lens](https://k8slens.dev) or
> [k9s](https://k9scli.io) read the same contexts. In Lens: open cluster
> `k3s-dev` → choose namespace `weather` at the top → **Workloads**
> (Pods, Deployments, StatefulSets, Jobs), **Config** (ConfigMaps,
> Secrets), **Network** (Services), **Storage** (PVCs, PVs).

## 4. Using your Docker images in Kubernetes

### 4.1 Kubernetes pulls, it never builds

There's no `build:` in Kubernetes. Each **node** downloads images from a
**registry**, so the image on your laptop is invisible to the cluster
until you push it. We reuse
[`backend/Dockerfile`](../backend/Dockerfile) from
[lesson 17](../17-docker-fundamentals/) unchanged.

### 4.2 Push to Docker Hub

Create a Docker Hub account and access token as in
[lesson 17 §16](../17-docker-fundamentals/README.md#16-pushing-images-to-docker-hub), then:

```bash
DOCKER_USER=your-dockerhub-user
TAG=$(git rev-parse --short HEAD)
docker login -u $DOCKER_USER
docker build --platform linux/amd64 -t $DOCKER_USER/three-tier-backend:$TAG backend/
docker push $DOCKER_USER/three-tier-backend:$TAG
```

```console
2ae130e: digest: sha256:41875c6426f04c3796331fa8af648d466c826a54cfd92aef75f7b2a66b849a99 size: 1992
```

> **See it on Docker Hub:** hub.docker.com → **Repositories** →
> `three-tier-backend` → **Tags**. Pushing to a repository that doesn't
> exist creates it, normally as **public**.

Then point the manifests at your image in
[`k8s/kustomization.yaml`](k8s/kustomization.yaml):

```yaml
images:
  - name: three-tier-backend                  # the placeholder in deployment.yaml
    newName: tonmoyext/three-tier-backend     # ← your repository
    newTag: "2ae130e"                         # ← your tag
```

The values already there (`tonmoyext/three-tier-backend:2ae130e`) are a
working public image, so you can also skip the push and use it.

Use a Git SHA as the tag, not `latest`: with a fixed tag you know what is
running and can go back to it. The quotes matter, because an all-digit
tag would otherwise be read as a number.

### 4.3 If the repository is private

The node needs credentials. Store them in a special Secret and reference
it from the pod:

```bash
$K create secret docker-registry regcred \
  --docker-server=https://index.docker.io/v1/ \
  --docker-username=$DOCKER_USER --docker-password=YOUR_READ_ONLY_TOKEN
```

Then uncomment `imagePullSecrets` in `backend/deployment.yaml`. For AWS
**ECR**, the server is your registry, the user is `AWS`, and the password
is `aws ecr get-login-password`. That password **expires after 12
hours**, so it must be refreshed automatically outside of a lab.

## 5. Persistent Volumes (PV) and Persistent Volume Claims (PVC)

A container's filesystem disappears with the container. A database must
outlive its pod, so its data goes on a volume. Kubernetes splits that
into three objects:

| Object | What it is | Who creates it |
|---|---|---|
| **PersistentVolume (PV)** | a real piece of storage: a disk, a network share, a folder on a node | the provisioner, automatically (or an administrator) |
| **PersistentVolumeClaim (PVC)** | a *request*: "1 Gi, read-write by one node" | you, in YAML |
| **StorageClass** | *how* to create PVs on demand | the cluster (k3s: `local-path`) |

```mermaid
flowchart LR
    pod["Pod postgres-0<br/>mounts /var/lib/postgresql"] --> pvc["PVC data-postgres-0<br/>1Gi, RWO"]
    pvc -->|"asks"| sc["StorageClass<br/>local-path"]
    sc -->|"creates"| pv[("PV pvc-…")]
    pvc ===|"Bound"| pv
    pv --> disk["/var/lib/rancher/k3s/storage/pvc-…<br/>on the node"]
```

The pod never names a disk. It names a claim, so the same YAML works on
k3s (a folder), AWS EKS (an EBS volume) or any other cluster.

| Setting | Our value | Meaning |
|---|---|---|
| `accessModes` | `ReadWriteOnce` (RWO) | mounted read-write by **one node** at a time |
| `storageClassName` | `local-path` | omit it to use the cluster's default |
| `volumeBindingMode` | `WaitForFirstConsumer` | the PV is created only once a pod needs it, on that pod's node; a PVC with no pod stays `Pending`, which is normal |
| `reclaimPolicy` | **`Delete`** | deleting the **PVC** deletes the data |

```console
$ $K get pvc
NAME              STATUS   VOLUME                                     CAPACITY   ACCESS MODES   STORAGECLASS
data-postgres-0   Bound    pvc-754e18f0-fc44-4517-9934-efc9f49bcf40   1Gi        RWO            local-path
```

| Action | Data |
|---|---|
| pod deleted or crashes | kept |
| StatefulSet deleted | kept (measured in §8.3) |
| PVC deleted | **gone** (`reclaimPolicy: Delete`) |
| namespace deleted | **gone** (it deletes the PVC) |
| the node's disk dies | **gone**: `local-path` is a folder on that node |

> **Common pitfall: `local-path` in production.** The data exists on one
> node's disk and the pod can only run on that node. It also doesn't
> enforce the `1Gi`: that is a request, not a limit. Use network storage
> (for example EBS on EKS) and take backups.

## 6. StatefulSets for stateful applications

### 6.1 Deployment vs StatefulSet

| | Deployment | StatefulSet |
|---|---|---|
| Pod names | random: `backend-78d4578996-qb4dh` | fixed: `postgres-0`, `postgres-1`, … |
| After deletion | a new pod with a **new** name | a new pod with the **same** name |
| Storage | all pods share the same volumes, if any | **each pod gets its own PVC**, and gets the same one back |
| Start / stop order | any | in order: 0, 1, 2; stopped in reverse |
| DNS | one name for all pods | each pod also has its own name |
| Use for | stateless apps: our backend | databases, queues |

### 6.2 What ours says

[`k8s/postgres/statefulset.yaml`](k8s/postgres/statefulset.yaml), shortened:

```yaml
apiVersion: apps/v1
kind: StatefulSet
metadata:
  name: postgres
spec:
  serviceName: postgres          # the headless Service that names the pods
  replicas: 1
  selector:
    matchLabels: { app: postgres }
  template:
    metadata:
      labels: { app: postgres }
    spec:
      containers:
        - name: postgres
          image: postgres:18-alpine
          envFrom:
            - configMapRef: { name: postgres-config }
          env:
            - name: POSTGRES_PASSWORD
              valueFrom:
                secretKeyRef: { name: postgres-secret, key: POSTGRES_PASSWORD }
          volumeMounts:
            - name: data
              mountPath: /var/lib/postgresql   # Postgres 18: the PARENT folder (lesson 18 §3.2)
          readinessProbe:
            exec:
              command: ["sh", "-c", "pg_isready -U \"$POSTGRES_USER\" -d \"$POSTGRES_DB\""]
  volumeClaimTemplates:          # → one PVC per pod: data-postgres-0
    - metadata: { name: data }
      spec:
        accessModes: ["ReadWriteOnce"]
        storageClassName: local-path
        resources: { requests: { storage: 1Gi } }
```

`volumeClaimTemplates` is the key part: a Deployment has no equivalent.
The PVC's name is `<template>-<pod>`: `data-postgres-0`.

> **Common pitfall: `replicas: 2` to make the database highly available.**
> You'd get `postgres-1` with its **own empty volume**: a second, separate
> database. Replication has to be set up in Postgres itself; use an
> operator (CloudNativePG) or a managed database (RDS).

### 6.3 The headless Service

A normal Service has a virtual IP and load-balances. With
`clusterIP: None` it has neither: DNS answers with the pod's own IP.

```yaml
spec:
  clusterIP: None      # headless
  selector: { app: postgres }
```

It also gives each pod a stable DNS name: `postgres-0.postgres`.

## 7. Database configuration with ConfigMaps and Secrets

### 7.1 Two kinds of configuration

| | ConfigMap | Secret |
|---|---|---|
| For | non-sensitive settings | passwords, tokens, keys |
| In Git? | yes | **no** |
| Ours | `postgres-config`, `backend-config`, `db-migrations` | `postgres-secret` |

```yaml
# postgres/configmap.yaml
data:
  POSTGRES_DB: weather
  POSTGRES_USER: app
```

### 7.2 Create the Secret from the command line

```bash
$K create secret generic postgres-secret \
  --from-literal=POSTGRES_PASSWORD="$(openssl rand -hex 16)"
```

The password is generated and stored in one step: you never see it and it
never touches a file. Hex means letters and digits only, so it is safe
inside a URL (§13).

```console
$ $K describe secret postgres-secret
...
Data
====
POSTGRES_PASSWORD:  32 bytes        ← shows the size, not the value
```

> **Common pitfall: "Secrets are encrypted".** A Secret's value is
> **base64**, which is encoding, not encryption. Anyone allowed to read
> Secrets in the namespace can decode it with `base64 -d`. Protect them
> with access rules (RBAC), keep them out of Git, and in production
> sync them from a secrets manager.

### 7.3 Ways into a container

| Method | What it does | Ours |
|---|---|---|
| `envFrom: configMapRef` | every key becomes an environment variable | `postgres-config`, `backend-config` |
| `env: valueFrom: secretKeyRef` | one key becomes one variable | `POSTGRES_PASSWORD` |
| `volumes: configMap` | every key becomes a **file** | the SQL files in the migration Job |

> **Common pitfall: changing the Secret does not change the database
> password.** Postgres reads `POSTGRES_PASSWORD` only when it initializes
> an **empty** volume. Change the Secret later and the backend sends a
> password the database doesn't know. Change it in Postgres too:
> `ALTER USER app PASSWORD '…'`.

## 8. Deploying PostgreSQL

### 8.1 Namespace, Secret, migrations ConfigMap

```bash
$KC apply -f 19-kubernetes-database-backend/k8s/namespace.yaml

$K create secret generic postgres-secret \
  --from-literal=POSTGRES_PASSWORD="$(openssl rand -hex 16)"

# the SQL files become a ConfigMap (one key per file), used in §9
$K create configmap db-migrations --from-file=database/migrations
```

### 8.2 The database

```bash
cd 19-kubernetes-database-backend/k8s/postgres
$K apply -f configmap.yaml -f service.yaml -f statefulset.yaml
$K rollout status statefulset/postgres --timeout=180s
cd -
```

```console
configmap/postgres-config created
service/postgres created
statefulset.apps/postgres created
Waiting for 1 pods to be ready...
partitioned roll out complete: 1 new pods have been updated...

$ $K get pods,pvc,svc
NAME             READY   STATUS    RESTARTS   AGE
pod/postgres-0   1/1     Running   0          28s

NAME                                    STATUS   VOLUME                                     CAPACITY   ACCESS MODES   STORAGECLASS
persistentvolumeclaim/data-postgres-0   Bound    pvc-1cf87cd6-a96b-4062-b239-1345105cb951   1Gi        RWO            local-path

NAME               TYPE        CLUSTER-IP   EXTERNAL-IP   PORT(S)    AGE
service/postgres   ClusterIP   None         <none>        5432/TCP   30s      ← None = headless
```

> **Common pitfall: the Secret must exist first.** Apply the StatefulSet
> without it and the pod can't start:
>
> ```console
> postgres-0   0/1   CreateContainerConfigError
>   Warning  Failed   Error: secret "postgres-secret" not found
> ```
>
> Create the Secret: Kubernetes retries by itself, nothing to restart.

### 8.3 Prove the data survives

**Delete the pod.** (Run §9.2 first, so that the table exists.)

```console
$ $K exec postgres-0 -- psql -U app -d weather -c "INSERT INTO search_history (city, latitude, longitude, temperature) VALUES ('Dhaka', 23.81, 90.41, 31.2);"
INSERT 0 1
$ $K get pod postgres-0 -o jsonpath='{.metadata.uid}{"\n"}'
6b072f03-9ad8-493f-9b60-f229d54be2a1
$ $K delete pod postgres-0
$ $K wait --for=condition=ready pod/postgres-0 --timeout=120s
$ $K get pod postgres-0 -o jsonpath='{.metadata.uid}{"\n"}'
d2a2515d-25dc-4a8a-8b56-0e94056c3c73          ← a different pod, with the same name
$ $K exec postgres-0 -- psql -U app -d weather -tc "SELECT city, temperature FROM search_history;"
 Dhaka |       31.20                          ← and the same data
```

**Delete the whole StatefulSet:**

```console
$ $K delete statefulset postgres
statefulset.apps "postgres" deleted
$ $K get pvc --no-headers | awk '{print $1,$2}'
data-postgres-0 Bound                         ← the claim stays
$ $K apply -k 19-kubernetes-database-backend/k8s
$ $K exec postgres-0 -- psql -U app -d weather -tc "SELECT count(*) FROM search_history"
     2                                        ← both rows still there
```

## 9. Database migration and initialization strategies

### 9.1 The options

| Strategy | How | Drawback |
|---|---|---|
| `/docker-entrypoint-initdb.d` | the Postgres image runs SQL on first start | only on an **empty** volume; later files never run |
| Init container in the backend | each backend pod migrates before starting | several replicas migrate **at the same time** |
| The app migrates at start-up | code runs the SQL | same race; the app needs schema-changing rights |
| **Job** (ours) | one pod runs once, to completion | you must run it at the right moment in each deploy |
| Helm hook / migration tool | a Job started by the deploy tool; tools like Flyway also record what ran | more to learn; the right choice for many migrations |

[`k8s/postgres/migrate-job.yaml`](k8s/postgres/migrate-job.yaml) is
lesson 18's `migrate` service: wait for Postgres, run every
`/migrations/*.sql`, stop at the first error.

### 9.2 Run the Job

```bash
$K apply -f 19-kubernetes-database-backend/k8s/postgres/migrate-job.yaml
$K wait --for=condition=complete job/db-migrate --timeout=120s
$K logs job/db-migrate
```

```console
postgres:5432 - accepting connections
applying /migrations/001_create_search_history.sql
migrations done
```

The pod stays as `Completed`, so you can read its log. One hour later
Kubernetes deletes the Job (`ttlSecondsAfterFinished: 3600`).

### 9.3 Run it again, after adding a migration

```bash
# refresh the ConfigMap from the files, then replace the Job
$K create configmap db-migrations --from-file=database/migrations --dry-run=client -o yaml | $K apply -f -
$K delete job db-migrate --ignore-not-found
$K apply -f 19-kubernetes-database-backend/k8s/postgres/migrate-job.yaml
```

Running the same files twice is harmless because they use
`IF NOT EXISTS`:

```console
NOTICE:  relation "search_history" already exists, skipping
NOTICE:  relation "search_history_queried_at_idx" already exists, skipping
migrations done
```

> **Common pitfall: applying a Job twice does nothing, and changing one
> fails.** A finished Job is not re-run by `apply`
> (`job.batch/db-migrate unchanged`). And its pod template can't be
> edited:
>
> ```console
> The Job "db-migrate" is invalid: spec.template: Invalid value: ...: field is immutable
> ```
>
> Delete the Job, then apply it. That's also why the Job is not listed in
> `kustomization.yaml`.

### 9.4 Moving existing data

Our new database starts empty. To bring lesson 18's data along, dump it
from Compose and load it into the pod, with the backend stopped so that
nothing is written meanwhile. It replaces the Job: load it into a
database where the table doesn't exist yet.

```bash
# from 18-docker-compose/, with the Compose stack running
docker compose exec -T db pg_dump -U app -d weather --no-owner > /tmp/weather.sql
# into Kubernetes
$K exec -i postgres-0 -- psql -U app -d weather < /tmp/weather.sql
```

## 10. Migrating the backend from Docker to Kubernetes

### 10.1 From Compose service to Deployment

| Lesson 18 `compose.yaml` | [`k8s/backend/deployment.yaml`](k8s/backend/deployment.yaml) |
|---|---|
| `image: …/backend:${IMAGE_TAG}` | `image: three-tier-backend`, replaced by Kustomize (§4.2) |
| `restart: unless-stopped` | automatic for every Deployment |
| `environment:` | `envFrom` + `env` (§13) |
| `depends_on: migrate` | init container `wait-for-db` |
| `HEALTHCHECK` in the image | probes. **Kubernetes ignores the Dockerfile's `HEALTHCHECK`** |
| `--scale backend=2` | `replicas: 2` |

### 10.2 The important parts

```yaml
spec:
  replicas: 2
  strategy:
    type: RollingUpdate
    rollingUpdate:
      maxUnavailable: 0     # never fewer than 2 ready pods during an update
      maxSurge: 1           # start 1 extra pod first
  template:
    spec:
      initContainers:
        - name: wait-for-db
          image: postgres:18-alpine
          command: ["sh", "-c", "until pg_isready -h postgres -p 5432; do echo waiting for postgres; sleep 2; done"]
      containers:
        - name: backend
          image: three-tier-backend
          startupProbe:   { httpGet: { path: /health, port: http }, periodSeconds: 2, failureThreshold: 15 }
          readinessProbe: { httpGet: { path: /health, port: http }, periodSeconds: 5 }
          livenessProbe:  { httpGet: { path: /health, port: http }, periodSeconds: 10, failureThreshold: 3 }
          resources:
            requests: { cpu: 50m, memory: 64Mi }    # reserved; used to choose a node
            limits:   { memory: 256Mi }             # above this, the container is killed
          securityContext:
            runAsNonRoot: true
            runAsUser: 1000
            allowPrivilegeEscalation: false
```

**Init container**: runs to completion *before* the app container starts.
It waits for Postgres to answer; it does not check that the migration ran.

**Three probes, three questions:**

| Probe | Question | If it fails |
|---|---|---|
| startup | has it finished starting? | the other two wait; after 30 s, restart |
| readiness | can it take traffic **now**? | removed from the Service; not restarted |
| liveness | is it stuck? | restarted |

> **Common pitfall: checking the database in the liveness probe.** If
> `/health` failed whenever Postgres was down, Kubernetes would restart
> every backend pod during a database outage, which fixes nothing. Ours
> checks only the process itself (measured in §14.5: no restarts).

> **Common pitfall: `runAsNonRoot` and a named user.** The Dockerfile says
> `USER node`, a name, and Kubernetes can only check a **number**. With
> `runAsNonRoot: true` alone, the pods never start:
>
> ```console
> backend-795c78865b-jrqjh   0/1   CreateContainerConfigError
> Error: container has runAsNonRoot and image has non-numeric user (node), cannot verify user is non-root
> ```
>
> `runAsUser: 1000` (the UID of `node`) solves it.

### 10.3 Deploy it

```bash
$K apply -k 19-kubernetes-database-backend/k8s
$K rollout status deployment/backend --timeout=180s
$K get pods
```

`-k` (**Kustomize**, built into kubectl) reads `kustomization.yaml`:
applies every file listed there, sets the namespace, and fills in the
image. See the result without applying it: `kubectl kustomize
19-kubernetes-database-backend/k8s`.

```console
deployment "backend" successfully rolled out

NAME                       READY   STATUS      RESTARTS   AGE
backend-78d4578996-6d2fc   1/1     Running     0          55s
backend-78d4578996-rg5mr   1/1     Running     0          55s
db-migrate-2vg7b           0/1     Completed   0          10s
postgres-0                 1/1     Running     0          54s

$ $K logs deployment/backend -c wait-for-db --tail=1
postgres:5432 - accepting connections
$ $K logs deployment/backend -c backend --tail=2
{"level":30,"time":"2026-11-22T13:53:14.172Z",...,"port":"3000","msg":"backend listening"}
{"level":30,"time":"2026-11-22T13:53:14.177Z",...,"port":9200,"msg":"metrics server listening"}
```

## 11. Backend Service (ClusterIP)

Pod IPs change every time a pod is replaced. A **Service** is a stable
name and IP in front of whichever pods currently match its label.

```yaml
# k8s/backend/service.yaml
spec:
  type: ClusterIP
  selector: { app: backend }     # every pod with this label
  ports:
    - { name: http, port: 3000, targetPort: http }
    - { name: metrics, port: 9200, targetPort: metrics }
```

| Service type | Reachable from |
|---|---|
| **ClusterIP** (default, ours) | inside the cluster only |
| NodePort | a port on every node |
| LoadBalancer | the internet, through a cloud load balancer |
| headless (`clusterIP: None`) | inside the cluster, straight to the pods (§6.3) |

Only **ready** pods receive traffic. Kubernetes keeps the list in an
EndpointSlice:

```console
$ $K get svc backend
NAME      TYPE        CLUSTER-IP      EXTERNAL-IP   PORT(S)
backend   ClusterIP   10.43.227.150   <none>        3000/TCP,9200/TCP

$ $K get endpointslices -l kubernetes.io/service-name=backend \
    -o jsonpath='{range .items[0].endpoints[*]}{.addresses[0]} ready={.conditions.ready}{"\n"}{end}'
10.42.0.221 ready=true
10.42.0.222 ready=true
```

## 12. Connecting the backend to the database: service discovery

CoreDNS gives every Service a name:

```text
postgres                                   same namespace: the short name is enough
postgres.weather                           from another namespace
postgres.weather.svc.cluster.local         the full name
postgres-0.postgres.weather.svc.cluster.local   one specific StatefulSet pod
```

The short name works because every pod's `/etc/resolv.conf` lists its
namespace as a search domain:

```console
search weather.svc.cluster.local svc.cluster.local cluster.local
nameserver 10.43.0.10
options ndots:5
```

Ask from a throwaway pod (deleted when it exits):

```console
$ $K run dns --rm -i --restart=Never --image=alpine:3.22 --command -- \
    sh -c 'sleep 1; getent hosts backend; getent hosts postgres; getent hosts postgres-0.postgres'
10.43.227.150   backend.weather.svc.cluster.local              ← the Service's virtual IP
10.42.0.201     postgres.weather.svc.cluster.local             ← headless: the pod's own IP
10.42.0.201     postgres-0.postgres.weather.svc.cluster.local
```

(Your addresses will differ.) The backend needs just one setting:
`DB_HOST: postgres`.

> **Common pitfall: testing with Alpine's `nslookup`.** It ignored the
> search domains and answered `server can't find postgres-0.postgres:
> NXDOMAIN` for a name the app resolves fine. Use `getent hosts NAME`,
> which resolves the way applications do, or the full name.

## 13. Environment variable management

| Variable | Comes from |
|---|---|
| `PORT`, `LOG_LEVEL`, `METRICS_HOST`, `DB_HOST`, `DB_PORT`, `APP_VERSION` | ConfigMap `backend-config` |
| `POSTGRES_DB`, `POSTGRES_USER` | ConfigMap `postgres-config`, shared with the database, so they can't disagree |
| `POSTGRES_PASSWORD` | Secret `postgres-secret` |
| `DATABASE_URL` | built from the others in `deployment.yaml` |

```yaml
env:
  - name: POSTGRES_PASSWORD
    valueFrom:
      secretKeyRef: { name: postgres-secret, key: POSTGRES_PASSWORD }
  - name: DATABASE_URL
    value: postgresql://$(POSTGRES_USER):$(POSTGRES_PASSWORD)@$(DB_HOST):$(DB_PORT)/$(POSTGRES_DB)
```

`$(NAME)` with **round** brackets is filled in by Kubernetes when the
container starts (`${NAME}` is not). Inside the pod, password masked:

```console
$ $K exec deployment/backend -c backend -- sh -c \
    'env | grep -E "^(DATABASE_URL|DB_HOST|APP_VERSION)=" | sed -E "s#(://[^:]+:)[^@]+@#\1****@#"'
DATABASE_URL=postgresql://app:****@postgres:5432/weather
DB_HOST=postgres
APP_VERSION=2ae130e
```

When you deploy another image tag, update `APP_VERSION` in
`backend/configmap.yaml` too: it's what `/health` reports.

**Environment variables are read once, at container start:**

```console
$ $K patch configmap backend-config --type merge -p '{"data":{"LOG_LEVEL":"debug"}}'
configmap/backend-config patched
$ $K exec deployment/backend -c backend -- printenv LOG_LEVEL
info                                                    ← running pods keep the old value
$ $K rollout restart deployment/backend
$ $K rollout status deployment/backend --timeout=120s
deployment "backend" successfully rolled out
$ $K exec deployment/backend -c backend -- printenv LOG_LEVEL
debug
```

> **Common pitfall: "I changed the ConfigMap and nothing happened".**
> Run `rollout restart`. It's a rolling update, so the app stays up.

## 14. Testing connectivity and database operations

### 14.1 From your laptop: port-forward

A ClusterIP isn't reachable from outside, so kubectl opens a temporary
tunnel. Terminal 1 (leave it running, Ctrl-C to stop):

```bash
$K port-forward svc/backend 3300:3000
```

Terminal 2:

```console
$ curl -s localhost:3300/health
{"status":"ok","version":"2ae130e"}
$ curl -s "localhost:3300/api/v1/forecast?latitude=22.36&longitude=91.78&city=Chattogram" | head -c 60
{"latitude":22.390158,"longitude":91.77019,"generationtime_m
$ curl -s localhost:3300/api/v1/history
{"rows":[{"city":"Chattogram",...,"temperature":"25.00","queried_at":"2026-11-22T13:53:45.029Z"},{"city":"Dhaka",...,"temperature":"31.20",...}]}
```

| Request | Proves |
|---|---|
| `/health` | the Service reaches a backend pod |
| `/api/v1/forecast` | the pod reaches the internet, and **writes** a row |
| `/api/v1/history` | the backend **reads** from Postgres |

### 14.2 From inside the cluster

```bash
$K run curltest --rm -i --restart=Never --image=alpine:3.22 --command -- \
  sh -c 'sleep 1; wget -qO- http://backend:3000/health; echo; wget -qO- http://backend.weather.svc.cluster.local:3000/api/v1/history'
```

### 14.3 Directly in the database

```console
$ $K exec -it postgres-0 -- psql -U app -d weather
weather=# SELECT city, temperature, queried_at FROM search_history ORDER BY queried_at DESC;
weather=# \d search_history
weather=# \q
```

### 14.4 Load balancing across the two pods

40 requests from one pod, then each backend pod's own counter:

```bash
$K run lb --rm -i --restart=Never --image=alpine:3.22 --command -- \
  sh -c 'sleep 1; for i in $(seq 1 40); do wget -qO- http://backend:3000/api/v1/history >/dev/null; done; echo sent'
for p in $($K get pods -l app=backend -o name); do
  echo "$p: $($K exec $p -c backend -- wget -qO- 127.0.0.1:9200/metrics | grep '^http_requests_total{.*history' | awk '{print $2}')"
done
```

```console
pod/backend-78d4578996-cgfbh: 23
pod/backend-78d4578996-qb4dh: 19        ← 42 = these 40 + 2 from the tests above
```

No restart needed after scaling, unlike Nginx in lesson 18 §8.4.
`port-forward` is different: it stays on **one** pod, so it can't show
load balancing.

### 14.5 Break the database

Start a pod that calls `/api/v1/history` once a second, then delete
Postgres:

```bash
$K run probe --restart=Never --image=alpine:3.22 --command -- \
  sh -c 'for i in $(seq 1 60); do c=$(wget -qO- -T2 http://backend:3000/api/v1/history 2>&1 | head -c 30); echo "$(date -u +%T) $c"; sleep 1; done'
sleep 5; $K delete pod postgres-0
sleep 60; $K logs probe; $K get pods -l app=backend; $K delete pod probe
```

Measured, grouped:

```console
 7 ×  from 13:54:25   {"rows":[{"city":"Chattogram",...     ← working
10 ×  from 13:54:32   wget: server returned error           ← database gone
43 ×  from 13:54:42   {"rows":[{"city":"Chattogram",...     ← recovered by itself

backend-78d4578996-cgfbh   1/1   Running   0   2m20s        ← 0 restarts
backend-78d4578996-qb4dh   1/1   Running   0   2m17s
```

About **10 seconds** of errors, then full recovery: the StatefulSet
recreated `postgres-0`, DNS pointed at the new pod, and the backend's
connection pool reconnected. That gap is the price of a single database
pod.

### 14.6 Kill a backend pod

```bash
$K run probe2 --restart=Never --image=alpine:3.22 --command -- \
  sh -c 'for i in $(seq 1 120); do wget -qO- -T2 http://backend:3000/health >/dev/null 2>&1 && echo ok || echo FAIL; sleep 0.25; done'
sleep 4; $K delete $($K get pods -l app=backend -o name | head -1) --wait=false
$K get pods -l app=backend
sleep 35; $K logs probe2 | sort | uniq -c; $K delete pod probe2
```

```console
backend-78d4578996-4d2tw   0/1   Running   0   5s       ← the replacement, not ready yet
backend-78d4578996-qb4dh   1/1   Running   0   2m40s    ← answering meanwhile
    120 ok
```

**120 of 120 succeeded.** The other pod kept answering, and the
replacement received traffic only once it was ready.

### 14.7 Roll back

```bash
$K rollout history deployment/backend
$K rollout undo deployment/backend          # back to the previous revision
```

## 15. Clean up

```bash
$KC delete namespace weather      # everything in it, INCLUDING the database volume
$KC get pv | grep weather         # no output: the volume is gone too
```

This removes only the `weather` namespace; other namespaces on the
cluster are untouched. To stop the app but **keep the data**:

```bash
$K scale deployment/backend --replicas=0
$K scale statefulset/postgres --replicas=0      # start again: --replicas=1 / --replicas=2 for the backend
```

There are no AWS resources in this lesson. The image stays on Docker Hub
until you delete the repository (**Settings** → **Delete repository**).

## If it breaks

First look: `$K get pods`, then `$K describe pod NAME` (read **Events** at
the bottom), then `$K logs NAME` (`--previous` after a crash).

| Symptom | Cause | Fix |
|---|---|---|
| `CreateContainerConfigError`, `secret "postgres-secret" not found` | Secret not created | §7.2; recovers by itself |
| `CreateContainerConfigError`, `non-numeric user (node)` | `runAsNonRoot` without `runAsUser` | `runAsUser: 1000` (§10.2) |
| `ImagePullBackOff` | wrong image name or tag, or a private repository without credentials | check `images:` in `kustomization.yaml` (§4.2), §4.3 |
| `exec format error` | image built for ARM | `docker build --platform linux/amd64` |
| backend stuck in `Init:0/1` | Postgres not ready yet | `$K get pod postgres-0`; `$K logs deploy/backend -c wait-for-db` |
| PVC `Pending` | no pod uses it yet, or the StorageClass doesn't exist | `$K describe pvc data-postgres-0`; `$KC get storageclass` |
| `/health` works, `/history` returns 500, log says `relation "search_history" does not exist` | migration Job didn't run | §9.2 |
| backend log: `password authentication failed` | Secret changed after the volume was initialized | `ALTER USER` (§7.3) |
| `field is immutable` on the Job | Jobs can't be edited | delete, then apply (§9.3) |
| Job pod stuck in `ContainerCreating`, `configmap "db-migrations" not found` | ConfigMap not created | §8.1 |
| ConfigMap change has no effect | environment is read at start | `$K rollout restart deployment/backend` (§13) |
| Service answers nothing | selector doesn't match the pod labels, or no pod is ready | `$K get endpointslices -l kubernetes.io/service-name=backend` |
| `version difference between client … and server … exceeds the supported minor version skew` | kubectl older or newer than the cluster by more than one minor version | a warning only; everything here worked with client 1.33 and server 1.36. Update kubectl when you can |
| `error: no context exists with the name: "k3s-dev"` | kubeconfig not installed | get it from your instructor; `kubectl config get-contexts` |

## Next

[20 — Frontend, Ingress, Gateway API & Production-Ready Kubernetes](../20-kubernetes-frontend-ingress/):
the frontend joins the cluster, the app gets public entry points, and the
deployment gets probes, resource budgets, logs, metrics, autoscaling and CI/CD.
