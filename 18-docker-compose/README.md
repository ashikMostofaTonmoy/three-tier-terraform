# 18 — Docker Compose & Migrating the Deployment from VMs to Containers

> [Lesson 17](../17-docker-fundamentals/) built one image per tier and
> started them with four separate `docker run` commands. This lesson
> describes the **whole stack in one file**, `compose.yaml`: the database
> (moved from RDS into a container), the backend, the frontend, their
> private networks, persistent volumes and health checks, plus an
> observability stack (Prometheus, Grafana, Loki, Grafana Alloy,
> cAdvisor). Then it deploys that stack to an EC2 instance with GitHub
> Actions, the container version of [lesson 15](../15-github-actions-asg/).

> **Verification status:** everything below ran for real: Compose v5 on
> Docker Desktop, and on an Ubuntu 24.04 EC2 instance in `ap-southeast-1`.
> The deploy was driven by hand with exactly the steps the workflow runs
> (build → push to ECR → upload bundle → SSM `deploy.sh` → smoke test).
> **The GitHub Actions run itself (§12.4) has not been run yet**: it
> needs this lesson on `main` of your fork. The Grafana SSH-free tunnel
> (§10.3) was not opened from the test laptop (no Session Manager plugin
> there); Grafana itself was checked from the instance.

**Contents**

| Part | Sections |
|---|---|
| Compose | [1 Introduction](#1-introduction-to-docker-compose) · [2 compose.yaml for the app](#2-composeyaml-for-the-three-tier-app) · [3 Database in a container](#3-migrating-the-database-to-a-container) · [4 Managing the stack](#4-managing-multi-container-applications) |
| Plumbing | [5 Networks & volumes](#5-docker-networks-and-volumes) · [6 Environment variables](#6-environment-variables-management) |
| Run it | [7 Full stack locally](#7-deploying-the-full-stack-with-docker-compose) · [8 Health checks & container monitoring](#8-health-checks-and-container-monitoring) |
| Observability | [9 Logs with Loki](#9-logging-with-loki--collecting-docker-container-logs) · [10 Prometheus & Grafana](#10-monitoring-with-prometheus--grafana) |
| AWS + CI/CD | [11 Containers on EC2](#11-deploying-containers-on-aws-ec2) · [12 GitHub Actions for Docker](#12-migrating-github-actions-cicd-from-vms-to-docker) · [13 Deploys & rollback, measured](#13-deploys-and-rollback-measured) |
| Wrap-up | [14 VM vs Docker](#14-comparing-traditional-vm-deployment-vs-docker-deployment) · [15 Clean up](#15-clean-up) · [If it breaks](#if-it-breaks) |

```text
18-docker-compose/
├── compose.yaml                     the whole stack
├── .env.example                     copy to .env (passwords, ports, image names)
├── monitoring/
│   ├── prometheus.yml               what Prometheus scrapes
│   ├── loki.yml                     Loki storage + retention
│   ├── config.alloy                 Grafana Alloy: container logs → Loki
│   └── grafana/                     data sources + dashboard, provisioned at start-up
├── main.tf, github.tf, ...          EC2 Docker host, ECR, deploy bucket, GitHub OIDC role
└── user_data.sh.tpl                 installs Docker, creates secrets, installs deploy.sh
.github/workflows/docker-deploy.yml  build → ECR → deploy (repo root)
```

---

## 1. Introduction to Docker Compose

Lesson 17 §15 needed five commands, in the right order, with long flags:

```bash
docker network create weather-net
docker run -d --name db --network weather-net -e POSTGRES_USER=app -e POSTGRES_PASSWORD=... -v ... postgres:18-alpine
docker run -d --name backend --network weather-net -e DATABASE_URL=... three-tier-backend
docker run -d --name frontend --network weather-net -p 8088:8080 three-tier-frontend
# ...and to stop: docker rm -f frontend backend db; docker network rm weather-net
```

Nobody remembers that, nobody types it the same way twice, and nothing
records which version ran. **Docker Compose** replaces it with a YAML
file describing the *desired state*: these services, these networks,
these volumes. Then:

```bash
docker compose up -d      # create/update everything to match the file
docker compose down       # remove it all again (volumes kept)
```

It is the same idea as Terraform, applied to containers on one host:
declarative, idempotent (run `up` twice and the second does nothing),
and in Git.

| Term | Meaning |
|---|---|
| **service** | one kind of container (`backend`), with its image, config and how many copies |
| **container** | a running copy of a service: `weather-backend-1`, `weather-backend-2`, … |
| **project** | everything one compose file creates, prefixed with its name (`name: weather`) |
| **network / volume** | declared once at the bottom, used by name in services |
| **profile** | optional group of services, started only when asked for (`--profile monitoring`) |

Compose is a **Docker CLI plugin**: `docker compose` (with a space).
The old standalone Python tool `docker-compose` (with a hyphen, v1) is
retired. The file is `compose.yaml` (`docker-compose.yml` still works);
the old top-level `version:` key is obsolete and ignored.

> **Compose is for one host.** It doesn't spread containers over several
> machines, replace a failed machine, or load-balance across hosts. That
> is the job of an orchestrator (Amazon ECS, Kubernetes). Compose is
> right for development, CI, and small single-server deployments like
> this lesson's, and its file format is the stepping stone to the others.

## 2. compose.yaml for the three-tier app

The whole file is [`compose.yaml`](compose.yaml). Shape first:

```mermaid
flowchart LR
    user(("browser")) -->|":80 / :8088"| frontend
    subgraph web["network: web"]
        frontend["frontend<br/>Nginx"]
        backend["backend<br/>Node"]
    end
    subgraph data["network: data (internal: no internet)"]
        db[("db<br/>Postgres 18")]
        migrate["migrate<br/>(one-shot)"]
    end
    subgraph monitoring["network: monitoring (profile)"]
        prometheus --> grafana
        loki --> grafana
        alloy --> loki
        cadvisor
    end
    frontend -->|"/api/ → backend:3000"| backend
    backend -->|"db:5432"| db
    migrate -->|"psql"| db
    prometheus -->|"scrape backend:9200"| backend
    prometheus -->|"scrape"| cadvisor
    backend -->|"internet via web"| om["Open-Meteo"]
    db --- vol[("volume db-data")]
```

The backend sits on **three** networks; each other service is on exactly
the ones it needs (§5).

### 2.1 The backend service, line by line

```yaml
  backend:
    image: ${IMAGE_PREFIX:-weather}/backend:${IMAGE_TAG:-dev}
    build: ../backend
    restart: unless-stopped
    environment:
      DATABASE_URL: postgresql://${POSTGRES_USER:-app}:${POSTGRES_PASSWORD}@db:5432/${POSTGRES_DB:-weather}
      APP_VERSION: ${IMAGE_TAG:-dev}
      LOG_LEVEL: ${LOG_LEVEL:-info}
      METRICS_HOST: 0.0.0.0
    depends_on:
      migrate:
        condition: service_completed_successfully
    networks: [web, data, monitoring]
```

| Key | Meaning |
|---|---|
| `image` | the image's name. Locally `weather/backend:dev`; on EC2 `…ecr…/three-tier-terraform-18/backend:<sha>` |
| `build` | where its Dockerfile is. `up --build` builds it and tags it with `image`. On EC2 nothing is built (`--no-build`) and `pull` downloads `image` instead |
| `restart: unless-stopped` | restart if it crashes **and** after the host reboots, unless you stopped it yourself. PM2's job on the VMs |
| `environment` | env vars inside the container. `${…}` is filled in by Compose from `.env`/the shell (§6) |
| `depends_on … condition` | start order **with readiness**: don't start until `migrate` has finished successfully |
| `networks` | which private networks it joins |

`db:5432` in `DATABASE_URL`: `db` is the database **service name**,
resolved by Docker's DNS on the `data` network (lesson 17 §8.3).

### 2.2 Start order that waits for "ready", not just "started"

```yaml
  db:
    healthcheck:
      test: ["CMD-SHELL", "pg_isready -U $${POSTGRES_USER} -d $${POSTGRES_DB}"]
      interval: 5s
  migrate:
    depends_on:
      db: { condition: service_healthy }                   # wait for db's health check
  backend:
    depends_on:
      migrate: { condition: service_completed_successfully }  # wait for migrate to exit 0
  frontend:
    depends_on:
      backend: { condition: service_healthy }              # wait for backend's HEALTHCHECK
```

What `up` actually does with that, live:

```console
$ docker compose up -d --build
 Container weather-db-1 Started
 Container weather-db-1 Waiting
 Container weather-db-1 Healthy           ← pg_isready succeeded
 Container weather-migrate-1 Started
 Container weather-migrate-1 Exited       ← schema applied, exit code 0
 Container weather-backend-1 Started
 Container weather-backend-1 Healthy      ← /health answered
 Container weather-frontend-1 Started     ← only now; Nginx can resolve "backend"

real    0m19.513s
```

| `condition` | waits for |
|---|---|
| `service_started` (the default with a plain list) | the container to be **created and started**, nothing more |
| `service_healthy` | its health check to pass |
| `service_completed_successfully` | it to **exit with code 0** (one-shot jobs) |

> **Common pitfall: plain `depends_on: [db]`.** It only orders the
> *start*: Postgres takes a few seconds to accept connections, so the
> backend's first queries fail with `ECONNREFUSED`, or the frontend's
> Nginx exits with `host not found in upstream "backend"` (lesson 17
> §12). Use a `condition` and a health check.

### 2.3 Profiles: the monitoring stack is optional

Every observability service has `profiles: [monitoring]`:

```bash
docker compose up -d                          # db, migrate, backend, frontend
docker compose --profile monitoring up -d     # + prometheus, loki, alloy, cadvisor, grafana
```

(or set `COMPOSE_PROFILES=monitoring` in `.env`, which the EC2 instance does.)

## 3. Migrating the database to a container

Lessons 08-16 used **Amazon RDS**. This lesson runs **Postgres 18 in a
container**, from the official `postgres:18-alpine` image.

### 3.1 RDS vs a database container — know the trade

| | RDS (lessons 08-16) | Postgres container (this lesson) |
|---|---|---|
| Cost | ~US$0.017/hour+ for `db.t3.micro`, separate from the app | nothing extra: runs on the app's instance |
| Backups | automatic, point-in-time restore | **yours**: `pg_dump` / volume snapshots (§3.4) |
| High availability | Multi-AZ failover available | one container on one instance: if the instance dies, the DB is down |
| Patching | AWS applies minor versions | you change the image tag |
| Setup | subnet groups, SG, parameter groups | 15 lines of YAML |
| Same in dev and prod? | no: laptop has no RDS | **yes**: the exact same image everywhere |

For a class, a dev environment or a small internal tool, the container is
fine. For data a business can't lose, keep managed RDS in production and
use the container for local development and tests: switching is just a
different `DATABASE_URL` (and `PGSSL=true`).

### 3.2 The db service

```yaml
  db:
    image: postgres:18-alpine
    restart: unless-stopped
    environment:
      POSTGRES_USER: ${POSTGRES_USER:-app}
      POSTGRES_PASSWORD: ${POSTGRES_PASSWORD:?set POSTGRES_PASSWORD in .env}
      POSTGRES_DB: ${POSTGRES_DB:-weather}
    volumes:
      - db-data:/var/lib/postgresql
    networks: [data]
```

On **first** start with an empty volume, the image's entrypoint creates
the database, the user and the password from those three variables.
After that, they are ignored: the data on the volume wins.

No `ports:`. The database is reachable only by containers on the `data`
network; nothing on the host or the internet can connect (§5.2).

> **Common pitfall: Postgres 18 and the volume path.** Up to Postgres 17,
> images stored data in `/var/lib/postgresql/data`, and every tutorial
> mounts the volume there. **Postgres 18 images moved it to
> `/var/lib/postgresql/18/docker`** and declare the volume at
> `/var/lib/postgresql`. Mount the volume at `/var/lib/postgresql` (as
> here). With the old path, the data lands *outside* your volume and is
> lost when the container is recreated. (`docker image inspect
> postgres:18-alpine` shows `PGDATA=/var/lib/postgresql/18/docker`.)

### 3.3 Schema migrations: a one-shot service

Lesson 17 mounted the SQL into `/docker-entrypoint-initdb.d`. That runs
**only when the volume is empty**, so a *second* migration file added
later would never run on an existing database. This lesson uses a
`migrate` service instead:

```yaml
  migrate:
    image: postgres:18-alpine          # reuse the image just for its psql client
    restart: "no"
    environment:
      PGPASSWORD: ${POSTGRES_PASSWORD}
    volumes:
      - ../database/migrations:/migrations:ro
    entrypoint: ["sh", "-c"]
    command:
      - |
        for f in /migrations/*.sql; do
          echo "applying $$f"
          psql -h db -U ${POSTGRES_USER:-app} -d ${POSTGRES_DB:-weather} -v ON_ERROR_STOP=1 -q -f "$$f" || exit 1
        done
    depends_on:
      db: { condition: service_healthy }
```

It runs every SQL file on **every** `up`, then exits. That is safe
because the files are written to be re-runnable (`CREATE TABLE IF NOT
EXISTS`), the same rule the VM lessons' `user_data` relied on. The
backend waits for it to exit `0` (§2.2).

```console
$ docker compose logs migrate
migrate-1  | applying /migrations/001_create_search_history.sql
$ docker compose ps -a --format '{{.Service}} {{.State}} {{.ExitCode}}' | grep migrate
migrate exited 0
```

`$$f`: a doubled `$` is passed to the shell as a single `$`. A single `$f`
would make Compose try to fill in a variable called `f` itself.

### 3.4 Backups

```bash
# dump (consistent, while running) to a file on the host
docker compose exec -T db pg_dump -U app -d weather > weather-$(date -u +%Y%m%dT%H%MZ).sql
# restore into the running database
docker compose exec -T db psql -U app -d weather < weather-20261025T1130Z.sql
```

On EC2, run the dump from cron and copy it to S3, or snapshot the EBS
volume (`/var/lib/docker/volumes/weather_db-data`).

## 4. Managing multi-container applications

Run these in the folder with `compose.yaml` (or pass `-f path/compose.yaml`):

| Command | What it does |
|---|---|
| `docker compose up -d` | create or update everything to match the file; **only changed services are recreated** |
| `docker compose up -d --build` | build images first (local development) |
| `docker compose ps` / `ps -a` | the project's containers, with health |
| `docker compose logs -f backend` | follow one service's logs (all of them without a name) |
| `docker compose exec backend sh` | shell inside a running service container |
| `docker compose restart frontend` | restart one service (same container, same config) |
| `docker compose pull` | download the images named in `image:` |
| `docker compose up -d --scale backend=3` | run 3 backend containers (§8.4) |
| `docker compose config` | print the final file with every `${VAR}` filled in: **the** debugging tool |
| `docker compose stop` / `start` | stop/start containers, keep them |
| `docker compose down` | remove containers and networks; **volumes stay** |
| `docker compose down -v` | …and delete the volumes: **the database is gone** |

`down` then `up`, and the data survives:

```console
$ docker compose down
 Network weather_monitoring Removed
 Network weather_web Removed
$ docker volume ls --filter name=weather --format '{{.Name}}'
weather_db-data                                     ← still there
$ docker compose up -d
$ curl -s localhost:8088/api/v1/history | jq -c '[.rows[].city]'
["Chattogram", "Dhaka"]                             ← searches from before the down
```

> **Common pitfall: `down -v` "to start clean".** `-v` deletes **named
> volumes**: the database, Prometheus's history, Grafana's settings.
> There is no undo. Use plain `down` unless losing the data is the point.

> **Common pitfall: `docker compose up -d` undoes `--scale`.** A later
> `up` without `--scale` goes back to the file's count (1). Make it
> permanent in the file with `deploy: { replicas: 3 }` if you mean it.

## 5. Docker networks and volumes

### 5.1 Three networks, least privilege

```yaml
networks:
  web: {}
  data:
    internal: true      # no route to or from the outside world
  monitoring: {}
```

| Service | web | data | monitoring | Why |
|---|---|---|---|---|
| frontend | ✅ | | | talks only to the backend |
| backend | ✅ | ✅ | ✅ | reached by frontend; reaches db; scraped by Prometheus; `web` is its way to the internet (Open-Meteo) |
| db, migrate | | ✅ | | only the backend and migrate may reach it |
| prometheus, grafana, loki, alloy, cadvisor | | | ✅ | the observability stack, apart from the app |

It is the lesson 07 security-group chain (alb → frontend → backend → db),
rebuilt with Docker networks on one host.

### 5.2 Proving it

```console
$ docker network ls --filter name=weather --format '{{.Name}}\t{{.Driver}}\tinternal={{.Internal}}'
weather_data        bridge  internal=true
weather_monitoring  bridge  internal=false
weather_web         bridge  internal=false

$ docker compose exec frontend nslookup db           # frontend → db
*** Can't find db: No answer                         ← not even the name resolves
$ docker compose exec frontend wget -qO- http://backend:3000/health
{"status":"ok","version":"dev"}                      ← frontend → backend: allowed

$ docker compose exec db wget -qO- -T3 https://api.open-meteo.com
wget: bad address 'api.open-meteo.com'               ← db → internet: blocked (internal network)
$ docker compose exec backend wget -qO- -T5 "https://api.open-meteo.com/v1/forecast?latitude=1&longitude=1&current=temperature_2m"
{"latitude":1.0193322,"longitude":0.9921...          ← backend → internet: allowed
```

### 5.3 Volumes

| Type | Example in this file | Lives in | Use for |
|---|---|---|---|
| **named volume** | `db-data:/var/lib/postgresql` | Docker's storage (`/var/lib/docker/volumes/weather_db-data/_data`) | data the app owns: databases, Prometheus, Grafana, Loki |
| **bind mount** | `./monitoring/prometheus.yml:/etc/prometheus/prometheus.yml:ro` | a path you choose on the host | config files from Git, source code during development |
| **tmpfs** | (not used) | RAM only | scratch data that must never touch disk |

`:ro` = read-only inside the container: Prometheus can read its config
but can't change it. Named volumes are created by Compose on the first
`up`, prefixed with the project name:

```console
$ docker volume ls --filter name=weather --format '{{.Name}}'
weather_db-data
weather_grafana-data
weather_loki-data
weather_prometheus-data
```

> **See it in Docker Desktop:** **Volumes** (left menu): the four
> `weather_*` volumes with their size; click one → **Stored data** to
> browse its files. **Containers** → `weather` groups the whole project.

## 6. Environment variables management

### 6.1 Where values come from

```text
.env (next to compose.yaml, gitignored)      POSTGRES_PASSWORD=localPass123
            │  Compose reads it to fill in ${...}
            ▼
compose.yaml   DATABASE_URL: postgresql://app:${POSTGRES_PASSWORD}@db:5432/weather
            │  docker compose config shows the result
            ▼
container      DATABASE_URL=postgresql://app:localPass123@db:5432/weather
```

| Syntax | Meaning |
|---|---|
| `${VAR}` | value of VAR, or empty |
| `${VAR:-default}` | VAR, or `default` if unset/empty |
| `${VAR:?message}` | VAR, or **stop with an error** (required values: passwords) |
| `$$` | a literal `$` (for the container's shell) |

Precedence, highest first: **your shell's environment** → `--env-file`
/ `.env` → the `:-default` in the file. The EC2 deploy uses exactly this:
`.env` holds the passwords, and `export IMAGE_TAG=<sha>` in the shell
picks the release (§11.3).

Two different things share the word "env":

| | `${VAR}` in compose.yaml + `.env` | `environment:` / `env_file:` on a service |
|---|---|---|
| Who reads it | **Compose**, while reading the file | the **container**, at runtime |
| Purpose | fill in the YAML | set the app's env vars |

```bash
cp .env.example .env      # then change both passwords
docker compose config | grep DATABASE_URL    # check what the container will get
```

Forget a required one and Compose refuses to start anything:

```console
$ POSTGRES_PASSWORD= docker compose up -d
Error while interpolating services.db.environment.POSTGRES_PASSWORD: required variable POSTGRES_PASSWORD is missing a value: set POSTGRES_PASSWORD in .env
```

### 6.2 Secrets

- `.env` is in `.gitignore`. Only `.env.example` (fake values) is committed.
- On EC2 the passwords are generated **on the instance** at first boot
  (`openssl rand -hex 16`, in [`user_data.sh.tpl`](user_data.sh.tpl)),
  stored in `/opt/weather/.env` (mode 600). They are never in Git, in
  GitHub, in Terraform state or in an image.
- `docker inspect` and `docker compose config` show env values in plain
  text to anyone who can run Docker on that host. For stronger isolation,
  Compose `secrets:` mount values as files instead, and production
  setups fetch them from Secrets Manager (as lessons 08-16 did).

> **Common pitfall: special characters in `POSTGRES_PASSWORD`.** The
> password is placed inside a URL (`DATABASE_URL`). A password with `@`,
> `/`, `:` or `#` breaks the URL and the backend fails with `getaddrinfo
> ENOTFOUND` or "password authentication failed". Use letters and
> digits (the generated hex password is), or URL-encode it, as lesson
> 15's `user_data` did for RDS.

## 7. Deploying the full stack with Docker Compose

From the repo:

```bash
cd 18-docker-compose
cp .env.example .env          # set POSTGRES_PASSWORD and GRAFANA_ADMIN_PASSWORD
docker compose --profile monitoring up -d --build
```

```console
$ docker compose --profile monitoring ps --format 'table {{.Service}}\t{{.Status}}\t{{.Ports}}'
SERVICE      STATUS                    PORTS
alloy        Up 32 seconds
backend      Up 4 minutes (healthy)    3000/tcp
cadvisor     Up 34 seconds (healthy)   8080/tcp
db           Up 4 minutes (healthy)    5432/tcp
frontend     Up 4 minutes (healthy)    0.0.0.0:8088->80/tcp, [::]:8088->80/tcp
grafana      Up 31 seconds             127.0.0.1:3000->3000/tcp
loki         Up 33 seconds             3100/tcp
prometheus   Up 33 seconds             127.0.0.1:9090->9090/tcp

$ curl -s localhost:8088/health
{"status":"ok","version":"dev"}
$ curl -s localhost:8088/api/v1/history | jq -c '[.rows[].city]'
["Chattogram", "Dhaka"]
```

(Captured before the frontend moved to non-root Nginx on port 8080 —
lesson 17 §13. With today's image the `frontend` line reads
`0.0.0.0:8088->8080/tcp`. cAdvisor's own `8080/tcp` is inside its own
container, so the two don't clash.)

Open:

| URL | What |
|---|---|
| http://localhost:8088 | the Weather Board |
| http://localhost:3000 | Grafana: user `admin`, password = `GRAFANA_ADMIN_PASSWORD` |
| http://localhost:9090 | Prometheus (**Status → Targets**) |

Ports: only the frontend is published on all interfaces. Grafana and
Prometheus are published on `127.0.0.1` only, so they are reachable
from this machine but not from the network (on EC2: not from the
internet, §10.3). Loki, the database and the backend aren't published
at all.

## 8. Health checks and container monitoring

### 8.1 Where the health checks come from

| Service | Health check | Defined in |
|---|---|---|
| backend | `wget /health` | its image ([`backend/Dockerfile`](../backend/Dockerfile) `HEALTHCHECK`) |
| frontend | `wget /` | its image |
| db | `pg_isready` | `compose.yaml` (`healthcheck:` overrides/adds to the image's) |
| cadvisor | its own | its image |

`docker compose ps` and `docker ps` show `(healthy)`, `(unhealthy)` or
`(health: starting)`. The details, including the last 5 results:

```bash
docker inspect --format '{{json .State.Health}}' weather-backend-1 | jq
```

What a health check does **not** do on its own: replace an unhealthy
container. Docker only **reports** it. Compose uses it for start order
(`depends_on`) and for `up --wait`; the deploy script waits on it
(§11.3); restarting a *crashed* container is `restart: unless-stopped`'s
job. (Orchestrators such as ECS and Kubernetes do replace unhealthy
containers.)

### 8.2 Faster readiness: `--start-interval`

Docker runs the first check one `interval` (10 s) after start. During a
redeploy that means ~10 s of waiting before the frontend may start, even
though the backend was ready after ~1 s. Both images now use:

```dockerfile
HEALTHCHECK --interval=10s --timeout=3s --start-period=10s --start-interval=1s --retries=3 \
  CMD wget -qO- http://127.0.0.1:3000/health || exit 1
```

During the 10 s `start-period`, it checks **every second**. Measured on
EC2 during a redeploy, users saw the gap shrink from ~20 s to ~8 s
(§13).

### 8.3 Container resource monitoring

Quick look, any time:

```console
$ docker stats --no-stream --format '{{.Name}}\t{{.CPUPerc}}\t{{.MemUsage}}'
```

For history and graphs: **cAdvisor** (in the monitoring profile) reads
every container's cgroup counters (lesson 17 §2) and exposes them as
Prometheus metrics: `container_cpu_usage_seconds_total`,
`container_memory_working_set_bytes`, network and disk I/O, labelled by
container `name`. Prometheus scrapes it; Grafana graphs it (§10).
Memory per container on the EC2 instance, from Prometheus:

| Container | Memory |
|---|---|
| frontend (Nginx) | 4.5 MiB |
| backend (Node) | 36.2 MiB |
| db (Postgres) | 34.9 MiB |
| prometheus | 82.6 MiB |
| loki | 66.4 MiB |
| alloy | 57.7 MiB |
| cadvisor | 103.1 MiB |
| grafana | 324.0 MiB |

The app itself: ~76 MiB. The observability stack around it: ~630 MiB.
On a 2 GB t3.small that's fine. Remember it when sizing.

### 8.4 Scaling a service, and the Nginx DNS pitfall

```console
$ docker compose up -d --scale backend=3
$ docker compose exec frontend nslookup backend | grep Address | tail -3
Address: 172.20.0.2
Address: 172.20.0.4
Address: 172.20.0.5                  ← Docker DNS returns every replica
```

Then 30 requests to `/api/v1/history`, counted per replica from each
one's own `/metrics`:

```console
30 requests, frontend NOT restarted:
  weather-backend-1: 30
  weather-backend-2: (none)
  weather-backend-3: (none)
after `docker compose restart frontend` + 30 more (cumulative):
  weather-backend-1: 37
  weather-backend-2: 15
  weather-backend-3: 8
```

> **Common pitfall: scaling the backend does nothing for traffic.** Nginx
> looks up `backend` **once, when it starts**, and keeps those addresses.
> The two new replicas were healthy but received nothing until the
> frontend was restarted; after that, Nginx spread requests across all
> three. Restart the frontend after scaling (or configure Nginx with
> `resolver 127.0.0.11 valid=10s;` and a variable in `proxy_pass`, so it
> re-resolves). Prometheus has no such problem: `dns_sd_configs` re-asks
> DNS every 15 s and found all three replicas as targets.

Two replicas on one host still share one machine: if the instance dies,
both die. Scaling here helps CPU-bound load; for availability across
machines, use lesson 13's Auto Scaling groups or an orchestrator.

## 9. Logging with Loki — collecting Docker container logs

### 9.1 Where container logs go

A container's stdout/stderr is captured by Docker's **logging driver**
(default `json-file`: `/var/lib/docker/containers/<id>/<id>-json.log`).
That's what `docker logs` reads. The backend already logs JSON to stdout
(pino), so nothing in the app changes.

In three-tier-deployment, **Promtail** tailed log *files* (PM2's, Nginx's).
With containers there are no app log files; the log collector asks Docker
instead. This lesson uses **Grafana Alloy**, Grafana's current collector.
Promtail reached end-of-life in 2026, and Alloy replaces it, with the
same Loki on the other end.

```mermaid
flowchart LR
    be["backend stdout (JSON)"] --> dd["Docker logging driver<br/>json-file"]
    fe["frontend stdout (Nginx access log)"] --> dd
    db2["db stdout"] --> dd
    dd -->|"Docker API<br/>/var/run/docker.sock"| alloy["Grafana Alloy<br/>discover → label → parse"]
    alloy -->|"push"| loki[("Loki")]
    loki --> grafana["Grafana<br/>Explore / dashboard"]
```

### 9.2 The Alloy config, step by step

[`monitoring/config.alloy`](monitoring/config.alloy):

```alloy
// 1. Find the containers: only this Compose project's.
discovery.docker "local" {
  host = "unix:///var/run/docker.sock"
  filter {
    name   = "label"
    values = ["com.docker.compose.project=weather"]
  }
}

// 2. Docker metadata → Loki labels
discovery.relabel "containers" {
  targets = []
  rule {
    source_labels = ["__meta_docker_container_name"]
    regex         = "/(.*)"
    target_label  = "container"
  }
  rule {
    source_labels = ["__meta_docker_container_label_com_docker_compose_service"]
    target_label  = "service"
  }
  // ... project label
}

// 3. Read their logs
loki.source.docker "containers" {
  host          = "unix:///var/run/docker.sock"
  targets       = discovery.docker.local.targets
  relabel_rules = discovery.relabel.containers.rules
  forward_to    = [loki.process.backend_json.receiver]
}

// 4. backend lines are JSON: lift "level" into a label
loki.process "backend_json" {
  stage.match {
    selector = "{service=\"backend\"}"
    stage.json   { expressions = { level = "level" } }
    stage.labels { values = { level = "" } }
  }
  forward_to = [loki.write.local.receiver]
}

// 5. Ship to Loki
loki.write "local" {
  endpoint { url = "http://loki:3100/loki/api/v1/push" }
}
```

Alloy's config is a pipeline of named **components**; each one's output
(`.targets`, `.receiver`) feeds the next. Compose labels every container
with `com.docker.compose.service` and `…project`, so the logs get
`service="backend"` for free.

In `compose.yaml`, Alloy gets the Docker socket **read-only**:
`/var/run/docker.sock:/var/run/docker.sock:ro`.

> **Common pitfall: the Docker socket is root.** Any container with
> `/var/run/docker.sock` mounted can start new containers, including one
> that mounts the host's `/`. `:ro` stops it writing the socket *file*,
> not using the API. Mount it only into trusted, pinned images (Alloy,
> cAdvisor) and never into the app.

> **Common pitfall: collecting every container on the host.** Without the
> `filter` block, Alloy ships logs from **all** containers. On the test
> laptop that pulled in `redis` and `wp` from an unrelated project. The
> label filter keeps it to `weather`.

### 9.3 Query the logs (LogQL)

Proof that labels arrive (asked from inside the Grafana container):

```console
$ docker compose exec grafana wget -qO- http://loki:3100/loki/api/v1/label/service/values
{"status":"success","data":["alloy","backend","cadvisor","db","frontend","grafana","loki","prometheus"]}
```

In Grafana: **☰ menu → Explore** → data source **Loki** → switch the
query editor to **Code** and try:

| LogQL | Shows |
|---|---|
| `{service="backend"}` | all backend logs |
| `{service="backend", level="50"}` | only errors (pino: 30 info, 40 warn, 50 error) |
| `{service="backend"} \| json \| city="Dhaka"` | parse each JSON line, filter on a field |
| `{service="frontend"} \|= "/api/v1/forecast"` | Nginx access lines containing that text |
| `sum by (service) (count_over_time({project="weather"}[5m]))` | log lines per service, as a graph |

**Reproduce it:** produce an error and find it.

```bash
```console
$ docker compose stop db                      # break the database
$ curl -s localhost:8088/api/v1/history
{"error":true,"reason":"getaddrinfo EAI_AGAIN db"}
$ docker compose start db
```

The stopped container left the `data` network, so the name `db` no
longer resolves. Then in Explore, `{service="backend", level="50"}`:

```text
{"level":50,"time":"2026-10-25T11:55:02.375Z",...,"err":{"type":"Error","message":"getaddrinfo EAI_AGAIN db",...},"msg":"history query failed"}
```

## 10. Monitoring with Prometheus & Grafana

### 10.1 What Prometheus scrapes

[`monitoring/prometheus.yml`](monitoring/prometheus.yml):

```yaml
scrape_configs:
  - job_name: prometheus
    static_configs:
      - targets: ["localhost:9090"]
  - job_name: backend
    dns_sd_configs:                 # one target per backend replica, found via Docker DNS
      - names: ["backend"]
        type: A
        port: 9200
  - job_name: cadvisor
    static_configs:
      - targets: ["cadvisor:8080"]
```

In three-tier-deployment, Prometheus scraped `localhost:9200` and
`localhost:9201` (two PM2 workers on one VM). Here every target is a
**container name** on the `monitoring` network, and the backend's
metrics server listens on `0.0.0.0` (`METRICS_HOST`, lesson 17 §10).

```console
$ curl -s localhost:9090/api/v1/targets | jq -r '.data.activeTargets[] | "\(.labels.job) \(.labels.instance) \(.health)"'
backend 172.22.0.2:9200 up
cadvisor cadvisor:8080 up
prometheus localhost:9090 up
```

> **See it in Prometheus:** http://localhost:9090 → **Status** →
> **Target health**: three jobs, all **UP**. **Query** tab →
> `sum by (route) (rate(http_requests_total[1m]))` → **Graph**.

### 10.2 Grafana, provisioned from files

Nothing is clicked together by hand. At start-up Grafana reads:

- [`grafana/datasources/datasources.yml`](monitoring/grafana/datasources/datasources.yml):
  Prometheus and Loki, by container name;
- [`grafana/dashboards/`](monitoring/grafana/dashboards/): a dashboard
  provider and **Weather Board - Docker** (`weather-docker.json`).

Open Grafana → **☰ → Dashboards** → folder **Weather Board** →
**Weather Board - Docker**:

| Panel | Query (abridged) | Answers |
|---|---|---|
| Backend replicas up | `sum(up{job="backend"})` | how many backend containers Prometheus can see |
| Requests/s, 5xx (5 min) | `rate(http_requests_total…)` | traffic and errors |
| Running weather containers | `count(container_last_seen{name=~"weather-.+"})` | from cAdvisor |
| Requests/s by route and replica | `sum by (route, instance) (…)` | load balance across replicas (§8.4) |
| p95 latency by route | `histogram_quantile(0.95, …)` | how slow the slowest 5 % are |
| Container CPU / memory | cAdvisor `container_*` | which container uses what |
| Weather searches by city | `weather_search_requests_total` | the business metric |
| Container logs | Loki `{project="weather", service=~"$service"}` | logs beside the graphs; pick services at the top |

All ten panels were checked to return data through Grafana's query API
with the stack running.

**Reproduce it, step by step:**

1. Make traffic for ~2 minutes (from the repo root):
   ```bash
   bash scripts/probe.sh http://localhost:8088 120 0.2 /
   ```
   [`scripts/probe.sh`](../scripts/probe.sh) sends a request to `/health`
   (and here `/`) every 0.2 s and prints what answered.
2. Search a few cities in the Weather Board itself (each search hits
   `/api/v1/forecast`).
3. Grafana → **Weather Board - Docker**: *Requests/s* rises, *Weather
   searches by city* shows your cities, *Container CPU* shows backend and
   frontend moving.
4. `docker compose up -d --scale backend=2 && docker compose restart frontend`
   → *Backend replicas up* becomes 2 and *Requests/s by route and replica*
   splits into two lines.

### 10.3 Grafana on EC2 — no open port

On EC2 Grafana listens on the instance's `127.0.0.1:3000` only, so the
security group has nothing to open. Reach it with an **SSM port
forwarding session** (needs the
[Session Manager plugin](https://docs.aws.amazon.com/systems-manager/latest/userguide/session-manager-working-with-install-plugin.html)
for the AWS CLI):

```bash
terraform -chdir=18-docker-compose output -raw grafana_tunnel_command | bash
# then open http://localhost:3000 on your laptop
```

The admin password was generated on the instance:

```bash
# in an SSM shell on the instance (terraform output -raw ssm_command)
sudo grep GRAFANA_ADMIN_PASSWORD /opt/weather/.env
```

## 11. Deploying containers on AWS EC2

### 11.1 What gets created

```bash
cd 18-docker-compose
cp terraform.tfvars.example terraform.tfvars    # your repo, and the immutable sub prefix (lesson 15 §3)
cp backend.hcl.example backend.hcl              # your account ID
terraform init -backend-config=backend.hcl
terraform apply
```

```console
Apply complete! Resources: 16 added, 0 changed, 0 destroyed.

Outputs:
app_url = "http://47.129.129.126"
github_variables = {
  "DOCKER_APP_URL" = "http://47.129.129.126"
  "DOCKER_AWS_REGION" = "ap-southeast-1"
  "DOCKER_AWS_ROLE_ARN" = "arn:aws:iam::738928894806:role/three-tier-terraform-18-github-deploy"
  "DOCKER_DEPLOY_BUCKET" = "three-tier-terraform-18-deploy-738928894806"
  "DOCKER_ECR_PREFIX" = "738928894806.dkr.ecr.ap-southeast-1.amazonaws.com/three-tier-terraform-18"
  "DOCKER_INSTANCE_ID" = "i-0777479e067cb3f51"
}
grafana_tunnel_command = "aws ssm start-session --target i-0777479e067cb3f51 --document-name AWS-StartPortForwardingSession ..."
```

| Resource | Purpose |
|---|---|
| EC2 `t3.small`, Ubuntu 24.04, default VPC | the Docker host |
| security group: port **80** in, nothing else | the app; admin is SSM only |
| instance role: SSM + ECR **read** + S3 read of `releases/*` | pull images and bundles; no keys on the box |
| ECR `three-tier-terraform-18/{backend,frontend}`, tags **IMMUTABLE** | a pushed `:<sha>` can never be overwritten |
| S3 deploy bucket | one small bundle per release: `compose.yaml` + `monitoring/` + migrations |
| GitHub OIDC provider + deploy role | for §12 |

`image_tag_mutability = "IMMUTABLE"`: lesson 17's repositories were
`MUTABLE` so `latest` could move. Here every tag is a Git SHA, and
immutability guarantees that `backend:3c5e059` is the same image forever,
which is what makes rollback trustworthy.

Compared with lessons 13-16 there is **no** VPC, NAT gateway, ALB, RDS
or Auto Scaling group: one instance, ~US$0.026/hour.

### 11.2 First boot: `user_data`

[`user_data.sh.tpl`](user_data.sh.tpl) does three things:

1. Installs Docker Engine + Compose + the AWS CLI: lesson 17 §6.2,
   automated.
2. Generates `/opt/weather/.env` **once**: random hex passwords,
   `HTTP_PORT=80`, `IMAGE_PREFIX=<ECR>`, `COMPOSE_PROFILES=monitoring`.
3. Installs `/opt/weather/deploy.sh`, the only thing a deploy runs.

It starts no containers. The first deploy does.

### 11.3 `deploy.sh <release>`

```bash
aws s3 cp "s3://<bucket>/releases/$REL/bundle.tgz" /tmp/bundle.tgz
rm -rf /opt/weather/app && mkdir -p /opt/weather/app
tar -xzf /tmp/bundle.tgz -C /opt/weather/app             # same folder every time

aws ecr get-login-password | docker login --username AWS --password-stdin <registry>

cd /opt/weather/app/18-docker-compose
export IMAGE_TAG=$REL                                     # the shell beats .env
docker compose --env-file /opt/weather/.env pull --quiet
docker compose --env-file /opt/weather/.env up -d --no-build --remove-orphans --wait --wait-timeout 180
echo "$REL" > /opt/weather/RELEASE
```

- The bundle keeps the repo's layout (`18-docker-compose/…` and
  `database/migrations/…`), so `../database/migrations` in
  `compose.yaml` works unchanged on EC2.
- `pull` then `up`: images download while the old containers still serve.
  `up` then recreates **only** the services whose image or config changed.
- `--no-build`: there's no source code on the instance, only images.
- `--wait`: don't return until every service is running/healthy (or
  fail after 180 s), so a broken release fails the deploy instead of
  "succeeding" and then crashing.

> **Common pitfall: a new folder per release recreates everything.**
> A first version of `deploy.sh` extracted each release into its own
> folder (`releases/<sha>/`). Compose compares bind-mount **paths** too, so
> Prometheus, Grafana, Loki and Alloy were recreated on every deploy
> although nothing about them had changed. Extracting into the same
> folder fixed it: on the next deploy only `backend` and `frontend`
> were recreated, the rest stayed `Up 54 seconds`.

> **Common pitfall: `403 Forbidden` for a release that doesn't exist.**
> The instance role may only `s3:GetObject`. Without `s3:ListBucket`, S3
> won't even confirm whether a key exists, so a typo in the release SHA
> answers **403**, not 404. Check the SHA before suspecting IAM.

### 11.4 Run a deploy by hand (what the workflow automates)

From the repo root on your laptop:

```bash
eval "$(terraform -chdir=18-docker-compose output -json github_variables | jq -r 'to_entries[] | "export \(.key)=\(.value)"')"
V=$(git rev-parse --short HEAD)

aws ecr get-login-password --region $DOCKER_AWS_REGION | docker login --username AWS --password-stdin ${DOCKER_ECR_PREFIX%%/*}
docker build -t $DOCKER_ECR_PREFIX/backend:$V backend/
docker build -t $DOCKER_ECR_PREFIX/frontend:$V --build-arg BUILD_ID=$V frontend/
docker push $DOCKER_ECR_PREFIX/backend:$V
docker push $DOCKER_ECR_PREFIX/frontend:$V

tar -czf bundle.tgz 18-docker-compose/compose.yaml 18-docker-compose/monitoring database/migrations
aws s3 cp bundle.tgz s3://$DOCKER_DEPLOY_BUCKET/releases/$V/bundle.tgz

aws ssm send-command --instance-ids $DOCKER_INSTANCE_ID --document-name AWS-RunShellScript \
  --parameters "commands=[\"/opt/weather/deploy.sh $V\"]"
# watch it: Systems Manager → Run Command → Command history → the command → Output
curl -s $DOCKER_APP_URL/health
```

Result of the first deploy on a fresh instance (69 s, most of it pulling
eight images for the first time):

```console
SERVICE      IMAGE                                                       STATUS
alloy        grafana/alloy:v1.21.2                                       Up 10 seconds
backend      …/three-tier-terraform-18/backend:manual3                   Up 3 seconds (healthy)
cadvisor     ghcr.io/google/cadvisor:v0.60.6                             Up 11 seconds (healthy)
db           postgres:18-alpine                                          Up 10 seconds (healthy)
frontend     …/three-tier-terraform-18/frontend:manual3                  Up 2 seconds (healthy)
grafana      grafana/grafana:13.2.4                                      Up 10 seconds
loki         grafana/loki:3.7.9                                          Up 10 seconds
prometheus   prom/prometheus:v3.15.1                                     Up 11 seconds

$ curl -s http://47.129.129.126/health
{"status":"ok","version":"manual3"}
```

(`manual3` is the tag used for this hand-driven test; a real deploy uses
the commit SHA.)

> **See it in the console** (region: Asia Pacific (Singapore) `ap-southeast-1`, top-right):
> **Systems Manager** → **Run Command** → **Command history** → the command → instance ID → **Output**: the `docker compose ps` table above.
> **EC2** → **Instances** → `three-tier-terraform-18-docker-host` → **Security** tab: inbound **80** only.
> **ECR** → **Repositories** → `three-tier-terraform-18/backend` → **Images**: one tag per release.
> **S3** → `three-tier-terraform-18-deploy-…` → `releases/` → one folder per release, each with `bundle.tgz`.

## 12. Migrating GitHub Actions CI/CD from VMs to Docker

### 12.1 What changes

| Step | Lesson 15 (`asg-deploy.yml`, VMs) | This lesson (`docker-deploy.yml`, containers) |
|---|---|---|
| Build | `npm ci` + `vite build` on the runner; zip the results | `docker build` both Dockerfiles; **the image is the artifact** |
| Where the build goes | S3 `releases/<sha>/*.zip` | **ECR** `backend:<sha>`, `frontend:<sha>` (+ a tiny compose bundle in S3) |
| Runtime on the target | the AMI's Node/Nginx/PM2 must match | inside the image: nothing to match |
| Rollout | instance refresh: new **instances** | `docker compose up`: new **containers** on the same instance |
| Rollback | re-point `current/`, refresh again | `deploy.sh <old-sha>`: those images are still in ECR |
| How CI reaches AWS | OIDC role, no keys | same |

### 12.2 The workflow

[`.github/workflows/docker-deploy.yml`](../.github/workflows/docker-deploy.yml),
manual trigger (**Actions → Deploy containers to EC2 (Docker Compose) →
Run workflow**). Its steps:

```text
checkout
configure-aws-credentials (OIDC → three-tier-terraform-18-github-deploy)
Decide what to deploy     version = input SHA, or this commit's short SHA;
                          skip the build if ECR already has that tag (tags are immutable)
amazon-ecr-login          docker login to ECR
setup-buildx-action       BuildKit, with GitHub's cache
build-push-action ×2      build backend/ and frontend/, push :<sha>
                          cache-from/to type=gha: unchanged layers aren't rebuilt (lesson 17 §14)
Upload the compose bundle tar → s3://…/releases/<sha>/bundle.tgz
Deploy on the instance    ssm send-command "/opt/weather/deploy.sh <sha>", wait, print its output
Smoke test                10 × /health must report <sha>; / must answer
```

The role ([`github.tf`](github.tf)) can push to **these two** ECR
repositories, write `releases/*` in **this** bucket, and run a command on
**this** instance with the `AWS-RunShellScript` document. No EC2, IAM or
Terraform permissions: even a compromised workflow can't do more than
deploy.

### 12.3 Connect the repository

Set the six repository variables from the Terraform output (needs the
GitHub CLI, `gh`, logged in):

```bash
cd 18-docker-compose
terraform output -json github_variables | jq -r 'to_entries[] | "\(.key) \(.value)"' \
  | while read k v; do gh variable set "$k" --body "$v" --repo YOUR_USER/three-tier-terraform; done
```

> **See it on GitHub:** your fork → **Settings** → **Secrets and variables** → **Actions** → **Variables** tab: six `DOCKER_*` variables. No secrets are needed.

### 12.4 Run it

GitHub → your fork → **Actions** → **Deploy containers to EC2 (Docker
Compose)** → **Run workflow** → branch `main` → **Run workflow**. Or:

```bash
gh workflow run docker-deploy.yml --repo YOUR_USER/three-tier-terraform --ref main
gh run watch --repo YOUR_USER/three-tier-terraform
```

To deploy on every push instead, uncomment the `push:` trigger at the top
of the workflow.

**Roll back:** **Run workflow** again with **release** = an older short
SHA. "Decide what to deploy" finds its images in ECR, skips the build,
and `deploy.sh` runs those images.

## 13. Deploys and rollback, measured

All on the EC2 instance, with [`scripts/probe.sh`](../scripts/probe.sh)
sending back-to-back requests to `/health` and `/` from a laptop the
whole time (`bash scripts/probe.sh $DOCKER_APP_URL 75 0 /`).

**Redeploy of a new release** (`manual3` → `manual4`), after the §8.2 and
§11.3 fixes:

```console
11:48:27.646 UTC  200  version=manual3  color=-  front=200     ← last answer from the old release
11:48:33.221 UTC  000  version=-  color=-  front=000           ← one request: no answer (3 s timeout)
11:48:36.044 UTC  200  version=manual4  color=-  front=200     ← first answer from the new release

=== probe summary: 123 requests to http://47.129.129.126/health
    1 × no answer (timeout/refused)
    122 × HTTP 200
```

Only `backend` and `frontend` were recreated (the other six services kept
running). Before those fixes, the same kind of deploy left a ~20 s gap
with 3 failed requests (11:40:34.2 → 11:40:54.8 UTC).

**Why any gap at all?** On one host, `docker compose up` **stops** the old
container and then starts the new one; there's no load balancer to keep
the old one serving until the new one is ready. ~8 s and one failed
request is the honest price of single-host Compose. Lessons 13-16 avoided
it with a load balancer in front of several instances (lesson 15: 634/634
requests succeeded during a rollout; lesson 16: blue/green). Orchestrators
(ECS, Kubernetes) do rolling container updates the same way.

**Rollback** (`deploy.sh manual3` while `manual4` ran): **19 s**, nothing
rebuilt, only backend and frontend recreated.

```console
backend      …/three-tier-terraform-18/backend:manual3    Up 3 seconds (healthy)
frontend     …/three-tier-terraform-18/frontend:manual3   Up 1 second (healthy)
$ curl -s http://47.129.129.126/health
{"status":"ok","version":"manual3"}
```

And the search history survived every deploy and the rollback: it lives
in the `weather_db-data` volume, not in a container.

## 14. Comparing: traditional VM deployment vs Docker deployment

Measured numbers from this repo:

| | VMs: lessons 13-15 (ASG + ALB + RDS) | Docker Compose: this lesson |
|---|---|---|
| AWS resources | VPC, NAT, ALB, 2 ASGs (4 instances), RDS, S3, … | 1 instance, 2 ECR repos, 1 S3 bucket |
| Approx. cost | ~US$0.16/hour (lesson 13) | ~US$0.026/hour (t3.small) |
| Deploy time | 7 min 37 s (lesson 15 run: instance refresh) | 19-25 s redeploy; 69 s first deploy |
| User-visible gap during deploy | **none** (634/634 OK) | **~8 s, 1 failed request** |
| Rollback | re-point S3 + another instance refresh: minutes | 19 s |
| Survives an instance failure | yes: ASG replaces it, ALB routes around it | **no**: one host |
| Database | RDS: managed backups, Multi-AZ possible | container + volume: your backups |
| Dev = prod? | no (laptop ≠ AMI + RDS) | yes: same images, same compose file |
| Runtime drift | AMI vs app can drift (Node versions) | impossible: runtime inside the image |
| Observability | CloudWatch; Prometheus/Loki installed per VM | the whole stack is 5 more services in the same file |

Neither wins outright. Containers fix **packaging**: one artifact, fast
deploys, dev/prod parity. A single host doesn't fix **availability**.
The usual production answer combines them: container images, run by an
orchestrator across several machines behind a load balancer (Amazon
ECS / EKS).

## 15. Clean up

```bash
# local
cd 18-docker-compose
docker compose --profile monitoring down -v     # -v: also delete the local volumes (data)

# AWS
terraform destroy                               # instance, ECR repos (with images), bucket, roles, OIDC provider

# GitHub repository variables
for v in DOCKER_AWS_REGION DOCKER_AWS_ROLE_ARN DOCKER_ECR_PREFIX DOCKER_DEPLOY_BUCKET DOCKER_INSTANCE_ID DOCKER_APP_URL; do
  gh variable delete $v --repo YOUR_USER/three-tier-terraform
done
```

Or the one-command safety net, which also handles ECR repositories and
the `DOCKER_*` variables:

```bash
bash scripts/cleanup-everything.sh --yes --github-repo YOUR_USER/three-tier-terraform --include-github-oidc
```

## If it breaks

| Symptom | Cause | Fix |
|---|---|---|
| `required variable POSTGRES_PASSWORD is missing a value` | no `.env` next to `compose.yaml` | `cp .env.example .env` (§6) |
| backend `unhealthy`, logs `password authentication failed` | `.env` password changed after the volume was created; Postgres keeps the **first** password | change it back, or `down -v` to start a new empty database (data lost) |
| backend logs `ENOTFOUND` / auth errors with an odd password | special characters in `POSTGRES_PASSWORD` | letters and digits only (§6.2) |
| History lost after `up` | volume mounted at `/var/lib/postgresql/data` with Postgres 18 | mount at `/var/lib/postgresql` (§3.2) |
| `relation "search_history" does not exist` | `migrate` didn't run or failed | `docker compose logs migrate` |
| frontend restarting: `host not found in upstream "backend"` | backend not healthy/not on `web` | `docker compose ps backend`; check `networks` |
| scaled backend, but one replica gets everything | Nginx resolved `backend` at start | `docker compose restart frontend` (§8.4) |
| Grafana dashboard panels "No data" | monitoring profile not running, or no traffic yet | `--profile monitoring up -d`; run `probe.sh` (§10.2) |
| No logs in Loki | Alloy can't read the Docker socket, or filter mismatched | `docker compose logs alloy`; project must be `weather` |
| deploy: `An error occurred (403) … HeadObject` | release SHA has no bundle in S3 | check the SHA (§11.3) |
| deploy: `no basic auth credentials` | ECR login failed on the instance | the role needs `AmazonEC2ContainerRegistryReadOnly`; `aws` CLI installed |
| workflow: `Not authorized to perform sts:AssumeRoleWithWebIdentity` | repo/branch/subject format not in the trust policy | `github_repo`, `github_branches`, `github_immutable_sub_prefix` (lesson 15 §3) |
| `tag invalid: The image tag '…' already exists in the '…' repository and cannot be overwritten because the tag is immutable.` | re-pushing an immutable tag | the workflow skips existing tags; don't push the same SHA by hand |
| `bind: address already in use` on 8088/3000 | another program owns the port | `HTTP_PORT=…` / `GRAFANA_PORT=…` in `.env` |

## Next

[19 — Database & Backend Migration to Kubernetes](../19-kubernetes-database-backend/):
the database and backend from this Compose file, run by an orchestrator.
