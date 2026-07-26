#!/usr/bin/env bash
# Back up and restore Docker volumes.
#
# Volumes are discovered from the compose files, not hardcoded — a stack that
# gains a volume is backed up without editing this script.
#
# Usage: backup.sh backup <stack|all>
#        backup.sh restore <volume> <archive>
#        backup.sh list [stack]
#        backup.sh prune [days]

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=_common.sh
source "$SCRIPT_DIR/_common.sh"

load_env

BACKUP_ROOT="${BACKUP_DIR:-${DATA_ROOT}/backups}"
RETENTION_DAYS="${BACKUP_RETENTION_DAYS:-7}"

usage() {
    cat <<EOF
Volume backup and restore.

Usage: backup.sh <command> [args]

Commands:
  backup <stack|all>         Archive every volume belonging to a stack
  restore <volume> <archive> Replace a volume's contents from an archive
  list [stack]               List archives
  prune [days]               Delete archives older than N days (default $RETENTION_DAYS)
  help                       Show this message

Backups go to: $BACKUP_ROOT
Override with BACKUP_DIR.
EOF
}

# Volume names a stack declares, resolved through compose so ${VAR} is expanded.
stack_volumes() {
    local stack="$1"
    mapfile -t compose_args < <(stack_compose_args "$stack")
    docker compose "${compose_args[@]}" config --volumes 2>/dev/null | while read -r v; do
        [[ -n "$v" ]] || continue
        # `config --volumes` prints the key, not the resolved `name:`. Resolve
        # it the same way compose does.
        echo "${PROJECT_NAME}_${v}"
    done
}

backup_volume() {
    local volume="$1" dest="$2"

    if ! docker volume inspect "$volume" >/dev/null 2>&1; then
        echo "  – $volume does not exist yet, skipping"
        return 0
    fi

    mkdir -p "$(dirname "$dest")"
    # Mount the volume read-only into a throwaway container and tar it out.
    # Nothing is written to the volume, so this is safe on a running stack for
    # anything that tolerates a slightly inconsistent snapshot.
    docker run --rm \
        -v "${volume}:/data:ro" \
        -v "$(cd "$(dirname "$dest")" && pwd):/backup" \
        alpine:3.21 tar czf "/backup/$(basename "$dest")" -C /data . 2>/dev/null

    echo "  ✓ $volume → $(basename "$dest") ($(du -h "$dest" | cut -f1))"
}

cmd_backup() {
    local target="${1:-all}"
    local stamp; stamp="$(date +%Y%m%d-%H%M%S)"
    local stacks

    if [[ "$target" == "all" ]]; then
        stacks="$(list_stacks)"
    else
        stack_exists "$target" || die "Unknown stack: $target"
        stacks="$target"
    fi

    while read -r stack; do
        [[ -n "$stack" ]] || continue
        local vols; vols="$(stack_volumes "$stack")"
        [[ -n "$vols" ]] || continue

        echo "Backing up $stack:"
        while read -r vol; do
            [[ -n "$vol" ]] || continue
            backup_volume "$vol" "$BACKUP_ROOT/$stack/${vol}-${stamp}.tar.gz"
        done <<< "$vols"
    done <<< "$stacks"
}

cmd_restore() {
    local volume="${1:-}" archive="${2:-}"
    [[ -n "$volume" && -n "$archive" ]] || die "Usage: backup.sh restore <volume> <archive>"
    require_file "$archive" "Archive"

    warn "This REPLACES the entire contents of volume '$volume'."
    read -r -p "Type the volume name to confirm: " confirm
    [[ "$confirm" == "$volume" ]] || die "Aborted"

    docker volume create "$volume" >/dev/null

    # Empty the volume first, so a restore is a replacement and not a merge.
    docker run --rm -v "${volume}:/data" alpine:3.21 \
        sh -c 'rm -rf /data/..?* /data/.[!.]* /data/* 2>/dev/null || true'

    docker run --rm \
        -v "${volume}:/data" \
        -v "$(cd "$(dirname "$archive")" && pwd):/backup:ro" \
        alpine:3.21 tar xzf "/backup/$(basename "$archive")" -C /data

    success "✓ Restored $volume from $(basename "$archive")"
    warn "Restart any stack using this volume so it re-reads the contents."
}

cmd_list() {
    local stack="${1:-}"
    local dir="$BACKUP_ROOT${stack:+/$stack}"
    [[ -d "$dir" ]] || { echo "No backups in $dir"; return 0; }
    find "$dir" -name '*.tar.gz' -type f -exec ls -lh {} + \
        | awk '{printf "%-10s %s %s %s  %s\n", $5, $6, $7, $8, $9}' | sort -k5
}

cmd_prune() {
    local days="${1:-$RETENTION_DAYS}"
    [[ -d "$BACKUP_ROOT" ]] || { echo "Nothing to prune"; return 0; }
    local count
    count="$(find "$BACKUP_ROOT" -name '*.tar.gz' -type f -mtime "+$days" | wc -l | tr -d ' ')"
    if [[ "$count" -eq 0 ]]; then
        echo "No archives older than $days days"
        return 0
    fi
    find "$BACKUP_ROOT" -name '*.tar.gz' -type f -mtime "+$days" -delete
    success "✓ Deleted $count archive(s) older than $days days"
}

main() {
    [[ $# -ge 1 ]] || { usage; exit 1; }
    local cmd="$1"; shift
    case "$cmd" in
        backup)         cmd_backup "$@" ;;
        restore)        cmd_restore "$@" ;;
        list)           cmd_list "$@" ;;
        prune)          cmd_prune "$@" ;;
        help|--help|-h) usage ;;
        *)              echo "Unknown command: $cmd" >&2; usage; exit 1 ;;
    esac
}

main "$@"
