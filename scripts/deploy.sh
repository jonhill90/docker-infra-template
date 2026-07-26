#!/usr/bin/env bash
# Deploy a stack.
#
# The stack list is derived by globbing compose/docker-compose.*.yml — adding a
# stack means adding a file, not editing this script.
#
# Secrets are injected with `sops exec-env`, so decrypted values exist only as
# environment variables in the child process and never touch disk.
#
# Usage: deploy.sh <stack|all> [--no-backup]
#        deploy.sh list
#        deploy.sh verify <stack>

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=_common.sh
source "$SCRIPT_DIR/_common.sh"

usage() {
    cat <<EOF
Deploy a stack.

Usage: deploy.sh <command> [options]

Commands:
  <stack>          Deploy one stack
  all              Deploy every stack, networks first
  list             List available stacks
  verify <stack>   Check a deployed stack is healthy
  help             Show this message

Options:
  --no-backup      Skip the pre-deploy volume backup

Available stacks:
$(list_stacks | sed 's/^/  /')
EOF
}

# ---------------------------------------------------------------------------
# Networks
#
# Created here, before any stack, and declared `external` by all of them. No
# stack owns a network another stack imports — otherwise bringing stacks up or
# down becomes order-dependent, and removing the owning stack orphans the rest.
#
# This is done with `docker network create` rather than a compose file because
# compose only creates networks as a side effect of creating a service, so a
# services-less compose file creates nothing ("no service selected").
# ---------------------------------------------------------------------------

ensure_networks() {
    info "Ensuring networks exist..."

    if ! docker network inspect "$EDGE_NETWORK" >/dev/null 2>&1; then
        docker network create --driver bridge "$EDGE_NETWORK" >/dev/null
        echo "  created $EDGE_NETWORK"
    fi

    # --internal: no route out. For components that only talk to each other.
    if ! docker network inspect "$INTERNAL_NETWORK" >/dev/null 2>&1; then
        docker network create --driver bridge --internal "$INTERNAL_NETWORK" >/dev/null
        echo "  created $INTERNAL_NETWORK"
    fi

    success "  ✓ $EDGE_NETWORK, $INTERNAL_NETWORK"
}

# ---------------------------------------------------------------------------
# Traefik dashboard credentials
# ---------------------------------------------------------------------------

# Written from the decrypted secret into the directory Traefik watches. Called
# inside the sops exec-env subshell, so the hash is in the environment.
write_htpasswd() {
    local dest="$PROJECT_ROOT/config/edge/dynamic/rendered/.htpasswd"
    mkdir -p "$(dirname "$dest")"
    if [[ -z "${TRAEFIK_ADMIN_PASSWORD_HASH:-}" ]]; then
        warn "TRAEFIK_ADMIN_PASSWORD_HASH is unset — the dashboard will reject every login"
        return 0
    fi
    printf 'admin:%s\n' "$TRAEFIK_ADMIN_PASSWORD_HASH" > "$dest"
    chmod 600 "$dest"
}

# ---------------------------------------------------------------------------
# The compose invocation itself.
#
# Runs either directly, or as a child of `sops exec-env` with secrets in the
# environment. Rebuilds its own arguments so nothing has to be quoted into a
# command string.
# ---------------------------------------------------------------------------

compose_up() {
    local stack="$1"
    local project; project="$(compose_project "$stack")"
    mapfile -t compose_args < <(stack_compose_args "$stack")
    mapfile -t profile_args < <(stack_profile_args "$stack")

    [[ "$stack" == "edge" ]] && write_htpasswd

    # Pulling is best-effort: a pinned tag already present locally is fine, and
    # a registry hiccup should not abort a deploy of unchanged images.
    docker compose -p "$project" "${profile_args[@]}" "${compose_args[@]}" \
        pull --ignore-buildable 2>/dev/null || true

    # --remove-orphans is scoped to this project, so it only removes containers
    # this stack used to own — e.g. Portainer after PORTAINER_ENABLED=false.
    docker compose -p "$project" "${profile_args[@]}" "${compose_args[@]}" \
        up -d --remove-orphans

    # Listed here rather than in cmd_deploy so it runs with secrets still in the
    # environment — outside it, compose warns about every unset ${VAR}.
    echo ""
    docker compose -p "$project" "${compose_args[@]}" ps
}

# ---------------------------------------------------------------------------
# Deploy
# ---------------------------------------------------------------------------

cmd_deploy() {
    local stack="$1" do_backup="${2:-true}"

    stack_exists "$stack" || die "Unknown stack: $stack. Available: $(list_stacks | tr '\n' ' ')"

    local project; project="$(compose_project "$stack")"
    mapfile -t compose_args < <(stack_compose_args "$stack")

    echo ""
    echo "================================================"
    echo " Deploying: $stack  (project $project)"
    echo "================================================"

    bash "$SCRIPT_DIR/render.sh"
    ensure_networks

    if [[ "$do_backup" == "true" ]]; then
        info "Pre-deploy backup..."
        bash "$SCRIPT_DIR/backup.sh" backup "$stack" \
            || warn "Pre-deploy backup failed — continuing"
    fi

    # Everything below runs with secrets in the environment and nowhere else.
    # `sops exec-env` takes a command string, so rather than build one by
    # quoting an array into it, re-enter this script with __compose-up and let
    # the child rebuild its own arguments.
    if secrets_available; then
        info "Injecting secrets from $SECRETS_FILE"
        ensure_age_key
        sops exec-env "$SECRETS_FILE" \
            "bash $(printf '%q' "$SCRIPT_DIR/deploy.sh") __compose-up $(printf '%q' "$stack")"
    else
        warn "No decryptable secrets file — deploying without secret injection."
        warn "Services needing a password (Grafana, the Traefik dashboard) will not start correctly."
        compose_up "$stack"
    fi

    echo ""
    success "Deployed: $stack"
    echo "Verify with: bash scripts/deploy.sh verify $stack"
}

# ---------------------------------------------------------------------------
# Verify
# ---------------------------------------------------------------------------

cmd_verify() {
    local stack="${1:-}"
    [[ -n "$stack" ]] || die "Usage: deploy.sh verify <stack>"
    stack_exists "$stack" || die "Unknown stack: $stack"

    mapfile -t compose_args < <(stack_compose_args "$stack")
    local project; project="$(compose_project "$stack")"

    local max="${DEPLOY_VERIFY_MAX_ATTEMPTS:-30}" attempt=0
    local containers
    containers="$(docker compose -p "$project" "${compose_args[@]}" ps -q 2>/dev/null || true)"
    [[ -n "$containers" ]] || die "No running containers for $stack. Deploy it first."

    echo "Verifying $stack..."
    while [[ $attempt -lt $max ]]; do
        local unhealthy=0 cid state health name
        while read -r cid; do
            [[ -n "$cid" ]] || continue
            name="$(docker inspect --format '{{.Name}}' "$cid" | sed 's|^/||')"
            state="$(docker inspect --format '{{.State.Status}}' "$cid")"
            health="$(docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$cid")"
            if [[ "$state" != "running" ]]; then
                unhealthy=$((unhealthy + 1))
            elif [[ "$health" != "none" && "$health" != "healthy" ]]; then
                unhealthy=$((unhealthy + 1))
            fi
        done <<< "$containers"

        if [[ $unhealthy -eq 0 ]]; then
            success "✓ $stack is healthy"
            return 0
        fi
        attempt=$((attempt + 1))
        echo "  waiting for $unhealthy container(s)... ($attempt/$max)"
        sleep 2
    done

    echo ""
    warn "$stack did not become healthy after $max attempts"
    echo "--- diagnostics ---"
    while read -r cid; do
        [[ -n "$cid" ]] || continue
        name="$(docker inspect --format '{{.Name}}' "$cid" | sed 's|^/||')"
        state="$(docker inspect --format '{{.State.Status}}' "$cid")"
        health="$(docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$cid")"
        echo ""
        echo "$name: $state (health: $health)"
        docker logs --tail 20 "$cid" 2>&1 | sed 's/^/  /' || true
    done <<< "$containers"
    echo "--- end diagnostics ---"
    exit 1
}

# ---------------------------------------------------------------------------

main() {
    [[ $# -ge 1 ]] || { usage; exit 1; }

    local cmd="$1"; shift
    local do_backup=true args=()
    for a in "$@"; do
        case "$a" in
            --no-backup) do_backup=false ;;
            *)           args+=("$a") ;;
        esac
    done

    case "$cmd" in
        help|--help|-h) usage ;;
        list)           list_stacks ;;
        verify)         load_env; cmd_verify "${args[0]:-}" ;;
        # Internal: re-entry point under `sops exec-env`. Not for direct use.
        __compose-up)   load_env; compose_up "${args[0]}" ;;
        all)
            load_env
            ensure_networks
            while read -r s; do
                [[ -n "$s" ]] || continue
                # Respect the component toggles rather than deploying blindly.
                if [[ "$s" == "observability" && "${OBSERVABILITY_ENABLED:-true}" != "true" ]]; then
                    info "Skipping observability (OBSERVABILITY_ENABLED=false)"
                    continue
                fi
                cmd_deploy "$s" "$do_backup"
            done < <(list_stacks)
            ;;
        *)
            load_env
            cmd_deploy "$cmd" "$do_backup"
            ;;
    esac
}

main "$@"
