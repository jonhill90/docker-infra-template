#!/usr/bin/env bash
# Render *.tmpl config files with values from .env.
#
# Two config formats cannot do variable substitution themselves — Traefik's
# dynamic YAML and Prometheus' scrape config — so they are templates rendered
# into a gitignored `rendered/` directory next to their source. Everything else
# uses native compose ${VAR} substitution and needs no rendering.
#
# Idempotent: safe to run before every deploy, and scripts/deploy.sh does.
#
# Usage: render.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=_common.sh
source "$SCRIPT_DIR/_common.sh"

require_command envsubst
load_env

# Turn "10.0.0.0/8, 100.64.0.0/10" into an indented YAML sequence. Doing this
# here keeps the template readable and the .env format a plain list.
build_cidr_yaml() {
    local raw="${ADMIN_ALLOWED_CIDRS:-}" cidr out=""
    IFS=',' read -ra parts <<< "$raw"
    for cidr in "${parts[@]}"; do
        cidr="${cidr// /}"
        [[ -n "$cidr" ]] || continue
        out+="          - \"${cidr}\""$'\n'
    done
    # An empty sourceRange would be invalid YAML for Traefik, and a middleware
    # that allows nothing is a confusing way to fail. Refuse instead.
    if [[ -z "$out" ]]; then
        die "ADMIN_ALLOWED_CIDRS is empty — the admin allowlist would block every request. Set it in .env."
    fi
    printf '%s' "${out%$'\n'}"
}

ADMIN_ALLOWED_CIDRS_YAML="$(build_cidr_yaml)"
export ADMIN_ALLOWED_CIDRS_YAML

# Render one template, substituting only the variables we name. envsubst with
# an explicit list leaves anything else alone — important because these files
# contain $labels and $value from Prometheus and Grafana templating, which must
# survive untouched.
render() {
    local src="$1" dest="$2" vars="$3"
    mkdir -p "$(dirname "$dest")"
    # shellcheck disable=SC2016  # $vars is an envsubst variable list, not an expansion
    envsubst "$vars" < "$src" > "$dest"
    echo "  rendered $(basename "$dest")"
}

echo "Rendering config from $ENV_FILE"

# The single-quoted arguments below are envsubst's "substitute only these"
# lists. They are passed through literally and must NOT expand here.
# shellcheck disable=SC2016
render "$PROJECT_ROOT/config/edge/dynamic/middlewares.yml.tmpl" \
       "$PROJECT_ROOT/config/edge/dynamic/rendered/middlewares.yml" \
       '${ADMIN_ALLOWED_CIDRS_YAML}'

# shellcheck disable=SC2016
render "$PROJECT_ROOT/config/observability/prometheus/prometheus.yml.tmpl" \
       "$PROJECT_ROOT/config/observability/prometheus/rendered/prometheus.yml" \
       '${PROJECT_NAME}'

success "Render complete."
