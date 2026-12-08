# 23 — CI/CD with GitOps: Argo CD and Argo Rollouts

> Lessons 14–22 built pipelines that **push** a release into its target:
> CodePipeline, GitHub Actions and Jenkins all held credentials to the
> servers or the cluster and ran the deploy commands themselves. This
> lesson splits the pipeline in two. **CI** (GitHub Actions) builds the
> images and writes the new version into Git — nothing more. **CD** is
> **Argo CD**, running *inside* the cluster: it watches the Git repository
> and makes the cluster match it. That is **GitOps**. On top of it,
> **Argo Rollouts** releases the backend as a **canary** that Prometheus
> checks before a person promotes it, and Argo CD also installs the
> **server monitoring** (Prometheus, node-exporter, Grafana) — from Git,
> like everything else.

> **Verification status:** run end to end on 2026-12-07 (all times UTC)
> on the class k3s cluster (`143.14.22.130`, single node, k3s v1.36.2):
> Argo CD **v3.6.4**, Argo Rollouts **v1.10.2** (chart 2.43.12),
> kube-prometheus-stack chart **94.5.0**, GitHub Actions with GHCR. Every
> step below was run as written; the outputs and timings are from those
> runs, and the **screenshots** were taken in Chrome on the same screens.
> Verified: 5 CI runs, 8 Argo CD syncs, self-heal, a Git rollback, 4
> canary releases (analysis passed every time), promote, abort and retry,
> and the end-to-end test of lesson 20 (6/6). The clean-up (§12) was run on
> 2026-12-08.

**Contents**

| Part | Sections |
|---|---|
| Concepts | [1 CI/CD pipelines: an overview](#1-cicd-pipelines-an-overview) · [2 Where Terraform fits](#2-where-terraform-fits) · [3 Lab layout](#3-lab-layout) |
| Build it | [4 Install Argo CD](#4-install-argo-cd) · [5 CI: build, push, commit](#5-ci-build-push-commit) · [6 CD: Argo CD Applications](#6-cd-argo-cd-applications) |
| Operate it | [7 Updating pipeline configurations](#7-updating-pipeline-configurations) · [8 Roll back with Git](#8-roll-back-with-git) · [9 Basic server monitoring](#9-basic-server-monitoring) · [10 Progressive delivery: Argo Rollouts](#10-progressive-delivery-argo-rollouts) |
| Finish | [11 Security checklist](#11-security-checklist) · [12 Clean up](#12-clean-up) · [If it breaks](#if-it-breaks) |

```text
23-argocd-gitops/
├── README.md
├── images/                            screenshots
├── argocd/
│   ├── install/
│   │   ├── kustomization.yaml         §4  Argo CD v3.6.4 + two settings for this cluster
│   │   └── ingress.yaml               §4  https://argocd.<IP>.nip.io
│   ├── root.yaml                      §6  the ONE Application applied by hand ("app of apps")
│   └── apps/                          §6  every other Application - add a file, get an app
│       ├── weather.yaml               §6  the three-tier app
│       ├── monitoring.yaml            §9  Prometheus + node-exporter + Grafana (Helm chart)
│       └── argo-rollouts.yaml         §10 the Rollouts controller (Helm chart)
└── k8s/app/                           §6  the three-tier app, as Argo CD applies it
    ├── kustomization.yaml             image tags (CI changes them), migrations, version
    ├── ingress.yaml
    ├── postgres/                      StatefulSet, Service, ConfigMap, migration Job (a sync hook)
    ├── backend/                       Rollout (canary), AnalysisTemplate, ServiceMonitor, ...
    └── frontend/                      Deployment, Service

.github/workflows/gitops-build.yml     §5  CI: build -> push to GHCR -> commit the tag
```

---

## 1. CI/CD pipelines: an overview

### 1.1 CI, continuous delivery, continuous deployment

A **pipeline** is the path a change takes from a developer's commit to
users. Three terms describe how far it goes on its own:

| Term | What happens on every commit | Who decides "go live" |
|---|---|---|
| **Continuous Integration (CI)** | build, test, package (an image) | — it stops at an artifact |
| **Continuous Delivery** | CI + the release is *ready* to deploy at any moment | a person presses a button |
| **Continuous Deployment** | CI + the release goes to production automatically | nobody — the tests do |

The stages every pipeline in this course has had:

```mermaid
flowchart LR
  C[Commit<br/>to Git] --> B[Build<br/>images]
  B --> T[Test<br/>lint, unit]
  T --> P[Publish<br/>to a registry]
  P --> D[Deploy<br/>to an environment]
  D --> V[Verify<br/>smoke test, metrics]
  V -->|bad| R[Roll back]
  subgraph CI[" CI "]
    B
    T
    P
  end
  subgraph CD[" CD "]
    D
    V
    R
  end
```

This lesson's pipeline is **continuous deployment with a gate**: every
commit to the app is built and deployed by itself, but the backend's new
version first serves only half the pods, is checked by Prometheus, and
waits for a person before it takes over (§10).

### 1.2 Push vs pull: who runs the deploy?

In every pipeline so far, the **CI system pushed** the release: it held a
kubeconfig, an SSH key or AWS credentials, and ran `kubectl`, `ssh` or
`aws` against production. In **GitOps** the direction flips: an agent
**inside** the cluster **pulls** the desired state from Git and applies
it.

```mermaid
flowchart LR
  subgraph PUSH[" Push (lessons 14-22) "]
    direction LR
    G1[Git] --> CI1[CI server<br/>holds cluster credentials]
    CI1 -->|kubectl apply / ssh| K1[(Cluster)]
  end
  subgraph PULL[" Pull = GitOps (this lesson) "]
    direction LR
    CI2[CI server<br/>no cluster credentials] -->|commit new tag| G2[Git]
    A2[Argo CD<br/>inside the cluster] -->|watch| G2
    A2 -->|apply| K2[(Cluster)]
  end
```

| | Push (Jenkins in lesson 22) | Pull (Argo CD) |
|---|---|---|
| Cluster credentials live in | the CI system | the cluster only |
| What's running = | whatever the last pipeline run did | what Git says, always |
| Someone runs `kubectl edit` by hand | stays changed until the next deploy | Argo CD notices and can undo it (§7.1) |
| Roll back | re-run an old build | `git revert` (§8) |
| Audit trail | pipeline logs | Git history: who, what, when, why |
| Firewall | CI must reach the cluster's API | the cluster only needs to reach Git |

### 1.3 The four GitOps principles

1. **Declarative** — the whole system is described as YAML, not as steps.
2. **Versioned** — that YAML lives in Git, so every change has a commit.
3. **Pulled automatically** — an agent fetches it; nobody pushes.
4. **Continuously reconciled** — the agent keeps comparing the cluster
   with Git and corrects any difference ("drift").

### 1.4 The pipelines of this course, side by side

| Lesson | CI | CD (who deploys) | Target |
|---|---|---|---|
| 14 | CodeBuild | CodePipeline → CodeDeploy | EC2 Auto Scaling group |
| 15–16 | GitHub Actions | GitHub Actions (rolling, blue/green) | EC2 Auto Scaling groups |
| 18 | GitHub Actions | GitHub Actions over SSM | Docker Compose on EC2 |
| 20 | GitHub Actions | GitHub Actions (`kubectl set image`) | Kubernetes |
| 22 | Jenkins | Jenkins (`kubectl apply`) | Kubernetes |
| **23** | **GitHub Actions** | **Argo CD (+ Argo Rollouts)** | **Kubernetes** |

---

## 2. Where Terraform fits

Lessons 01–16 deployed everything with Terraform, and a Terraform
`kubernetes` / `helm` provider *can* create Deployments and Helm releases
too. For what runs **inside** a cluster, this course uses Argo CD
instead, and so do most teams. The usual split:

| Layer | Examples | Tool | Why |
|---|---|---|---|
| Infrastructure | VPC, subnets, the VMs or EKS/AKS cluster, DNS, IAM | **Terraform** | changes rarely; needs cloud credentials; `plan` before `apply` |
| Cluster bootstrap | install Argo CD itself, apply the root Application | Terraform *or* one `kubectl apply` (§4, §6) | done once per cluster |
| Workloads | the app, monitoring, controllers | **Argo CD** | changes many times a day; continuous reconcile; no state file |

What goes wrong when Terraform manages in-cluster objects: its state file
only knows what *it* last applied, so it doesn't see a `kubectl edit`
until the next `terraform plan`; every app release becomes a `terraform
apply` with cloud-level credentials; and a change in a chart's CRDs can
force a replace of the release. Argo CD reconciles continuously and needs
no credentials outside the cluster.

> On a real platform, Terraform's last step is often "install Argo CD and
> apply the root Application" — after that, Git and Argo CD take over.
> Here the cluster already exists (lesson 19), so §4 and §6 do those two
> steps with `kubectl`.

---

## 3. Lab layout

```mermaid
flowchart LR
  dev([Developer]) -->|git push| repo[(GitHub repo<br/>three-tier-terraform)]
  repo -->|on push to frontend/ or backend/| gha[GitHub Actions<br/>gitops-build.yml]
  gha -->|docker push| ghcr[(ghcr.io<br/>three-tier-backend<br/>three-tier-frontend)]
  gha -->|commit new tag to<br/>k8s/app/kustomization.yaml| repo
  subgraph k3s[" k3s cluster - 143.14.22.130 "]
    argo[Argo CD<br/>ns argocd] -->|apply| weather[weather app<br/>ns weather]
    argo -->|apply| mon[monitoring<br/>ns monitoring]
    argo -->|apply| ro[Argo Rollouts<br/>ns argo-rollouts]
    ro -->|canary steps| weather
    ro -->|analysis query| mon
    mon -->|scrape| weather
  end
  argo -->|poll every ~3 min| repo
  weather -->|pull images| ghcr
  traefik[Traefik + Let's Encrypt] --> argo
  traefik --> weather
  traefik --> mon
  user([Browser]) --> traefik
```

| What | Where | URL |
|---|---|---|
| Argo CD web console + API | namespace `argocd` | `https://argocd.143.14.22.130.nip.io` |
| The app | namespace `weather` | `https://weather.143.14.22.130.nip.io` |
| Grafana | namespace `monitoring` | `https://grafana.143.14.22.130.nip.io` |
| Argo Rollouts dashboard | namespace `argo-rollouts` | port-forward only (§10.5) |
| Images | GitHub Container Registry | `ghcr.io/ashikmostofatonmoy/three-tier-{backend,frontend}` |

All three sites go through the cluster's Traefik on 443 — no new
firewall ports. The node needs ~2 GB of free memory for this lesson
(roughly: Argo CD ~470 MiB, monitoring ~1.2 GiB, Rollouts ~80 MiB).

> **Your own copy.** The files point at this course's repository and IP.
> In a fork, change: `repoURL` in `argocd/root.yaml` and
> `argocd/apps/weather.yaml`; `newName` (your GitHub user, **lowercase**)
> in `k8s/app/kustomization.yaml`; and the `143.14.22.130` hostnames in
> the three Ingress definitions.

### 3.0 Shell setup

Every `kubectl` command names the cluster explicitly, so a different
current context can never be hit by mistake (lesson 19 §0):

```bash
alias k='kubectl --context k3s-dev'
```

The commands below are written out in full.

---

## 4. Install Argo CD

### 4.1 Install from the official manifest

Argo CD publishes one YAML file per release with everything in it: CRDs
(`Application`, `AppProject`, `ApplicationSet`), the controllers, Redis,
the API/web server and Dex (single sign-on). We don't download and edit
it — [`argocd/install/kustomization.yaml`](argocd/install/kustomization.yaml)
points at the pinned release and patches two settings:

```yaml
resources:
  - https://raw.githubusercontent.com/argoproj/argo-cd/v3.6.4/manifests/install.yaml
  - ingress.yaml
patches:
  - target: { kind: ConfigMap, name: argocd-cmd-params-cm }
    patch: |-
      - op: add
        path: /data
        value:
          server.insecure: "true"          # Traefik does HTTPS, argocd-server plain HTTP
  - target: { kind: ConfigMap, name: argocd-cm }
    patch: |-
      - op: add
        path: /data
        value:
          kustomize.buildOptions: --load-restrictor LoadRestrictionsNone   # §6.3
```

| Component | What it does |
|---|---|
| `argocd-repo-server` | clones Git / fetches Helm charts and renders them to plain YAML (kustomize, helm template) |
| `argocd-application-controller` | compares rendered YAML with the cluster; syncs; computes health |
| `argocd-server` | web console, API, the CLI's endpoint |
| `argocd-redis` | cache |
| `argocd-applicationset-controller` | generates many Applications from a template (not used here) |
| `argocd-dex-server` | SSO (GitHub, OIDC...) — not used here |
| `argocd-notifications-controller` | Slack/email on sync events — not used here |

Install (the CRDs are too big for a normal client-side apply, hence
`--server-side`):

```bash
kubectl --context k3s-dev create namespace argocd
kubectl --context k3s-dev apply -k 23-argocd-gitops/argocd/install --server-side --force-conflicts
kubectl --context k3s-dev -n argocd rollout status deploy --timeout=300s
kubectl --context k3s-dev -n argocd get pods
```

```text
NAME                                               READY   STATUS    RESTARTS   AGE
argocd-application-controller-0                    1/1     Running   0          46s
argocd-applicationset-controller-5d5dbcd49-x7mx4   1/1     Running   0          47s
argocd-dex-server-6cb7b4cd5b-vjwhc                 1/1     Running   0          47s
argocd-notifications-controller-7cf64f44cc-qrgsv   1/1     Running   0          47s
argocd-redis-5b746b45b-qv5cb                       1/1     Running   0          46s
argocd-repo-server-697c686bf8-gzbth                1/1     Running   0          46s
argocd-server-f4476b5d7-gsk7h                      1/1     Running   0          46s
```

Expect every pod to be Running within about a minute.

### 4.2 The web console

[`argocd/install/ingress.yaml`](argocd/install/ingress.yaml) is the same
pattern as the app's Ingress in lessons 20 and 22: host
`argocd.143.14.22.130.nip.io`, Traefik, and a Let's Encrypt certificate
from cert-manager (`letsencrypt-prod`). The certificate should
be Ready within a minute or so:

```bash
kubectl --context k3s-dev -n argocd get certificate
```

```text
NAME                       READY   SECRET                     AGE
argocd-server-tls-public   True    argocd-server-tls-public   54s
```

The first password of user `admin` is generated at install time:

```bash
kubectl --context k3s-dev -n argocd get secret argocd-initial-admin-secret \
  -o jsonpath='{.data.password}' | base64 -d; echo
```

![Argo CD sign-in page](images/03-argocd-login.png)

Sign in as `admin` with that password. Change it right away (§11):
**User Info → Update Password**.

### 4.3 The CLI

Install the `argocd` CLI from the release page
(`https://github.com/argoproj/argo-cd/releases/tag/v3.6.4`):

```bash
# Linux
curl -sSL -o /usr/local/bin/argocd \
  https://github.com/argoproj/argo-cd/releases/download/v3.6.4/argocd-linux-amd64
chmod +x /usr/local/bin/argocd
# Windows: download argocd-windows-amd64.exe from the same page, rename it argocd.exe, put it on PATH
```

Log in through the same URL. `--grpc-web` makes the CLI speak gRPC
inside normal HTTPS requests, which Traefik passes through like any
web page:

```bash
argocd login argocd.143.14.22.130.nip.io --grpc-web --username admin
argocd version --grpc-web
```

```text
argocd: v3.0.12+ed1e239
argocd-server: v3.6.4
```

(A CLI a few minor versions older than the server, as here, still runs
every command in this lesson. Install the matching v3.6.4 when you can.)

> **Common pitfall: `argocd login` hangs or fails with a TLS or HTTP/2
> error.** Without `--grpc-web` the CLI uses raw gRPC (HTTP/2), which
> needs end-to-end HTTP/2 through the proxy. Add `--grpc-web` to the
> login and every other command, or set `ARGOCD_OPTS=--grpc-web` once.

---

## 5. CI: build, push, commit

### 5.1 The workflow

[`.github/workflows/gitops-build.yml`](../.github/workflows/gitops-build.yml)
is lesson 20's `k8s-deploy.yml` with every cluster step removed and one
step added — **commit the new tag**:

```mermaid
flowchart LR
  A[checkout] --> B[tag = short SHA]
  B --> C[login to ghcr.io<br/>with GITHUB_TOKEN]
  C --> D[build + push<br/>backend:TAG]
  D --> E[build + push<br/>frontend:TAG]
  E --> F[yq: write TAG into<br/>k8s/app/kustomization.yaml]
  F --> G[git commit<br/>'deploy: weather TAG'<br/>git push]
```

The parts that are new compared with lesson 20:

```yaml
on:
  workflow_dispatch:
  push:
    branches: [main]
    paths: ["frontend/**", "backend/**", ".github/workflows/gitops-build.yml"]

permissions:
  contents: write   # commit the new tag
  packages: write   # push to ghcr.io

concurrency:
  group: gitops-build          # two runs at once would race to commit the tag
  cancel-in-progress: false
```

```yaml
      - name: Write the new tag into the manifests
        env:
          TAG: ${{ steps.v.outputs.tag }}
        run: |
          yq -i '(.images[] | select(.name == "three-tier-backend" or .name == "three-tier-frontend")).newTag = strenv(TAG)' "$KUSTOMIZATION"
          git diff

      - name: Commit and push the tag
        run: |
          git config user.name "github-actions[bot]"
          git config user.email "41898282+github-actions[bot]@users.noreply.github.com"
          git add "$KUSTOMIZATION"
          git diff --cached --quiet && { echo "tag unchanged, nothing to commit"; exit 0; }
          git commit -m "deploy: weather ${{ steps.v.outputs.tag }}"
          for i in 1 2 3; do
            git pull --rebase origin main && git push origin HEAD:main && exit 0
            sleep 5
          done
          exit 1
```

Why each choice:

- **No secrets at all.** `GITHUB_TOKEN` is created for every run. With
  `packages: write` it can push to this repository's GHCR packages, with
  `contents: write` it can push a commit. Compare lesson 20, which needed
  a Docker Hub token and a kubeconfig as repository secrets.
- **The tag is the commit's short SHA**, so every image can be traced
  back to its source, and the deploy commit says which one it deploys.
- **`yq`, not `kustomize edit set image`.** Both are preinstalled on
  GitHub's runners, but `kustomize edit` rewrites the whole file and
  drops every comment. `yq -i` changes only the two `newTag` values.
- **No endless loop.** A commit pushed with `GITHUB_TOKEN` never starts
  another workflow run (GitHub's rule), and the bot only touches
  `23-argocd-gitops/`, which isn't in `paths:` anyway.
- **Retry with rebase.** If someone pushed to `main` during the build,
  the first `git push` is rejected; `pull --rebase` puts the deploy
  commit on top and tries again.

### 5.2 GHCR: no pull secret needed

The images go to `ghcr.io/<owner>/three-tier-backend` and
`...-frontend`. The `org.opencontainers.image.source` label links each
package to the repository. Because the repository is **public**, the
packages were public as well, and k3s pulls them without credentials.
Checked anonymously — no token of ours, the registry hands out an
anonymous one:

```bash
T=$(curl -s "https://ghcr.io/token?scope=repository:ashikmostofatonmoy/three-tier-backend:pull" | jq -r .token)
curl -s -o /dev/null -w "%{http_code}\n" -H "Authorization: Bearer $T" \
  -H "Accept: application/vnd.oci.image.index.v1+json" \
  https://ghcr.io/v2/ashikmostofatonmoy/three-tier-backend/manifests/00dfda5
```

```text
200
```

> **Common pitfall: `ImagePullBackOff` with `denied` or `unauthorized`
> from ghcr.io.** The package is private (a private repository, or the
> package's visibility was changed). Either make it public on GitHub
> (**your profile → Packages → the package → Package settings → Change
> visibility**) or create a `docker-registry` Secret with a token that
> has `read:packages` and add `imagePullSecrets` to the pods (the comment
> in `backend/rollout.yaml` shows where).

> **Common pitfall: `repository name must be lowercase`.** GHCR image
> names must be lowercase, GitHub user names may not be
> (`ashikMostofaTonmoy`). The workflow lowercases the owner
> (`${GITHUB_REPOSITORY_OWNER,,}`); `newName` in `kustomization.yaml` is
> written in lowercase.

### 5.3 The first run

Pushing the workflow file starts it (the file is in its own `paths:`).
The first run takes a bit over a minute (empty build cache); later runs
reuse the cache and finish in under a minute.

![GitOps build runs in GitHub Actions](images/01-actions-runs.png)

![One run of the GitOps build workflow](images/02-actions-run.png)

What it left in Git — the bot's commit on `main`:

```bash
git pull
git log --oneline -2
git show HEAD -- 23-argocd-gitops/k8s/app/kustomization.yaml
```

```text
e6b53e9 deploy: weather 00dfda5
00dfda5 feat(lesson 23): Argo CD install, weather Application, GitOps build workflow
```

```diff
   - name: three-tier-backend
     newName: ghcr.io/ashikmostofatonmoy/three-tier-backend
-    newTag: bootstrap
+    newTag: 00dfda5
   - name: three-tier-frontend
     newName: ghcr.io/ashikmostofatonmoy/three-tier-frontend
-    newTag: bootstrap
+    newTag: 00dfda5
```

> The tag in Git started as a placeholder, `bootstrap`; that image
> doesn't exist. Run CI once **before** §6, so Argo CD's first sync
> already finds real images.

---

## 6. CD: Argo CD Applications

### 6.1 The one secret that isn't in Git

Git is public; the database password must not be in it. It's created
once from the command line, exactly like lessons 19 and 22, and Argo CD
never touches it (it only manages what's in Git):

```bash
kubectl --context k3s-dev create namespace weather
kubectl --context k3s-dev -n weather create secret generic postgres-secret \
  --from-literal=POSTGRES_PASSWORD="$(openssl rand -base64 24 | tr -d '/+=')"
```

> In a larger setup the secret goes into Git **encrypted**, with Sealed
> Secrets or SOPS, or comes from a vault through the External Secrets
> Operator. Both work with Argo CD; they're out of scope here.

### 6.2 The Application, and the app of apps

An **Application** is Argo CD's unit of work: *"render this path of this
repository at this revision, and make that namespace of that cluster
match it."* [`argocd/apps/weather.yaml`](argocd/apps/weather.yaml), as
first committed:

```yaml
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: weather
  namespace: argocd
spec:
  project: default
  source:
    repoURL: https://github.com/ashikMostofaTonmoy/three-tier-terraform.git
    targetRevision: main                 # a branch, a tag or a commit
    path: 23-argocd-gitops/k8s/app       # has a kustomization.yaml -> kustomize build
  destination:
    server: https://kubernetes.default.svc   # this cluster
    namespace: weather
  syncPolicy:
    syncOptions:
      - CreateNamespace=true
```

No `automated:` yet: Argo CD **shows** differences but applies them only
when told to (§7.1 changes this).

You *could* `kubectl apply` this file — but then changing it later
would again need `kubectl`. Instead, only **one** Application is ever
applied by hand, [`argocd/root.yaml`](argocd/root.yaml). Its source is
the folder `argocd/apps/`, so the Applications themselves come from Git:

```mermaid
flowchart TD
  root["root<br/>(applied once by hand)<br/>source: argocd/apps/"] --> w["weather<br/>source: k8s/app/"]
  root --> m["monitoring<br/>source: Helm chart kube-prometheus-stack"]
  root --> r["argo-rollouts<br/>source: Helm chart argo-rollouts"]
  w --> wr[Postgres, backend Rollout,<br/>frontend, Ingress, ...]
  m --> mr[Prometheus, node-exporter,<br/>Grafana, ...]
  r --> rr[Rollouts controller,<br/>dashboard, CRDs]
```

```yaml
# argocd/root.yaml
spec:
  source:
    repoURL: https://github.com/ashikMostofaTonmoy/three-tier-terraform.git
    targetRevision: main
    path: 23-argocd-gitops/argocd/apps
  destination:
    server: https://kubernetes.default.svc
    namespace: argocd
  syncPolicy:
    automated:
      prune: true     # an Application file deleted from Git -> Application deleted
      selfHeal: true
```

```bash
kubectl --context k3s-dev apply -f 23-argocd-gitops/argocd/root.yaml
kubectl --context k3s-dev -n argocd get applications
```

```text
NAME      SYNC STATUS   HEALTH STATUS
root      Synced        Healthy
weather   OutOfSync     Missing
```

`root` synced at once and created `weather`. `weather` is **OutOfSync**
(Git has objects the cluster doesn't) and **Missing** (none of them
exist yet). From now on, adding an app to the cluster = adding a file to
`argocd/apps/` and pushing — §9 and §10 do exactly that.

### 6.3 What `k8s/app/` contains

The same app as lessons 19, 20 and 22 — Postgres, migrations, backend,
frontend, Ingress — with four changes for GitOps:

**1. Image tags come from `kustomization.yaml`**, the only file CI edits:

```yaml
images:
  - name: three-tier-backend
    newName: ghcr.io/ashikmostofatonmoy/three-tier-backend
    newTag: 00dfda5
  - name: three-tier-frontend
    newName: ghcr.io/ashikmostofatonmoy/three-tier-frontend
    newTag: 00dfda5
```

**2. `/health` reports that tag, without CI touching a second place.** A
kustomize `replacements` rule copies the backend image's tag into the
pod's `APP_VERSION` variable:

```yaml
replacements:
  - source:
      kind: Rollout
      name: backend
      fieldPath: spec.template.spec.containers.[name=backend].image
      options: {delimiter: ":", index: 1}     # the part after ":"
    targets:
      - select: {kind: Rollout, name: backend}
        fieldPaths:
          - spec.template.spec.containers.[name=backend].env.[name=APP_VERSION].value
```

(The backend is a `Rollout` from §10 on. Before that it was a
`Deployment`, and the version went into a shared ConfigMap — which broke
during an abort, §10.4 pitfall.)

**3. The SQL migrations come straight from `database/migrations/`.**
Lesson 22's Jenkinsfile created that ConfigMap with `kubectl create
configmap --from-file`. Argo CD runs no such command — everything must
come out of the render. A `configMapGenerator` does it:

```yaml
configMapGenerator:
  - name: db-migrations
    files:
      - ../../../database/migrations/001_create_search_history.sql
```

The generated name gets a hash of the content (`db-migrations-5t8dk6fbdf`)
and kustomize rewrites the Job's reference to it — new SQL, new name, so
the Job always mounts the matching version.

> **Common pitfall: `security; file '.../database/migrations/...' is not
> in or below '.../k8s/app'`.** By default kustomize refuses files
> outside the kustomization's folder. That's why §4.1 sets
> `kustomize.buildOptions: --load-restrictor LoadRestrictionsNone` in
> `argocd-cm` — Argo CD then renders like
> `kubectl kustomize --load-restrictor LoadRestrictionsNone 23-argocd-gitops/k8s/app`.

**4. Order: sync waves and a sync hook.** A plain `kubectl apply` sends
everything at once. Argo CD applies in **waves** (annotation
`argocd.argoproj.io/sync-wave`, default 0) and waits until each wave is
**healthy** before the next:

```mermaid
flowchart LR
  w0["Wave 0<br/>ConfigMaps, Services,<br/>Postgres StatefulSet, Ingress"] -->|healthy| w1["Wave 1 - Sync hook<br/>Job db-migrate<br/>(deleted and re-created<br/>on every sync)"]
  w1 -->|Job succeeded| w2["Wave 2<br/>backend, frontend"]
```

```yaml
# postgres/migrate-job.yaml
metadata:
  name: db-migrate
  annotations:
    argocd.argoproj.io/hook: Sync
    argocd.argoproj.io/hook-delete-policy: BeforeHookCreation
    argocd.argoproj.io/sync-wave: "1"
```

A Job can't be changed after it's created (lesson 22 deleted it before
every deploy for that reason). As a **hook**, Argo CD does the same on
its own: `BeforeHookCreation` deletes the previous Job right before
creating the new one, so the migrations run on every sync and the last
run's logs stay readable until the next.

### 6.4 The first sync

Look at the difference first, then sync — from the CLI here, or the
**SYNC** button in the web console:

```bash
argocd app diff weather --grpc-web | head
argocd app sync weather --grpc-web
```

```text
Sync Status:        Synced to main (e6b53e9)
Health Status:      Progressing (Caused by apps/Deployment:weather/backend, apps/Deployment:weather/frontend)

Operation:          Sync
Phase:              Succeeded
Duration:           16s
Message:            successfully synced (all tasks run)

GROUP              KIND         NAMESPACE  NAME                      STATUS     HEALTH       HOOK  MESSAGE
                   ConfigMap    weather    backend-config            Synced                        configmap/backend-config created
                   ConfigMap    weather    db-migrations-5t8dk6fbdf  Synced                        configmap/db-migrations-5t8dk6fbdf created
                   ConfigMap    weather    postgres-config           Synced                        configmap/postgres-config created
                   Service      weather    postgres                  Synced     Healthy            service/postgres created
                   Service      weather    backend                   Synced     Healthy            service/backend created
                   Service      weather    frontend                  Synced     Healthy            service/frontend created
apps               StatefulSet  weather    postgres                  Synced     Healthy            partitioned roll out complete: 1 new pods have been updated...
networking.k8s.io  Ingress      weather    weather                   Synced     Healthy            ingress.networking.k8s.io/weather created
batch              Job          weather    db-migrate                Succeeded  Synced       Sync  Reached expected number of succeeded pods
apps               Deployment   weather    backend                   Synced     Progressing        deployment.apps/backend created
apps               Deployment   weather    frontend                  Synced     Progressing        deployment.apps/frontend created
```

The order of the table is the order of the waves: Postgres healthy →
the migration hook succeeded → backend and frontend. Then the app
itself, and lesson 20's end-to-end test:

```bash
curl -s https://weather.143.14.22.130.nip.io/health; echo
bash 20-kubernetes-frontend-ingress/k8s/e2e-test.sh https://weather.143.14.22.130.nip.io
```

```text
{"status":"ok","version":"00dfda5"}
PASS  page loads (frontend)
PASS  JavaScript bundle /assets/index-DFLaljSh.js
PASS  backend /health
PASS  forecast via backend -> Open-Meteo
PASS  history contains e2e-140810 (Postgres write + read)
PASS  unknown path is the SPA, not an error
```

The version is the tag CI wrote into Git. The web console's tree view
shows every object the Application owns, down to the pods:

![The weather Application's resource tree](images/06-weather-tree.png)

---

## 7. Updating pipeline configurations

A pipeline here has two configurations, and **both live in Git**:

| Configuration | File | Changing it = |
|---|---|---|
| How CI builds | `.github/workflows/gitops-build.yml` | a commit; the workflow runs with the new version on its next trigger |
| How CD deploys | `23-argocd-gitops/argocd/apps/*.yaml` | a commit; the `root` Application applies it |

### 7.1 Change the deploy policy: auto-sync, prune, self-heal

The `weather` Application from §6.2 needed a manual sync. The commit
that changed that, in `argocd/apps/weather.yaml`:

```diff
   syncPolicy:
+    # Sync on its own when main changes (polled every ~3 minutes), delete
+    # what was removed from Git, and undo changes made by hand (§7.1).
+    automated:
+      prune: true
+      selfHeal: true
     syncOptions:
       - CreateNamespace=true
```

| Setting | Without it | With it |
|---|---|---|
| `automated` | a change in Git makes the app OutOfSync; someone presses Sync | Argo CD syncs by itself |
| `prune: true` | an object deleted from Git stays in the cluster | it's deleted from the cluster too |
| `selfHeal: true` | a `kubectl edit` / `scale` stays until the next Git change | Argo CD puts it back within seconds |

Pushed, and `root` updated the `weather` Application. Then a deliberate
**drift** — someone scales the frontend by hand:

```bash
date -u +%T; kubectl --context k3s-dev -n weather scale deploy/frontend --replicas=5
# wait until replicas is 2 again
date -u +%T; kubectl --context k3s-dev -n weather get deploy frontend
```

```text
14:09:05
deployment.apps/frontend scaled
14:09:06
NAME       READY   UP-TO-DATE   AVAILABLE   AGE
frontend   2/2     2            2           87s
```

Back to 2 replicas within a second or two: Git says 2. To change the
replica count, change it in Git.

> **Common pitfall: "my `kubectl edit` keeps getting reverted".** That's
> self-heal doing its job. In an emergency, either commit the change, or
> turn off auto-sync for that app first (**APP DETAILS → SYNC POLICY →
> Disable Auto-Sync** — and remember to turn it back on).

### 7.2 Change the CI workflow

The workflow is code in the same repository, so it's changed the same
way: edit, commit, push. A real example from this lesson — the first
runs warned that `actions/checkout@v4` and the `docker/*` actions still
used Node.js 20. The fix, one commit:

```diff
-      - uses: actions/checkout@v4
+      - uses: actions/checkout@v7
-      - uses: docker/login-action@v3
+      - uses: docker/login-action@v4
-      - uses: docker/setup-buildx-action@v3
+      - uses: docker/setup-buildx-action@v4
-        uses: docker/build-push-action@v6
+        uses: docker/build-push-action@v7
```

Because the workflow file is in its own `paths:` filter, that push
starts a run with the new versions straight away: all steps green, no
deprecation warning, and — since it builds from a new commit — a new
release, which goes through the canary of §10.

Other common changes, and what each does:

| Change | Where | Effect |
|---|---|---|
| Deploy only on a tag, not every push | `on: push: tags: ["v*"]` | releases become deliberate |
| Run tests before the build | a step before "Build and push" | a failing test means no image, no commit, no deploy |
| Deploy to staging first | a second kustomization (e.g. `k8s/overlays/staging`) and a second Application; CI commits to staging, a person merges to production | two environments, same images |
| A person approves before deploy | a GitHub **environment** with required reviewers on the commit job | CD waits for an approval in GitHub |
| Faster detection than polling | a GitHub **webhook** to `https://argocd.<IP>.nip.io/api/webhook` | Argo CD syncs within seconds of the push (§7.3) |

### 7.3 The whole loop, step by step

```mermaid
sequenceDiagram
  autonumber
  participant Dev as Developer
  participant GH as GitHub (repo)
  participant CI as GitHub Actions
  participant Reg as ghcr.io
  participant Argo as Argo CD
  participant K as k3s (weather)
  Dev->>GH: push (backend/ or frontend/ changed) / Run workflow
  GH->>CI: start gitops-build
  CI->>Reg: push backend:TAG, frontend:TAG
  CI->>GH: commit "deploy: weather TAG"
  loop every ~3 minutes
    Argo->>GH: anything new on main?
  end
  Argo->>K: sync - waves 0, 1 (migrations), 2
  K->>Reg: pull the new images
  Note over K: backend: canary steps (section 10)
```

What to expect after **Run workflow**:

| When | Event |
|---|---|
| start | workflow run starts |
| ~45 s later | run finished: images pushed, `deploy: weather <tag>` committed |
| up to ~3 min later | Argo CD notices the commit and starts the sync (polling) |
| ~1–2 min later | canary analysis passed; rollout paused for a person (§10.4) |

Most of the wait is Argo CD's **polling interval**: it
checks Git every 120 s (plus up to 60 s of jitter) by default. In class,
skip the wait with **REFRESH** in the web console or:

```bash
argocd app get weather --grpc-web --refresh
```

or set up the webhook from the table above.

---

## 8. Roll back with Git

Every deploy is a commit, so a rollback is a commit too: **`git revert`
the deploy commit.** Tested on a bad release, `20f4d82`:

```bash
git pull
git log --oneline -1          # 2f83e6f deploy: weather 20f4d82
git revert --no-edit HEAD
git push
argocd app get weather --grpc-web --refresh
```

```text
[main 7879b10] Revert "deploy: weather 20f4d82"
```

About 20 seconds after the refresh the backend is Healthy on the
previous version. Git history now tells the whole story — what was deployed,
that it was undone, by whom:

![Argo CD history of the weather app](images/09-history-and-rollback.png)

**HISTORY AND ROLLBACK** lists every sync with its commit. Argo CD's own
**Rollback** button re-applies an older entry, but only for apps
**without** auto-sync — with auto-sync on, Argo CD would sync back to
`main` right after. With GitOps the rule is simple: *if it's not in Git,
it isn't deployed* — so roll back in Git.

```bash
argocd app history weather --grpc-web
```

```text
ID      DATE                     REVISION
0       2026-12-07 14:07:41 UTC  main (e6b53e9)
1       2026-12-07 14:12:30 UTC  main (a449268)
2       2026-12-07 14:16:24 UTC  main (20f4d82)
3       2026-12-07 14:19:20 UTC  main (2f83e6f)
4       2026-12-07 14:21:30 UTC  main (7879b10)
5       2026-12-07 14:22:15 UTC  main (e1c50a5)
6       2026-12-07 14:24:52 UTC  main (e729008)
7       2026-12-07 14:32:34 UTC  main (81235fc)
```

(The CLI prints the time in the laptop's time zone; shown here in UTC.)

---

## 9. Basic server monitoring

Lesson 20 installed kube-prometheus-stack with `helm install`. Here
Argo CD installs it — one file in `argocd/apps/`,
[`monitoring.yaml`](argocd/apps/monitoring.yaml), whose source is the
**Helm chart** itself:

```yaml
spec:
  source:
    repoURL: https://prometheus-community.github.io/helm-charts
    chart: kube-prometheus-stack
    targetRevision: 94.5.0
    helm:
      releaseName: kps
      valuesObject:
        grafana:
          admin:
            existingSecret: grafana-admin   # created from the command line, never in Git
            userKey: admin-user
            passwordKey: admin-password
          ingress:
            enabled: true
            ingressClassName: traefik
            annotations:
              cert-manager.io/cluster-issuer: letsencrypt-prod
            hosts: [grafana.143.14.22.130.nip.io]
            tls:
              - hosts: [grafana.143.14.22.130.nip.io]
                secretName: grafana-tls
          defaultDashboardsTimezone: utc
        prometheus:
          prometheusSpec:
            retention: 3d
            serviceMonitorSelectorNilUsesHelmValues: false
            resources:
              requests: { cpu: 100m, memory: 400Mi }
              limits: { memory: 1Gi }
        alertmanager: { enabled: false }     # basic setup: metrics and dashboards
        kubeEtcd: { enabled: false }         # these four run inside the k3s process:
        kubeControllerManager: { enabled: false }
        kubeScheduler: { enabled: false }
        kubeProxy: { enabled: false }
  destination:
    server: https://kubernetes.default.svc
    namespace: monitoring
  syncPolicy:
    automated: { prune: true, selfHeal: true }
    syncOptions:
      - CreateNamespace=true
      - ServerSideApply=true    # the chart's CRDs are too big for a client-side apply
```

What "server monitoring" means here:

| Piece | Watches |
|---|---|
| **node-exporter** (a DaemonSet: one pod per node) | the **server**: CPU, load, memory, disk space and I/O, network, filesystems |
| **kube-state-metrics** | Kubernetes objects: desired vs ready replicas, restarts, pending pods |
| **Prometheus** | scrapes both (and the backend, §10.3) every 15–30 s, keeps 3 days |
| **Grafana** | dashboards, ready-made for all of the above |

The Grafana password, then the file, then push:

```bash
kubectl --context k3s-dev create namespace monitoring
kubectl --context k3s-dev -n monitoring create secret generic grafana-admin \
  --from-literal=admin-user=admin \
  --from-literal=admin-password="$(openssl rand -base64 18 | tr -d '/+=')"
git add 23-argocd-gitops/argocd/apps/monitoring.yaml && git commit -m "monitoring" && git push
```

`root` picked up the new file and created the `monitoring` Application;
it should be Healthy within a minute of the refresh:

```text
NAME                                                 READY   STATUS    RESTARTS   AGE
kps-grafana-c789f9df-hhqkr                           3/3     Running   0          62s
kps-kube-prometheus-stack-operator-d7c45d668-6fh8t   1/1     Running   0          62s
kps-kube-state-metrics-8566b6bb96-kghl6              1/1     Running   0          62s
kps-prometheus-node-exporter-qgq76                   1/1     Running   0          62s
prometheus-kps-kube-prometheus-stack-prometheus-0    2/2     Running   0          55s
```

![The monitoring Application in Argo CD](images/12-monitoring-app.png)

> **Common pitfall: the Application shows `metadata.annotations: Too
> long: must have at most 262144 bytes`.** A client-side apply stores
> the whole object in an annotation, and the Prometheus CRDs are bigger
> than that. `ServerSideApply=true` in `syncOptions` avoids it.

Open `https://grafana.143.14.22.130.nip.io`, user `admin`, password:

```bash
kubectl --context k3s-dev -n monitoring get secret grafana-admin \
  -o jsonpath='{.data.admin-password}' | base64 -d; echo
```

**Dashboards → Node Exporter / Nodes** — the server at a glance. The
spikes are the builds and rollouts of this lesson:

![Grafana: Node Exporter / Nodes dashboard for the class VM](images/13-grafana-node-exporter.png)

A few queries to try in **Explore** (Prometheus):

| Question | PromQL |
|---|---|
| CPU used, % | `100 * (1 - avg(rate(node_cpu_seconds_total{mode="idle"}[5m])))` |
| Memory used, % | `100 * (1 - node_memory_MemAvailable_bytes / node_memory_MemTotal_bytes)` |
| Root disk used, % | `100 * (1 - node_filesystem_avail_bytes{mountpoint="/"} / node_filesystem_size_bytes{mountpoint="/"})` |
| Pods restarting | `increase(kube_pod_container_status_restarts_total[1h]) > 0` |

---

## 10. Progressive delivery: Argo Rollouts

### 10.1 Why

A Deployment's rolling update replaces pods as soon as the new ones
pass their readiness probe. A probe asks *"does it start?"* — not *"is
it any good?"*. A version that starts fine but answers half its requests
with errors replaces all pods anyway. **Progressive delivery** releases
to a small share first, measures, and only then continues — or goes
back by itself.

**Argo Rollouts** adds a `Rollout` resource: the same pod template as a
Deployment, plus a `strategy` with steps. It's a separate project from
Argo CD, and the two work together: Argo CD applies the Rollout from
Git; the Rollouts controller carries out its steps.

| Strategy | How | Needs |
|---|---|---|
| **Canary** (this lesson) | a share of the pods runs the new version; steps raise the share | nothing (replica-based), or a traffic router for exact % |
| **Blue/green** | the full new version runs next to the old one; one switch moves traffic | twice the pods during the release |

### 10.2 Install it, with Argo CD

One more file in `argocd/apps/`,
[`argo-rollouts.yaml`](argocd/apps/argo-rollouts.yaml) — the official
Helm chart, plus its dashboard:

```yaml
spec:
  source:
    repoURL: https://argoproj.github.io/argo-helm
    chart: argo-rollouts
    targetRevision: 2.43.12   # Argo Rollouts v1.10.2
    helm:
      releaseName: argo-rollouts
      valuesObject:
        dashboard:
          enabled: true       # no login: port-forward only (§10.5)
  destination:
    server: https://kubernetes.default.svc
    namespace: argo-rollouts
  syncPolicy:
    automated: { prune: true, selfHeal: true }
    syncOptions: [CreateNamespace=true]
```

Pushed together with §9's file; both Applications were Synced and
Healthy:

```bash
argocd app list --grpc-web
```

```text
NAME                  CLUSTER                         NAMESPACE      PROJECT  STATUS  HEALTH   SYNCPOLICY  CONDITIONS  REPO                                                            PATH                          TARGET
argocd/argo-rollouts  https://kubernetes.default.svc  argo-rollouts  default  Synced  Healthy  Auto-Prune  <none>      https://argoproj.github.io/argo-helm                                                          2.43.12
argocd/monitoring     https://kubernetes.default.svc  monitoring     default  Synced  Healthy  Auto-Prune  <none>      https://prometheus-community.github.io/helm-charts                                            94.5.0
argocd/root           https://kubernetes.default.svc  argocd         default  Synced  Healthy  Auto-Prune  <none>      https://github.com/ashikMostofaTonmoy/three-tier-terraform.git  23-argocd-gitops/argocd/apps  main
argocd/weather        https://kubernetes.default.svc  weather        default  Synced  Healthy  Auto-Prune  <none>      https://github.com/ashikMostofaTonmoy/three-tier-terraform.git  23-argocd-gitops/k8s/app      main
```

![Applications in Argo CD: root, weather, monitoring, argo-rollouts](images/04-argocd-applications.png)

![The root Application: the app of apps](images/05-root-app-of-apps.png)

### 10.3 The backend as a canary, checked by Prometheus

Three files in `k8s/app/backend/`:

**[`rollout.yaml`](k8s/app/backend/rollout.yaml)** — the former
`deployment.yaml`. Only `apiVersion`, `kind` and `strategy` changed:

```yaml
apiVersion: argoproj.io/v1alpha1
kind: Rollout
metadata:
  name: backend
spec:
  replicas: 2
  strategy:
    canary:
      maxUnavailable: 0
      maxSurge: 1
      steps:
        - setWeight: 50              # 1 of the 2 pods runs the new version
        - analysis:                  # ask Prometheus; failure = automatic abort
            templates:
              - templateName: backend-success-rate
            args:
              - name: canary-hash
                valueFrom:
                  podTemplateHashValue: Latest
        - pause: {}                  # wait for a person to promote
  # selector and template: unchanged from the Deployment
```

```mermaid
stateDiagram-v2
  [*] --> Weight50: new tag synced by Argo CD
  Weight50: setWeight 50 - one canary pod, one stable pod
  Weight50 --> Analysis
  Analysis: analysis - 3 Prometheus checks, 20 s apart
  Analysis --> Paused: success rate >= 95 %
  Analysis --> Aborted: below 95 %
  Paused: pause - waits for a person
  Paused --> Promoted: promote / resume
  Paused --> Aborted: abort
  Promoted: 100 % - both pods on the new version
  Aborted: back to the stable version - Degraded until Git changes
  Promoted --> [*]
```

There's no traffic router here, so the weight is a **share of pods**:
the Service spreads requests over all ready pods, and with one of two
pods new, about half the requests reach the canary. (With Traefik,
NGINX, Istio or Gateway API configured as a traffic router, Rollouts
sets exact percentages instead — e.g. 5 %, 20 %, 50 %.)

**[`analysis-template.yaml`](k8s/app/backend/analysis-template.yaml)**
— *what is "good"?* The share of the canary's requests that didn't end
in a 5xx error, from the backend's own `http_requests_total` metric:

```yaml
apiVersion: argoproj.io/v1alpha1
kind: AnalysisTemplate
metadata:
  name: backend-success-rate
spec:
  args:
    - name: canary-hash
  metrics:
    - name: success-rate
      initialDelay: 30s
      interval: 20s
      count: 3
      failureLimit: 0
      successCondition: result[0] >= 0.95
      provider:
        prometheus:
          address: http://kps-kube-prometheus-stack-prometheus.monitoring.svc:9090
          query: |
            sum(rate(http_requests_total{namespace="weather", rollouts_pod_template_hash="{{args.canary-hash}}", status_code!~"5.."}[1m]))
            /
            sum(rate(http_requests_total{namespace="weather", rollouts_pod_template_hash="{{args.canary-hash}}"}[1m]))
```

**[`servicemonitor.yaml`](k8s/app/backend/servicemonitor.yaml)** — tells
Prometheus to scrape the backend (lesson 20 §13.4), with one addition:

```yaml
spec:
  podTargetLabels: [rollouts-pod-template-hash]
```

The query has to tell canary pods from stable pods. Rollouts labels
every pod with its template's hash; `podTargetLabels` copies that label
onto every scraped series (as `rollouts_pod_template_hash`), and the
Rollout passes the new pods' hash into the query (`canary-hash`).
Checked against the running pods, before any canary:

```text
{"status":"success","data":{"resultType":"vector","result":[{"metric":{},"value":[1796652821.067,"1"]}]}}
```

`1` = 100 % of requests without a 5xx. The kubelet's health probes alone
send a few requests every 10 s, so the query has data even when no user
is around.

Swapping the Deployment for the Rollout was one commit. With `prune`
on, Argo CD created the Rollout and then deleted the Deployment; the
Rollout's first revision has no previous version, so it skipped the
steps and went straight to 2 pods:

```text
NAME                          DESIRED   CURRENT   UP-TO-DATE   AVAILABLE   AGE
rollout.argoproj.io/backend   2         2         2            2           11s
```

> **Common pitfall: the Rollout's image or version doesn't change.**
> kustomize's `images:` and `replacements:` must know the new kind. The
> image list works for any kind with `containers`, but a `replacements`
> rule names a `kind` — it had to change from `Deployment` to `Rollout`.
> Check the render before pushing:
> `kubectl kustomize --load-restrictor LoadRestrictionsNone 23-argocd-gitops/k8s/app | grep -A1 APP_VERSION`.

### 10.4 A canary release, live

A new release (CI run → commit `deploy: weather a449268`). Every 5 s,
the Rollout's state and which version 4 requests to `/health` got:

```text
14:14:52 Healthy/3                         |  4 00dfda5
14:16:29 Progressing/0  (canary starting)  |  3 00dfda5 1 a449268
14:16:38 Progressing/1  analysis Running   |  2 00dfda5 2 a449268
14:16:57 Progressing/1  analysis Running   |  1 00dfda5 3 a449268
14:17:15 Progressing/1  analysis Running   |  3 00dfda5 1 a449268
14:17:43 Paused/2       CanaryPauseStep    |  4 a449268 (sample)
```

While paused, requests are split between the two versions (the last
line's 4-of-4 is chance — run it again and it mixes). The analysis
result:

```text
success-rate Successful count=3 successful=3
  2026-12-07T14:33:09Z Successful [1]
  2026-12-07T14:33:29Z Successful [1]
  2026-12-07T14:33:49Z Successful [1]
```

A healthy release passes all 3 checks. In Argo CD the app shows **Suspended**, caused by the
Rollout — waiting for a person. The tree shows the canary pod next to
the stable one, each under its own ReplicaSet, plus the AnalysisRuns:

![Argo CD tree with the backend canary paused](images/10-canary-paused-tree.png)

> **Common pitfall: a pod reports the wrong version.** If
> `APP_VERSION` lives in a ConfigMap both versions share (such as
> `backend-config`), an **abort** restarts the stable version's pods —
> and they read the ConfigMap, which already holds the **new** tag: an
> old image reporting the new version. The fix: the version goes into
> the **pod template**
> (`env:` in `rollout.yaml`), so each ReplicaSet carries its own value.
> Rule of thumb: anything that differs between two versions belongs in
> the pod template, not in a ConfigMap they share.

### 10.5 Promote, abort, retry

The Rollout's actions are built into Argo CD: open the `backend` rollout
in the tree, then the **⋮** menu:

![The Rollout's actions in Argo CD: Abort, Pause, Promote-Full, Resume, ...](images/11-rollout-in-argocd.png)

| Action | Does |
|---|---|
| **Resume** | continue from a pause to the next step (= "promote") |
| **Promote-Full** | skip all remaining steps and analysis, go to 100 % now |
| **Abort** | back to the stable version at once; Rollout **Degraded** |
| **Retry** | after an abort: start the steps again with the same new version |
| **Skip-Current-Step** | move past the current step |

From the CLI:

```bash
argocd app actions list weather --grpc-web --kind Rollout
argocd app actions run weather resume --kind Rollout --resource-name backend --grpc-web
```

After **resume**, both pods run the new version and the Rollout is
Healthy within about 10 seconds.

**Abort** during the pause: both pods go back to the stable version
within seconds, and the Rollout and the app turn **Degraded**
(`RolloutAborted: Rollout aborted update to revision N`).
Git still names the aborted tag, so this is a temporary state — finish
it in Git: **revert** the deploy commit (§8) and it's Healthy again, or
fix the code and let CI deploy a newer tag. Requests during and after
the abort are all answered by the stable version.

**Retry** restarts the canary steps with the same new version;
**Promote-Full** then finishes it at once.

The **Rollouts dashboard** shows the same and has the same buttons. It
has **no login**, so it's never exposed — open it through a port-forward
on your own machine:

```bash
kubectl --context k3s-dev -n argo-rollouts port-forward svc/argo-rollouts-dashboard 3100:3100
# http://localhost:3100/rollouts/rollout/weather/backend
```

![Argo Rollouts dashboard: the backend canary at step 2 of 3](images/15-rollouts-dashboard.png)

> There's also a `kubectl` plugin, `kubectl argo rollouts` (`get
> rollout --watch`, `promote`, `abort`), from the Argo Rollouts release
> page. Everything in this lesson works without it.

And the app after all of this — build and API on the same tag:

![Weather Board deployed by Argo CD](images/14-weather-app.png)

---

## 11. Security checklist

- **Change the Argo CD admin password, then delete the initial one:**
  `kubectl --context k3s-dev -n argocd delete secret argocd-initial-admin-secret`.
  For a team, use SSO (Dex with GitHub) and RBAC instead of a shared
  `admin`.
- **No cluster credentials outside the cluster.** CI has none; Argo CD
  pulls. The only credential CI has is `GITHUB_TOKEN`, valid for one run,
  limited to `contents: write` and `packages: write` on this repository.
- **Git is now the production switch.** Whoever can push to `main` can
  deploy. Protect the branch (required reviews for people); the bot's
  deploy commits need a bypass or a separate deploy branch.
- **Secrets never in Git** in plain text: the DB password and Grafana
  password were created by hand; at scale use Sealed Secrets, SOPS or
  External Secrets (§6.1).
- **The Rollouts dashboard has no authentication** — port-forward only.
- **Pin versions:** Argo CD by release URL, charts by `targetRevision`,
  images by commit SHA — never `latest`.
- **`default` AppProject** allows any repo and any namespace. A shared
  cluster should have one AppProject per team, limiting source repos,
  destination namespaces and cluster-scoped kinds.

---

## 12. Clean up

Run on 2026-12-08 (UTC); every check in step 5 came back empty. Order
matters: delete
`root` first, or it re-creates the other Applications.

**1. Stop the app of apps, then delete each app *with* its resources.**
The Applications here have no deletion finalizer, so deleting one would
leave its objects behind; the finalizer tells Argo CD to delete them
first:

```bash
kubectl --context k3s-dev -n argocd delete application root
for a in weather monitoring argo-rollouts; do
  kubectl --context k3s-dev -n argocd patch application $a --type merge \
    -p '{"metadata":{"finalizers":["resources-finalizer.argocd.argoproj.io"]}}'
  kubectl --context k3s-dev -n argocd delete application $a --wait=true --timeout=300s
done
```

**2. The namespaces and what was created by hand:**

```bash
kubectl --context k3s-dev delete namespace weather monitoring argo-rollouts
```

**3. Argo CD itself** (also deletes its CRDs and cluster roles):

```bash
kubectl --context k3s-dev delete -k 23-argocd-gitops/argocd/install
kubectl --context k3s-dev delete namespace argocd
```

**4. Leftovers outside the namespaces.** Helm charts keep their CRDs on
uninstall, so the Argo Rollouts and Prometheus Operator CRDs survive
step 1, and so does the kubelet Service that kube-prometheus-stack puts
in `kube-system`:

```bash
kubectl --context k3s-dev get crd -o name | grep -E 'monitoring.coreos.com|argoproj.io'
kubectl --context k3s-dev -n kube-system get svc -o name | grep kps-
```

Check that no other app uses them (`kubectl get servicemonitors -A`
should be empty), then delete what those list. On GitHub: the two packages under **your profile
→ Packages**; the workflow can stay (it only runs on changes to
`frontend/` or `backend/`), or delete `.github/workflows/gitops-build.yml`.

**5. Verify:**

```bash
kubectl --context k3s-dev get ns | grep -E 'argocd|weather|monitoring|argo-rollouts'   # no output
kubectl --context k3s-dev get crd | grep -E 'argoproj|monitoring.coreos'               # no output
```

---

## If it breaks

First look: the app's page in Argo CD (**APP DETAILS**, **SYNC STATUS**,
the red objects in the tree), `argocd app get NAME --grpc-web`, and for
pods `kubectl --context k3s-dev -n weather describe pod NAME`.

| Symptom | Cause | Fix |
|---|---|---|
| App `Unknown` / `ComparisonError` mentioning `is not in or below` | kustomize won't read `database/migrations/` | the `kustomize.buildOptions` patch (§4.1, §6.3) |
| App OutOfSync for minutes after a push | polling interval (~3 min) | **REFRESH**, `argocd app get --refresh`, or a webhook (§7.3) |
| Pods `ImagePullBackOff`, `denied` | GHCR package private | make it public or add a pull secret (§5.2) |
| Pods `ImagePullBackOff`, `not found`, tag `bootstrap` | Argo CD synced before CI's first run | run the workflow once (§5.3) |
| CI: `denied` / `403 Forbidden` when pushing to ghcr.io, or `Permission to ... denied to github-actions[bot]` on `git push` | `packages: write` / `contents: write` missing, or the repo's Actions settings restrict the token | the workflow's `permissions:` block; **Settings → Actions → General → Workflow permissions** |
| CI: `! [rejected] main -> main (fetch first)` three times | heavy pushing to main during the run | re-run the workflow |
| `metadata.annotations: Too long` | client-side apply of big CRDs | `ServerSideApply=true` (§9) |
| Your `kubectl edit` is undone | self-heal (§7.1) | change Git, or disable auto-sync for the app |
| App `Suspended` | a canary waits at `pause: {}` | promote (§10.5) — it's waiting for you |
| App `Degraded`, `RolloutAborted` | someone aborted, or analysis failed | revert the deploy commit or push a fixed version (§10.5) |
| AnalysisRun `Error` (the query result is empty) | wrong label, or Prometheus hasn't scraped the new pod yet | check `podTargetLabels` and that Prometheus finds the ServiceMonitor (`serviceMonitorSelectorNilUsesHelmValues: false`, §9) |
| `argocd login` fails behind Traefik | gRPC needs HTTP/2 end to end | `--grpc-web` (§4.3) |
| Deleting an Application leaves its pods | no `resources-finalizer.argocd.argoproj.io` | add it before deleting (§12) |

---

**Next:** [24 — Monitoring with Amazon CloudWatch](../24-cloudwatch-monitoring/) — servers, EKS, alerts, anomaly detection and CI/CD metrics in AWS.
