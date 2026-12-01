# 21 — Zabbix Monitoring System

> Prometheus and Grafana (lesson 20) were built for containers: they
> scrape metrics over HTTP from pods that come and go. A lot of the world
> still runs on **long-lived servers** — Linux and Windows machines, in
> offices, data centres and branch sites, often behind firewalls. **Zabbix**
> is the classic tool for that world: one central server, small **agents**
> on every machine, **proxies** that collect data inside remote networks,
> and **zabbix_sender** for pushing your own numbers. This lesson installs
> each piece by hand and gets data from Linux and Windows onto a dashboard.

> **Verification status:** run end to end on Zabbix **8.0.0 LTS** on
> 2026-11-29 and 2026-11-30 (all times UTC): server on Ubuntu 26.04 +
> PostgreSQL 18 (our class VM `143.14.22.130`), proxy `proxy-01` on the
> same VM, a second proxy `proxy-laptop` in Docker Desktop on a Windows 11
> laptop with a PSK-encrypted link, agent 2 on both, `zabbix_sender` on
> both, the dashboard, and login over the internet. The web-console forms
> (wizard §4.1, proxies, hosts, items, macro, dashboard) were filled
> through the Zabbix API with the same values; menu and field names were
> checked against the installed console's code. On Windows the agent ran
> from the official **zip** as a normal user (§7.4 B, no admin rights on
> that laptop); the **MSI** install (§7.4 A) and the **scheduled task**
> (§8.5) were not run. The clean-up (§10) was run on 2026-12-01 on both
> machines, and its step 5 checks all came back empty.

**Contents**

| Part | Sections |
|---|---|
| Plan | [1 What Zabbix is](#1-what-zabbix-is) · [2 Lab layout](#2-lab-layout) |
| Server | [3 Install the Zabbix server](#3-installing-the-zabbix-server) · [4 First login](#4-first-login-and-the-admin-password) |
| Proxy | [5 Install a proxy](#5-installing-a-zabbix-proxy) |
| Agents | [6 Linux agent](#6-linux-agent-through-the-proxy) · [7 Windows: a proxy on the laptop](#7-windows-a-second-proxy-on-the-laptop) |
| Custom metrics | [8 zabbix_sender](#8-custom-metrics-with-zabbix_sender) · [9 Dashboard](#9-a-dashboard-for-the-data) |
| Finish | [10 Clean up](#10-clean-up) · [If it breaks](#if-it-breaks) |

```text
21-zabbix-monitoring/
├── README.md
├── scripts/
│   ├── push-custom-metrics.sh     Linux: push custom metrics (cron, §8.4)
│   └── push-custom-metrics.ps1    Windows: push custom metrics (scheduled task, §8.5)
└── k8s/
    └── zabbix-web-ingress.yaml    ONLY for a VM that also runs k3s (§3.4)
```

---

## 1. What Zabbix is

### 1.1 The pieces

| Piece | What it does | Runs where | Port |
|---|---|---|---|
| **Zabbix server** | the brain: receives all data, stores it, checks triggers (alert rules), sends alerts | one central Linux machine | **10051** (listens) |
| **Database** | stores configuration and every collected value (history) | next to the server — PostgreSQL here | 5432 (local only) |
| **Web frontend** | the web console: PHP pages served by Nginx. Reads the database, and asks the server for its status | next to the server | 80 |
| **Zabbix proxy** | collects data **on behalf of** the server inside another network, buffers it, forwards it in batches | one per remote site / network | **10051** by default (10052 on our VM, §5) |
| **Zabbix agent 2** | small program on each monitored machine: CPU, memory, disk, network, services, logs | every Linux / Windows host | 10050 (passive checks only) |
| **zabbix_sender** | command-line tool: push **any** value you like into Zabbix | anywhere: scripts, cron jobs, CI | — (connects out) |

Without a proxy, every agent talks straight to the server. With a proxy:

```mermaid
flowchart LR
    LA[Linux agent] --> P
    WA[Windows agent] --> P
    ZS[zabbix_sender] --> P
    P["Zabbix proxy<br/>(remote site)"] --> S["Zabbix server<br/>(central)"]
    S --- DB[(PostgreSQL)]
    W["Web console<br/>(browser)"] --- DB
    W -->|server status| S
```

**Why proxies exist:**

- **One firewall hole instead of hundreds.** A branch office with 200
  servers opens one connection (proxy → server) instead of 200.
- **Survives network outages.** If the link to the server drops, the proxy
  keeps collecting and stores the data locally (SQLite here). It sends
  everything when the link returns.
- **Takes load off the server.** The proxy does the polling; the server
  only receives batches.

### 1.2 Active vs passive — who opens the connection?

This is the most important idea in Zabbix networking.

| | Passive check | Active check |
|---|---|---|
| Who connects | server/proxy **→** agent (port 10050) | agent **→** server/proxy (port 10051) |
| Who decides the schedule | server/proxy asks for each value | agent fetches its item list, then pushes values on its own |
| Firewall needed | inbound 10050 **on every host** | inbound 10051 **only on the server/proxy** |
| Template name ends with | `by Zabbix agent` | `by Zabbix agent active` |

Proxies have the same two modes: an **active proxy** connects to the
server; a **passive proxy** waits for the server to connect to it.

We use **active everywhere**. Then the only ports that must be open to
the outside are the ones on the server and the proxy. Agents can sit
behind NAT (a laptop on home Wi-Fi works fine) because they only make
outgoing connections.

### 1.3 Items, triggers, templates, hosts, macros

- **Host:** a thing you monitor (a server, a laptop, a switch).
- **Item:** one value to collect, e.g. `system.cpu.util` or
  `vfs.fs.size[/,pfree]`. Each has a **key**, a **type** (agent, agent
  active, trapper, …) and an interval.
- **Trigger:** a rule on items, e.g. "free disk < 10 %" → a **problem**.
- **Template:** a ready-made bundle of items, triggers and graphs. You link
  `Linux by Zabbix agent active` to a host and get ~60 items at once.
- **Trapper item:** an item that **doesn't collect** anything. It just
  waits for values pushed by `zabbix_sender` (§8).
- **Macro:** a named setting like `{$TRAPPER.ALLOWED_HOSTS}`, defined
  globally and overridable per host. Templates and items use macros
  instead of hard-coded values.

### 1.4 Zabbix vs Prometheus

| | Zabbix | Prometheus (lesson 20) |
|---|---|---|
| Made for | long-lived servers, network devices, Windows | containers, Kubernetes, microservices |
| How data arrives | agents (active/passive), proxies, SNMP, sender | server **scrapes** HTTP `/metrics` endpoints |
| Configuration | web console + database | YAML files + service discovery |
| Alerts, graphs, UI | all built in | separate: Alertmanager, Grafana |
| Windows support | first-class agent | via a separate exporter |

Many companies run both: Prometheus for Kubernetes, Zabbix for the VMs,
Windows servers and network gear.

---

## 2. Lab layout

You need **one Linux VM** (Ubuntu 26.04 or 24.04, 2 vCPU, 4 GB RAM is
plenty) and a **Windows laptop** with **Docker Desktop**.

We build **two sites**, like a company with a data centre and a branch
office:

- **Site 1, the VM:** the server, plus proxy `proxy-01` on the same
  machine (in real life it would be another machine in that network) and
  a Linux agent.
- **Site 2, your laptop:** proxy `proxy-laptop` (Zabbix has no Windows
  build of the proxy, so it runs in Docker), the Windows agent and
  Windows `zabbix_sender`. The laptop sits behind home/office NAT — the
  realistic case a proxy exists for.

```mermaid
flowchart BT
    subgraph site2["Site 2: Windows laptop (behind NAT)"]
        WA["Zabbix agent 2<br/>(host laptop-win)"] --> PL
        WS["zabbix_sender.exe<br/>(scheduled task)"] --> PL
        PL["Docker: Zabbix proxy<br/>proxy-laptop :10051"]
    end
    subgraph site1["Site 1: Linux VM"]
        LA["Zabbix agent 2<br/>(host = VM hostname)"] --> P1
        LS["zabbix_sender<br/>(cron)"] --> P1
        P1["Zabbix proxy<br/>proxy-01 :10052"] -->|active| S
        S["Zabbix server :10051"] --- DB[(PostgreSQL)]
        WEB["Nginx + PHP<br/>web console"] --- DB
    end
    PL -->|"active, PSK-encrypted, over the internet"| S
```

Arrows point the way each connection is **opened**: always from the
agent or proxy towards the server. So the only ports to open are on the
server:

| Port | Open to | Why |
|---|---|---|
| 22 | you | SSH |
| 80 | **your own IP** during the lab | web console (plain HTTP, §3.6) |
| 10051 | everyone, or your proxies' IPs | server: proxies connect here |

Port 10052 (proxy-01) and the laptop proxy's 10051 are only used
**inside** their own site, so they stay closed to the internet.

> **Our class VM is different.** It also runs the k3s cluster from
> lessons 19–20. Port 80 already belongs to k3s's Traefik, so the web
> console runs on port 8081 behind Traefik (§3.4), marked "**Class VM:**"
> below. On your own clean VM, ignore those boxes.

Names used in this lesson:

| | Value |
|---|---|
| VM IP | `143.14.22.130` — **use yours** everywhere you see it |
| Proxies | `proxy-01` (on the VM), `proxy-laptop` (Docker on the laptop) |
| Linux host name | the VM's hostname — ours is `lucky-heron`; **use the output of `hostname` on your VM** wherever you see `lucky-heron` |
| Windows host name | `laptop-win` |

---

## 3. Installing the Zabbix server

All commands run **on the VM as root** (`ssh root@YOUR_VM_IP`, then
`sudo -i` if you logged in as another user).

### 3.0 Put the VM on UTC

Every Zabbix log line carries the machine's local time. With the VM on
UTC, logs, the web console and your notes all agree:

```bash
timedatectl set-timezone Etc/UTC
timedatectl | grep "Time zone"
```

```text
                Time zone: Etc/UTC (UTC, +0000)
```

> **Class VM:** our VM is shared and stays on its own time zone (CET);
> the log samples below were converted to UTC.

### 3.1 Add the Zabbix package repository

Ubuntu's own repository has an old Zabbix. Zabbix publishes its own, one
per version. We use **8.0 LTS** (long-term support: 5 years of fixes).

```bash
cd /tmp
wget https://repo.zabbix.com/zabbix/8.0/release/ubuntu/pool/main/z/zabbix-release/zabbix-release_latest_8.0+ubuntu26.04_all.deb
dpkg -i zabbix-release_latest_8.0+ubuntu26.04_all.deb
apt update
```

On Ubuntu 24.04, use `...+ubuntu24.04_all.deb` instead.

> **Which version?** The packages listed at
> `https://repo.zabbix.com/zabbix/` are the choices. Pick the newest
> **LTS** (x.0: 6.0, 7.0, 8.0) for anything you'll keep. Server, proxy and
> agents should share the major version (8.0 here).

### 3.2 Install the packages

```bash
apt install -y zabbix-server-pgsql zabbix-frontend-php php-pgsql \
  zabbix-nginx-conf zabbix-sql-scripts zabbix-agent2 postgresql
```

| Package | Gives you |
|---|---|
| `zabbix-server-pgsql` | the server, built for PostgreSQL |
| `zabbix-frontend-php`, `php-pgsql` | the web console and PHP's PostgreSQL driver |
| `zabbix-nginx-conf` | a ready Nginx site for the console (pulls in Nginx + PHP-FPM) |
| `zabbix-sql-scripts` | the database schema |
| `zabbix-agent2` | the agent, so the server can monitor itself |
| `postgresql` | the database (version 18 on Ubuntu 26.04, 16 on 24.04) |

Check, and note your PHP version — later commands need it:

```bash
zabbix_server -V | head -1
ls /etc/php
```

```text
zabbix_server (Zabbix) 8.0.0
8.5
```

(Ubuntu 24.04 prints `8.3`.)

### 3.3 Create the database

```bash
# A random password, kept in a root-only file instead of your shell history.
# The ( ) subshell keeps the strict umask from applying to later commands.
(umask 077; openssl rand -hex 16 > /root/zabbix-db-password)
DBPW=$(cat /root/zabbix-db-password)

sudo -u postgres psql -c "CREATE USER zabbix WITH PASSWORD '$DBPW';"
sudo -u postgres createdb -O zabbix zabbix

# Load the schema: ~230 tables plus the default templates
zcat /usr/share/zabbix/sql-scripts/postgresql/server.sql.gz | sudo -u zabbix psql zabbix >/dev/null

# Tell the server the password
sed -i "s/^# DBPassword=.*/DBPassword=$DBPW/" /etc/zabbix/zabbix_server.conf
```

Check the tables are there:

```bash
sudo -u postgres psql -At zabbix -c "select count(*) from information_schema.tables where table_schema='public';"
```

```text
230
```

### 3.4 Configure Nginx

The package's Nginx site is the file **`/etc/zabbix/nginx.conf`**;
`/etc/nginx/conf.d/zabbix.conf` is only a **link** to it. Its `listen` and
`server_name` lines are commented out. Turn them on — in the real file:

```bash
ls -l /etc/nginx/conf.d/zabbix.conf      # ... zabbix.conf -> /etc/zabbix/nginx.conf
sed -i -E 's/^\s*#?\s*listen\s+8080;/        listen          80;/; s/^\s*#?\s*server_name\s+example.com;/        server_name     _;/' /etc/zabbix/nginx.conf
rm -f /etc/nginx/sites-enabled/default    # the "Welcome to nginx" site also wants port 80
nginx -t
```

`server_name _;` means "answer for any host name / IP".

> **Common pitfall: `sed -i` on the link.** `sed -i
> /etc/nginx/conf.d/zabbix.conf` doesn't edit through the link: it
> replaces the link with an edited **copy**. Nginx works, but the
> package's own file stays unedited, and the copy belongs to no package —
> so it survives an uninstall and breaks Nginx later. We did exactly that
> on our VM. Always edit `/etc/zabbix/nginx.conf`; check with `ls -l`
> that `conf.d/zabbix.conf` still shows `->`.

> **Class VM:** port 80 belongs to k3s's Traefik (it grabs port 80 with
> iptables rules, before Nginx would ever see the traffic). So on our VM
> Nginx listens on **8081** instead (put `8081` where the command above
> says `80`), and Traefik forwards a host name to it:
>
> ```bash
> # Pods (Traefik) may reach 8081; the internet may not
> ufw allow from 10.42.0.0/16 to any port 8081 proto tcp
> kubectl --context k3s-dev apply -f k8s/zabbix-web-ingress.yaml
> ```
>
> [`k8s/zabbix-web-ingress.yaml`](k8s/zabbix-web-ingress.yaml) is a
> Service **without a selector** plus a hand-written **EndpointSlice**
> pointing at the VM's own IP — the standard way to give something outside
> the cluster a Service name (lesson 19 §12 explains EndpointSlices). Use
> an IP that is **on the VM's network card** (`ip -4 addr`): on clouds
> that NAT the public IP (AWS, for example), that's the private IP. The
> console is then at **http://zabbix.143.14.22.130.nip.io**.

### 3.5 Start everything

```bash
PHPV=$(ls /etc/php)          # 8.5 on Ubuntu 26.04, 8.3 on 24.04
systemctl restart zabbix-server zabbix-agent2 nginx php$PHPV-fpm
systemctl enable zabbix-server zabbix-agent2 nginx php$PHPV-fpm
```

Check that the server listens and its log looks healthy:

```bash
ss -tlnp | grep -E ':(80|10051|10050) '
tail -3 /var/log/zabbix/zabbix_server.log
```

```text
 23351:20261129:122155.137 server #52 started [proxy group manager #1]
 23333:20261129:122156.104 enabling Zabbix agent checks on host "Zabbix server": interface became available
```

"Interface became available" = the server reached its own agent: the
built-in host **Zabbix server** is already being monitored.

### 3.6 Open the firewall

UFW may be **off** on a fresh VM — then rules do nothing. Allow SSH
**first** (turning UFW on without it locks you out), then the lab ports,
then switch it on:

```bash
ufw allow OpenSSH
ufw allow from YOUR_PUBLIC_IP to any port 80 proto tcp   # web console: only you
ufw allow 10051/tcp                                      # server: proxies connect here
ufw --force enable
ufw status
```

Your public IP: open `https://ifconfig.me` on your laptop.

On a cloud VM, open the same ports in the provider's firewall / security
group too.

> **Common pitfall: an internet-facing console over plain HTTP.** The
> console in this lab is **HTTP**: the password you type and the session
> cookie cross the network unencrypted. That's why port 80 is open to
> **your IP only**. For a console you keep, put HTTPS in front (for
> example Nginx with a Let's Encrypt certificate) — out of scope here.
> (Class VM: the console is reachable through Traefik on port 80 for the
> class demo — HTTP as well.)

> **10051 and who can be a proxy.** Port 10051 is open to everyone
> because your laptop's public IP changes. The server therefore can't
> trust the network alone: in §5.3 we pin `proxy-01` to `127.0.0.1`, and
> in §7.2 the laptop proxy proves itself with a pre-shared key. If your
> proxies have fixed IPs, also limit the port:
> `ufw allow from PROXY_IP to any port 10051 proto tcp`.

---

## 4. First login and the Admin password

### 4.1 The setup wizard

Open **http://YOUR_VM_IP/** (Class VM: **http://zabbix.143.14.22.130.nip.io**)
and finish the wizard **right away** — until it's done, anyone who
reaches the page can run it. It writes `/etc/zabbix/web/zabbix.conf.php`:

1. **Welcome** → language → **Next step**.
2. **Check of pre-requisites** — every line must say **OK** → **Next step**.
3. **Configure DB connection:**

   | Field | Value |
   |---|---|
   | Database type | **PostgreSQL** |
   | Database host | `localhost` |
   | Database port | `0` (= default 5432) |
   | Database name | `zabbix` |
   | Database schema | leave empty (= `public`) |
   | Store credentials in | **Plain text** (the other choice is HashiCorp Vault / CyberArk) |
   | User | `zabbix` |
   | Password | output of `cat /root/zabbix-db-password` on the VM |
   | Database TLS encryption | leave off (database is on the same machine) |

   → **Next step**.
4. **Settings** — **Zabbix server name**: something you'll recognise (we
   used `Ostad Zabbix`; it appears in the browser tab). **Default time
   zone: `UTC`**. → **Next step**.
5. **Pre-installation summary** → **Next step** → **Finish**.

### 4.2 Log in and change the password — immediately

Log in as **`Admin`** / **`zabbix`**. Every Zabbix install in the world has
this login, and bots try it on every public Zabbix they find.

**Users → Users → Admin → Change password**: current `zabbix`, a new
strong password, **Update**. You'll be logged out; log back in with the
new one.

> **Common pitfall: leaving `Admin`/`zabbix`.** Your console is reachable
> from the moment Nginx starts. Change the password before anything
> else — not "after class".

### 4.3 Look around

| Menu | What's there |
|---|---|
| **Dashboards** | the default "Global view" |
| **Monitoring → Problems** | active problems (triggers that fired) |
| **Monitoring → Latest data** | the newest value of every item — your main debugging page |
| **Data collection → Hosts** | add / edit hosts, link templates |
| **Administration → Proxies** | register proxies (§5) |
| **Administration → Macros** | global macros (§8.1) |

**Monitoring → Latest data**, filter **Hosts: Zabbix server**: CPU,
memory, disk values arriving every minute. The server is monitoring
itself.

---

## 5. Installing a Zabbix proxy

### 5.1 Install

The proxy needs its own small database. **SQLite** (a single file) is
the usual choice: nothing to set up, and the proxy only keeps data until
it has forwarded it.

```bash
apt install -y zabbix-proxy-sqlite3
```

### 5.2 Configure

Edit `/etc/zabbix/zabbix_proxy.conf` (or use the `sed` below):

| Setting | Value | Why |
|---|---|---|
| `ProxyMode` | `0` (the default) | **active** proxy: it connects to the server |
| `Server` | `127.0.0.1:10051` | where the server is. In real life: the server's IP |
| `Hostname` | `proxy-01` | the proxy's name. Must **exactly** match the name in the web console (§5.3) |
| `DBName` | `/var/lib/zabbix/zabbix_proxy.db` | for SQLite: the file path (created on first start) |
| `ListenPort` | `10052` | where agents and senders connect. Default is 10051 — taken by the server on this same VM |

```bash
C=/etc/zabbix/zabbix_proxy.conf
sed -i -E 's/^Server=.*/Server=127.0.0.1:10051/; s/^Hostname=.*/Hostname=proxy-01/; s#^DBName=.*#DBName=/var/lib/zabbix/zabbix_proxy.db#; s/^# ListenPort=.*/ListenPort=10052/' $C
mkdir -p /var/lib/zabbix && chown zabbix:zabbix /var/lib/zabbix
grep -E '^(Server|Hostname|DBName|ListenPort)=' $C
```

```text
Server=127.0.0.1:10051
Hostname=proxy-01
ListenPort=10052
DBName=/var/lib/zabbix/zabbix_proxy.db
```

On a separate proxy machine you'd keep `ListenPort` at 10051 and set
`Server=` to the server's IP.

### 5.3 Register the proxy in the web console

The server only accepts proxies it knows about.

**Administration → Proxies → Create proxy**:

- **Proxy name:** `proxy-01` (same as `Hostname=`)
- **Proxy mode:** **Active**
- **Proxy address:** `127.0.0.1` — the only address this proxy may
  connect from. Without it, anyone on the internet who guesses the name
  `proxy-01` could pose as it.
- **Add**

### 5.4 Start and check

```bash
systemctl enable --now zabbix-proxy
tail -f /var/log/zabbix/zabbix_proxy.log      # Ctrl+C to stop watching
```

The first lines may show:

```text
cannot send proxy data to server at "127.0.0.1": proxy "proxy-01" not found
```

followed, within about 10 seconds, by:

```text
[configuration syncer #1] received configuration data from server at "127.0.0.1", datalen 5816
```

The server reloads its configuration from the database every 10 s
(`CacheUpdateFrequency`), so a just-created proxy is "not found" for a
moment. If the error **doesn't** stop, the names don't match (§If it breaks).

In **Administration → Proxies**, `proxy-01` now shows **State: Online**,
**Version 8.0.0**, and a **Last seen** of a few seconds.

---

## 6. Linux agent through the proxy

The agent (installed in §3.2) currently serves the **Zabbix server** host
with **passive** checks. Now we also make it an **active** agent that
reports to the **proxy**, as a new host.

### 6.1 Configure the agent

`/etc/zabbix/zabbix_agent2.conf`:

| Setting | Value | Meaning |
|---|---|---|
| `Server` | `127.0.0.1` | who may **ask** this agent for values (passive checks) |
| `ServerActive` | `127.0.0.1:10052` | where to **send** values (active checks) — the proxy |
| `Hostname` | your VM's hostname (ours: `lucky-heron`) | which host in Zabbix these values belong to. Must match the host name in the console exactly |

```bash
C=/etc/zabbix/zabbix_agent2.conf
sed -i -E "s/^ServerActive=.*/ServerActive=127.0.0.1:10052/; s/^Hostname=.*/Hostname=$(hostname)/" $C
grep -E '^(Server|ServerActive|Hostname)=' $C
systemctl restart zabbix-agent2
```

```text
Server=127.0.0.1
ServerActive=127.0.0.1:10052
Hostname=lucky-heron
```

**Another Linux machine in site 1** would install `zabbix-agent2` the
same way (repository from §3.1) and set `Server=` and `ServerActive=` to
the proxy's address, e.g. `ServerActive=10.0.0.5:10052`. The proxy machine
then has to let that network in: `ufw allow from 10.0.0.0/24 to any port
10052 proto tcp`. Agents in **other** networks get their own proxy, like
the laptop in §7.

### 6.2 Create the host

**Data collection → Hosts → Create host**:

- **Host name:** your VM's hostname, e.g. `lucky-heron` (= the agent's `Hostname`)
- **Templates:** `Linux by Zabbix agent active`
- **Host groups:** `Linux servers`
- **Monitored by:** **Proxy** → `proxy-01`
- No interface needed: active checks don't connect to the agent.
- **Add**

### 6.3 Check

The agent log (`tail -f /var/log/zabbix/zabbix_agent2.log`) may show for
a moment:

```text
no active checks on server [127.0.0.1:10052]: host [lucky-heron] not found
active checks on server started to fail
active checks on server are active again
```

Same reason as in §5.4: the proxy fetches its configuration from the
server every 10 s (`ProxyConfigFrequency`), so a new host takes a moment
to reach it.

**Monitoring → Latest data**, **Hosts: lucky-heron**: values appear within
about 2 minutes, e.g. `CPU utilization`, `Available memory`, `Space
utilization` for each file system. The data took the path agent →
proxy → server.

---

## 7. Windows: a second proxy on the laptop

Your laptop plays **site 2**, a branch office behind NAT. Its proxy
collects from the Windows agent locally and forwards to the server over
**one outgoing connection** — no port to open anywhere except the
server's 10051 (already open from §3.6). That connection crosses the
internet, so we **encrypt** it.

All Windows commands run in **PowerShell**. Each block below starts with
the variables it needs, so it works in a fresh window.

### 7.1 Create a pre-shared key (PSK)

A PSK is a random secret that both proxy and server know. With it, the
connection is encrypted (TLS) and the server knows it's really your
proxy — not someone who guessed its name.

```powershell
$enc = "$env:LOCALAPPDATA\zabbix-proxy-enc"
New-Item -ItemType Directory -Force $enc | Out-Null
$bytes = New-Object byte[] 32
[Security.Cryptography.RandomNumberGenerator]::Fill($bytes)
-join ($bytes | ForEach-Object { $_.ToString('x2') }) | Set-Content -NoNewline "$enc\proxy-laptop.psk"
Get-Content "$enc\proxy-laptop.psk"      # 64 hex characters: you paste this in §7.2
```

(On Linux the same is `openssl rand -hex 32`.) Treat the key like a
password: don't commit it, don't paste it in chat.

### 7.2 Register the proxy

**Administration → Proxies → Create proxy**:

- **Proxy name:** `proxy-laptop`
- **Proxy mode:** **Active**
- **Encryption** tab: **Connections from proxy:** tick only **PSK**;
  **PSK identity:** `proxy-laptop-psk`; **PSK:** the 64 characters from §7.1
- **Add**

From now on the server **refuses** any unencrypted connection that
claims to be `proxy-laptop`. We tested it: with the old, unencrypted
container still running, the server log said

```text
cannot accept connection from proxy "proxy-laptop" at "<laptop's public IP>", allowed address: "": connection of type "unencrypted" is not allowed for proxy "proxy-laptop"
```

### 7.3 Run the proxy in Docker Desktop

Zabbix ships the proxy for Linux only; on Windows it runs in a container
(official image, same 8.0 version as the server). Start **Docker
Desktop**, then:

```powershell
$enc = "$env:LOCALAPPDATA\zabbix-proxy-enc"
docker run -d --name zabbix-proxy --restart unless-stopped -p 127.0.0.1:10051:10051 `
  -v "${enc}:/var/lib/zabbix/enc:ro" `
  -e ZBX_SERVER_HOST=143.14.22.130 -e ZBX_HOSTNAME=proxy-laptop `
  -e ZBX_TLSCONNECT=psk -e ZBX_TLSPSKIDENTITY=proxy-laptop-psk -e ZBX_TLSPSKFILE=proxy-laptop.psk `
  zabbix/zabbix-proxy-sqlite3:ubuntu-8.0-latest
```

| Part | Meaning |
|---|---|
| `-p 127.0.0.1:10051:10051` | the laptop's own agent and sender reach the proxy at `127.0.0.1:10051`. `127.0.0.1:` keeps it off your Wi-Fi network |
| `-v ...:/var/lib/zabbix/enc:ro` | the key folder, read-only inside the container |
| `ZBX_SERVER_HOST` | the server (= `Server=` in a proxy config file) — **your** VM's IP |
| `ZBX_HOSTNAME` | the proxy's name (= `Hostname=`); must match §7.2 |
| `ZBX_TLSCONNECT=psk` | connect to the server with PSK encryption (= `TLSConnect=psk`) |
| `ZBX_TLSPSKIDENTITY`, `ZBX_TLSPSKFILE` | identity and key file name; must match §7.2 |
| `--restart unless-stopped` | comes back with Docker Desktop after a reboot |

```powershell
docker logs zabbix-proxy 2>&1 | Select-String "Starting|received configuration"
```

```text
Starting Zabbix Proxy (active) [proxy-laptop]. Zabbix 8.0.0 (revision c81e276).
[configuration syncer #1] received configuration data from server at "143.14.22.130", datalen 67325
```

**Administration → Proxies** now lists both proxies as **Online**.

> **WSL instead of Docker:** in an Ubuntu WSL shell, the proxy installs
> exactly like §5 (`apt install zabbix-proxy-sqlite3` after the repository
> from §3.1), with `Server=143.14.22.130`, `Hostname=proxy-laptop`, the
> default `ListenPort=10051`, and `TLSConnect=psk`,
> `TLSPSKIdentity=proxy-laptop-psk`, `TLSPSKFile=/etc/zabbix/proxy-laptop.psk`
> (file owned by `zabbix`, mode 600). Windows reaches WSL's ports on `127.0.0.1`.

### 7.4 Install Zabbix Agent 2 on Windows

Downloads are at `https://cdn.zabbix.com/zabbix/binaries/stable/8.0/8.0.0/`
(or Zabbix's download page: **Zabbix packages → Agents → Windows, amd64,
8.0 LTS, OpenSSL**). Two ways:

**A. MSI installer — the normal way.** Needs an **Administrator**
PowerShell; installs a Windows service that starts at boot:

```powershell
$msi = "$env:TEMP\zabbix_agent2-8.0.0-windows-amd64-openssl.msi"
Invoke-WebRequest https://cdn.zabbix.com/zabbix/binaries/stable/8.0/8.0.0/zabbix_agent2-8.0.0-windows-amd64-openssl.msi -OutFile $msi
Start-Process msiexec -Wait -ArgumentList "/l*v `"$env:TEMP\agent2-install.log`" /i `"$msi`" /qn HOSTNAME=laptop-win SERVER=127.0.0.1 SERVERACTIVE=127.0.0.1:10051 LISTENIP=127.0.0.1 ENABLEPATH=1"
Get-Service "Zabbix Agent 2"     # Status: Running
```

| Option | Meaning |
|---|---|
| `Start-Process ... -Wait` | `msiexec` on its own returns at once; `-Wait` holds until the install has finished |
| `HOSTNAME` | the host name in Zabbix (§7.5) |
| `SERVER` | who may ask (passive): the local proxy |
| `SERVERACTIVE` | where to send (active): the local proxy |
| `LISTENIP=127.0.0.1` | the agent listens on the laptop only. Without it, it listens on every network, and the installer adds a Windows Firewall rule opening port 10050 |

Files land in `C:\Program Files\Zabbix Agent 2\` (agent,
`zabbix_sender.exe`, `zabbix_agent2.conf`, log). Running the MSI by
double-click asks for the same values; afterwards set
`ListenIP=127.0.0.1` in the config file and `Restart-Service "Zabbix Agent 2"`.

**B. Zip — no admin rights** (what we ran on the class laptop). The agent
runs as a normal program instead of a service:

```powershell
$d = "$env:LOCALAPPDATA\zabbix-agent2"
Invoke-WebRequest https://cdn.zabbix.com/zabbix/binaries/stable/8.0/8.0.0/zabbix_agent2-8.0.0-windows-amd64-openssl-static.zip -OutFile "$env:TEMP\agent2.zip"
Expand-Archive "$env:TEMP\agent2.zip" -DestinationPath $d -Force    # bin\ and conf\

$c = "$d\conf\zabbix_agent2.conf"
(Get-Content $c) | ForEach-Object {
  $_ -replace '^Server=.*', 'Server=127.0.0.1' `
     -replace '^ServerActive=.*', 'ServerActive=127.0.0.1:10051' `
     -replace '^Hostname=.*', 'Hostname=laptop-win' `
     -replace '^# ListenIP=.*', 'ListenIP=127.0.0.1' `
     -replace '^Include=\.\\zabbix_agent2\.d', "Include=$d\conf\zabbix_agent2.d"
} | Set-Content $c
Add-Content $c "LogFile=$d\zabbix_agent2.log"

Start-Process "$d\bin\zabbix_agent2.exe" -ArgumentList "-c `"$c`"" -WorkingDirectory "$d\conf" -WindowStyle Hidden
Get-Content "$d\zabbix_agent2.log" -Tail 3
```

| Change | Why |
|---|---|
| `ListenIP=127.0.0.1` | listen for passive checks on the laptop only — no Windows Firewall pop-up, nothing exposed on your network |
| `Include=` absolute | the zip's config says `.\zabbix_agent2.d\…`, relative to the **current folder**. `zabbix_sender -c` (§8.5) run from any other folder then fails with `…\.\zabbix_agent2.d\plugins.d: [2] No such file or directory` |
| `LogFile=` | the default is `C:\zabbix_agent2.log`, which a normal user can't write |

The zip agent stops when you sign out or restart. To start it again (and
Docker Desktop, if it isn't set to start at login):

```powershell
$d = "$env:LOCALAPPDATA\zabbix-agent2"
Start-Process "$d\bin\zabbix_agent2.exe" -ArgumentList "-c `"$d\conf\zabbix_agent2.conf`"" -WorkingDirectory "$d\conf" -WindowStyle Hidden
```

For anything permanent, use the MSI.

### 7.5 Create the host

**Data collection → Hosts → Create host**:

- **Host name:** `laptop-win`
- **Templates:** `Windows by Zabbix agent active`
- **Host groups:** type `Windows hosts`, pick *(new)*
- **Monitored by:** **Proxy** → `proxy-laptop`
- **Add**

The agent log first shows `host [laptop-win] not found`, then within
30 seconds (log times are the laptop's local time; here converted to UTC):

```text
2026/11/29 12:39:27.006370 [101] active checks on server are active again
```

Within about 2 minutes, **Monitoring → Latest data**, **Hosts:
laptop-win**: we saw 28 of the template's 93 items with values already, e.g.

```text
CPU utilization     = 27.3
Number of processes = 440
Total memory        = 16952647680
Uptime              = 19100
```

The rest have longer intervals (up to 1 h) and fill in later.

> **Common pitfall: the agent log keeps saying "host [laptop-win] not
> found".** The agent's `Hostname` and the host name in the console
> differ (case counts: `Laptop-Win` ≠ `laptop-win`), or the host is
> monitored by a **different** proxy than the one the agent talks to.

---

## 8. Custom metrics with zabbix_sender

Templates cover the standard things. But what about **your** numbers:
orders processed per minute, the result of a nightly backup, the length
of a queue? Your script knows the number; `zabbix_sender` **pushes** it to
a **trapper item**.

```mermaid
flowchart LR
    A[your script] -->|zabbix_sender| B[the host's proxy] --> C[Zabbix server] --> D["trapper item<br/>app.orders.count"]
```

### 8.1 Create trapper items

**Data collection → Hosts → lucky-heron (your VM's host) → Items → Create item**:

| Field | Item 1 | Item 2 |
|---|---|---|
| Name | `Orders processed (custom, via zabbix_sender)` | `Backup status message (custom, via zabbix_sender)` |
| Type | **Zabbix trapper** | **Zabbix trapper** |
| Key | `app.orders.count` | `app.backup.status` |
| Type of information | **Numeric (unsigned)** | **Text** |
| Allowed hosts | leave `{$TRAPPER.ALLOWED_HOSTS}` | leave `{$TRAPPER.ALLOWED_HOSTS}` |

The **key** is your choice — it's just the name your script uses. A
trapper item has no interval: it updates whenever a value arrives.

**Allowed hosts** = which IP addresses may push values. New in Zabbix 8:
it defaults to the global macro `{$TRAPPER.ALLOWED_HOSTS}`, whose value
(**Administration → Macros**) is `127.0.0.1,::1` — **only the machine the
proxy/server runs on**. That's fine here (sender and `proxy-01` share the
VM), and it's why §8.5 needs one extra step.

### 8.2 Send a value (Linux)

`zabbix_sender` is a separate package:

```bash
apt install -y zabbix-sender
zabbix_sender -z 127.0.0.1 -p 10052 -s lucky-heron -k app.orders.count -o 42
zabbix_sender -z 127.0.0.1 -p 10052 -s lucky-heron -k app.backup.status -o "backup OK at 12:27 UTC"
```

| Option | Meaning |
|---|---|
| `-z` / `-p` | where to send: the proxy that monitors this host, port 10052 |
| `-s` | host name in Zabbix (yours: the output of `hostname`) |
| `-k` | item key |
| `-o` | the value |

```text
Response from "127.0.0.1:10052": "processed: 1; failed: 0; total: 1; seconds spent: 0.000361"
sent: 1; skipped: 0; total: 1
```

`processed: 1` = stored. **Monitoring → Latest data**, your host,
name filter `custom`: `Orders processed` shows **42**.

> **Common pitfall: `processed: 0; failed: 1`.** Zabbix rejected the value
> and the sender doesn't say why — **the proxy's or server's log does**
> (`cannot process item … trap: …`). Usual causes:
> - the host name or key doesn't match an item exactly;
> - the item isn't type **Zabbix trapper**;
> - the value doesn't fit the type (text into Numeric);
> - the sender's IP isn't in **Allowed hosts** (§8.5);
> - **the host is monitored by a proxy and you sent to the server.** We
>   tried it: the same command with `-p 10051` (the server) gave
>   `processed: 0; failed: 1`. Values for a proxy-monitored host must go
>   through **that proxy**.

### 8.3 Let the agent config fill in the details

Typing `-z -p -s` everywhere is error-prone. `-c` reads them from the
agent config (`ServerActive=` and `Hostname=`):

```bash
zabbix_sender -c /etc/zabbix/zabbix_agent2.conf -k app.orders.count -o 55
```

```text
Response from "127.0.0.1:10052": "processed: 1; failed: 0; total: 1; seconds spent: 0.000304"
```

Several values at once: an **input** given with `-i`, one value per line,
`<host> <key> <value>`, where `-` means "the Hostname from `-c`".
`-i -` reads the lines from the command's standard input:

```bash
zabbix_sender -c /etc/zabbix/zabbix_agent2.conf -i - <<'EOF'
- app.orders.count 9
- app.backup.status "backup OK at 07:34 UTC"
EOF
```

```text
Response from "127.0.0.1:10052": "processed: 2; failed: 0; total: 2; seconds spent: 0.000035"
sent: 2; skipped: 0; total: 2
```

(`-i somefile.txt` reads the same lines from a file.)

### 8.4 Send every minute (Linux)

[`scripts/push-custom-metrics.sh`](scripts/push-custom-metrics.sh) does
exactly that (with a random number standing in for a real one). Copy it
from your clone of this repository to the VM — on your laptop, in the
repository folder:

```bash
scp 21-zabbix-monitoring/scripts/push-custom-metrics.sh root@YOUR_VM_IP:/tmp/
```

Then on the VM: install it and run it every minute from cron, as the
**`zabbix`** user — it only needs to read the agent config, not root:

```bash
install -m 755 /tmp/push-custom-metrics.sh /usr/local/bin/
echo "* * * * * zabbix /usr/local/bin/push-custom-metrics.sh >/dev/null 2>&1" > /etc/cron.d/zabbix-custom-metrics
sudo -u zabbix /usr/local/bin/push-custom-metrics.sh      # one run by hand
```

```text
Response from "127.0.0.1:10052": "processed: 2; failed: 0; total: 2; seconds spent: 0.000069"
```

After a few minutes, **Monitoring → Latest data → Orders processed →
Graph** shows a line with one point per minute. On our VM the stored
history read:

```text
07:36:01 UTC  73
07:35:01 UTC  19
07:34:44 UTC  9     (the by-hand runs)
```

### 8.5 Send from Windows

1. On host **`laptop-win`**, create two trapper items:

   | Field | Item 1 | Item 2 |
   |---|---|---|
   | Name | `Free space on C: (custom, via zabbix_sender)` | `Backup status message (custom, via zabbix_sender)` |
   | Type | **Zabbix trapper** | **Zabbix trapper** |
   | Key | `app.disk.c.free_gb` | `app.backup.status` |
   | Type of information | **Numeric (float)** | **Text** |

2. **Allow the sender's address.** The proxy runs in Docker, so it sees
   connections from the laptop as coming from Docker's network, not from
   `127.0.0.1`. With the default Allowed hosts our first sends failed,
   and the proxy log (`docker logs zabbix-proxy`) said why:

   ```text
   cannot process item "app.backup.status" trap: connection from "172.17.0.1" rejected, allowed hosts: "127.0.0.1,::1"
   ```

   Override the macro **for this host only**: **Data collection → Hosts →
   laptop-win → Macros → Add**: macro `{$TRAPPER.ALLOWED_HOSTS}`, value
   `127.0.0.1,::1,172.16.0.0/12` (Docker's usual address range) →
   **Update**. A host macro wins over the global one with the same name.
   If your log shows a different address (some Docker Desktop versions
   use `192.168.65.x`), add that range instead. (With the WSL or a native
   Linux proxy, `127.0.0.1` already matches and this step isn't needed.)

3. Send one value by hand:

   ```powershell
   $dir = "C:\Program Files\Zabbix Agent 2"        # MSI install
   & "$dir\zabbix_sender.exe" -c "$dir\zabbix_agent2.conf" -k app.backup.status -o "hello from Windows"
   ```

   Zip install: `$d = "$env:LOCALAPPDATA\zabbix-agent2"`, then
   `& "$d\bin\zabbix_sender.exe" -c "$d\conf\zabbix_agent2.conf" ...`.

   ```text
   Response from "127.0.0.1:10051": "processed: 1; failed: 0; total: 1; seconds spent: 0.000092"
   sent: 1; skipped: 0; total: 1
   ```

4. [`scripts/push-custom-metrics.ps1`](scripts/push-custom-metrics.ps1)
   sends a **real** number — the free space on `C:` — plus a status
   text. Windows doesn't run downloaded scripts by default, so call it
   through `powershell -ExecutionPolicy Bypass -File` (this allows **this
   one run** only; it doesn't change your settings). From the repository
   folder:

   ```powershell
   powershell -NoProfile -ExecutionPolicy Bypass -File 21-zabbix-monitoring\scripts\push-custom-metrics.ps1
   # zip install: add  -Dir "$env:LOCALAPPDATA\zabbix-agent2"
   ```

   ```text
   Response from "127.0.0.1:10051": "processed: 1; failed: 0; total: 1; seconds spent: 0.000467"
   Response from "127.0.0.1:10051": "processed: 1; failed: 0; total: 1; seconds spent: 0.000529"
   ```

   Run three times a minute apart, the history of `Free space on C:` read:

   ```text
   12:42:28 UTC  50
   12:41:28 UTC  50
   12:40:39 UTC  50
   ```

   The drive had 49.953 GB free; the script rounds to one decimal
   (`50.0`), and Zabbix displays that as `50`.

5. **Every minute, with the MSI install** (Administrator PowerShell; not
   run on the class laptop). The script goes into the agent's folder,
   which only administrators can change, and the task runs as the
   low-privilege **LOCAL SERVICE** account — so nobody can swap the script
   for something that then runs with high rights:

   ```powershell
   $dir = "C:\Program Files\Zabbix Agent 2"
   New-Item -ItemType Directory -Force "$dir\scripts" | Out-Null
   Copy-Item 21-zabbix-monitoring\scripts\push-custom-metrics.ps1 "$dir\scripts\"

   $action    = New-ScheduledTaskAction -Execute powershell.exe `
                  -Argument "-NoProfile -ExecutionPolicy Bypass -File `"$dir\scripts\push-custom-metrics.ps1`""
   $trigger   = New-ScheduledTaskTrigger -Once -At (Get-Date) -RepetitionInterval (New-TimeSpan -Minutes 1)
   $principal = New-ScheduledTaskPrincipal -UserId "NT AUTHORITY\LOCAL SERVICE" -LogonType ServiceAccount
   Register-ScheduledTask -TaskName "Zabbix custom metrics" -Action $action -Trigger $trigger -Principal $principal
   ```

   > **Common pitfall: a SYSTEM task running a script anyone can edit.**
   > A folder you create directly under `C:\` (like `C:\zabbix`) lets every
   > signed-in user change the files in it. A task that runs such a
   > script as SYSTEM hands those users full control of the machine.

---

## 9. A dashboard for the data

**Dashboards → Create dashboard**, name it `Ostad lab`, then **Add
widget** for each:

| Widget type | Item | Shows |
|---|---|---|
| **Graph (classic)**, source *Simple graph* | `lucky-heron: CPU utilization` | Linux CPU, through `proxy-01` |
| **Graph (classic)**, source *Simple graph* | `laptop-win: CPU utilization` | Windows CPU, through `proxy-laptop` |
| **Graph (classic)**, source *Simple graph* | `lucky-heron: Orders processed (custom, via zabbix_sender)` | the Linux custom metric from cron |
| **Item value** | `lucky-heron: Backup status message (custom, via zabbix_sender)` | the latest text from the Linux sender |
| **Item value** | `laptop-win: Free space on C: (custom, via zabbix_sender)` | the Windows custom metric |
| **Problems** | (defaults) | anything wrong right now |

**Save changes**. Leave it open: the graphs move every minute.

Check the proxies are doing the work: **Administration → Proxies** shows
both **Online**, `proxy-01` with your Linux host and `proxy-laptop` with
`laptop-win`.

---

## 10. Clean up

Newest piece first. Windows commands in PowerShell, Linux commands on the
VM as root.

**1. Windows laptop:**

```powershell
# Scheduled task (if you created it, §8.5) - Administrator PowerShell
Unregister-ScheduledTask -TaskName "Zabbix custom metrics" -Confirm:$false -ErrorAction SilentlyContinue

# Proxy container, its volumes, its image, and the key
docker rm -fv zabbix-proxy
docker rmi zabbix/zabbix-proxy-sqlite3:ubuntu-8.0-latest
Remove-Item -Recurse -Force "$env:LOCALAPPDATA\zabbix-proxy-enc"

# MSI install: Settings -> Apps -> Installed apps -> Zabbix Agent 2 -> Uninstall
# Zip install:
Stop-Process -Name zabbix_agent2 -ErrorAction SilentlyContinue
Remove-Item -Recurse -Force "$env:LOCALAPPDATA\zabbix-agent2", "$env:TEMP\agent2.zip" -ErrorAction SilentlyContinue
```

**2. On the VM — custom-metrics cron job:**

```bash
rm -f /etc/cron.d/zabbix-custom-metrics /usr/local/bin/push-custom-metrics.sh /tmp/push-custom-metrics.sh
```

**3. Stop the services, drop the database, remove the packages:**

```bash
PHPV=$(ls /etc/php)
systemctl disable --now zabbix-server zabbix-proxy zabbix-agent2 nginx php$PHPV-fpm

sudo -u postgres dropdb zabbix
sudo -u postgres dropuser zabbix

DEBIAN_FRONTEND=noninteractive apt purge -y 'zabbix-*' nginx nginx-common "php$PHPV-*" 'postgresql*'
DEBIAN_FRONTEND=noninteractive apt autoremove --purge -y
rm -rf /etc/zabbix /var/lib/zabbix /var/log/zabbix /var/lib/postgresql /etc/postgresql
rm -f /etc/nginx/conf.d/zabbix.conf /root/zabbix-db-password /tmp/zabbix-release_*.deb
```

| Line | Why |
|---|---|
| `DEBIAN_FRONTEND=noninteractive` | purging PostgreSQL can otherwise stop and ask whether to delete its data folders |
| `'zabbix-*'` | includes `zabbix-release`, so the repository from §3.1 goes too |
| `rm -f /etc/nginx/conf.d/zabbix.conf` | the link from §3.4 (or a stray copy, see the §3.4 pitfall) |

Deleting the database also deletes everything you configured (proxies,
hosts, items, macros, dashboard) — no need to remove them in the console
first.

> **Common pitfall: purging packages something else needs.** On a clean
> lab VM nothing else uses Nginx, PHP or PostgreSQL. On a shared machine,
> check first (`ls /etc/nginx/conf.d /etc/nginx/sites-enabled`,
> `sudo -u postgres psql -l`), and purge only the `zabbix-*` packages if
> anything else is there.

**4. Firewall:**

```bash
ufw delete allow 10051/tcp
ufw delete allow from YOUR_PUBLIC_IP to any port 80 proto tcp
ufw status
```

> **Class VM:** keep port 80 (Traefik) and leave the time zone alone.
> Remove the k3s parts instead:
>
> ```bash
> ufw delete allow from 10.42.0.0/16 to any port 8081 proto tcp
> kubectl --context k3s-dev delete namespace zabbix   # the Ingress, Service, EndpointSlice
> ```
>
> Then check the cluster wasn't affected: `kubectl --context k3s-dev get
> nodes` shows `Ready`.

**5. Verify:**

```bash
systemctl list-units 'zabbix*' --all --no-legend    # no output
dpkg -l | grep -E 'zabbix|nginx|php8|postgresql'    # no output
ss -tlnp | grep -E ':(8081|10050|10051|10052|5432) ' # no output
ls /etc/nginx/conf.d/zabbix.conf 2>&1               # No such file or directory
```

```powershell
docker ps -a --filter name=zabbix     # only the header line
Get-Process zabbix_agent2 -ErrorAction SilentlyContinue   # no output
```

---

## If it breaks

First look, always: the **log** of the piece that's failing —
`/var/log/zabbix/zabbix_server.log`, `zabbix_proxy.log`,
`zabbix_agent2.log` (laptop proxy: `docker logs zabbix-proxy`; Windows
agent: next to its config). Then **Monitoring → Latest data** for the host.

| Symptom | Cause | Fix |
|---|---|---|
| Web console: "Database error" | wrong DB password in the wizard, or PostgreSQL not running | `cat /root/zabbix-db-password`; `systemctl status postgresql` |
| Web console: "Zabbix server is not running" banner | server stopped, or its DB password is wrong | `tail /var/log/zabbix/zabbix_server.log`; check `DBPassword=` (§3.3) |
| Browser can't reach the console at all | port 80 not allowed for your IP (UFW or cloud firewall), your IP changed, or Nginx not listening | `ufw status`; `ss -tlnp \| grep :80`; `nginx -t` |
| You locked yourself out of SSH | `ufw enable` without `ufw allow OpenSSH` | your cloud provider's web console → `ufw allow OpenSSH` |
| Class VM: Traefik answers `404` for `zabbix.…nip.io` | Ingress not applied, or wrong host | `kubectl --context k3s-dev -n zabbix get ingress` |
| Class VM: Traefik answers `504` / `Bad Gateway` | UFW blocks pods from reaching 8081, or the EndpointSlice IP isn't on the VM's network card | the `ufw allow from 10.42.0.0/16 …` rule; `ip -4 addr` (§3.4) |
| Proxy log: `proxy "NAME" not found` (doesn't stop) | `Hostname=` / `ZBX_HOSTNAME` ≠ name in **Administration → Proxies** | make them identical, restart the proxy |
| Server log: `connection of type "unencrypted" is not allowed for proxy` | the proxy runs without PSK, but the server requires it | `ZBX_TLSCONNECT=psk` etc. (§7.3) |
| Proxy can't connect, server log mentions TLS / PSK | identity or key differ between proxy and console | compare `ZBX_TLSPSKIDENTITY` with **PSK identity**, and the file with **PSK** (§7.2) |
| Server log: `cannot accept connection from proxy … allowed address` | the proxy connects from an address not in **Proxy address** | fix **Proxy address** (§5.3) |
| Proxy log: `cannot connect to [[x.x.x.x]:10051]` | server port closed, or wrong `Server=` / `ZBX_SERVER_HOST` | `ufw allow 10051/tcp` on the server; check the cloud firewall |
| Agent log: `host [NAME] not found` (doesn't stop) | `Hostname=` ≠ host name in the console, or the host is monitored by a different proxy | fix the name; check **Monitored by** |
| Agent log: `cannot connect to [127.0.0.1:10051]` (Windows) | the proxy container isn't running | start Docker Desktop; `docker ps` |
| Host exists but **Latest data** is empty | passive template on an agent that can't be reached, or `ServerActive=` wrong | for agents behind NAT use the `…agent active` template |
| `zabbix_sender`: `processed: 0; failed: 1` | wrong host/key, item not trapper, type mismatch, IP not in Allowed hosts, or sent to the server for a proxy-monitored host | read the proxy's log; §8.2 and §8.5 |
| Proxy log: `connection from "172.17.0.1" rejected, allowed hosts: "127.0.0.1,::1"` | Zabbix 8's default `{$TRAPPER.ALLOWED_HOSTS}` vs the Docker proxy | host macro (§8.5 step 2) |
| `zabbix_sender.exe`: `…\.\zabbix_agent2.d\plugins.d: [2] No such file or directory` | relative `Include=` in the zip's config | make `Include=` absolute (§7.4 B) |
| `.ps1 cannot be loaded because running scripts is disabled` | Windows' execution policy | run it with `powershell -ExecutionPolicy Bypass -File …` (§8.5) |
| `zabbix_sender`: `connection refused` | wrong `-z`/`-p`, or that proxy isn't running | `-c` with the agent config avoids typos |

---

**Next:** [Lesson 22 — Jenkins CI/CD](../22-jenkins-cicd/): Jenkins on Linux and Windows, and pipelines that query servers, build and deploy the app to Kubernetes, and run scripts on both systems.
