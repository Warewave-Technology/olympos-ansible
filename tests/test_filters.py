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


if __name__ == "__main__":
    unittest.main()
