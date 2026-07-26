#!/usr/bin/env bash
# Preflight — validate configuration before anything starts.
#
# Every failure names the offending variable and says how to fix it. Run this
# after editing .env and before the first deploy.
#
# Usage: preflight.sh [--skip-secrets]

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=_common.sh
source "$SCRIPT_DIR/_common.sh"

SKIP_SECRETS=false
[[ "${1:-}" == "--skip-secrets" ]] && SKIP_SECRETS=true

ERRORS=0
WARNINGS=0

fail() {
    echo -e "  ${RED}✗${NC} $1" >&2
    [[ -n "${2:-}" ]] && echo -e "      ${2}" >&2
    ERRORS=$((ERRORS + 1))
}

note() {
    echo -e "  ${YELLOW}!${NC} $1" >&2
    [[ -n "${2:-}" ]] && echo -e "      ${2}" >&2
    WARNINGS=$((WARNINGS + 1))
}

pass() { echo -e "  ${GREEN}✓${NC} $1" >&2; }

# Required, non-empty, and not left at its placeholder.
#
# Always returns 0. Failures are counted in ERRORS and reported together at the
# end — under `set -e` a non-zero return here would abort the whole run, so a
# user would fix one variable, re-run, and discover the next one.
require_var() {
    local name="$1" placeholder="${2:-}"
    local value="${!name:-}"

    if [[ -z "$value" ]]; then
        fail "$name is not set" "Set it in .env — see .env.example for what it does."
    elif [[ -n "$placeholder" && "$value" == "$placeholder" ]]; then
        fail "$name is still the example value ($placeholder)" \
             "Change it in .env to a value for your own deployment."
    else
        pass "$name"
    fi
    return 0
}

echo ""
echo "Preflight — $PROJECT_ROOT"
echo ""

# ---------------------------------------------------------------------------
echo "Tooling"
# ---------------------------------------------------------------------------
for cmd in docker envsubst; do
    if command -v "$cmd" >/dev/null 2>&1; then
        pass "$cmd"
    else
        fail "$cmd is not installed" "envsubst ships with gettext: brew install gettext"
    fi
done

if docker compose version >/dev/null 2>&1; then
    pass "docker compose"
else
    fail "docker compose plugin unavailable" "Install Docker Compose v2."
fi

if command -v sops >/dev/null 2>&1; then
    pass "sops"
else
    if [[ "$SKIP_SECRETS" == true ]]; then
        note "sops not installed (skipped)"
    else
        fail "sops is not installed" "brew install sops — or re-run with --skip-secrets"
    fi
fi

# ---------------------------------------------------------------------------
echo ""
echo "Configuration"
# ---------------------------------------------------------------------------
if [[ ! -f "$ENV_FILE" ]]; then
    fail "No .env file" "cp .env.example .env, then edit it."
    echo "" >&2
    echo -e "${RED}Preflight failed: $ERRORS error(s).${NC}" >&2
    exit 1
fi
pass ".env exists"

load_env

require_var PROJECT_NAME "homelab"
require_var BASE_DOMAIN "example.com"
require_var ACME_EMAIL "admin@example.com"
require_var DATA_ROOT

# PROJECT_NAME becomes a Docker network and volume name, so the character set
# matters — Docker rejects anything else.
if [[ -n "${PROJECT_NAME:-}" && ! "$PROJECT_NAME" =~ ^[a-z0-9][a-z0-9_-]*$ ]]; then
    fail "PROJECT_NAME '$PROJECT_NAME' is not a valid Docker resource name" \
         "Use lowercase letters, digits, hyphens and underscores; start with a letter or digit."
fi

if [[ -n "${BASE_DOMAIN:-}" && ! "$BASE_DOMAIN" =~ ^[a-zA-Z0-9]([a-zA-Z0-9.-]*[a-zA-Z0-9])?$ ]]; then
    fail "BASE_DOMAIN '$BASE_DOMAIN' is not a valid domain name" \
         "Use a bare domain such as example.com — no scheme, no trailing dot."
fi

if [[ -n "${ACME_EMAIL:-}" && "$ACME_EMAIL" != *@*.* ]]; then
    fail "ACME_EMAIL '$ACME_EMAIL' is not a valid email address" \
         "Let's Encrypt sends expiry notices here."
fi

if [[ -n "${DATA_ROOT:-}" && "$DATA_ROOT" != /* ]]; then
    fail "DATA_ROOT '$DATA_ROOT' is not an absolute path" "Use a path such as /opt/${PROJECT_NAME:-homelab}."
fi

# ---------------------------------------------------------------------------
echo ""
echo "TLS"
# ---------------------------------------------------------------------------
case "${ACME_CA_SERVER:-}" in
    *acme-staging-v02*)
        note "ACME_CA_SERVER is Let's Encrypt STAGING" \
             "Certificates will not be trusted by browsers. Expected while testing."
        ;;
    *acme-v02.api.letsencrypt.org*)
        pass "ACME_CA_SERVER is Let's Encrypt production"
        ;;
    "")
        fail "ACME_CA_SERVER is not set" "Leave the default in .env.example to use staging."
        ;;
    *)
        note "ACME_CA_SERVER is a non-Let's-Encrypt directory: $ACME_CA_SERVER"
        ;;
esac

if [[ "${PRIVATE_ADMIN_ENABLED:-false}" == "true" && -z "${ACME_DNS_PROVIDER:-}" ]]; then
    note "PRIVATE_ADMIN_ENABLED=true but ACME_DNS_PROVIDER is empty" \
         "Admin hostnames on a private address cannot pass an HTTP-01 challenge, so they will not get certificates. Set a DNS-01 provider — see docs/reference/tls.md."
fi

if [[ -n "${ACME_DNS_PROVIDER:-}" ]]; then
    pass "ACME_DNS_PROVIDER=$ACME_DNS_PROVIDER"
fi

# ---------------------------------------------------------------------------
echo ""
echo "Private admin network"
# ---------------------------------------------------------------------------
if [[ "${PRIVATE_ADMIN_ENABLED:-false}" == "true" ]]; then
    if [[ -z "${ADMIN_ALLOWED_CIDRS:-}" ]]; then
        fail "PRIVATE_ADMIN_ENABLED=true but ADMIN_ALLOWED_CIDRS is empty" \
             "An empty allowlist would block every request to admin routes."
    else
        IFS=',' read -ra cidrs <<< "$ADMIN_ALLOWED_CIDRS"
        for cidr in "${cidrs[@]}"; do
            cidr="${cidr// /}"
            if [[ ! "$cidr" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}/[0-9]{1,2}$ ]]; then
                fail "ADMIN_ALLOWED_CIDRS contains '$cidr', which is not a valid IPv4 CIDR" \
                     "Use a form such as 100.64.0.0/10."
            fi
        done
        [[ $ERRORS -eq 0 ]] && pass "ADMIN_ALLOWED_CIDRS=$ADMIN_ALLOWED_CIDRS"
    fi
else
    pass "PRIVATE_ADMIN_ENABLED=false (admin routes are public)"
    note "Admin surfaces will be reachable from the internet, protected only by the Traefik dashboard's basic auth" \
         "Consider setting PRIVATE_ADMIN_ENABLED=true. See docs/reference/private-network.md."
fi

# ---------------------------------------------------------------------------
echo ""
echo "Host ports"
# ---------------------------------------------------------------------------
# Traefik binds these on the host. If something already has them, the deploy
# fails with "Bind for 0.0.0.0:8080 failed: port is already allocated" from
# Docker, which says nothing about which of your stacks is responsible. Catch
# it here instead, before anything is created.
port_free() {
    python3 - "$1" <<'PY' 2>/dev/null
import socket, sys
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
try:
    s.bind(("0.0.0.0", int(sys.argv[1])))
except OSError:
    sys.exit(1)
finally:
    s.close()
PY
}

for _spec in "HTTP_PORT:${HTTP_PORT:-80}" "HTTPS_PORT:${HTTPS_PORT:-443}"; do
    _name="${_spec%%:*}"; _port="${_spec##*:}"
    if [[ -z "$_port" ]]; then
        fail "$_name is not set"
    elif port_free "$_port"; then
        pass "$_name=$_port is free"
    else
        # shellcheck disable=SC2016  # Go template braces, not a shell expansion
        _fmt='{{.Names}}\t{{.Ports}}'
        _holder="$(docker ps --format "$_fmt" 2>/dev/null | grep ":${_port}->" | cut -f1 | head -1)"
        if [[ "$_holder" == "${PROJECT_NAME}-"* ]]; then
            # Our own stack is already up. Re-running preflight against a
            # running deployment is normal; do not report it as a clash.
            pass "$_name=$_port is held by this deployment ('$_holder') — already running"
        else
            fail "$_name=$_port is already in use${_holder:+ by container $_holder}" \
                 "Stop whatever holds it, or set $_name to a free port in .env."
        fi
    fi
done

# ---------------------------------------------------------------------------
echo ""
echo "Secrets"
# ---------------------------------------------------------------------------
if [[ "$SKIP_SECRETS" == true ]]; then
    note "Secrets checks skipped (--skip-secrets)"
else
    if [[ ! -f "$SECRETS_FILE" ]]; then
        fail "No encrypted secrets file at $SECRETS_FILE" \
             "Run: bash scripts/secrets.sh init — then follow the printed steps."
    elif [[ ! -f "${SOPS_AGE_KEY_FILE:-$PROJECT_ROOT/secrets/keys/age.key}" ]]; then
        fail "No age private key at ${SOPS_AGE_KEY_FILE:-$PROJECT_ROOT/secrets/keys/age.key}" \
             "Run: bash scripts/secrets.sh init"
    else
        export SOPS_AGE_KEY_FILE="${SOPS_AGE_KEY_FILE:-$PROJECT_ROOT/secrets/keys/age.key}"
        if ! sops -d "$SECRETS_FILE" >/dev/null 2>&1; then
            fail "Cannot decrypt $SECRETS_FILE" \
                 "The age key does not match the file's recipients. Check .sops.yaml."
        else
            pass "Secrets decrypt"

            decrypted="$(sops -d "$SECRETS_FILE" 2>/dev/null)"
            for key in TRAEFIK_ADMIN_PASSWORD_HASH GRAFANA_ADMIN_PASSWORD; do
                value="$(printf '%s\n' "$decrypted" | grep "^${key}=" | cut -d= -f2- || true)"
                if [[ -z "$value" ]]; then
                    fail "$key is missing from $SECRETS_FILE"
                elif [[ "$value" == REPLACE_WITH_* ]]; then
                    fail "$key is still a placeholder" "Run: bash scripts/secrets.sh update $key '<value>'"
                else
                    pass "$key"
                fi
            done

            if [[ "${TAILSCALE_ENABLED:-false}" == "true" ]]; then
                value="$(printf '%s\n' "$decrypted" | grep '^TAILSCALE_AUTH_KEY=' | cut -d= -f2- || true)"
                if [[ -z "$value" ]]; then
                    fail "TAILSCALE_ENABLED=true but TAILSCALE_AUTH_KEY is empty in secrets" \
                         "Generate one in the Tailscale admin console, then: bash scripts/secrets.sh update TAILSCALE_AUTH_KEY '<key>'"
                else
                    pass "TAILSCALE_AUTH_KEY"
                fi
            fi
            unset decrypted
        fi
    fi
fi

# ---------------------------------------------------------------------------
echo ""
echo "Compose"
# ---------------------------------------------------------------------------
stacks="$(list_stacks)"
if [[ -z "$stacks" ]]; then
    fail "No stacks found in $COMPOSE_DIR" "Expected files named docker-compose.<stack>.yml."
else
    while read -r stack; do
        [[ -n "$stack" ]] || continue
        mapfile -t args < <(stack_compose_args "$stack")
        if err="$(docker compose "${args[@]}" config 2>&1 >/dev/null)"; then
            pass "docker compose config: $stack"
        else
            fail "docker compose config failed for $stack" "$err"
        fi
    done <<< "$stacks"
fi

# ---------------------------------------------------------------------------
echo ""
if [[ $ERRORS -gt 0 ]]; then
    echo -e "${RED}${BOLD}Preflight failed: $ERRORS error(s), $WARNINGS warning(s).${NC}" >&2
    echo "" >&2
    exit 1
fi

if [[ $WARNINGS -gt 0 ]]; then
    echo -e "${GREEN}${BOLD}Preflight passed${NC} with $WARNINGS warning(s)." >&2
else
    echo -e "${GREEN}${BOLD}Preflight passed.${NC}" >&2
fi
echo "" >&2
