#!/usr/bin/env python3
"""Collect the pinned source files and Debian sources for io.gizlet.runtime-pm deterministically."""

from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
import lzma
import os
from pathlib import Path
import shutil
import tarfile
from tempfile import TemporaryDirectory
import tomllib
from urllib.request import urlopen

EPOCH = int(os.environ.get("SOURCE_DATE_EPOCH", "1795325029"))
IGNORE_DIRS = {".git", "dist", "target", ".cache", "build", "__pycache__"}


def parse_env(path: Path) -> dict[str, str]:
    vals: dict[str, str] = {}
    for line in path.read_text(encoding="utf-8").splitlines():
        line = line.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        k, v = line.split("=", 1)
        vals[k.strip()] = v.strip()
    return vals


def fields(index: str):
    for paragraph in index.split("\n\n"):
        record: dict[str, str] = {}
        key = ""
        for line in paragraph.splitlines():
            if line.startswith((" ", "\t")):
                record[key] += "\n" + line.strip()
            else:
                key, value = line.split(":", 1)
                record[key] = value.strip()
        if record:
            yield record


def read_bytes(url: str) -> bytes:
    with urlopen(url, timeout=90) as response:
        return response.read()


def fetch_verified(url: str, checksum: str, destination: Path) -> None:
    with urlopen(url, timeout=180) as response, destination.open("wb") as stream:
        shutil.copyfileobj(response, stream)
    with destination.open("rb") as stream:
        got = hashlib.file_digest(stream, "sha256").hexdigest()
        if got != checksum:
            raise ValueError(f"Unexpected checksum for {destination.name}: expected {checksum}, got {got}")


def add_normalized(archive: tarfile.TarFile, path: Path, arcname: str) -> None:
    info = archive.gettarinfo(str(path), arcname=arcname)
    info.uid = 0
    info.gid = 0
    info.uname = ""
    info.gname = ""
    info.mtime = EPOCH
    if info.isreg():
        info.mode = 0o755 if (path.stat().st_mode & 0o111) else 0o644
        with path.open("rb") as fh:
            archive.addfile(info, fh)
    else:
        if info.isdir():
            info.mode = 0o755
        archive.addfile(info)


def iter_packaging_files(project: Path):
    for root, dirs, files in os.walk(project):
        dirs[:] = sorted(
            d for d in dirs
            if d not in IGNORE_DIRS and not d.startswith(("bazel-", ".bazel"))
        )
        root_path = Path(root)
        for name in sorted(files):
            if name in {".git", ".DS_Store"} or name.endswith((".gzl", ".sqfs")):
                continue
            path = root_path / name
            if path.is_symlink():
                continue
            yield path


def main() -> None:
    project = Path(__file__).resolve().parent.parent
    dist = Path(os.environ.get("GIZLET_DIST", str(project / "dist")))
    sources_dist = dist / "sources"
    sources_dist.mkdir(parents=True, exist_ok=True)

    gizlet = tomllib.loads((project / "gizlet.toml").read_text(encoding="utf-8"))
    version = gizlet["version"]
    env = parse_env(project / "upstream.env")
    lock = json.loads((project / "runtime/runtime.lock.json").read_text(encoding="utf-8"))

    snapshot = lock["snapshot"]
    suite = lock["suite"]
    if snapshot != env["DEBIAN_SNAPSHOT"] or suite != env["DEBIAN_SUITE"]:
        raise ValueError("runtime.lock.json snapshot/suite mismatch with upstream.env")

    base = f"https://snapshot.debian.org/archive/debian/{snapshot}/"
    suite_url = f"{base}dists/{suite}/main/"
    runtime_pkgs = {item["name"]: item["version"] for item in lock["packages"]}

    binary_index = fields(lzma.decompress(read_bytes(suite_url + "binary-arm64/Packages.xz")).decode())
    source_versions: set[tuple[str, str]] = set()
    matched: set[str] = set()
    for entry in binary_index:
        package = entry["Package"]
        pkg_version = entry["Version"]
        if runtime_pkgs.get(package) != pkg_version:
            continue
        matched.add(package)
        source, _, override = entry.get("Source", package).partition(" ")
        if source == "glibc" and package != "libc-bin":
            continue
        source_versions.add((source, override.strip("()") or pkg_version))

    if missing := set(runtime_pkgs) - matched:
        raise ValueError(f"Missing binary packages in the pinned index: {sorted(missing)}")

    sources_list = sorted(f"{src}={ver}" for src, ver in source_versions)

    source_index = fields(lzma.decompress(read_bytes(suite_url + "source/Sources.xz")).decode())
    downloads: dict[str, str] = {}
    remaining = set(source_versions)
    for entry in source_index:
        key = (entry["Package"], entry["Version"])
        if key not in remaining:
            continue
        remaining.remove(key)
        for line in entry["Checksums-Sha256"].splitlines():
            if line:
                checksum, _, filename = line.split()
                downloads[f"{entry['Directory']}/{filename}"] = checksum
    if remaining:
        raise ValueError(f"Missing sources in the pinned index: {sorted(remaining)}")

    out_tar = sources_dist / f"io.gizlet.runtime-pm-{version}-source.tar"
    with TemporaryDirectory() as temporary:
        tmp = Path(temporary)
        src_dir = tmp / "sources"
        src_dir.mkdir(parents=True)
        sources_list_file = tmp / "sources.list"
        sources_list_file.write_text("".join(f"{line}\n" for line in sources_list), encoding="utf-8")

        tasks = [
            (base + rel_path, checksum, src_dir / Path(rel_path).name)
            for rel_path, checksum in downloads.items()
        ]
        tasks.append((
            env["GPTOKEYB2_URL"],
            env["GPTOKEYB2_SHA256"],
            src_dir / f"gptokeyb2-{env['GPTOKEYB2_VERSION']}.tar.gz",
        ))
        tasks.append((
            env["GL4ES_URL"],
            env["GL4ES_SHA256"],
            src_dir / f"gl4es-{env['GL4ES_COMMIT']}.tar.gz",
        ))

        with ThreadPoolExecutor(max_workers=8) as workers:
            futures = [workers.submit(fetch_verified, url, sha, dest) for url, sha, dest in tasks]
            for fut in futures:
                fut.result()

        with tarfile.open(out_tar, "w") as archive:
            add_normalized(archive, sources_list_file, "sources.list")
            for item in sorted(src_dir.iterdir()):
                add_normalized(archive, item, f"sources/{item.name}")
            for pkg_file in iter_packaging_files(project):
                rel = pkg_file.relative_to(project).as_posix()
                add_normalized(archive, pkg_file, f"packaging/{rel}")

    print(f"Wrote {out_tar} ({len(sources_list)} Debian source packages + upstream archives)")


if __name__ == "__main__":
    main()
