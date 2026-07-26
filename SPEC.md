# docker-infra-template — Technical Specification

**Status:** draft
**Date:** 2026-07-26
**Companion document:** [PRD.md](PRD.md)

Paths written as `Hill90/...` refer to `~/source/repos/Personal/Hill90`, the
read-only source implementation. Paths without that prefix are proposed paths in
this repository.

---

## 1. Design decisions

Four decisions were settled before this document was written. They constrain
everything below.

### 1.1 TLS: hybrid, two provider tiers

HTTP-01 is the default for publicly-reachable hostnames. It needs no DNS
credentials, which matters enormously for a boilerplate's first run.

DNS-01 is required — not preferred, required — for hostnames that resolve to a
private address. An ACME server cannot reach a host on `100.64.0.0/10` to answer
an HTTP-01 challenge. This is exactly why `Hill90/services/dns-manager/` exists,
and it applies to anyone fronting admin UIs with a private network.

Provider support comes in two tiers:

- **Tier 1 (v1):** Traefik's native lego DNS-01 providers — Cloudflare, Route53,
  DigitalOcean, and roughly a hundred others — selected and credentialed
  entirely by environment variable. No code in this repository.
- **Tier 2 (shipped):** an optional `httpreq` sidecar for providers lego does
  not support, at `services/dns-httpreq/`. `httpreq` is itself a standard lego
  provider that POSTs challenge records to an arbitrary HTTP endpoint, so the
  sidecar drops in without forking Traefik. Hostinger is the motivating case
  and the first driver — and not an academic one: the deployment this template
  was extracted from runs on Hostinger, so without tier 2 the template cannot
  issue certificates on its own origin host.

  Enabled with `ACME_DNS_PROVIDER=httpreq` plus `DNS_HTTPREQ_DRIVER=<driver>`;
  `scripts/deploy.sh` then layers in `compose/overlays/dns-httpreq.edge.yml`.
  Adding a provider is one module under `services/dns-httpreq/drivers/`
  implementing two methods.

### 1.2 Private network overlay: optional, first-class when on

The base stack must be fully usable with no private network at all: public
hostnames, HTTP-01, done. A missing tailnet must never break it.

When the overlay is enabled it is a real profile, not a documentation note.
Admin surfaces — Traefik dashboard, Portainer, Grafana — bind to the private
address, are gated by an allowlist middleware, and are never published publicly.

The overlay is written against a **CIDR allowlist**, not against Tailscale
specifically. Tailscale is the documented and default implementation (and the
one Hill90 proves), but WireGuard, a corporate VPN, or a bastion subnet work the
same way by setting `ADMIN_ALLOWED_CIDRS`.

### 1.3 Secrets: SOPS + age baseline, OpenBao deferred

v1 is SOPS + age. No daemon, no unseal ceremony, no AppRoles, works offline.

OpenBao becomes an opt-in tier later. Hill90's implementation is being kept, so
there is working code to port: `Hill90/scripts/vault.sh` (881 lines),
`Hill90/platform/vault/`, `Hill90/deploy/compose/prod/docker-compose.vault.yml`,
and the design in `Hill90/docs/architecture/secrets-model.md`.

#### Two traps to carry over when this tier is built

Both were hit for real on the reference deployment in July 2026. Neither is
obvious from the documentation, and both are cheap to avoid if you know.

**1. Revoking the root token before the vault is configured is a one-way door.**

Revoking root once setup is complete is correct practice, and on HashiCorp
Vault it is recoverable — `vault operator generate-root` regenerates one from a
quorum of unseal keys. **On OpenBao 2.5.3 and later it is not.** The
unauthenticated root-generation endpoints are disabled by default
(`disable_unauthed_generate_root_endpoints` defaults to `true`), so
`bao operator generate-root` returns **403**. With no other sudo-capable token,
there is no supported route back to root and the vault can never be configured.

Verified against OpenBao 2.6.1 — 403 with a root token still valid, 403 after
revocation, and 403 with the flag set both inside the `listener` block and at
top level, while `/v1/sys/seal-status` returned 200 throughout, so the listener
itself was fine.

The failure is quiet and looks like success: the vault comes up, reports
healthy, unseals, and passes every health check — while being permanently
unconfigurable. No policies, no AppRoles, no KV, no sync token, ever. The
reference deployment sat in exactly that state, green, until someone tried to
mint a token.

**Correct ordering, and it must be enforced in code rather than documented:**

```
init  ->  unseal  ->  setup  ->  seed  ->  setup-sync-token  ->  revoke-root
                                                                 ^ last, and
                                                                   only last
```

Any automation that initializes a vault must default to *leaving the root token
in place*, at `0600` owned by the deploy user, and revoke it as a separate,
explicit step once the vault is configured. Defaulting to revoke-on-init is the
trap.

**2. The `file` storage backend is a dead end — do not ship it as the default.**

`Hill90/platform/vault/config.hcl` uses `storage "file"`. OpenBao logs on every
start:

```
[WARN] storage.file: the file physical backend is deprecated;
use bao operator migrate to move to a supported storage backend by v2.7.0
```

It is **removed in v2.7.0**. Worse, Hill90's compose pins
`ghcr.io/openbao/openbao:2` — a floating major tag — so the removal arrives on a
routine image pull rather than a deliberate upgrade, and the vault simply fails
to start.

This tier should use `raft` (integrated storage) from the outset, which is
single-node friendly and is the supported path, and should pin a minor tag
rather than a floating major one. Porting `config.hcl` verbatim would ship a
known expiry date.

### 1.4 Configuration: one file, parameterized everything, fail fast

A single `.env` — with a committed, fully commented `.env.example` — is the only
file a user edits. Compose files, Traefik dynamic configuration, and Prometheus
scrape configuration are parameterized and never hand-edited.

A preflight script validates before anything starts, failing with a message that
names the offending variable. Hill90 has precedent in
`Hill90/scripts/checks/check_secrets_schema.py`, which validates the mapping
between declared secrets and actual `${VAR}` references in compose files.

---

## 2. Repository layout

```
.
├── .env.example                     # the entire configuration surface
├── .sops.yaml.example
├── Makefile                         # convenience wrappers; scripts are canonical
├── README.md
├── CONTRIBUTING.md
├── PRD.md
├── SPEC.md
│
├── compose/
│   ├── docker-compose.edge.yml            # Traefik + Portainer
│   ├── docker-compose.observability.yml   # Prometheus, Loki, Tempo, Grafana, collectors
│   └── overlays/
│       ├── private-admin.yml              # binds admin routers to the private address
│       ├── dns-httpreq.edge.yml           # tier-2 DNS sidecar
│       └── vault.yml                      # deferred: OpenBao
│
├── config/
│   ├── edge/
│   │   └── dynamic/
│   │       ├── middlewares.yml.tmpl       # rendered; carries CIDRs and origins
│   │       └── .gitignore                 # rendered output and .htpasswd
│   └── observability/
│       ├── prometheus/{prometheus.yml.tmpl,alerts.yml}
│       ├── loki/loki.yml
│       ├── tempo/tempo.yml
│       ├── promtail/promtail.yml
│       └── grafana/provisioning/{datasources,dashboards}/
│
├── bootstrap/
│   └── ansible/
│       ├── inventory/{hosts.yml,group_vars/all.yml}
│       └── playbooks/
│           ├── bootstrap.yml
│           ├── 01-system-prep.yml
│           ├── 02-firewall.yml
│           ├── 03-private-network.yml     # Tailscale by default, skippable
│           ├── 04-ssh-lockdown.yml
│           ├── 05-docker.yml
│           ├── 06-sops.yml
│           ├── 07-age.yml
│           ├── 08-secrets.yml
│           └── 09-profile.yml
│
├── secrets/
│   ├── secrets.enc.env.example
│   └── keys/.gitkeep                      # private keys never committed
│
├── scripts/
│   ├── _common.sh
│   ├── preflight.sh
│   ├── render.sh
│   ├── deploy.sh
│   ├── secrets.sh
│   ├── backup.sh
│   ├── ops.sh
│   ├── validate.sh
│   └── checks/
│       ├── check_env_surface.py
│       ├── check_volume_names.py
│       └── check_destructive_commands.sh
│
├── docs/
│   ├── reference/{configuration,deployment,secrets,tls,private-network}.md
│   └── runbooks/{bootstrap,deployment,secrets-workflow,backup-restore,disaster-recovery,observability}.md
│
└── .github/workflows/ci.yml
```

### Provenance map

| This repository | Derived from |
|---|---|
| `compose/docker-compose.edge.yml` | `Hill90/deploy/compose/prod/docker-compose.infra.yml` |
| `compose/docker-compose.observability.yml` | `Hill90/deploy/compose/prod/docker-compose.observability.yml` |
| `compose/overlays/private-admin.yml` | new; extracted from the `tailscale-only@file` labels scattered through Hill90's compose files |
| `compose/overlays/vault.yml` | `Hill90/deploy/compose/prod/docker-compose.vault.yml` (deferred) |
| `config/edge/dynamic/middlewares.yml.tmpl` | `Hill90/platform/edge/dynamic/middlewares.yml` |
| `config/observability/**` | `Hill90/platform/observability/**` |
| `bootstrap/ansible/**` | `Hill90/infra/ansible/**` |
| `secrets/**` | `Hill90/infra/secrets/**` |
| `scripts/_common.sh` | `Hill90/scripts/_common.sh`, minus the vault helpers |
| `scripts/deploy.sh` | `Hill90/scripts/deploy.sh`, minus per-app service cases |
| `scripts/secrets.sh` | `Hill90/scripts/secrets.sh` |
| `scripts/backup.sh` | `Hill90/scripts/backup.sh` |
| `scripts/validate.sh` | `Hill90/scripts/validate.sh` |
| `scripts/checks/**` | `Hill90/scripts/checks/**` |
| `.github/workflows/ci.yml` | `Hill90/.github/workflows/ci.yml` |
| `docs/runbooks/**` | `Hill90/docs/runbooks/**` and `Hill90/docs/reference/**` |
| `Makefile` | `Hill90/Makefile` |

Dropped entirely: `Hill90/scripts/hostinger.sh` (provider provisioning and DNS
management), `Hill90/scripts/vault.sh` and `Hill90/platform/vault/` (deferred to
the OpenBao tier), `Hill90/scripts/provision-*-db.sh`, `Hill90/platform/auth/`,
`Hill90/platform/ai/`, `Hill90/platform/data/`, `Hill90/infra/dns/`,
`Hill90/services/`, and all `deploy-<app>` workflows.

---

## 3. Component inventory

### Core — always deployed

| Component | Image (as pinned in Hill90) | What it does | Source |
|---|---|---|---|
| Traefik | `traefik:v2.11` | Edge proxy; HTTP→HTTPS redirect, ACME, security-header middleware, Prometheus metrics on `:8082` | `docker-compose.infra.yml:45`, `platform/edge/traefik.yml` |
| Prometheus | `prom/prometheus:v3.3.1` | Metrics; 7d / 20GB retention, alert rules loaded | `docker-compose.observability.yml:27` |
| Loki | `grafana/loki:3.5.0` | Log aggregation | `docker-compose.observability.yml:51` |
| Tempo | `grafana/tempo:2.7.2` | Distributed tracing | `docker-compose.observability.yml:68` |
| Grafana | `grafana/grafana:11.6.0` | Dashboards; datasources and dashboards provisioned from disk | `docker-compose.observability.yml:86` |
| promtail | `grafana/promtail:3.5.0` | Ships container logs to Loki via Docker service discovery | `docker-compose.observability.yml:114` |
| node-exporter | `prom/node-exporter:v1.9.1` | Host metrics | `docker-compose.observability.yml:135` |
| cAdvisor | `gcr.io/cadvisor/cadvisor:v0.52.1` | Per-container metrics; requires `privileged: true` | `docker-compose.observability.yml:157` |

Image tags are carried over as the starting point because they are the versions
currently running in production on Hill90's VPS. Bumping them is a task for
implementation, not a decision for this document.

### Optional — enabled by flag or overlay

| Component | What it does | Source |
|---|---|---|
| Portainer (`portainer/portainer-ce:latest`) | Container management UI | `docker-compose.infra.yml:81` |
| Private-admin overlay | Binds admin routers to the private address and applies the allowlist middleware | new; from the `tailscale-only` middleware at `platform/edge/dynamic/middlewares.yml:35` |
| Tailscale bootstrap | Installs `tailscaled`, joins the tailnet, records the assigned IP | `infra/ansible/playbooks/03-tailscale.yml` |
| DNS-01 via native lego provider | Certificates for private hostnames | env-var configuration only; no Hill90 equivalent (Hill90 uses the sidecar) |
| `httpreq` DNS sidecar (`services/dns-httpreq/`) | DNS-01 for providers lego has no driver for; Hostinger driver included | generalized from `Hill90/services/dns-manager/app.py` |

### Deferred

| Component | Why deferred | Port from |
|---|---|---|
| OpenBao | Unseal, AppRoles, boot ordering, sync job — too much for a first run | `Hill90/scripts/vault.sh`, `Hill90/platform/vault/` |
| Deploy workflow | Needs a settled SSH/secrets story for the consumer's own repo | `Hill90/.github/workflows/reusable-deploy-service.yml` |

### Grafana dashboards

`Hill90/platform/observability/grafana/provisioning/dashboards/` contains seven
dashboards. Four are generic and carry over: `cadvisor.json`,
`node-exporter.json`, `traefik.json`, `loki-logs.json`. Three are
application-specific and are dropped: `keycloak.json`, `minio.json`,
`postgres.json`.

### Prometheus alert rules

`Hill90/platform/observability/prometheus/alerts.yml` has five rule groups.
Four are generic and carry over — `service-health` (`ServiceDown`),
`resource-usage` (`HighMemoryUsage`, `DiskSpaceRunningLow`), `loki`
(`LokiIngestionErrors`) and `tempo` (`TempoIngestionErrors`). The `postgres`
group (lines 36-46, sole rule `PostgresConnectionsHigh`) is dropped. Rules are
shipped but not routed anywhere; see the deferred alerting item in PRD.md.

---

## 4. Configuration surface

The full set of variables a user may set. Everything else is derived.

### Required

| Variable | Purpose | Example |
|---|---|---|
| `PROJECT_NAME` | Prefix for compose project, networks, and volumes. Replaces the literal `hill90` throughout. | `homelab` |
| `BASE_DOMAIN` | Root domain for all router rules | `example.com` |
| `ACME_EMAIL` | Let's Encrypt registration and expiry notices | `admin@example.com` |
| `TRAEFIK_ADMIN_PASSWORD_HASH` | bcrypt hash for the Traefik dashboard; generate with `htpasswd -nbB admin <pw> \| cut -d: -f2` | `$2y$05$...` |
| `GRAFANA_ADMIN_PASSWORD` | Grafana admin password | — |
| `DATA_ROOT` | Host path for backups and runtime state | `/opt/homelab` |

### TLS

| Variable | Purpose | Default |
|---|---|---|
| `ACME_CA_SERVER` | Let's Encrypt directory URL. **Defaults to staging** so a misconfigured first run cannot burn the production rate limit (50/week). | staging directory |
| `ACME_DNS_PROVIDER` | lego provider code for DNS-01, e.g. `cloudflare`. Empty disables DNS-01 entirely. | empty |
| `ACME_DNS_RESOLVERS` | Resolvers used to verify propagation | `1.1.1.1:53,8.8.8.8:53` |
| Provider credentials | Whatever the chosen lego provider requires, e.g. `CF_DNS_API_TOKEN`. Passed through to Traefik; lives in the encrypted secrets file, not `.env`. | — |

### Private admin network

| Variable | Purpose | Default |
|---|---|---|
| `PRIVATE_ADMIN_ENABLED` | Enables the overlay | `false` |
| `ADMIN_ALLOWED_CIDRS` | Comma-separated allowlist for admin routes | `100.64.0.0/10` (Tailscale CGNAT) |
| `TAILSCALE_ENABLED` | Whether the Ansible bootstrap installs and joins Tailscale | `false` |
| `TAILSCALE_HOSTNAME` | Node name in the tailnet | `${PROJECT_NAME}-vps` |
| `TAILSCALE_TAGS` | ACL tags applied on join | `tag:vps` |
| `TAILSCALE_AUTH_KEY` | Join key. Encrypted secret, never in `.env`. | — |

### Hostnames

Each admin service takes a subdomain label, defaulted so an untouched `.env`
works:

| Variable | Default | Resulting hostname |
|---|---|---|
| `TRAEFIK_HOST` | `traefik` | `traefik.${BASE_DOMAIN}` |
| `PORTAINER_HOST` | `portainer` | `portainer.${BASE_DOMAIN}` |
| `GRAFANA_HOST` | `grafana` | `grafana.${BASE_DOMAIN}` |

### Component toggles and sizing

| Variable | Purpose | Default |
|---|---|---|
| `OBSERVABILITY_ENABLED` | Deploy the observability stack | `true` |
| `PORTAINER_ENABLED` | Deploy Portainer | `true` |
| `PROMETHEUS_RETENTION_TIME` | TSDB time retention | `7d` |
| `PROMETHEUS_RETENTION_SIZE` | TSDB size cap | `20GB` |
| `BACKUP_RETENTION_DAYS` | Backup prune threshold | `7` |

### Bootstrap

| Variable | Purpose | Default |
|---|---|---|
| `DEPLOY_USER` | Non-root user that owns the deployment | `deploy` |
| `SSH_PORT` | SSH port to harden and allow | `22` |
| `PUBLIC_ALLOWED_PORTS` | Firewall openings | `80/tcp,443/tcp` |

### Naming derivation

All identifiers derive from `PROJECT_NAME`, replacing Hill90's hardcoded names:

| Resource | Hill90 | Template |
|---|---|---|
| Edge network | `hill90_edge` | `${PROJECT_NAME}_edge` |
| Internal network | `hill90_internal` | `${PROJECT_NAME}_internal` |
| Compose project | `hill90-prod-edge` | `${PROJECT_NAME}-edge` |
| Traefik cert volume | `prod_traefik-certs` | `${PROJECT_NAME}_traefik-certs` |
| Data volumes | `prometheus-data`, `grafana-data`, … | `${PROJECT_NAME}_prometheus-data`, … |

Hill90's volume names are inconsistent — `docker-compose.infra.yml:19-23` uses a
`prod_` prefix while `docker-compose.observability.yml:14-24` uses none. The
template uses one scheme everywhere, enforced by
`scripts/checks/check_volume_names.py` (ported from
`Hill90/scripts/checks/check_volume_names.py`).

---

## 5. Templating mechanism

Most parameterization is native Docker Compose `${VAR}` substitution, which
needs no build step and is verifiable with `docker compose config`. Three places
need more than that.

### 5.1 Traefik static configuration

`Hill90/platform/edge/traefik.yml` is a static config file, and Traefik does not
perform environment substitution inside it. So Hill90 hardcodes values there:
`network: hill90_edge` (line 53) and `email: admin@hill90.com` (lines 64, 73).
Anyone reusing that file must edit it — exactly what goal 2 forbids.

**Resolution:** the template does not ship a static `traefik.yml`. Traefik
accepts its entire static configuration as CLI flags and `TRAEFIK_*` environment
variables, so it is expressed in the compose service's `command:` block, where
`${VAR}` substitution works natively. Hill90 already does this partially — see
the `caserver` overrides at `docker-compose.infra.yml:54-57`.

### 5.2 Traefik dynamic configuration

`config/edge/dynamic/middlewares.yml.tmpl` carries values that must vary:
`ADMIN_ALLOWED_CIDRS` in the allowlist middleware, and `BASE_DOMAIN` in the CORS
origin list (Hill90 hardcodes three `hill90.com` origins at
`platform/edge/dynamic/middlewares.yml:62-65`). It is rendered by
`scripts/render.sh` with `envsubst` into a gitignored output directory that
Traefik watches.

The `.htpasswd` for the dashboard is written at deploy time from
`TRAEFIK_ADMIN_PASSWORD_HASH`, as in `Hill90/scripts/deploy.sh:160-162`. It is
gitignored, matching `Hill90/.gitignore`.

### 5.3 Prometheus scrape configuration

`Hill90/platform/observability/prometheus/prometheus.yml` lists ten static
targets, four of which are application services (`keycloak`,
`postgres-exporter`, `minio`, and app jobs). The template ships a template with
only infrastructure targets — prometheus, traefik, node-exporter, cadvisor,
grafana, loki, tempo — plus a documented include path for user-added scrape
configs.

### 5.4 Middleware naming note

Hill90's allowlist middleware uses `ipWhiteList`, which is Traefik v2 syntax; v3
renames it to `ipAllowList`. The comment at
`platform/edge/dynamic/middlewares.yml:34` already flags this. Since the
template pins v2.11, it keeps v2 syntax and carries the note forward.

---

## 6. Bootstrap flow

Bare host to running stack. Steps 1–2 are the user's; 3–5 are scripted.

**Prerequisites:** a fresh Linux host (AlmaLinux 10 / Rocky 10 is what Hill90
proves; Debian-family support requires adapting the `dnf` and `firewalld` tasks)
with root SSH access, and DNS A records pointing at it.

1. **Clone and configure.** Copy `.env.example` to `.env`, fill the required
   values. Run `bash scripts/preflight.sh` — it validates before anything runs.

2. **Initialize secrets.** `bash scripts/secrets.sh init` generates an age
   keypair into `secrets/keys/`, writes `.sops.yaml` with the public key, and
   prints next steps. Ported from `Hill90/scripts/secrets.sh:37-106`. Fill
   `secrets/secrets.enc.env` from the example and encrypt it.

3. **Bootstrap the host.** `ansible-playbook -i inventory/hosts.yml
   playbooks/bootstrap.yml`, adapted from
   `Hill90/infra/ansible/playbooks/bootstrap.yml`:

   | Play | Does | Source |
   |---|---|---|
   | 01 system-prep | Core packages, deploy user with sudo, directory tree, backup cron | `01-system-prep.yml` |
   | 02 firewall | firewalld; opens `PUBLIC_ALLOWED_PORTS` | `02-firewall.yml` |
   | 03 private-network | Installs Tailscale, joins with the auth key, records the assigned IP. Skipped when `TAILSCALE_ENABLED=false`. | `03-tailscale.yml` |
   | 04 ssh-lockdown | Restricts SSH to `ADMIN_ALLOWED_CIDRS`, hardens `sshd_config`, installs fail2ban. Skipped when no private network — otherwise it locks you out. | `04-ssh-lockdown.yml` |
   | 05 docker | Docker CE, compose plugin, deploy user in the `docker` group | `05-docker.yml` |
   | 06 sops / 07 age | Installs SOPS and age binaries | `06-sops.yml`, `07-age.yml` |
   | 08 secrets | Transfers the age private key to `${DATA_ROOT}/secrets/keys/`, mode 0600 | `08-secrets.yml` |
   | 09 profile | Exports `SOPS_AGE_KEY_FILE` in the deploy user's `.bashrc` | `12-deploy-profile.yml` |

   Changes from Hill90: `app_directory: /opt/hill90` becomes `${DATA_ROOT}`; the
   hardcoded `git clone` of `github.com/jonhill90/Hill90.git`
   (`01-system-prep.yml:65-70`) becomes a configurable repository URL, or is
   dropped in favour of the user deploying their own checkout; the
   `agentbox-configs` directory (`01-system-prep.yml:62`) and the vault-unseal
   systemd unit are removed.

4. **Deploy.** On the host: `bash scripts/deploy.sh edge` then
   `bash scripts/deploy.sh observability`. Each renders templated config, wraps
   compose in `sops exec-env` so plaintext never touches disk, takes a
   pre-deploy backup of stateful volumes, and runs a readiness check. Structure
   ported from `Hill90/scripts/deploy.sh`, with the per-application service cases
   removed.

   Two structural changes from Hill90, both from §11.3. First, `deploy.sh`
   creates the shared networks before any stack; every stack declares those
   networks `external`, so stacks can be brought up, taken down, or omitted in
   any order. Second, the valid stack list is derived by globbing
   `compose/docker-compose.*.yml` rather than enumerated in a `case` arm, so
   adding a stack means adding a file.

5. **Verify.** `bash scripts/ops.sh health`.

**Deployment rule, carried over from `Hill90/CONTRIBUTING.md:52-54`:** deploys
run on the host over SSH, never from a workstation. `bash scripts/deploy.sh` is
canonical; `make` targets are local convenience wrappers.

---

## 7. Secrets model

SOPS + age, encrypting a single `secrets/secrets.enc.env`.

**Key handling.** `secrets.sh init` generates the keypair. The public key goes
into `.sops.yaml` and is committed. The private key stays in `secrets/keys/` and
is gitignored — Hill90's `.gitignore` already excludes
`infra/secrets/keys/*.key`, and `git ls-files` confirms only `.pub` files are
tracked. On the host the private key lands at
`${DATA_ROOT}/secrets/keys/keys.txt`, mode 0600, owned by the deploy user.

**Operations**, ported from `Hill90/scripts/secrets.sh`:

| Operation | Command |
|---|---|
| Initialize keys | `secrets.sh init` |
| View all / one | `secrets.sh view [key]` |
| Get raw value | `secrets.sh get <key>` |
| Update atomically | `secrets.sh update <key> <value>` |
| Edit interactively | `sops secrets/secrets.enc.env` |

`update` backs up before writing and restores on failure, keeping the last five
backups (`Hill90/scripts/secrets.sh:184-210`).

**Deploy-time injection.** `sops exec-env` wraps the compose invocation, so
decrypted values exist only as environment variables in the child process. No
temp files. Hill90 uses this at `scripts/deploy.sh:158,497,510`.

**What belongs where.** `.env` holds non-sensitive configuration and is
gitignored but not encrypted. `secrets.enc.env` holds anything sensitive:
`TRAEFIK_ADMIN_PASSWORD_HASH`, `GRAFANA_ADMIN_PASSWORD`, `TAILSCALE_AUTH_KEY`,
DNS provider credentials. `.env.example` and `secrets.enc.env.example` are both
committed and both document every key.

**Rotation.** Documented in `docs/runbooks/secrets-workflow.md`, ported from
`Hill90/docs/runbooks/secrets-workflow.md` and
`Hill90/docs/reference/secrets.md`.

---

## 8. Testing strategy

### Local — Docker Desktop

Covers the compose stacks, Traefik routing, and observability.

**Implemented as `scripts/verify-functional.sh`** — one command, ~6 minutes,
deploys a disposable stack, asserts, and tears itself down. Run it for anything
touching compose, routing, secrets or the config surface.

Two implementation notes that matter for anyone extending it:

- Hostnames use **`localtest.me`**, a public zone where every name resolves to
  `127.0.0.1`. That gives genuine `Host`-header routing with no `/etc/hosts`
  edit and no root.
- Assertions **poll rather than sleep**. Traefik does not serve a router until
  its ACME attempt for that hostname resolves, so a freshly deployed hostname
  returns 404 for a while before it starts working. Fixed sleeps produced
  failures that looked like routing bugs and were not.

Certificates are never real here: nothing can validate `127.0.0.1`, so Traefik
serves its default self-signed certificate and `curl -k` is used throughout.
`ACME_EMAIL` must still use a domain Let's Encrypt accepts — it rejects
`example.com` outright, and a rejected registration takes down every router that
references a resolver, which presents as a blanket 404 rather than anything
mentioning certificates.

| Test | Method | Passes when |
|---|---|---|
| Compose validity | `docker compose config` for every stack and overlay combination | exit 0, no unresolved variables |
| Preflight | Run with a deliberately incomplete `.env` | fails, names the missing variable |
| Rename | Set a different `PROJECT_NAME`, redeploy | new networks and volumes, no old names remain |
| Edge routing | `curl -H 'Host: grafana.<domain>' localhost` | reaches Grafana |
| Admin allowlist | Same request from outside `ADMIN_ALLOWED_CIDRS` | 403 |
| Scraping | Prometheus `/api/v1/targets` | every target `up` |
| Logs | Loki query by container label | entries present |
| Dashboards | All four registered; sample each one's metric names against its own backend | live series exist for the panels to draw |
| Backup | `backup.sh backup`, destroy the whole volume, `backup.sh restore` | sentinel recovered and the stack serves from the restored volume |
| Shell lint | `shellcheck --severity=error scripts/*.sh` | clean |

Two of these are weaker than they look, and the script says so rather than
overstating:

- **Dashboards.** "Renders with data" is asserted as *all four dashboards are
  registered, and the metrics their panels query have live series in the
  backend those panels use*. Pixel-level rendering is not checked; that needs a
  browser. Most real dashboards template their queries (`$job`, `$instance`),
  so sampling literal expressions only ever covered one of the four — metric
  names are extracted instead. The Loki dashboard is checked against Loki, not
  Prometheus.
- **Admin allowlist.** Verified in both directions. Denial alone would also
  pass if the middleware rejected everything unconditionally, so the script
  reads the client address Traefik actually observed, allows that `/32`,
  redeploys, and confirms the same request now succeeds.

### VPS — required for what local cannot cover

Real DNS, real Let's Encrypt, the provisioning path, and private-network
reachability. **None of the following can be established on Docker Desktop**,
and `verify-functional.sh` does not claim them:

- **Certificate issuance.** Local runs get Traefik's self-signed certificate.
  Nothing can answer an HTTP-01 challenge for `127.0.0.1`, and DNS-01 needs a
  real zone and provider credentials. That the ACME *configuration* is accepted
  is observable locally; that a certificate is *issued* is not.
- **The Ansible bootstrap.** It targets RHEL-family hosts and mutates system
  state — packages, firewalld, sshd, users. Only its syntax is checked locally.
- **SSH lockdown and private-network isolation.** Both are firewalld and
  routing behaviour on a real host. The allowlist test proves the Traefik
  middleware denies and permits correctly; it does not prove the host is
  unreachable from the public internet.
- **Cron-driven backups.** The backup and restore *logic* is exercised locally;
  the installed crontab firing on schedule is not.

| Test | Passes when |
|---|---|
| Bootstrap idempotency | Second run reports zero changed tasks |
| HTTP-01 | Public hostname serves a valid Let's Encrypt certificate |
| DNS-01 | Admin hostname serves a valid certificate despite resolving to a private address |
| Private isolation | Admin hostname unreachable from a public network, reachable over the private one |
| SSH lockdown | Public SSH refused; private-network SSH works |
| Redeploy safety | Data in named volumes survives a redeploy |
| Backup on host | Cron-driven backup produces a restorable archive |

**Hard rule.** Jon's Hill90 VPS is the only test target and it is his live
homelab. No deploy, rebuild, or otherwise host-mutating command runs without
asking him first, in the same turn. Read-only inspection over SSH is fine.

Suggested sequencing to limit blast radius: local first; then a VPS run against
Let's Encrypt **staging**; only then production, once staging issues cleanly.

### CI

Ported from `Hill90/.github/workflows/ci.yml`, keeping the
infrastructure-relevant jobs and dropping the application ones: markdown link
check, compose validation, `validate.sh`, shellcheck, deploy safety invariants
(no `--remove-orphans`, every `docker compose` call carries `-p`), volume naming,
and destructive-command detection. `check_secrets_schema.py` is replaced by
`check_env_surface.py`, which enforces that every `${VAR}` referenced in a
compose file appears in `.env.example` or `secrets.enc.env.example`, and vice
versa.

---

## 9. Findings from the source tree

Problems found in Hill90 that the template should fix rather than inherit.

**Two divergent Traefik configurations.** `Hill90/platform/edge/traefik.yml`
defines resolvers `letsencrypt` and `letsencrypt-dns` and is mounted by the
compose stack. `Hill90/infra/ansible/playbooks/09-traefik.yml:68-238` embeds a
*second*, different inline copy — a static config written at line 75, a resolver
named `letsencrypt-http` at line 118, a middleware set at line 145, and its own
compose file at line 174 declaring volume
`traefik-certs` instead of the compose stack's `prod_traefik-certs`. The two
have drifted. Playbooks 09 and 10 are not run
during bootstrap (`bootstrap.yml:49-51` says so explicitly), so the compose copy
is the live one and the Ansible copy is dead weight. The template must have one
source of truth: Ansible prepares the host, compose owns the services.

**`services/dns-manager` is infrastructure, not application.** It sits under
`services/` alongside the app tree, but it is live on the VPS right now doing
real DNS-01 work. The parallel `refactor/strip-app` lane should not delete it
along with the application stack. **This is the one boundary item worth relaying
between lanes.**

**A documentation inaccuracy not to copy.**
`Hill90/docs/reference/secrets.md:7` describes the age private key as "tracked
in repo". It is not: `.gitignore` excludes `infra/secrets/keys/*.key`, and
`git ls-files infra/secrets/` returns only `.sops.yaml`, `.gitkeep`, the two
`.pub` files, `prod.enc.env`, and the example. The key is present in the working
tree, not in git. The template's docs must state this precisely.

**Untracked cruft in the working tree.** `Hill90/infra/secrets/` contains five
`prod.enc.env.backup.<timestamp>` files, a `prod.env.tmp`, and a
`prod.tmp.enc.env`. All are gitignored, but `secrets.sh update` creating backups
next to the file it protects is a pattern worth reconsidering — a dedicated,
pruned backup directory is cleaner.

**Health checks are not generalizable as written.**
`Hill90/scripts/ops.sh:33-36` hardcodes `api.hill90.com` and `ai.hill90.com`.
The template's `ops.sh health` can only check what it ships — container health
status, Traefik's own API, Prometheus targets — plus an optional user-supplied
endpoint list. See open questions.

---

## 10. Open questions

1. **Does Portainer stay core or become optional?** It is a second Docker-socket
   consumer alongside Traefik, and its value depends entirely on whether the
   user wants a GUI. Currently specified as optional-but-default-on; worth
   confirming.

2. **Should the template ship a deploy workflow, or only CI?**
   `Hill90/.github/workflows/reusable-deploy-service.yml` is a good pattern —
   Tailscale OAuth, SSH, SOPS key from Actions secrets — but it assumes the user
   has configured six repository secrets. Shipping it broken-by-default may be
   worse than omitting it.

3. **Retention and memory defaults for a small VPS.** Hill90 uses 7d/20GB for
   Prometheus and `mem_limit` values totalling roughly 4GB across the
   observability stack. Whether those are right for the template's assumed host
   size is unverified.

4. **How generic can `ops.sh health` be?** See findings above. Options: check
   only what ships; accept a `HEALTH_ENDPOINTS` list in `.env`; or drop the
   command and rely on Prometheus alerting.

5. **Debian-family support.** Hill90's Ansible uses `dnf` and `firewalld`
   throughout. Supporting Debian/Ubuntu means `apt` and `ufw` paths. In scope
   for v1, or RHEL-family only with a documented limitation?

6. **`.env` versus `secrets.enc.env` boundary for DNS credentials.** A
   Cloudflare API token is a secret, but Traefik needs it as an environment
   variable at container start. Specified here as an encrypted secret injected
   via `sops exec-env`; confirm that survives contact with the actual lego
   provider configuration.

7. **Does the Ansible bootstrap clone a repository at all?** Hill90 clones itself
   to `/opt/hill90/app` so deploys can `git reset --hard origin/main`. For a
   template the user's repository is theirs, so this is either a configurable
   URL or dropped in favour of the user placing their own checkout. Unresolved.

8. ~~**From the parallel lane:** the app-versus-infra boundary inventory.~~
   **Closed 2026-07-26.** See §11.

---

## 11. Reconciliation with the strip-app lane

The `refactor/strip-app` lane delivered its inventory at
`Hill90/.worktrees/refactor/strip-app/SPEC.md`. Its §7 was written for this
lane. This section closes open question 8.

### 11.1 Confirmed independently

- **`services/dns-manager` is infrastructure.** Their §1.1 marks it **KEEP** with
  evidence (`docker-compose.infra.yml:27`, `platform/edge/traefik.yml:75`) and
  their §0 lists the correction explicitly: `services/` must not be deleted
  wholesale. My finding in §9 and theirs were reached separately and agree.
- **The observability split.** Their §2.3 lists the same three Prometheus jobs to
  drop (`keycloak`, `postgres-exporter`, `minio`) and the same three Grafana
  dashboards (`keycloak.json`, `postgres.json`, `minio.json`), keeping the same
  four. §3 and §5.3 of this document need no change.

### 11.2 New facts adopted

- **`alerts.yml` is mostly generic.** Verified directly: the file has five rule
  groups, of which only `postgres` (lines 36-46, one rule
  `PostgresConnectionsHigh`) is application-coupled. The template ships
  `ServiceDown`, `HighMemoryUsage`, `DiskSpaceRunningLow`,
  `LokiIngestionErrors`, `TempoIngestionErrors` and drops the `postgres` group.
- **`postgres-exporter` is not part of the observability stack** — it is defined
  in `docker-compose.db.yml:35`. It was never a candidate to carry over.
- **Nothing but the ten infra containers has been running.** Their §0 confirms
  the same live state the delegated answers reported. The template is being
  extracted from the part that is actually in production, not from a paper design.

### 11.3 Anti-patterns — three change this specification

Their §7 lists five anti-patterns learned in Hill90. Three land on decisions made
above and are corrected here.

**a. Network ownership must not sit in a service stack.** They flag "a single
compose file owning networks that other stacks declare external
(`docker-compose.api.yml:16-23`) — it makes stack removal order-dependent."
§2 of this document has exactly that shape: `docker-compose.edge.yml` creating
`${PROJECT_NAME}_edge` while the observability stack declares it `external`.
Hill90 already shows the symptom — `scripts/deploy.sh:196-205` has to
imperatively `docker network create` the internal networks after the edge deploy,
because no stack owns them cleanly.

**Correction:** networks are created once, by `scripts/deploy.sh` before any
stack comes up, and **every** stack declares them `external`. No stack owns another stack's
prerequisite. This makes stack order and stack removal independent.

**b. Stack lists must be derived, not hardcoded.** They flag hardcoded service
lists in shared helpers (`_common.sh:152-166`, `validate.sh:262-267`) and a
dispatcher arm enumerating every stack name (`deploy.sh:655`, eleven of them —
their SPEC says twelve).

**Correction:** `scripts/deploy.sh` derives the valid stack list by globbing
`compose/docker-compose.*.yml` rather than enumerating a `case` arm. Adding a
stack becomes adding a file. This also resolves part of open question 4 — a
derived list is what makes `ops.sh health` generalizable at all.

**c. CI must not assert workflow contents.** They flag tests asserting the exact
contents of a CI workflow (`test_deploy_scope.py:188-215`) — every legitimate
change breaks them. §8 of this document adds no such test, and should not.

The remaining two anti-patterns do not apply: the template has no file that is
both a CI input and a runtime bind mount (`check_env_surface.py` reads
`.env.example`, which is never mounted), and the twelve-name dispatcher is
covered by (b).

### 11.4 Two places where this lane diverges from their §7

Their §7 describes what Hill90 contains that is reusable. It is not a directive,
and two of its recommendations are deliberately not followed.

- **Provisioning scripts are not carried over.** Their §7 lists `scripts/vps.sh`
  and `scripts/hostinger.sh` under "Provisioning". Both are Hostinger-API
  specific — `vps.sh:112` calls `hostinger.sh vps recreate` with a
  Hostinger template ID. Creating the server is a PRD non-goal; the template
  starts at "you have SSH to a fresh host". The generic half of `vps.sh` is its
  Ansible wrapper, which survives as `scripts/deploy.sh` plus the bootstrap
  runbook.
- **OpenBao is deferred, not baseline.** Their §7 describes the secrets model as
  "SOPS/age at rest, OpenBao at runtime". This lane ships SOPS+age only in v1
  (§1.3), a decision delegated on 2026-07-26. Their own §6.1 supports the
  deferral from the other direction: OpenBao is kept in Hill90 but **no
  `openbao` container is running**, so deploys already take the SOPS fallback at
  `_common.sh:102-106`, and `hill90-vault-unseal.service` targets a container
  that does not exist. A boilerplate should not ship as its default a path that
  the reference implementation is not currently exercising.

### 11.5 Endorsement adopted

Their §7 calls the secrets schema-validation pattern —
`platform/vault/secrets-schema.yaml` cross-checked against SOPS keys and compose
`${VAR}` references by `scripts/checks/check_secrets_schema.py` — "the most
transferable idea in the repository". This document already carries it forward as
`check_env_surface.py` (§8). Given that endorsement it is promoted from a CI
nicety to a v1 requirement: the check runs in CI *and* is what
`scripts/preflight.sh` calls, so the same rule governs both.

One caveat inherited from their anti-pattern list: Hill90's schema file is
simultaneously a CI input and a runtime bind mount. The template's equivalent
must be CI-and-preflight input only, never mounted into a container.

---

## 12. Comparison with the reference implementation's local-dev work

After this template was extracted, the reference deployment independently built
a local-development mode (its JON-41/42/43, identifiers from the upstream
project's retired Linear workspace). The two solve overlapping problems
and the influence ran both ways — it adopted this repository's
`check_env_surface.py` wholesale. What follows is what was taken back, and what
was deliberately not.

### Adopted: teardown that never deletes data

It ships `local.sh down` (containers and networks, volumes kept) and
`local.sh reset` (down, then delete volumes, after a prompt). This template had
**no teardown at all** — the only documented way to stop a stack was raw
`docker compose down`, which takes `-v` and will happily delete a Grafana
database or a Let's Encrypt account key if someone reaches for it.

Now `ops.sh down` / `ops.sh reset`, with the same split:

- `down` never touches volumes. That is the entire point, so it is stated in
  the help text, the command output, and a comment on the function.
- `reset` requires typing the project name, and points at `backup.sh` first.
- Networks are removed only on a full `down`, and only when nothing is
  attached — otherwise it warns and leaves them. Dropping a network while
  another stack is on it would strand that stack, and Docker's own "network in
  use" error is easy to swallow and mistake for success.

### Adopted: parameterized host ports

Its compose exposes `${HTTP_PORT:-80}` / `${HTTPS_PORT:-443}`. This template
hardcoded `80:443`, which is the direct cause of a failure already documented
in `docs/reference/configuration.md`: renaming `PROJECT_NAME` produces a
*parallel* deployment, and the new Traefik cannot start because the old one
holds the ports. Docker reports that as a port allocation failure, which does
not obviously point at the other deployment.

### Not adopted: "current prod value as the default"

Its pattern is `${NETWORK_PREFIX:-hill90}`, `${VOLUME_PREFIX:-prod}` — every
production value present as a default so one set of compose files serves both
production and local dev.

That is right for a live repository, where the default must preserve existing
behaviour or a deploy silently renames live resources. It is wrong here, for
two reasons:

1. **There is no production value to default to.** A template has no incumbent
   deployment; `hill90` is precisely the string this repository exists to
   remove.
2. **Defaulting the identity values would defeat preflight.** `PROJECT_NAME`,
   `BASE_DOMAIN`, `ACME_EMAIL` and `DATA_ROOT` are deliberately *required*, and
   `preflight.sh` rejects the placeholders, so an unconfigured stack cannot
   reach a deploy. Giving them defaults would let someone deploy a stack named
   after the template.

The template's equivalent is one level up: everything derives from
`PROJECT_NAME`, so a single variable renames networks, volumes and containers
together, and there is no separate prefix to keep consistent. Defaults are used
where a sensible generic one exists — image tags, retention, memory limits,
ports — and withheld where the correct value is unknowable.

### Found while doing this: Traefik reads the whole Docker socket

Running the verification suite alongside another stack on the same machine made
every HTTPS route return 404, while HTTP→HTTPS redirects still worked. The
cause was only visible in Traefik's own log:

```
error | Router defined multiple times with different configurations
        in [traefik-...] | traefik
```

Traefik's Docker provider reads **every** container on the host, not just the
compose project it was started by. Another stack using the same router names —
`traefik`, `portainer`, `grafana`, which are the obvious names — makes Traefik
discard *both* definitions, and the affected hostnames 404 with nothing in the
response explaining why. `providers.docker.network` does not help: it scopes
which network is used to *reach* a container, not whose labels are read.

Fixed with a provider constraint. Every routed service carries
`infra-template.project: ${PROJECT_NAME}`, and Traefik is started with:

```
TRAEFIK_PROVIDERS_DOCKER_CONSTRAINTS: Label(`infra-template.project`,`${PROJECT_NAME}`)
```

so it ignores anything that is not this deployment's. Two copies of this
template, or this template beside something unrelated, now coexist.

**The obvious alternative does not work.** Namespacing the router names —
`traefik.http.routers.${PROJECT_NAME}-grafana.rule` — fails, because Compose
substitutes variables in label *values* but **not in label keys**. The router
name stays the literal `${PROJECT_NAME}-grafana` while the router's `service`
value substitutes normally, so the reference points at a service that does not
exist and the route 404s. Verified: the dashboard came back as `401` (its
service is the internal API, so it survived) while Portainer stayed `404`.

`scripts/verify-functional.sh` also now binds `18080`/`18443` rather than
`80`/`443`, so it cannot contend with anything else on the machine.

### Not adopted: a separate local-mode entry point

It has `local.sh` alongside `deploy.sh`, and `.env.local` alongside `.env`,
because it must not disturb a live production deployment.

This template has one path. `.env` is the only configuration file, and
`scripts/verify-functional.sh` exercises the real `deploy.sh` against a
disposable project rather than a parallel local mode. Adding a second entry
point would mean two code paths to keep in step, and the one that is not
deployed daily is the one that rots.
