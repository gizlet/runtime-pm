#!/bin/sh
set -eu

out=$1
meta_out=$2
runtime="$PWD/runtime"
mkdir -p "$runtime"

# Verify static aarch64 ELF binary for bin/pm.
readelf -h /in/pm | grep -q 'Machine:.*AArch64' || { echo "pm is not AArch64 ELF" >&2; exit 1; }
if readelf -l /in/pm | grep -q 'INTERP'; then
    echo "pm must be statically linked (unexpected PT_INTERP)" >&2
    exit 1
fi

# Keep only the C.utf8 locale and its notice from glibc. The loader and
# libraries come from Runtime 1. Unpack base-files first so usrmerge
# symlinks exist before package contents are extracted.
python3 - "$runtime" /tmp/sources.list <<'PY'
import pathlib, shutil, subprocess, sys, tempfile

runtime = pathlib.Path(sys.argv[1])
sources_out = pathlib.Path(sys.argv[2])
debs = sorted(pathlib.Path("/in/debs").glob("*.deb"))

non_glibc = []
sources = set()
for deb in debs:
    pkg = subprocess.check_output(["dpkg-deb", "-f", str(deb), "Package"], text=True).strip()
    ver = subprocess.check_output(["dpkg-deb", "-f", str(deb), "Version"], text=True).strip()
    src_raw = subprocess.check_output(["dpkg-deb", "-f", str(deb), "Source"], text=True).strip()
    if src_raw:
        src_name, _, rest = src_raw.partition(" ")
        src_ver = rest.strip("()") or ver
    else:
        src_name, src_ver = pkg, ver
    if src_name == "glibc":
        if pkg == "libc-bin":
            sources.add(f"{src_name}={src_ver}")
            with tempfile.TemporaryDirectory() as tmp:
                subprocess.check_call(["dpkg-deb", "-x", str(deb), tmp])
                locale = pathlib.Path("usr/lib/locale/C.utf8")
                shutil.copytree(pathlib.Path(tmp) / locale, runtime / locale)
                notice = pathlib.Path("usr/share/doc/libc-bin/copyright")
                (runtime / notice).parent.mkdir(parents=True, exist_ok=True)
                shutil.copyfile(pathlib.Path(tmp) / notice, runtime / notice)
        continue
    sources.add(f"{src_name}={src_ver}")
    non_glibc.append((0 if pkg == "base-files" else 1, deb))

for _, deb in sorted(non_glibc, key=lambda item: (item[0], item[1].name)):
    subprocess.check_call(["dpkg-deb", "-x", str(deb), str(runtime)])

sources_out.write_text("".join(f"{s}\n" for s in sorted(sources)), encoding="utf-8")
PY

test -s "$runtime/usr/lib/locale/C.utf8/LC_CTYPE"
test -s "$runtime/usr/share/doc/libc-bin/copyright"

# Create alternatives / postinst symlinks not executed by dpkg-deb -x.
ln -sf gawk "$runtime/usr/bin/awk"
ln -sf which.debianutils "$runtime/usr/bin/which"
[ -e "$runtime/usr/bin/sh" ] || ln -sf dash "$runtime/usr/bin/sh"

# Defensive strip of any libc6 / Mesa / ALSA / SDL2 files and caches/docs bloat.
find "$runtime" \( -type f -o -type l \) \( \
    -name 'libc.so*' -o -name 'ld-linux-aarch64.so*' -o \
    -name 'libm.so*' -o -name 'libmvec.so*' -o -name 'libpthread.so*' -o \
    -name 'libdl.so*' -o -name 'librt.so*' -o -name 'libresolv.so*' -o \
    -name 'libutil.so*' -o -name 'libanl.so*' -o -name 'libBrokenLocale.so*' -o \
    -name 'libnss_*.so*' -o -name 'libnsl*.so*' -o -name 'libthread_db*.so*' -o \
    -name 'libpcprofile.so*' -o -name 'libmemusage.so*' -o \
    -name 'libEGL*' -o -name 'libGLES*' -o -name 'libGLX*' -o \
    -name 'libOpenGL*' -o -name 'libGLdispatch*' -o -name 'libglvnd*' -o \
    -name 'libgbm*' -o -name 'libdrm*' -o -name 'libgallium*' -o \
    -name 'libglapi*' -o -name 'libLLVM*' -o \
    -name 'libasound*' -o -name 'libSDL2*' -o -name 'libSDL3*' -o -name 'libSDL*' \
\) -delete

rm -rf "$runtime/usr/lib/aarch64-linux-gnu/dri" "$runtime/usr/lib/aarch64-linux-gnu/gconv" \
       "$runtime/usr/lib/aarch64-linux-gnu/alsa-lib" "$runtime/usr/share/alsa" \
       "$runtime/usr/share/doc/libc6" "$runtime/usr/share/doc/libc-gconv-modules-extra" \
       "$runtime/etc/ld.so.cache" \
       "$runtime/var/lib/apt/lists/"* "$runtime/var/cache/apt/"* "$runtime/var/log/"* \
       "$runtime/usr/share/man/"* "$runtime/usr/share/info/"*

# /lib must be a real empty directory (not a symlink to usr/lib) so `pm` can
# mount a tmpfs at /lib for bind-mounting Runtime 1's ld-linux-aarch64.so.1.
rm -rf "$runtime/lib" "$runtime/lib64"
mkdir -p "$runtime/lib"

# Install compiled tools, libpm_cow preload helper, $controlfolder compatibility suite, and mount shim.
install -D -m 0755 /in/pm "$runtime/usr/bin/pm"
install -D -m 0755 /in/libpm_cow.so "$runtime/usr/lib/libpm_cow.so"
pm_dir="$runtime/opt/tools/PortMaster"
mkdir -p "$pm_dir/libs" "$pm_dir/libs.aarch64" "$pm_dir/resources"
cp -a /in/overlay/opt/tools/PortMaster/. "$pm_dir/"
chmod 0755 "$pm_dir/control.txt" "$pm_dir/device_info.txt" "$pm_dir/mod_GizletOS.txt" \
    "$pm_dir/funcs.txt" "$pm_dir/pm_platform_helper" "$pm_dir/pm_finish" \
    "$pm_dir/pm_message" "$pm_dir/libgl_default.txt" "$pm_dir/libgl_GizletOS.txt" \
    "$pm_dir/harbourmaster"
chmod 0644 "$pm_dir/version"

mkdir -p /tmp/gptk-unpack /tmp/gl4es-unpack
tar -xzf /in/gptokeyb2.tar.gz -C /tmp/gptk-unpack
install -m 0755 /tmp/gptk-unpack/gptokeyb2 "$pm_dir/gptokeyb2"
install -m 0755 /tmp/gptk-unpack/libinterpose.aarch64.so "$pm_dir/libinterpose.aarch64.so"
ln -sf gptokeyb2 "$pm_dir/gptokeyb"
ln -sf gptokeyb2 "$pm_dir/gptokeyb2.aarch64"

tar -xzf /in/gl4es.tar.gz -C /tmp/gl4es-unpack
mkdir -p "$runtime/usr/lib/gl4es"
install -m 0755 /tmp/gl4es-unpack/libGL.so.1 "$runtime/usr/lib/gl4es/libGL.so.1"
ln -sf libGL.so.1 "$runtime/usr/lib/gl4es/libGL.so"

# Install mount shim over util-linux mount (preserving mount.real).
mv "$runtime/usr/bin/mount" "$runtime/usr/bin/mount.real"
install -m 0755 /in/overlay/usr/bin/mount "$runtime/usr/bin/mount"

# Install copyright notices for compiled upstream components and this package.
mkdir -p "$runtime/usr/share/doc/gptokeyb2" "$runtime/usr/share/doc/gl4es" "$runtime/usr/share/doc/runtime-pm"
install -m 0644 /in/licenses/gptokeyb2-GPL-2.0.txt "$runtime/usr/share/doc/gptokeyb2/copyright"
install -m 0644 /in/licenses/gl4es-MIT.txt "$runtime/usr/share/doc/gl4es/copyright"
install -m 0644 /in/licenses/io.gizlet.runtime-pm-MIT.txt "$runtime/usr/share/doc/runtime-pm/copyright"

cat > "$runtime/etc/ld.so.conf" <<'EOF'
/data/device/runtime/1/lib
/opt/tools/PortMaster/libs
/opt/tools/PortMaster/libs.aarch64
/usr/lib/gl4es
/usr/lib/aarch64-linux-gnu
/lib/aarch64-linux-gnu
EOF

# Mount points & empty placeholder files for container bind mounts.
mkdir -p "$runtime/dev" "$runtime/proc" "$runtime/sys" "$runtime/tmp" "$runtime/var/tmp" \
    "$runtime/var/lib" "$runtime/run" "$runtime/run/udev" "$runtime/run/pipewire" "$runtime/run/pm/runtimes" \
    "$runtime/home" "$runtime/media" "$runtime/mnt" \
    "$runtime/data/profiles" "$runtime/data/device/runtime/1" "$runtime/data/device/launcher-releases" \
    "$runtime/data/device/ota" \
    "$runtime/usr/lib/gizlet" "$runtime/pm/ports" "$runtime/pm/save"
rm -rf "$runtime/var/lib/gizlet"
ln -s ../../data "$runtime/var/lib/gizlet"
find "$runtime/dev" -mindepth 1 -delete
: > "$runtime/usr/bin/gizlet" && chmod 0755 "$runtime/usr/bin/gizlet"
: > "$runtime/etc/asound.conf" && chmod 0644 "$runtime/etc/asound.conf"
: > "$runtime/etc/resolv.conf" && chmod 0644 "$runtime/etc/resolv.conf"
chmod -R u-s,g-s "$runtime"

# Assert zero duplicate libc6 / Mesa / ALSA / SDL2 libraries remain in runtime.sqfs.
forbidden=$(find "$runtime" \( -type f -o -type l \) \( \
    -name 'libc.so*' -o -name 'ld-linux-aarch64.so*' -o \
    -name 'libm.so*' -o -name 'libpthread.so*' -o \
    -name 'libdl.so*' -o -name 'librt.so*' -o -name 'libresolv.so*' -o \
    -name 'libEGL*' -o -name 'libGLES*' -o -name 'libgbm*' -o -name 'libdrm*' -o \
    -name 'libasound*' -o -name 'libSDL2*' -o -name 'libSDL3*' \
\) -o -type d -name 'dri' -o -type d -name 'gconv' -o -type d -name 'alsa-lib')
if [ -n "$forbidden" ]; then
    echo "ERROR: forbidden system libraries present in runtime rootfs:" >&2
    echo "$forbidden" >&2
    exit 1
fi

# Record notice metadata before writing SquashFS.
python3 - "$runtime" /tmp/sources.list "/out/$meta_out" <<'PY'
import json, pathlib, re, sys

runtime = pathlib.Path(sys.argv[1])
sources = [line.strip() for line in pathlib.Path(sys.argv[2]).read_text(encoding="utf-8").splitlines() if line.strip()]
doc_dir = runtime / "usr/share/doc"
installed = []
if doc_dir.is_dir():
    for pkg_dir in sorted(p for p in doc_dir.iterdir() if p.is_dir()):
        cfile = pkg_dir / "copyright"
        found = []
        if cfile.is_file():
            for m in re.finditer(r"^License:\s*(\S.*)$", cfile.read_text(errors="replace"), re.M):
                name = m.group(1).strip()
                if name not in found:
                    found.append(name)
        installed.append({"package": pkg_dir.name, "licenses": ", ".join(found[:6])})

pathlib.Path(sys.argv[3]).write_text(
    json.dumps({"sources": sources, "installed": installed}, indent=2, sort_keys=True) + "\n",
    encoding="utf-8",
)
PY

epoch=$SOURCE_DATE_EPOCH
find "$runtime" -exec touch -h -d "@$epoch" {} +
unset SOURCE_DATE_EPOCH
mksquashfs "$runtime" "/out/$out" -comp zstd -all-root -noappend -no-xattrs \
    -all-time "$epoch" -mkfs-time "$epoch" -no-progress -quiet
