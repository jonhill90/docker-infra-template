#!/usr/bin/env bash
# Verify the tier-2 DNS-01 sidecar, offline.
#
# Two layers:
#
#   1. Unit tests — protocol handling, zone arithmetic, multi-value behaviour,
#      auth, error mapping. Fast, no Docker.
#   2. End-to-end issuance — a real ACME server (Pebble) issues a real
#      certificate over DNS-01 through the sidecar, with no domain, no
#      credentials and no external network.
#
# Layer 2 is the one that matters: everything can pass in isolation and still
# fail against a real ACME client. It uses lego, which is the same library
# Traefik embeds, so the protocol exercised is what Traefik actually sends.
#
# Usage: verify-dns-httpreq.sh [--unit-only] [--keep]

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
SERVICE_DIR="$PROJECT_ROOT/services/dns-httpreq"
E2E_COMPOSE="$SERVICE_DIR/tests/compose.e2e.yml"
E2E_PROJECT="dnshttpreq-e2e"
NETWORK="dnshttpreq-e2e"
CERT_DIR=""

UNIT_ONLY=false
KEEP=false
for arg in "$@"; do
    case "$arg" in
        --unit-only) UNIT_ONLY=true ;;
        --keep)      KEEP=true ;;
    esac
done

RED=$'\033[0;31m'; GREEN=$'\033[0;32m'; YELLOW=$'\033[1;33m'
BLUE=$'\033[0;34m'; BOLD=$'\033[1m'; NC=$'\033[0m'

PASS=0; FAIL=0
pass() { echo "  ${GREEN}✓${NC} $*"; PASS=$((PASS + 1)); }
fail() { echo "  ${RED}✗${NC} $*"; FAIL=$((FAIL + 1)); }
head2() { echo ""; echo "${BOLD}$*${NC}"; }

cleanup() {
    [[ -n "$CERT_DIR" ]] && rm -rf "$CERT_DIR"
    [[ "$KEEP" == true ]] && { echo ""; echo "Left running (--keep)."; return 0; }
    echo ""
    echo "${BLUE}Tearing down...${NC}"
    docker compose -p "$E2E_PROJECT" -f "$E2E_COMPOSE" down -v --remove-orphans >/dev/null 2>&1
    docker rm -f e2e-lego >/dev/null 2>&1
    echo "  done"
}
trap cleanup EXIT

# ---------------------------------------------------------------------------

run_unit_tests() {
    head2 "Unit tests"
    local out
    if out="$(cd "$SERVICE_DIR" && python3 -m unittest discover -s tests -t . 2>&1)"; then
        echo "$out" | tail -3 | sed 's/^/  /'
        pass "unit tests"
    else
        echo "$out" | tail -30 | sed 's/^/  /'
        fail "unit tests"
    fi
}

# ---------------------------------------------------------------------------

wait_for() {
    local label="$1" timeout="$2"; shift 2
    local deadline=$(( SECONDS + timeout ))
    while (( SECONDS < deadline )); do
        if "$@" >/dev/null 2>&1; then return 0; fi
        sleep 2
    done
    echo "  timed out waiting for $label" >&2
    return 1
}

run_e2e() {
    head2 "End-to-end DNS-01 issuance (Pebble)"

    docker compose -p "$E2E_PROJECT" -f "$E2E_COMPOSE" up -d --build >/dev/null 2>&1

    # Poll from the host: the Pebble and challtestsrv images carry no shell, so
    # an in-container healthcheck is not possible. Their ports are published
    # for exactly this reason.
    if ! wait_for "challtestsrv" 60 \
            sh -c 'curl -sf -o /dev/null http://localhost:8055/set-txt -X POST -d "{}" || [ $? -ne 7 ]'; then
        fail "challtestsrv did not start"
        docker logs e2e-challtestsrv 2>&1 | tail -10 | sed 's/^/    /'
        return
    fi
    if ! wait_for "pebble" 90 sh -c 'curl -skf -o /dev/null https://localhost:14000/dir'; then
        fail "Pebble did not start"
        docker logs e2e-pebble 2>&1 | tail -15 | sed 's/^/    /'
        return
    fi
    pass "Pebble and challtestsrv are up"

    if ! wait_for "sidecar" 60 \
            sh -c 'docker exec e2e-dns-httpreq python -c "import urllib.request;urllib.request.urlopen(\"http://127.0.0.1:8080/health\",timeout=3)"'; then
        fail "sidecar did not become healthy"
        docker logs e2e-dns-httpreq 2>&1 | tail -20 | sed 's/^/    /'
        return
    fi
    pass "sidecar is healthy"

    # Pebble signs with a self-signed CA that the ACME client must trust.
    CERT_DIR="$(mktemp -d)"
    mkdir -p "$CERT_DIR/out"
    chmod 777 "$CERT_DIR/out"
    if ! docker cp e2e-pebble:/test/certs/pebble.minica.pem "$CERT_DIR/pebble.minica.pem" >/dev/null 2>&1; then
        fail "could not extract Pebble's CA certificate"; return
    fi
    pass "extracted Pebble's CA certificate"

    head2 "Ordering a certificate for grafana.e2e.test over DNS-01"
    local out rc
    out="$(docker run --rm --network "$NETWORK" \
        -v "$CERT_DIR:/certs" \
        -e "HTTPREQ_ENDPOINT=http://dns-httpreq:8080" \
        -e "HTTPREQ_POLLING_INTERVAL=1" \
        -e "HTTPREQ_PROPAGATION_TIMEOUT=60" \
        -e "LEGO_CA_CERTIFICATES=/certs/pebble.minica.pem" \
        goacme/lego:latest run \
        --server https://pebble:14000/dir \
        --accept-tos \
        --email e2e@e2e.test \
        --dns httpreq \
        --dns.resolvers challtestsrv:8053 \
        --dns.propagation.disable-ans \
        --domains grafana.e2e.test \
        --path /certs/out 2>&1)"
    rc=$?

    if [[ $rc -ne 0 ]]; then
        fail "certificate order failed"
        echo "$out" | tail -25 | sed 's/^/    /'
        echo "  --- sidecar log ---"
        docker logs e2e-dns-httpreq 2>&1 | tail -20 | sed 's/^/    /'
        return
    fi
    echo "$out" | grep -iE "validated|responded with a certificate" | sed 's/^/    /'
    pass "Pebble issued a certificate over DNS-01 through the sidecar"

    # Inspect what was actually issued — "no error" is not the same as "a
    # certificate for the right name signed by the expected CA".
    local crt="$CERT_DIR/out/certificates/grafana.e2e.test.crt"
    if [[ -f "$crt" ]]; then
        local subject issuer
        subject="$(openssl x509 -in "$crt" -noout -subject 2>/dev/null)"
        issuer="$(openssl x509 -in "$crt" -noout -issuer 2>/dev/null)"
        echo "    $subject"
        echo "    $issuer"
        if openssl x509 -in "$crt" -noout -text 2>/dev/null | grep -q "DNS:grafana.e2e.test"; then
            pass "certificate carries SAN DNS:grafana.e2e.test"
        else
            fail "certificate does not carry the expected SAN"
        fi
        if grep -qi "pebble" <<< "$issuer"; then
            pass "certificate was signed by Pebble's test CA"
        else
            fail "unexpected issuer: $issuer"
        fi
    else
        fail "no certificate file was written"
    fi

    # Prove the sidecar did the work, rather than something else satisfying it.
    local log
    log="$(docker logs e2e-dns-httpreq 2>&1)"
    if grep -q "present _acme-challenge.grafana" <<< "$log"; then
        pass "sidecar handled /present for _acme-challenge.grafana"
    else
        fail "sidecar never logged a /present for the expected record"
    fi
    if grep -q "cleanup _acme-challenge.grafana" <<< "$log"; then
        pass "sidecar handled /cleanup afterwards"
    else
        fail "sidecar never cleaned up the challenge record"
    fi
    if grep -qE "keyAuth|Authorization:" <<< "$log"; then
        fail "sidecar logged challenge material or credentials"
    else
        pass "sidecar logged no challenge material or credentials"
    fi
}

run_out_of_zone_check() {
    head2 "Zone confinement (live service)"
    local code
    code="$(docker exec e2e-dns-httpreq python -c "
import json,urllib.request,urllib.error
body=json.dumps({'fqdn':'_acme-challenge.attacker.test.','value':'x'}).encode()
req=urllib.request.Request('http://127.0.0.1:8080/present',data=body,
                           headers={'Content-Type':'application/json'},method='POST')
try:
    urllib.request.urlopen(req,timeout=5); print(200)
except urllib.error.HTTPError as e: print(e.code)
" 2>/dev/null)"
    if [[ "$code" == "400" ]]; then
        pass "a challenge outside BASE_DOMAIN is refused (400)"
    else
        fail "out-of-zone challenge returned '$code', expected 400"
    fi
}

# ---------------------------------------------------------------------------

echo ""
echo "${BOLD}DNS-01 httpreq sidecar verification${NC}"
echo "Docker: $(docker version --format '{{.Server.Version}}' 2>/dev/null)"

run_unit_tests

if [[ "$UNIT_ONLY" == true ]]; then
    echo ""
    echo "${YELLOW}--unit-only: skipped end-to-end issuance${NC}"
else
    run_e2e
    run_out_of_zone_check
fi

echo ""
echo "================================================================"
if [[ $FAIL -gt 0 ]]; then
    echo "${RED}${BOLD}FAILED${NC} — $PASS passed, $FAIL failed"
    echo "================================================================"
    exit 1
fi
echo "${GREEN}${BOLD}PASSED${NC} — $PASS checks passed"
echo "================================================================"
