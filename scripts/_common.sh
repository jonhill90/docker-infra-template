#!/usr/bin/env bash
# Shared helpers. Source, do not execute:
#   source "$(dirname "${BASH_SOURCE[0]}")/_common.sh"

# Colors, suppressed when not writing to a terminal.
if [[ -t 2 ]]; then
    RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
    BLUE='\033[0;34m'; BOLD='\033[1m'; NC='\033[0m'
else
    RED=''; GREEN=''; YELLOW=''; BLUE=''; BOLD=''; NC=''
fi
# shellcheck disable=SC2034  # consumed by sourcing scripts
readonly RED GREEN YELLOW BLUE BOLD NC

COMMON_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$COMMON_DIR/.." && pwd)"
readonly COMMON_DIR PROJECT_ROOT

ENV_FILE="${ENV_FILE:-$PROJECT_ROOT/.env}"
SECRETS_FILE="${SECRETS_FILE:-$PROJECT_ROOT/secrets/secrets.enc.env}"
COMPOSE_DIR="$PROJECT_ROOT/compose"

# ---------------------------------------------------------------------------
# Output
# ---------------------------------------------------------------------------

die()     { echo -e "${RED}ERROR: $*${NC}" >&2; exit 1; }
warn()    { echo -e "${YELLOW}WARNING: $*${NC}" >&2; }
info()    { echo -e "${BLUE}$*${NC}" >&2; }
success() { echo -e "${GREEN}$*${NC}" >&2; }

# ---------------------------------------------------------------------------
# Prerequisites
# ---------------------------------------------------------------------------

require_file() {
    local file="$1" label="${2:-$1}"
    [[ -f "$file" ]] || die "$label not found: $file"
}

require_command() {
    local cmd="$1"
    command -v "$cmd" >/dev/null 2>&1 || die "$cmd is not installed"
}

# ---------------------------------------------------------------------------
# Configuration
# ---------------------------------------------------------------------------

# Load .env into the environment. Values already set in the environment win,
# so CI and one-off overrides work without editing the file.
load_env() {
    require_file "$ENV_FILE" "Configuration file (copy .env.example to .env)"
    set -a
    # shellcheck disable=SC1090  # path is a runtime value
    source "$ENV_FILE"
    set +a
    derive_env
}

# Values computed from other values, so a user never sets them twice.
derive_env() {
    export TAILSCALE_HOSTNAME="${TAILSCALE_HOSTNAME:-${PROJECT_NAME}-vps}"
    export EDGE_NETWORK="${PROJECT_NAME}_edge"
    export INTERNAL_NETWORK="${PROJECT_NAME}_internal"

    # Admin hostnames need DNS-01 when they resolve to a private address, since
    # an ACME server cannot reach them for HTTP-01. Pick the resolver that
    # actually exists rather than pointing routers at an undefined one.
    if [[ -n "${ACME_DNS_PROVIDER:-}" ]]; then
        export ADMIN_CERT_RESOLVER=letsencryptdns
    else
        export ADMIN_CERT_RESOLVER=letsencrypt
    fi
}

# ---------------------------------------------------------------------------
# Stacks
#
# Derived by globbing, never hardcoded — adding a stack means adding a file.
# ---------------------------------------------------------------------------

list_stacks() {
    local f name
    for f in "$COMPOSE_DIR"/docker-compose.*.yml; do
        [[ -e "$f" ]] || continue
        name="${f##*/docker-compose.}"
        echo "${name%.yml}"
    done
}

stack_compose_file() {
    echo "$COMPOSE_DIR/docker-compose.$1.yml"
}

stack_exists() {
    [[ -f "$(stack_compose_file "$1")" ]]
}

# Compose arguments for a stack: the stack file plus any overlays that the
# current configuration turns on.
# Overlays are named <overlay>.<stack>.yml so an overlay can only ever add to
# the stack it belongs to. A single private-admin.yml touching both Traefik and
# Grafana would inject a Grafana service into the edge stack.
add_overlay() {
    local overlay="$1" stack="$2"
    local path="$COMPOSE_DIR/overlays/${overlay}.${stack}.yml"
    [[ -f "$path" ]] && printf '%s\n' "$path"
}

stack_compose_args() {
    local stack="$1" overlay
    local args=(-f "$(stack_compose_file "$stack")")

    # DNS-01 resolver, only when a provider is configured. Without this the
    # base stack needs no DNS credentials at all.
    if [[ -n "${ACME_DNS_PROVIDER:-}" ]]; then
        while read -r overlay; do
            [[ -n "$overlay" ]] && args+=(-f "$overlay")
        done < <(add_overlay dns-01 "$stack")

        # Tier 2: providers lego has no driver for are served by our own
        # sidecar, which speaks lego's httpreq protocol.
        if [[ "${ACME_DNS_PROVIDER}" == "httpreq" ]]; then
            while read -r overlay; do
                [[ -n "$overlay" ]] && args+=(-f "$overlay")
            done < <(add_overlay dns-httpreq "$stack")
        fi
    fi

    if [[ "${PRIVATE_ADMIN_ENABLED:-false}" == "true" ]]; then
        while read -r overlay; do
            [[ -n "$overlay" ]] && args+=(-f "$overlay")
        done < <(add_overlay private-admin "$stack")
    fi

    printf '%s\n' "${args[@]}"
}

compose_project() {
    echo "${PROJECT_NAME}-$1"
}

# Profiles to activate for a stack, driven by the component toggles in .env.
stack_profile_args() {
    local stack="$1" args=()
    if [[ "$stack" == "edge" && "${PORTAINER_ENABLED:-true}" == "true" ]]; then
        args+=(--profile portainer)
    fi
    [[ ${#args[@]} -gt 0 ]] && printf '%s\n' "${args[@]}"
    return 0
}

# ---------------------------------------------------------------------------
# Secrets
# ---------------------------------------------------------------------------

# Point SOPS at the project's age key unless the caller already chose one.
ensure_age_key() {
    if [[ -z "${SOPS_AGE_KEY_FILE:-}" ]]; then
        export SOPS_AGE_KEY_FILE="$PROJECT_ROOT/secrets/keys/age.key"
    fi
    require_file "$SOPS_AGE_KEY_FILE" "Age key (run: bash scripts/secrets.sh init)"
}

# True when an encrypted secrets file exists and is decryptable.
#
# Falls back to the project's default key path rather than requiring the caller
# to have exported SOPS_AGE_KEY_FILE first — otherwise a perfectly good secrets
# file reads as unavailable purely because of call ordering.
secrets_available() {
    [[ -f "$SECRETS_FILE" ]] || return 1
    command -v sops >/dev/null 2>&1 || return 1

    local key="${SOPS_AGE_KEY_FILE:-$PROJECT_ROOT/secrets/keys/age.key}"
    [[ -f "$key" ]] || return 1

    SOPS_AGE_KEY_FILE="$key" sops -d "$SECRETS_FILE" >/dev/null 2>&1 || return 1
    export SOPS_AGE_KEY_FILE="$key"
}
