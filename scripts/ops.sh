#!/usr/bin/env bash
# Day-to-day operations.
#
# `health` checks only what this template actually ships — container state,
# Traefik's own API, and Prometheus scrape targets — plus any endpoints you
# list in HEALTH_ENDPOINTS. No hostname is hardcoded.
#
# Usage: ops.sh health
#        ops.sh ps
#        ops.sh logs <container> [lines]
#        ops.sh restart <stack>

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=_common.sh
source "$SCRIPT_DIR/_common.sh"

load_env

usage() {
    cat <<EOF
Operations.

Usage: ops.sh <command> [args]

Commands:
  health                Container health, Traefik routing, Prometheus targets
  ps                    Containers belonging to this project
  logs <container> [n]  Tail a container's logs (default 50 lines)
  restart <stack>       Restart a stack in place
  help                  Show this message
EOF
}

FAILURES=0

# Count occurrences of a pattern.
#
# `set -o pipefail` makes a pipeline fail when grep matches nothing, which is
# the SUCCESS case here (zero targets down). Swallow that specific exit.
count_matches() {
    local haystack="$1" needle="$2"
    printf '%s' "$haystack" | grep -o -- "$needle" | wc -l | tr -d ' ' || true
}

ok()   { echo -e "  ${GREEN}✓${NC} $*"; }
bad()  { echo -e "  ${RED}✗${NC} $*"; FAILURES=$((FAILURES + 1)); }
skip() { echo -e "  ${YELLOW}–${NC} $*"; }

cmd_health() {
    echo ""
    echo "Health — project '$PROJECT_NAME'"
    echo ""

    # --- Containers --------------------------------------------------------
    echo "Containers"
    local found=0 name state health
    while read -r name; do
        [[ -n "$name" ]] || continue
        found=1
        state="$(docker inspect --format '{{.State.Status}}' "$name" 2>/dev/null || echo unknown)"
        health="$(docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$name" 2>/dev/null || echo none)"
        if [[ "$state" != "running" ]]; then
            bad "$name — $state"
        elif [[ "$health" == "unhealthy" || "$health" == "starting" ]]; then
            bad "$name — running (health: $health)"
        else
            ok "$name — running${health:+ (health: $health)}"
        fi
    done < <(docker ps -a --filter "name=^${PROJECT_NAME}-" --format '{{.Names}}' | sort)
    [[ $found -eq 1 ]] || skip "No containers found — nothing deployed yet"

    # --- Traefik -----------------------------------------------------------
    echo ""
    echo "Traefik"
    local traefik="${PROJECT_NAME}-traefik"
    if docker ps --format '{{.Names}}' | grep -qx "$traefik"; then
        if docker exec "$traefik" traefik healthcheck --ping >/dev/null 2>&1; then
            ok "ping"
        else
            bad "ping failed"
        fi
        local routers
        routers="$(docker exec "$traefik" wget -qO- http://localhost:8080/api/http/routers 2>/dev/null || true)"
        if [[ -n "$routers" ]]; then
            ok "$(count_matches "$routers" '"name"') router(s) configured"
        else
            skip "router API not reachable (the dashboard entrypoint is not published)"
        fi
    else
        skip "not running"
    fi

    # --- Prometheus --------------------------------------------------------
    echo ""
    echo "Prometheus targets"
    local prom="${PROJECT_NAME}-prometheus"
    if docker ps --format '{{.Names}}' | grep -qx "$prom"; then
        local targets
        targets="$(docker exec "$prom" wget -qO- 'http://localhost:9090/api/v1/targets?state=any' 2>/dev/null || true)"
        if [[ -z "$targets" ]]; then
            bad "targets API unreachable"
        else
            local up down
            up="$(count_matches "$targets" '"health":"up"')"
            down="$(count_matches "$targets" '"health":"down"')"
            if [[ "$down" -eq 0 ]]; then
                ok "$up up, $down down"
            else
                bad "$up up, $down down"
            fi
        fi
    else
        skip "not running"
    fi

    # --- User-supplied endpoints -------------------------------------------
    echo ""
    echo "Configured endpoints"
    if [[ -z "${HEALTH_ENDPOINTS:-}" ]]; then
        skip "none set (HEALTH_ENDPOINTS in .env)"
    else
        local url code
        IFS=',' read -ra urls <<< "$HEALTH_ENDPOINTS"
        for url in "${urls[@]}"; do
            url="${url// /}"
            [[ -n "$url" ]] || continue
            code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 "$url" || echo 000)"
            if [[ "$code" == "200" ]]; then
                ok "$url ($code)"
            else
                bad "$url ($code)"
            fi
        done
    fi

    echo ""
    if [[ $FAILURES -gt 0 ]]; then
        echo -e "${RED}${BOLD}$FAILURES check(s) failed.${NC}"
        exit 1
    fi
    echo -e "${GREEN}${BOLD}All checks passed.${NC}"
}

cmd_ps() {
    docker ps -a --filter "name=^${PROJECT_NAME}-" \
        --format 'table {{.Names}}\t{{.Status}}\t{{.Ports}}'
}

cmd_logs() {
    local container="${1:-}" lines="${2:-50}"
    [[ -n "$container" ]] || die "Usage: ops.sh logs <container> [lines]"
    # Accept either the bare name or the prefixed one.
    docker ps -a --format '{{.Names}}' | grep -qx "$container" \
        || container="${PROJECT_NAME}-${container}"
    docker logs --tail "$lines" -f "$container"
}

cmd_restart() {
    local stack="${1:-}"
    [[ -n "$stack" ]] || die "Usage: ops.sh restart <stack>"
    stack_exists "$stack" || die "Unknown stack: $stack"
    mapfile -t compose_args < <(stack_compose_args "$stack")
    docker compose -p "$(compose_project "$stack")" "${compose_args[@]}" restart
}

main() {
    [[ $# -ge 1 ]] || { usage; exit 1; }
    local cmd="$1"; shift
    case "$cmd" in
        health)         cmd_health "$@" ;;
        ps)             cmd_ps "$@" ;;
        logs)           cmd_logs "$@" ;;
        restart)        cmd_restart "$@" ;;
        help|--help|-h) usage ;;
        *)              echo "Unknown command: $cmd" >&2; usage; exit 1 ;;
    esac
}

main "$@"
