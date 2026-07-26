#!/usr/bin/env bash
# Run the Ansible bootstrap with configuration from .env and secrets.
#
# Exists so .env stays the single source of truth — group_vars reads these
# values from the environment rather than duplicating them.
#
# Usage: bootstrap.sh <host> [extra ansible-playbook args...]

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=_common.sh
source "$SCRIPT_DIR/_common.sh"

TARGET="${1:-}"
if [[ -z "$TARGET" ]]; then
    die "Usage: bootstrap.sh <host-or-ip> [ansible-playbook args...]

On the first run use the public IP and connect as root. After SSH lockdown,
use the private address the bootstrap printed."
fi
shift

require_command ansible-playbook
load_env

export TARGET_HOST="$TARGET"

# Tailscale needs its auth key, which lives in the encrypted secrets file.
# Pull just that one value rather than exporting everything.
if [[ "${TAILSCALE_ENABLED:-false}" == "true" ]]; then
    ensure_age_key
    if secrets_available; then
        TAILSCALE_AUTH_KEY="$(bash "$SCRIPT_DIR/secrets.sh" get TAILSCALE_AUTH_KEY 2>/dev/null || true)"
        export TAILSCALE_AUTH_KEY
        [[ -n "$TAILSCALE_AUTH_KEY" ]] \
            || die "TAILSCALE_ENABLED=true but TAILSCALE_AUTH_KEY is empty in $SECRETS_FILE"
    else
        die "TAILSCALE_ENABLED=true but secrets are not decryptable. Run: bash scripts/secrets.sh init"
    fi
fi

info "Bootstrapping $TARGET (project ${PROJECT_NAME})"
cd "$PROJECT_ROOT/bootstrap/ansible"
exec ansible-playbook -i inventory/hosts.yml playbooks/bootstrap.yml "$@"
