"""Driver registry.

Adding a provider is: write a module here subclassing Driver, give it a `name`,
and add it to DRIVERS. Nothing else in the service needs to change.
"""

from __future__ import annotations

import os

from .base import Driver, DriverError
from .challtestsrv import ChallTestSrvDriver
from .hostinger import HostingerDriver

DRIVERS: dict[str, type[Driver]] = {
    HostingerDriver.name: HostingerDriver,
    ChallTestSrvDriver.name: ChallTestSrvDriver,
}

#: Drivers that must never be selected in a real deployment.
TEST_DRIVERS = {ChallTestSrvDriver.name}


def get_driver(name: str, zone: str) -> Driver:
    """Instantiate a driver by name, refusing test drivers unless opted in."""
    key = (name or "").strip().lower()
    if key not in DRIVERS:
        available = ", ".join(sorted(DRIVERS))
        raise DriverError(
            f"Unknown DNS_PROVIDER '{name}'. Available drivers: {available}. "
            f"If your provider is one lego supports natively, you do not need "
            f"this sidecar — set ACME_DNS_PROVIDER instead. See docs/reference/tls.md."
        )

    if key in TEST_DRIVERS and os.environ.get("ALLOW_TEST_DRIVER", "").lower() != "true":
        raise DriverError(
            f"DNS_PROVIDER '{key}' is a TEST driver and will not publish records to "
            f"real DNS. It is refused unless ALLOW_TEST_DRIVER=true is set explicitly."
        )

    return DRIVERS[key](zone)


__all__ = ["DRIVERS", "TEST_DRIVERS", "Driver", "DriverError", "get_driver"]
