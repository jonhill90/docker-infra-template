#!/usr/bin/env python3
"""Unit tests for the DNS-01 sidecar.

Run: python3 -m unittest discover -s services/dns-httpreq/tests -v

These cover the zone arithmetic, both protocol modes, and the multi-value
behaviour — the parts where being subtly wrong produces a certificate that
fails to issue with an unhelpful error, rather than a crash.
"""

from __future__ import annotations

import base64
import hashlib
import json
import os
import sys
import threading
import unittest
import urllib.error
import urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
SERVICE = os.path.dirname(HERE)
sys.path.insert(0, SERVICE)

os.environ.setdefault("ALLOW_TEST_DRIVER", "true")

import app as sidecar  # noqa: E402
from drivers import DriverError, get_driver  # noqa: E402
from drivers.base import Driver  # noqa: E402


class RecordingDriver(Driver):
    """Captures calls instead of talking to a provider."""

    name = "recording"

    def __init__(self, zone: str) -> None:
        super().__init__(zone)
        self.state: dict[str, list[str]] = {}
        self.calls: list[tuple[str, str, tuple]] = []
        self.fail_next = False

    def set_txt(self, record_name, values, ttl):
        self.calls.append(("set", record_name, tuple(values)))
        if self.fail_next:
            self.fail_next = False
            raise DriverError("provider refused the change")
        self.state[record_name] = list(values)

    def delete_txt(self, record_name):
        self.calls.append(("delete", record_name, ()))
        self.state.pop(record_name, None)


# ---------------------------------------------------------------------------


class TestRecordName(unittest.TestCase):
    def test_subdomain(self):
        self.assertEqual(
            sidecar.record_name_for("_acme-challenge.grafana.example.com.", "example.com"),
            "_acme-challenge.grafana",
        )

    def test_apex(self):
        self.assertEqual(
            sidecar.record_name_for("_acme-challenge.example.com.", "example.com"),
            "_acme-challenge",
        )

    def test_trailing_dot_optional_on_both_sides(self):
        self.assertEqual(
            sidecar.record_name_for("_acme-challenge.example.com", "example.com."),
            "_acme-challenge",
        )

    def test_zone_itself(self):
        self.assertEqual(sidecar.record_name_for("example.com.", "example.com"), "")

    def test_rejects_name_outside_zone(self):
        # This is the security-relevant case: the sidecar publishes DNS, so it
        # must refuse to write into a zone it was not configured for.
        with self.assertRaises(ValueError):
            sidecar.record_name_for("_acme-challenge.attacker.test.", "example.com")

    def test_rejects_suffix_lookalike(self):
        # notexample.com must not be treated as inside example.com.
        with self.assertRaises(ValueError):
            sidecar.record_name_for("_acme-challenge.notexample.com.", "example.com")

    def test_rejects_empty(self):
        with self.assertRaises(ValueError):
            sidecar.record_name_for("", "example.com")


class TestChallengeValue(unittest.TestCase):
    def test_matches_rfc8555(self):
        key_auth = "token.thumbprint"
        expected = (
            base64.urlsafe_b64encode(hashlib.sha256(key_auth.encode()).digest())
            .decode()
            .rstrip("=")
        )
        self.assertEqual(sidecar.txt_value_from_key_auth(key_auth), expected)

    def test_is_unpadded(self):
        self.assertNotIn("=", sidecar.txt_value_from_key_auth("anything"))


class TestParseChallenge(unittest.TestCase):
    ZONE = "example.com"

    def test_default_mode(self):
        record, value = sidecar.parse_challenge(
            {"fqdn": "_acme-challenge.grafana.example.com.", "value": "abc"}, self.ZONE
        )
        self.assertEqual(record, "_acme-challenge.grafana")
        self.assertEqual(value, "abc")

    def test_raw_mode_computes_value(self):
        record, value = sidecar.parse_challenge(
            {"domain": "grafana.example.com", "token": "t", "keyAuth": "k"}, self.ZONE
        )
        self.assertEqual(record, "_acme-challenge.grafana")
        self.assertEqual(value, sidecar.txt_value_from_key_auth("k"))

    def test_raw_mode_wildcard_presents_at_base_name(self):
        # A wildcard order challenges the base name, not "*.".
        record, _ = sidecar.parse_challenge(
            {"domain": "*.example.com", "keyAuth": "k"}, self.ZONE
        )
        self.assertEqual(record, "_acme-challenge")

    def test_raw_mode_does_not_double_prefix(self):
        record, _ = sidecar.parse_challenge(
            {"domain": "_acme-challenge.example.com", "keyAuth": "k"}, self.ZONE
        )
        self.assertEqual(record, "_acme-challenge")

    def test_missing_identifiers(self):
        with self.assertRaises(ValueError):
            sidecar.parse_challenge({"token": "t"}, self.ZONE)


class TestChallengeStore(unittest.TestCase):
    def test_two_values_at_one_name_coexist(self):
        # The apex + wildcard case. The reference implementation this was
        # generalized from overwrote here, which breaks a SAN certificate
        # covering both names.
        store = sidecar.ChallengeStore()
        self.assertEqual(store.add("_acme-challenge", "one"), ["one"])
        self.assertEqual(store.add("_acme-challenge", "two"), ["one", "two"])

    def test_removing_one_leaves_the_other(self):
        store = sidecar.ChallengeStore()
        store.add("_acme-challenge", "one")
        store.add("_acme-challenge", "two")
        self.assertEqual(store.remove("_acme-challenge", "one"), ["two"])

    def test_removing_last_empties(self):
        store = sidecar.ChallengeStore()
        store.add("_acme-challenge", "one")
        self.assertEqual(store.remove("_acme-challenge", "one"), [])

    def test_remove_without_value_clears_all(self):
        store = sidecar.ChallengeStore()
        store.add("_acme-challenge", "one")
        store.add("_acme-challenge", "two")
        self.assertEqual(store.remove("_acme-challenge", None), [])

    def test_add_is_idempotent(self):
        store = sidecar.ChallengeStore()
        store.add("x", "v")
        self.assertEqual(store.add("x", "v"), ["v"])


class TestDriverRegistry(unittest.TestCase):
    def test_unknown_driver_names_alternatives(self):
        with self.assertRaises(DriverError) as ctx:
            get_driver("nope", "example.com")
        self.assertIn("hostinger", str(ctx.exception))

    def test_test_driver_refused_without_opt_in(self):
        saved = os.environ.pop("ALLOW_TEST_DRIVER", None)
        try:
            with self.assertRaises(DriverError) as ctx:
                get_driver("challtestsrv", "example.com")
            self.assertIn("TEST driver", str(ctx.exception))
        finally:
            if saved is not None:
                os.environ["ALLOW_TEST_DRIVER"] = saved

    def test_hostinger_requires_api_key(self):
        saved = os.environ.pop("HOSTINGER_API_KEY", None)
        try:
            with self.assertRaises(DriverError):
                get_driver("hostinger", "example.com")
        finally:
            if saved is not None:
                os.environ["HOSTINGER_API_KEY"] = saved

    def test_driver_fqdn_helper(self):
        os.environ["HOSTINGER_API_KEY"] = "k"
        try:
            d = get_driver("hostinger", "example.com")
            self.assertEqual(d.fqdn("_acme-challenge"), "_acme-challenge.example.com.")
            self.assertEqual(d.fqdn(""), "example.com.")
        finally:
            os.environ.pop("HOSTINGER_API_KEY", None)


# ---------------------------------------------------------------------------
# End-to-end over real HTTP, driving the server exactly as lego would.
# ---------------------------------------------------------------------------


class TestHttpEndpoints(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.config = sidecar.Config()
        cls.config.zone = "example.com"
        cls.config.provider = "recording"
        cls.config.ttl = 120
        cls.config.port = 0
        cls.config.username = ""
        cls.config.password = ""

        cls.driver = RecordingDriver("example.com")
        handler = type("BoundHandler", (sidecar.Handler,), {
            "config": cls.config,
            "store": sidecar.ChallengeStore(),
        })
        from http.server import ThreadingHTTPServer

        cls.server = ThreadingHTTPServer(("127.0.0.1", 0), handler)
        cls.server.driver = cls.driver
        cls.port = cls.server.server_address[1]
        cls.thread = threading.Thread(target=cls.server.serve_forever, daemon=True)
        cls.thread.start()

    @classmethod
    def tearDownClass(cls):
        cls.server.shutdown()
        cls.server.server_close()

    def url(self, path):
        return f"http://127.0.0.1:{self.port}{path}"

    def post(self, path, payload, headers=None):
        req = urllib.request.Request(
            self.url(path),
            data=json.dumps(payload).encode(),
            headers={"Content-Type": "application/json", **(headers or {})},
            method="POST",
        )
        try:
            with urllib.request.urlopen(req, timeout=5) as resp:
                return resp.status, json.loads(resp.read() or b"{}")
        except urllib.error.HTTPError as exc:
            return exc.code, json.loads(exc.read() or b"{}")

    def setUp(self):
        self.driver.state.clear()
        self.driver.calls.clear()
        type(self).server.RequestHandlerClass.store = sidecar.ChallengeStore()

    def test_health(self):
        with urllib.request.urlopen(self.url("/health"), timeout=5) as resp:
            body = json.loads(resp.read())
        self.assertEqual(resp.status, 200)
        self.assertEqual(body["status"], "healthy")

    def test_present_then_cleanup(self):
        status, _ = self.post("/present",
                              {"fqdn": "_acme-challenge.example.com.", "value": "v1"})
        self.assertEqual(status, 200)
        self.assertEqual(self.driver.state["_acme-challenge"], ["v1"])

        status, _ = self.post("/cleanup",
                              {"fqdn": "_acme-challenge.example.com.", "value": "v1"})
        self.assertEqual(status, 200)
        self.assertNotIn("_acme-challenge", self.driver.state)

    def test_two_challenges_same_name(self):
        # The apex + wildcard order: both values must be published together.
        self.post("/present", {"fqdn": "_acme-challenge.example.com.", "value": "v1"})
        self.post("/present", {"fqdn": "_acme-challenge.example.com.", "value": "v2"})
        self.assertEqual(self.driver.state["_acme-challenge"], ["v1", "v2"])

        # Cleaning one must leave the other in place, not delete the name.
        self.post("/cleanup", {"fqdn": "_acme-challenge.example.com.", "value": "v1"})
        self.assertEqual(self.driver.state["_acme-challenge"], ["v2"])
        self.assertNotIn(("delete", "_acme-challenge", ()), self.driver.calls)

        self.post("/cleanup", {"fqdn": "_acme-challenge.example.com.", "value": "v2"})
        self.assertIn(("delete", "_acme-challenge", ()), self.driver.calls)

    def test_raw_mode_over_http(self):
        status, _ = self.post("/present",
                              {"domain": "grafana.example.com", "token": "t", "keyAuth": "k"})
        self.assertEqual(status, 200)
        self.assertEqual(
            self.driver.state["_acme-challenge.grafana"],
            [sidecar.txt_value_from_key_auth("k")],
        )

    def test_out_of_zone_is_rejected(self):
        status, body = self.post("/present",
                                 {"fqdn": "_acme-challenge.attacker.test.", "value": "v"})
        self.assertEqual(status, 400)
        self.assertIn("outside the configured zone", body["error"])
        self.assertEqual(self.driver.calls, [])

    def test_present_without_value_is_rejected(self):
        status, _ = self.post("/present", {"fqdn": "_acme-challenge.example.com."})
        self.assertEqual(status, 400)

    def test_malformed_body(self):
        req = urllib.request.Request(
            self.url("/present"), data=b"not json",
            headers={"Content-Type": "application/json"}, method="POST")
        try:
            with urllib.request.urlopen(req, timeout=5) as resp:
                status = resp.status
        except urllib.error.HTTPError as exc:
            status = exc.code
        self.assertEqual(status, 400)

    def test_unknown_route(self):
        status, _ = self.post("/whatever", {})
        self.assertEqual(status, 404)

    def test_driver_failure_is_502_not_500(self):
        # lego retries on failure; a provider outage must be reported as an
        # upstream problem rather than surfacing as a sidecar crash.
        self.driver.fail_next = True
        status, body = self.post("/present",
                                 {"fqdn": "_acme-challenge.example.com.", "value": "v"})
        self.assertEqual(status, 502)
        self.assertIn("provider refused", body["error"])


class TestBasicAuth(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.config = sidecar.Config()
        cls.config.zone = "example.com"
        cls.config.provider = "recording"
        cls.config.ttl = 120
        cls.config.username = "lego"
        cls.config.password = "s3cret"

        handler = type("AuthHandler", (sidecar.Handler,), {
            "config": cls.config,
            "store": sidecar.ChallengeStore(),
        })
        from http.server import ThreadingHTTPServer

        cls.server = ThreadingHTTPServer(("127.0.0.1", 0), handler)
        cls.server.driver = RecordingDriver("example.com")
        cls.port = cls.server.server_address[1]
        cls.thread = threading.Thread(target=cls.server.serve_forever, daemon=True)
        cls.thread.start()

    @classmethod
    def tearDownClass(cls):
        cls.server.shutdown()
        cls.server.server_close()

    def post(self, headers):
        req = urllib.request.Request(
            f"http://127.0.0.1:{self.port}/present",
            data=json.dumps({"fqdn": "_acme-challenge.example.com.", "value": "v"}).encode(),
            headers={"Content-Type": "application/json", **headers},
            method="POST",
        )
        try:
            with urllib.request.urlopen(req, timeout=5) as resp:
                return resp.status
        except urllib.error.HTTPError as exc:
            return exc.code

    def test_rejects_missing_credentials(self):
        self.assertEqual(self.post({}), 401)

    def test_rejects_wrong_password(self):
        token = base64.b64encode(b"lego:wrong").decode()
        self.assertEqual(self.post({"Authorization": f"Basic {token}"}), 401)

    def test_accepts_correct_credentials(self):
        token = base64.b64encode(b"lego:s3cret").decode()
        self.assertEqual(self.post({"Authorization": f"Basic {token}"}), 200)


class TestConfigValidation(unittest.TestCase):
    def _config(self, **env):
        saved = {k: os.environ.get(k) for k in
                 ("BASE_DOMAIN", "DNS_PROVIDER", "HTTPREQ_USERNAME", "HTTPREQ_PASSWORD")}
        try:
            for k in saved:
                os.environ.pop(k, None)
            os.environ.update(env)
            cfg = sidecar.Config()
            cfg.validate()
            return None
        except SystemExit as exc:
            return str(exc)
        finally:
            for k, v in saved.items():
                os.environ.pop(k, None)
                if v is not None:
                    os.environ[k] = v

    def test_requires_base_domain(self):
        self.assertIn("BASE_DOMAIN", self._config(DNS_PROVIDER="hostinger") or "")

    def test_requires_provider(self):
        self.assertIn("DNS_PROVIDER", self._config(BASE_DOMAIN="example.com") or "")

    def test_rejects_half_configured_auth(self):
        msg = self._config(BASE_DOMAIN="example.com", DNS_PROVIDER="hostinger",
                           HTTPREQ_USERNAME="lego")
        self.assertIn("must be set together", msg or "")

    def test_accepts_complete_config(self):
        self.assertIsNone(
            self._config(BASE_DOMAIN="example.com", DNS_PROVIDER="hostinger"))


if __name__ == "__main__":
    unittest.main(verbosity=2)
