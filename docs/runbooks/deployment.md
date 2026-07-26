# Runbook: deploying

## Routine deploy

On the host:

```bash
cd ${DATA_ROOT}/app
git pull
bash scripts/deploy.sh <stack>
bash scripts/deploy.sh verify <stack>
```

`deploy.sh` takes a pre-deploy volume backup automatically. Skip it with
`--no-backup` when you are iterating on something stateless.

## Config-only change

Changing `.env` or a `.tmpl` needs no image pull:

```bash
bash scripts/render.sh
bash scripts/ops.sh restart <stack>
```

Traefik watches its dynamic config directory, so middleware changes apply
without a restart at all.

## Deploying your own service

Add `compose/docker-compose.<name>.yml`, joining the existing networks:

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

It is a deployable stack immediately — `bash scripts/deploy.sh myapp`.

To scrape it, add a job to
`config/observability/prometheus/prometheus.yml.tmpl` and redeploy
observability.

## Rollback

```bash
cd ${DATA_ROOT}/app
git checkout <previous-sha>
bash scripts/deploy.sh <stack>
```

If data is wrong too, restore the pre-deploy archive — see
[backup-restore.md](backup-restore.md).

## Automating with GitHub Actions

**This template ships CI only, no deploy workflow**, because a deploy job needs
several repository secrets configured and would fail on every fork by default.

If you want one, the shape is:

```yaml
# .github/workflows/deploy.yml — you must configure the secrets below
jobs:
  deploy:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4

      # Join the private network so the host is reachable.
      - uses: tailscale/github-action@v2
        with:
          oauth-client-id: ${{ secrets.TS_OAUTH_CLIENT_ID }}
          oauth-secret: ${{ secrets.TS_OAUTH_SECRET }}
          tags: tag:ci

      - name: Deploy over SSH
        run: |
          mkdir -p ~/.ssh
          echo "${{ secrets.SSH_PRIVATE_KEY }}" > ~/.ssh/key && chmod 600 ~/.ssh/key
          ssh -i ~/.ssh/key -o StrictHostKeyChecking=accept-new \
            deploy@${{ secrets.HOST }} \
            "cd ${{ secrets.DATA_ROOT }}/app && git fetch origin && \
             git reset --hard origin/main && bash scripts/deploy.sh edge"
```

Required secrets: `TS_OAUTH_CLIENT_ID`, `TS_OAUTH_SECRET`, `SSH_PRIVATE_KEY`,
`HOST`, `DATA_ROOT`. The age key is already on the host, so CI does not need it.

Prefer `git reset --hard origin/main` over `git pull` — a deploy should produce a
known state, not attempt a merge.
