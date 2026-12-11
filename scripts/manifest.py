#!/usr/bin/env python3
"""Generates Schema 3 manifest.json from gizlet.toml."""

import json
from pathlib import Path, PurePosixPath
import shutil
import sys
import tomllib


def main() -> None:
    if len(sys.argv) != 3:
        sys.exit(f"usage: {sys.argv[0]} GIZLET_TOML OUTPUT_MANIFEST")

    source, output = (Path(arg) for arg in sys.argv[1:])
    gizlet = tomllib.loads(source.read_text(encoding="utf-8"))
    packages = gizlet.get("packages", [])
    if len(packages) != 1:
        sys.exit(f"{source}: expected one [[packages]] entry, found {len(packages)}")

    kind = gizlet.get("kind", "app")
    if kind != "runtime":
        sys.exit(f"{source}: expected kind = 'runtime', found {kind!r}")

    pkg = packages[0]
    manifest = {
        "schema": 3,
        "kind": kind,
    }
    for key in ("id", "name", "names", "version", "description", "descriptions", "color"):
        if key in gizlet:
            manifest[key] = gizlet[key]

    manifest["runtime"] = gizlet.get("runtime", 1)
    for key in ("target", "tier", "entry"):
        if key not in pkg:
            sys.exit(f"{source}: [[packages]] missing {key}")
        manifest[key] = pkg[key]

    if "rootfs" not in pkg:
        sys.exit(f"{source}: [[packages]] missing rootfs")
    rootfs = PurePosixPath(pkg["rootfs"])
    if rootfs.is_absolute() or ".." in rootfs.parts or str(rootfs) == ".":
        sys.exit(f"{source}: rootfs must be a relative file inside the package")
    manifest["rootfs"] = str(rootfs)

    if "mount_names" in pkg:
        manifest["mount_names"] = list(pkg["mount_names"])

    if "icon" in gizlet:
        icon = source.parent / gizlet["icon"]
        manifest["icon"] = f"icon{icon.suffix}"
        shutil.copyfile(icon, output.parent / manifest["icon"])

    output.parent.mkdir(parents=True, exist_ok=True)
    output.write_text(json.dumps(manifest, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")


if __name__ == "__main__":
    main()
