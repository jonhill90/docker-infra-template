# Deployment reference

## Platform support

**RHEL-family only** — AlmaLinux 10 and Rocky 10. The bootstrap uses `dnf` and
`firewalld`, and refuses to run on anything else rather than failing partway
through.

This is a deliberate v1 limitation, matching what the reference implementation
proves in production. An untested `apt`/`ufw` path would be worse than an honest
boundary. The playbooks are split per concern so a Debian path can be added
later without restructuring.

The compose stacks are portable and run on any Docker host, including macOS
Docker Desktop.

## Model

```
control machine                     target host
───────────────                     ───────────
scripts/bootstrap.sh  ──ansible──▶  prepared host (docker, sops, age, firewall)
                                          │
your checkout at ${DATA_ROOT}/app         │
scripts/deploy.sh  ────────────────▶ docker compose up
```

The bootstrap prepares the host and stops. It does **not** clone a repository —
your repository is yours. Put your checkout at `${DATA_ROOT}/app` and run the
deploy scripts from there.

Deploys run **on the host**, not from a workstation. `scripts/deploy.sh` talks to
the local Docker daemon; running it locally would deploy to your laptop.

## Stacks

Discovered by globbing `compose/docker-compose.*.yml`:

```bash
bash scripts/deploy.sh list
```

| Stack | Contents |
|---|---|
| `edge` | Traefik, Portainer |
| `observability` | Prometheus, Loki, Tempo, Grafana, promtail, node-exporter, cAdvisor |

Adding a stack means adding a file. No script needs editing.

## What a deploy does

1. `render.sh` — regenerate templated config from `.env`
2. `ensure_networks` — create the shared networks if absent
3. `backup.sh backup <stack>` — pre-deploy volume snapshot (skip with `--no-backup`)
4. `sops exec-env` — decrypt secrets into the environment
5. `.htpasswd` — write Traefik dashboard credentials (edge only)
6. `docker compose pull` then `up -d --remove-orphans`

`--remove-orphans` is scoped to the stack's own compose project, so it removes
only containers that stack used to own — for example Portainer after you set
`PORTAINER_ENABLED=false`.

## Networks

`scripts/deploy.sh` creates the two shared networks before any stack; every
stack declares them `external`. This is deliberate. When a service stack owns a
network that other stacks import, bringing stacks up or down becomes
order-dependent and removing the owning stack orphans the rest.

They are created with `docker network create` rather than a compose file
because compose only creates a network as a side effect of creating a service —
a services-less compose file creates nothing.

| Network | Reachable from host | Purpose |
|---|---|---|
| `${PROJECT_NAME}_edge` | yes | anything Traefik routes to |
| `${PROJECT_NAME}_internal` | no | components that only talk to each other |

## Automating deploys

**This template ships no deploy workflow.** A CI deploy job needs an SSH key, a
VPN credential, an age key and several repository secrets configured; shipping
one that fails on every fork by default is worse than shipping none.

The pattern, if you want it, is in
[docs/runbooks/deployment.md](../runbooks/deployment.md).

## Rollback

There is no `rollback.sh`. Roll back by moving your checkout to the previous
commit and redeploying:

```bash
cd ${DATA_ROOT}/app
git log --oneline -5
git checkout <previous-sha>
bash scripts/deploy.sh <stack>
```

For data, restore the pre-deploy backup — see
[backup-restore.md](../runbooks/backup-restore.md).
