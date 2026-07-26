# Runbook: secrets workflow

Reference material is in
[docs/reference/secrets.md](../reference/secrets.md). This is the operational
sequence.

## Adding a secret

```bash
# 1. Document it
$EDITOR secrets/secrets.enc.env.example      # add KEY= with a comment

# 2. Set the value
bash scripts/secrets.sh update NEW_KEY 'value'

# 3. Reference it
$EDITOR compose/docker-compose.<stack>.yml   # ${NEW_KEY}

# 4. Verify the surface is consistent
bash scripts/validate.sh

# 5. Ship
git add secrets/secrets.enc.env secrets/secrets.enc.env.example compose/
git commit -m "feat: add NEW_KEY"
```

Step 4 matters: CI fails if a variable is used but undocumented, or documented
but unused.

If a script rather than compose consumes it, add it to `SCRIPT_ONLY` in
`scripts/checks/check_env_surface.py` with a comment naming the consumer.

## Rotating a value

```bash
bash scripts/secrets.sh update GRAFANA_ADMIN_PASSWORD "$(openssl rand -base64 32)"
git commit -am "chore: rotate Grafana password"
# on the host
git pull && bash scripts/deploy.sh observability
```

## Rotating the Traefik dashboard password

```bash
NEW=$(openssl rand -base64 20 | tr -d '/+=' | cut -c1-20)
echo "save this: $NEW"
bash scripts/secrets.sh update TRAEFIK_ADMIN_PASSWORD_HASH "$(htpasswd -nbB admin "$NEW" | cut -d: -f2)"
bash scripts/deploy.sh edge
```

The hash contains `$` characters. `secrets.sh update` quotes through `jq`, so
they survive — do not hand-edit the encrypted file with `sed`.

## Emergencies

**A secret leaked.** Rotate the value at its source first (revoke the API token,
change the password), then update the secrets file. Rewriting git history does
not un-leak anything that has already been pushed.

**Cannot decrypt.** The key does not match the file's recipients:

```bash
grep -A2 'recipient' secrets/secrets.enc.env   # what it was encrypted to
age-keygen -y secrets/keys/age.key             # what you hold
```

If they differ you need the original key. This is why it is backed up offline.

## Rules

- Never commit a decrypted file. `.gitignore` covers `secrets/*.env`, but do not
  rely on it alone.
- Never `sed` an encrypted file — it corrupts the MAC.
- Never paste a secret into a commit message, PR or issue.
- Do back up `secrets/keys/age.key` offline, and verify the backup decrypts.
