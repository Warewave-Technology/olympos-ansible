#!/usr/bin/env python3
"""Writes one olympos-self copy the way the Olympos server does (internal/backup/self.go and manifest.go in
the Olympos repository): <run_id>.zip with the entry <database>.dump (pg_dump -Fc, stored) and
<run_id>.manifest.json next to it. Used by tests/azure_cases.py (fake dumps) and tests/run_recover_e2e.sh
(real dumps). Python 3 standard library only.

  python3 -I tests/self_copy.py <dump file> <run_id> <finished_at> <blob path> <out dir> \
      [--destination NAME] [--group NAME] [--server-version V] [--tool-version V] [--database DB] [--target ID]
"""

import argparse
import hashlib
import json
import os
import zipfile


def write_copy(dump, run_id, finished_at, blob_path, out_dir, destination="A", group=None, database="olympos",
               server_version="16.4", tool_version="pg_dump (PostgreSQL) 17.2", target="olympos-self"):
    """dump: bytes of the pg_dump -Fc output. Returns (zip path, manifest path, manifest)."""
    os.makedirs(out_dir, exist_ok=True)
    zpath = os.path.join(out_dir, run_id + ".zip")
    with zipfile.ZipFile(zpath, "w", zipfile.ZIP_STORED) as z:
        z.writestr(database + ".dump", dump)
    data = open(zpath, "rb").read()
    manifest = {
        "format": "olympos.backup.manifest/v1", "run_id": run_id,
        "job_id": "00000000-0000-4000-8000-00000000f017", "trigger": "schedule", "tier": "daily",
        "started_at": finished_at, "finished_at": finished_at,
        "cluster": {"id": "00000000-0000-0000-0000-000000000000", "name": "olympos"},
        "target": {"id": target, "namespace": "olympos", "service": "olympos-db", "port": 5432,
                   "tls_server_name": ""},
        "engine": "postgresql", "engine_options": {"databases": [database], "globals": False},
        "blob": {"path": blob_path, "content_type": "application/zip", "ext": "zip", "size": len(data),
                 "sha256": hashlib.sha256(data).hexdigest()},
        "wire_bytes": len(data), "transfer_mode": "direct",
        "server_version": server_version, "tool_version": tool_version,
        "details": {"system": "olympos-self", "database": database},
        "destination": {"name": destination, "kind": "azure_blob"},
    }
    if group:
        manifest["group"] = {"name": group["name"], "members": group["members"]}
    mpath = os.path.join(out_dir, run_id + ".manifest.json")
    with open(mpath, "w") as f:
        json.dump(manifest, f, indent=2)
    return zpath, mpath, manifest


def main():
    p = argparse.ArgumentParser()
    for a in ("dump", "run_id", "finished_at", "blob_path", "out_dir"):
        p.add_argument(a)
    p.add_argument("--destination", default="A")
    p.add_argument("--group", default="")
    p.add_argument("--members", default="")
    p.add_argument("--server-version", default="16.4")
    p.add_argument("--tool-version", default="pg_dump (PostgreSQL) 17.2")
    p.add_argument("--database", default="olympos")
    a = p.parse_args()
    group = {"name": a.group, "members": a.members.split(",")} if a.group else None
    zpath, mpath, _ = write_copy(open(a.dump, "rb").read(), a.run_id, a.finished_at, a.blob_path, a.out_dir,
                                 a.destination, group, a.database, a.server_version, a.tool_version)
    print(zpath)
    print(mpath)


if __name__ == "__main__":
    main()
