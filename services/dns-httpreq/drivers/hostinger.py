"""Hostinger DNS driver.

Hostinger is the reason this sidecar exists: it is not one of lego's built-in
DNS providers, so a Hostinger-hosted domain cannot use DNS-01 through Traefik
alone, and therefore cannot get certificates for any hostname on a private
address.

API: https://developers.hostinger.com/  (DNS zone endpoints)

The zone endpoint is a whole-record-set PUT. `overwrite: true` replaces every
record of that name and type, which is exactly the semantics set_txt wants and
the reason values are always sent as a complete set.
"""

from __future__ import annotations

from .base import Driver, DriverError

API_BASE = "https://developers.hostinger.com/api/dns/v1"


class HostingerDriver(Driver):
    name = "hostinger"

    def __init__(self, zone: str) -> None:
        super().__init__(zone)
        self.api_key = self.require_env("HOSTINGER_API_KEY")
        # Overridable so the integration test can point at a local fake.
        self.api_base = self.env_or("HOSTINGER_API_BASE", API_BASE)

    def _headers(self) -> dict[str, str]:
        return {"Authorization": f"Bearer {self.api_key}"}

    def _put_zone(self, payload: object) -> None:
        self.request_json(
            f"{self.api_base}/zones/{self.zone}",
            method="PUT",
            body=payload,
            headers=self._headers(),
        )

    def set_txt(self, record_name: str, values: list[str], ttl: int) -> None:
        if not values:
            self.delete_txt(record_name)
            return
        self._put_zone(
            {
                "overwrite": True,
                "zone": [
                    {
                        "name": record_name,
                        "type": "TXT",
                        "ttl": ttl,
                        "records": [{"content": v} for v in values],
                    }
                ],
            }
        )

    def delete_txt(self, record_name: str) -> None:
        # Hostinger has no per-record delete; an overwrite with an empty record
        # list is how a name is cleared.
        try:
            self._put_zone(
                {
                    "overwrite": True,
                    "zone": [
                        {"name": record_name, "type": "TXT", "ttl": 300, "records": []}
                    ],
                }
            )
        except DriverError as exc:
            # Cleanup runs after a challenge succeeds or fails, and a missing
            # record is the desired end state either way. Do not turn that into
            # a failed certificate order.
            if "404" in str(exc):
                return
            raise
