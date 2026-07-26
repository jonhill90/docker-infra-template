# Secrets

Secrets are encrypted with [SOPS](https://github.com/getsops/sops) and
[age](https://github.com/FiloSottile/age), and the encrypted file is committed
to git. The private key never is.

This is the v1 model in full. There is no secrets daemon to run, nothing to
unseal, and it works offline.

---

## Layout

| Path | Committed | Contents |
|---|---|---|
| `secrets/secrets.enc.env` | **yes** | Encrypted secrets. Safe in git. |
| `secrets/keys/age.key` | **never** | Private key. Gitignored. |
| `secrets/keys/age.pub` | yes | Public key. |
| `.sops.yaml` | yes | Maps files to recipients. Public key only. |
| `${DATA_ROOT}/secrets/keys/age.key` | n/a | The key on the host, mode 0600, placed by the bootstrap. |

**Back up `secrets/keys/age.key` somewhere offline.** Without it the encrypted
file cannot be decrypted by anyone, including you. Losing it means recreating
every secret from scratch.

---

## Setup

```bash
bash scripts/secrets.sh init                     # generates keypair + .sops.yaml

cp secrets/secrets.enc.env.example secrets/secrets.env
$EDITOR secrets/secrets.env
sops -e secrets/secrets.env > secrets/secrets.enc.env
rm secrets/secrets.env                           # do not leave plaintext around
```

Generate the two required values:

```bash
# Traefik dashboard, username `admin` — store the plaintext in a password manager
htpasswd -nbB admin 'your-password' | cut -d: -f2

# Grafana admin
openssl rand -base64 32
```

---

## Daily use

| Task | Command |
|---|---|
| View everything | `bash scripts/secrets.sh view` |
| View one key | `bash scripts/secrets.sh view GRAFANA_ADMIN_PASSWORD` |
| Raw value for scripting | `bash scripts/secrets.sh get GRAFANA_ADMIN_PASSWORD` |
| Set a value | `bash scripts/secrets.sh update KEY 'value'` |
| Edit interactively | `bash scripts/secrets.sh edit` |

`update` backs the file up first and restores it if the write fails, keeping the
last five backups. It quotes values through `jq`, so passwords containing `$`,
quotes or newlines survive intact — this is why it uses `sops --set` rather than
a decrypt-edit-re-encrypt cycle.

---

## How secrets reach containers

`scripts/deploy.sh` wraps the compose invocation in `sops exec-env`. Decrypted
values exist only as environment variables in that child process:

```
deploy.sh → sops exec-env → deploy.sh __compose-up → docker compose up
                 └── secrets in the environment, never on disk
```

Nothing is written to a temp file, and nothing decrypted is left behind if the
deploy fails.

The one exception is the Traefik dashboard credentials file: Traefik needs
`.htpasswd` on disk, so `deploy.sh` writes it to
`config/edge/dynamic/rendered/.htpasswd` at mode 0600. It contains a bcrypt
hash, not a password, and is gitignored.

---

## What belongs where

**`.env`** — non-sensitive configuration. Gitignored (it is your deployment's
specifics), but not encrypted.

**`secrets/secrets.enc.env`** — anything sensitive:

- `TRAEFIK_ADMIN_PASSWORD_HASH`
- `GRAFANA_ADMIN_PASSWORD`
- `TAILSCALE_AUTH_KEY`
- DNS provider credentials (`CF_DNS_API_TOKEN`, `AWS_*`, …)

If you are unsure, put it in the encrypted file. The cost is nil.

---

## Rotation

```bash
bash scripts/secrets.sh update GRAFANA_ADMIN_PASSWORD "$(openssl rand -base64 32)"
bash scripts/deploy.sh observability
```

Rotating the **age key** is more involved, since every existing value must be
re-encrypted to the new recipient:

```bash
bash scripts/secrets.sh view > /tmp/plain.env     # a decrypted file on disk
mv secrets/keys/age.key secrets/keys/age.key.old
rm .sops.yaml
bash scripts/secrets.sh init
sops -e /tmp/plain.env > secrets/secrets.enc.env
shred -u /tmp/plain.env                           # or rm on macOS
bash scripts/bootstrap.sh <host> --tags secrets   # push the new key
```

That is the one workflow that puts plaintext on disk. Do it on a machine you
trust and remove the file immediately.

---

## Adding a secret

1. Add it to `secrets/secrets.enc.env.example` with a comment.
2. `bash scripts/secrets.sh update NEW_KEY 'value'`
3. Reference it in a compose file as `${NEW_KEY}`.
4. `bash scripts/validate.sh` — the configuration-surface check fails if a
   variable is used but undocumented, or documented but unused.

If the secret is consumed by a script rather than by compose substitution, add
it to `SCRIPT_ONLY` in `scripts/checks/check_env_surface.py` with a comment
naming the consumer.
