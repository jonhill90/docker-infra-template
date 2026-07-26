# Runbook: bare host to running stack

End to end, assuming a freshly provisioned AlmaLinux 10 or Rocky 10 host with
root SSH access.

**Prerequisites on the control machine:** `docker`, `sops`, `age`, `envsubst`
(from gettext), `ansible-core`, `jq`.

## 1. Configure

```bash
git clone <your-fork> && cd <your-fork>
cp .env.example .env
$EDITOR .env
```

At minimum set `PROJECT_NAME`, `BASE_DOMAIN`, `ACME_EMAIL` and `DATA_ROOT`.
Leave `ACME_CA_SERVER` on staging for now.

## 2. Secrets

```bash
bash scripts/secrets.sh init

cp secrets/secrets.enc.env.example secrets/secrets.env
$EDITOR secrets/secrets.env
sops -e secrets/secrets.env > secrets/secrets.enc.env
rm secrets/secrets.env
```

Back up `secrets/keys/age.key` offline before going further.

## 3. Preflight

```bash
bash scripts/preflight.sh
```

Fix everything it names. It checks tooling, configuration validity, secret
presence and compose parsing before anything is created.

## 4. DNS

Point your records at the host:

| Record | Target |
|---|---|
| `@`, and any public service | public IP |
| `traefik`, `portainer`, `grafana` | private IP if using a private network, else public IP |

If you are using a private network you do not have the private address yet —
come back after step 5.

## 5. Bootstrap the host

```bash
ansible-galaxy collection install -r bootstrap/ansible/requirements.yml
bash scripts/bootstrap.sh <public-ip>
```

Takes 5–10 minutes. It installs Docker, SOPS, age, a firewall and the deploy
user, transfers the age key, and configures backup cron.

It is idempotent — re-run it freely. A second run should report no changes.

If `TAILSCALE_ENABLED=true`, note the printed `PRIVATE_IP=...` and set your
admin DNS records to it. Subsequent runs must target that address, because SSH
is now restricted:

```bash
bash scripts/bootstrap.sh <private-ip>
```

## 6. Place your checkout on the host

The bootstrap prepares the host and stops; it does not clone anything.

```bash
ssh deploy@<host>
git clone <your-fork> ${DATA_ROOT}/app
cd ${DATA_ROOT}/app
```

Copy `.env` and `secrets/secrets.enc.env` across (the age key is already there,
placed by the bootstrap):

```bash
scp .env secrets/secrets.enc.env deploy@<host>:${DATA_ROOT}/app/
```

## 7. Deploy

On the host:

```bash
bash scripts/preflight.sh
bash scripts/deploy.sh edge
bash scripts/deploy.sh verify edge
bash scripts/deploy.sh observability
bash scripts/deploy.sh verify observability
bash scripts/ops.sh health
```

## 8. Verify certificates, then go to production

```bash
echo | openssl s_client -connect ${BASE_DOMAIN}:443 -servername ${BASE_DOMAIN} 2>/dev/null \
  | openssl x509 -noout -issuer -dates
```

The issuer will say `(STAGING)`. Once everything works, switch:

```bash
# in .env
ACME_CA_SERVER=https://acme-v02.api.letsencrypt.org/directory
```

```bash
docker volume rm ${PROJECT_NAME}_traefik-certs
bash scripts/deploy.sh edge
```

## 9. Log in

- Grafana — `https://grafana.${BASE_DOMAIN}`, user `admin`, password from secrets
- Portainer — `https://portainer.${BASE_DOMAIN}`, creates its admin on first visit
- Traefik dashboard — `https://traefik.${BASE_DOMAIN}`, user `admin`, basic auth

Visit Portainer promptly: it disables admin creation after a timeout, and you
then have to restart the container to set it up.

## Troubleshooting

**Ansible cannot connect.** After SSH lockdown you must use the private address.
If you are locked out entirely, the host's console via your provider is the only
way back in.

**`sshd -t` validation failed.** Playbook 04 validates before writing, so
sshd_config is never left broken. Check the reported line.

**Deploy says secrets are not decryptable.** The age key is missing or does not
match. On the host it should be at `${DATA_ROOT}/secrets/keys/age.key`, mode
0600. Re-run `bash scripts/bootstrap.sh <host> --tags secrets`.
