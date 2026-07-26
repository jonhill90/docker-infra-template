# Runbook: disaster recovery

## What you need to survive a total host loss

1. **`secrets/keys/age.key`** — offline. Everything else is replaceable; this is
   not. Without it the encrypted secrets are permanently unreadable.
2. **Your git repository** — `.env` and `secrets/secrets.enc.env`.
3. **Off-host backup archives** — for data. Without them you get a working stack
   with empty dashboards and no metric history.

Losing 1 means recreating every secret. Losing 3 costs you history, not
function.

## Full rebuild

**1. Provision a host.** Fresh AlmaLinux 10 or Rocky 10, root SSH.

**2. Restore the control machine.**

```bash
git clone <your-fork> && cd <your-fork>
cp <offline-backup>/age.key secrets/keys/age.key
chmod 600 secrets/keys/age.key
bash scripts/preflight.sh
```

**3. If the private network changed**, generate a fresh Tailscale auth key and
store it:

```bash
bash scripts/secrets.sh update TAILSCALE_AUTH_KEY 'tskey-auth-...'
```

**4. Bootstrap and deploy.**

```bash
bash scripts/bootstrap.sh <new-public-ip>
# note the printed PRIVATE_IP, update DNS
```

On the host, place the checkout and deploy — see
[bootstrap.md](bootstrap.md) steps 6–7.

**5. Restore data.** Copy archives back, then restore each volume:

```bash
rsync -avz ./backups/ deploy@<host>:/opt/homelab/backups/
bash scripts/backup.sh list
bash scripts/backup.sh restore <volume> <archive>
bash scripts/ops.sh restart <stack>
```

**6. Update DNS** to the new addresses and wait for propagation.

**7. Verify.**

```bash
bash scripts/ops.sh health
```

Expect certificates to reissue. If you rebuilt often, watch the Let's Encrypt
rate limit — use staging while validating the rebuild.

## Partial failures

**A volume is corrupt.** Restore that one volume; leave the rest.

**Certificates lost but host fine.** Delete the volume and redeploy:

```bash
docker volume rm ${PROJECT_NAME}_traefik-certs
bash scripts/deploy.sh edge
```

**Locked out by SSH lockdown.** Use your provider's console. The firewall rule
lives in firewalld:

```bash
sudo firewall-cmd --permanent --add-service=ssh && sudo firewall-cmd --reload
```

**Age key lost, host still running.** Secrets are readable in the running
containers' environments but not decryptable from the file. Recover what you can
from the live containers, then generate a new key and re-encrypt fresh values:

```bash
docker exec ${PROJECT_NAME}-grafana env | grep GF_SECURITY
```

Then rotate everything — see [secrets.md](../reference/secrets.md).

## Drill it

A recovery procedure that has never been executed is a hypothesis. Restore into
a throwaway host or a local Docker Desktop at least once, and confirm the age
key you have backed up is the one that actually decrypts the file:

```bash
SOPS_AGE_KEY_FILE=<offline-backup>/age.key sops -d secrets/secrets.enc.env >/dev/null && echo OK
```
