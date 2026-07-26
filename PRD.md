# docker-infra-template — Product Requirements

**Status:** draft
**Date:** 2026-07-26
**Companion document:** [SPEC.md](SPEC.md)

## Problem

Standing up a single-host Docker Compose environment that is actually
production-shaped — TLS that renews itself, an edge proxy, container
management, metrics, logs, traces, encrypted secrets, host hardening, backups —
takes days of assembly, and most of that time is spent rediscovering decisions
someone already made.

That assembly exists and works. `Hill90` runs it today on an AlmaLinux 10 VPS:
Traefik, Portainer, and the Prometheus/Loki/Tempo/Grafana stack, provisioned by
Ansible, with SOPS+age secrets and Tailscale-gated admin access. As of
2026-07-26 the live host is running exactly ten containers — `traefik`,
`dns-manager`, `portainer`, `prometheus`, `grafana`, `loki`, `tempo`,
`promtail`, `cadvisor`, `node-exporter` — and nothing else.

But it is welded to its origin. `hill90.com` appears in Traefik router rules,
Grafana's root URL, and CORS origins. Networks and volumes are named
`hill90_edge`, `hill90_internal`. The Ansible bootstrap clones
`github.com/jonhill90/Hill90.git` into `/opt/hill90/app` and creates an
`agentbox-configs` directory for an application that is no longer deployed. The
DNS-01 sidecar hardcodes `BASE_DOMAIN = "hill90.com"`. Reusing any of it means
copy-paste-and-edit archaeology across a few dozen files, with no way to tell
which strings are load-bearing.

This repository extracts the shape into a boilerplate where the origin is a
variable.

## What this is

A **generic single-host Docker Compose infrastructure template**. You clone it,
fill in one `.env`, and get a hardened Docker host running an edge proxy with
automatic TLS and a full observability stack, with encrypted secrets and backups
already wired.

It is deliberately a template and not a framework. There is no upstream to track
and no plugin API. You are expected to own the result.

## Who it is for

A single operator standing up a homelab or a small application host on one Linux
VPS, comfortable with SSH, Docker Compose, and a text editor.

Concretely, two starting points:

- **Homelab.** Internal services behind an edge proxy, admin dashboards reachable
  only over a private network, everything observable, nothing exposed by accident.
- **Application host.** The same base, plus your own compose files layered on
  top, attaching to the template's networks and using its Traefik labels.

Not for: teams needing multi-tenancy, anyone who needs more than one node, or
anyone who wants a managed product.

## Goals

1. **Bare host to running stack in one documented pass.** Ansible bootstraps a
   fresh VPS; a deploy script brings up the stacks. Both are idempotent and
   re-runnable.
2. **One configuration file.** A single `.env` is the only thing a user edits.
   If changing a hostname requires opening a compose file, the template has
   failed.
3. **Encrypted secrets included, not punted.** SOPS + age ships in the box, with
   the key-generation, viewing, and update workflow already scripted. A template
   that says "bring your own secrets management" has skipped the hard part.
4. **TLS that works on the first run and also works for private services.**
   HTTP-01 needs no credentials and covers public hostnames. DNS-01 covers
   hostnames on a private address, which HTTP-01 structurally cannot.
5. **Every component individually optional.** Observability, container
   management, the private-network overlay, and the DNS-01 sidecar can each be
   left out without breaking the rest.
6. **Nothing named after its origin.** No `hill90` string survives except in
   provenance notes.

## Non-goals

- **Kubernetes.** See the scope boundary below.
- **Multi-node.** One host. No Swarm, no orchestration layer.
- **Cloud provider provisioning.** Hill90 has `scripts/hostinger.sh` for VPS
  lifecycle and DNS via the Hostinger API. Creating the server is the user's
  concern; the template starts at "you have SSH to a fresh Linux host".
- **Managing DNS zones as a feature.** The template reads DNS credentials to
  solve ACME challenges. It does not manage your records.
- **The Hill90 application stack.** `services/` — api, ai, ui, mcp, knowledge,
  chat, agentbox — is out of scope entirely and is being removed from Hill90 in
  a parallel effort.
- **An opinion about what you deploy on top.** The template provides an edge,
  networks, TLS, secrets, observability, and backups. What runs behind them is
  yours.

## Success criteria

The template works when all of the following are demonstrably true.

**Configuration**

- Starting from `.env.example`, filling in the required values, and running the
  preflight check passes with no edits to any other file.
- `docker compose config` succeeds for every stack and every documented overlay
  combination.
- Changing `PROJECT_NAME` and `BASE_DOMAIN` and redeploying produces a working
  stack under the new names, with no file edits and no leftover resources under
  the old names.
- Omitting a required variable fails preflight with a message naming the
  variable, before any container starts.

**Local (Docker Desktop)**

- Edge and observability stacks come up healthy.
- Traefik routes to Grafana over the configured hostname.
- Prometheus shows every scrape target as `up`.
- Container logs appear in Loki, queryable by container name.
- The provisioned Grafana dashboards render with data.
- A volume backup and restore round-trips: back up, destroy, restore, verify
  contents.

**VPS**

- Ansible bootstrap on a fresh AlmaLinux 10 host produces a Docker host with a
  non-root deploy user, firewall, SSH hardening, and SOPS/age installed —
  and a second run reports no changes.
- A public hostname obtains a real Let's Encrypt certificate via HTTP-01.
- With the private-network overlay enabled, an admin hostname obtains a real
  certificate via DNS-01, resolves to the private address, and is not reachable
  from the public internet.
- Redeploying a stack does not lose data in named volumes.

**Documentation**

- Every variable in `.env.example` appears in the configuration table with
  purpose, required-or-optional, and default.
- A reader who has never seen the repo can follow the bootstrap runbook end to
  end without consulting the source.

## Scope boundary: the Kubernetes template

A sibling repository, `k8s-cluster-template`, is planned for a later phase. Per
the 2026-07-11 decision record:

- The two repositories are **independent, not layered**. You pick one per
  project. Neither imports, extends, or depends on the other.
- There is **no shared layer** — no common module, no shared config format, no
  cross-repo scripts.
- Duplication between them is accepted deliberately. The alternative is a
  coupling that makes both harder to use.

Nothing in this repository should reference Kubernetes except this section.

## Release scope

**v1** is the minimum that satisfies every success criterion above:

- Ansible bootstrap for a fresh host
- Traefik edge with HTTP-01, and DNS-01 via native providers
- Portainer
- Prometheus, Loki, Tempo, Grafana, promtail, node-exporter, cAdvisor
- SOPS + age secrets workflow
- Volume backup and restore
- Preflight validation, deploy, and operations scripts
- CI validating compose files, shell scripts, and configuration consistency
- Bootstrap, deployment, secrets, and disaster-recovery runbooks

**Deferred**, in rough priority order:

1. **OpenBao secrets tier.** Runtime secret delivery via AppRole, vault-first
   with SOPS fallback. Hill90's implementation is being kept and stays available
   to port from. Deferred because it brings an unseal key, a boot-order systemd
   unit, AppRole bootstrap, and a periodic sync job — burden that would stop a
   first-time user before they had anything running.
2. **Generalized `httpreq` DNS sidecar.** For DNS providers lego does not
   support. Hostinger is the motivating case and would be the first driver.
3. **Deploy automation.** A GitHub Actions workflow that deploys over SSH.
4. **Alerting.** Hill90 has Prometheus alert rules but no routed destination.

## Provenance

Source material is `~/source/repos/Personal/Hill90`, treated as read-only.
Component-level provenance is recorded in [SPEC.md](SPEC.md). The extraction
decision is recorded in `Hill90/docs/decisions/infra-app-separation.md`.
