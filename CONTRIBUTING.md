# Contributing

## The core constraint

**`.env` is the only file a user edits.** If a change would make someone open a
compose file, a Traefik config or a Prometheus config to set their own hostname,
domain, network name or path, it is the wrong change. Parameterize it instead.

Everything below follows from that.

## Issue tracking

Issues live in this repository's GitHub Issues. For what `JON-###` means where
it appears in the history, see [Provenance](README.md#provenance).

## Adding a stack

Add `compose/docker-compose.<name>.yml`. That is the whole procedure — stacks
are discovered by globbing, so no script needs editing.

Requirements:

- Declare shared networks `external: true`. `ensure_networks()` in
  `scripts/deploy.sh` creates them. A stack that owns a network other stacks
  import makes deploy order matter and breaks removal. `validate.sh` enforces
  this.
- Name volumes `${PROJECT_NAME}_<name>`.
- Name containers `${PROJECT_NAME}-<service>`.
- Every configurable value comes from `.env`, with a sensible default.

## Adding a variable

1. Add it to `.env.example` (or `secrets/secrets.enc.env.example` if sensitive)
   **with a comment explaining what it does**.
2. Use it.
3. Document it in `docs/reference/configuration.md`.
4. `bash scripts/validate.sh`.

CI fails on drift in either direction — used but undocumented, or documented but
unused. If a shell script or Ansible consumes it rather than compose, add it to
`SCRIPT_ONLY` in `scripts/checks/check_env_surface.py` with a comment naming the
consumer.

## Adding an overlay

Name it `compose/overlays/<overlay>.<stack>.yml`. The stack suffix is load
bearing: it scopes the overlay so it can only add to the stack it belongs to.
A single overlay touching two stacks would inject one stack's services into the
other.

Wire it into `stack_compose_args()` in `scripts/_common.sh` behind the `.env`
flag that enables it.

## Adding a DNS provider driver

`services/dns-httpreq/drivers/<name>.py`, subclass `Driver`, implement
`set_txt` and `delete_txt`, register in `drivers/__init__.py`. Add a row to the
driver table in `docs/reference/tls.md`.

`set_txt` gets the **complete** desired value set for a name, not one value —
an apex+wildcard certificate puts two challenges at the same record. Replace,
never append. Both methods must be idempotent; ACME clients retry.

Run `bash scripts/verify-dns-httpreq.sh` afterwards. It issues a real
certificate through the sidecar against a local Pebble instance.

## Shell scripts

- `set -euo pipefail`, always.
- Source `_common.sh`; do not re-implement its helpers.
- Never hardcode a stack, service or container list — derive it. Hardcoded lists
  in shared helpers are the single most common source of rot in the codebase
  this was extracted from.
- `shellcheck -x --severity=error scripts/*.sh` must be clean. Silence an
  intentional finding with a targeted `# shellcheck disable=` and a comment
  saying why.

## Comments

Explain **why**, not what. `# increment i` is noise; `# jq quotes the value so
passwords containing $ survive` is the reason the line exists. Assume the reader
can read code but was not present for the decision.

## Before opening a PR

```bash
bash scripts/validate.sh
shellcheck -x --severity=error scripts/*.sh
cd bootstrap/ansible && ansible-playbook -i inventory/hosts.yml playbooks/bootstrap.yml --syntax-check
```

Anything touching compose, routing, secrets or the config surface must also run
the functional matrix, which deploys for real and asserts on real responses:

```bash
bash scripts/verify-functional.sh     # ~6 minutes, tears itself down
```

`validate.sh` only proves the YAML parses. Every bug found while building this
template — a middleware not attached, a healthcheck probing a disabled endpoint,
a restore that silently did nothing — passed `validate.sh` and failed here.

## What CI enforces

- Compose parses for every stack and overlay combination
- Configuration surface has no drift
- Templates render and leave no unsubstituted `${...}`
- Shellcheck clean at error severity
- Preflight **rejects** the unmodified `.env.example` — a pass would mean
  validation is not actually checking
- Ansible syntax
- All YAML parses
- No origin-specific names in shipped files
- No private key or plaintext `.env` tracked

## Testing that touches a real host

Deploys run on the host, never from a workstation. Anything that mutates a
live host — deploy, bootstrap, restore — gets explicit confirmation from its
owner first. Read-only inspection is fine.

## Scope

Kubernetes belongs in the separate, independent template. Multi-node
orchestration, cloud provisioning APIs and application services are out of
scope — see [PRD.md](PRD.md). If a change pulls the template toward being a
framework rather than a starting point you own, it is probably the wrong change.
