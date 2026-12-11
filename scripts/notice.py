#!/usr/bin/env python3
"""Writes NOTICE.md for io.gizlet.runtime-pm: included components, licenses, and corresponding source."""

from pathlib import Path
import re
import sys


def parse_env(path: Path) -> dict[str, str]:
    vals: dict[str, str] = {}
    for line in path.read_text(encoding="utf-8").splitlines():
        line = line.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        k, v = line.split("=", 1)
        vals[k.strip()] = v.strip()
    return vals


def licenses(runtime: Path, package: str) -> str:
    copyright_file = runtime / "usr/share/doc" / package / "copyright"
    if not copyright_file.is_file():
        return ""
    found: list[str] = []
    for match in re.finditer(r"^License:\s*(\S.*)$", copyright_file.read_text(errors="replace"), re.M):
        name = match.group(1).strip()
        if name not in found:
            found.append(name)
    return ", ".join(found[:6])


def main() -> None:
    if len(sys.argv) != 6:
        sys.exit(f"usage: {sys.argv[0]} PROJECT RUNTIME SOURCES_LIST VERSION OUTPUT")

    project, runtime, sources_list, version, output = (
        Path(sys.argv[1]),
        Path(sys.argv[2]),
        Path(sys.argv[3]),
        sys.argv[4],
        Path(sys.argv[5]),
    )
    env = parse_env(project / "upstream.env")
    snapshot = env["DEBIAN_SNAPSHOT"]
    gptk_ver = env["GPTOKEYB2_VERSION"]
    gl4es_commit = env["GL4ES_COMMIT"]
    sources = [line.strip() for line in sources_list.read_text(encoding="utf-8").splitlines() if line.strip()]
    release = f"https://github.com/gizlet/runtime-pm/releases/tag/v{version}"

    doc_dir = runtime / "usr/share/doc"
    installed = sorted(p.name for p in doc_dir.iterdir() if p.is_dir()) if doc_dir.is_dir() else []

    lines = [
        f"# PortMaster Runtime (io.gizlet.runtime-pm) {version}: notices",
        "",
        "This package provides the Gizlet PortMaster shared runtime (`io.gizlet.runtime-pm`):",
        "the statically linked Rust `pm` runner (`bin/pm`), the MIT-licensed `$controlfolder`",
        "compatibility suite (`/opt/tools/PortMaster/`), `gptokeyb2` (GPL-2.0), `gl4es` (MIT),",
        f"and minimal Debian `forky` arm64 utilities from https://snapshot.debian.org/archive/debian/{snapshot}/.",
        "",
        "It strips and excludes `libc6`, Mesa (`libEGL*`, `libGLES*`, `libgbm*`, `libdrm*`, `dri/*`),",
        "ALSA (`libasound*`), and `libSDL2*`, reusing Gizlet OS `Runtime 1` at run time.",
        "Full license texts are stored inside `runtime.sqfs` under `/usr/share/doc/<package>/copyright`.",
        "",
        "## Upstream compiled components",
        "",
        f"- **pm runner & $controlfolder compatibility suite**: MIT License (`https://github.com/gizlet/runtime-pm`)",
        f"- **gptokeyb2** (`{gptk_ver}`): GNU General Public License v2.0 (`https://github.com/PortsMaster/gptokeyb2`)",
        f"- **gl4es** (`{gl4es_commit[:12]}`): MIT License (`https://github.com/ptitSeb/gl4es`)",
        "",
        "## Corresponding source",
        "",
        f"The complete corresponding source is attached to {release} as",
        f"`io.gizlet.runtime-pm-{version}-source.tar`, containing the pinned upstream tarballs",
        "(`gptokeyb2`, `gl4es`), every Debian source package listed below, and this repository's",
        "build scripts and Rust runner source.",
        "",
        "| Debian source package | Version |",
        "| --- | --- |",
    ]
    for entry in sources:
        name, _, ver = entry.partition("=")
        lines.append(f"| {name} | {ver} |")

    lines += [
        "",
        "## Installed packages and their licenses",
        "",
        "| Package | Licenses (from its copyright file) |",
        "| --- | --- |",
    ]
    for package in installed:
        lines.append(f"| {package} | {licenses(runtime, package) or 'see its copyright file'} |")

    output.write_text("\n".join(lines) + "\n", encoding="utf-8")


if __name__ == "__main__":
    main()
