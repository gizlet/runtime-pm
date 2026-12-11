#!/usr/bin/env python3
"""Packages a staged Schema 3 runtime directory into <dist>/<id>-<version>-<target>-<tier>.gzl."""

import hashlib
import json
from pathlib import Path
import sys
import zipfile


def main() -> None:
    if len(sys.argv) != 3:
        sys.exit(f"usage: {sys.argv[0]} STAGE_DIR DIST_DIR")

    app, dist = (Path(arg) for arg in sys.argv[1:])
    manifest = json.loads((app / "manifest.json").read_text(encoding="utf-8"))
    if manifest.get("schema") != 3 or manifest.get("kind") != "runtime":
        sys.exit(f"{app}: expected schema 3 kind 'runtime' manifest")

    rootfs_rel = manifest.get("rootfs")
    if not rootfs_rel or not (app / rootfs_rel).is_file():
        sys.exit(f"{app}: missing rootfs {rootfs_rel!r}")
    with (app / rootfs_rel).open("rb") as fh:
        if fh.read(4) != b"hsqs":
            sys.exit(f"{app}: {rootfs_rel} is not a SquashFS image")

    entry_rel = manifest.get("entry")
    if entry_rel and not (app / entry_rel).is_file():
        sys.exit(f"{app}: missing entry {entry_rel!r}")

    dist.mkdir(parents=True, exist_ok=True)
    output = dist / "{id}-{version}-{target}-{tier}.gzl".format(**manifest)
    checksums = []
    with zipfile.ZipFile(output, "w", zipfile.ZIP_STORED, allowZip64=False) as archive:
        for path in sorted(app.rglob("*")):
            if not path.is_file() or path.name == "CHECKSUMS":
                continue
            if path.is_symlink():
                sys.exit(f"{app}: symlinks are not allowed in .gzl packages ({path})")
            relative = path.relative_to(app).as_posix()
            with path.open("rb") as source:
                checksums.append(f"{hashlib.file_digest(source, 'sha256').hexdigest()}  {relative}\n")
            data = path.read_bytes()
            info = zipfile.ZipInfo(relative, date_time=(1980, 1, 1, 0, 0, 0))
            mode = 0o100755 if (path.stat().st_mode & 0o111) else 0o100644
            info.external_attr = (mode & 0xFFFF) << 16
            info.create_system = 3  # Unix
            archive.writestr(info, data, compress_type=zipfile.ZIP_STORED)

        chk_bytes = "".join(checksums).encode("utf-8")
        chk_info = zipfile.ZipInfo("CHECKSUMS", date_time=(1980, 1, 1, 0, 0, 0))
        chk_info.external_attr = (0o100644 & 0xFFFF) << 16
        chk_info.create_system = 3
        archive.writestr(chk_info, chk_bytes, compress_type=zipfile.ZIP_STORED)


if __name__ == "__main__":
    main()
