#!/usr/bin/env python3
"""Writes NOTICE.md for io.gizlet.runtime-pm from upstream.env and Bazel runtime metadata."""

import json
from pathlib import Path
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


def main() -> None:
    if len(sys.argv) != 5:
        sys.exit(f"usage: {sys.argv[0]} UPSTREAM_ENV RUNTIME_META_JSON VERSION OUTPUT")

    env_path, meta_path, version, output = (
        Path(sys.argv[1]),
        Path(sys.argv[2]),
        sys.argv[3],
        Path(sys.argv[4]),
    )
    env = parse_env(env_path)
    meta = json.loads(meta_path.read_text(encoding="utf-8"))
    snapshot = env["DEBIAN_SNAPSHOT"]
    gptk_ver = env["GPTOKEYB2_VERSION"]
    gl4es_commit = env["GL4ES_COMMIT"]
    sources: list[str] = meta["sources"]
    installed: list[dict[str, str]] = meta["installed"]
    release = f"https://github.com/gizlet/runtime-pm/releases/tag/v{version}"

    lines = [
        f"# PortMaster Runtime (io.gizlet.runtime-pm) {version}: notices",
        "",
        "This package provides the Gizlet PortMaster shared runtime (`io.gizlet.runtime-pm`):",
        "the statically linked Rust `pm` runner (`bin/pm`), the MIT-licensed `$controlfolder`",
        "compatibility suite (`/opt/tools/PortMaster/`), `gptokeyb2` (GPL-2.0), `gl4es` (MIT),",
        f"and minimal Debian `forky` arm64 utilities from https://snapshot.debian.org/archive/debian/{snapshot}/.",
        "",
        "Only the C.utf8 locale data and its copyright notice are taken from Debian libc-bin (glibc).",
        "It strips and excludes `libc6`, Mesa (`libEGL*`, `libGLES*`, `libgbm*`, `libdrm*`, `dri/*`),",
        "ALSA (`libasound*`), and `libSDL2*`, reusing Gizlet OS `Runtime 1` at run time.",
        "Full license texts are stored inside `runtime.sqfs` under `/usr/share/doc/<package>/copyright`.",
        "",
        "## Upstream compiled components",
        "",
        f"- **pm runner & $controlfolder compatibility suite**: MIT License (`https://github.com/gizlet/runtime-pm`)",
        f"- **gptokeyb2** (`{gptk_ver}`): GNU General Public License v2.0 (`https://github.com/PortsMaster/gptokeyb2`, patched with `runtime/gptokeyb2-uinput-sock.patch` for `GIZLET_UINPUT_SOCK` and `runtime/gptokeyb2-legacy-mouse.patch` for legacy analog cursor movement)",
        f"- **gl4es** (`{gl4es_commit[:12]}`): MIT License (`https://github.com/ptitSeb/gl4es`)",
        "",
        "## Corresponding source",
        "",
        f"The complete corresponding source is attached to {release} as",
        f"`io.gizlet.runtime-pm-{version}-source.tar`, containing the pinned upstream tarballs",
        "(`gptokeyb2`, `gl4es`), every Debian source package listed below, and this repository's",
        "build definitions, patches, and Rust runner source.",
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
    for item in installed:
        pkg = item["package"]
        lic = item.get("licenses") or "see its copyright file"
        lines.append(f"| {pkg} | {lic} |")

    output.parent.mkdir(parents=True, exist_ok=True)
    output.write_text("\n".join(lines) + "\n", encoding="utf-8")


if __name__ == "__main__":
    main()
