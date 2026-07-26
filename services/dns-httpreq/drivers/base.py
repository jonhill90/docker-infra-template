"""Driver interface for DNS providers.

A driver's only job is to make the TXT records at one name equal a given set of
values. Everything else — the lego wire protocol, zone arithmetic, tracking
which challenges are outstanding — is handled by the caller, so a new provider
is roughly forty lines.

Record names passed to a driver are RELATIVE to the zone: `_acme-challenge`, or
`_acme-challenge.grafana`. Never fully qualified, never with a trailing dot.
"""

from __future__ import annotations

import json
import os
import urllib.error
import urllib.request
from abc import ABC, abstractmethod


class DriverError(RuntimeError):
    """A provider rejected a change, or could not be reached."""


class Driver(ABC):
    """Base class for provider drivers.

    Subclasses implement set_txt and delete_txt. Both must be idempotent:
    ACME clients retry, and a challenge may be presented twice.
    """

    #: Registry key, matched against the DNS_PROVIDER environment variable.
    name: str = ""

    def __init__(self, zone: str) -> None:
        self.zone = zone.rstrip(".")

    @abstractmethod
    def set_txt(self, record_name: str, values: list[str], ttl: int) -> None:
        """Make the TXT records at record_name exactly `values`.

        This replaces rather than appends. A name can legitimately need two
        values at once — issuing a certificate covering both `example.com` and
        `*.example.com` puts two challenges at `_acme-challenge` — so the
        caller passes the full desired set every time.
        """

    @abstractmethod
    def delete_txt(self, record_name: str) -> None:
        """Remove every TXT record at record_name. Must not fail if absent."""

    def fqdn(self, record_name: str) -> str:
        """Fully-qualified name, with trailing dot."""
        return f"{record_name}.{self.zone}." if record_name else f"{self.zone}."

    # -- helpers for subclasses ---------------------------------------------

    @staticmethod
    def request_json(
        url: str,
        method: str = "GET",
        body: object | None = None,
        headers: dict[str, str] | None = None,
        timeout: int = 30,
    ) -> object:
        """Make a JSON HTTP request and return the decoded response.

        Provider errors are re-raised as DriverError carrying the response
        body, because a bare HTTPError tells you nothing about which field the
        provider objected to.
        """
        data = None
        hdrs = {"Accept": "application/json"}
        if body is not None:
            data = json.dumps(body).encode()
            hdrs["Content-Type"] = "application/json"
        hdrs.update(headers or {})

        req = urllib.request.Request(url, data=data, headers=hdrs, method=method)
        try:
            with urllib.request.urlopen(req, timeout=timeout) as resp:
                raw = resp.read()
        except urllib.error.HTTPError as exc:
            detail = exc.read().decode("utf-8", "replace")[:500]
            raise DriverError(f"{method} {url} -> HTTP {exc.code}: {detail}") from exc
        except urllib.error.URLError as exc:
            raise DriverError(f"{method} {url} unreachable: {exc.reason}") from exc

        if not raw:
            return None
        try:
            return json.loads(raw)
        except json.JSONDecodeError:
            return raw.decode("utf-8", "replace")

    @staticmethod
    def env_or(name: str, default: str) -> str:
        """Environment value, falling back to a default when unset or blank."""
        return os.environ.get(name, "").strip() or default

    @staticmethod
    def require_env(name: str) -> str:
        value = os.environ.get(name, "").strip()
        if not value:
            raise DriverError(
                f"{name} is required by this driver but is unset. "
                f"Put it in the encrypted secrets file — see docs/reference/tls.md."
            )
        return value
