# 22 — Jenkins CI/CD

> Lessons 14–16 built pipelines with AWS CodePipeline and GitHub Actions:
> services someone else runs. **Jenkins** is the one you run yourself — an
> open-source automation server on your own machine, with your own
> agents, credentials and plugins. It's still the most common CI/CD tool
> in companies with their own servers. This lesson installs Jenkins on
> Linux and on Windows, then builds three pipelines: one that collects
> information from production servers, one that builds the three-tier app
> from Git and deploys it to Kubernetes, and one that runs scripts on a
> Linux and a Windows machine at the same time.

> **Verification status:** run end to end on 2026-12-01 (all times UTC):
> Jenkins LTS **2.580.3** with Java 21 on Ubuntu 26.04 (our class VM
> `143.14.22.130`, which also runs the k3s cluster from lessons 19–20),
> Jenkins in Docker Desktop on a Windows 11 laptop, and that laptop as a
> Windows agent. All three pipelines passed, including a full deploy of
> the app and a re-deploy under traffic (43/43 requests OK). The
> web-console steps (setup wizard, credentials, nodes, jobs) were done
> with the Jenkins CLI and script console using the same values; menu
> names are those of 2.580.3, and the **screenshots** were taken in Chrome
> on those exact screens (wizard: the Docker install). Not run: the Windows **MSI** install (§4.3).
> The clean-up (§10) ran on 2026-12-01 and its checks came back empty.

**Contents**

| Part | Sections |
|---|---|
| Plan | [1 What Jenkins is](#1-what-jenkins-is) · [2 Lab layout](#2-lab-layout) |
| Install | [3 Jenkins on Linux](#3-installing-jenkins-on-linux) · [4 Jenkins on Windows](#4-installing-jenkins-on-windows) |
| Pipelines | [5 Pipeline basics](#5-pipeline-basics) · [6 Info from production servers](#6-pipeline-information-from-production-servers) · [7 Build and deploy the app](#7-pipeline-from-git-build-and-deploy-the-three-tier-app) · [8 Scripts on Windows and Linux](#8-pipeline-scripts-on-windows-and-linux) |
| Finish | [9 Security checklist](#9-security-checklist) · [10 Clean up](#10-clean-up) · [If it breaks](#if-it-breaks) |

```text
22-jenkins-cicd/
├── README.md
├── images/                          screenshots of every web-console step
├── pipelines/
│   ├── server-info.Jenkinsfile      §6  SSH to servers, collect a report
│   ├── deploy-weather.Jenkinsfile   §7  build images, deploy the app to k3s
│   └── run-scripts.Jenkinsfile      §8  Bash on Linux + PowerShell on Windows
├── scripts/
│   ├── system-report.sh             §8  run on the Linux agent
│   └── system-report.ps1            §8  run on the Windows agent
└── k8s/
    ├── jenkins-ingress.yaml         §3.4 ONLY for a VM that also runs k3s
    ├── setup/
    │   ├── deployer.yaml            §7.1 namespace + Jenkins's deploy account (admin, once)
    │   └── make-kubeconfig.sh       §7.1 kubeconfig for that account
    └── app/                         §7   the whole app, as Jenkins deploys it
        ├── kustomization.yaml
        ├── ingress.yaml
        ├── postgres/  backend/  frontend/
```

---

## 1. What Jenkins is

### 1.1 The pieces

| Piece | What it is |
|---|---|
| **Controller** | the Jenkins server: web console, configuration, job history, scheduling. A Java program (`jenkins.war`) |
| **Agent** (node) | a machine that runs build steps for the controller. The controller's own machine is the **built-in node** |
| **Executor** | one build slot on a node. A node with 2 executors runs 2 builds at once |
| **Label** | a tag on a node (`linux`, `windows`). A pipeline asks for a label, Jenkins picks a matching node |
| **Job** (item) | something Jenkins can run. We use **Pipeline** jobs |
| **Pipeline** | the steps of a job as code: a **`Jenkinsfile`**, stored in Git next to the app |
| **Stage / step** | a pipeline is a list of **stages** (Build, Deploy, …); each stage runs **steps** (`sh`, `bat`, `powershell`, …) |
| **Credential** | a secret (password, SSH key, file) stored encrypted by Jenkins and handed to a step only while it runs |
| **Plugin** | almost every feature (Git, pipelines, SSH, credentials) is a plugin; Jenkins has ~2000 |

### 1.2 How a build runs

```mermaid
flowchart LR
    dev[developer] -->|git push| gh[(GitHub repo<br/>app + Jenkinsfile)]
    U[you: Build Now] --> C
    gh -->|"1 controller reads<br/>the Jenkinsfile"| C["Jenkins controller"]
    C -->|"2 stage needs label 'linux'"| L["Linux node<br/>checks out the repo,<br/>runs sh steps"]
    C -->|"2 stage needs label 'windows'"| W["Windows agent<br/>runs bat / powershell"]
    L -->|"3 logs, status"| C
    W -->|"3 logs, status"| C
```

### 1.3 Jenkins vs GitHub Actions

| | Jenkins | GitHub Actions (lessons 15–20) |
|---|---|---|
| Who runs it | you: install, update, back up | GitHub |
| Where builds run | your own machines (agents) | GitHub's runners (or your self-hosted ones) |
| Pipeline file | `Jenkinsfile` (Groovy syntax) | `.github/workflows/*.yml` (YAML) |
| Secrets | Jenkins credentials store | repository / environment secrets |
| Reaches private networks | yes — it's inside them | only through self-hosted runners |
| Typical home | companies with their own data centres, Windows builds, long-lived setups | projects already on GitHub |

---

## 2. Lab layout

```mermaid
flowchart TB
    subgraph vm["Linux VM 143.14.22.130 (also the k3s node)"]
        J["Jenkins controller :8080<br/>built-in node, label 'linux'<br/>+ Podman (image builds)"]
        subgraph k3s["k3s cluster"]
            T["Traefik :443<br/>jenkins.…nip.io → Jenkins<br/>weather.…nip.io → app"]
            subgraph ns["namespace weather = 'production'"]
                APP["frontend · backend · postgres"]
            end
        end
        M["user 'monitor'<br/>(SSH target, §6)"]
    end
    subgraph lap["Windows laptop"]
        JD["Jenkins in Docker Desktop<br/>localhost:8080 (install demo, §4)"]
        WA["Windows agent, label 'windows'<br/>(§8)"]
    end
    J -->|"deploy (namespace-only account)"| ns
    J -->|"ssh"| M
    WA -->|"WebSocket over HTTPS<br/>(connects OUT)"| T
    T --> J
```

| Topic | Where | Section |
|---|---|---|
| Install Jenkins on Linux / Windows, browse the console | VM (package) / laptop (Docker) | §3, §4 |
| Pipeline: information from production servers | VM → SSH → server | §6 |
| Pipeline from Git: build and deploy the three-tier app | VM → k3s namespace `weather` | §7 |
| Pipeline: scripts on Windows / Linux | Linux built-in node + Windows agent | §8 |

**"Production" here** is namespace `weather` on the k3s cluster, and the
"production server" for §6 is the VM itself. In a company these would be
separate machines; every command works the same against them.

> **Our class VM is different.** It also runs k3s, whose Traefik owns
> ports 80/443, and its cloud firewall blocks 8080. So Jenkins is reached
> through Traefik with a Let's Encrypt certificate (§3.4), marked
> "**Class VM:**" below. On your own clean VM, ignore those boxes.

---

## 3. Installing Jenkins on Linux

All commands run **on the VM as root**.

### 3.1 Java

Jenkins is a Java program. The current LTS needs **Java 17 or 21**; we use
21:

```bash
apt update
apt install -y fontconfig openjdk-21-jre-headless
java -version
```

```text
openjdk version "21.0.13.1" 2026-11-17
```

### 3.2 The Jenkins package repository

Jenkins publishes two repositories: **`debian-stable`** = **LTS** (Long-Term
Support, a new baseline every 12 weeks, then only fixes) and `debian` =
weekly releases. Use LTS for anything you keep.

```bash
install -d -m 755 /etc/apt/keyrings
wget -O /etc/apt/keyrings/jenkins-keyring.asc https://pkg.jenkins.io/debian-stable/jenkins.io-2026.key
gpg --show-keys --with-fingerprint /etc/apt/keyrings/jenkins-keyring.asc
echo "deb [signed-by=/etc/apt/keyrings/jenkins-keyring.asc] https://pkg.jenkins.io/debian-stable binary/" \
  > /etc/apt/sources.list.d/jenkins.list
apt update
```

The key's fingerprint must be **`5E38 6EAD B55F 0150 4CAE 8BCF 7198 F4B7 14AB FC68`**,
the one listed on `https://pkg.jenkins.io/debian-stable/`. That check is
the point of the key: it proves the packages really come from Jenkins.

> **Common pitfall: `NO_PUBKEY 7198F4B714ABFC68` / "The repository … is
> not signed".** Jenkins replaces its signing key from time to time (the
> file name carries the year). Old tutorials still show
> `jenkins.io-2023.key`; with it, `apt update` fails exactly like this.
> Take the current key name from `https://pkg.jenkins.io/debian-stable/`.

### 3.3 Install and start

```bash
apt install -y jenkins
systemctl status jenkins --no-pager | head -3
jenkins --version
ss -tlnp | grep 8080
```

```text
2.580.3
LISTEN 0  50  *:8080  *:*  users:(("java",...))
```

The package created a `jenkins` user, the service `jenkins.service`, and
the **Jenkins home** `/var/lib/jenkins` — every job, build log, plugin and
credential lives there (back it up, and you've backed up Jenkins).

### 3.4 Reach the web console

On a clean VM, open port 8080 **to your own IP only** — the console is
plain HTTP:

```bash
ufw allow OpenSSH
ufw allow from YOUR_PUBLIC_IP to any port 8080 proto tcp
ufw --force enable
```

and browse to `http://YOUR_VM_IP:8080`. (Your public IP: open
`https://ifconfig.me`.)

> **Class VM:** Traefik already has ports 80/443 and the cloud firewall
> blocks 8080, so Traefik forwards a host name to Jenkins, and
> cert-manager (already on the cluster) gets a free **Let's Encrypt**
> certificate — the console is **HTTPS**:
>
> ```bash
> ufw allow from 10.42.0.0/16 to any port 8080 proto tcp   # Traefik (pods) → Jenkins
> kubectl --context k3s-dev apply -f 22-jenkins-cicd/k8s/jenkins-ingress.yaml
> kubectl --context k3s-dev -n jenkins get certificate     # READY True after ~30 s
> ```
>
> [`k8s/jenkins-ingress.yaml`](k8s/jenkins-ingress.yaml) is the same
> Service-without-selector + EndpointSlice trick as lesson 21 §3.4, plus
> the `cert-manager.io/cluster-issuer: letsencrypt-prod` annotation.
> Console: **https://jenkins.143.14.22.130.nip.io**.

### 3.5 The setup wizard

Finish it **right away**: until you've created your admin user, the
one-time unlock password is the only thing protecting a console anyone
can reach. (The screenshots are from the Docker install of §4 — the
wizard is the same everywhere.)

1. **Unlock Jenkins:** paste the one-time password:

   ```bash
   cat /var/lib/jenkins/secrets/initialAdminPassword
   ```

   ![Unlock Jenkins: paste the initial admin password](images/01-unlock-jenkins.png)

2. **Customize Jenkins → Install suggested plugins** (Git, Pipeline,
   Credentials, Timestamper, … — a few dozen with their dependencies).

   ![Customize Jenkins: Install suggested plugins](images/02-customize-jenkins.png)

   It downloads and installs them (a few minutes):

   ![Getting Started: the suggested plugins installing](images/03-installing-plugins.png)
3. **Create First Admin User:** user `admin` and a strong password. This
   replaces the one-time password.

   ![Create First Admin User form](images/04-create-admin-user.png)
4. **Instance Configuration → Jenkins URL:** the address you browse to
   (`https://jenkins.143.14.22.130.nip.io/` on the class VM). Jenkins puts
   it in links, and the CLI and agents check it (pitfall below).

   ![Instance Configuration: the Jenkins URL](images/05-instance-configuration.png)

5. **Jenkins is ready! → Start using Jenkins.**

   ![Jenkins is ready](images/06-jenkins-is-ready.png)

   An empty dashboard — no jobs yet:

   ![Welcome to Jenkins: the empty dashboard](images/07-dashboard-empty.png)

From now on you sign in at `/login` with that user:

![Sign in to Jenkins](images/08-login.png)

Then one extra plugin for §6: **Manage Jenkins → Plugins → Available
plugins**, search **SSH Agent**, tick it, **Install**.

After that, anonymous visitors get nothing — the API answers `403`:

```console
$ curl -s -o /dev/null -w "%{http_code}\n" https://jenkins.143.14.22.130.nip.io/api/json
403
```

**Put Jenkins on UTC.** Build logs and history show times in the
**Jenkins server's** time zone. Make it UTC for Jenkins only (the
machine's own clock setting stays as it is):

```bash
install -d /etc/systemd/system/jenkins.service.d
printf '[Service]\nEnvironment="JAVA_OPTS=-Djava.awt.headless=true -Duser.timezone=UTC"\n' \
  > /etc/systemd/system/jenkins.service.d/timezone.conf
systemctl daemon-reload && systemctl restart jenkins
```

and, per user, **your name (top right) → Account → Time Zone: UTC**.

> **Common pitfall: the CLI says "Jenkins URL is not configured" or
> "Unexpected request origin".** The Jenkins CLI (`jenkins-cli.jar`) and
> agents only work after step 4, and they must use **that** URL — not
> `http://127.0.0.1:8080` when the URL is the HTTPS name. We hit both.

---

## 4. Installing Jenkins on Windows

### 4.1 In Docker Desktop (what we ran)

The official image has Jenkins and Java inside, so the Windows machine
needs nothing but Docker Desktop. In PowerShell:

```powershell
docker run -d --name jenkins --restart unless-stopped `
  -p 127.0.0.1:8080:8080 -v jenkins_home:/var/jenkins_home `
  jenkins/jenkins:lts-jdk21
```

| Part | Meaning |
|---|---|
| `jenkins/jenkins:lts-jdk21` | the LTS line, on Java 21 |
| `-p 127.0.0.1:8080:8080` | console at `http://localhost:8080`, only on this machine |
| `-v jenkins_home:/var/jenkins_home` | the Jenkins home in a named volume: survives removing the container |
| `--restart unless-stopped` | comes back with Docker Desktop |

```powershell
docker logs jenkins 2>&1 | Select-String "fully up"
docker exec jenkins cat /var/jenkins_home/secrets/initialAdminPassword
docker exec jenkins java -jar /usr/share/jenkins/jenkins.war --version
```

```text
... INFO hudson.lifecycle.Lifecycle#onReady: Jenkins is fully up and running
2.580.3
```

Browse to **http://localhost:8080** and run the same wizard as §3.5.

### 4.2 What's different on Windows

- A Jenkins in a Linux container builds **Linux** things. To run Windows
  commands (`bat`, `powershell`) Jenkins needs a **Windows agent** — §8
  connects this laptop to the Linux Jenkins as one.
- Paths: `C:\…` on a Windows agent, `/…` on Linux. Pipelines that run on
  both use `isUnix()` or separate stages (§8).

### 4.3 As a Windows service (MSI — not run)

The classic install: Java 21 (for example the Temurin JDK 21 MSI from
`https://adoptium.net`) and then `jenkins.msi` from
`https://www.jenkins.io/download/` (**LTS**, Windows). Both installers need
an **Administrator** account. The Jenkins installer asks for a service
account, the port (default 8080) and the Java folder, and creates the
service **Jenkins**:

```powershell
Get-Service Jenkins
Get-Content "C:\ProgramData\Jenkins\.jenkins\secrets\initialAdminPassword"
```

---

## 5. Pipeline basics

### 5.1 A Jenkinsfile

Every pipeline in this lesson is **declarative** pipeline code:

```groovy
pipeline {
    agent { label 'linux' }          // where: any node labelled "linux"
    parameters {                     // inputs, asked for on "Build with Parameters"
        string(name: 'SERVERS', defaultValue: '143.14.22.130', description: '...')
    }
    options {
        timestamps()                 // time on every log line
        timeout(time: 5, unit: 'MINUTES')
    }
    environment {
        APP_URL = 'https://...'      // variables for every step
    }
    stages {
        stage('Collect') {
            steps {
                sh 'uptime'          // a shell command (bat / powershell on Windows)
            }
        }
    }
    post {
        always  { archiveArtifacts artifacts: 'report.txt' }
        failure { echo 'something broke' }
    }
}
```

| Block | Meaning |
|---|---|
| `agent` | which node runs it. `agent none` = each stage chooses (§8) |
| `stages` / `stage` / `steps` | the work, in order; each stage is a box in the build's graph |
| `parameters` | inputs; inside steps they're environment variables (`$SERVERS`) |
| `environment` | variables for all steps |
| `post` | runs after the stages: `always`, `success`, `failure` |

### 5.2 "Pipeline script from SCM" jobs

The Jenkinsfile lives in **Git**, next to the code it builds: changes to
the pipeline are reviewed and versioned like any code. A job only points
at it:

**Dashboard → New Item** → name → **Pipeline** → **OK**:

![New Item: name and the Pipeline type](images/10-new-item-pipeline.png)

then, in the job's configuration, under **Pipeline**:

| Field | Value |
|---|---|
| Definition | **Pipeline script from SCM** |
| SCM | **Git** |
| Repository URL | `https://github.com/ashikMostofaTonmoy/three-tier-terraform.git` (your fork) |
| Credentials | none — the repository is public |
| Branch Specifier | `*/main` (Jenkins may show it as `**/main` — same meaning) |
| Script Path | e.g. `22-jenkins-cicd/pipelines/server-info.Jenkinsfile` |

![Pipeline script from SCM: Git and the repository URL](images/11-job-pipeline-from-scm.png)

![Branch Specifier and Script Path](images/11b-job-branch-script-path.png)

**Save**, then **Build Now** (or **Build with Parameters**). The build's
page shows the stages as a graph; **Console Output** has the full log.
With the three jobs of this lesson, the dashboard looks like this:

![Dashboard with the three pipeline jobs and both nodes](images/09-dashboard-jobs.png)

### 5.3 The built-in node

The pipelines ask for label `linux`. **Manage Jenkins → Nodes →
Built-In Node → Configure → Labels:** `linux`, **Number of executors:**
`2`. Now the controller itself runs Linux stages.

> **For real setups:** Jenkins recommends **0 executors** on the
> controller and separate agents for builds — a build that runs on the
> controller can read Jenkins's own files (including encrypted
> credentials). We use the built-in node to keep the lab to one VM, and
> §9 lists what limits the damage here.

---

## 6. Pipeline: information from production servers

[`pipelines/server-info.Jenkinsfile`](pipelines/server-info.Jenkinsfile)
logs in to each server over SSH and collects a short health report:
hostname, OS, kernel, uptime, load, memory, disk, whether k3s is running,
failed services. The report is saved with the build, and the build
**fails** if any disk is over 90 % full.

### 6.1 A read-only user on the server

Jenkins logs in as a dedicated user **`monitor`**: no sudo, no password,
only the key Jenkins holds. On the **server** (root):

```bash
useradd -m -s /bin/bash monitor
install -d -m 700 -o monitor -g monitor /home/monitor/.ssh

# A key pair just for this. The private half goes into Jenkins (§6.2),
# the public half into monitor's authorized_keys.
ssh-keygen -t ed25519 -N "" -C "jenkins" -f /root/monitor_key
install -m 600 -o monitor -g monitor /root/monitor_key.pub /home/monitor/.ssh/authorized_keys
cat /root/monitor_key          # copy this for §6.2, then:
rm /root/monitor_key /root/monitor_key.pub
```

And on the **Jenkins machine**, teach the `jenkins` user the server's host
key, so SSH can verify it's talking to the real server:

```bash
sudo -u jenkins bash -c 'install -d -m 700 ~/.ssh && ssh-keyscan -t ed25519 143.14.22.130 >> ~/.ssh/known_hosts'
```

### 6.2 The credential

**Manage Jenkins → Credentials → System → Global credentials → Add
Credentials**, pick the kind **SSH Username with private key** → **Next**:

![Add Credentials: choose the kind](images/13-add-credential.png)

![The SSH Username with private key form](images/13b-add-credential-ssh.png)

| Field | Value |
|---|---|
| Kind | **SSH Username with private key** |
| ID | `prod-server-ssh` (the Jenkinsfile uses this name) |
| Username | `monitor` |
| Private Key | **Enter directly** → paste the private key |

All three credentials of this lesson (§6 and §7.1), as Jenkins lists
them — IDs and descriptions only, never the secrets:

![The global credentials: kubeconfig, DB password, SSH key](images/12-credentials.png)

### 6.3 The job and a run

Create job **`server-info`** (§5.2, Script Path
`22-jenkins-cicd/pipelines/server-info.Jenkinsfile`) and **Build Now**.

> **Common pitfall: the very first build ignores the parameters.** A job
> learns its parameters by **running** the Jenkinsfile once. In build #1,
> `$SERVERS` was empty, the loop ran zero times — and the build still
> passed, because nothing was checked. From build #2 on, **Build with
> Parameters** appears and the default is used. That's why the pipeline's
> Check stage now fails on an empty report.

From build #2 on, **Build with Parameters** asks for the servers:

![Build with Parameters: the SERVERS parameter](images/16-build-with-parameters.png)

Build #2's console:

```text
[2026-12-01T12:28:06.081Z] ===== 143.14.22.130 =====
[2026-12-01T12:28:06.633Z] hostname : lucky-heron
[2026-12-01T12:28:06.633Z] os       : Ubuntu 26.04.1 LTS
[2026-12-01T12:28:06.633Z] kernel   : 7.0.0-44-generic
[2026-12-01T12:28:06.633Z] uptime   : up 2 days, 17 minutes
[2026-12-01T12:28:06.633Z] load     : 0.59 0.47 0.44
[2026-12-01T12:28:06.634Z] memory   : 3.0Gi used of 15Gi
[2026-12-01T12:28:06.634Z] disk /   : 20% used of 193G
[2026-12-01T12:28:06.634Z] k3s      : active
[2026-12-01T12:28:06.634Z] failed   : 1 failed systemd units
[2026-12-01T12:28:07.180Z] All disks below 90 %
Finished: SUCCESS
```

The same in the web console (**Console Output**, timestamps on):

![server-info console output with the report](images/17-server-info-console.png)

`report.txt` is under the build's **Artifacts**. More servers: **Build
with Parameters**, `SERVERS` = `10.0.0.5 10.0.0.6` (each needs the
`monitor` user and a `known_hosts` entry).

How the key is used: `sshagent(credentials: ['prod-server-ssh']) { … }`
starts an `ssh-agent` holding the key **only for the commands inside**;
the key is never written into the workspace, and Jenkins masks it in logs.

---

## 7. Pipeline from Git: build and deploy the three-tier app

[`pipelines/deploy-weather.Jenkinsfile`](pipelines/deploy-weather.Jenkinsfile)
takes the app from GitHub to "production" (namespace `weather` on k3s):

```mermaid
flowchart LR
    G[(GitHub<br/>main)] -->|checkout| B["Build images<br/>podman build backend/ frontend/"]
    B --> I["Import into k3s<br/>podman save → k3s ctr import"]
    I --> D["Deploy<br/>Secret, migrations, kubectl apply"]
    D --> W["Wait<br/>postgres, db-migrate Job,<br/>backend, frontend"]
    W --> S["Smoke test<br/>https://weather.…nip.io"]
```

Every build tags the images **`<build number>-<commit>`**, e.g.
`4-3d3c95b`, so you can always tell which commit is running.

### 7.1 One-time setup by a cluster admin

Jenkins should **not** hold cluster-admin rights. An admin creates the
namespace and an account that may manage the app's objects **in
`weather` only**:

```bash
kubectl --context k3s-dev apply -f 22-jenkins-cicd/k8s/setup/deployer.yaml
bash 22-jenkins-cicd/k8s/setup/make-kubeconfig.sh k3s-dev > jenkins-deployer.kubeconfig
```

[`setup/deployer.yaml`](k8s/setup/deployer.yaml): Namespace, ServiceAccount
`jenkins-deployer`, a Role (create/update ConfigMaps, Secrets, Services,
Deployments, StatefulSets, Jobs, Ingresses; read pods and events), the
RoleBinding, and a token. Check what it can and can't do:

```console
$ K="kubectl --kubeconfig jenkins-deployer.kubeconfig"
$ $K auth can-i create deployments
yes
$ $K auth can-i delete deployments
no
$ $K auth can-i get secrets -n kube-system
no
$ $K auth can-i create namespaces
no
```

Two credentials in Jenkins (**Manage Jenkins → Credentials → System →
Global credentials → Add Credentials**):

| Kind | ID | Value |
|---|---|---|
| **Secret file** | `k3s-deployer-kubeconfig` | upload `jenkins-deployer.kubeconfig` — then **delete the file** |
| **Secret text** | `weather-db-password` | output of `openssl rand -hex 16` (letters and digits only — lesson 05's URL pitfall) |

### 7.2 Building images without Docker: Podman

The VM is a k3s node: its containers run on k3s's **containerd**, and
Docker isn't installed — adding a Docker daemon to a Kubernetes node
changes its firewall rules and is best avoided. **Podman** builds the
same Dockerfiles **without a daemon**, and **rootless** — as the
`jenkins` user, no root at all:

```bash
apt install -y podman uidmap
usermod --add-subuids 200000-265535 --add-subgids 200000-265535 jenkins
loginctl enable-linger jenkins
sudo -u jenkins -i podman info --format '{{.Host.Security.Rootless}}'
```

```text
true
```

| Command | Why |
|---|---|
| `uidmap`, `--add-subuids` | rootless containers map users *inside* the image (root, node, nginx…) to a private range of IDs *outside*; the `jenkins` user gets 65 536 of them |
| `enable-linger` | gives `jenkins` a runtime folder (`/run/user/<uid>`) even though nobody logs in as it |

> **Common pitfall: `short-name "nginx/nginx-unprivileged:1.30-alpine" did
> not resolve to an alias`.** Our first build failed here. Docker quietly
> turns a short name into `docker.io/…`; Podman refuses to guess the
> registry. The fix, in the repo's Dockerfiles: write full names —
> `FROM docker.io/library/node:24-alpine`,
> `FROM docker.io/nginx/nginx-unprivileged:1.30-alpine`. Docker accepts
> them too.

### 7.3 No registry: import straight into k3s

Normally a pipeline pushes images to a registry (Docker Hub, ECR) and
the cluster pulls them. A **one-node** cluster can skip the registry:
save the image to a file and import it into k3s's containerd. Importing
needs root, so `jenkins` gets permission for **exactly one** root-owned
script, with no arguments:

```bash
cat > /usr/local/sbin/k3s-import-images <<'EOF'
#!/bin/bash
# Imports every image archive the jenkins user left in its drop folder into
# k3s (containerd namespace k8s.io), then deletes the archives.
set -euo pipefail
DIR=/var/lib/jenkins/k3s-images
shopt -s nullglob
for f in "$DIR"/*.tar; do
  /usr/local/bin/k3s ctr -n k8s.io images import "$f"
  rm -f "$f"
done
EOF
chmod 755 /usr/local/sbin/k3s-import-images
install -d -o jenkins -g jenkins -m 700 /var/lib/jenkins/k3s-images
echo "jenkins ALL=(root) NOPASSWD: /usr/local/sbin/k3s-import-images" > /etc/sudoers.d/jenkins-k3s-import
chmod 440 /etc/sudoers.d/jenkins-k3s-import
visudo -cf /etc/sudoers.d/jenkins-k3s-import
```

```text
/etc/sudoers.d/jenkins-k3s-import: parsed OK
```

The images are named `localhost/three-tier-backend:<tag>`; the
Deployments use exactly that name, and because the tag isn't `latest`,
Kubernetes uses the local copy instead of trying to download it.

> **With several nodes** this doesn't work — the image would only exist
> on one of them. Then push to a registry (lesson 20 §17) and let every
> node pull.

### 7.4 The app the pipeline deploys

[`k8s/app/`](k8s/app/) is lessons 19–20's app, copied (each lesson keeps
its own copy): Postgres StatefulSet + migration Job, backend, frontend,
and an Ingress at **https://weather.143.14.22.130.nip.io** with its own
Let's Encrypt certificate. Differences from lesson 20:

- the frontend image runs **non-root Nginx on port 8080** (lesson 17 §13),
  so `containerPort: 8080`;
- image tags and `APP_VERSION` say `PIPELINE_TAG`, which the Jenkinsfile
  replaces with the build's tag;
- no Namespace (the admin made it, §7.1).

The Deploy stage, step by step:

```bash
# 1. The password, from the Jenkins credential ("create --dry-run | apply" = create or update)
kubectl create secret generic postgres-secret \
  --from-literal=POSTGRES_PASSWORD="$DB_PASSWORD" --dry-run=client -o yaml | kubectl apply -f -
# 2. The SQL migrations, from this commit's database/migrations/
kubectl create configmap db-migrations \
  --from-file=database/migrations --dry-run=client -o yaml | kubectl apply -f -
# 3. A Job can't be changed, only replaced
kubectl delete job db-migrate --ignore-not-found
# 4. Everything else, with this build's tag
kubectl kustomize 22-jenkins-cicd/k8s/app | sed "s/PIPELINE_TAG/$TAG/g" | kubectl apply -f -
```

`withCredentials([file(credentialsId: 'k3s-deployer-kubeconfig', variable: 'KUBECONFIG')])`
writes the kubeconfig to a temporary file only for those commands and
points `KUBECONFIG` at it — `kubectl` acts as `jenkins-deployer`, and the
file is deleted afterwards.

### 7.5 Create the job, run it

Job **`deploy-weather`** (§5.2, Script Path
`22-jenkins-cicd/pipelines/deploy-weather.Jenkinsfile`) → **Build Now**.
A successful build (#4) — the interesting lines:

```text
[2026-12-01T12:50:43.564Z] Successfully tagged localhost/three-tier-backend:4-3d3c95b
[2026-12-01T12:50:58.778Z] Successfully tagged localhost/three-tier-frontend:4-3d3c95b
[2026-12-01T12:50:59.259Z] + podman save -o /var/lib/jenkins/k3s-images/backend-4-3d3c95b.tar localhost/three-tier-backend:4-3d3c95b
[2026-12-01T12:51:10.560Z] secret/postgres-secret unchanged
[2026-12-01T12:51:10.811Z] configmap/db-migrations unchanged
[2026-12-01T12:51:11.062Z] job.batch "db-migrate" deleted from weather namespace
[2026-12-01T12:51:11.613Z] configmap/backend-config configured
[2026-12-01T12:51:11.864Z] deployment.apps/backend configured
[2026-12-01T12:51:11.864Z] deployment.apps/frontend configured
[2026-12-01T12:51:11.864Z] statefulset.apps/postgres created
[2026-12-01T12:51:11.864Z] job.batch/db-migrate created
[2026-12-01T12:51:11.864Z] ingress.networking.k8s.io/weather unchanged
[2026-12-01T12:51:28.050Z] job.batch/db-migrate condition met
[2026-12-01T12:51:30.464Z] deployment "backend" successfully rolled out
[2026-12-01T12:51:30.464Z] deployment "frontend" successfully rolled out
[2026-12-01T12:51:30.969Z] health reports version: 4-3d3c95b
[2026-12-01T12:51:31.470Z] smoke test passed
Finished: SUCCESS
```

The build's **Pipeline Overview** shows each stage and how long it took
(build #6 here):

![deploy-weather stages: Checkout, Build images, Import, Deploy, Wait, Smoke test](images/18-deploy-weather-stages.png)

The job's history tells the story of this lesson — three failed builds
(the pitfalls below), then green:

![deploy-weather build history: #1-#3 failed, #4-#6 succeeded](images/20-deploy-weather-history.png)

The smoke test checks what a user would: `/health` reports **this**
build's tag (the new backend answers), the page loads, a forecast goes
through the backend to Open-Meteo, and the search shows up in the
history (Postgres write and read). Lesson 20's end-to-end test agrees:

```console
$ bash 20-kubernetes-frontend-ingress/k8s/e2e-test.sh https://weather.143.14.22.130.nip.io
PASS  page loads (frontend)
PASS  JavaScript bundle /assets/index-n2r-bMBg.js
PASS  backend /health
PASS  forecast via backend -> Open-Meteo
PASS  history contains e2e-125142 (Postgres write + read)
PASS  unknown path is the SPA, not an error
```

**Re-deploy under traffic.** Build #5 ran while a loop requested
`/health` twice a second: the build took **55 s**, and all **43/43**
requests answered `200` — the rolling update (`maxUnavailable: 0`,
`preStop` sleep, lesson 20 §17.4) replaced every pod without a dropped
request. The searches from builds #4 and #5 were both still in the
history: the database survived the re-deploy. The app itself, with the
build tag at the bottom and the pipeline's test searches in the history:

![The Weather Board app deployed by Jenkins](images/21-weather-app.png)

> **Common pitfall: Postgres hangs at start-up, no errors, then gets
> restarted forever.** Builds #2 and #3 timed out in "Wait for rollout".
> The log stopped after `redo done` / `server started`; the processes sat
> in `ep_poll`; and the kernel log (`dmesg`) showed
> `apparmor="DENIED" operation="signal" … comm="postgres" … signal=urg`.
> The cause is an Ubuntu hardening setting,
> `kernel.apparmor_restrict_unprivileged_unconfined = 1` (default on
> Ubuntu 26.04). With it, the switch of every new container to its
> AppArmor profile is "converted to stacking" (`dmesg` says so), and the
> stacked profile `cri-containerd.apparmor.d//&unconfined` blocks signals
> between processes of the same container — Postgres wakes its helper
> processes with signals. (`gosu`, which the image uses to switch from
> root to `postgres`, hung the same way.) **The fix, once per node**
> (root):
>
> ```bash
> echo "kernel.apparmor_restrict_unprivileged_unconfined = 0" > /etc/sysctl.d/99-k3s-apparmor-unconfined.conf
> sysctl --system
> ```
>
> Containers started **after** that get the plain
> `cri-containerd.apparmor.d (enforce)` profile again — still protected
> by AppArmor, just not stacked (check: `cat /proc/<pid>/attr/current`).
> Already-running containers keep the old profile until they restart.
> If you can't change the node, exempt only the affected pod instead:
> `securityContext: { appArmorProfile: { type: Unconfined } }`. Our
> StatefulSet also runs Postgres as its own user (70), so `gosu` isn't
> needed at all.

> **Common pitfall: the fix is applied, but the pod doesn't change.** A
> StatefulSet replaces its pods one by one and **waits for each to become
> Ready** — a pod that is broken never becomes Ready, so the corrected
> template never arrives. This is documented Kubernetes behaviour: delete
> the stuck pod once (`kubectl -n weather delete pod postgres-0`, an admin
> step — the deploy account may not delete pods), and the StatefulSet
> recreates it from the new template.

---

## 8. Pipeline: scripts on Windows and Linux

[`pipelines/run-scripts.Jenkinsfile`](pipelines/run-scripts.Jenkinsfile)
runs a system report on a Linux and a Windows machine **in parallel**:
[`scripts/system-report.sh`](scripts/system-report.sh) with `sh`,
[`scripts/system-report.ps1`](scripts/system-report.ps1) with `powershell`
(plus a classic `bat` command). Both fail the stage if the disk is fuller
than the `THRESHOLD` parameter.

```groovy
pipeline {
    agent none
    stages {
        stage('Reports') {
            parallel {
                stage('Linux')   { agent { label 'linux' }   steps { sh 'bash 22-jenkins-cicd/scripts/system-report.sh' } }
                stage('Windows') { agent { label 'windows' } steps { bat 'ver && whoami'; powershell '...' } }
            }
        }
    }
}
```

### 8.1 Add the Windows agent

**On Jenkins: Manage Jenkins → Nodes → New Node** → name
`windows-laptop`, **Permanent Agent** → **Create**:

| Field | Value |
|---|---|
| Number of executors | `1` |
| Remote root directory | `C:\Users\<you>\AppData\Local\jenkins-agent` |
| Labels | `windows` |
| Usage | **Only build jobs with label expressions matching this node** |
| Launch method | **Launch agent by connecting it to the controller**, tick **Use WebSocket** |

![The windows-laptop node: label windows, launch by connecting to the controller](images/15-windows-node-config.png)

**Save**, open the node: Jenkins shows the command to start the agent,
with a **secret** for this node (treat it like a password).

**WebSocket** = the agent connects **out** to Jenkins over the normal
HTTPS port. Nothing on the laptop accepts connections, so it works behind
NAT and through Traefik — no extra port anywhere.

### 8.2 Start the agent on Windows

The agent is `agent.jar` from your Jenkins, on **Java 17+**. A portable
Java needs no admin rights (PowerShell):

```powershell
$a = "$env:LOCALAPPDATA\jenkins-agent"
New-Item -ItemType Directory -Force $a | Out-Null

# Java 21 runtime (Eclipse Temurin), unpacked into the agent folder
Invoke-WebRequest "https://api.adoptium.net/v3/binary/latest/21/ga/windows/x64/jre/hotspot/normal/eclipse" -OutFile "$env:TEMP\jre21.zip"
Expand-Archive "$env:TEMP\jre21.zip" -DestinationPath "$a\jre-tmp" -Force
Move-Item (Get-ChildItem "$a\jre-tmp" -Directory)[0].FullName "$a\jre"
Remove-Item -Recurse "$a\jre-tmp", "$env:TEMP\jre21.zip"

# The agent program, from your Jenkins
Invoke-WebRequest "https://jenkins.143.14.22.130.nip.io/jnlpJars/agent.jar" -OutFile "$a\agent.jar"

# The node's secret (from the node page) into a file, so it isn't in your command history
Set-Content -NoNewline "$a\secret-file" "PASTE-THE-SECRET-HERE"

Start-Process "$a\jre\bin\java.exe" -WindowStyle Hidden -WorkingDirectory $a `
  -RedirectStandardError "$a\agent.log" -ArgumentList `
  "-jar `"$a\agent.jar`" -url https://jenkins.143.14.22.130.nip.io/ -secret @`"$a\secret-file`" -name windows-laptop -webSocket -workDir `"$a`""
Get-Content "$a\agent.log" -Tail 2
```

```text
INFO: WebSocket connection open
INFO: Connected
```

**Manage Jenkins → Nodes** now lists it next to the built-in node, with
its OS, disk space and clock difference:

![Nodes: Built-In Node (Linux) and windows-laptop (Windows 11)](images/14-nodes.png)

The node is **online**. (Windows' own Java 8 is too old:
`java -version` must say 17 or newer. The agent stops when you sign out;
for a permanent agent, run it as a Windows service, for example with
WinSW.)

### 8.3 The job and a run

Job **`run-scripts`** (§5.2, Script Path
`22-jenkins-cicd/pipelines/run-scripts.Jenkinsfile`) → **Build Now**.
Both machines report at the same time:

```text
[2026-12-01T12:28:44.329Z] Running on Jenkins in /var/lib/jenkins/workspace/run-scripts
[2026-12-01T12:28:45.488Z] Running on windows-laptop in C:/Users/tonmoy/AppData/Local/jenkins-agent/workspace/run-scripts
[2026-12-01T12:28:45.771Z] host      : lucky-heron
[2026-12-01T12:28:45.771Z] os        : Ubuntu 26.04.1 LTS
[2026-12-01T12:28:45.771Z] user      : jenkins
[2026-12-01T12:28:45.771Z] disk /    : 20% used (limit 90%)
[2026-12-01T12:28:45.771Z] OK
[2026-12-01T12:30:08.376Z] Microsoft Windows [Version 10.0.26300.9974]
[2026-12-01T12:30:14.420Z] host      : LAPTOP-V1NVBB98
[2026-12-01T12:30:14.420Z] os        : Microsoft Windows 11 Home (10.0.26300)
[2026-12-01T12:30:14.420Z] user      : tonmoy
[2026-12-01T12:30:14.420Z] disk C:   : 88% used (limit 90%)
[2026-12-01T12:30:14.420Z] OK
Completed run-scripts #1 : SUCCESS
```

The **Pipeline Overview** draws the two parallel branches; the Windows
one shows the PowerShell output:

![run-scripts: Linux and Windows stages in parallel](images/19-run-scripts-parallel.png)

Each stage checked the repository out **on its own machine** (Linux:
`/var/lib/jenkins/workspace/…`, Windows: `C:/…/workspace/…`) and ran the
script from there. Note the Windows disk: 88 % — **Build with
Parameters** with `THRESHOLD` = `85` turns that stage red.

| Step | Runs | On |
|---|---|---|
| `sh '…'` | `/bin/sh -c` | Linux / macOS agents |
| `bat '…'` | `cmd.exe /c` | Windows agents |
| `powershell '…'` | Windows PowerShell 5.1 (`powershell.exe`) | Windows agents |
| `pwsh '…'` | PowerShell 7 (`pwsh`), if installed | any |

---

## 9. Security checklist

What this lab does, and why:

| Risk | What we did |
|---|---|
| Console open to the internet | HTTPS (Let's Encrypt) on the class VM; on a clean VM, port 8080 only for your IP. Setup wizard finished immediately; anonymous access off (`403`) |
| Jenkins holds cluster-admin | no: a ServiceAccount limited to namespace `weather`, no delete, no Secrets elsewhere (§7.1) |
| Jenkins runs as root | no: user `jenkins`; image builds rootless (Podman); one sudo rule for one fixed script without arguments (§7.3) |
| SSH to servers with a powerful account | user `monitor` without sudo; key only in Jenkins (§6) |
| Secrets in logs or files | credentials are handed to steps only while they run and masked in logs; the kubeconfig and keys were deleted after uploading |
| Builds on the controller | the lab uses the built-in node; in production set its executors to 0 and build on agents (§5.3) |
| Windows agent exposed | it only connects out (WebSocket); nothing listens on the laptop |

---

## 10. Clean up

Newest piece first. (Ran on 2026-12-01; every check in step 6 came back
as shown.)

**1. Windows laptop** (PowerShell):

```powershell
# The agent (§8.2)
Get-CimInstance Win32_Process -Filter "Name='java.exe'" |
  Where-Object CommandLine -like '*jenkins-agent*' |
  ForEach-Object { Stop-Process -Id $_.ProcessId -Force }
Remove-Item -Recurse -Force "$env:LOCALAPPDATA\jenkins-agent"

# Jenkins in Docker (§4.1), its home volume, its image
docker rm -f jenkins
docker volume rm jenkins_home
docker rmi jenkins/jenkins:lts-jdk21
```

**2. The app and the Jenkins route (cluster admin):**

```bash
kubectl --context k3s-dev delete namespace weather    # app, database volume, deploy account
kubectl --context k3s-dev delete namespace jenkins    # Class VM: Ingress + certificate
```

**3. On the VM (root): the images Jenkins imported into k3s:**

```bash
k3s ctr -n k8s.io images ls -q | grep '^localhost/three-tier-' | xargs -r k3s ctr -n k8s.io images rm
```

**4. Jenkins, Podman, Java, and what we added for them:**

```bash
systemctl disable --now jenkins
loginctl disable-linger jenkins
DEBIAN_FRONTEND=noninteractive apt purge -y jenkins podman uidmap openjdk-21-jre-headless
DEBIAN_FRONTEND=noninteractive apt autoremove --purge -y
rm -rf /var/lib/jenkins /var/cache/jenkins /var/log/jenkins
rm -rf /etc/systemd/system/jenkins.service.d && systemctl daemon-reload   # UTC drop-in (§3.5)
rm -f /etc/apt/sources.list.d/jenkins.list /etc/apt/keyrings/jenkins-keyring.asc
rm -f /etc/sudoers.d/jenkins-k3s-import /usr/local/sbin/k3s-import-images
sed -i '/^jenkins:/d' /etc/subuid /etc/subgid
userdel jenkins 2>/dev/null; userdel -r monitor
```

**5. Firewall:**

```bash
ufw delete allow from YOUR_PUBLIC_IP to any port 8080 proto tcp
# Class VM instead:
ufw delete allow from 10.42.0.0/16 to any port 8080 proto tcp
```

**6. Verify:**

```bash
systemctl status jenkins 2>&1 | head -1          # Unit jenkins.service could not be found.
dpkg -l | grep -E 'jenkins|podman|openjdk'       # no output
ss -tlnp | grep :8080                            # no output
id monitor 2>&1                                  # no such user
k3s ctr -n k8s.io images ls -q | grep localhost/ # no output
```

```powershell
docker ps -a --filter name=jenkins     # only the header line
Test-Path "$env:LOCALAPPDATA\jenkins-agent"   # False
```

---

## If it breaks

First look: the build's **Console Output**; the Jenkins log
(`journalctl -u jenkins -e` / `docker logs jenkins`); for the app,
`kubectl -n weather get pods` and `kubectl -n weather describe pod NAME`.

| Symptom | Cause | Fix |
|---|---|---|
| `apt update`: `NO_PUBKEY 7198F4B714ABFC68` | old Jenkins key | current key file (§3.2) |
| Jenkins won't start, log mentions Java version | Java older than 17 | `openjdk-21-jre-headless` (§3.1) |
| CLI: `Jenkins URL is not configured` / `Unexpected request origin` | Jenkins URL not set, or CLI uses another address | §3.5 step 4; use that URL |
| Class VM: Traefik `404` / `504` for `jenkins.…nip.io` | Ingress not applied, or UFW blocks pods → 8080 | §3.4 |
| First build ignores parameters | parameters only exist after the first run | build again (§6.3 pitfall) |
| `Host key verification failed` (§6) | server not in `jenkins`'s `known_hosts` | `ssh-keyscan` as `jenkins` (§6.1) |
| `Permission denied (publickey)` (§6) | wrong key in the credential, or `authorized_keys` permissions | key pair from §6.1; `.ssh` 700, file 600, owner `monitor` |
| `No such DSL method 'sshagent'` | SSH Agent plugin missing | install it (§3.5) |
| Podman: `short-name … did not resolve to an alias` | short image name in a Dockerfile | full names (§7.2 pitfall) |
| Podman: `cannot find UID/GID for user jenkins` / `newuidmap` errors | no subuid range or `uidmap` missing | §7.2 |
| `sudo: a password is required` in Import | sudoers rule missing or command path differs | §7.3; the Jenkinsfile must call exactly `/usr/local/sbin/k3s-import-images` |
| `kubectl`: `forbidden … cannot … in namespace "weather"` | the deploy Role lacks that verb/resource | add it to `setup/deployer.yaml` (admin) |
| `warning … /etc/rancher/k3s/config.yaml: permission denied` | on a k3s node `kubectl` is k3s itself | `K3S_CONFIG_FILE=/nonexistent` (in the Jenkinsfile) |
| Pods `ErrImagePull` for `localhost/three-tier-…` | the image wasn't imported, or tag `latest` (always pulled) | check the Import stage; use a unique tag |
| "Wait for rollout" times out on postgres | AppArmor signal block (§7.5 pitfall) | `dmesg \| grep DENIED`; statefulset fix |
| Fixed manifest, pod unchanged | StatefulSet waits for a Ready pod | delete the stuck pod once (§7.5 pitfall) |
| Smoke test: version is the old tag | Ingress still sends to old pods, or rollout incomplete | the stage retries 60 s; check `kubectl -n weather get pods` |
| Windows agent: `SEVERE … 403` / not connecting | wrong secret or node name | copy both from the node page again |
| Windows stage waits forever | agent offline | start it (§8.2); node page shows the reason |
| Agent shows offline after Jenkins restarted, though its process runs | the WebSocket (through Traefik) went half-open; the agent only notices at its next ping, minutes later | restart the agent (§8.2 command) |
| `powershell` step: `… cannot be loaded because running scripts is disabled` | the Windows execution policy (ours was `RemoteSigned`, which allows files cloned with Git) | call the script as `powershell -ExecutionPolicy Bypass -File …` |

---

**Next:** [23 — CI/CD with GitOps: Argo CD and Argo Rollouts](../23-argocd-gitops/) — the same app, deployed by an agent inside the cluster that pulls from Git.
