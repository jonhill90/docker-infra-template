# Runbook: backup and restore

Volumes are discovered from the compose files, so a stack that gains a volume is
backed up without editing anything.

## Backing up

```bash
bash scripts/backup.sh backup all          # everything
bash scripts/backup.sh backup observability
bash scripts/backup.sh list
```

Archives land in `${DATA_ROOT}/backups/<stack>/<volume>-<timestamp>.tar.gz`.
Override the location with `BACKUP_DIR`.

`deploy.sh` runs a backup before every deploy automatically.

The bootstrap installs cron entries for the deploy user: a daily backup at 03:00
and a weekly prune at 04:00 Sunday, logging to `${DATA_ROOT}/backups/cron.log`.

## How it works

Each volume is mounted read-only into a throwaway Alpine container and tarred
out. Nothing writes to the volume, so this is safe on a running stack for
anything tolerating a slightly inconsistent snapshot — which covers everything
here. Prometheus and Loki are append-mostly and recover cleanly.

For a strictly consistent snapshot, stop the stack first:

```bash
bash scripts/ops.sh restart observability   # or: docker compose ... stop
bash scripts/backup.sh backup observability
```

## Restoring

```bash
bash scripts/backup.sh list observability
bash scripts/backup.sh restore homelab_grafana-data \
  /opt/homelab/backups/observability/homelab_grafana-data-20260726-030000.tar.gz
```

Restore **replaces** the volume's entire contents — it empties it first, so this
is a replacement and not a merge. It prompts for the volume name to confirm.

Restart the stack afterwards so containers re-read the contents:

```bash
bash scripts/ops.sh restart observability
```

## Pruning

```bash
bash scripts/backup.sh prune          # uses BACKUP_RETENTION_DAYS
bash scripts/backup.sh prune 30
```

## Off-host copies

Archives on the host do not survive the host. Copy them somewhere else:

```bash
rsync -avz --delete deploy@<host>:/opt/homelab/backups/ ./backups/
```

`${DATA_ROOT}/backups` and `secrets/keys/age.key` are the two things worth
having off-host. The second matters more — without it the encrypted secrets are
unrecoverable.

## Verifying an archive

An untested backup is a guess:

```bash
tar tzf <archive> | head
docker volume create restore-test
docker run --rm -v restore-test:/data -v "$(dirname <archive>):/backup:ro" \
  alpine:3.21 tar xzf /backup/$(basename <archive>) -C /data
docker run --rm -v restore-test:/data alpine:3.21 ls -la /data
docker volume rm restore-test
```
