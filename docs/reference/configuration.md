# Configuration reference

`.env` is the only file you edit. Everything below lives there, except secrets,
which live encrypted in `secrets/secrets.enc.env` — see
[secrets.md](secrets.md).

Validate any change with `bash scripts/preflight.sh` before deploying.

---

## Required

Preflight fails if any of these is unset or still at its example value.

| Variable | Purpose | Example |
|---|---|---|
| `PROJECT_NAME` | Prefix for the compose project, networks, volumes and container names. Lowercase letters, digits, hyphens and underscores. | `homelab` |
| `BASE_DOMAIN` | Root domain. Every hostname is derived from it. | `example.com` |
| `ACME_EMAIL` | Let's Encrypt account address; receives expiry warnings. | `admin@example.com` |
| `DATA_ROOT` | Absolute host path for backups and state. Created by the bootstrap. | `/opt/homelab` |

### Changing `PROJECT_NAME` after deployment

It renames every network, volume and container. Docker does not rename
resources, so you get a **parallel set** and the old ones keep your data.

The new Traefik will also fail to start while the old one is running, because
both bind ports 80 and 443. Remove the old edge stack first:

```bash
docker compose -p <old-name>-edge -f compose/docker-compose.edge.yml down
```

To migrate deliberately:

```bash
bash scripts/backup.sh backup all      # under the old name
$EDITOR .env                           # change PROJECT_NAME
bash scripts/deploy.sh all
bash scripts/backup.sh restore <new-volume> <archive-from-old>
```

Then remove the old volumes once you have verified the new stack.

---

## TLS

| Variable | Purpose | Default |
|---|---|---|
| `ACME_CA_SERVER` | Certificate authority directory URL. **Defaults to staging** so a bad first run cannot burn the production rate limit of 50 certificates per domain per week. | staging |
| `ACME_DNS_PROVIDER` | A [lego provider code](https://go-acme.github.io/lego/dns/) for DNS-01. Empty disables DNS-01. | empty |
| `ACME_DNS_RESOLVERS` | Resolvers used to confirm propagation. | `1.1.1.1:53,8.8.8.8:53` |
| `ACME_DNS_DELAY` | Seconds before the first propagation check. Raise for slow providers. | `30` |

Provider credentials are secrets, not configuration. See [tls.md](tls.md).

---

## Private admin network

| Variable | Purpose | Default |
|---|---|---|
| `PRIVATE_ADMIN_ENABLED` | Apply the source-IP allowlist to admin routes. | `false` |
| `ADMIN_ALLOWED_CIDRS` | Comma-separated CIDRs allowed to reach admin routes, and SSH after lockdown. | `100.64.0.0/10` |
| `TAILSCALE_ENABLED` | Whether the bootstrap installs Tailscale and joins the tailnet. | `false` |
| `TAILSCALE_HOSTNAME` | Node name in the tailnet. Empty means `${PROJECT_NAME}-vps`. | derived |
| `TAILSCALE_TAGS` | ACL tags applied on join. | `tag:vps` |

See [private-network.md](private-network.md).

---

## Hostnames

Subdomain labels only — `BASE_DOMAIN` is appended.

| Variable | Default | Resulting hostname |
|---|---|---|
| `TRAEFIK_HOST` | `traefik` | `traefik.${BASE_DOMAIN}` |
| `PORTAINER_HOST` | `portainer` | `portainer.${BASE_DOMAIN}` |
| `GRAFANA_HOST` | `grafana` | `grafana.${BASE_DOMAIN}` |

---

## Components

| Variable | Purpose | Default |
|---|---|---|
| `OBSERVABILITY_ENABLED` | Deploy the observability stack with `deploy.sh all`. | `true` |
| `PORTAINER_ENABLED` | Deploy Portainer. It is a second consumer of the Docker socket, which is why it can be turned off. | `true` |

---

## Sizing and retention

The defaults are what the reference deployment runs in production on a
**4 vCPU / 15 GB VPS**. They are a proven starting point, not a universal
recommendation. On a smaller host, lower them — the memory limits below total
roughly 4 GB.

| Variable | Purpose | Default |
|---|---|---|
| `PROMETHEUS_RETENTION_TIME` | TSDB time retention. | `7d` |
| `PROMETHEUS_RETENTION_SIZE` | TSDB size cap. | `20GB` |
| `PROMETHEUS_MEM_LIMIT` | | `1g` |
| `LOKI_MEM_LIMIT` | | `512m` |
| `TEMPO_MEM_LIMIT` | | `2g` |
| `GRAFANA_MEM_LIMIT` | | `256m` |
| `PROMTAIL_MEM_LIMIT` | | `128m` |
| `NODE_EXPORTER_MEM_LIMIT` | | `64m` |
| `CADVISOR_MEM_LIMIT` | | `128m` |
| `BACKUP_RETENTION_DAYS` | Prune threshold for archives. | `7` |

Loki keeps 168h (7d) of logs and Tempo 72h of traces; those are set in
`config/observability/loki/loki.yml` and `tempo.yml` respectively, not in `.env`.

---

## Host and bootstrap

Consumed by Ansible. RHEL-family only.

| Variable | Purpose | Default |
|---|---|---|
| `DEPLOY_USER` | Non-root user owning the deployment. | `deploy` |
| `SSH_PORT` | Port to harden and allow. | `22` |
| `PUBLIC_ALLOWED_PORTS` | Ports opened publicly, comma-separated. | `80/tcp,443/tcp` |

---

## Operations

| Variable | Purpose | Default |
|---|---|---|
| `HEALTH_ENDPOINTS` | Extra URLs for `ops.sh health`, comma-separated. Nothing is hardcoded; leave empty to check only what ships. | empty |

---

## Image tags

Pinned to the versions running in the reference deployment. Bump deliberately —
these are the versions the provisioned dashboards and scrape configs were
verified against.

`TRAEFIK_VERSION` `PORTAINER_VERSION` `PROMETHEUS_VERSION` `LOKI_VERSION`
`TEMPO_VERSION` `GRAFANA_VERSION` `PROMTAIL_VERSION` `NODE_EXPORTER_VERSION`
`CADVISOR_VERSION`

Note: moving `TRAEFIK_VERSION` to v3 requires renaming `ipWhiteList` to
`ipAllowList` in `config/edge/dynamic/middlewares.yml.tmpl`.

---

## Derived values

Computed by `scripts/_common.sh`. Do not set them; they are listed so the
compose files are readable.

| Variable | Derivation |
|---|---|
| `EDGE_NETWORK` | `${PROJECT_NAME}_edge` |
| `INTERNAL_NETWORK` | `${PROJECT_NAME}_internal` |
| `ADMIN_CERT_RESOLVER` | `letsencryptdns` when `ACME_DNS_PROVIDER` is set, else `letsencrypt` |
| `ADMIN_ALLOWED_CIDRS_YAML` | `ADMIN_ALLOWED_CIDRS` rendered as a YAML sequence |

---

## How this stays consistent

`scripts/checks/check_env_surface.py` fails CI when a compose file or template
references a variable that no example file documents, or when an example file
documents a variable nothing uses. Drift in either direction is a bug: one
leaves a user guessing, the other leaves them configuring something inert.
