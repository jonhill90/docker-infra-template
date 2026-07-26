"""Driver for pebble-challtestsrv — for testing, never for production.

pebble-challtestsrv is a DNS server with an HTTP management API, published by
the Let's Encrypt team alongside Pebble (their test ACME server). Pointing this
driver at it makes the whole DNS-01 path exercisable offline: Traefik asks the
sidecar to publish a record, the sidecar writes it into challtestsrv, Pebble
queries challtestsrv, and a real certificate is issued — with no domain, no
credentials and no external network.

Selected with DNS_PROVIDER=challtestsrv. The service refuses to start with this
driver unless ALLOW_TEST_DRIVER=true, so it cannot be reached for by accident.

API: https://github.com/letsencrypt/pebble/tree/main/cmd/pebble-challtestsrv
"""

from __future__ import annotations

from .base import Driver


class ChallTestSrvDriver(Driver):
    name = "challtestsrv"

    def __init__(self, zone: str) -> None:
        super().__init__(zone)
        self.api_base = self.env_or("CHALLTESTSRV_URL", "http://challtestsrv:8055")

    def set_txt(self, record_name: str, values: list[str], ttl: int) -> None:
        # challtestsrv holds a single TXT value per host, so it cannot model an
        # apex+wildcard order the way a real provider does. That limitation is
        # the test server's, not this sidecar's: the caller still passes the
        # full set, and the last value wins here.
        host = self.fqdn(record_name)
        for value in values:
            self.request_json(
                f"{self.api_base}/set-txt",
                method="POST",
                body={"host": host, "value": value},
            )

    def delete_txt(self, record_name: str) -> None:
        self.request_json(
            f"{self.api_base}/clear-txt",
            method="POST",
            body={"host": self.fqdn(record_name)},
        )
