#!/usr/bin/env bash
# Functional verification — the local half of SPEC.md §8.
#
# Brings up a disposable deployment on the local Docker daemon, exercises every
# functional claim the template makes, and tears it down. Run it before a
# release, or after anything touching compose, routing or the config surface.
#
# It is deliberately end-to-end: it deploys real containers and asserts on real
# HTTP responses and real query results, because the failures worth catching
# here (a middleware not attached, a scrape target unreachable, a restore that
# silently does nothing) all parse perfectly fine.
#
# Hostnames use localtest.me, a public DNS zone whose every name resolves to
# 127.0.0.1. That gives genuine Host-header routing with no /etc/hosts edit.
#
# NOT covered here — these need a real host with public DNS, and are the VPS
# half of §8:
#   - real Let's Encrypt issuance (HTTP-01 and DNS-01)
#   - Ansible bootstrap and its idempotency
#   - SSH lockdown and private-network-only reachability
#
# Usage: verify-functional.sh [--keep]
#          --keep   leave the deployment running for inspection

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$PROJECT_ROOT" || exit 1

KEEP=false
[[ "${1:-}" == "--keep" ]] && KEEP=true

VERIFY_PROJECT="verify$$"
RENAMED_PROJECT="renamed$$"
VERIFY_ENV="$PROJECT_ROOT/.env.verify"
VERIFY_SECRETS="$PROJECT_ROOT/secrets/verify.enc.env"
VERIFY_DATA="$PROJECT_ROOT/.verifydata"
DOMAIN="localtest.me"

# Deliberately NOT 80/443. Any other stack on the machine — a colleague's, a
# previous run, the reference deployment's local mode — holds those, and
# Traefik then cannot bind, every route 404s, and the failure looks like a
# routing bug rather than a port clash. This also dogfoods HTTP_PORT/HTTPS_PORT.
HTTP_PORT=18080
HTTPS_PORT=18443
GRAFANA_PASS="verify-grafana-pass"

# Let's Encrypt REJECTS example.com as a contact address ("forbidden domain").
# Registration then fails, the ACME provider errors out, and every router that
# references a certresolver disappears — which presents as a blanket 404 rather
# than anything mentioning certificates. Use a real domain. Issuance still
# fails locally (nothing can validate 127.0.0.1), which is fine: Traefik serves
# its default self-signed certificate and routing is unaffected.
ACME_CONTACT="verify@localtest.me"

RED=$'\033[0;31m'; GREEN=$'\033[0;32m'; YELLOW=$'\033[1;33m'
BLUE=$'\033[0;34m'; BOLD=$'\033[1m'; NC=$'\033[0m'

PASS=0; FAIL=0; SKIP=0
FAILED_NAMES=()

# Only remove credentials this run generated — never the user's real key.
CREATED_KEY=false
CREATED_SOPS=false

pass() { echo "  ${GREEN}✓${NC} $*"; PASS=$((PASS + 1)); }
fail() { echo "  ${RED}✗${NC} $*"; FAIL=$((FAIL + 1)); FAILED_NAMES+=("$*"); }
skip() { echo "  ${YELLOW}–${NC} $* ${YELLOW}(skipped)${NC}"; SKIP=$((SKIP + 1)); }
head2() { echo ""; echo "${BOLD}$*${NC}"; }

# Assert two values match, printing both so the output is evidence, not a claim.
assert_eq() {
    local label="$1" expected="$2" actual="$3"
    if [[ "$actual" == "$expected" ]]; then
        pass "$label — got '$actual'"
    else
        fail "$label — expected '$expected', got '$actual'"
    fi
}

compose_env() { ENV_FILE="$VERIFY_ENV" SECRETS_FILE="$VERIFY_SECRETS" "$@"; }

# Poll a URL until it returns one of the expected status codes.
#
# Traefik does not serve a router until its ACME attempt for that hostname has
# resolved, so a freshly deployed hostname 404s for a while before it starts
# working. Fixed sleeps either flake or waste time; poll instead.
wait_http() {
    local url="$1" expected="$2" timeout="${3:-90}" code=""
    local deadline=$(( SECONDS + timeout ))
    while (( SECONDS < deadline )); do
        code="$(curl -sk -o /dev/null -w '%{http_code}' --max-time 5 "$url" 2>/dev/null || echo 000)"
        case " $expected " in *" $code "*) echo "$code"; return 0 ;; esac
        sleep 2
    done
    echo "$code"
    return 1
}

# Poll Prometheus until every scrape target is up.
wait_targets() {
    local project="$1" timeout="${2:-120}" result="0/0"
    local deadline=$(( SECONDS + timeout ))
    while (( SECONDS < deadline )); do
        result="$(docker exec "${project}-prometheus" \
            wget -qO- 'http://localhost:9090/api/v1/targets?state=any' 2>/dev/null | python3 -c "
import json,sys
try:
    t=json.load(sys.stdin)['data']['activeTargets']
    print(f\"{sum(1 for x in t if x['health']=='up')}/{len(t)}\")
except Exception: print('0/0')
")"
        [[ "$result" == "7/7" ]] && { echo "$result"; return 0; }
        sleep 3
    done
    echo "$result"
    return 1
}

# ---------------------------------------------------------------------------
# Setup / teardown
# ---------------------------------------------------------------------------

teardown() {
    [[ "$KEEP" == true ]] && { echo ""; echo "Left running (--keep). Project: $VERIFY_PROJECT"; return 0; }

    echo ""
    echo "${BLUE}Tearing down...${NC}"

    # Remove by name prefix rather than via `compose down -v`. compose needs
    # PROJECT_NAME from the env file to resolve the declared volume names, and
    # relying on that here silently leaves every volume behind if the run died
    # before the env file existed — or after it was removed.
    local p ids
    for p in "$VERIFY_PROJECT" "$RENAMED_PROJECT"; do
        ids="$(docker ps -aq --filter "name=^${p}-" 2>/dev/null)"
        # shellcheck disable=SC2086  # deliberate word split over the id list
        [[ -n "$ids" ]] && docker rm -f $ids >/dev/null 2>&1

        ids="$(docker volume ls -q 2>/dev/null | grep -E "^${p}_" || true)"
        # shellcheck disable=SC2086  # deliberate word split over the id list
        [[ -n "$ids" ]] && docker volume rm $ids >/dev/null 2>&1

        ids="$(docker network ls -q --filter "name=^${p}_" 2>/dev/null)"
        # shellcheck disable=SC2086  # deliberate word split over the id list
        [[ -n "$ids" ]] && docker network rm $ids >/dev/null 2>&1
    done

    local left
    left="$(docker volume ls -q 2>/dev/null | grep -cE "^(${VERIFY_PROJECT}|${RENAMED_PROJECT})_" || true)"
    [[ "${left:-0}" -gt 0 ]] && echo "  ${YELLOW}warning: ${left} volume(s) could not be removed${NC}"
    rm -rf "$VERIFY_DATA" "$VERIFY_ENV" "$VERIFY_SECRETS" \
           config/edge/dynamic/rendered config/observability/prometheus/rendered
    [[ "$CREATED_KEY" == true ]] && rm -f secrets/keys/age.key secrets/keys/age.pub
    [[ "$CREATED_SOPS" == true ]] && rm -f .sops.yaml
    echo "  done"
}
trap teardown EXIT

write_env() {
    local project="$1" private_admin="$2" cidrs="$3"
    sed -e "s|^PROJECT_NAME=.*|PROJECT_NAME=${project}|" \
        -e "s|^BASE_DOMAIN=.*|BASE_DOMAIN=${DOMAIN}|" \
        -e "s|^ACME_EMAIL=.*|ACME_EMAIL=${ACME_CONTACT}|" \
        -e "s|^DATA_ROOT=.*|DATA_ROOT=${VERIFY_DATA}|" \
        -e "s|^PRIVATE_ADMIN_ENABLED=.*|PRIVATE_ADMIN_ENABLED=${private_admin}|" \
        -e "s|^ADMIN_ALLOWED_CIDRS=.*|ADMIN_ALLOWED_CIDRS=${cidrs}|" \
        -e "s|^HTTP_PORT=.*|HTTP_PORT=${HTTP_PORT}|" \
        -e "s|^HTTPS_PORT=.*|HTTPS_PORT=${HTTPS_PORT}|" \
        .env.example > "$VERIFY_ENV"
}

setup() {
    head2 "Setup"

    command -v sops >/dev/null || { echo "sops required"; exit 1; }
    command -v age-keygen >/dev/null || { echo "age required"; exit 1; }

    mkdir -p "$VERIFY_DATA" secrets/keys
    write_env "$VERIFY_PROJECT" false 100.64.0.0/10

    # Reuse the project age key if present, otherwise make a throwaway one.
    if [[ ! -f secrets/keys/age.key ]]; then
        age-keygen -o secrets/keys/age.key 2>/dev/null
        chmod 600 secrets/keys/age.key
        age-keygen -y secrets/keys/age.key > secrets/keys/age.pub
        CREATED_KEY=true
    fi
    if [[ ! -f .sops.yaml ]]; then
        printf 'creation_rules:\n  - path_regex: secrets/.*\\.env$\n    age: >-\n      %s\n' \
            "$(age-keygen -y secrets/keys/age.key)" > .sops.yaml
        CREATED_SOPS=true
    fi

    # The plaintext must sit under secrets/ as well: SOPS matches creation
    # rules against the INPUT path, so encrypting from /tmp finds no rule.
    local plain="$PROJECT_ROOT/secrets/verify.env"
    {
        printf 'TRAEFIK_ADMIN_PASSWORD_HASH=%s\n' "$(htpasswd -nbB admin verifypass | cut -d: -f2)"
        printf 'GRAFANA_ADMIN_PASSWORD=%s\n' "$GRAFANA_PASS"
    } > "$plain"
    if ! SOPS_AGE_KEY_FILE="$PROJECT_ROOT/secrets/keys/age.key" \
            sops -e "$plain" > "$VERIFY_SECRETS" 2>/dev/null; then
        rm -f "$plain"
        echo "  ${RED}✗${NC} could not encrypt the verification secrets — aborting"
        exit 1
    fi
    rm -f "$plain"

    # Prove the deployment will actually receive them, rather than discovering
    # a silent fallback three checks later.
    local check
    check="$(SOPS_AGE_KEY_FILE="$PROJECT_ROOT/secrets/keys/age.key" \
        sops -d --extract '["GRAFANA_ADMIN_PASSWORD"]' "$VERIFY_SECRETS" 2>/dev/null)"
    assert_eq "verification secrets encrypt and decrypt" "$GRAFANA_PASS" "$check"

    pass "disposable environment prepared (project $VERIFY_PROJECT, domain $DOMAIN)"
}

deploy_all() {
    compose_env bash scripts/deploy.sh edge --no-backup >/dev/null 2>&1
    compose_env bash scripts/deploy.sh observability --no-backup >/dev/null 2>&1
}

wait_healthy() {
    local project="$1" attempts=60 n
    while (( attempts-- > 0 )); do
        n="$(docker ps -q --filter "name=^${project}-" --filter health=healthy | wc -l | tr -d ' ')"
        [[ "$n" -ge 8 ]] && return 0
        sleep 2
    done
    return 1
}

# ---------------------------------------------------------------------------
# 1. Edge routing by Host header
# ---------------------------------------------------------------------------

check_routing() {
    head2 "1. Edge routing by Host header"

    local code redirect
    # First contact after a deploy: wait for the router to come up.
    code="$(wait_http "https://grafana.${DOMAIN}:${HTTPS_PORT}/login" "200" 120)"
    assert_eq "Grafana router becomes available" "200" "$code"

    code="$(curl -s -o /dev/null -w '%{http_code}' "http://grafana.${DOMAIN}:${HTTP_PORT}/" || echo 000)"
    redirect="$(curl -s -o /dev/null -w '%{redirect_url}' "http://grafana.${DOMAIN}:${HTTP_PORT}/" || echo '')"
    assert_eq "HTTP is redirected to HTTPS" "301" "$code"
    # Traefik emits scheme+host only; it has no knowledge of the host-side
    # port mapping, so assert the prefix rather than an exact URL.
    if [[ "$redirect" == "https://grafana.${DOMAIN}"* ]]; then
        pass "  redirect target — got '$redirect'"
    else
        fail "  redirect target — expected https://grafana.${DOMAIN}..., got '$redirect'"
    fi

    code="$(curl -sk -o /dev/null -w '%{http_code}' "https://grafana.${DOMAIN}:${HTTPS_PORT}/login" || echo 000)"
    assert_eq "HTTPS reaches Grafana" "200" "$code"

    # Proves routing is by Host and not a catch-all: an unrouted name must 404.
    code="$(curl -sk -o /dev/null -w '%{http_code}' "https://nosuchservice.${DOMAIN}:${HTTPS_PORT}/" || echo 000)"
    assert_eq "unrouted hostname is refused" "404" "$code"

    # Portainer proves a second, independently-routed service.
    code="$(curl -sk -o /dev/null -w '%{http_code}' "https://portainer.${DOMAIN}:${HTTPS_PORT}/" || echo 000)"
    if [[ "$code" == "200" || "$code" == "307" ]]; then
        pass "HTTPS reaches Portainer — got '$code'"
    else
        fail "HTTPS reaches Portainer — expected 200 or 307, got '$code'"
    fi
}

# ---------------------------------------------------------------------------
# 2. Admin allowlist
# ---------------------------------------------------------------------------

check_allowlist() {
    head2 "2. Admin allowlist (PRIVATE_ADMIN_ENABLED)"

    # Outside the allowlist: the default CIDR is the Tailscale range, and this
    # request originates from the Docker bridge gateway, so it must be denied.
    write_env "$VERIFY_PROJECT" true 100.64.0.0/10
    compose_env bash scripts/deploy.sh edge --no-backup >/dev/null 2>&1
    compose_env bash scripts/deploy.sh observability --no-backup >/dev/null 2>&1

    local code
    code="$(wait_http "https://grafana.${DOMAIN}:${HTTPS_PORT}/login" "403" 120)"
    assert_eq "Grafana from OUTSIDE the allowlist is denied" "403" "$code"
    code="$(curl -sk -o /dev/null -w '%{http_code}' "https://portainer.${DOMAIN}:${HTTPS_PORT}/" || echo 000)"
    assert_eq "Portainer from OUTSIDE the allowlist is denied" "403" "$code"
    code="$(curl -sk -o /dev/null -w '%{http_code}' "https://traefik.${DOMAIN}:${HTTPS_PORT}/" || echo 000)"
    assert_eq "Traefik dashboard from OUTSIDE the allowlist is denied" "403" "$code"

    # Inside: discover the source address Traefik actually sees, allow it, and
    # confirm the same request now succeeds. Without this half, a middleware
    # that denied everything unconditionally would look like a pass.
    local src
    src="$(docker logs "${VERIFY_PROJECT}-traefik" 2>&1 \
           | grep -o '"ClientHost":"[^"]*"' | tail -1 | cut -d'"' -f4)"
    if [[ -z "$src" ]]; then
        skip "allowlist positive case — could not determine the observed client address"
        return
    fi
    echo "  ${BLUE}Traefik observes this client as ${src}${NC}"

    write_env "$VERIFY_PROJECT" true "${src}/32"
    compose_env bash scripts/deploy.sh edge --no-backup >/dev/null 2>&1
    compose_env bash scripts/deploy.sh observability --no-backup >/dev/null 2>&1

    code="$(wait_http "https://grafana.${DOMAIN}:${HTTPS_PORT}/login" "200" 120)"
    assert_eq "Grafana from INSIDE the allowlist is permitted" "200" "$code"

    # Restore the non-allowlisted config for the remaining checks.
    write_env "$VERIFY_PROJECT" false 100.64.0.0/10
    compose_env bash scripts/deploy.sh edge --no-backup >/dev/null 2>&1
    compose_env bash scripts/deploy.sh observability --no-backup >/dev/null 2>&1
    wait_http "https://grafana.${DOMAIN}:${HTTPS_PORT}/login" "200" 120 >/dev/null
}

# ---------------------------------------------------------------------------
# 3. Prometheus targets
# ---------------------------------------------------------------------------

check_prometheus() {
    head2 "3. Prometheus scrape targets"

    # Targets need a scrape interval or two before they report up.
    wait_targets "$VERIFY_PROJECT" 120 >/dev/null

    local json
    json="$(docker exec "${VERIFY_PROJECT}-prometheus" \
        wget -qO- 'http://localhost:9090/api/v1/targets?state=any' 2>/dev/null)"
    if [[ -z "$json" ]]; then
        fail "Prometheus targets API unreachable"
        return
    fi

    python3 - "$json" <<'PY'
import json, sys
targets = json.loads(sys.argv[1])["data"]["activeTargets"]
for t in sorted(targets, key=lambda x: x["labels"]["job"]):
    print(f"     {t['labels']['job']:<16} {t['health']}")
PY

    local total up
    total="$(python3 -c "import json,sys; print(len(json.loads(sys.argv[1])['data']['activeTargets']))" "$json")"
    up="$(python3 -c "import json,sys; print(sum(1 for t in json.loads(sys.argv[1])['data']['activeTargets'] if t['health']=='up'))" "$json")"
    assert_eq "every scrape target is up" "$total/$total" "$up/$total"
    if [[ "$total" -lt 7 ]]; then
        fail "expected at least 7 targets, found $total"
    else
        pass "target count is $total"
    fi
}

# ---------------------------------------------------------------------------
# 4. Loki
# ---------------------------------------------------------------------------

check_loki() {
    head2 "4. Loki log ingestion"

    # promtail scrapes every container on the daemon, so scope the assertion to
    # this deployment's own containers.
    local labels count
    labels="$(docker exec "${VERIFY_PROJECT}-prometheus" \
        wget -qO- 'http://loki:3100/loki/api/v1/label/container/values' 2>/dev/null)"
    if [[ -z "$labels" ]]; then
        fail "Loki label API unreachable"
        return
    fi

    # promtail scrapes every container on the daemon, so scope the assertion to
    # this deployment's own containers.
    local mine
    mine="$(printf '%s' "$labels" | python3 -c "
import json, sys
prefix = sys.argv[1] + '-'
vals = json.load(sys.stdin).get('data') or []
for v in sorted(v for v in vals if v.startswith(prefix)):
    print(v)
" "$VERIFY_PROJECT")"

    count="$(printf '%s\n' "$mine" | grep -c . )"
    # Deliberately unquoted: one line per container name.
    # shellcheck disable=SC2086
    printf '     %s\n' $mine

    if [[ "$count" -ge 8 ]]; then
        pass "containers shipping logs to Loki: $count"
    else
        fail "expected >= 8 containers shipping logs, got $count"
    fi

    # A label existing is not the same as log lines being retrievable.
    local now start entries
    now="$(date +%s)000000000"
    start="$(( $(date +%s) - 900 ))000000000"
    entries="$(docker exec "${VERIFY_PROJECT}-prometheus" wget -qO- \
        "http://loki:3100/loki/api/v1/query_range?query=%7Bcontainer%3D%22${VERIFY_PROJECT}-traefik%22%7D&start=${start}&end=${now}&limit=5" \
        2>/dev/null)"
    local n
    n="$(python3 -c "
import json,sys
try:
    r=json.loads(sys.argv[1])['data']['result']
    print(sum(len(s['values']) for s in r))
except Exception:
    print(0)
" "$entries")"
    if [[ "$n" -gt 0 ]]; then
        pass "querying by container label returns $n log entries"
    else
        fail "querying by container label returned no entries"
    fi
}

# ---------------------------------------------------------------------------
# 5. Grafana dashboards
# ---------------------------------------------------------------------------

check_grafana() {
    head2 "5. Grafana dashboards and datasources"

    local auth="admin:${GRAFANA_PASS}"
    local ds
    ds="$(curl -sk -u "$auth" "https://grafana.${DOMAIN}:${HTTPS_PORT}/api/datasources" 2>/dev/null)"
    local ds_names
    ds_names="$(python3 -c "
import json,sys
try: print(','.join(sorted(d['name'] for d in json.loads(sys.argv[1]))))
except Exception: print('')
" "$ds")"
    assert_eq "datasources provisioned" "Loki,Prometheus,Tempo" "$ds_names"

    # Datasource health, not just presence: Grafana actually reaching each one.
    local uid name status
    while IFS=$'\t' read -r uid name; do
        [[ -n "$uid" ]] || continue
        status="$(curl -sk -u "$auth" -o /dev/null -w '%{http_code}' \
            "https://grafana.${DOMAIN}:${HTTPS_PORT}/api/datasources/uid/${uid}/health" 2>/dev/null)"
        if [[ "$status" == "200" ]]; then
            pass "datasource '$name' health check passes"
        elif [[ "$status" == "404" ]]; then
            # Not every datasource type implements Grafana's health endpoint —
            # Tempo does not in 11.6. Prove reachability from Grafana instead,
            # which is the property the health check stands in for.
            local host port
            case "$name" in
                Tempo) host="tempo"; port=3200 ;;
                Loki)  host="loki";  port=3100 ;;
                *)     host=""; port="" ;;
            esac
            if [[ -n "$host" ]] && docker exec "${VERIFY_PROJECT}-grafana" \
                    wget -qO- "http://${host}:${port}/ready" >/dev/null 2>&1; then
                pass "datasource '$name' reachable from Grafana (no /health endpoint in this version)"
            else
                fail "datasource '$name' has no /health endpoint and is not reachable"
            fi
        else
            fail "datasource '$name' health check returned $status"
        fi
    done < <(python3 -c "
import json,sys
try:
    for d in json.loads(sys.argv[1]): print(d['uid']+chr(9)+d['name'])
except Exception: pass
" "$ds")

    local search expected="cAdvisor,Loki Logs,Node Exporter,Traefik"
    search="$(curl -sk -u "$auth" "https://grafana.${DOMAIN}:${HTTPS_PORT}/api/search?type=dash-db" 2>/dev/null)"
    local found
    found="$(python3 -c "
import json,sys
try: print(len(json.loads(sys.argv[1])))
except Exception: print(0)
" "$search")"
    if [[ "$found" -eq 4 ]]; then
        pass "all 4 dashboards registered"
        python3 -c "
import json,sys
for d in sorted(json.loads(sys.argv[1]), key=lambda x: x['title']):
    print(f\"     {d['title']}\")
" "$search"
    else
        fail "expected 4 dashboards, found $found"
    fi

    # "Renders with data" means the panels have data to draw. Most real
    # dashboards template their queries ($job, $instance), so sampling a
    # literal expression only ever worked for one of the four. Instead pull the
    # METRIC NAMES each dashboard queries and confirm Prometheus actually holds
    # series for them — which is the underlying claim.
    local duid dtitle metrics found_metrics total_metrics
    while IFS=$'\t' read -r duid dtitle; do
        [[ -n "$duid" ]] || continue

        metrics="$(curl -sk -u "$auth" "https://grafana.${DOMAIN}:${HTTPS_PORT}/api/dashboards/uid/${duid}" 2>/dev/null | python3 -c "
import json, re, sys
try:
    dash = json.load(sys.stdin)['dashboard']
except Exception:
    raise SystemExit
exprs = []
def walk(panels):
    for p in panels or []:
        for tgt in p.get('targets') or []:
            for key in ('expr', 'query'):
                if tgt.get(key):
                    exprs.append(tgt[key])
        walk(p.get('panels'))
walk(dash.get('panels'))
# Bare metric identifiers, minus PromQL keywords and template variables.
kw = {'by','on','rate','irate','sum','avg','min','max','count','increase','without',
      'group_left','group_right','and','or','unless','offset','bool','le','job',
      'instance','topk','bottomk','histogram_quantile','label_replace','time','idelta',
      'delta','deriv','clamp_max','clamp_min','round','abs','ceil','floor','changes',
      'quantile','stddev','stdvar','absent','vector','scalar','ignoring'}
names = []
for e in exprs:
    for m in re.findall(r'\\b([a-z_][a-z0-9_]*(?:_[a-z0-9]+)+)\\b', e):
        if m not in kw and not m.startswith('__'):
            names.append(m)
seen = []
for n in names:
    if n not in seen:
        seen.append(n)
print('\\n'.join(seen[:8]))
")"

        # A log dashboard queries Loki, not Prometheus. Assert against the
        # backend it actually uses, rather than reporting a false failure.
        if [[ "$dtitle" == *"Logs"* ]]; then
            local streams
            streams="$(docker exec "${VERIFY_PROJECT}-prometheus" wget -qO- \
                'http://loki:3100/loki/api/v1/label/container/values' 2>/dev/null | python3 -c "
import json,sys
try: print(len(json.load(sys.stdin).get('data') or []))
except Exception: print(0)
")"
            if [[ "${streams:-0}" -gt 0 ]]; then
                pass "dashboard '$dtitle' — Loki backend has $streams log stream(s) to render"
            else
                fail "dashboard '$dtitle' — Loki backend has no log streams"
            fi
            continue
        fi

        if [[ -z "$metrics" ]]; then
            skip "dashboard '$dtitle' — no Prometheus metric names found to sample"
            continue
        fi

        found_metrics=0; total_metrics=0
        local metric series
        while read -r metric; do
            [[ -n "$metric" ]] || continue
            total_metrics=$((total_metrics + 1))
            series="$(docker exec "${VERIFY_PROJECT}-prometheus" wget -qO- \
                "http://localhost:9090/api/v1/query?query=${metric}" 2>/dev/null | python3 -c "
import json,sys
try: print(len(json.load(sys.stdin)['data']['result']))
except Exception: print(0)
")"
            [[ "${series:-0}" -gt 0 ]] && found_metrics=$((found_metrics + 1))
        done <<< "$metrics"

        if [[ "$found_metrics" -gt 0 ]]; then
            pass "dashboard '$dtitle' — $found_metrics/$total_metrics sampled metrics have live series"
        else
            fail "dashboard '$dtitle' — none of $total_metrics sampled metrics returned series"
        fi
    done < <(python3 -c "
import json,sys
try:
    for d in json.loads(sys.argv[1]): print(d['uid']+chr(9)+d['title'])
except Exception: pass
" "$search")
}

# ---------------------------------------------------------------------------
# 6. Backup round-trip
# ---------------------------------------------------------------------------

check_backup() {
    head2 "6. Backup round-trip"

    local vol="${VERIFY_PROJECT}_grafana-data"
    local sentinel="verify-sentinel-$RANDOM"

    docker run --rm -v "${vol}:/data" alpine:3.21 \
        sh -c "echo '${sentinel}' > /data/roundtrip.txt" >/dev/null 2>&1
    local planted
    planted="$(docker run --rm -v "${vol}:/data" alpine:3.21 cat /data/roundtrip.txt 2>/dev/null)"
    assert_eq "sentinel written to the live volume" "$sentinel" "$planted"

    compose_env bash scripts/backup.sh backup observability 2>&1 | grep grafana | sed 's/^/   /'

    local archive
    archive="$(find "$VERIFY_DATA/backups/observability" -name "${vol}-*.tar.gz" 2>/dev/null | sort | tail -1)"
    if [[ -z "$archive" ]]; then
        fail "no backup archive produced"
        return
    fi
    pass "archive created: $(basename "$archive") ($(du -h "$archive" | cut -f1 | tr -d ' '))"

    # Destroy the whole volume, not just the sentinel — a restore that only
    # merges would still pass a file-level check.
    docker compose -p "${VERIFY_PROJECT}-observability" \
        -f compose/docker-compose.observability.yml down >/dev/null 2>&1
    docker volume rm "$vol" >/dev/null 2>&1
    local gone
    gone="$(docker volume ls -q --filter "name=^${vol}$" | wc -l | tr -d ' ')"
    assert_eq "volume destroyed" "0" "$gone"

    echo "$vol" | compose_env bash scripts/backup.sh restore "$vol" "$archive" >/dev/null 2>&1

    local restored
    restored="$(docker run --rm -v "${vol}:/data" alpine:3.21 cat /data/roundtrip.txt 2>/dev/null)"
    assert_eq "sentinel recovered after restore" "$sentinel" "$restored"

    # And the restored volume must still work, not merely contain bytes.
    compose_env bash scripts/deploy.sh observability --no-backup >/dev/null 2>&1
    local code
    code="$(wait_http "https://grafana.${DOMAIN}:${HTTPS_PORT}/login" "200" 120)"
    assert_eq "Grafana serves from the restored volume" "200" "$code"
}

# ---------------------------------------------------------------------------
# 7. PROJECT_NAME rename
# ---------------------------------------------------------------------------

check_rename() {
    head2 "7. PROJECT_NAME rename (de-origin proof)"

    # The old edge stack holds :80/:443, so release it first.
    docker compose -p "${VERIFY_PROJECT}-edge" -f compose/docker-compose.edge.yml \
        --profile portainer down >/dev/null 2>&1

    write_env "$RENAMED_PROJECT" false 100.64.0.0/10
    compose_env bash scripts/deploy.sh edge --no-backup >/dev/null 2>&1
    compose_env bash scripts/deploy.sh observability --no-backup >/dev/null 2>&1
    wait_http "https://grafana.${DOMAIN}:${HTTPS_PORT}/login" "200" 150 >/dev/null

    local containers nets vols
    containers="$(docker ps -q --filter "name=^${RENAMED_PROJECT}-" | wc -l | tr -d ' ')"
    nets="$(docker network ls -q --filter "name=^${RENAMED_PROJECT}_" | wc -l | tr -d ' ')"
    vols="$(docker volume ls -q --filter "name=^${RENAMED_PROJECT}_" | wc -l | tr -d ' ')"

    assert_eq "containers under the new name" "9" "$containers"
    assert_eq "networks under the new name" "2" "$nets"
    assert_eq "volumes under the new name" "7" "$vols"

    # The rendered config must follow the rename, or the scrape targets would
    # still point at the previous deployment.
    local rendered
    rendered="$(grep -c "${RENAMED_PROJECT}-" config/observability/prometheus/rendered/prometheus.yml 2>/dev/null || echo 0)"
    if [[ "$rendered" -ge 6 ]]; then
        pass "rendered Prometheus config targets the new prefix ($rendered references)"
    else
        fail "rendered Prometheus config has only $rendered new-prefix references"
    fi

    # Nothing may carry the old name forward.
    local stale
    stale="$(grep -ril "$VERIFY_PROJECT" config/ compose/ 2>/dev/null | wc -l | tr -d ' ')"
    assert_eq "no previous project name remains in config" "0" "$stale"

    # And no origin-specific name, ever.
    local origin
    # The term is assembled from two halves so that this file does not contain
    # the literal string and therefore does not match its own search — which is
    # also what CI's identical check would otherwise trip over.
    local origin_term="hill""90"
    origin="$(grep -ril "$origin_term" compose/ config/ scripts/ bootstrap/ 2>/dev/null \
              | grep -c . || true)"
    assert_eq "no origin-specific name anywhere in shipped files" "0" "$origin"

    # The renamed deployment must actually work, not just exist.
    local code
    code="$(wait_http "https://grafana.${DOMAIN}:${HTTPS_PORT}/login" "200" 120)"
    assert_eq "renamed deployment serves traffic" "200" "$code"

    local up
    up="$(wait_targets "$RENAMED_PROJECT" 150)"
    assert_eq "renamed deployment's targets are up" "7/7" "$up"
}

# ---------------------------------------------------------------------------

main() {
    echo ""
    echo "${BOLD}Functional verification — SPEC.md §8 (local half)${NC}"
    echo "Docker: $(docker version --format '{{.Server.Version}}' 2>/dev/null)"
    echo "Date:   $(date -u '+%Y-%m-%dT%H:%M:%SZ')"

    setup

    head2 "Deploying"
    deploy_all
    if wait_healthy "$VERIFY_PROJECT"; then
        pass "stacks reported healthy"
    else
        fail "stacks did not become healthy — aborting"
        docker ps -a --filter "name=^${VERIFY_PROJECT}-" --format '   {{.Names}}: {{.Status}}'
        return 1
    fi
    docker ps --filter "name=^${VERIFY_PROJECT}-" --format '     {{.Names}}: {{.Status}}' | sort

    check_routing
    check_prometheus
    check_loki
    check_grafana
    check_allowlist
    check_backup
    check_rename

    echo ""
    echo "================================================================"
    if [[ $FAIL -gt 0 ]]; then
        echo "${RED}${BOLD}FAILED${NC} — $PASS passed, $FAIL failed, $SKIP skipped"
        printf '  %s\n' "${FAILED_NAMES[@]}"
        echo "================================================================"
        return 1
    fi
    echo "${GREEN}${BOLD}PASSED${NC} — $PASS checks passed, $SKIP skipped"
    echo "================================================================"
    return 0
}

main "$@"
