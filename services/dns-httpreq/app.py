#!/usr/bin/env python3
"""DNS-01 challenge sidecar implementing lego's `httpreq` provider protocol.

WHY THIS EXISTS
---------------
DNS-01 is the only ACME challenge that works for a hostname on a private
address, because the ACME server cannot reach such a host to answer HTTP-01.
Traefik speaks DNS-01 to about a hundred providers natively — but only those.
For anything else (Hostinger, the provider this template's reference deployment
actually uses) there is `httpreq`: a standard lego provider that POSTs the
challenge to an arbitrary HTTP endpoint and lets that endpoint do the work.

This is that endpoint. It is deliberately small, dependency-free, and reachable
only from the Docker network Traefik runs on.

PROTOCOL
--------
lego POSTs to /present and /cleanup and expects any 2xx.

  default mode   {"fqdn": "_acme-challenge.example.com.", "value": "<digest>"}
  RAW mode       {"domain": "example.com", "token": "...", "keyAuth": "..."}

Default mode is preferred and is what this template configures: lego has
already computed the TXT value, so there is no way for us to compute it wrong.
RAW is supported because some deployments set HTTPREQ_MODE=RAW; in that case we
derive the value ourselves, which is base64url(sha256(keyAuth)) with padding
stripped, per RFC 8555 §8.4.

CONCURRENCY
-----------
A single certificate order can put two challenges at the same name — issuing
for `example.com` and `*.example.com` produces two different TXT values at
`_acme-challenge`. Publishing the second must not erase the first. Outstanding
values are therefore tracked per record name and the driver is always handed
the complete desired set.
"""

from __future__ import annotations

import base64
import hashlib
import hmac
import json
import logging
import os
import sys
import threading
from http import HTTPStatus
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from drivers import DriverError, get_driver  # noqa: E402

LOG = logging.getLogger("dns-httpreq")

ACME_PREFIX = "_acme-challenge"
MAX_BODY = 64 * 1024


class Config:
    def __init__(self) -> None:
        self.zone = os.environ.get("BASE_DOMAIN", "").strip().rstrip(".")
        self.provider = os.environ.get("DNS_PROVIDER", "").strip()
        self.ttl = int(os.environ.get("DNS_TTL", "120"))
        self.port = int(os.environ.get("PORT", "8080"))
        # Optional shared secret. lego sends it as HTTP basic auth when
        # HTTPREQ_USERNAME/HTTPREQ_PASSWORD are set on the Traefik side.
        self.username = os.environ.get("HTTPREQ_USERNAME", "")
        self.password = os.environ.get("HTTPREQ_PASSWORD", "")

    def validate(self) -> None:
        if not self.zone:
            raise SystemExit(
                "BASE_DOMAIN is required — the sidecar needs to know which zone it "
                "manages in order to turn a challenge FQDN into a record name."
            )
        if not self.provider:
            raise SystemExit(
                "DNS_PROVIDER is required — pick a driver. See docs/reference/tls.md."
            )
        if bool(self.username) != bool(self.password):
            raise SystemExit(
                "HTTPREQ_USERNAME and HTTPREQ_PASSWORD must be set together, or "
                "neither. Setting one alone leaves the endpoint unauthenticated."
            )


class ChallengeStore:
    """Outstanding challenge values, keyed by record name."""

    def __init__(self) -> None:
        self._lock = threading.Lock()
        self._values: dict[str, set[str]] = {}

    def add(self, record: str, value: str) -> list[str]:
        with self._lock:
            self._values.setdefault(record, set()).add(value)
            return sorted(self._values[record])

    def remove(self, record: str, value: str | None) -> list[str]:
        with self._lock:
            current = self._values.get(record, set())
            if value is None:
                current.clear()
            else:
                current.discard(value)
            if not current:
                self._values.pop(record, None)
                return []
            return sorted(current)


def txt_value_from_key_auth(key_auth: str) -> str:
    """RFC 8555 §8.4 — base64url(sha256(keyAuthorization)), unpadded."""
    digest = hashlib.sha256(key_auth.encode()).digest()
    return base64.urlsafe_b64encode(digest).decode().rstrip("=")


def record_name_for(fqdn: str, zone: str) -> str:
    """Zone-relative record name for a challenge FQDN.

    `_acme-challenge.grafana.example.com.` in zone `example.com`
        -> `_acme-challenge.grafana`

    Raises ValueError when the name is outside the configured zone. That check
    matters: this endpoint is what publishes DNS records, so it must not be
    usable to write into a zone it was not given.
    """
    name = fqdn.strip().rstrip(".")
    zone = zone.strip().rstrip(".")
    if not name:
        raise ValueError("empty fqdn")
    if name == zone:
        return ""
    if not name.endswith("." + zone):
        raise ValueError(f"'{fqdn}' is outside the configured zone '{zone}'")
    return name[: -(len(zone) + 1)]


def parse_challenge(payload: dict, zone: str) -> tuple[str, str | None]:
    """Return (record_name, value) from either protocol mode.

    value is None for a cleanup that did not carry enough to identify a single
    record, meaning every value at that name should go.
    """
    fqdn = payload.get("fqdn")
    value = payload.get("value")

    if not fqdn:
        # RAW mode: build the challenge name ourselves.
        domain = payload.get("domain")
        if not domain:
            raise ValueError("request has neither 'fqdn' nor 'domain'")
        domain = domain.strip().rstrip(".")
        # A wildcard order presents at the base name, not at `*.`.
        if domain.startswith("*."):
            domain = domain[2:]
        fqdn = domain if domain.startswith(ACME_PREFIX) else f"{ACME_PREFIX}.{domain}"
        key_auth = payload.get("keyAuth")
        value = txt_value_from_key_auth(key_auth) if key_auth else None

    return record_name_for(fqdn, zone), (value or None)


class Handler(BaseHTTPRequestHandler):
    server_version = "dns-httpreq"
    sys_version = ""

    config: Config
    store: ChallengeStore

    # -- plumbing -----------------------------------------------------------

    def log_message(self, fmt: str, *args) -> None:
        # Route through logging rather than stderr, and never log the request
        # line verbatim: it is fine here, but the default handler also logs
        # query strings, which is how challenge material leaks.
        LOG.debug("%s - %s", self.address_string(), fmt % args)

    def _send(self, status: HTTPStatus, payload: dict) -> None:
        body = json.dumps(payload).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _authorized(self) -> bool:
        if not self.config.username:
            return True
        header = self.headers.get("Authorization", "")
        if not header.startswith("Basic "):
            return False
        try:
            decoded = base64.b64decode(header[6:]).decode()
        except Exception:
            return False
        user, _, password = decoded.partition(":")
        # Compare both halves in constant time.
        return (
            hmac.compare_digest(user, self.config.username)
            and hmac.compare_digest(password, self.config.password)
        )

    def _read_json(self) -> dict:
        length = int(self.headers.get("Content-Length") or 0)
        if length > MAX_BODY:
            raise ValueError("request body too large")
        raw = self.rfile.read(length) if length else b""
        if not raw:
            return {}
        return json.loads(raw)

    # -- routes -------------------------------------------------------------

    def do_GET(self) -> None:  # noqa: N802
        if self.path.rstrip("/") in ("/health", ""):
            self._send(HTTPStatus.OK, {"status": "healthy",
                                       "provider": self.config.provider,
                                       "zone": self.config.zone})
        else:
            self._send(HTTPStatus.NOT_FOUND, {"error": "not found"})

    def do_POST(self) -> None:  # noqa: N802
        route = self.path.rstrip("/")
        if route not in ("/present", "/cleanup"):
            self._send(HTTPStatus.NOT_FOUND, {"error": "not found"})
            return

        if not self._authorized():
            self.send_response(HTTPStatus.UNAUTHORIZED)
            self.send_header("WWW-Authenticate", 'Basic realm="dns-httpreq"')
            self.send_header("Content-Length", "0")
            self.end_headers()
            return

        try:
            payload = self._read_json()
        except (ValueError, json.JSONDecodeError) as exc:
            self._send(HTTPStatus.BAD_REQUEST, {"error": f"invalid body: {exc}"})
            return

        try:
            record, value = parse_challenge(payload, self.config.zone)
        except ValueError as exc:
            self._send(HTTPStatus.BAD_REQUEST, {"error": str(exc)})
            return

        try:
            if route == "/present":
                if not value:
                    self._send(HTTPStatus.BAD_REQUEST,
                               {"error": "present requires 'value' or 'keyAuth'"})
                    return
                values = self.store.add(record, value)
                self.server.driver.set_txt(record, values, self.config.ttl)
                # Log the name and how many values, never the values: they are
                # short-lived but they are challenge material.
                LOG.info("present %s (%d value(s))", record or "@", len(values))
            else:
                values = self.store.remove(record, value)
                if values:
                    self.server.driver.set_txt(record, values, self.config.ttl)
                else:
                    self.server.driver.delete_txt(record)
                LOG.info("cleanup %s (%d remaining)", record or "@", len(values))
        except DriverError as exc:
            LOG.error("%s failed for %s: %s", route.lstrip("/"), record or "@", exc)
            self._send(HTTPStatus.BAD_GATEWAY, {"error": str(exc)})
            return
        except Exception as exc:  # noqa: BLE001
            LOG.exception("unexpected failure handling %s", route)
            self._send(HTTPStatus.INTERNAL_SERVER_ERROR, {"error": str(exc)})
            return

        self._send(HTTPStatus.OK, {"status": "ok", "record": record or "@"})


def build_server(config: Config) -> ThreadingHTTPServer:
    driver = get_driver(config.provider, config.zone)

    handler = type("BoundHandler", (Handler,), {
        "config": config,
        "store": ChallengeStore(),
    })
    server = ThreadingHTTPServer(("0.0.0.0", config.port), handler)
    server.driver = driver  # type: ignore[attr-defined]
    return server


def main() -> int:
    logging.basicConfig(
        level=os.environ.get("LOG_LEVEL", "INFO").upper(),
        format="%(asctime)s %(levelname)s %(name)s %(message)s",
    )
    config = Config()
    config.validate()

    try:
        server = build_server(config)
    except DriverError as exc:
        LOG.error("%s", exc)
        return 1

    LOG.info(
        "listening on :%d — provider=%s zone=%s auth=%s",
        config.port, config.provider, config.zone,
        "on" if config.username else "off",
    )
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
