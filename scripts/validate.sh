#!/usr/bin/env bash
# Static validation. No Docker daemon state is required beyond `compose config`,
# so this runs in CI as well as locally.
#
# Usage: validate.sh [all|compose|env|render]

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=_common.sh
source "$SCRIPT_DIR/_common.sh"

FAILURES=0
ok()  { echo -e "  ${GREEN}✓${NC} $*"; }
bad() { echo -e "  ${RED}✗${NC} $*"; FAILURES=$((FAILURES + 1)); }

# CI has no .env, so fall back to the example. That is the point: the example
# must always be a working configuration.
ensure_env() {
    if [[ ! -f "$ENV_FILE" ]]; then
        info "No .env — validating against .env.example"
        ENV_FILE="$PROJECT_ROOT/.env.example"
    fi
    # Exported so render.sh, which runs as a child process, uses the same file.
    export ENV_FILE
    load_env
    # Values that normally come from the encrypted secrets file.
    export GRAFANA_ADMIN_PASSWORD="${GRAFANA_ADMIN_PASSWORD:-validation-placeholder}"
}

cmd_compose() {
    echo "Compose"
    local stack
    while read -r stack; do
        [[ -n "$stack" ]] || continue
        mapfile -t args < <(stack_compose_args "$stack")
        if err="$(docker compose "${args[@]}" config 2>&1 >/dev/null)"; then
            ok "$stack"
        else
            bad "$stack — $err"
        fi
    done < <(list_stacks)

    # Every stack must declare the shared networks external — see
    # ensure_networks() in deploy.sh for why.
    local file
    while read -r stack; do
        [[ -n "$stack" ]] || continue
        file="$(stack_compose_file "$stack")"
        if grep -q 'external: true' "$file"; then
            ok "$stack declares networks external"
        else
            bad "$stack does not declare its networks external — stack order would become significant"
        fi
    done < <(list_stacks)

    # Every overlay must also parse when layered onto its stack.
    local overlay base name
    for overlay in "$COMPOSE_DIR"/overlays/*.yml; do
        [[ -e "$overlay" ]] || continue
        name="$(basename "$overlay" .yml)"
        base="${name##*.}"
        if ! stack_exists "$base"; then
            bad "overlay $name targets unknown stack '$base'"
            continue
        fi
        if err="$(docker compose -f "$(stack_compose_file "$base")" -f "$overlay" config 2>&1 >/dev/null)"; then
            ok "overlay $name"
        else
            bad "overlay $name — $err"
        fi
    done
}

cmd_env() {
    echo ""
    echo "Configuration surface"
    if python3 "$SCRIPT_DIR/checks/check_env_surface.py"; then
        ok "every compose variable is documented"
    else
        bad "configuration surface drift (see above)"
    fi
}

cmd_render() {
    echo ""
    echo "Render"
    if bash "$SCRIPT_DIR/render.sh" >/dev/null 2>&1; then
        ok "templates render"
    else
        bad "render.sh failed"
        return
    fi
    local f
    for f in "$PROJECT_ROOT/config/edge/dynamic/rendered/middlewares.yml" \
             "$PROJECT_ROOT/config/observability/prometheus/rendered/prometheus.yml"; do
        if python3 -c "import sys,yaml; yaml.safe_load(open(sys.argv[1]))" "$f" 2>/dev/null; then
            ok "$(basename "$f") is valid YAML"
        elif python3 -c "import yaml" 2>/dev/null; then
            bad "$(basename "$f") is not valid YAML"
        else
            echo -e "  ${YELLOW}–${NC} PyYAML not installed, skipping YAML parse of $(basename "$f")"
        fi
    done
    # A rendered file still containing ${...} means a variable was missed.
    # Comments are excluded: the file headers document the syntax literally.
    for f in "$PROJECT_ROOT/config/edge/dynamic/rendered/middlewares.yml" \
             "$PROJECT_ROOT/config/observability/prometheus/rendered/prometheus.yml"; do
        # shellcheck disable=SC2016  # matching a literal ${ in the output
        if grep -v '^[[:space:]]*#' "$f" 2>/dev/null | grep -q '\${'; then
            bad "$(basename "$f") still contains an unsubstituted \${...}"
        else
            ok "$(basename "$f") fully substituted"
        fi
    done
}

main() {
    local cmd="${1:-all}"
    ensure_env
    echo ""
    case "$cmd" in
        compose) cmd_compose ;;
        env)     cmd_env ;;
        render)  cmd_render ;;
        all)     cmd_compose; cmd_env; cmd_render ;;
        help|--help|-h)
            echo "Usage: validate.sh [all|compose|env|render]"; exit 0 ;;
        *) die "Unknown command: $cmd" ;;
    esac

    echo ""
    if [[ $FAILURES -gt 0 ]]; then
        echo -e "${RED}${BOLD}Validation failed: $FAILURES problem(s).${NC}"
        exit 1
    fi
    echo -e "${GREEN}${BOLD}Validation passed.${NC}"
}

main "$@"
