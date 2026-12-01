# 20 — Frontend Migration, Ingress, Gateway API & Production-Ready Kubernetes

> [Lesson 19](../19-kubernetes-database-backend/) moved PostgreSQL and the
> backend to Kubernetes, but left them reachable only from **inside** the
> cluster. This lesson finishes the move: the **frontend** joins them, and
> the app gets public entry points, three different ways, so you can
> compare them: an **Ingress** served by ingress-nginx, the same Ingress
> served by k3s's built-in Traefik through a **LoadBalancer** Service, and
> the newer **Gateway API**. Then it makes the deployment production-ready:
> probes, resource requests and limits, logs in **Loki**, metrics in
> **Prometheus** and **Grafana**, autoscaling, CI/CD and deployment
> strategies.

> **Verification status:** every command and output was run on the same
> k3s cluster as lesson 19 (`k3s-dev`, k3s v1.36.2, one node, node IP
> `143.14.22.130`), and every URL was opened from the internet. All times
> are UTC. Not run: the GitHub Actions workflow itself (§17.3), which
> needs this lesson pushed to your fork and its secrets set; its deploy
> commands were run by hand with the same restricted credentials (§17.4).
> The clean-up (§19) was not run: everything was left running for class.

> **Prerequisite:** lesson 19 is deployed in namespace `weather`
> (Postgres, migration Job, backend). Check with `$K get pods` (§0): you
> should see `postgres-0` and two `backend-…` pods, all `Running`.

**Contents**

| Part | Sections |
|---|---|
| Plan | [1 Why](#1-why-this-lesson) · [2 Architecture](#2-architecture) |
| Frontend | [3 Migrating the frontend](#3-migrating-the-frontend-from-docker-to-kubernetes) · [4 Frontend Service](#4-frontend-service) |
| Getting traffic in | [5 Ingress, the idea](#5-introduction-to-kubernetes-ingress) · [6 Install ingress-nginx](#6-installing-and-configuring-an-ingress-controller-ingress-nginx) · [7 Ingress rules](#7-ingress-rules-for-the-app) · [8 LoadBalancer](#8-exposing-the-app-through-a-loadbalancer) · [9 Gateway API](#9-gateway-api-the-successor-to-ingress) |
| Production-ready | [10 Probes](#10-liveness-and-readiness-probes-for-every-component) · [11 Requests & limits](#11-resource-requests-and-limits-best-practices) · [12 Logs: Loki](#12-logs-with-loki-and-grafana-alloy) · [13 Metrics: Prometheus & Grafana](#13-monitoring-with-prometheus-and-grafana) · [14 Autoscaling (HPA)](#14-horizontal-pod-autoscaler-hpa) |
| Prove & compare | [15 End-to-end testing](#15-end-to-end-testing) · [16 Compose vs Kubernetes](#16-comparing-docker-compose-vs-kubernetes) |
| Delivery | [17 CI/CD to Kubernetes](#17-cicd-to-kubernetes) · [18 Blue/green and canary](#18-bluegreen-and-canary-deployments) · [19 Clean up](#19-clean-up) · [If it breaks](#if-it-breaks) |

```text
20-kubernetes-frontend-ingress/
├── helm/                            values for the cluster add-ons (one install command in each file's header)
│   ├── ingress-nginx-values.yaml          §6
│   ├── nginx-gateway-fabric-values.yaml   §9
│   ├── kube-prometheus-stack-values.yaml  §13
│   ├── loki-values.yaml                   §12
│   └── alloy-values.yaml                  §12
└── k8s/                             the app's own objects, all in namespace "weather"
    ├── frontend/                    deployment.yaml, service.yaml        §3-4
    ├── ingress/                     ingress-nginx.yaml, ingress-traefik.yaml  §7-8
    ├── gateway/                     gateway.yaml, httproute.yaml         §9
    ├── monitoring/                  backend-servicemonitor.yaml, grafana-dashboard.yaml  §13
    ├── autoscaling/                 backend-hpa.yaml, load-generator.yaml  §14
    ├── e2e-test.sh                  end-to-end test of one entry point     §15
    ├── cicd/                        deployer-rbac.yaml, make-kubeconfig.sh §17
    └── deploy-strategies/           blue/green fleets, Services, canary routes  §18
.github/workflows/k8s-deploy.yml     build → Docker Hub → rolling update   §17
```

### 0. Shell setup (same as lesson 19)

```bash
KC="kubectl --context k3s-dev"     # never rely on the "current" context
K="$KC -n weather"
$KC get nodes                      # must answer "Ready"
```

Run everything from the **repo root** in Bash (Git Bash on Windows).
Every `helm` command also names the cluster with `--kube-context k3s-dev`,
for the same reason.

You also need [Helm](https://helm.sh/docs/intro/install/) (v3 or v4;
this lesson used v4.1). Helm is the package manager for Kubernetes: a
**chart** is a bundle of YAML templates, a **release** is one installed
copy, and a **values file** sets the chart's options.

---

## 1. Why this lesson

At the end of lesson 19, the database and the backend run in the cluster
and find each other by name, but nobody **outside** can reach them:

```console
$ $K get svc
NAME       TYPE        CLUSTER-IP      EXTERNAL-IP   PORT(S)
backend    ClusterIP   10.43.227.150   <none>        3000/TCP,9200/TCP
postgres   ClusterIP   None            <none>        5432/TCP
```

`ClusterIP` and no `EXTERNAL-IP`. The only way in was
`kubectl port-forward`, a temporary tunnel for one person. Real users need:

1. **The frontend** (the React app served by Nginx), in the cluster too.
2. **One public address** that sends `/` to the frontend and `/api/…` to
   the backend: the job the ALB path rule did in lessons 13-16, and the
   frontend's own Nginx did in lesson 18.
3. **Production basics** that Compose never had: health-based traffic
   control, resource budgets, central logs and metrics, autoscaling, and
   automated, safe deploys.

| Need | Lesson 18 (Compose) | This lesson (Kubernetes) |
|---|---|---|
| Serve the frontend | container `frontend`, port 80 published | Deployment + Service (§3-4) |
| Route `/api` to the backend | the frontend's Nginx `proxy_pass` | **Ingress** or **HTTPRoute** rules (§7, §9) |
| Public address | the host's port 80 | an Ingress controller behind a **NodePort** or **LoadBalancer** Service (§6, §8) |
| Logs | Alloy reading the Docker socket | Alloy reading the Kubernetes API (§12) |
| Metrics | Prometheus scraping container names | Prometheus discovering pods through **ServiceMonitors** (§13) |
| More capacity | `--scale backend=3` by hand | **HorizontalPodAutoscaler** (§14) |

## 2. Architecture

```mermaid
flowchart TB
    user(("browser / curl")) -->|"weather.…nip.io:30080"| ingn
    user -->|"weather-traefik.…nip.io :80"| tr
    user -->|"weather-gw.…nip.io:30081"| gwn
    subgraph cluster["k3s-dev, node 143.14.22.130"]
        subgraph ingns["ns ingress-nginx"]
            ingn["ingress-nginx controller<br/>Service NodePort 30080/30443"]
        end
        subgraph ks["ns kube-system"]
            tr["Traefik<br/>Service LoadBalancer 80/443"]
        end
        subgraph weather["ns weather"]
            gwn["weather-gateway-nginx<br/>(created by NGINX Gateway Fabric)<br/>Service NodePort 30081"]
            fe["Service frontend :80<br/>2 pods"]
            be["Service backend :3000<br/>2+ pods (HPA)"]
            pg[("postgres-0<br/>+ PVC")]
        end
        subgraph mon["ns monitoring"]
            prom["Prometheus"] --> graf["Grafana"]
            loki["Loki"] --> graf
            alloy["Alloy"] --> loki
        end
    end
    ingn -->|"/"| fe
    ingn -->|"/api, /health"| be
    tr -->|"/"| fe
    tr -->|"/api, /health"| be
    gwn -->|"/"| fe
    gwn -->|"/api, /health"| be
    be --> pg
    prom -.->|"scrape :9200"| be
    alloy -.->|"read pod logs via API"| weather
```

**Three entry points for one app, on purpose.** In a real cluster you'd
pick one. Here they let you see the same routing written three ways and
compare them:

| Entry point | API | Controller | Exposed as | URL |
|---|---|---|---|---|
| 1 | Ingress | ingress-nginx | NodePort 30080 | `http://weather.143.14.22.130.nip.io:30080` |
| 2 | Ingress | Traefik (built into k3s) | LoadBalancer :80 | `http://weather-traefik.143.14.22.130.nip.io` |
| 3 | Gateway API | NGINX Gateway Fabric | NodePort 30081 | `http://weather-gw.143.14.22.130.nip.io:30081` |

**What is `nip.io`?** A public DNS service that answers any name ending in
`<IP>.nip.io` with that IP: `weather.143.14.22.130.nip.io` resolves to
`143.14.22.130`. Every app gets its own hostname without registering a
domain. With your own cluster, replace `143.14.22.130` with your node's
IP in every hostname (`$KC get nodes -o wide`, column `EXTERNAL-IP`).

## 3. Migrating the frontend from Docker to Kubernetes

### 3.1 Analysis: what the frontend is

| Question | Answer | Kubernetes consequence |
|---|---|---|
| What runs? | Nginx serving static files (the `vite build` output), image from [lesson 17 §13](../17-docker-fundamentals/) | stateless: a **Deployment** |
| Port? | 80 in image `2ae130e`, used here (images built after it run non-root Nginx on **8080**, lesson 17 §13 — then use `containerPort: 8080`) | `containerPort: 80`, Service port 80 |
| State? | none | any pod can answer any request; scale freely |
| How does the browser reach the API? | **relative** URLs: `/api/v1/…`, `/health` | something in front must route those paths to the backend |
| Config? | `BACKEND_URL` (default `http://backend:3000`) for its own Nginx proxy | set it as an env var; `backend` is the Service name from lesson 19 |

In lesson 18 the frontend's own Nginx forwarded `/api/` to the backend.
That config is still inside the image and still works (`BACKEND_URL` →
the `backend` Service). But in Kubernetes the **Ingress** (or HTTPRoute)
in front of everything does the routing: `/api` and `/health` go straight
to the backend Service and never touch a frontend pod. Fewer hops, and
the frontend pods stay pure static-file servers.

### 3.2 The image: built from committed source, pushed to Docker Hub

Kubernetes pulls images; it never builds them (lesson 19 §4.1). The image
was built from the repository's **committed** `frontend/` (not a working
copy with unfinished edits), so the image matches what's in Git:

```bash
DOCKER_USER=your-dockerhub-user
TAG=$(git rev-parse --short HEAD)
# a clean copy of the committed frontend/ folder, outside the repo
rm -rf /tmp/fe && mkdir -p /tmp/fe && git archive HEAD frontend | tar -x -C /tmp/fe
docker build --platform linux/amd64 -t $DOCKER_USER/three-tier-frontend:$TAG --build-arg BUILD_ID=$TAG /tmp/fe/frontend
docker push $DOCKER_USER/three-tier-frontend:$TAG
```

```console
2ae130e: digest: sha256:483775b83539c891b87c59dc1b38aedba94d31cd850b4c44dcd2ee381adaa076 size: 2616
```

`BUILD_ID` is baked into the page (the footer shows it), so you can see
which version a browser got. The image `tonmoyext/three-tier-frontend:2ae130e`
is **public**: you can skip the push and use it as is.

> **See it on Docker Hub:** hub.docker.com → **Repositories** →
> `three-tier-frontend` → **Tags**: `2ae130e`.

### 3.3 The Deployment

[`k8s/frontend/deployment.yaml`](k8s/frontend/deployment.yaml):

```yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: frontend
spec:
  replicas: 2
  selector:
    matchLabels:
      app: frontend
  strategy:
    type: RollingUpdate
    rollingUpdate:
      maxUnavailable: 0
      maxSurge: 1
  template:
    metadata:
      labels:
        app: frontend
    spec:
      containers:
        - name: frontend
          image: tonmoyext/three-tier-frontend:2ae130e
          ports:
            - name: http
              containerPort: 80
          env:
            - name: BACKEND_URL
              value: http://backend:3000
          readinessProbe:
            httpGet: { path: /, port: http }
            periodSeconds: 5
          livenessProbe:
            httpGet: { path: /, port: http }
            periodSeconds: 10
            failureThreshold: 3
          resources:
            requests: { cpu: 20m, memory: 16Mi }
            limits: { memory: 64Mi }
```

| Part | Why |
|---|---|
| `replicas: 2` | one pod can be replaced (deploy, node maintenance) while the other serves |
| `maxUnavailable: 0`, `maxSurge: 1` | a rolling update first starts a new pod, waits until it's ready, then stops an old one: never fewer than 2 ready |
| `ports: name: http` | the probes and the Service refer to the port **by name**, so changing the number later is one edit |
| `BACKEND_URL` | for the image's built-in Nginx proxy; `backend` resolves through cluster DNS (lesson 19 §12) |
| probes on **`/`** | see the pitfall below |
| `resources` | §11 |

> **Common pitfall: probing `/health` on the frontend.** In this image,
> `/health` is not answered by the frontend: its Nginx **proxies** it to
> the backend. A probe on `/health` would therefore test the backend. If
> the backend had a bad minute, Kubernetes would mark every frontend pod
> unready (no traffic) or even restart them, although they were fine. A
> probe must test **only its own container**: `/` is served by the
> frontend's Nginx itself.

Deploy it (the Service file is §4):

```bash
$K apply -f 20-kubernetes-frontend-ingress/k8s/frontend/
$K rollout status deployment/frontend --timeout=120s
```

```console
deployment.apps/frontend created
service/frontend created
deployment "frontend" successfully rolled out
```

## 4. Frontend Service

[`k8s/frontend/service.yaml`](k8s/frontend/service.yaml):

```yaml
apiVersion: v1
kind: Service
metadata:
  name: frontend
spec:
  type: ClusterIP
  selector:
    app: frontend
  ports:
    - name: http
      port: 80
      targetPort: http
```

The same pattern as the backend's Service in lesson 19 §11: a stable name
(`frontend`) and virtual IP in front of every **ready** pod labelled
`app: frontend`. It stays **ClusterIP**, internal only. The frontend is
**not** exposed by its own Service; public traffic arrives through the
Ingress controller, which forwards to this Service. That's the usual
design: **one** public entry point, many internal Services behind it.

> **See it in Lens:** cluster `k3s-dev` → namespace `weather` →
> **Network** → **Services** → `frontend` → *Endpoints*: two pod IPs.
> Or: `$K get endpointslices -l kubernetes.io/service-name=frontend`.

## 5. Introduction to Kubernetes Ingress

### 5.1 The problem Ingress solves

To reach a Service from outside the cluster, you can give it type
`NodePort` or `LoadBalancer`:

| Service type | Reachable from | Cost of one per app |
|---|---|---|
| `ClusterIP` (default) | inside the cluster only | none |
| `NodePort` | `<any node IP>:<port 30000-32767>` | one high port per Service; odd URLs |
| `LoadBalancer` | its own external IP (a cloud load balancer, or k3s servicelb, §8) | **one load balancer per Service**: money on a cloud, and no shared host/path routing |

With ten Services that would be ten load balancers, ten addresses, and no
way to say "`/api` goes here, `/` goes there" on one hostname. An
**Ingress** solves this: one entry point, **HTTP routing rules** by host
name and path, for many Services.

### 5.2 Two separate pieces: the rules and the controller

```mermaid
flowchart LR
    client(("client")) --> ctrl
    subgraph cluster
        ctrl["Ingress CONTROLLER<br/>(a real proxy: Nginx, Traefik, …)<br/>exposed by NodePort / LoadBalancer"]
        rules["Ingress RESOURCE<br/>(YAML: host + path → Service)"]
        rules -.->|"watched by"| ctrl
        ctrl --> s1["Service frontend"]
        ctrl --> s2["Service backend"]
    end
```

| Piece | What it is | Who provides it |
|---|---|---|
| **Ingress resource** | YAML: "host X, path Y → Service Z". Only data. | you, per app |
| **Ingress controller** | a reverse proxy that watches Ingress resources and configures itself to match | installed **once per cluster** (§6) |
| **IngressClass** | names a controller, so each Ingress can say which one handles it | comes with the controller |

**An Ingress with no controller does nothing**: no error, just no
traffic. This cluster has **two** controllers, so every Ingress names its
class:

```console
$ $KC get ingressclass
NAME                CONTROLLER                      PARAMETERS   AGE
nginx               k8s.io/ingress-nginx            <none>       59s
traefik (default)   traefik.io/ingress-controller   <none>       135d
```

`(default)` = the class used by an Ingress that names none.

### 5.3 Rules: host, path, pathType

```yaml
rules:
  - host: weather.143.14.22.130.nip.io   # match the request's Host header
    http:
      paths:
        - path: /api
          pathType: Prefix              # /api, /api/, /api/v1/forecast, …
          backend:
            service: { name: backend, port: { number: 3000 } }
        - path: /health
          pathType: Exact               # only exactly /health
          backend:
            service: { name: backend, port: { number: 3000 } }
        - path: /
          pathType: Prefix              # everything else
          backend:
            service: { name: frontend, port: { number: 80 } }
```

| `pathType` | Matches | Example |
|---|---|---|
| `Prefix` | the path **and** everything below it, split at `/` | `/api` matches `/api/v1/history`, not `/apiary` |
| `Exact` | only that exact path | `/health` matches `/health`, not `/health/x` |
| `ImplementationSpecific` | up to the controller | avoid: not portable |

When several paths match, the **longest** wins, so `/api/v1/history`
goes to `backend` even though `/` matches too. The order in the file
doesn't matter.

## 6. Installing and configuring an Ingress controller (ingress-nginx)

### 6.1 About ingress-nginx, and its retirement

**ingress-nginx** (the Kubernetes community project, not the NGINX
company's own controller) was for years the most widely used Ingress
controller. The project has been **retired**: no fixes, not even security
fixes, since March 2026. We still install its last release (chart
**4.15.1**, controller **1.15.1**) because:

- the Ingress API and the ideas are the same for every controller;
- you'll meet ingress-nginx in existing clusters for years.

For a **new** production cluster, choose a maintained controller instead:
Traefik (already in k3s, §8), the NGINX company's controllers (NGINX
Ingress Controller, or NGINX Gateway Fabric for the Gateway API, §9),
HAProxy, Envoy Gateway, or a cloud provider's own (AWS Load Balancer
Controller).

### 6.2 Why NodePort, on this cluster

k3s's Traefik already owns ports **80 and 443** on the only node (§8). A
second controller can't take them too. Other low ports were tested from
the internet, and the cloud firewall in front of the node blocks them,
while the NodePort range (30000-32767) is open:

```console
80: open
443: open
8080: closed/filtered
8443: closed/filtered
30149: open          ← an existing NodePort
```

So ingress-nginx gets a Service of type **NodePort** with fixed ports
**30080** (HTTP) and **30443** (HTTPS). On a cluster with no other
controller, you'd normally use `type: LoadBalancer` on 80/443.

### 6.3 Install it with Helm

[`helm/ingress-nginx-values.yaml`](helm/ingress-nginx-values.yaml):

```yaml
controller:
  ingressClassResource:
    name: nginx        # Ingresses choose it with ingressClassName: nginx
    default: false     # Traefik stays the cluster's default class
  ingressClass: nginx
  service:
    type: NodePort
    nodePorts:
      http: 30080
      https: 30443
  resources:
    requests: { cpu: 50m, memory: 96Mi }
    limits: { memory: 256Mi }
  metrics:
    enabled: true      # /metrics on :10254, scraped by Prometheus
    serviceMonitor:
      enabled: true    # needs kube-prometheus-stack's CRDs: install that first, or upgrade after
```

| Value | Why |
|---|---|
| `ingressClassResource.name: nginx` | the class name your Ingresses will use |
| `default: false` | don't steal Ingresses that name no class from Traefik |
| `service.type: NodePort` + fixed `nodePorts` | §6.2; fixed, so the URL never changes |
| `metrics.enabled` | request counts per Ingress and status code, for §13 |
| `serviceMonitor.enabled` | tells Prometheus to scrape it; see the pitfall in §13.4 |

```bash
helm repo add ingress-nginx https://kubernetes.github.io/ingress-nginx
helm repo update
helm upgrade --install ingress-nginx ingress-nginx/ingress-nginx --version 4.15.1 \
  --kube-context k3s-dev -n ingress-nginx --create-namespace \
  -f 20-kubernetes-frontend-ingress/helm/ingress-nginx-values.yaml --wait --timeout 5m
```

`upgrade --install` installs the first time and updates afterwards, so the
same command is safe to re-run. `--version` pins the chart; without it
you'd get whatever is newest that day.

> **Do the install in this order:** for the very first install, set
> `serviceMonitor.enabled: false` (or install §13 first), because the
> ServiceMonitor type doesn't exist yet. See the pitfall in §13.4.

### 6.4 Verify

```console
$ $KC -n ingress-nginx get pods,svc
NAME                                            READY   STATUS    RESTARTS   AGE
pod/ingress-nginx-controller-78f98b5575-zrckr   1/1     Running   0          58s

NAME                                         TYPE        CLUSTER-IP     EXTERNAL-IP   PORT(S)
service/ingress-nginx-controller             NodePort    10.43.36.65    <none>        80:30080/TCP,443:30443/TCP
service/ingress-nginx-controller-admission   ClusterIP   10.43.86.163   <none>        443/TCP
service/ingress-nginx-controller-metrics     ClusterIP   10.43.151.99   <none>        10254/TCP

$ curl -s -o /dev/null -w '%{http_code}\n' http://143.14.22.130:30080/
404
```

**404 is the correct answer here.** The controller is reachable from the
internet, but no Ingress rule matches yet, so it answers "not found". A
timeout or "connection refused" would mean a network problem instead.

The `-admission` Service is a **validating webhook**: the API server asks
the controller to check every new Ingress before accepting it, so a broken
rule is rejected at `kubectl apply` instead of breaking the live proxy.

## 7. Ingress rules for the app

[`k8s/ingress/ingress-nginx.yaml`](k8s/ingress/ingress-nginx.yaml) is the
YAML shown in §5.3 with:

```yaml
metadata:
  name: weather-nginx
spec:
  ingressClassName: nginx
```

[`k8s/ingress/ingress-traefik.yaml`](k8s/ingress/ingress-traefik.yaml) is
**identical** except for three lines: `name: weather-traefik`,
`ingressClassName: traefik`, and `host: weather-traefik.143.14.22.130.nip.io`.
The rules are portable; only the class decides which proxy serves them.

| Request | Matches | Goes to |
|---|---|---|
| `GET /` | `/` (Prefix) | Service `frontend` :80 |
| `GET /assets/index-….js` | `/` (Prefix) | `frontend` |
| `GET /api/v1/forecast?…` | `/api` (Prefix, longest match) | Service `backend` :3000 |
| `GET /api/v1/history` | `/api` | `backend` |
| `GET /health` | `/health` (Exact) | `backend` |

Change the hostnames to your node's IP (§2), then:

```bash
$K apply -f 20-kubernetes-frontend-ingress/k8s/ingress/
$K get ingress
```

```console
ingress.networking.k8s.io/weather-nginx created
ingress.networking.k8s.io/weather-traefik created

NAME              CLASS     HOSTS                                  ADDRESS         PORTS   AGE
weather-nginx     nginx     weather.143.14.22.130.nip.io                           80      10s
weather-traefik   traefik   weather-traefik.143.14.22.130.nip.io   143.14.22.130   80      9s
```

> **Common pitfall: an empty ADDRESS column.** `weather-nginx` shows no
> address, although it works. A controller fills in ADDRESS from its own
> Service's **LoadBalancer** IP, and ingress-nginx here sits behind a
> **NodePort** Service, which has none. Traefik's Service is a
> LoadBalancer, so `weather-traefik` shows `143.14.22.130`. An empty
> ADDRESS with a *LoadBalancer* controller, on the other hand, usually
> means the controller isn't running or the class name is wrong.

Test from your laptop, through both controllers:

```bash
for u in http://weather.143.14.22.130.nip.io:30080 http://weather-traefik.143.14.22.130.nip.io; do
  echo "== $u"
  curl -s $u/health; echo
  curl -s $u/ | grep -o '<title>.*</title>'
  curl -s "$u/api/v1/history" | head -c 80; echo
done
```

```console
== http://weather.143.14.22.130.nip.io:30080
{"status":"ok","version":"2ae130e"}
<title>Weather Board — Three-Tier Deployment</title>
{"rows":[{"city":"Sylhet","latitude":"24.89000","longitude":"91.87000","temperat
== http://weather-traefik.143.14.22.130.nip.io
{"status":"ok","version":"2ae130e"}
<title>Weather Board — Three-Tier Deployment</title>
{"rows":[{"city":"Sylhet","latitude":"24.89000","longitude":"91.87000","temperat
```

All three paths work through both controllers: `/health` and `/api` from
the backend (the version is the backend image tag), `/` from the
frontend, and `/api/v1/history` returns the row stored in lesson 19's
database.

> **See it in a browser:** open `http://weather.143.14.22.130.nip.io:30080`
> (or the Traefik URL). The Weather Board loads; search a city; *Recent
> searches* shows it. The browser called `/api/…` on the **same host**,
> and the Ingress sent it to the backend.

## 8. Exposing the app through a LoadBalancer

The second entry point needed no installation: k3s already runs Traefik
behind a Service of type **LoadBalancer**.

```console
$ $KC get svc -A -o wide | grep LoadBalancer
kube-system   traefik   LoadBalancer   10.43.122.191   143.14.22.130   80:30149/TCP,443:30260/TCP   135d
```

`EXTERNAL-IP 143.14.22.130` on ports **80/443**, which is why the
Traefik URL needs no port number.

**Who implements `type: LoadBalancer`?** Kubernetes itself doesn't; it
asks something else to provide the external IP:

| Where | What creates the load balancer | Result |
|---|---|---|
| AWS EKS | AWS Load Balancer Controller | a real AWS NLB/ALB (billed per hour) |
| Azure AKS | the Azure cloud provider | an Azure Load Balancer + public IP |
| **k3s** | **servicelb** (built in) | a small `svclb-…` pod on each node, holding the Service's ports as **hostPorts**; the external IP is the node's own IP |
| bare metal | MetalLB, kube-vip, … | an IP from a pool you configure |

```console
$ $KC get pods -n kube-system --no-headers | awk '{print $1,$3}' | grep svclb
svclb-traefik-bfe17470-zdg96 Running
```

That pod is why ports 80 and 443 on the node are taken (§6.2): a hostPort
can be held by only one pod per node. A second LoadBalancer Service on
port 80 would leave its `svclb` pod `Pending`, waiting for a free port.

Note `80:30149/TCP` in the Traefik line: every LoadBalancer Service is
*also* a NodePort Service. The cloud load balancer (or servicelb) sends
traffic to that node port. The three types build on each other:
**LoadBalancer ⊃ NodePort ⊃ ClusterIP**.

> **Common pitfall: one LoadBalancer Service per app.** It works, but on a
> cloud each one is a separate, billed load balancer with its own IP, and
> it can't route by path. Put **one** controller behind **one**
> LoadBalancer and route everything else with Ingress or Gateway API
> rules, as this lesson does.

## 9. Gateway API: the successor to Ingress

### 9.1 Why a new API?

Ingress is deliberately small: host + path → Service. Anything more
(header matching, traffic splitting, timeouts, rewrites) became
**controller-specific annotations**, so an Ingress written for one
controller didn't work on another. The **Gateway API**
(`gateway.networking.k8s.io`) is the official successor:

| | Ingress | Gateway API |
|---|---|---|
| Objects | one: Ingress | three, one per **role**: GatewayClass, Gateway, HTTPRoute |
| Who edits what | everything in one object | the platform team owns Gateways; app teams own Routes |
| Header / query matching, weighted traffic split | annotations, if the controller supports them | **built in** (§18 uses weights for canary) |
| Protocols | HTTP(S) | HTTP, gRPC, TLS, TCP, UDP routes |
| Portability | rules yes, extras no | the extras are in the standard |

```mermaid
flowchart LR
    gc["GatewayClass nginx<br/>(which controller)<br/>infrastructure provider"] --> gw["Gateway weather-gateway<br/>(listener :80, hostnames)<br/>cluster operator"]
    gw --> rt["HTTPRoute weather<br/>(paths → Services)<br/>app developer"]
    rt --> fe["Service frontend"]
    rt --> be["Service backend"]
```

### 9.2 A controller that matches the cluster's CRD version

The Gateway API is not built into Kubernetes: it's a set of **CRDs**
(Custom Resource Definitions) installed separately. This cluster already
has them, installed by k3s's Traefik chart. Check which version:

```console
$ $KC get crd gateways.gateway.networking.k8s.io \
    -o jsonpath='{.metadata.annotations.gateway\.networking\.k8s\.io/bundle-version}{" "}{.metadata.annotations.gateway\.networking\.k8s\.io/channel}{"\n"}'
v1.5.1 standard
```

Traefik's Gateway support is turned off here, so there's no
GatewayClass yet (`$KC get gatewayclass` → `No resources found`). We
install a separate controller, **NGINX Gateway Fabric** (NGF), maintained
by the NGINX company. Every NGF release is built against one Gateway API
version, which you can read from the CRD bundle in its repository:

```console
$ kubectl kustomize "https://github.com/nginx/nginx-gateway-fabric/config/crd/gateway-api/standard?ref=v2.9.1" | grep -m1 bundle-version
    gateway.networking.k8s.io/bundle-version: v1.7.0
...
NGF v2.8.0 -> v1.6.3
NGF v2.7.0 -> v1.6.1
NGF v2.6.0 -> v1.5.1
NGF v2.5.0 -> v1.5.1
```

> **Common pitfall: installing the newest controller against older CRDs.**
> The newest NGF (2.9.1) expects Gateway API **v1.7.0**; this cluster has
> **v1.5.1**. The usual fix, upgrading the CRDs, is not safe here: they
> belong to k3s's Traefik chart, which manages them, and other software on
> a shared cluster may depend on them. Instead, pick the controller
> release built for the CRDs you have: **NGF 2.6.x** (latest patch:
> **2.6.5**). Always check the bundle version before installing a Gateway
> controller.

### 9.3 Install NGINX Gateway Fabric

[`helm/nginx-gateway-fabric-values.yaml`](helm/nginx-gateway-fabric-values.yaml):

```yaml
nginx:
  service:
    # Each Gateway gets its own NGINX Deployment + Service. Ports 80/443
    # are Traefik's, so publish the Gateway's port-80 listener on a NodePort.
    type: NodePort
    nodePorts:
      - port: 30081
        listenerPort: 80
```

```bash
helm upgrade --install ngf oci://ghcr.io/nginx/charts/nginx-gateway-fabric --version 2.6.5 \
  --kube-context k3s-dev -n nginx-gateway --create-namespace \
  -f 20-kubernetes-frontend-ingress/helm/nginx-gateway-fabric-values.yaml --wait --timeout 5m
```

(`oci://…`: this chart lives in a container registry, so no `helm repo
add` is needed.)

```console
STATUS: deployed
$ $KC -n nginx-gateway get pods
NAME                                            READY   STATUS      RESTARTS   AGE
ngf-nginx-gateway-fabric-6b766c6dc-5r2rh        1/1     Running     0          15s
ngf-nginx-gateway-fabric-cert-generator-6rh5m   0/1     Completed   0          23s
$ $KC get gatewayclass
NAME    CONTROLLER                                   ACCEPTED   AGE
nginx   gateway.nginx.org/nginx-gateway-controller   True       16s
```

`ACCEPTED True` = the controller has taken ownership of the class. (The
GatewayClass `nginx` and the IngressClass `nginx` share a name but are
different kinds of objects; they don't interfere.)

NGF splits into a **control plane** (the pod above: watches the API,
writes config) and a **data plane** (NGINX pods that carry the traffic),
created per Gateway in the Gateway's namespace, as you'll see next.

### 9.4 The Gateway and the HTTPRoute

[`k8s/gateway/gateway.yaml`](k8s/gateway/gateway.yaml):

```yaml
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata:
  name: weather-gateway
spec:
  gatewayClassName: nginx
  listeners:
    - name: http
      protocol: HTTP
      port: 80
      hostname: "*.143.14.22.130.nip.io"
      allowedRoutes:
        namespaces:
          from: Same # only HTTPRoutes in this namespace may attach
```

[`k8s/gateway/httproute.yaml`](k8s/gateway/httproute.yaml):

```yaml
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: weather
spec:
  parentRefs:
    - name: weather-gateway
  hostnames:
    - weather-gw.143.14.22.130.nip.io
  rules:
    - matches:
        - path: { type: PathPrefix, value: /api }
        - path: { type: Exact, value: /health }
      backendRefs:
        - name: backend
          port: 3000
    - matches:
        - path: { type: PathPrefix, value: / }
      backendRefs:
        - name: frontend
          port: 80
```

| Field | Meaning |
|---|---|
| `listeners[].port: 80` | the port inside the Gateway; published as NodePort 30081 by the values file |
| `listeners[].hostname` | only requests for these hosts are accepted at all |
| `allowedRoutes.namespaces.from: Same` | the security boundary: routes from other namespaces can't attach to this Gateway |
| `parentRefs` | which Gateway this route attaches to |
| `matches` (two in one rule) | **OR**: `/api…` *or* exactly `/health` |
| `backendRefs` | where matching requests go (can be several, with weights: §18) |

Apply and check:

```bash
$K apply -f 20-kubernetes-frontend-ingress/k8s/gateway/
$K get gateway,httproute
$K get pods,svc -l gateway.networking.k8s.io/gateway-name=weather-gateway
$K get httproute weather -o jsonpath='{range .status.parents[0].conditions[*]}{.type}={.status} {end}{"\n"}'
```

```console
NAME                                                CLASS   ADDRESS        PROGRAMMED   AGE
gateway.gateway.networking.k8s.io/weather-gateway   nginx   10.43.199.64   True         24s

NAME                                          HOSTNAMES                             AGE
httproute.gateway.networking.k8s.io/weather   ["weather-gw.143.14.22.130.nip.io"]   22s

NAME                                        READY   STATUS    RESTARTS   AGE
pod/weather-gateway-nginx-794474478-7vzkz   1/1     Running   0          24s
NAME                            TYPE       CLUSTER-IP     EXTERNAL-IP   PORT(S)        AGE
service/weather-gateway-nginx   NodePort   10.43.199.64   <none>        80:30081/TCP   25s

Accepted=True ResolvedRefs=True
```

| Status | Means |
|---|---|
| Gateway `PROGRAMMED True` | the controller created the data plane and loaded the config |
| `weather-gateway-nginx` pod + Service | the data plane NGF created **for this Gateway**, in `weather` |
| Route `Accepted=True` | the Gateway accepted the route (hostname and namespace allowed) |
| Route `ResolvedRefs=True` | every `backendRefs` Service exists |

Unlike Ingress, the Gateway API **reports problems in `status`**: a typo
in a Service name shows `ResolvedRefs=False` with a reason. Read it with
`$K describe httproute weather`.

```console
$ u=http://weather-gw.143.14.22.130.nip.io:30081
$ curl -s $u/health
{"status":"ok","version":"2ae130e"}
$ curl -s $u/ | grep -o '<title>.*</title>'
<title>Weather Board — Three-Tier Deployment</title>
$ curl -s -o /dev/null -w 'wrong host: %{http_code}\n' http://other.143.14.22.130.nip.io:30081/
wrong host: 404
```

The last line: a hostname the listener accepts (`*.143.14.22.130.nip.io`)
but no route claims gets **404**. Hostnames are part of the routing.

## 10. Liveness and readiness probes for every component

All three tiers now have probes. Kubernetes runs them; a container
image's Docker `HEALTHCHECK` is ignored.

| Component | Startup | Readiness (gets traffic?) | Liveness (restart?) | Checks |
|---|---|---|---|---|
| postgres (lesson 19) | n/a | `exec pg_isready`, every 5 s | `exec pg_isready`, after 30 s, every 10 s, 6 failures | the database accepts connections |
| backend (lesson 19) | `GET /health` every 2 s, up to 15 tries (30 s) | `GET /health` every 5 s | `GET /health` every 10 s, 3 failures | the Node process answers HTTP |
| frontend (§3.3) | n/a | `GET /` every 5 s | `GET /` every 10 s, 3 failures | Nginx serves the app |
| load balancer pods (ingress-nginx, NGF, Traefik) | from their charts | from their charts | from their charts | the proxy itself |

The rules behind these choices:

1. **Readiness = "send me traffic now?"** A failing readiness probe only
   removes the pod from its Service: no restart. It's the probe that makes
   rolling updates safe (new pods get traffic only when ready).
2. **Liveness = "am I stuck forever?"** A failing liveness probe
   **restarts** the container. Only use it for conditions a restart fixes.
3. **Startup = "give a slow start time"**: liveness and readiness wait
   until it succeeds, so a slow start isn't mistaken for a hang.
4. **A probe tests its own container, never a dependency.** The backend's
   `/health` doesn't query Postgres, on purpose: when the database was
   restarted in lesson 19 §14.5, the backend pods stayed up (0 restarts)
   and recovered by themselves within ~10 s. Had liveness depended on the
   database, every backend pod would have been restarted in a loop,
   fixing nothing and making the outage longer. The same reasoning made
   the frontend probe `/` instead of the proxied `/health` (§3.3).

> **Common pitfall: the same probe for liveness and readiness with a
> short timeout.** Under heavy load, a slow answer fails both, the pod is
> **restarted** at its busiest moment, the others get more load and fail
> too: a cascade. Give liveness a higher `failureThreshold` (and period)
> than readiness, as the tables above do.

## 11. Resource requests and limits best practices

### 11.1 What they mean

```yaml
resources:
  requests: { cpu: 50m, memory: 64Mi }   # backend
  limits:   { memory: 256Mi }
```

| | **request** | **limit** |
|---|---|---|
| Meaning | "reserve this much for me" | "never let me use more than this" |
| Used by | the **scheduler** (does the node have room?), and the **HPA**, which measures CPU as a % of the request (§14) | the kernel, at runtime (cgroups, lesson 17 §2) |
| CPU above it | fine, if the node has spare CPU | **throttled**: the process is paused for part of every 100 ms |
| Memory above it | fine, if the node has spare memory (but first in line to be evicted) | the container is **OOM-killed** (exit code 137) and restarted |

`50m` = 50 **milli**cores = 5 % of one CPU core. `64Mi` = 64 mebibytes.

### 11.2 The values in this lesson

| Container | CPU request | Memory request | Memory limit | CPU limit |
|---|---|---|---|---|
| frontend | 20m | 16Mi | 64Mi | none |
| backend | 50m | 64Mi | 256Mi | none |
| postgres | 100m | 128Mi | 512Mi | none |
| ingress-nginx controller | 50m | 96Mi | 256Mi | none |
| Prometheus | 100m | 400Mi | 1Gi | none |
| Loki | 50m | 128Mi | 512Mi | none |
| Alloy | 20m | 64Mi | 256Mi | none |
| load generator (§14) | 100m | 32Mi | 64Mi | **500m** |

How they were picked: start from what the pod actually uses when idle
(`$KC top pods -n weather`: the backend pods used ~9m CPU and 32-34Mi), add
headroom for normal load as the request, and set the memory limit at a
few times the normal use, well below what the node can give.

### 11.3 Why there's no CPU limit on the app pods

Your editor may warn: *"No CPU limit specified for this container - this
could starve other processes"*. For these pods it's a **deliberate
choice**:

- **Memory can't be shared back**: a container that takes too much
  memory can only be stopped by killing it. Every container here has a
  memory **limit**.
- **CPU can be shared**: the kernel divides CPU **in proportion to the
  requests** whenever the node is busy. A container without a CPU limit
  can use idle CPU when nobody else needs it, and is pushed back to its
  share the moment others do. Nothing is starved: requests guarantee each
  pod its part.
- **A CPU limit throttles even when the node is idle.** A backend limited
  to 100m would answer slowly during a traffic spike on an otherwise
  empty node: worse latency for nothing.

When to set a CPU limit anyway: on a cluster without requests discipline
(someone else's pods have no requests), for untrusted or batch workloads,
or when a namespace **LimitRange** requires it. The load generator in §14
has one, so it can't take over the node.

### 11.4 QoS classes

Kubernetes sorts every pod into a **Quality of Service** class from its
requests and limits. It decides who is evicted first when a node runs
out of memory:

| QoS class | When | Evicted |
|---|---|---|
| `Guaranteed` | every container has requests **=** limits, for CPU **and** memory | last |
| `Burstable` | at least one request or limit set, but not Guaranteed | in between (our pods) |
| `BestEffort` | no requests or limits at all | **first** |

```bash
$K get pods -o custom-columns=NAME:.metadata.name,QOS:.status.qosClass
```

> **Common pitfall: no requests at all.** The pod is `BestEffort`: the
> scheduler thinks it needs nothing, packs too many onto one node, and it's
> the first to be evicted. The HPA can't compute a CPU percentage for it
> either (§14). **Always set requests.**

## 12. Logs with Loki and Grafana Alloy

Same pipeline as lesson 18 (Alloy → Loki → Grafana), adapted to
Kubernetes. Kubernetes already keeps every container's stdout/stderr on
the node (`kubectl logs` reads it); Alloy collects it centrally, so logs
survive the pod and can be searched across all pods at once.

```mermaid
flowchart LR
    pods["every pod's stdout/stderr<br/>(backend logs JSON)"] -->|"Kubernetes API<br/>(like kubectl logs)"| alloy["Alloy<br/>discover → label → parse"]
    alloy -->|"push"| gw["loki-gateway"] --> loki[("Loki<br/>single binary, 2Gi PVC")]
    loki --> grafana["Grafana → Explore"]
```

### 12.1 Install Loki

Install order: **§13 (kube-prometheus-stack) first** if you want Grafana
ready to show the logs; Loki and Alloy work either way.

[`helm/loki-values.yaml`](helm/loki-values.yaml), the essential parts:

```yaml
deploymentMode: SingleBinary
loki:
  auth_enabled: false
  storage:
    type: filesystem
  limits_config:
    retention_period: 72h
singleBinary:
  replicas: 1
  persistence:
    size: 2Gi
    storageClass: local-path
backend: { replicas: 0 }
read: { replicas: 0 }
write: { replicas: 0 }
chunksCache: { enabled: false }
resultsCache: { enabled: false }
```

| Value | Why |
|---|---|
| `SingleBinary`, `replicas: 1` | one pod does ingest, storage and queries; the chart's default is a scalable layout with many pods, made for big clusters |
| `backend/read/write: 0` | the scalable-mode components, switched off |
| `storage: filesystem` + 2Gi PVC | chunks on a `local-path` volume (lesson 19 §5); production uses object storage (S3) |
| `auth_enabled: false` | single tenant; Loki only reachable inside the cluster |
| `retention_period: 72h` | old logs are deleted by the compactor, so the disk doesn't fill |
| `chunksCache`/`resultsCache` off | **these memcached caches reserve several GB of RAM by default**, far more than the rest of the stack; not needed at this size |

```bash
helm repo add grafana https://grafana.github.io/helm-charts
helm repo update
helm upgrade --install loki grafana/loki --version 7.7.0 --kube-context k3s-dev \
  -n monitoring -f 20-kubernetes-frontend-ingress/helm/loki-values.yaml --wait --timeout 10m
```

### 12.2 Install Alloy

[`helm/alloy-values.yaml`](helm/alloy-values.yaml) runs Alloy as **one
Deployment pod** with this pipeline:

```alloy
discovery.kubernetes "pods" {          // 1. every pod in the cluster
  role = "pod"
}
discovery.relabel "pods" {             // 2. Kubernetes metadata → Loki labels
  targets = discovery.kubernetes.pods.targets
  rule {
    source_labels = ["__meta_kubernetes_namespace"]
    target_label  = "namespace"
  }
  // ... pod, container, and the pod's "app" label → app
}
loki.source.kubernetes "pods" {        // 3. read logs through the API server
  targets    = discovery.relabel.pods.output
  forward_to = [loki.process.backend_json.receiver]
}
loki.process "backend_json" {          // 4. backend JSON: "level" → label
  stage.match {
    selector = "{app=\"backend\"}"
    stage.json   { expressions = { level = "level" } }
    stage.labels { values = { level = "" } }
  }
  forward_to = [loki.write.default.receiver]
}
loki.write "default" {                 // 5. push to Loki
  endpoint {
    url = "http://loki-gateway.monitoring.svc.cluster.local/loki/api/v1/push"
  }
}
```

`loki.source.kubernetes` reads logs **through the Kubernetes API**, the
same way `kubectl logs` does. That's why one pod is enough and it needs
no access to the node's filesystem. On a large multi-node cluster you'd
run Alloy as a **DaemonSet** (one per node) reading the node's log files,
so the API server isn't carrying all the log traffic.

```bash
helm upgrade --install alloy grafana/alloy --version 1.16.0 --kube-context k3s-dev \
  -n monitoring -f 20-kubernetes-frontend-ingress/helm/alloy-values.yaml --wait --timeout 5m
```

### 12.3 See the logs

Make some traffic first (each forecast lookup logs one line):

```bash
for i in $(seq 1 10); do curl -s -o /dev/null "http://weather-gw.143.14.22.130.nip.io:30081/api/v1/forecast?latitude=23.81&longitude=90.41&city=Dhaka"; done
```

Asked through Grafana (§13.6) for `{namespace="weather", app="backend", level="30"}`:

```console
{"level":30,"time":"2026-11-26T14:44:15.917Z","pid":1,"hostname":"backend-846b48b778-bzbjg","city":"Dhaka","latitude":"23.81","longitude":"9…
{"level":30,"time":"2026-11-26T14:44:14.898Z","pid":1,"hostname":"backend-846b48b778-bzbjg","city":"Dhaka","latitude":"23.81","longitude":"9…
```

Useful LogQL queries (Grafana → **Explore** → data source **Loki** →
**Code**):

| Query | Shows |
|---|---|
| `{namespace="weather"}` | everything from the app's namespace |
| `{namespace="weather", app="backend", level="50"}` | backend **errors** only (pino: 30 info, 40 warn, 50 error) |
| `{namespace="weather", app="backend"} \| json \| city="Dhaka"` | parse each JSON line, filter on a field |
| `{namespace="ingress-nginx"} \|= "/api/v1/forecast"` | ingress-nginx access log lines for that path |
| `sum by (pod) (count_over_time({namespace="weather"}[5m]))` | log lines per pod, as a graph |

> **Common pitfall: logs only in files inside the container.** Alloy
> (like `kubectl logs`) only sees **stdout/stderr**. An app writing to
> `/var/log/app.log` inside its container is invisible, and that file
> disappears with the pod. Log to stdout, as the backend (pino) and
> Nginx images already do.

## 13. Monitoring with Prometheus and Grafana

### 13.1 What kube-prometheus-stack installs

One Helm chart, the standard way to monitor a cluster:

| Component | Job |
|---|---|
| **Prometheus Operator** | adds the `ServiceMonitor`/`PodMonitor` types and turns them into scrape config |
| **Prometheus** | scrapes and stores metrics |
| **Grafana** | dashboards, with Prometheus already connected |
| **Alertmanager** | routes alerts (not configured further in this lesson) |
| **node-exporter** | node CPU, memory, disk (DaemonSet) |
| **kube-state-metrics** | the state of Kubernetes objects: replicas, restarts, HPA values |
| kubelet / cAdvisor scraping | CPU and memory **per container** |

### 13.2 The values

[`helm/kube-prometheus-stack-values.yaml`](helm/kube-prometheus-stack-values.yaml):

```yaml
grafana:
  admin:
    existingSecret: grafana-admin
    userKey: admin-user
    passwordKey: admin-password
  sidecar:
    dashboards:
      enabled: true
      label: grafana_dashboard
      searchNamespace: ALL
  additionalDataSources:
    - name: Loki
      uid: loki
      type: loki
      url: http://loki-gateway.monitoring.svc.cluster.local
prometheus:
  prometheusSpec:
    retention: 3d
    serviceMonitorSelectorNilUsesHelmValues: false
    podMonitorSelectorNilUsesHelmValues: false
    resources:
      requests: { cpu: 100m, memory: 400Mi }
      limits: { memory: 1Gi }
kubeEtcd: { enabled: false }
kubeControllerManager: { enabled: false }
kubeScheduler: { enabled: false }
kubeProxy: { enabled: false }
```

| Value | Why |
|---|---|
| `grafana.admin.existingSecret` | the admin password comes from a Secret you create (below), not from the values file in Git |
| `sidecar.dashboards` | a helper container in the Grafana pod loads every ConfigMap labelled `grafana_dashboard` **in any namespace** as a dashboard (§13.5) |
| `additionalDataSources: Loki` | Grafana shows the logs from §12 next to the metrics |
| `serviceMonitorSelectorNilUsesHelmValues: false` | **by default Prometheus only reads ServiceMonitors created by this same Helm release**. `false` = read every ServiceMonitor, including ours in `weather` |
| `kubeEtcd/ControllerManager/Scheduler/Proxy: false` | k3s runs these inside one `k3s` process, not as separate pods. The default scrape config can't find them and would show four permanently **down** targets |
| `retention: 3d` | 3 days of metrics on disk |

### 13.3 Install

```bash
$KC create namespace monitoring
$KC -n monitoring create secret generic grafana-admin \
  --from-literal=admin-user=admin --from-literal=admin-password="$(openssl rand -hex 12)"

helm repo add prometheus-community https://prometheus-community.github.io/helm-charts
helm repo update
helm upgrade --install kps prometheus-community/kube-prometheus-stack --version 93.11.1 \
  --kube-context k3s-dev -n monitoring \
  -f 20-kubernetes-frontend-ingress/helm/kube-prometheus-stack-values.yaml --wait --timeout 10m
```

With Loki and Alloy (§12) also installed:

```console
$ $KC -n monitoring get pods
NAME                                                    READY   STATUS    RESTARTS   AGE
alertmanager-kps-kube-prometheus-stack-alertmanager-0   2/2     Running   0          3m5s
alloy-6b5968448-gvv6n                                   2/2     Running   0          34s
kps-grafana-775dd85549-7vx8w                            3/3     Running   0          3m12s
kps-kube-prometheus-stack-operator-d7c45d668-65fqd      1/1     Running   0          3m12s
kps-kube-state-metrics-8566b6bb96-hcr42                 1/1     Running   0          3m12s
kps-prometheus-node-exporter-qtcbb                      1/1     Running   0          3m12s
loki-0                                                  2/2     Running   0          89s
loki-gateway-75fdc66c6f-4sstp                           1/1     Running   0          89s
prometheus-kps-kube-prometheus-stack-prometheus-0       2/2     Running   0          3m4s

$ $KC top pods -n monitoring --sum | tail -1
                                                        492m         1240Mi
```

The whole monitoring stack uses **~1.2 GiB** of memory and about half a
CPU core: more than the app itself. Plan for it when sizing a cluster.

### 13.4 Tell Prometheus to scrape the backend: a ServiceMonitor

The backend exposes `/metrics` on its `metrics` port (9200, lesson 19).
[`k8s/monitoring/backend-servicemonitor.yaml`](k8s/monitoring/backend-servicemonitor.yaml):

```yaml
apiVersion: monitoring.coreos.com/v1
kind: ServiceMonitor
metadata:
  name: backend
spec:
  selector:
    matchLabels:
      app: backend # matches the backend Service's label
  endpoints:
    - port: metrics
      interval: 15s
```

"Find **Services** labelled `app: backend`, and scrape the port named
`metrics` on **every pod behind them**, every 15 s." Each pod becomes its
own target, so pods added by the HPA (§14) are scraped automatically.

> **Common pitfall: the ServiceMonitor selects Service labels, not pod
> labels.** Lesson 19's backend Service originally had **no labels** (only
> a `selector`), so this ServiceMonitor found nothing and no target
> appeared, without any error. The Service now carries `labels: app:
> backend` ([lesson 19's `service.yaml`](../19-kubernetes-database-backend/k8s/backend/service.yaml)).
> If yours was created before that, add it: `$K label svc backend app=backend --overwrite`.

```bash
$K label svc backend app=backend --overwrite          # only if lesson 19's Service lacks it
$K apply -f 20-kubernetes-frontend-ingress/k8s/monitoring/backend-servicemonitor.yaml
# ingress-nginx's own ServiceMonitor (serviceMonitor.enabled in §6.3)
helm upgrade ingress-nginx ingress-nginx/ingress-nginx --version 4.15.1 --kube-context k3s-dev \
  -n ingress-nginx -f 20-kubernetes-frontend-ingress/helm/ingress-nginx-values.yaml --wait
```

> **Common pitfall: `serviceMonitor.enabled: true` before the CRDs exist.**
> The `ServiceMonitor` type is created by kube-prometheus-stack. Installing
> ingress-nginx with its ServiceMonitor switched on **before** that fails:
> Kubernetes doesn't know the kind `ServiceMonitor` yet. Order: install the monitoring stack, then
> enable (or `helm upgrade` with) the ServiceMonitor, as above.

### 13.5 Check the targets, and the dashboard

Prometheus has no public address. Open a tunnel (leave it running):

```bash
$KC -n monitoring port-forward svc/kps-kube-prometheus-stack-prometheus 9091:9090
```

Open http://localhost:9091 → **Status** → **Target health**. Every job
should be **UP**; counted from the API:

```console
('kubelet', 'up'): 3, ('kps-kube-prometheus-stack-alertmanager', 'up'): 2,
('kps-kube-prometheus-stack-prometheus', 'up'): 2, ('backend', 'up'): 2,
('ingress-nginx-controller-metrics', 'up'): 1, ('kps-grafana', 'up'): 1,
('apiserver', 'up'): 1, ('coredns', 'up'): 1, ('kps-kube-prometheus-stack-operator', 'up'): 1,
('kube-state-metrics', 'up'): 1, ('node-exporter', 'up'): 1
```

`backend: 2` = one target per backend pod. After some traffic, the
**Query** page answers, for example:

```console
sum by (route,pod) (rate(http_requests_total{namespace="weather"}[2m]))
{'pod': 'backend-846b48b778-bzbjg', 'route': '/api/v1/history'} 0.1401
{'pod': 'backend-846b48b778-zf65d', 'route': '/api/v1/history'} 0.1546
{'pod': 'backend-846b48b778-bzbjg', 'route': '/api/v1/forecast'} 0.1263
...
sum by (ingress,status) (increase(nginx_ingress_controller_requests[5m]))
{'ingress': 'weather-nginx', 'status': '200'} 32.788
```

The first query shows load spread over both pods; the second counts
requests **at the Ingress**, by status code, the user's point of view.

**The dashboard.** [`k8s/monitoring/grafana-dashboard.yaml`](k8s/monitoring/grafana-dashboard.yaml)
is a ConfigMap labelled `grafana_dashboard: "1"` holding the dashboard's
JSON. Grafana's sidecar finds it (in any namespace) and loads it within
seconds: dashboards live in Git and are applied like any other YAML.

```bash
$K apply -f 20-kubernetes-frontend-ingress/k8s/monitoring/grafana-dashboard.yaml
```

| Panel | Source |
|---|---|
| Backend pods (HPA current), HPA current vs desired | kube-state-metrics |
| Requests/s and 5xx through ingress-nginx | ingress-nginx metrics |
| Pod restarts (1 h) | kube-state-metrics |
| Backend requests/s by pod, p95 latency by route | the backend's own `/metrics` |
| CPU and memory by pod | kubelet / cAdvisor |
| Logs: namespace weather | Loki |

### 13.6 Open Grafana

```bash
# the admin password, generated in §13.3
$KC -n monitoring get secret grafana-admin -o jsonpath='{.data.admin-password}' | base64 -d; echo
# the tunnel (leave it running)
$KC -n monitoring port-forward svc/kps-grafana 3001:80
```

Open http://localhost:3001, user `admin`, the password above. Then
**☰ → Dashboards** → **Weather Board - Kubernetes**. The chart also
ships many cluster dashboards (*Kubernetes / Compute Resources /
Namespace (Pods)* is a good start: choose namespace `weather`).

> **Common pitfall: exposing Grafana with an Ingress "to make it easier".**
> It's an admin tool with access to every metric and log in the cluster.
> Keep it on `port-forward`, or put it behind an Ingress with TLS **and**
> single sign-on.

## 14. Horizontal Pod Autoscaler (HPA)

### 14.1 Why autoscale

Two backend pods are enough most of the time and too few at peak. Running
six all day wastes resources. The **Horizontal Pod Autoscaler** changes a
Deployment's `replicas` by itself: more pods under load, fewer when it's
quiet. It's Kubernetes's version of lesson 13's Auto Scaling group target
tracking, applied to pods instead of EC2 instances.

```mermaid
flowchart LR
    ms["metrics-server<br/>(built into k3s)"] -->|"CPU per pod,<br/>every 15 s"| hpa["HPA backend<br/>target 70 % of request"]
    hpa -->|"sets replicas: 2…6"| dep["Deployment backend"]
    dep --> pods["backend pods"]
    pods -->|"CPU usage"| ms
```

The rule, every 15 seconds:

```text
desired replicas = ceil( current replicas × current CPU % / target CPU % )
```

**The percentage is of the pod's CPU *request*, not of the node.** The
backend requests `50m` (0.05 core, lesson 19). 70 % of that is 35m per
pod. That's why §11's requests matter twice: they place pods on nodes, and
they are the HPA's measuring stick. A pod with no CPU request can't be
scaled on CPU at all: the HPA shows `<unknown>`.

### 14.2 The HPA

[`k8s/autoscaling/backend-hpa.yaml`](k8s/autoscaling/backend-hpa.yaml):

```yaml
apiVersion: autoscaling/v2
kind: HorizontalPodAutoscaler
metadata:
  name: backend
spec:
  scaleTargetRef: { apiVersion: apps/v1, kind: Deployment, name: backend }
  minReplicas: 2
  maxReplicas: 6
  metrics:
    - type: Resource
      resource:
        name: cpu
        target: { type: Utilization, averageUtilization: 70 }
  behavior:
    scaleUp:
      stabilizationWindowSeconds: 0   # add pods as soon as the load is there
    scaleDown:
      stabilizationWindowSeconds: 60  # default 300; shortened so the class sees it
```

| Field | Meaning |
|---|---|
| `minReplicas: 2` | never fewer than 2, even at zero traffic: one pod can always fail |
| `maxReplicas: 6` | a ceiling, so a traffic spike (or a bug) can't fill the cluster |
| `scaleDown.stabilizationWindowSeconds` | wait this long at low load before removing pods, so short dips don't cause flapping |

```bash
$K apply -f 20-kubernetes-frontend-ingress/k8s/autoscaling/backend-hpa.yaml
$K get hpa backend
```

```console
NAME      REFERENCE            TARGETS        MINPODS   MAXPODS   REPLICAS   AGE
backend   Deployment/backend   cpu: 18%/70%   2         6         2          31s
```

> **Common pitfall: the HPA and `replicas:` in the Deployment fight.**
> Once an HPA owns a Deployment, every `kubectl apply` of a Deployment
> file that contains `replicas: 2` resets it to 2, and the HPA scales it
> back up a moment later. Remove `replicas:` from the Deployment file
> once the HPA exists (or accept the bounce). Lesson 19's file still has
> it, because lesson 19 has no HPA.

### 14.3 Load it, and watch

[`k8s/autoscaling/load-generator.yaml`](k8s/autoscaling/load-generator.yaml)
is a pod with 20 parallel loops calling `/api/v1/history` (one Postgres
query each) through the backend Service. It runs inside the cluster, so
your internet connection doesn't limit it.

Terminal 1, watch:

```bash
$K get hpa backend --watch
```

Terminal 2, load for about 5 minutes, then stop:

```bash
$K apply -f 20-kubernetes-frontend-ingress/k8s/autoscaling/load-generator.yaml
# ... about 5 minutes later
$K delete pod load-generator
```

Measured, one line every ~16 s:

```console
load start 14:46:56
14:47:12 cpu=22%/70% replicas=2
14:47:29 cpu=364%/70% replicas=2      ← 5x the target: the HPA reacts
14:47:46 cpu=349%/70% replicas=6      ← straight to the maximum
14:48:04 cpu=214%/70% replicas=6
...
14:51:29 cpu=140%/70% replicas=6      ← still above target: 6 is not enough for this load
load stop 14:51:32
14:52:35 cpu=49%/70% replicas=6
14:52:51 cpu=16%/70% replicas=6       ← low, but the 60 s window hasn't passed
14:53:39 cpu=17%/70% replicas=2       ← back to the minimum
```

```console
$ $K describe hpa backend | sed -n '/Events/,$p'
  Normal  SuccessfulRescale  6m42s  horizontal-pod-autoscaler  New size: 6; reason: cpu resource utilization (percentage of request) above target
  Normal  SuccessfulRescale  56s    horizontal-pod-autoscaler  New size: 5; reason: All metrics below target
  Normal  SuccessfulRescale  41s    horizontal-pod-autoscaler  New size: 2; reason: All metrics below target
```

What it shows:

- **Up in under a minute:** from 2 to 6 pods ~50 s after the load
  started. 364 % of target would want ceil(2 × 364 / 70) = 11 pods;
  `maxReplicas` capped it at 6.
- **The ceiling is real:** at 6 pods CPU stayed ~140 %. In production that
  means raising `maxReplicas`, adding nodes, or making the app cheaper per
  request.
- **Down, slowly on purpose:** ~2 minutes after the load stopped (metrics
  lag + the 60 s window). With the default 300 s window it would take
  about 6 minutes.

> **See it in Grafana:** dashboard **Weather Board - Kubernetes** (§13)
> → panels **Backend pods** and **CPU by pod**: the pod count stepping
> 2 → 6 → 2, and one CPU line per pod appearing and disappearing.

> **Common pitfall: `cpu: <unknown>/70%` in `kubectl get hpa`.** Either
> metrics-server isn't running (`$KC top nodes` fails), or the pods have
> no CPU **request**. k3s includes metrics-server; on other clusters
> install it first.

> **Common pitfall: scaling the database the same way.** An HPA on the
> Postgres StatefulSet would add empty, separate databases (lesson 19
> §6.2). Autoscale only stateless tiers: backend and frontend.

## 15. End-to-end testing

Each section so far tested its own piece. Before calling the migration
done, test the **whole path** a user takes, through each public entry
point: browser → entry point → frontend pod → page and JavaScript; browser
→ entry point → backend pod → Open-Meteo and Postgres → back.

[`k8s/e2e-test.sh`](k8s/e2e-test.sh) checks six things and exits non-zero
if any fails, so CI can use it too:

| Check | Proves |
|---|---|
| page loads | entry point → frontend Service → Nginx pod |
| JavaScript bundle | static files are inside the image (lesson 17's multi-stage build) |
| `/health` | path routing sends `/health` to the backend |
| forecast | backend reaches the internet (Open-Meteo) **and writes a row** |
| history contains the new row | backend → Postgres read; uses a unique city name per run, so an old row can't fake a pass |
| unknown path returns the app | single-page-app fallback (`try_files … /index.html`) |

```bash
for u in http://weather.143.14.22.130.nip.io:30080 \
         http://weather-traefik.143.14.22.130.nip.io \
         http://weather-gw.143.14.22.130.nip.io:30081; do
  echo "== $u"; bash 20-kubernetes-frontend-ingress/k8s/e2e-test.sh $u; echo "exit=$?"
done
```

```console
== http://weather.143.14.22.130.nip.io:30080
PASS  page loads (frontend)
PASS  JavaScript bundle /assets/index-CPc5-ODC.js
PASS  backend /health
PASS  forecast via backend -> Open-Meteo
PASS  history contains e2e-150940 (Postgres write + read)
PASS  unknown path is the SPA, not an error
exit=0
== http://weather-traefik.143.14.22.130.nip.io
...                                     (same six PASS lines)
exit=0
== http://weather-gw.143.14.22.130.nip.io:30081
...                                     (same six PASS lines)
exit=0
```

Three different controllers (ingress-nginx, Traefik, NGINX Gateway
Fabric), one app, the same result.

**In the browser:** open
`http://weather.143.14.22.130.nip.io:30080`, search a city, and see it
appear under *Recent searches*. Then open Grafana's **Weather Board -
Kubernetes** dashboard (§13): your request shows up in *Requests/s through
ingress-nginx*, and its log line in the *Logs* panel.

All ten dashboard queries were checked against Prometheus after this run
and each returned data (for example *CPU by pod*: 10 series, one per pod
in the namespace).

## 16. Comparing: Docker Compose vs Kubernetes

Same app, same images. Numbers are measured in this repo (lesson 18 on
one EC2 instance, lessons 19-20 on one k3s node).

| | Docker Compose (lesson 18) | Kubernetes (lessons 19-20) |
|---|---|---|
| Configuration | 1 file, 169 lines | 27 YAML files (1,082 lines) + 5 Helm charts |
| Learning curve | an afternoon | weeks |
| New version deployed | ~8 s without answers, 1 failed request | **rolling update, 61/61 requests OK** (§17.4) |
| Container / pod deleted | stays gone | replaced; **120/120 requests OK** meanwhile (lesson 19 §14.6) |
| Database restarted | — | ~10 s of errors, recovers without intervention (lesson 19 §14.5) |
| Scaling | manual `--scale`, then restart Nginx (lesson 18 §8.4) | **automatic**: HPA 2 → 6 → 2 pods (§14), new pods get traffic at once |
| Rollback | `deploy.sh <old-sha>`, 19 s | `kubectl rollout undo`, or blue/green switch: users moved in ~6 s (§18) |
| Canary | not possible without extra tooling | built into Gateway API and ingress-nginx (§18.3) |
| Public entry | the frontend container's port | Ingress / Gateway: host + path routing, many apps on one IP |
| Config & secrets | `.env` file on the host | ConfigMaps, Secrets, RBAC on who may read them |
| Logs & metrics | Alloy reads the Docker socket | Alloy reads the Kubernetes API; Prometheus finds pods by itself (ServiceMonitor) |
| CI/CD access | SSM command on one instance | a ServiceAccount allowed to change one namespace only (§17) |
| Survives losing the machine | no | only with **more than one node**; this cluster has one, so no |

**When Compose is enough:** one machine, a small team, a short outage on
deploy is acceptable, and nobody wants to run a cluster.

**When Kubernetes pays off:** several services or teams, deploys during
working hours that must not drop requests, traffic that rises and falls,
and more than one machine to survive hardware failure.

**The last row matters:** everything here ran on **one** node. Kubernetes
replaces failed *pods*; replacing a failed *node* needs a second one
(EKS, AKS or a multi-node k3s), and the database then needs storage that
can move with it (lesson 19 §5).

## 17. CI/CD to Kubernetes

### 17.1 What changes from lesson 18

| Step | Lesson 18 (`docker-deploy.yml`, Compose) | This lesson (`k8s-deploy.yml`, Kubernetes) |
|---|---|---|
| Build | `docker build`, push to ECR | `docker build`, push to **Docker Hub** |
| Reach the target | AWS OIDC role → SSM command on one instance | a **kubeconfig** for a namespace-only ServiceAccount |
| Deploy | `deploy.sh` → `docker compose up` (stop old, start new) | `kubectl set image` → **rolling update** by Kubernetes |
| Wait | `docker compose up --wait` | `kubectl rollout status` |
| Rollback | run again with an old SHA | run again with an old SHA, or `kubectl rollout undo` |

CI doesn't start or stop anything itself. It only changes the desired
state ("this Deployment should run image X") and waits while Kubernetes
does the rest, replacing pods one at a time and checking readiness first.

### 17.2 A deploy identity that can do almost nothing

GitHub Actions needs credentials for the cluster. Your own kubeconfig can
do **everything** on every namespace: never put it in GitHub. Create a
ServiceAccount whose Role allows only what a deploy needs:
[`k8s/cicd/deployer-rbac.yaml`](k8s/cicd/deployer-rbac.yaml).

```mermaid
flowchart LR
    gh["GitHub Actions"] -->|"token of"| sa["ServiceAccount<br/>github-deployer"]
    sa -->|"RoleBinding"| role["Role deployer<br/>namespace weather only"]
    role --> d["deployments: get, list, watch, patch, update"]
    role --> p["pods, replicasets: read"]
    role --> s["services, httproutes: get, patch<br/>(blue/green, canary)"]
```

| Object | Meaning |
|---|---|
| **ServiceAccount** | an identity for software (users are for people) |
| **Role** | a list of allowed verbs on resources, **in one namespace** (a ClusterRole would be cluster-wide) |
| **RoleBinding** | gives the Role to the ServiceAccount |
| Secret `kubernetes.io/service-account-token` | Kubernetes writes a long-lived login token for the ServiceAccount into it |

```bash
$K apply -f 20-kubernetes-frontend-ingress/k8s/cicd/deployer-rbac.yaml

# build a kubeconfig that logs in as github-deployer: a CREDENTIAL, keep it out of Git
bash 20-kubernetes-frontend-ingress/k8s/cicd/make-kubeconfig.sh k3s-dev weather > deployer.kubeconfig
chmod 600 deployer.kubeconfig
```

Prove the limits with that kubeconfig, before giving it to anyone:

```console
$ D="kubectl --kubeconfig deployer.kubeconfig"
$ $D auth can-i patch deployments
yes
$ $D auth can-i patch services
yes
$ $D auth can-i get secrets
no
$ $D auth can-i delete deployments
no
$ $D auth can-i patch deployments -n kube-system
no
$ $D get secrets
Error from server (Forbidden): secrets is forbidden: User "system:serviceaccount:weather:github-deployer" cannot list resource "secrets" in API group "" in the namespace "weather"
```

Not even the database password is readable to the deployer.

> **Common pitfall: the token never expires.** A `service-account-token`
> Secret is valid until the Secret is deleted. If it leaks, rotate it:
> `$K delete secret github-deployer-token`, apply the RBAC file again,
> rebuild the kubeconfig, update the GitHub secret. Short-lived tokens
> (`kubectl create token --duration`) or OIDC federation are safer for
> production.

### 17.3 The workflow

[`.github/workflows/k8s-deploy.yml`](../.github/workflows/k8s-deploy.yml),
manual trigger (**Actions → Deploy to Kubernetes → Run workflow**):

```text
Decide what to deploy        tag = input, or this commit's short SHA
docker/login-action          Docker Hub, with an access token
build-push-action ×2         backend/ and frontend/ → :<sha>
Connect to the cluster       write the KUBE_CONFIG secret to ~/.kube/config
Roll out the new images      kubectl set image (backend, frontend)
                             kubectl set env deployment/backend APP_VERSION=<sha>
                             kubectl rollout status (both)
Smoke test                   10 × /health must report <sha>; / must answer
Roll back on failure         kubectl rollout undo (both)
```

Set it up in your fork: **Settings → Secrets and variables → Actions**.

| Name | Kind | Value |
|---|---|---|
| `KUBE_CONFIG` | secret | the whole `deployer.kubeconfig` file |
| `DOCKERHUB_TOKEN` | secret | a Docker Hub access token, Read & Write |
| `DOCKERHUB_USERNAME` | variable | your Docker Hub user |
| `K8S_NAMESPACE` | variable | `weather` |
| `K8S_APP_URL` | variable | `http://weather.143.14.22.130.nip.io:30080` |

With the GitHub CLI:

```bash
REPO=YOUR_USER/three-tier-terraform
gh secret set KUBE_CONFIG --repo $REPO < deployer.kubeconfig
gh secret set DOCKERHUB_TOKEN --repo $REPO          # paste the token when asked
gh variable set DOCKERHUB_USERNAME --repo $REPO --body YOUR_DOCKERHUB_USER
gh variable set K8S_NAMESPACE --repo $REPO --body weather
gh variable set K8S_APP_URL --repo $REPO --body http://weather.143.14.22.130.nip.io:30080
rm deployer.kubeconfig                              # it now lives only in GitHub
```

`kubectl set env` overrides the ConfigMap's `APP_VERSION` for this
Deployment (a variable in `env:` beats the same name from `envFrom:`), so
`/health` reports the tag that was actually deployed.

### 17.4 The deploy steps, measured

The workflow's roll-out commands were run by hand **with the deployer
kubeconfig** (exactly the CI permissions), while
[`scripts/probe.sh`](../scripts/probe.sh) sent requests through the
Ingress from a laptop:

```bash
export KUBECONFIG=deployer.kubeconfig
V=ci-demo1
kubectl -n weather set image deployment/backend backend=tonmoyext/three-tier-backend:$V
kubectl -n weather set env deployment/backend APP_VERSION=$V
kubectl -n weather set image deployment/frontend frontend=tonmoyext/three-tier-frontend:$V
kubectl -n weather rollout status deployment/backend --timeout=300s
kubectl -n weather rollout status deployment/frontend --timeout=300s
```

```console
deployment.apps/backend image updated
deployment.apps/backend env updated
deployment.apps/frontend image updated
deployment "backend" successfully rolled out
deployment "frontend" successfully rolled out
rollout took 16 s

=== probe summary: 77 requests
    1 × no answer (timeout/refused)
    76 × HTTP 200
    15:04:40.372 UTC  200  version=ci-demo1
    15:04:44.112 UTC  000                          ← one request lost
    15:04:45.334 UTC  200  version=ci-demo1
```

One request was lost **after** the new pods were serving: an old pod
stopped while ingress-nginx still sent it traffic. When Kubernetes
removes a pod, two things start **at the same time**: the pod gets
`SIGTERM`, and it is taken out of the Service's endpoints. The Ingress
controller hears about the endpoint change a moment later, and in that
moment it can still pick the pod that has just closed its port.

The fix is a short pause before `SIGTERM`, in both Deployments:

```yaml
          lifecycle:
            preStop:
              sleep: { seconds: 5 }   # keep serving while the controllers catch up
```

The same deploy (`V=ci-demo2`) after adding it:

```console
rollout took 15 s
=== probe summary: 61 requests
    61 × HTTP 200
=== changes (first request that saw a new version):
    15:07:29.991 UTC  version=ci-demo1
    15:07:53.639 UTC  version=ci-demo2
```

**61 of 61.** (One run each, before and after.)

> **Common pitfall: `preStop: exec: ["sleep", "5"]` in a minimal image.**
> The exec form needs a `sleep` program inside the container; distroless
> images have none. The `sleep:` action used here (Kubernetes 1.30+) is
> run by the kubelet and needs nothing in the image.

### 17.5 Roll back

```bash
$K rollout history deployment/backend
$K rollout undo deployment/backend                 # the previous revision
$K rollout undo deployment/backend --to-revision=3
```

Or run the workflow with **release** = an older SHA: no build, just
`set image` to the old tag.

> **Common pitfall: `kubectl apply` of the YAML in Git undoes the CI
> deploy.** The files say `image: …:2ae130e`; CI later set a newer tag.
> Applying the files again puts the old image back, while the
> `APP_VERSION` that CI set stays, so `/health` reports a version that
> isn't running. Pick one owner for the image tag: either CI only, or CI
> writes the new tag into the YAML in Git and the cluster follows Git
> (the **GitOps** approach, with tools like Argo CD or Flux).

## 18. Blue/green and canary deployments

### 18.1 Four ways to replace a version

| Strategy | How | Users during the change | Rollback | In Kubernetes |
|---|---|---|---|---|
| **Recreate** | stop all old pods, then start new | outage | redeploy old | `strategy: Recreate` |
| **Rolling update** | replace pods a few at a time | old and new **mixed** for a while | `rollout undo` (another rolling update) | the default; §17 |
| **Blue/green** | run the new version **beside** the old, fully; switch all traffic at once | one clean switch; never mixed | switch back: seconds | two Deployments + one Service selector |
| **Canary** | send a **small share** of traffic to the new version, raise it step by step | most on old, a few on new | set the share to 0 | weighted routes: Gateway API or ingress-nginx |

Blue/green needs twice the pods while both run. A canary limits the damage
of a bad release to its traffic share, but needs metrics to decide
whether to continue. Lesson 16 did both with EC2 fleets and ALB weights;
here they are a few lines of YAML.

The demo uses two backend fleets from the **same image**, told apart by
`APP_VERSION=v1`/`APP_COLOR=blue` and `v2`/`green`, so `/health` shows
which one answered. Their label is `app: backend-bg`, not `app: backend`,
so the real backend Service, HPA and ServiceMonitor ignore them.

```mermaid
flowchart LR
    u1(("users<br/>bg.…:30080")) --> ing["Ingress<br/>weather-bluegreen"] --> live["Service backend-live<br/>selector color: blue → green"]
    live --> blue["Deployment backend-blue<br/>v1"]
    live -.after the switch.-> green["Deployment backend-green<br/>v2"]
    u2(("users<br/>canary.…:30081")) --> rt["HTTPRoute weather-canary<br/>weights 90 / 10"]
    rt -->|"90"| sb["Service backend-blue"] --> blue
    rt -->|"10"| sg["Service backend-green"] --> green
```

```bash
cd 20-kubernetes-frontend-ingress/k8s/deploy-strategies
$K apply -f backend-blue.yaml -f backend-green.yaml -f services.yaml -f ingress-bluegreen.yaml
$K rollout status deploy/backend-blue; $K rollout status deploy/backend-green
cd -
```

### 18.2 Blue/green: switch one selector

[`services.yaml`](k8s/deploy-strategies/services.yaml) defines
`backend-live`, whose selector picks the live color. Users reach it at
`http://bg.143.14.22.130.nip.io:30080`.

```console
$ curl -s http://bg.143.14.22.130.nip.io:30080/health
{"status":"ok","version":"v1","color":"blue"}
```

**1. Test the idle color first**, through its own Service, before any user
sees it:

```console
$ $K run t --rm -i --restart=Never --image=alpine:3.22 --command -- sh -c 'sleep 1; wget -qO- http://backend-green:3000/health'
{"status":"ok","version":"v2","color":"green"}
```

**2. Switch**, and **3. switch back**, with `probe.sh` running in another
terminal (`bash scripts/probe.sh http://bg.143.14.22.130.nip.io:30080 60 0`):

```bash
$K patch service backend-live -p '{"spec":{"selector":{"app":"backend-bg","color":"green"}}}'
# ... 20 s later, roll back:
$K patch service backend-live -p '{"spec":{"selector":{"app":"backend-bg","color":"blue"}}}'
```

```console
switch   14:55:54.042
rollback 14:56:15.559

=== probe summary: 84 requests to http://bg.143.14.22.130.nip.io:30080/health
    84 × HTTP 200
=== changes (first request that saw a new version/color):
    14:55:39.817 UTC  version=v1  color=blue
    14:56:00.033 UTC  version=v2  color=green
    14:56:22.015 UTC  version=v1  color=blue
```

- **84 of 84 succeeded**, through the switch and the rollback.
- **One change each way**: after the first green answer, no blue answers
  came back. Users were never mixed.
- **~6 s delay**: the patch at 14:55:54.0, the first green answer at
  14:56:00.0. That is ingress-nginx catching up with the new endpoints
  (the same lag as §17.4). Rollback took the same time.

> **Common pitfall: the database is shared.** Blue and green talk to the
> same Postgres. A v2 that changes the schema must stay compatible with
> v1 until blue is gone, or the rollback breaks. Add columns before code
> uses them; remove them only after the old version is retired.

### 18.3 Canary with Gateway API: weights

[`httproute-canary.yaml`](k8s/deploy-strategies/httproute-canary.yaml)
attaches to the §9 Gateway:

```yaml
spec:
  parentRefs:
    - name: weather-gateway
  hostnames:
    - canary.143.14.22.130.nip.io
  rules:
    - backendRefs:
        - { name: backend-blue, port: 3000, weight: 90 }
        - { name: backend-green, port: 3000, weight: 10 }
```

```bash
$K apply -f 20-kubernetes-frontend-ingress/k8s/deploy-strategies/httproute-canary.yaml
for i in $(seq 1 200); do curl -s http://canary.143.14.22.130.nip.io:30081/health | grep -o '"color":"[a-z]*"'; done | sort | uniq -c
```

```console
    187 "color":"blue"
     13 "color":"green"        ← ~10 %, each request decided separately
```

Raise the canary step by step, checking errors and latency between steps
(Grafana, §13):

```bash
$K patch httproute weather-canary --type json -p '[
  {"op":"replace","path":"/spec/rules/0/backendRefs/0/weight","value":50},
  {"op":"replace","path":"/spec/rules/0/backendRefs/1/weight","value":50}]'
```

```console
     91 "color":"blue"
    109 "color":"green"
```

`0`/`100` finishes the rollout; `100`/`0` aborts it. Weights are
**relative**: 9 and 1 mean the same as 90 and 10. Each request is drawn
at random, so 200 requests land near the target, not on it.

### 18.4 Canary with ingress-nginx: annotations

ingress-nginx does the same with a **second** Ingress for the same host,
marked as canary
([`ingress-nginx-canary.yaml`](k8s/deploy-strategies/ingress-nginx-canary.yaml)):

```yaml
metadata:
  name: weather-canary-nginx
  annotations:
    nginx.ingress.kubernetes.io/canary: "true"
    nginx.ingress.kubernetes.io/canary-weight: "10"
    nginx.ingress.kubernetes.io/canary-by-header: X-Canary
spec:
  ingressClassName: nginx
  rules:
    - host: bg.143.14.22.130.nip.io      # the same host as weather-bluegreen
      ... backend: backend-green
```

```console
200 requests to bg.…:30080                     178 blue   22 green
20 requests with header "X-Canary: always"       0 blue   20 green
```

The header lets testers (or a smoke test) reach the new version on
purpose, before any real user gets it.

| | Gateway API HTTPRoute | ingress-nginx annotations |
|---|---|---|
| Where the split lives | a standard field (`weight`) | controller-specific annotations |
| Works with other controllers | yes, any Gateway API implementation | no, ingress-nginx only |
| Route by header | yes (`matches: headers`) | yes (`canary-by-header`) |
| Status | the direction Kubernetes networking is going | the controller is retired (§6) |

> **Common pitfall: canary without measuring.** Sending 10 % to a new
> version is only useful if you **look**: error rate and latency of the
> green pods versus blue (Grafana, §13), then decide. Tools such as Argo
> Rollouts or Flagger automate "raise the weight while the metrics stay
> good, roll back when they don't".

Remove the demo when done (the real app is unaffected):

```bash
$K delete -f 20-kubernetes-frontend-ingress/k8s/deploy-strategies/
```

## 19. Clean up

Two levels. Remove **the app** after every class; remove **the add-ons**
only when no one on the cluster needs them any more.

**1. The app** (lessons 19-20, everything in namespace `weather`,
including the database volume):

```bash
$KC delete namespace weather
```

**2. The add-ons this lesson installed**, newest first:

```bash
helm uninstall alloy loki kps --kube-context k3s-dev -n monitoring
helm uninstall ngf            --kube-context k3s-dev -n nginx-gateway
helm uninstall ingress-nginx  --kube-context k3s-dev -n ingress-nginx
$KC delete namespace monitoring nginx-gateway ingress-nginx   # also deletes Loki's 2 Gi volume

# The Prometheus operator created this Service in kube-system itself, so
# Helm doesn't know about it and leaves it behind:
$KC -n kube-system delete svc kps-kube-prometheus-stack-kubelet

# Helm never deletes the CRDs a chart installed. Remove them by group:
$KC get crd -o name | grep -E 'monitoring\.coreos\.com|gateway\.nginx\.org' | xargs $KC delete
```

Then confirm:

```bash
helm list -A --kube-context k3s-dev       # only traefik and traefik-crd (k3s's own)
$KC get pv | grep -E 'weather|monitoring' # no output
```

> **Common pitfall: deleting the Gateway API CRDs.** The CRDs in group
> `gateway.networking.k8s.io` (`gateways`, `httproutes`, …) were **not**
> installed by this lesson: k3s's `traefik-crd` chart owns them (§9). Don't
> delete them. Only `gateway.nginx.org` belongs to NGINX Gateway Fabric.

> **Common pitfall: `helm uninstall` and an empty namespace.** Removing a
> release doesn't remove its namespace, and PVCs created from a
> StatefulSet template (Loki's `storage-loki-0`) outlive the release.
> Deleting the namespace removes them.

Docker Hub: the public images (`three-tier-backend`, `three-tier-frontend`)
stay until you delete the repositories (**Settings → Delete repository**).
No AWS resources were used.

## If it breaks

First look, as always: `$K get pods`, `$K describe pod NAME` (Events at
the bottom), `$K logs NAME`. For routing: `$K describe ingress NAME`,
`$K describe httproute weather`.

| Symptom | Cause | Fix |
|---|---|---|
| `curl` to `:30080`/`:30081` times out | firewall blocks the port, or wrong node IP | test the port (§6.2); use the node's external IP (§2) |
| `404` from ingress-nginx for your host | Ingress missing, wrong `host`, or `ingressClassName` isn't `nginx` | `$K get ingress`; the host must match the URL exactly |
| `404` from Traefik on port 80 | Ingress has class `nginx`, or no class while another default exists | `ingressClassName: traefik` |
| Ingress ADDRESS empty | normal for a NodePort controller (§7 pitfall) | test the URL instead |
| `503` from the Ingress controller | the Service has no **ready** pods | `$K get endpointslices -l kubernetes.io/service-name=frontend`; check probes |
| `/` works, `/api/...` returns the frontend's HTML | the `/api` rule is missing, or points to the wrong Service | `$K describe ingress weather-nginx` |
| `kubectl apply` of an Ingress fails with an error mentioning a **webhook** | the admission webhook rejected the rule, or the controller isn't ready yet | read the message: usually a rule error; retry once the controller is `Running` |
| Gateway `PROGRAMMED False` / no `weather-gateway-nginx` pod | GatewayClass not accepted, or controller/CRD version mismatch | `$KC get gatewayclass`; compare bundle versions (§9.2) |
| HTTPRoute `Accepted=False` | hostname not covered by the listener, or route in a namespace the Gateway doesn't allow | §9.4 table |
| HTTPRoute `ResolvedRefs=False` | a `backendRefs` Service name or port is wrong | `$K get svc` |
| frontend pods restart when the backend has problems | probes on `/health` | probe `/` (§3.3) |
| `OOMKilled`, exit code 137, restarts | memory limit too low | `$K top pods`; raise the limit (§11) |
| backend target missing in Prometheus | Service has no `app: backend` label, or ServiceMonitor ignored | §13.4; `serviceMonitorSelectorNilUsesHelmValues: false` |
| error that the kind `ServiceMonitor` is unknown | monitoring stack not installed yet | §13.4 ordering pitfall |
| four targets *down*: etcd, scheduler, controller-manager, kube-proxy | chart defaults on k3s | disable them (§13.2) |
| Loki pod `Pending` / node memory full after installing Loki | memcached caches enabled (default) | `chunksCache`/`resultsCache: enabled: false` (§12.1) |
| No logs in Grafana | Alloy not running, or wrong Loki URL | `$KC -n monitoring logs deploy/alloy`; datasource URL `http://loki-gateway.monitoring.svc.cluster.local` |
| Grafana login fails | password is the one in Secret `grafana-admin`, created before install | §13.6 |
| dashboard doesn't appear | ConfigMap lacks the label `grafana_dashboard: "1"` | `$K get cm --show-labels` |
| HPA shows `cpu: <unknown>/70%` | no metrics-server, or the pods have no CPU request | `$KC top nodes`; set `resources.requests.cpu` (§14) |
| HPA pod count jumps back to 2 after `kubectl apply` | the Deployment file still sets `replicas:` | remove `replicas:` once an HPA owns the Deployment (§14.2) |
| HPA stays at `maxReplicas`, CPU above target | the load is more than the ceiling allows | raise `maxReplicas`, add nodes, or make requests cheaper (§14.3) |
| workflow: `Unable to connect to the server` | `KUBE_CONFIG` secret empty or truncated | set it again from the file (§17.3) |
| workflow: `... is forbidden: User "system:serviceaccount:weather:github-deployer" cannot ...` | the Role doesn't allow that verb/resource, or wrong namespace | `K8S_NAMESPACE`; `$D auth can-i …` (§17.2) |
| workflow: `rollout status` times out | new pods never become ready (bad image tag, failing probe) | `$K get pods`; `$K describe pod`; the workflow rolls back by itself |
| `/health` reports a version that isn't running | someone re-applied the YAML after CI deployed | one owner for the image tag (§17.5 pitfall) |
| one or two requests fail during every rollout | pods stop before the Ingress controller drops them | `preStop: sleep` (§17.4) |
| blue/green switch has no effect | `backend-live`'s selector doesn't match the pod labels | `$K get endpointslices -l kubernetes.io/service-name=backend-live` |
| canary gets ~0 % or ~100 % | weights reversed, or the HTTPRoute isn't attached | `$K describe httproute weather-canary`; `Accepted=True` |
| `helm uninstall` done, but `kubectl get crd` still lists them | Helm never deletes CRDs | delete by group (§19) |

## Next

[Lesson 21 — Zabbix Monitoring System](../21-zabbix-monitoring/): server, proxy, Linux and Windows agents, and custom metrics with `zabbix_sender`, on a plain VM.
