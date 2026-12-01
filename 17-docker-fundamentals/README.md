# 17 — Docker Fundamentals & Containerizing the Three-Tier App

> Until now the Weather Board app has run directly on EC2 instances: Node.js,
> PM2 and Nginx installed on the machine (or baked into lesson 12's AMI),
> the app copied on top. This lesson packages each tier into a **container
> image** instead — one file that carries the app *and everything it needs
> to run* — builds and tests the images on a laptop, installs Docker on an
> EC2 instance, and pushes the images to Docker Hub and AWS ECR.
> [Lesson 18](../18-docker-compose/) then runs the whole stack from those
> images with Docker Compose.

> **Verification status:** every command and output below was run for real
> (Docker 29 on a laptop, Docker 29.9 on an Ubuntu 24.04 EC2 instance,
> `ap-southeast-1`), except §16's `docker push` to **Docker Hub** — that
> needs your own Docker Hub account, so its output is not shown.

**Contents**

| Part | Sections |
|---|---|
| Theory | [1 Why containers](#1-why-move-from-vms-to-containers) · [2 What a container really is](#2-what-a-container-really-is) · [3 Docker architecture](#3-docker-architecture) · [4 Docker vs VMs](#4-docker-vs-virtual-machines--performance--resources) · [5 Benefits for our app](#5-benefits-of-containerization-for-the-three-tier-app) |
| Docker on EC2 | [6 Install Docker on EC2](#6-installing-docker-on-an-ec2-instance) |
| Core concepts | [7 Images vs containers](#7-images-vs-containers) · [8 Docker networking](#8-docker-networking-in-depth) · [9 Dockerfile best practices](#9-writing-dockerfiles--best-practices) |
| Containerize the app | [10 Analyze backend](#10-analyzing-the-backend-for-containerization) · [11 Backend Dockerfile](#11-the-backend-dockerfile) · [12 Analyze frontend](#12-analyzing-the-frontend-for-containerization) · [13 Frontend Dockerfile (multi-stage)](#13-the-frontend-dockerfile--multi-stage-build) |
| Build, test, ship | [14 Build](#14-building-the-images) · [15 Test locally](#15-testing-the-containers-locally) · [16 Docker Hub](#16-pushing-images-to-docker-hub) · [17 ECR](#17-aws-elastic-container-registry-ecr) · [18 Clean up](#18-clean-up) |

Files this lesson adds:

```text
backend/Dockerfile, backend/.dockerignore        the backend image
frontend/Dockerfile, frontend/.dockerignore      the frontend image (multi-stage)
frontend/nginx.conf.template                     Nginx config inside the frontend image
17-docker-fundamentals/
├── main.tf, outputs.tf, ...                     one EC2 Docker host + two ECR repositories
└── examples/                                    the "what not to ship" Dockerfiles, for comparison
```

---

## 1. Why move from VMs to containers?

Look at what it took to get one backend instance running in lessons 12-16:

1. Start from Ubuntu, install Node.js, PM2, Nginx, the AWS CLI —
   **lesson 12 baked these into an AMI** (a builder instance, a shutdown,
   a snapshot: several minutes per image).
2. Ship the app separately: zip it, upload to S3, download it in
   `user_data`, unzip, write a `.env`, `pm2 start`
   ([lesson 15](../15-github-actions-asg/)).
3. Hope the versions line up: the AMI has Node 20, did the developer test
   on Node 22? Did `npm ci` on the CI runner produce the same
   `node_modules` the instance needs?

Each step is a place for "works on my machine" to creep in. The machine
and the app are two separate things that have to be kept in sync.

A **container image** removes that gap. It packages:

- the app's code,
- its runtime (the exact Node.js version),
- its libraries (`node_modules`),
- the OS files it needs (a minimal Linux userland),
- and how to start it (`node src/server.js`)

…into **one artifact** with one name, for example
`three-tier-backend:a1bed92`. The same artifact runs on your laptop, in
CI and on EC2, and it behaves the same everywhere because it brings its
own environment. The machine only needs one thing installed: a container
runtime (Docker).

| | VM / AMI approach (lessons 08-16) | Container approach (lessons 17-18) |
|---|---|---|
| What you ship | AMI (runtime) **+** a zip of the app | one image (runtime + app) |
| Build time for a change | new zip ~seconds, new AMI ~minutes | `docker build`, cached layers ~seconds (§14) |
| Start time | new instance: tens of seconds to minutes | new container: ~0.3 s (§4) |
| Same thing in dev and prod? | no: laptop ≠ AMI | yes: the same image |
| Size | 8 GB+ EBS root volume per instance | 27-66 MB compressed per image (§17) |

## 2. What a container really is

A container is **not** a small VM. It is an **ordinary Linux process**
that the kernel has been told to isolate. Three Linux kernel features do
all the work; Docker just drives them.

```mermaid
flowchart TB
    subgraph host["One Linux host, one kernel"]
        direction TB
        subgraph c1["container: backend"]
            p1["node src/server.js<br/>(PID 1 inside, PID 3218 on the host)"]
        end
        subgraph c2["container: db"]
            p2["postgres"]
        end
        k["Linux kernel<br/>namespaces = what a process can SEE<br/>cgroups = how much it can USE<br/>overlayfs = its layered filesystem"]
        c1 --> k
        c2 --> k
    end
```

| Kernel feature | What it does | Seen live below |
|---|---|---|
| **Namespaces** | Give a process its own *view* of the system: its own process list (`pid`), network interfaces and IPs (`net`), filesystem mounts (`mnt`), hostname (`uts`), users (`user`), IPC. | backend sees itself as PID 1; the host sees PID 3218 |
| **cgroups** (control groups) | Limit and account for *resources*: CPU, memory, disk I/O, number of processes. | `--memory 64m --cpus 0.5` becomes `memory.max` / `cpu.max` |
| **Union filesystem** (overlayfs) | Stack read-only image layers plus one thin writable layer, so 10 containers from one image share the same files on disk. | `docker history`, §7 |

Proof, on the EC2 instance from §6 with the app running (§15 steps on EC2):

```console
$ PID=$(docker inspect -f '{{.State.Pid}}' backend)
$ ps -o pid,user,cmd -p $PID              # the HOST's view
    PID USER     CMD
   3218 ubuntu   node src/server.js
$ docker exec backend ps -o pid,user,args  # the CONTAINER's view
PID   USER     COMMAND
    1 node     {MainThread} node src/server.js
   60 node     ps -o pid,user,args

$ for n in pid net mnt uts; do echo "$n host=$(readlink /proc/1/ns/$n) ctr=$(readlink /proc/$PID/ns/$n)"; done
pid host=pid:[4026531836] ctr=pid:[4026532292]
net host=net:[4026531833] ctr=net:[4026532294]
mnt host=mnt:[4026531832] ctr=mnt:[4026532219]
uts host=uts:[4026531838] ctr=uts:[4026532220]
```

Different namespace IDs mean different, separate views. The process
itself is plain `node`, running on the host's kernel, visible in the
host's `ps`. There is no second operating system.

> **Notice the user column.** Inside, the process runs as `node`; the host
> calls the same process `ubuntu`. Both are UID 1000. Users are just
> numbers to the kernel, and (unless user namespaces are enabled) the
> container shares them with the host. That is why §9 insists on a
> non-root `USER`: **root in a container is UID 0 on the host.**

cgroups, also live:

```console
$ docker run -d --name limited --memory 64m --cpus 0.5 alpine:3.22 sleep 300
$ LP=$(docker inspect -f '{{.State.Pid}}' limited); CG=$(cut -d: -f3 /proc/$LP/cgroup)
$ cat /sys/fs/cgroup$CG/memory.max /sys/fs/cgroup$CG/cpu.max
67108864            # 64 MiB, in bytes
50000 100000        # 50 ms of CPU per 100 ms = half a core
```

Docker's flags turned into two numbers in kernel files. If the process
tries to use more than 64 MiB, the kernel kills it (exit code 137, "OOM
killed").

## 3. Docker architecture

```mermaid
flowchart LR
    cli["docker CLI<br/>(docker build / run / push)"] -->|"REST API over<br/>/var/run/docker.sock"| dockerd
    subgraph engine["Docker Engine (on the host)"]
        dockerd["dockerd<br/>images, networks, volumes, builds (BuildKit)"]
        containerd["containerd<br/>container lifecycle, image pulls"]
        shim["containerd-shim<br/>(one per container)"]
        runc["runc<br/>creates the namespaces + cgroups,<br/>starts the process, exits"]
        dockerd --> containerd --> shim --> runc
    end
    registry[("Registry<br/>Docker Hub / ECR")]
    dockerd <-->|"pull / push"| registry
```

| Piece | Job |
|---|---|
| **docker CLI** | The command you type. It does nothing itself: it sends API calls to `dockerd`. It can talk to a remote engine (`DOCKER_HOST`), which is how Docker Desktop works: the CLI runs on Windows/macOS, the engine runs in a small Linux VM. |
| **dockerd** (Docker daemon) | The server. Manages images, containers, networks, volumes; runs builds with **BuildKit**. |
| **containerd** | Industry-standard container runtime (also used by Kubernetes). Pulls images, manages container lifecycles. |
| **runc** | The low-level tool that actually asks the kernel for namespaces + cgroups and starts the process. Exits once the container is running; the **shim** stays as the container's parent, so `dockerd` can restart without killing containers. |
| **Registry** | Stores images: Docker Hub (public default), AWS ECR, GitHub Container Registry, Harbor, … |
| **OCI** | The Open Container Initiative standards for image format and runtime. An image built by Docker runs on containerd, Podman, Kubernetes, ECS: same format. |

Docker's main **objects**: images, containers, networks, volumes. Each has
the same verbs: `docker image ls`, `docker container ls` (= `docker ps`),
`docker network ls`, `docker volume ls`, plus `inspect` and `rm`.

> **Common pitfall: `permission denied while trying to connect to the
> Docker daemon socket at unix:///var/run/docker.sock`.** The CLI talks to
> `dockerd` through that socket, which only `root` and the `docker` group
> can open. Fix: `sudo usermod -aG docker $USER`, then log out and back in
> (or start a new SSM session). Note what this means: anyone in the
> `docker` group can start a container that mounts `/` from the host. It
> is **root-equivalent**; add only trusted users.

## 4. Docker vs virtual machines — performance & resources

```mermaid
flowchart TB
    subgraph vm["Virtual machines"]
        direction TB
        a1["App A"] --- g1["Guest OS (full kernel)"]
        a2["App B"] --- g2["Guest OS (full kernel)"]
        g1 --- hv["Hypervisor (Nitro on EC2)"]
        g2 --- hv
        hv --- hw1["Hardware"]
    end
    subgraph ct["Containers"]
        direction TB
        b1["App A + its libs"] --- eng["Docker Engine"]
        b2["App B + its libs"] --- eng
        eng --- hk["ONE host OS kernel"]
        hk --- hw2["Hardware (or a VM — e.g. EC2)"]
    end
```

| | Virtual machine | Container |
|---|---|---|
| Isolation unit | whole machine, own kernel | process, **shared** kernel |
| Start time | boot an OS: tens of seconds+ | start a process: **~0.3 s** measured below |
| Image size | GBs (full OS) | MBs (just the userland the app needs) |
| Memory overhead | a whole OS per VM | the app's own memory, nearly nothing else |
| Density | a few per host | dozens to hundreds per host |
| Security boundary | strong (hardware virtualization) | weaker (one kernel bug affects all containers) |
| Run a different OS kernel? | yes (Windows next to Linux) | no: Linux containers need a Linux kernel |

Measured on the lesson's t3.small instance (2 vCPU, 2 GB):

```console
$ for i in 1 2 3; do s=$(date +%s%N); docker run --rm alpine:3.22 true; e=$(date +%s%N); echo "run $i: $(( (e-s)/1000000 )) ms"; done
run 1: 327 ms
run 2: 337 ms
run 3: 341 ms

$ docker stats --no-stream --format '{{.Name}}\t{{.CPUPerc}}\t{{.MemUsage}}'
frontend    0.00%   3.402MiB / 1.861GiB
backend     0.58%   29.51MiB / 1.861GiB
db          0.02%   25.45MiB / 1.861GiB
```

The **whole three-tier app**, Nginx + Node + Postgres, uses ~58 MB of RAM
on one machine. In lesson 11 the same app needed three EC2 instances
(frontend, backend, plus RDS).

**Containers and VMs are not rivals.** On AWS your containers run *inside*
an EC2 VM: the VM gives hardware isolation between AWS customers, and the
containers pack your apps densely inside it. Lesson 18 runs all three
tiers as containers on **one** EC2 instance.

## 5. Benefits of containerization for the three-tier app

What each earlier lesson did by hand, and what replaces it:

| Lessons 08-16 (VMs) | With containers |
|---|---|
| Lesson 12 bakes Node + PM2 + Nginx into an AMI | `FROM node:24-alpine` / `FROM nginx:1.30-alpine`: runtime is part of the image |
| Zip + S3 + `user_data` downloads the app | `docker pull` the image from a registry (ECR) |
| `.env` written by `user_data` | `-e` / `--env-file` at `docker run` (lesson 18: Compose `.env`) |
| PM2 cluster mode: 2 Node processes for zero-downtime reloads | one process per container; run 2 containers instead (lesson 18) |
| PM2 restarts a crashed app | Docker restart policies (`--restart unless-stopped`) |
| ALB health check on `/health` | `HEALTHCHECK` in the image; Docker marks the container `(healthy)` |
| Rollback = re-point S3 `current/` + instance refresh | run the previous image tag: `backend:<old-sha>` |
| Nginx + backend + DB on separate instances, security groups between them | separate containers on private Docker networks (§8, lesson 18) |

And the property that matters most for CI/CD: **build once, run
anywhere.** The image tested in CI is byte-for-byte the image that runs
in production.

## 6. Installing Docker on an EC2 instance

### 6.1 Create the instance (and the ECR repositories for §17)

```bash
cd 17-docker-fundamentals
cp terraform.tfvars.example terraform.tfvars
cp backend.hcl.example backend.hcl          # fill in your account ID
terraform init -backend-config=backend.hcl
terraform apply
```

(The state bucket from [`04-remote-state-s3/bootstrap`](../04-remote-state-s3/)
must exist. If you destroyed it, `terraform apply` there first.)

```console
Apply complete! Resources: 10 added, 0 changed, 0 destroyed.

Outputs:
ecr_registry = "738928894806.dkr.ecr.ap-southeast-1.amazonaws.com"
ecr_repositories = {
  "backend" = "738928894806.dkr.ecr.ap-southeast-1.amazonaws.com/three-tier-terraform-17/backend"
  "frontend" = "738928894806.dkr.ecr.ap-southeast-1.amazonaws.com/three-tier-terraform-17/frontend"
}
instance_id = "i-06bb6b5ea9e84ccfc"
ssm_command = "aws ssm start-session --target i-06bb6b5ea9e84ccfc --profile ostad --region ap-southeast-1"
```

The instance is plain Ubuntu 24.04 in the default VPC with **no inbound
ports**. You connect through SSM Session Manager, like in lessons 13-16.

> **See it in the console** (region: Asia Pacific (Singapore) `ap-southeast-1`, top-right):
> **EC2** → **Instances** → `three-tier-terraform-17-docker-host` → **Security** tab: the security group has **no inbound rules**.
> To open a shell without the CLI: select the instance → **Connect** → **Session Manager** tab → **Connect**.

### 6.2 Install Docker Engine (official repository)

Open a shell on the instance (`terraform output -raw ssm_command`, or the
console's **Connect** button), then:

```bash
sudo -i                                  # Session Manager starts as ssm-user; become root

# 1. Docker's apt repository and its signing key
apt-get update
apt-get install -y ca-certificates curl
install -m 0755 -d /etc/apt/keyrings
curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
chmod a+r /etc/apt/keyrings/docker.asc
echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] \
  https://download.docker.com/linux/ubuntu $(. /etc/os-release && echo "$VERSION_CODENAME") stable" \
  > /etc/apt/sources.list.d/docker.list

# 2. Engine, CLI, containerd, and the buildx + compose plugins
apt-get update
apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin

# 3. Let the ubuntu user run docker without sudo (root-equivalent: see §3)
usermod -aG docker ubuntu

# 4. The AWS CLI — Ubuntu does not ship it, and §17 needs it to log in to ECR
snap install aws-cli --classic
```

Verify:

```console
$ systemctl is-active docker
active
$ docker version --format 'client {{.Client.Version}} server {{.Server.Version}}'
client 29.9.2 server 29.9.2
$ docker compose version
Docker Compose version v5.6.1
$ docker run --rm hello-world | head -2

Hello from Docker!
```

`hello-world` proves the whole chain from §3: the CLI asked `dockerd`,
which pulled an image from Docker Hub, and containerd + runc started it.

> **Common pitfall: `apt install docker.io`.** Ubuntu's own `docker.io`
> package works, but it is usually several versions behind and doesn't
> include the `docker compose` v2 plugin. Use Docker's repository as above.

> **Common pitfall: `aws: not found` when logging in to ECR.** Unlike
> Amazon Linux, Ubuntu AMIs have no AWS CLI. `aws ecr get-login-password`
> fails, the login gets an empty password ("password is empty"), and the
> pull fails with `no basic auth credentials`. Step 4 above prevents it.

On a **laptop**: install **Docker Desktop** (Windows/macOS). It runs the
same engine inside a small Linux VM and puts the `docker` CLI on your PATH.
All the local commands in this lesson ran on Docker Desktop.

## 7. Images vs containers

| Image | Container |
|---|---|
| Read-only template: files + metadata (start command, env, ports) | A running (or stopped) **instance** of an image |
| Built with `docker build`, stored in a registry | Created with `docker run` (= `create` + `start`) |
| Made of stacked, cached **layers** | Image layers **+ one thin writable layer** of its own |
| Identified by `name:tag` and a content digest `sha256:…` | Identified by name or ID |
| Like a class / an AMI | Like an object / an EC2 instance |

One image, many containers: run the backend image three times and you get
three containers sharing the same read-only layers on disk, each with its
own writable layer, IP and process.

**Layers.** Each Dockerfile instruction that changes files makes a
layer. `docker history` shows them:

```console
$ docker history three-tier-frontend --format '{{.Size}}\t{{.CreatedBy}}' | head -6
0B      HEALTHCHECK {Test:[CMD-SHELL wget -qO- http:…
0B      EXPOSE [80/tcp]
150kB   COPY /src/dist /usr/share/nginx/html # build…
942B    COPY nginx.conf.template /etc/nginx/template…
0B      ENV BACKEND_URL=http://backend:3000
49.4MB  RUN /bin/sh -c set -x     && apkArch="$(cat …     ← from the nginx base image
```

Our app adds **150 kB** on top of the nginx base image. Every machine that
already has the base layers downloads only that.

**The writable layer is temporary.** Anything a container writes outside
a volume is lost when the container is removed:

```console
$ docker run --name scratch alpine:3.22 sh -c 'echo hello > /note.txt'
$ docker diff scratch                       # what this container changed vs. its image
A /note.txt
$ docker rm scratch                         # the writable layer is deleted with the container
$ docker run --rm alpine:3.22 cat /note.txt # a new container from the same image
cat: can't open '/note.txt': No such file or directory
```

That is why Postgres's data goes in a **volume** (lesson 18 §5).

Container lifecycle:

```mermaid
stateDiagram-v2
    [*] --> created: docker create
    created --> running: docker start
    running --> exited: process ends / docker stop
    exited --> running: docker start
    running --> paused: docker pause
    paused --> running: docker unpause
    exited --> [*]: docker rm
```

Everyday commands:

| Command | What it does |
|---|---|
| `docker pull IMAGE` | download an image |
| `docker images` | list local images |
| `docker run -d --name N -p 8080:80 IMAGE` | start a container in the background, publish a port |
| `docker ps` / `docker ps -a` | running / all containers |
| `docker logs -f N` | follow its stdout/stderr |
| `docker exec -it N sh` | open a shell *inside* it |
| `docker stop N` / `docker rm N` | stop (SIGTERM, then SIGKILL after 10 s) / delete |
| `docker inspect N` | everything about it, as JSON |
| `docker system df` / `docker system prune` | disk usage / remove unused data |

## 8. Docker networking in depth

### 8.1 The network drivers

```console
$ docker network ls
NAME          DRIVER
bridge        bridge     ← the default network ("docker0")
host          host
none          null
weather-net   bridge     ← a user-defined bridge (we create it in §15)
```

| Driver | What it gives a container | Use it for |
|---|---|---|
| `bridge` (default `bridge` network) | private IP on `docker0` (172.17.0.0/16); outbound internet via NAT; **no name resolution** between containers | quick one-off containers |
| **user-defined `bridge`** (`docker network create …`) | private IP on its own Linux bridge; outbound NAT; **built-in DNS: containers find each other by name** | **every multi-container app** (this lesson and Compose) |
| `host` | no network isolation: shares the host's interfaces and ports | max performance, or tools that must see the host network. Linux only |
| `none` | only a loopback interface | jobs that must have no network at all |
| `overlay` | one network spanning **many hosts** (Docker Swarm) | multi-host clusters (Kubernetes uses its own CNI instead) |
| `macvlan` / `ipvlan` | the container gets its own address on the physical LAN | legacy apps that must look like a physical machine |

### 8.2 How a bridge network actually works

On the EC2 host, with `db`, `backend` and `frontend` running on
`weather-net`, and the frontend published on port 80:

```mermaid
flowchart TB
    internet(("client")) -->|":80"| eth0["host eth0<br/>172.31.8.212"]
    eth0 -->|"iptables DNAT<br/>:80 → 172.18.0.4:80"| br["Linux bridge br-8d8413fe98db<br/>172.18.0.1/16 (gateway)"]
    br --- v1["veth…"] --- c1["frontend<br/>eth0 172.18.0.4"]
    br --- v2["veth…"] --- c2["backend<br/>eth0 172.18.0.3"]
    br --- v3["veth…"] --- c3["db<br/>eth0 172.18.0.2"]
    c2 -.->|"outbound: iptables MASQUERADE<br/>(source NAT to the host IP)"| eth0
```

The host's real interfaces (EC2, Linux):

```console
$ ip -br addr | grep -E 'docker0|br-'
docker0          DOWN    172.17.0.1/16       ← default bridge, no containers on it right now
br-8d8413fe98db  UP      172.18.0.1/16       ← weather-net

$ ip -br link | grep veth
vethd6e707c@if2  UP
vethbd5eb01@if2  UP
vethf97cafe@if2  UP                          ← one veth per container

$ ip -o link show master br-8d8413fe98db | awk '{print $2, $9, $10}'
vethd6e707c@if2: br-8d8413fe98db state       ← all three plugged into weather-net's bridge
vethbd5eb01@if2: br-8d8413fe98db state
vethf97cafe@if2: br-8d8413fe98db state
```

The pieces:

1. **Linux bridge** (`br-…`): a virtual network switch inside the kernel.
   One per Docker bridge network. Its IP (`172.18.0.1`) is the containers'
   default gateway.
2. **veth pair**: a virtual cable with two ends. One end is the
   container's `eth0` (in its own network namespace); the other end,
   `vethXXXX`, is plugged into the bridge on the host.
3. **NAT (iptables)**: for traffic *leaving*, a `MASQUERADE` rule rewrites
   the container's source IP to the host's, so replies come back. For
   traffic *arriving* on a published port, a `DNAT` rule forwards it to
   the container:

```console
$ sudo iptables -t nat -S DOCKER | grep -v '^-N'
-A DOCKER ! -i br-8d8413fe98db -p tcp -m tcp --dport 80 -j DNAT --to-destination 172.18.0.4:80
$ sudo iptables -t nat -S POSTROUTING | grep -i masq
-A POSTROUTING -s 172.18.0.0/16 ! -o br-8d8413fe98db -j MASQUERADE
-A POSTROUTING -s 172.17.0.0/16 ! -o docker0 -j MASQUERADE
```

`-p 80:80` added exactly one DNAT rule: "TCP port 80 arriving from
outside the bridge → `172.18.0.4:80` (frontend)". There is no rule for
`db` or `backend`: they are **not reachable from outside the host**.

> This capture was taken when the frontend's Nginx still listened on
> port 80 inside the container. It now listens on **8080** (non-root
> Nginx, §13), so today you publish `-p 80:8080` and the rule reads
> `--dport 80 -j DNAT --to-destination 172.18.0.4:8080`: host port 80,
> container port 8080. Same mechanism, one number different.

### 8.3 Name resolution: why the user-defined bridge matters

On a user-defined network, Docker runs a small **DNS server at
`127.0.0.11`** inside every container (laptop run, so the subnet differs
from the EC2 one above):

```console
$ docker exec frontend cat /etc/resolv.conf
nameserver 127.0.0.11
options ndots:0
$ docker exec frontend nslookup backend
Server:     127.0.0.11
Name:       backend
Address:    172.20.0.3
```

That is why the frontend's Nginx config can say
`proxy_pass http://backend:3000` (§12). On the **default** `bridge`
network there is no such DNS:

```console
$ docker run -d --name nb1 nginx:1.30-alpine                       # default bridge
$ docker run --rm alpine:3.22 ping -c1 -W2 nb1
ping: bad address 'nb1'                                            # name: unknown
$ docker run --rm alpine:3.22 wget -qO- http://172.17.0.5 | grep -o '<title>.*</title>'
<title>Welcome to nginx!</title>                                   # raw IP: works
```

IPs change every time a container is recreated, so **always use a
user-defined network** and refer to containers by name.

### 8.4 Who can reach what

| From → to | How | Example |
|---|---|---|
| container → container, same network | its **name** + the container's own port | `backend` → `db:5432` |
| container → container, different networks | **impossible** unless one joins both networks | lesson 18 keeps `db` on a network the frontend isn't on |
| host / internet → container | only through a **published** port (`-p HOST:CONTAINER`) | `-p 8088:80` |
| container → internet | NAT through the host, allowed by default | backend → Open-Meteo |
| inside a container, `localhost` | **the container itself**, not the host | see pitfall |

```console
$ curl -s -m 2 localhost:5432 || echo "host cannot reach 5432 (not published)"
host cannot reach 5432 (not published)
$ docker run --rm --network none alpine:3.22 ip -o addr | awk '{print $2, $4}'
lo 127.0.0.1/8                                                     # --network none: loopback only
lo ::1/128
```

`EXPOSE 3000` in a Dockerfile is **documentation only**: it publishes
nothing. Only `-p` (or `ports:` in Compose) opens a port on the host.

> **Common pitfall: `DATABASE_URL=postgresql://…@localhost:5432/…` inside
> a container.** `localhost` there is the backend container's own
> loopback; Postgres isn't in it. The backend logs `connect ECONNREFUSED
> 127.0.0.1:5432`. Use the database container's name: `@db:5432`.

> **Common pitfall: `-p 5432:5432` "just to test".** Publishing binds
> `0.0.0.0` (every interface) by default, and Docker writes its iptables
> rules *ahead of* host firewalls such as `ufw`, so a `ufw deny 5432` does
> **not** block it. On a server with a public IP, that database is now on
> the internet. If you really need host access, bind to loopback only:
> `-p 127.0.0.1:5432:5432`. On EC2 the security group still applies (it is
> outside the instance), but don't rely on one layer.

> **Common pitfall: `host` mode on Docker Desktop.** `--network host` means
> "the host's network". On Windows/macOS that host is Docker Desktop's
> hidden Linux VM, not your laptop, so the results surprise people.
> Try host networking on the EC2 instance instead.

## 9. Writing Dockerfiles — best practices

| Practice | Why | In our Dockerfiles |
|---|---|---|
| **Small, official, pinned base image** (`node:24-alpine`, not `node` or `node:latest`) | smaller, fewer CVEs; same build every time | both |
| **Use a maintained version**, and rebuild regularly | old bases pile up CVEs (§17: 135 findings on an outdated nginx tag, 0 after updating) | `nginx:1.30-alpine` + `apk upgrade` |
| **Copy dependency manifests first, install, then copy source** | layer cache: a code change doesn't redo `npm ci` (§14: 0.1 s vs 2.5 s) | both |
| **`npm ci --omit=dev`** for runtime images | exact versions from the lockfile, no dev tools | backend |
| **`.dockerignore`** | keeps `node_modules`, `.env`, logs out of the build context and image | both |
| **Multi-stage builds** | build tools stay in the build stage | frontend (§13) |
| **Non-root `USER`** | root in the container = UID 0 on the host (§2) | backend `USER node`; nginx workers run as `nginx` |
| **Exec-form `CMD ["node", "…"]`** | the app is PID 1 and receives `SIGTERM` (shell form wraps it in `/bin/sh -c`) | backend |
| **Handle `SIGTERM`** | otherwise `docker stop` waits 10 s and kills in-flight requests | `backend/src/server.js` |
| **`HEALTHCHECK`** | Docker (and Compose's `depends_on`) knows when the app is *ready*, not just started | both |
| **One process per container** | restart, scale and log each piece separately; no PM2 needed | backend: no PM2 |
| **Config from environment, not baked in** | one image for every environment | `DATABASE_URL`, `BACKEND_URL` |
| **Never put secrets in the image** | every layer is readable by anyone who can pull it | `.env` in `.dockerignore`; passwords only at `docker run` |
| **Log to stdout/stderr** | `docker logs` and log collectors (lesson 18: Loki) read it | backend's pino already does |
| **Combine and clean in one `RUN`** | files deleted in a *later* layer still take space in the earlier one | `npm ci … && npm cache clean --force` |

## 10. Analyzing the backend for containerization

Before writing a Dockerfile, list what the app needs at runtime. For
`backend/`:

| Question | Answer (from the code) | Container decision |
|---|---|---|
| Runtime? | Node.js, ES modules (`"type": "module"`) | `FROM node:24-alpine` |
| Dependencies? | `package.json` + `package-lock.json`: express, pg, pino, prom-client, dotenv | `npm ci --omit=dev` inside the image |
| Start command? | `node src/server.js` (`npm start`) | `CMD ["node", "src/server.js"]`, no npm wrapper |
| Ports? | `PORT` (3000) for the API; 9200 for `/metrics` | `EXPOSE 3000`; metrics stays internal |
| Config? | env vars: `DATABASE_URL`, `PGSSL`, `APP_VERSION`, `APP_COLOR`, `LOG_LEVEL` | passed at `docker run`, never baked in |
| State on disk? | none: data is in Postgres, logs go to stdout | **stateless**: safe to kill and replace anytime |
| Process manager? | PM2 on the VMs (cluster of 2) | dropped: Docker restarts it, scale = more containers |
| Graceful shutdown? | was handled by PM2's `kill_timeout` | **added** a `SIGTERM` handler to `server.js` |
| Health endpoint? | `GET /health` | `HEALTHCHECK … wget /health` |
| Anything bound to `127.0.0.1`? | the metrics server | **made configurable**: `METRICS_HOST` (lesson 18 sets `0.0.0.0` so Prometheus can scrape it) |

Two small code changes came out of this analysis:

- **`backend/src/server.js`**: on `SIGTERM`, stop accepting connections,
  finish in-flight requests, exit.
- **`backend/src/metrics.js`**: the metrics bind address comes from
  `METRICS_HOST` (default `127.0.0.1`, so the VM lessons behave exactly
  as before).

> **Common pitfall: binding to `127.0.0.1` inside a container.** It is the
> container's private loopback (§8.4), so nothing outside the container,
> not even another container on the same network, can connect. Servers
> in containers listen on `0.0.0.0`. Express's `app.listen(PORT)` already
> does; the metrics server didn't.

## 11. The backend Dockerfile

[`backend/Dockerfile`](../backend/Dockerfile):

```dockerfile
FROM docker.io/library/node:24-alpine

WORKDIR /app
ENV NODE_ENV=production

# Dependencies first, source second: Docker caches each layer, so editing
# src/ re-runs only the COPY below — not `npm ci`.
COPY package.json package-lock.json ./
RUN npm ci --omit=dev && npm cache clean --force

COPY src ./src

USER node

EXPOSE 3000
HEALTHCHECK --interval=10s --timeout=3s --start-period=10s --start-interval=1s --retries=3 \
  CMD wget -qO- http://127.0.0.1:3000/health || exit 1

CMD ["node", "src/server.js"]
```

Line by line:

| Line | Meaning |
|---|---|
| `FROM docker.io/library/node:24-alpine` | start from the official Node 24 (LTS) image on Alpine Linux (~5 MB base OS). `docker.io/library/` is the full name of Docker Hub's official images; Docker adds it to a short name like `node:24-alpine` by itself, but other tools such as Podman (lesson 22) insist on the full name |
| `WORKDIR /app` | `cd /app` for every later instruction (created if missing) |
| `ENV NODE_ENV=production` | set for the build *and* at runtime |
| `COPY package*.json` → `RUN npm ci` | install deps in their own layer: cached until the lockfile changes |
| `COPY src ./src` | the code: the only layer rebuilt on a code change |
| `USER node` | drop root: the official image ships a `node` user (UID 1000) |
| `EXPOSE 3000` | documentation (§8.4) |
| `HEALTHCHECK` | Docker runs this every 10 s, and every 1 s during the first 10 s (`--start-interval`), so a new container is marked healthy quickly (lesson 18 §8.2); 3 failures in a row = `unhealthy`. `wget` comes with Alpine's busybox, no curl needed |
| `CMD [...]` | exec form: `node` is PID 1 and receives signals |

[`backend/.dockerignore`](../backend/.dockerignore) keeps `node_modules`
(rebuilt inside, for Linux), `.env` (secrets) and logs out of the build.

**Compare with the naive version**,
[`examples/backend.Dockerfile.naive`](examples/backend.Dockerfile.naive):

```dockerfile
FROM node:24
WORKDIR /app
COPY . .
RUN npm install
CMD npm start
```

It works. But:

```console
$ docker images --format '{{.Repository}}\t{{.Size}}' | grep backend
backend-naive        1.15GB
three-tier-backend   181MB

$ docker run --rm backend-naive whoami
root
$ docker run --rm three-tier-backend whoami
node
```

| Naive | Problem |
|---|---|
| `FROM node:24` (Debian, full) | 1.15 GB: compilers, Python, docs, hundreds of packages the app never uses, and each one is a possible CVE |
| `COPY . .` before `npm install` | any code change invalidates the cache and reinstalls every dependency (§14) |
| `npm install` | may update the lockfile; installs dev dependencies too |
| no `USER` | runs as root |
| `CMD npm start` (shell form) | `/bin/sh -c "npm start"` → npm → node: signals reach `sh`, not node; `docker stop` waits the full 10 s |
| no `HEALTHCHECK` | "Up" doesn't mean "ready" |

## 12. Analyzing the frontend for containerization

| Question | Answer | Container decision |
|---|---|---|
| What runs in production? | **Nothing Node-based**: `vite build` outputs static HTML/JS/CSS to `dist/` | serve `dist/` with **Nginx** |
| What's needed to *build* it? | Node + dev dependencies (vite, @vitejs/plugin-react) | a separate **build stage** (§13) |
| How does it reach the backend? | the browser calls **relative** URLs: `/api/v1/…` and `/health` (`src/api.js`) | Nginx in the same container forwards `/api/` and `/health` to the backend container |
| Build-time vs runtime config? | `BUILD_ID` is baked into the JS at build time (shown on screen) | `--build-arg BUILD_ID=…` |
| | the backend's address is runtime config | `BACKEND_URL` env var, default `http://backend:3000` |
| Single-page app routing? | client-side routes must return `index.html` | `try_files $uri /index.html` |

The proxy is the job the ALB path rule did in lessons 13-16
(`/api/*` → backend target group), now done by Nginx inside the frontend
container:

```mermaid
flowchart LR
    browser(("browser")) -->|"GET /"| fe
    browser -->|"GET /api/v1/forecast"| fe
    subgraph net["Docker network weather-net"]
        fe["frontend container<br/>Nginx :8080<br/>/ → static files<br/>/api/, /health → proxy"] -->|"http://backend:3000"| be["backend container<br/>Node :3000"]
        be -->|"db:5432"| db[("db container<br/>Postgres")]
    end
    be -->|"internet (NAT)"| om["Open-Meteo API"]
```

[`frontend/nginx.conf.template`](../frontend/nginx.conf.template):

```nginx
server {
    listen 8080;   # non-root Nginx: ports below 1024 need root (§13)
    root /usr/share/nginx/html;
    index index.html;

    location /api/ {
        proxy_pass ${BACKEND_URL};
        proxy_set_header Host $host;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
    }

    location = /health {
        proxy_pass ${BACKEND_URL};
        add_header Cache-Control "no-store";
    }

    location / {
        try_files $uri /index.html;
    }
}
```

The official nginx image runs `envsubst` on every file in
`/etc/nginx/templates/*.template` at start-up and writes the result to
`/etc/nginx/conf.d/`. So `${BACKEND_URL}` becomes the real address, and
Nginx's own variables (`$host`) are left alone because they aren't set
in the environment.

> **Common pitfall: `host not found in upstream "backend"`, and the
> frontend container exits immediately.** Nginx looks up every
> `proxy_pass` hostname **once, at start-up**. If the backend container
> isn't running yet, or isn't on the same network, Nginx refuses to start.
> Start the backend first, on the same user-defined network (§15). In
> lesson 18, Compose's `depends_on: condition: service_healthy` does the
> ordering.

## 13. The frontend Dockerfile — multi-stage build

[`frontend/Dockerfile`](../frontend/Dockerfile):

```dockerfile
FROM docker.io/library/node:24-alpine AS build
WORKDIR /src
COPY package.json package-lock.json ./
RUN npm ci
COPY . .
ARG BUILD_ID
ENV BUILD_ID=${BUILD_ID}
RUN npm run build

FROM docker.io/nginx/nginx-unprivileged:1.30-alpine
USER root
RUN apk upgrade --no-cache
USER 101
ENV BACKEND_URL=http://backend:3000
COPY nginx.conf.template /etc/nginx/templates/default.conf.template
COPY --from=build /src/dist /usr/share/nginx/html
EXPOSE 8080
HEALTHCHECK --interval=10s --timeout=3s --start-period=10s --start-interval=1s --retries=3 \
  CMD wget -qO- http://127.0.0.1:8080/ >/dev/null || exit 1
```

**Why `nginx-unprivileged`?** The plain `nginx` image starts Nginx as
**root**. If someone ever breaks into Nginx, they are root inside the
container — one step closer to the host. The `nginx-unprivileged` image
(same maintainers, same Nginx) runs it as user `nginx` (UID 101). Two
consequences:

- A non-root process may not open ports below 1024, so Nginx listens on
  **8080** (`listen 8080;` in the config, `EXPOSE 8080`, the healthcheck).
  Publish it as `-p 8088:8080` — host port 8088, container port 8080.
- Installing packages needs root, so the Dockerfile switches to `USER root`
  for the one `apk upgrade` step, then back to `USER 101`.

Check it: `docker exec frontend id` prints `uid=101(nginx) gid=101(nginx)`.

Two `FROM` lines, two **stages**:

1. **`build`**: Node + all dev dependencies, runs `vite build`, produces
   `/src/dist`.
2. **the final image**: a fresh Nginx. `COPY --from=build` copies **only**
   `dist/` across. Node, `node_modules` and the source code never reach
   the final image; the build stage is thrown away.

```mermaid
flowchart LR
    subgraph s1["stage 1: build (discarded)"]
        n["node:24-alpine"] --> ci["npm ci<br/>(vite, react, …)"] --> b["vite build"] --> d["/src/dist<br/>150 kB"]
    end
    subgraph s2["stage 2: final image"]
        ng["nginx-unprivileged:1.30-alpine"] --> cp["+ dist/<br/>+ nginx.conf.template"]
    end
    d -->|"COPY --from=build"| cp
```

Measured against a single-stage version
([`examples/frontend.Dockerfile.single-stage`](examples/frontend.Dockerfile.single-stage),
Node serving with `vite preview`):

```console
$ docker images --format '{{.Repository}}\t{{.Size}}' | grep frontend
frontend-single       223MB
three-tier-frontend   63.6MB
```

**3.5× smaller**, and the final image contains no compiler, no npm, no
source code: less to download, less to attack. `ARG BUILD_ID` is a
**build-time** variable: it exists only while building, and the
`ENV` line hands it to `vite build`.

## 14. Building the images

From the repo root:

```bash
docker build -t three-tier-backend backend/
docker build -t three-tier-frontend --build-arg BUILD_ID=$(git rev-parse --short HEAD) frontend/
```

`docker build -t NAME:TAG CONTEXT`: the **context** (`backend/`) is the
folder whose files `COPY` can see, minus `.dockerignore`. No tag means
`:latest`.

```console
$ docker images --format '{{.Repository}}:{{.Tag}}	{{.Size}}' | grep three-tier
three-tier-backend:latest    181MB
three-tier-frontend:latest   63.6MB
```

**The layer cache in action.** Change one line in `backend/src/` and
rebuild:

```console
$ docker build --progress=plain -t three-tier-backend backend/
#6 [2/5] WORKDIR /app
#6 CACHED
#7 [3/5] COPY package.json package-lock.json ./
#7 CACHED
#8 [4/5] RUN npm ci --omit=dev && npm cache clean --force
#8 CACHED                                     ← dependencies reused
#9 [5/5] COPY src ./src
#9 DONE 0.1s                                  ← only this re-ran
```

The naive Dockerfile, same change:

```console
#7 [3/4] COPY . .
#7 DONE 0.1s
#8 [4/4] RUN npm install
#8 DONE 2.5s                                  ← every dependency reinstalled
```

2.5 s here; on a real project with hundreds of dependencies, minutes, on
every commit.

**Tags.** A tag is a movable label on an image. Use the Git commit as the
tag (`backend:a1bed92`): it says exactly which code is inside, and it
never changes meaning. `latest` is just a default name, not "newest":
it points wherever the last push put it.

## 15. Testing the containers locally

Run all three tiers on a user-defined network, in dependency order:

```bash
# 1. the network: gives the containers DNS names (§8.3)
docker network create weather-net

# 2. Postgres. Files in /docker-entrypoint-initdb.d run on FIRST start only,
#    so the schema from database/migrations/ is created automatically.
#    (Git Bash on Windows: run `export MSYS_NO_PATHCONV=1` first, or the
#    -v path gets mangled.)
docker run -d --name db --network weather-net \
  -e POSTGRES_USER=app -e POSTGRES_PASSWORD=apppass -e POSTGRES_DB=weather \
  -v "$PWD/database/migrations:/docker-entrypoint-initdb.d:ro" \
  postgres:18-alpine

# 3. the backend: finds the database by its name, "db"
docker run -d --name backend --network weather-net \
  -e DATABASE_URL=postgresql://app:apppass@db:5432/weather \
  -e APP_VERSION=local-test \
  three-tier-backend

# 4. the frontend: the ONLY published port. 8088 on your machine → 80 in the container
docker run -d --name frontend --network weather-net -p 8088:8080 three-tier-frontend
```

Check:

```console
$ docker ps --filter network=weather-net --format '{{.Names}}\t{{.Status}}\t{{.Ports}}'
frontend    Up 12 seconds (healthy)   0.0.0.0:8088->80/tcp, [::]:8088->80/tcp
backend     Up 13 seconds (healthy)   3000/tcp
db          Up 53 seconds             5432/tcp

$ curl -s localhost:8088/health
{"status":"ok","version":"local-test"}

$ curl -s "localhost:8088/api/v1/forecast?latitude=23.81&longitude=90.41&city=Dhaka" | head -c 80
{"latitude":23.796133,"longitude":90.38055,"generationtime_ms":0.37384033203125,…

$ curl -s localhost:8088/api/v1/history
{"rows":[{"city":"Dhaka","latitude":"23.81000","longitude":"90.41000","temperature":"31.70","queried_at":"2026-10-25T10:54:01.590Z"}]}
```

All three tiers work: browser → Nginx → backend → Postgres, plus backend
→ Open-Meteo. Open **http://localhost:8088** in a browser: the Weather
Board, with the build ID in the footer.

Only `8088` is published: `3000/tcp` and `5432/tcp` in the `PORTS`
column are just `EXPOSE` documentation; nothing on your machine can reach
them.

Look inside:

```console
$ docker logs backend | tail -2            # pino's JSON logs, on stdout
{"level":30,"time":"2026-10-25T10:53:42.504Z","pid":1,"hostname":"a380dfa9a7d8","port":9200,"msg":"metrics server listening"}
{"level":30,"time":"2026-10-25T10:54:01.572Z","pid":1,…,"city":"Dhaka",…,"status":200,"msg":"forecast lookup"}

$ docker exec -it backend sh               # a shell inside the container
/app $ whoami
node
/app $ exit

$ time docker stop backend                 # SIGTERM handled: stops in under a second, not 10 s
real    0m0.721s
```

> **Docker Desktop:** the **Containers** view shows the same three
> containers. Click one for its **Logs**, **Inspect**, **Exec** (shell)
> and **Stats** tabs. **Images** shows each image's size and layers.

Clean up the local test:

```bash
docker rm -f frontend backend db
docker network rm weather-net
```

> **Common pitfall: `Bind for 0.0.0.0:8080 failed: port is already
> allocated`.** Something else on your machine (often another container)
> already uses that host port. Pick another host port (`-p 8089:8080`),
> or find the owner with `docker ps --format '{{.Names}} {{.Ports}}'`.

## 16. Pushing images to Docker Hub

Docker Hub is Docker's public registry: the default place `docker pull`
looks. Free accounts get unlimited **public** repositories.

1. Create an account at **https://hub.docker.com** → **Sign up**.
2. Log in from the CLI. Use an **access token**, not your password:
   Docker Hub → your avatar (top-right) → **Account settings** →
   **Personal access tokens** → **Generate new token** (Read & Write).
   ```bash
   docker login -u YOUR_DOCKERHUB_USER      # paste the token as the password
   ```
3. Tag the images with your Docker Hub namespace, then push:
   ```bash
   TAG=$(git rev-parse --short HEAD)
   for s in backend frontend; do
     docker tag three-tier-$s YOUR_DOCKERHUB_USER/three-tier-$s:$TAG
     docker push YOUR_DOCKERHUB_USER/three-tier-$s:$TAG
   done
   ```

An image name has up to three parts:
`REGISTRY/NAMESPACE/REPOSITORY:TAG`. With no registry, Docker assumes
`docker.io` (Docker Hub). That's why `nginx` really means
`docker.io/library/nginx:latest`.

> **See it on Docker Hub:** **https://hub.docker.com** → **Repositories**:
> `three-tier-backend` and `three-tier-frontend`, each with your tag under
> **Tags**. The first push creates the repository as **public**: anyone
> can pull it. For anything with private code, make it private
> (repository → **Settings** → **Visibility**) or use ECR (§17).

## 17. AWS Elastic Container Registry (ECR)

ECR is AWS's private registry. Compared with Docker Hub, for an app
running on AWS:

| | Docker Hub (free) | ECR |
|---|---|---|
| Private by default | no (public) | **yes** |
| Who can pull | anyone (public) / your login | IAM: an EC2 **instance role** pulls with no password (§17.3) |
| Pull rate limits | yes, for anonymous and free users | no |
| Vulnerability scanning | paid plans | **basic scanning on push**, free |
| Network | over the internet | inside AWS region (cheaper, faster from EC2) |

### 17.1 Setup — two repositories, as Terraform

Already created in §6.1 by [`main.tf`](main.tf):

```hcl
resource "aws_ecr_repository" "app" {
  for_each             = toset(["backend", "frontend"])
  name                 = "three-tier-terraform-17/${each.key}"
  image_tag_mutability = "MUTABLE"
  force_delete         = true

  image_scanning_configuration {
    scan_on_push = true
  }
}

resource "aws_ecr_lifecycle_policy" "app" {   # keep only the newest 10 images
  ...
}
```

One repository per image. `scan_on_push` checks each pushed image for
known vulnerabilities (CVEs). The **lifecycle policy** deletes all but
the newest 10 images, so storage (US$0.10/GB-month) doesn't grow forever.
`force_delete` lets `terraform destroy` remove a repository that still
holds images.

### 17.2 Push from your laptop

```bash
REG=$(terraform -chdir=17-docker-fundamentals output -raw ecr_registry)
TAG=$(git rev-parse --short HEAD)

# Log in: the AWS CLI swaps your IAM credentials for a 12-hour Docker password
aws ecr get-login-password --profile ostad --region ap-southeast-1 \
  | docker login --username AWS --password-stdin $REG

for s in backend frontend; do
  docker tag  three-tier-$s $REG/three-tier-terraform-17/$s:$TAG
  docker tag  three-tier-$s $REG/three-tier-terraform-17/$s:latest
  docker push $REG/three-tier-terraform-17/$s:$TAG
  docker push $REG/three-tier-terraform-17/$s:latest
done
```

```console
Login Succeeded
738928894806.dkr.ecr.ap-southeast-1.amazonaws.com/three-tier-terraform-17/backend:a1bed92
738928894806.dkr.ecr.ap-southeast-1.amazonaws.com/three-tier-terraform-17/backend:latest
738928894806.dkr.ecr.ap-southeast-1.amazonaws.com/three-tier-terraform-17/frontend:a1bed92
738928894806.dkr.ecr.ap-southeast-1.amazonaws.com/three-tier-terraform-17/frontend:latest
```

(Git Bash on Windows: pipe the password through `tr -d '\r'` before
`docker login`; `aws.exe` adds a carriage return.)

ECR reports **compressed** sizes, what actually travels over the network:
backend **65.6 MB**, frontend **26.6 MB** (181 MB and 63.6 MB unpacked).

### 17.3 Read the scan, and fix it

```bash
aws ecr describe-image-scan-findings --profile ostad --region ap-southeast-1 \
  --repository-name three-tier-terraform-17/frontend --image-id imageTag=latest \
  --query '{status:imageScanStatus.status,counts:imageScanFindings.findingSeverityCounts}'
```

What this lesson actually went through with the frontend image:

| Frontend built on | CRITICAL | HIGH | MEDIUM | LOW |
|---|---|---|---|---|
| `nginx:1.28-alpine` (an older release line, cached locally) | 18 | 69 | 44 | 4 |
| `nginx:1.30-alpine` (current stable) | 1 | 0 | 0 | 0 |
| `nginx:1.30-alpine` + `RUN apk upgrade --no-cache` | **0** | **0** | **0** | **0** |

The backend (`node:24-alpine`) scanned clean on its first push. The one
remaining critical finding was in `brotli-libs 1.2.0-r1`; Alpine had
already published `1.2.1-r0`, and `apk upgrade` pulled it in. The lesson:
**your image is only as patched as its base**. Pick a maintained tag,
rebuild regularly, and read the scan.

> **See it in the console** (region: Asia Pacific (Singapore) `ap-southeast-1`, top-right):
> **Elastic Container Registry** (search "ECR") → **Private registry** → **Repositories** → `three-tier-terraform-17/frontend` → **Images**: your two tags on one image (same digest), and older pushes listed as untagged.
> Click an image tag → **Vulnerabilities**: the findings list (empty for the final image).
> Repository → **Lifecycle policy** (left menu, under the repository): the "keep last 10 images" rule.

### 17.4 Pull and run on EC2 — no password needed

The instance's IAM role has `AmazonEC2ContainerRegistryReadOnly`, so it
can log in to ECR with its own temporary credentials. On the instance
(SSM session, as `ubuntu` or root):

```bash
REG=738928894806.dkr.ecr.ap-southeast-1.amazonaws.com     # your ecr_registry output
aws ecr get-login-password --region ap-southeast-1 | docker login --username AWS --password-stdin $REG
```

Then run §15's four commands with the ECR image names
(`$REG/three-tier-terraform-17/backend:latest`, …) and `-p 80:8080`, and
copy `database/migrations/001_create_search_history.sql` to the instance
for the `db` container (or paste its `CREATE TABLE` into a file).

```console
$ docker ps --format '{{.Names}}\t{{.Image}}\t{{.Status}}\t{{.Ports}}'
frontend  738928894806.dkr.ecr.ap-southeast-1.amazonaws.com/three-tier-terraform-17/frontend:latest  Up 15 seconds (healthy)  0.0.0.0:80->80/tcp
backend   738928894806.dkr.ecr.ap-southeast-1.amazonaws.com/three-tier-terraform-17/backend:latest   Up 15 seconds (healthy)  3000/tcp
db        postgres:18-alpine                                                                         Up 28 seconds            5432/tcp
$ curl -s localhost/health
{"status":"ok","version":"unknown"}
```

(Captured before the frontend moved to non-root Nginx on port 8080, §13.
With today's image the `frontend` line ends in `0.0.0.0:80->8080/tcp`.)

The images built on a Windows laptop run unchanged on an Ubuntu EC2
instance. This is also the setup §2 and §8.2 inspected. Port 80 is
published on the instance but the security group has no inbound rule, so
it is reachable only from inside. Lesson 18 opens it properly and
automates all of this.

## 18. Clean up

```bash
cd 17-docker-fundamentals
terraform destroy          # instance, role, security group, both ECR repositories (images included)
```

```console
Destroy complete! Resources: 10 destroyed.
```

Local Docker objects (images and build cache don't bill, but take disk):

```bash
docker rm -f frontend backend db 2>/dev/null; docker network rm weather-net 2>/dev/null
docker image rm backend-naive frontend-single
docker system df          # what's using disk
docker builder prune      # drop the build cache, if you want the space back
```

`scripts/cleanup-everything.sh` also finds and deletes the lesson's ECR
repositories and instance by name, if Terraform state is gone (see the
root README).

## If it breaks

| Symptom | Cause | Fix |
|---|---|---|
| `permission denied … /var/run/docker.sock` | user not in the `docker` group | `sudo usermod -aG docker $USER`, new session (§3) |
| `connect ECONNREFUSED 127.0.0.1:5432` in backend logs | `localhost` in `DATABASE_URL` | use `@db:5432`, same network (§8.4) |
| `getaddrinfo ENOTFOUND db` | containers on different networks, or on the default bridge | `--network weather-net` on every container (§8.3) |
| frontend exits: `host not found in upstream "backend"` | backend not running / not on the network when Nginx started | start backend first (§12) |
| `port is already allocated` | host port in use | choose another host port (§15) |
| `no basic auth credentials` on pull from ECR | not logged in, or the login failed silently | rerun `aws ecr get-login-password …`; on Ubuntu install the AWS CLI first (§6.2) |
| `denied: … not authorized to perform: ecr:InitiateLayerUpload` | your IAM identity can't push to that repository | push from your laptop's admin profile; the EC2 role is read-only by design |
| History panel empty, backend logs `relation "search_history" does not exist` | the db container started with an existing volume/data dir, so `initdb.d` scripts didn't run | they run only on first start with an empty data dir: `docker rm -f db` (and its volume) and start again |
| `docker stop backend` takes 10 s | app not handling SIGTERM, or shell-form `CMD` | exec-form `CMD` + SIGTERM handler (§9, §11) |
| `exec format error` on EC2 | image built for ARM (Apple Silicon) running on x86 EC2 | `docker build --platform linux/amd64 …` |

## Next

[18 — Docker Compose](../18-docker-compose/): describe all three tiers,
their networks, volumes and health checks in one `compose.yaml`; move the
database into a container with persistent storage; deploy the stack to EC2
from GitHub Actions; collect container logs with Loki and monitor with
Prometheus + Grafana.
