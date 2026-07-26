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
  down [stack]          Stop and remove containers and networks. Volumes are KEPT.
  reset [stack]         down, then DELETE this project's volumes (destructive, prompts)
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


# Stop a stack (or all of them) and remove the shared networks.
#
# VOLUMES ARE NEVER TOUCHED HERE. `docker compose down` takes -v to remove
# them, and the whole point of this command is that it does not. Losing a
# Grafana database or a Let's Encrypt account key to a routine "stop the stack"
# is the kind of mistake that only has to happen once. Deleting volumes is a
# separate, explicitly-named command that asks first.
cmd_down() {
    local target="${1:-all}" stacks
    if [[ "$target" == "all" ]]; then
        stacks="$(list_stacks)"
    else
        stack_exists "$target" || die "Unknown stack: $target"
        stacks="$target"
    fi

    local stack
    while read -r stack; do
        [[ -n "$stack" ]] || continue
        mapfile -t compose_args < <(stack_compose_args "$stack")
        mapfile -t profile_args < <(stack_profile_args "$stack")
        info "Stopping $stack..."
        docker compose -p "$(compose_project "$stack")" \
            "${profile_args[@]}" "${compose_args[@]}" \
            down --remove-orphans 2>/dev/null || true
    done <<< "$stacks"

    # Only remove the shared networks on a full teardown — dropping them while
    # another stack is still up would strand it.
    [[ "$target" == "all" ]] && remove_networks

    # Suppressed when reset calls us, since it is about to delete them and
    # saying they were kept would flatly contradict the next line.
    if [[ "${DOWN_QUIET:-false}" != "true" ]]; then
        success "Down. Volumes were kept — use 'ops.sh reset' to delete them."
    fi
}

# Remove the shared networks, but only when nothing else is using them.
#
# scripts/deploy.sh creates these, so this is the matching half. Docker refuses
# to remove an in-use network; swallowing that error would make a shared
# network look deliberately left behind. Report it instead.
remove_networks() {
    local net attached
    for net in "$EDGE_NETWORK" "$INTERNAL_NETWORK"; do
        attached="$(docker network inspect "$net" --format '{{len .Containers}}' 2>/dev/null || echo "")"
        if [[ -z "$attached" ]]; then
            continue                      # does not exist; nothing to do
        elif [[ "$attached" == "0" ]]; then
            docker network rm "$net" >/dev/null 2>&1 && echo "  removed $net"
        else
            warn "Left $net in place — $attached container(s) still attached." \
                 "Something outside this project is using it."
        fi
    done
}

# Delete this project's volumes. Destructive and irreversible.
cmd_reset() {
    local target="${1:-all}"
    local vols
    vols="$(docker volume ls -q 2>/dev/null | grep -E "^${PROJECT_NAME}_" || true)"

    if [[ -z "$vols" ]]; then
        cmd_down "$target"
        info "No volumes found for project '${PROJECT_NAME}'."
        return 0
    fi

    echo ""
    warn "This DELETES the following volumes. There is no undo:"
    # shellcheck disable=SC2086  # deliberate word split: one line per volume
    printf '  %s\n' $vols
    echo ""
    echo "Back them up first with: bash scripts/backup.sh backup all"
    echo ""
    read -r -p "Type the project name (${PROJECT_NAME}) to confirm: " reply
    [[ "$reply" == "$PROJECT_NAME" ]] || die "Aborted — nothing was deleted."

    DOWN_QUIET=true cmd_down "$target"

    # shellcheck disable=SC2086  # deliberate word split over the volume list
    docker volume rm $vols >/dev/null 2>&1 || true
    local left
    left="$(docker volume ls -q 2>/dev/null | grep -cE "^${PROJECT_NAME}_" || true)"
    if [[ "${left:-0}" -gt 0 ]]; then
        warn "$left volume(s) could not be removed — something may still be attached."
    else
        success "Volumes deleted."
    fi
}

main() {
    [[ $# -ge 1 ]] || { usage; exit 1; }
    local cmd="$1"; shift
    case "$cmd" in
        health)         cmd_health "$@" ;;
        ps)             cmd_ps "$@" ;;
        logs)           cmd_logs "$@" ;;
        restart)        cmd_restart "$@" ;;
        down)           cmd_down "$@" ;;
        reset)          cmd_reset "$@" ;;
        help|--help|-h) usage ;;
        *)              echo "Unknown command: $cmd" >&2; usage; exit 1 ;;
    esac
}

main "$@"
