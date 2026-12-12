"""Filters that turn a release tag into the asset names the Olympos release workflow publishes, the CA of the
server's database into a runner's --ca value, and that pick
the olympos-self backup recover.yml restores, a resolver for the DNS wait of vm.yml, a short form of an az
error, and the lifecycle policy of the report storage account."""
from __future__ import annotations

import base64
import json
import re
import socket

_DEB_ARCH = {"amd64": "amd64", "arm64": "arm64"}
_RPM_ARCH = {"amd64": "x86_64", "arm64": "aarch64"}


def olympos_asset_version(tag):
    """v0.1.0 -> 0.1.0; v0.1.0-rc.4 -> 0.1.0.rc.4 (GitHub replaces the pre-release dash)."""
    if not isinstance(tag, str) or not tag.startswith("v") or len(tag) < 2:
        raise ValueError(f"olympos_version must be a release tag starting with 'v' (for example v0.1.0), got {tag!r}")
    return tag[1:].replace("-", ".")


_PACKAGES = ("olympos-server", "olympos-runner")


def olympos_package_name(tag, family, arch, package="olympos-server"):
    """Package file name for a tag, OS family (debian|redhat), asset arch (amd64|arm64) and package
    (olympos-server or olympos-runner, which the release publishes the same way)."""
    version = olympos_asset_version(tag)
    if package not in _PACKAGES:
        raise ValueError(f"unknown package {package!r}, expected one of {', '.join(_PACKAGES)}")
    if arch not in _DEB_ARCH:
        raise ValueError(f"unsupported architecture {arch!r}, expected amd64 or arm64")
    if family == "debian":
        return f"{package}_{version}-1_{_DEB_ARCH[arch]}.deb"
    if family == "redhat":
        return f"{package}-{version}-1.{_RPM_ARCH[arch]}.rpm"
    raise ValueError(f"unsupported OS family {family!r}, expected debian or redhat")


def olympos_ca_from_der(der_base64):
    """The --ca value of a runner's install command (base64 of the CA's PEM) from the CA certificate as
    PostgreSQL prints a bytea column with encode(cert_der, 'base64'): base64 of the DER, wrapped at 76."""
    der = base64.b64decode("".join((der_base64 or "").split()), validate=True)
    if not der:
        raise ValueError("no CA certificate: the server's pki_ca table is empty (has the server started once?)")
    body = base64.b64encode(der).decode()
    pem = "-----BEGIN CERTIFICATE-----\n" + "\n".join(body[i:i + 64] for i in range(0, len(body), 64)) \
        + "\n-----END CERTIFICATE-----\n"
    return base64.b64encode(pem.encode()).decode()


# The manifest of an olympos-self copy (internal/backup/manifest.go and self.go in the Olympos repository).
SELF_MANIFEST_FORMAT = "olympos.backup.manifest/v1"
SELF_TARGET_ID = "olympos-self"


def olympos_pg_major(version):
    """Major version from a PostgreSQL version string: "pg_dump (PostgreSQL) 17.4" -> 17,
    "16.4 (Ubuntu 16.4-1.pgdg24.04+1)" -> 16; 0 when there is none."""
    m = re.search(r"(?<![0-9.])([0-9]+)(?:\.[0-9]+)*", version or "")
    return int(m.group(1)) if m else 0


def _time_key(stamp):
    """RFC 3339 UTC time as Go writes it (fraction of 0 to 9 digits, "Z") -> a key that sorts by time."""
    m = re.fullmatch(r"(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2})(?:\.(\d{1,9}))?Z", stamp or "")
    if not m:
        return None
    return m.group(1) + (m.group(2) or "").ljust(9, "0")


def olympos_self_copy_problem(manifest):
    """Why a manifest is not a restorable olympos-self copy ("" when it is one)."""
    if not isinstance(manifest, dict):
        return "not a JSON object"
    if manifest.get("format") != SELF_MANIFEST_FORMAT:
        return f"format is {manifest.get('format')!r}, not {SELF_MANIFEST_FORMAT}"
    if (manifest.get("target") or {}).get("id") != SELF_TARGET_ID:
        return f"target.id is {(manifest.get('target') or {}).get('id')!r}, not {SELF_TARGET_ID}"
    if manifest.get("engine") != "postgresql":
        return f"engine is {manifest.get('engine')!r}, not postgresql"
    if manifest.get("test"):
        return "a test run (schema only)"
    blob = manifest.get("blob") or {}
    if not re.fullmatch(r"[0-9a-f]{64}", str(blob.get("sha256", ""))):
        return "blob.sha256 is missing"
    if not blob.get("path") or blob.get("ext") != "zip":
        return "blob.path is missing or the blob is not a zip"
    if not re.fullmatch(r"[A-Za-z0-9._-]+", str((manifest.get("details") or {}).get("database", ""))):
        return "details.database is missing"
    if _time_key(manifest.get("finished_at")) is None:
        return f"finished_at {manifest.get('finished_at')!r} is not an RFC 3339 UTC time"
    return ""


def olympos_pick_backup(candidates, run_id=""):
    """The copy recover.yml restores: among the restorable olympos-self copies (optionally only those of
    run_id), the one that finished last; on a tie, the one whose source comes first in the inventory.
    Each candidate is a dict with at least "manifest" and "source_index". Returns {} when none is left."""
    usable = [c for c in candidates or [] if not olympos_self_copy_problem(c.get("manifest"))]
    if run_id:
        usable = [c for c in usable if str(c["manifest"].get("run_id", "")).lower() == run_id.lower()]
    if not usable:
        return {}
    usable.sort(key=lambda c: int(c["source_index"]))
    usable.sort(key=lambda c: _time_key(c["manifest"]["finished_at"]), reverse=True)
    return usable[0]


def olympos_resolve(name):
    """Addresses a host name resolves to on the control node, sorted; [] when it does not resolve. Uses the system
    resolver (getaddrinfo), so the macOS resolver configuration of a VPN (split DNS) applies, unlike dig."""
    try:
        infos = socket.getaddrinfo(name, None, proto=socket.IPPROTO_TCP)
    except (socket.gaierror, UnicodeError):
        return []
    return sorted({info[4][0] for info in infos})


def olympos_dns_wrong(answers, ip):
    """The names in answers ({name: [addresses]}) whose IPv4 addresses are not exactly [ip], in order. IPv6 answers
    are ignored: the VM has a private IPv4 address only."""
    return [name for name, addrs in answers.items() if [a for a in addrs if ":" not in a] != [ip]]


def _error_code(obj):
    """The first "code" or "errorCode" string in a Graph error body, top level first."""
    queue = [obj]
    while queue:
        cur = queue.pop(0)
        if isinstance(cur, dict):
            for key in ("code", "errorCode"):
                if isinstance(cur.get(key), str) and cur[key]:
                    return cur[key]
            queue.extend(v for v in cur.values() if isinstance(v, (dict, list)))
        elif isinstance(cur, list):
            queue.extend(cur)
    return ""


def olympos_az_error(stderr, limit=200):
    """A short form of an az error for a message: the HTTP reason and the error code of a Graph or legacy Entra
    body ("Forbidden: Authorization_RequestDenied"), never the body itself, which carries request and transaction
    IDs and the caller's object ID. Text without a body is kept, cut at the first brace and at limit characters."""
    lines = [re.sub(r"^ERROR:\s*", "", line.strip()) for line in (stderr or "").splitlines()]
    text = "\n".join(line for line in lines if line)
    if not text:
        return "no error text"
    brace = text.find("{")
    if brace < 0:
        first = text.splitlines()[0]
        return first if len(first) <= limit else first[:limit - 3] + "..."
    reason = (text[:brace].strip().splitlines() or [""])[-1].rstrip("( ").strip()
    end = text.rfind("}")
    try:
        code = _error_code(json.loads(text[brace:end + 1])) if end > brace else ""
    except ValueError:
        code = ""
    short = ": ".join(p for p in (reason, code) if p) or "no error text"
    return short if len(short) <= limit else short[:limit - 3] + "..."


def _number(v):
    """ARM returns the days of a lifecycle rule as floats (2557.0); compare them as integers."""
    return int(v) if isinstance(v, float) and v.is_integer() else v


def _covers(have, want):
    """Whether have holds every value of want (dicts: key by key, lists and scalars: equal). ARM adds keys of
    its own to a rule, which do not count."""
    if isinstance(want, dict):
        return isinstance(have, dict) and all(_covers(have.get(k), v) for k, v in want.items())
    if isinstance(want, list):
        return isinstance(have, list) and len(have) == len(want) and all(_covers(h, w) for h, w in zip(have, want))
    return _number(have) == _number(want)


def olympos_report_policy(existing, container, days, previous_days=1):
    """The lifecycle policy of the report storage account, as deploy/bicep/backup-storage.bicep renders it for
    reports: olympos-report deletes the current version of a blob tagged olympos-tier=report days after it was
    written, olympos-previous-versions deletes previous versions in the container previous_days after they were
    written. existing is the output of az storage account management-policy show ({} without a policy); its
    other rules are kept. Returns {"differs": bool, "policy": {"rules": [...]}}."""
    rules = [
        {"name": "olympos-report", "enabled": True, "type": "Lifecycle", "definition": {
            "filters": {"blobTypes": ["blockBlob"],
                        "blobIndexMatch": [{"name": "olympos-tier", "op": "==", "value": "report"}]},
            "actions": {"baseBlob": {"delete": {"daysAfterCreationGreaterThan": int(days)}}}}},
        {"name": "olympos-previous-versions", "enabled": True, "type": "Lifecycle", "definition": {
            "filters": {"blobTypes": ["blockBlob"], "prefixMatch": [container + "/"]},
            "actions": {"version": {"delete": {"daysAfterCreationGreaterThan": int(previous_days)}}}}},
    ]
    have = ((existing or {}).get("policy") or {}).get("rules") or []
    by_name = {r.get("name"): r for r in have}
    differs = not all(_covers(by_name.get(r["name"]), r) for r in rules)
    ours = {r["name"] for r in rules}
    return {"differs": differs, "policy": {"rules": [r for r in have if r.get("name") not in ours] + rules}}


class FilterModule:
    def filters(self):
        return {
            "olympos_asset_version": olympos_asset_version,
            "olympos_package_name": olympos_package_name,
            "olympos_ca_from_der": olympos_ca_from_der,
            "olympos_pg_major": olympos_pg_major,
            "olympos_self_copy_problem": olympos_self_copy_problem,
            "olympos_pick_backup": olympos_pick_backup,
            "olympos_resolve": olympos_resolve,
            "olympos_dns_wrong": olympos_dns_wrong,
            "olympos_az_error": olympos_az_error,
            "olympos_report_policy": olympos_report_policy,
        }
