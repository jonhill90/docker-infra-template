# TLS and certificates

Two challenge types, because one does not cover both cases.

| | HTTP-01 | DNS-01 |
|---|---|---|
| Credentials needed | none | DNS provider API token |
| Works for public hostnames | yes | yes |
| Works for private hostnames | **no** | yes |
| Wildcard certificates | no | yes |
| Resolver name | `letsencrypt` | `letsencryptdns` |

**HTTP-01 is the default** and needs nothing configured. Let's Encrypt connects
to your host on port 80 to answer the challenge.

**DNS-01 is required, not preferred, for private hostnames.** If
`grafana.example.com` resolves to `100.x.x.x`, Let's Encrypt cannot reach it, so
HTTP-01 can never succeed. The challenge is answered by publishing a DNS TXT
record instead, which works regardless of reachability. This is why enabling
`PRIVATE_ADMIN_ENABLED` without `ACME_DNS_PROVIDER` produces a preflight
warning.

---

## Staging first

`ACME_CA_SERVER` defaults to Let's Encrypt **staging**. Staging certificates are
untrusted by browsers — that is expected and correct while you are verifying.

Production has a rate limit of **50 certificates per registered domain per
week**, and a misconfigured first run can exhaust it. Switch only once staging
issues cleanly:

```bash
ACME_CA_SERVER=https://acme-v02.api.letsencrypt.org/directory
```

Then force a re-issue, because the staging certificates are cached in the
volume:

```bash
docker volume rm ${PROJECT_NAME}_traefik-certs
bash scripts/deploy.sh edge
```

---

## Enabling DNS-01

1. Pick your provider's code from the
   [lego provider list](https://go-acme.github.io/lego/dns/) and set it:

   ```bash
   ACME_DNS_PROVIDER=cloudflare
   ```

2. Put the provider's credentials in the **encrypted secrets file**, not `.env`.
   The variable names are lego's, and must match exactly:

   ```bash
   bash scripts/secrets.sh update CF_DNS_API_TOKEN 'your-scoped-token'
   ```

3. Redeploy. `scripts/deploy.sh` layers in `compose/overlays/dns-01.edge.yml`
   automatically whenever `ACME_DNS_PROVIDER` is non-empty, and injects the
   credentials via `sops exec-env` so they never touch disk.

   ```bash
   bash scripts/deploy.sh edge
   ```

Common providers and their variables:

| Provider | `ACME_DNS_PROVIDER` | Credentials |
|---|---|---|
| Cloudflare | `cloudflare` | `CF_DNS_API_TOKEN` (scoped token with Zone:DNS:Edit) |
| Route53 | `route53` | `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`, `AWS_REGION` |
| DigitalOcean | `digitalocean` | `DO_AUTH_TOKEN` |

Use a scoped token limited to the one zone. A global API key in your
infrastructure's secret store is a much larger blast radius than the job needs.

---

## If your provider is not one of lego's

lego covers about a hundred providers. If yours is not among them — Hostinger,
for instance — use the **tier-2 sidecar**: a small service that speaks lego's
`httpreq` protocol and talks to your provider's API.

```bash
# .env
ACME_DNS_PROVIDER=httpreq          # lego's generic HTTP provider
DNS_HTTPREQ_DRIVER=hostinger       # which provider the sidecar talks to
```

```bash
bash scripts/secrets.sh update HOSTINGER_API_KEY 'your-token'
bash scripts/deploy.sh edge
```

`scripts/deploy.sh` layers in `compose/overlays/dns-httpreq.edge.yml`
automatically. The sidecar joins the edge network, publishes no ports, and is
reachable only from Traefik.

### How it works

```
Traefik ──POST /present {fqdn,value}──▶ dns-httpreq ──▶ your DNS provider's API
        ──POST /cleanup ─────────────▶
```

Traefik hands over the challenge; the sidecar turns the FQDN into a
zone-relative record name and asks the driver to publish it.

### What it will refuse to do

The sidecar holds a credential that can usually edit **every** domain on your
account, so it constrains itself: a challenge for a name outside `BASE_DOMAIN`
is rejected with a 400 and no provider call is made. Widening that blast radius
requires changing `BASE_DOMAIN`, not crafting a request.

Optionally require basic auth between Traefik and the sidecar by setting
`HTTPREQ_USERNAME` and `HTTPREQ_PASSWORD` in the encrypted secrets. Both or
neither — the service refuses to start with only one, since that would leave
the endpoint open while looking configured.

### Available drivers

| `DNS_HTTPREQ_DRIVER` | Provider | Credentials |
|---|---|---|
| `hostinger` | Hostinger | `HOSTINGER_API_KEY` |
| `challtestsrv` | Pebble's test DNS server — **testing only** | none; refuses to run unless `ALLOW_TEST_DRIVER=true` |

### Adding a driver

Create `services/dns-httpreq/drivers/<name>.py` subclassing `Driver`, implement
`set_txt` and `delete_txt`, and register it in `drivers/__init__.py`. Roughly
forty lines — everything else (the wire protocol, zone arithmetic, tracking
which challenges are outstanding) is already handled.

`set_txt` receives the **complete** desired set of values for a name, not one
value, because a certificate covering both `example.com` and `*.example.com`
puts two challenges at the same record. Replace rather than append.

### Verifying it

```bash
bash scripts/verify-dns-httpreq.sh
```

Runs the unit tests, then issues a real certificate over DNS-01 through the
sidecar using Pebble (Let's Encrypt's test ACME server) — offline, with no
domain and no credentials.

## Verifying

```bash
# Which certificates Traefik holds
docker exec ${PROJECT_NAME}-traefik cat /letsencrypt/acme.json | jq '.letsencrypt.Certificates[].domain'

# What a client actually gets
echo | openssl s_client -connect example.com:443 -servername example.com 2>/dev/null \
  | openssl x509 -noout -issuer -subject -dates
```

An issuer containing `(STAGING)` means you are still on the staging directory.

---

## Troubleshooting

**Certificate not issued, HTTP-01.** Port 80 must be reachable from the
internet — the redirect to HTTPS does not prevent the challenge, Traefik handles
it before redirecting. Check DNS actually points at this host, and that
`PUBLIC_ALLOWED_PORTS` includes `80/tcp`.

**Certificate not issued, DNS-01.** Check the credential is present and correctly
named (`bash scripts/secrets.sh view`), then watch the logs:

```bash
bash scripts/ops.sh logs traefik | grep -i acme
```

Raise `ACME_DNS_DELAY` if the provider is slow to publish.

**Rate limited.** Wait, and move back to staging while you debug. The limit is
per registered domain, and it counts failures.
