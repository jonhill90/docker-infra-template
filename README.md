# docker-infra-template

A single-host Docker Compose infrastructure template: Traefik with automatic
TLS, Portainer, and a full Prometheus/Loki/Tempo/Grafana stack, with encrypted
secrets, host bootstrap and volume backups already wired.

Clone it, fill in one `.env`, deploy. Nothing is named after its origin.

**Status:** initial scaffolding. See [PRD.md](PRD.md) for scope and
[SPEC.md](SPEC.md) for the design and its provenance.

---

## Platform support

**RHEL-family only.** The Ansible bootstrap targets AlmaLinux 10 and Rocky 10,
using `dnf` and `firewalld`. It refuses to run on anything else rather than
failing halfway through.

This is a deliberate v1 limitation. It matches what the reference implementation
actually proves in production; an untested `apt`/`ufw` path would be worse than
an honest boundary. The playbooks are split per concern so a Debian path can be
added later without restructuring.

The compose stacks themselves are portable — they run on any Docker host,
including macOS Docker Desktop for local testing.

---

## What you get

| Component | Purpose |
|---|---|
| **Traefik** | Edge proxy, HTTP→HTTPS redirect, automatic Let's Encrypt certificates, security headers, Prometheus metrics |
| **Portainer** | Container management UI (optional) |
| **Prometheus** | Metrics, with alert rules for service health, memory and disk |
| **Loki + promtail** | Log aggregation from every container |
| **Tempo** | Trace storage, OTLP on 4317/4318 |
| **Grafana** | Dashboards, provisioned from disk |
| **node-exporter, cAdvisor** | Host and per-container metrics |
| **DNS-01 sidecar** | DNS-01 for providers lego does not support (optional) |
| **SOPS + age** | Encrypted secrets, committed safely to git |
| **Ansible bootstrap** | Bare host → hardened Docker host |
| **backup.sh** | Volume backup, restore and prune |

---

## Quick start

Local, on Docker Desktop, to see it work:

```bash
cp .env.example .env
$EDITOR .env                       # set PROJECT_NAME, BASE_DOMAIN, ACME_EMAIL, DATA_ROOT

bash scripts/secrets.sh init       # generate the age keypair
cp secrets/secrets.enc.env.example secrets/secrets.env
$EDITOR secrets/secrets.env        # set the Traefik hash and Grafana password
sops -e secrets/secrets.env > secrets/secrets.enc.env && rm secrets/secrets.env

bash scripts/preflight.sh          # validates everything before anything starts
bash scripts/deploy.sh edge
bash scripts/deploy.sh observability
bash scripts/ops.sh health
```

On a real host, bootstrap it first:

```bash
bash scripts/bootstrap.sh <host-ip>
```

Full walkthrough: [docs/runbooks/bootstrap.md](docs/runbooks/bootstrap.md).

---

## Configuration

`.env` is the only file you edit. Every hostname, domain, network name, volume
prefix, image tag and retention setting comes from it. If you find yourself
opening a compose file to change a hostname, that is a bug — please report it.

See [docs/reference/configuration.md](docs/reference/configuration.md) for the
full variable table.

Secrets are separate and encrypted:
[docs/reference/secrets.md](docs/reference/secrets.md).

---

## Certificates

Two paths, because one is not enough:

- **HTTP-01** is the default and needs no DNS credentials. It works for any
  hostname the ACME server can reach.
- **DNS-01** is required for hostnames on a private address. An ACME server
  cannot reach a host on your tailnet, so HTTP-01 structurally cannot work
  there. Set `ACME_DNS_PROVIDER` to a
  [lego provider](https://go-acme.github.io/lego/dns/) and put its credentials
  in the encrypted secrets file.
- **If your DNS host is not one of lego's providers** (Hostinger, for example),
  set `ACME_DNS_PROVIDER=httpreq` and `DNS_HTTPREQ_DRIVER=<driver>`. That starts
  a small sidecar that speaks lego's `httpreq` protocol and drives your
  provider's API. Adding a provider is one ~40-line module.

`ACME_CA_SERVER` **defaults to Let's Encrypt staging** so a misconfigured first
run cannot burn the production rate limit. Switch it once you have verified
everything works.

See [docs/reference/tls.md](docs/reference/tls.md).

---

## Admin access

With `PRIVATE_ADMIN_ENABLED=true`, admin surfaces (Traefik dashboard, Portainer,
Grafana) are gated by a source-IP allowlist and never published publicly. The
default `ADMIN_ALLOWED_CIDRS` is the Tailscale range, but nothing is
Tailscale-specific — WireGuard, a VPN or a bastion subnet work identically.

The base stack works with no private network at all. You just get public
services only.

See [docs/reference/private-network.md](docs/reference/private-network.md).

---

## Commands

`scripts/*.sh` are canonical and work everywhere. The `Makefile` is convenience
wrappers for local use.

| Task | Command |
|---|---|
| Validate configuration | `bash scripts/preflight.sh` |
| Static validation (CI) | `bash scripts/validate.sh` |
| Functional matrix (local) | `bash scripts/verify-functional.sh` |
| Verify the DNS-01 sidecar | `bash scripts/verify-dns-httpreq.sh` |
| Bootstrap a host | `bash scripts/bootstrap.sh <host>` |
| Deploy a stack | `bash scripts/deploy.sh <stack>` |
| Deploy everything | `bash scripts/deploy.sh all` |
| Check health | `bash scripts/ops.sh health` |
| Stop a stack (keeps data) | `bash scripts/ops.sh down` |
| Delete this project's volumes | `bash scripts/ops.sh reset` |
| Tail logs | `bash scripts/ops.sh logs <container>` |
| Back up volumes | `bash scripts/backup.sh backup all` |
| Restore a volume | `bash scripts/backup.sh restore <volume> <archive>` |
| View a secret | `bash scripts/secrets.sh view <key>` |
| Update a secret | `bash scripts/secrets.sh update <key> <value>` |

Stacks are discovered by globbing `compose/docker-compose.*.yml` — adding one
means adding a file, not editing a script.

---

## Deploying your own services

Add a compose file that joins the existing networks and opts into Traefik:

```yaml
networks:
  edge:
    external: true
    name: ${PROJECT_NAME}_edge

services:
  myapp:
    image: myapp:1.0
    networks: [edge]
    labels:
      traefik.enable: "true"
      traefik.http.routers.myapp.rule: Host(`app.${BASE_DOMAIN}`)
      traefik.http.routers.myapp.entrypoints: "websecure"
      traefik.http.routers.myapp.tls.certresolver: "letsencrypt"
      traefik.http.services.myapp.loadbalancer.server.port: "8080"
```

Drop it in `compose/` as `docker-compose.myapp.yml` and it becomes a deployable
stack automatically.

---

## Not included

Kubernetes (a separate, independent template), multi-node orchestration, cloud
provider provisioning, and runtime secret delivery via OpenBao. See
[PRD.md](PRD.md) for the reasoning and the deferred list.

---

## Provenance

Extracted from a working production deployment. Component-level provenance is
recorded in [SPEC.md](SPEC.md) §2.
