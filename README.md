# docker-infra-template

A single-host Docker Compose infrastructure template: Traefik with automatic
TLS, Portainer, and a full Prometheus/Loki/Tempo/Grafana stack, with encrypted
secrets, host bootstrap and volume backups already wired.

Press **Use this template**, fill in one `.env`, deploy. Nothing is named after
its origin.

**Status:** v1. Verified end to end on Docker Desktop — routing, TLS wiring,
metrics, logs, dashboards, backup restore and a full project rename. See
[PRD.md](PRD.md) for scope and [SPEC.md](SPEC.md) for the design and its
provenance.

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

## Prerequisites

On the machine you run the scripts from — your laptop, not the server:

| Tool | Needed for |
|---|---|
| `docker` + Compose v2 | everything |
| `sops`, `age` | encrypted secrets |
| `envsubst` (gettext) | rendering Traefik and Prometheus config |
| `jq` | parsing, and safe secret quoting |
| `htpasswd` (apache2-utils) | the Traefik dashboard password hash |
| `ansible-core` | only if you bootstrap a real host |

```bash
# macOS
brew install sops age gettext jq ansible
# httpd provides htpasswd
brew install httpd

# AlmaLinux / Rocky
sudo dnf install -y jq gettext httpd-tools ansible-core
# sops and age: download the release binaries from their GitHub projects
```

`bash scripts/preflight.sh` checks for these and names anything missing, so you
do not have to get this list exactly right first time.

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

## Quick start — a running stack on your laptop in ~5 minutes

This brings the whole thing up locally, with working hostnames and real HTTPS
routing. No server, no domain, no DNS setup.

**1. Configure.** The only trick worth knowing: `localtest.me` is a public
domain whose every subdomain resolves to `127.0.0.1`, so hostname routing works
with no `/etc/hosts` edit and no root.

```bash
cp .env.example .env
```

Edit `.env` and set these four:

```ini
PROJECT_NAME=mylab
BASE_DOMAIN=localtest.me       # every *.localtest.me resolves to 127.0.0.1
ACME_EMAIL=you@example.org     # NOT example.com — Let's Encrypt rejects it
DATA_ROOT=/tmp/mylab           # anywhere writable, for backups
```

If ports 80/443 are already in use on your machine, set `HTTP_PORT` and
`HTTPS_PORT` to any free ports. Preflight checks these and names the container
holding them, so you do not have to guess — 8080 in particular is rarely free.

**2. Create the secrets.**

```bash
bash scripts/secrets.sh init                              # age keypair + .sops.yaml
cp secrets/secrets.enc.env.example secrets/secrets.env

# Fill in the two required values:
htpasswd -nbB admin 'choose-a-password' | cut -d: -f2     # -> TRAEFIK_ADMIN_PASSWORD_HASH
openssl rand -base64 24                                   # -> GRAFANA_ADMIN_PASSWORD
$EDITOR secrets/secrets.env

bash scripts/secrets.sh encrypt                           # encrypts, then shreds the plaintext
```

**3. Check, then deploy.**

```bash
bash scripts/preflight.sh          # fails loudly, naming anything wrong
bash scripts/deploy.sh edge
bash scripts/deploy.sh observability
bash scripts/ops.sh health
```

**4. Open it.** Certificates are self-signed locally, so your browser will warn
— that is expected, see below.

- Grafana — `https://grafana.localtest.me` (`admin` + your Grafana password)
- Portainer — `https://portainer.localtest.me` (creates its admin on first visit)
- Traefik dashboard — `https://traefik.localtest.me` (`admin` + the password you hashed)

If you changed `HTTPS_PORT`, add it to those URLs — `https://grafana.localtest.me:9443`.

**5. Stop it.** `ops.sh down` never deletes volumes.

```bash
bash scripts/ops.sh down     # stop, keep data
bash scripts/ops.sh reset    # stop and DELETE this project's volumes (prompts)
```

### Why the browser warns locally

Nothing can answer an ACME challenge for `127.0.0.1`, so no real certificate is
issued and Traefik serves its own self-signed one. Routing, auth and everything
else still work. Real certificates need a real hostname — see below.

## Going to a real host

```bash
ansible-galaxy collection install -r bootstrap/ansible/requirements.yml
bash scripts/bootstrap.sh <host-ip>     # bare host -> hardened Docker host
```

Then put your checkout on the host and deploy from there — deploys run on the
host, not from your laptop. Full walkthrough:
[docs/runbooks/bootstrap.md](docs/runbooks/bootstrap.md).

Set `BASE_DOMAIN` to a domain you control, point its DNS at the host, and leave
`ACME_CA_SERVER` on staging until everything works.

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

`JON-###` identifiers in this repository's early commit messages and in
[SPEC.md](SPEC.md) refer to issues in the upstream deployment's Linear
workspace, which was retired as a tracker on 2026-07-26 in favour of GitHub
Issues. **They are not GitHub issue numbers**, and they are not resolvable from
this repository — they are pointers into the upstream project's history.
