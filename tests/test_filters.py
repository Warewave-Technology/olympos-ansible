"""Unit tests for filter_plugins/olympos.py (stdlib only).

Run from the project root: python3 -m unittest tests/test_filters.py
"""
import importlib.util
import pathlib
import unittest

_PATH = pathlib.Path(__file__).resolve().parent.parent / "filter_plugins" / "olympos.py"


def _load():
    spec = importlib.util.spec_from_file_location("olympos_filters", _PATH)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class AssetVersionTest(unittest.TestCase):
    def setUp(self):
        self.f = _load().olympos_asset_version

    def test_final(self):
        self.assertEqual(self.f("v0.1.0"), "0.1.0")

    def test_prerelease_dash_becomes_dot(self):
        self.assertEqual(self.f("v0.1.0-rc.4"), "0.1.0.rc.4")

    def test_tag_without_v_raises(self):
        with self.assertRaises(ValueError):
            self.f("0.1.0")

    def test_empty_or_non_string_raises(self):
        for bad in ("", "v", None, 1):
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                self.f(bad)


class PackageNameTest(unittest.TestCase):
    def setUp(self):
        self.f = _load().olympos_package_name

    def test_deb_arm64(self):
        self.assertEqual(self.f("v0.1.0", "debian", "arm64"), "olympos-server_0.1.0-1_arm64.deb")

    def test_deb_amd64_prerelease(self):
        self.assertEqual(self.f("v0.1.0-rc.4", "debian", "amd64"), "olympos-server_0.1.0.rc.4-1_amd64.deb")

    def test_rpm_amd64_prerelease(self):
        self.assertEqual(self.f("v0.1.0-rc.4", "redhat", "amd64"), "olympos-server-0.1.0.rc.4-1.x86_64.rpm")

    def test_rpm_arm64_final(self):
        self.assertEqual(self.f("v0.1.0", "redhat", "arm64"), "olympos-server-0.1.0-1.aarch64.rpm")

    def test_tag_without_v_raises(self):
        with self.assertRaises(ValueError):
            self.f("0.1.0", "debian", "amd64")

    def test_unknown_family_or_arch_raises(self):
        with self.assertRaises(ValueError):
            self.f("v0.1.0", "suse", "amd64")
        with self.assertRaises(ValueError):
            self.f("v0.1.0", "debian", "x86_64")

    def test_runner_deb_and_rpm(self):
        # The release publishes the runner's packages next to the server's, named the same way.
        self.assertEqual(self.f("v0.7.0", "debian", "amd64", "olympos-runner"), "olympos-runner_0.7.0-1_amd64.deb")
        self.assertEqual(self.f("v0.7.0-rc.2", "redhat", "arm64", "olympos-runner"),
                         "olympos-runner-0.7.0.rc.2-1.aarch64.rpm")

    def test_unknown_package_raises(self):
        with self.assertRaises(ValueError):
            self.f("v0.7.0", "debian", "amd64", "olympos-agent")


class CaFromDerTest(unittest.TestCase):
    def setUp(self):
        self.f = _load().olympos_ca_from_der

    def test_pem_of_the_der_in_base64(self):
        import base64
        der = bytes(range(256)) * 3
        # encode(cert_der, 'base64') as psql prints it: wrapped at 76 characters.
        b64 = base64.b64encode(der).decode()
        psql = "\n".join(b64[i:i + 76] for i in range(0, len(b64), 76))
        pem = base64.b64decode(self.f(psql)).decode()
        lines = pem.splitlines()
        self.assertEqual(lines[0], "-----BEGIN CERTIFICATE-----")
        self.assertEqual(lines[-1], "-----END CERTIFICATE-----")
        self.assertTrue(all(len(ln) <= 64 for ln in lines[1:-1]))
        self.assertEqual(base64.b64decode("".join(lines[1:-1])), der)
        self.assertTrue(pem.endswith("\n"))

    def test_empty_raises(self):
        for bad in ("", "  \n", None):
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                self.f(bad)

    def test_not_base64_raises(self):
        with self.assertRaises(ValueError):
            self.f("not base64!")


class PgMajorTest(unittest.TestCase):
    def setUp(self):
        self.f = _load().olympos_pg_major

    def test_tool_version(self):
        self.assertEqual(self.f("pg_dump (PostgreSQL) 17.4"), 17)

    def test_server_version(self):
        self.assertEqual(self.f("16.4 (Ubuntu 16.4-1.pgdg24.04+1)"), 16)

    def test_nothing(self):
        for bad in ("", None, "unknown"):
            with self.subTest(bad=bad):
                self.assertEqual(self.f(bad), 0)


def _manifest(run_id, finished_at, **over):
    m = {
        "format": "olympos.backup.manifest/v1",
        "run_id": run_id,
        "target": {"id": "olympos-self"},
        "engine": "postgresql",
        "finished_at": finished_at,
        "blob": {"path": f"p/olympos/olympos/olympos-db/postgresql/2026/11/23/{run_id}.zip", "ext": "zip",
                 "sha256": "a" * 64},
        "details": {"system": "olympos-self", "database": "olympos"},
    }
    m.update(over)
    return m


class PickBackupTest(unittest.TestCase):
    def setUp(self):
        mod = _load()
        self.pick = mod.olympos_pick_backup
        self.problem = mod.olympos_self_copy_problem

    def test_latest_wins_across_sources(self):
        old = {"manifest": _manifest("r1", "2026-11-22T03:00:00.5Z"), "source_index": 0}
        new = {"manifest": _manifest("r2", "2026-11-23T03:00:00Z"), "source_index": 1}
        self.assertIs(self.pick([old, new]), new)

    def test_fraction_digits_do_not_change_the_order(self):
        # Go drops trailing zeros: 03:00:00Z is earlier than 03:00:00.1Z, although "Z" sorts after ".".
        a = {"manifest": _manifest("r1", "2026-11-23T03:00:00Z"), "source_index": 0}
        b = {"manifest": _manifest("r2", "2026-11-23T03:00:00.1Z"), "source_index": 0}
        self.assertIs(self.pick([a, b]), b)

    def test_tie_goes_to_the_first_source(self):
        a = {"manifest": _manifest("r1", "2026-11-23T03:00:00Z"), "source_index": 1}
        b = {"manifest": _manifest("r1", "2026-11-23T03:00:00Z"), "source_index": 0}
        self.assertIs(self.pick([a, b]), b)

    def test_pinned_run(self):
        old = {"manifest": _manifest("R1", "2026-11-22T03:00:00Z"), "source_index": 0}
        new = {"manifest": _manifest("r2", "2026-11-23T03:00:00Z"), "source_index": 0}
        self.assertIs(self.pick([old, new], "r1"), old)
        self.assertEqual(self.pick([old, new], "r3"), {})

    def test_other_targets_and_test_runs_are_ignored(self):
        other = {"manifest": _manifest("r9", "2026-11-24T00:00:00Z", target={"id": "x"}), "source_index": 0}
        test = {"manifest": _manifest("r8", "2026-11-24T00:00:00Z", test=True), "source_index": 0}
        good = {"manifest": _manifest("r1", "2026-11-20T00:00:00Z"), "source_index": 0}
        self.assertIs(self.pick([other, test, good]), good)
        self.assertEqual(self.pick([other, test]), {})
        self.assertEqual(self.pick([]), {})

    def test_problems(self):
        self.assertEqual(self.problem(_manifest("r1", "2026-11-20T00:00:00Z")), "")
        self.assertIn("sha256", self.problem(_manifest("r1", "2026-11-20T00:00:00Z", blob={"path": "x.zip", "ext": "zip"})))
        self.assertIn("finished_at", self.problem(_manifest("r1", "yesterday")))
        self.assertIn("format", self.problem(_manifest("r1", "2026-11-20T00:00:00Z", format="v0")))
        self.assertIn("database", self.problem(_manifest("r1", "2026-11-20T00:00:00Z", details={"database": "../x"})))
        self.assertEqual(self.problem([]), "not a JSON object")


class ResolveTest(unittest.TestCase):
    def setUp(self):
        self.f = _load().olympos_resolve

    def test_localhost_resolves_to_loopback(self):
        self.assertIn("127.0.0.1", self.f("localhost"))

    def test_invalid_name_resolves_to_nothing(self):
        self.assertEqual(self.f("olympos.test.invalid"), [])

    def test_result_is_sorted_and_unique(self):
        ips = self.f("localhost")
        self.assertEqual(ips, sorted(set(ips)))



class DnsWrongTest(unittest.TestCase):
    def setUp(self):
        self.f = _load().olympos_dns_wrong

    def test_right_name_is_not_listed(self):
        self.assertEqual(self.f({"a.example": ["10.0.0.4"]}, "10.0.0.4"), [])

    def test_ipv6_answers_are_ignored(self):
        self.assertEqual(self.f({"a.example": ["10.0.0.4", "fd00::4"]}, "10.0.0.4"), [])

    def test_other_or_extra_address_is_wrong(self):
        self.assertEqual(self.f({"a.example": ["10.0.0.4", "10.0.0.9"], "b.example": ["10.0.0.9"]}, "10.0.0.4"),
                         ["a.example", "b.example"])

    def test_unresolved_name_is_wrong(self):
        self.assertEqual(self.f({"a.example": []}, "10.0.0.4"), ["a.example"])


class AzErrorTest(unittest.TestCase):
    def setUp(self):
        self.f = _load().olympos_az_error

    def test_legacy_admin_consent_body_gives_reason_and_code_only(self):
        body = ('{"ClientData":{"userObjectId":"99999999-0000-4000-8000-000000000009","tenantId":"t"},'
                '"message":"The user has no rights.","errorCode":"Authorization_RequestDenied",'
                '"localizedErrorDetails":{"errorDetail":"x"},"timeStampUtc":"2026-11-27T10:00:00Z",'
                '"clientRequestId":"c0ffee00-0000-4000-8000-000000000001",'
                '"internalTransactionId":"d00d0000-0000-4000-8000-000000000002"}')
        got = self.f("ERROR: Forbidden(" + body + ")\n")
        self.assertEqual(got, "Forbidden: Authorization_RequestDenied")

    def test_graph_body_gives_error_code(self):
        body = ('{"error":{"code":"Authorization_RequestDenied","message":"Insufficient privileges.",'
                '"innerError":{"date":"2026-11-21T00:00:00","request-id":"r"}}}')
        self.assertEqual(self.f("ERROR: Forbidden(" + body + ")"), "Forbidden: Authorization_RequestDenied")

    def test_body_on_the_next_lines(self):
        self.assertEqual(self.f('ERROR: Bad Request(\n{"errorCode":\n "Authorization_RequestDenied"}\n)'),
                         "Bad Request: Authorization_RequestDenied")

    def test_body_without_reason(self):
        self.assertEqual(self.f('{"error":{"code":"Request_BadRequest"}}'), "Request_BadRequest")

    def test_plain_text_is_kept(self):
        self.assertEqual(self.f("ERROR: Insufficient privileges to complete the operation.\n"),
                         "Insufficient privileges to complete the operation.")

    def test_broken_json_is_cut_at_the_brace(self):
        self.assertEqual(self.f('ERROR: Bad Request({"userObjectId": "u", '), "Bad Request")

    def test_long_line_is_truncated(self):
        got = self.f("ERROR: " + "x" * 500)
        self.assertEqual(len(got), 200)
        self.assertTrue(got.endswith("..."))

    def test_empty(self):
        self.assertEqual(self.f(""), "no error text")
        self.assertEqual(self.f(None), "no error text")

class ReportPolicyTest(unittest.TestCase):
    def setUp(self):
        self.f = _load().olympos_report_policy

    def test_no_policy_gets_both_rules(self):
        got = self.f({}, "olympos-reports", 2557)
        self.assertTrue(got["differs"])
        names = [r["name"] for r in got["policy"]["rules"]]
        self.assertEqual(names, ["olympos-report", "olympos-previous-versions"])
        report = got["policy"]["rules"][0]["definition"]
        self.assertEqual(report["filters"]["blobIndexMatch"], [{"name": "olympos-tier", "op": "==", "value": "report"}])
        self.assertEqual(report["actions"]["baseBlob"]["delete"]["daysAfterCreationGreaterThan"], 2557)
        prev = got["policy"]["rules"][1]["definition"]
        self.assertEqual(prev["filters"]["prefixMatch"], ["olympos-reports/"])

    def test_same_rules_with_arm_floats_and_extra_keys_are_unchanged(self):
        first = self.f(None, "c", 2557)["policy"]
        arm = {"policy": {"rules": [dict(r, extra=None) for r in first["rules"]]}, "lastModifiedTime": "x"}
        arm["policy"]["rules"][0]["definition"]["actions"]["baseBlob"]["delete"]["daysAfterCreationGreaterThan"] = 2557.0
        self.assertFalse(self.f(arm, "c", 2557)["differs"])

    def test_other_days_change_the_rule(self):
        first = {"policy": self.f(None, "c", 2557)["policy"]}
        got = self.f(first, "c", 3000)
        self.assertTrue(got["differs"])
        self.assertEqual(len(got["policy"]["rules"]), 2)

    def test_foreign_rules_are_kept(self):
        foreign = {"name": "keep-me", "enabled": True, "type": "Lifecycle", "definition": {}}
        got = self.f({"policy": {"rules": [foreign]}}, "c", 2557)
        self.assertTrue(got["differs"])
        self.assertEqual(got["policy"]["rules"][0], foreign)
        self.assertEqual(len(got["policy"]["rules"]), 3)


if __name__ == "__main__":
    unittest.main()
