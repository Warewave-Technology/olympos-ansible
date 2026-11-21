"""Filters that turn a release tag into the asset names the Olympos release workflow publishes."""
from __future__ import annotations

_DEB_ARCH = {"amd64": "amd64", "arm64": "arm64"}
_RPM_ARCH = {"amd64": "x86_64", "arm64": "aarch64"}


def olympos_asset_version(tag):
    """v0.1.0 -> 0.1.0; v0.1.0-rc.4 -> 0.1.0.rc.4 (GitHub replaces the pre-release dash)."""
    if not isinstance(tag, str) or not tag.startswith("v") or len(tag) < 2:
        raise ValueError(f"olympos_version must be a release tag starting with 'v' (for example v0.1.0), got {tag!r}")
    return tag[1:].replace("-", ".")


def olympos_package_name(tag, family, arch):
    """Package file name for a tag, OS family (debian|redhat) and asset arch (amd64|arm64)."""
    version = olympos_asset_version(tag)
    if arch not in _DEB_ARCH:
        raise ValueError(f"unsupported architecture {arch!r}, expected amd64 or arm64")
    if family == "debian":
        return f"olympos-server_{version}-1_{_DEB_ARCH[arch]}.deb"
    if family == "redhat":
        return f"olympos-server-{version}-1.{_RPM_ARCH[arch]}.rpm"
    raise ValueError(f"unsupported OS family {family!r}, expected debian or redhat")


class FilterModule:
    def filters(self):
        return {
            "olympos_asset_version": olympos_asset_version,
            "olympos_package_name": olympos_package_name,
        }
