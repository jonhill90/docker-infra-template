# Private admin network

With `PRIVATE_ADMIN_ENABLED=true`, admin surfaces — the Traefik dashboard,
Portainer and Grafana — are gated by a source-IP allowlist and are never
reachable from the public internet.

The base stack works with no private network at all. You just get public
services only, and the admin surfaces are protected by basic auth alone.

## Not Tailscale-specific

The mechanism is a CIDR allowlist. `ADMIN_ALLOWED_CIDRS` defaults to
`100.64.0.0/10`, the Tailscale CGNAT range, because that is the implementation
this template tests. Anything that gives you a stable source range works
identically:

| Approach | `ADMIN_ALLOWED_CIDRS` |
|---|---|
| Tailscale | `100.64.0.0/10` |
| WireGuard | your tunnel subnet, e.g. `10.8.0.0/24` |
| Corporate VPN | the VPN's egress range |
| Bastion host | the bastion's address, e.g. `203.0.113.5/32` |
| Office IP | your static address `/32` |

Only `TAILSCALE_ENABLED` installs Tailscale. `PRIVATE_ADMIN_ENABLED` is
independent, and applies whatever CIDRs you give it.

## What it does

Two things, in different layers:

1. **Traefik.** The `admin-allowlist` middleware is attached to admin routers by
   `compose/overlays/private-admin.*.yml`. Requests from outside the allowlist
   get a 403.
2. **SSH.** Bootstrap playbook 04 restricts SSH to the same CIDRs via firewalld
   and removes public SSH.

Admin hostnames also switch to the DNS-01 certificate resolver, because a
private address cannot satisfy an HTTP-01 challenge. See [tls.md](tls.md).

## The lockout guard

Restricting SSH to a network you are not on locks you out permanently — a
rebuild is the only recovery.

Playbook 04 therefore restricts SSH **only when a private network is confirmed
up**, meaning `TAILSCALE_ENABLED=true` and the join succeeded. Otherwise it
hardens SSH (key-only, no root login, fail2ban) and prints why it left the
firewall alone.

If you bring your own VPN, the playbook will not restrict SSH for you. Do it
yourself once you have verified you can reach the host over the private path:

```bash
sudo firewall-cmd --permanent --add-rich-rule='rule family="ipv4" source address="10.8.0.0/24" service name="ssh" accept'
sudo firewall-cmd --permanent --remove-service=ssh
sudo firewall-cmd --reload
```

Keep a second session open while you do this.

## Enabling it

```bash
PRIVATE_ADMIN_ENABLED=true
ADMIN_ALLOWED_CIDRS=100.64.0.0/10
TAILSCALE_ENABLED=true
ACME_DNS_PROVIDER=cloudflare        # required — see tls.md
```

```bash
bash scripts/secrets.sh update TAILSCALE_AUTH_KEY 'tskey-auth-...'
bash scripts/preflight.sh
bash scripts/bootstrap.sh <host>
bash scripts/deploy.sh edge
bash scripts/deploy.sh observability
```

Point the admin DNS records at the private address the bootstrap printed
(`PRIVATE_IP=...`, also saved to `${DATA_ROOT}/.private_ip`).

## Verifying

```bash
# From on-network: should be 200 or 401, not 403
curl -so /dev/null -w '%{http_code}\n' https://grafana.example.com

# From off-network: must be 403
curl -so /dev/null -w '%{http_code}\n' https://grafana.example.com
```

A 403 from on-network usually means the request reached Traefik from the Docker
bridge gateway rather than your real source address. Check the access log:

```bash
bash scripts/ops.sh logs traefik | grep grafana
```
