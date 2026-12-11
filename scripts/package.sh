#!/bin/sh
# Builds io.gizlet.runtime-pm for aarch64-unknown-linux-gnu (Schema 3 kind = "runtime"):
#   - static aarch64-unknown-linux-musl `pm` runner (bin/pm)
#   - pinned gptokeyb2 (GPL-2.0) + libinterpose.aarch64.so
#   - pinned gl4es (MIT) in /usr/lib/gl4es/
#   - MIT $controlfolder compatibility suite + mount/harbourmaster shims
#   - minimal Debian forky (20261208T000000Z) arm64 tools with zero duplicate
#     libc6 / Mesa / ALSA / SDL2 libraries
#   - dist/*.gzl + dist/sources/*-NOTICE.md & *-source.tar
set -eu

project=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
dist=${GIZLET_DIST:-$project/dist}
cache=${GIZLET_CACHE:-$project/.cache}
. "$project/upstream.env"

if [ "$(id -u)" -ne 0 ] || [ "$(uname -m)" != aarch64 ]; then
    echo "package.sh must run on ARM64 Linux as root." >&2
    exit 1
fi

mkdir -p "$cache/downloads" "$dist" "$dist/sources"
build_dir=$(mktemp -d)
cleanup() {
    for root in "$build_dir/build" "$build_dir/runtime"; do
        umount -R "$root/dev" 2>/dev/null || true
        umount "$root/proc" 2>/dev/null || true
    done
    rm -rf --one-file-system "$build_dir"
}
trap cleanup EXIT

fetch_verified() {
    url=$1
    sha=$2
    dest=$3
    if [ -f "$dest" ]; then
        got=$(sha256sum "$dest" | cut -d' ' -f1)
        if [ "$got" = "$sha" ]; then
            return 0
        fi
        rm -f "$dest"
    fi
    curl -fsSL --retry 4 -o "$dest.part" "$url"
    got=$(sha256sum "$dest.part" | cut -d' ' -f1)
    if [ "$got" != "$sha" ]; then
        echo "SHA-256 mismatch for $url: expected $sha, got $got" >&2
        exit 1
    fi
    mv "$dest.part" "$dest"
}

gptk_tar=$cache/downloads/gptokeyb2-${GPTOKEYB2_VERSION}.tar.gz
gl4es_tar=$cache/downloads/gl4es-${GL4ES_COMMIT}.tar.gz
fetch_verified "$GPTOKEYB2_URL" "$GPTOKEYB2_SHA256" "$gptk_tar"
fetch_verified "$GL4ES_URL" "$GL4ES_SHA256" "$gl4es_tar"

# Locate or build static aarch64-unknown-linux-musl `pm` binary.
pm_bin=${PM_BIN:-}
if [ -z "$pm_bin" ]; then
    cargo build --manifest-path "$project/Cargo.toml" --release --locked --target aarch64-unknown-linux-musl
    pm_bin=$project/target/aarch64-unknown-linux-musl/release/pm
fi
[ -x "$pm_bin" ] || { echo "missing pm binary at $pm_bin" >&2; exit 1; }
readelf -h "$pm_bin" | grep -q 'Machine:.*AArch64' || { echo "pm is not AArch64 ELF" >&2; exit 1; }
if readelf -l "$pm_bin" | grep -q 'INTERP'; then
    echo "pm must be statically linked (unexpected PT_INTERP)" >&2
    exit 1
fi

mirror=https://snapshot.debian.org/archive/debian/$DEBIAN_SNAPSHOT/
suite=$DEBIAN_SUITE
apt_options='-o Acquire::Check-Valid-Until=false -o Acquire::Retries=8 -o Acquire::http::Timeout=60 -o Acquire::https::Timeout=60'
keyring=/usr/share/keyrings/debian-archive-keyring.gpg

bootstrap() {
    mmdebstrap --mode=root --variant=minbase --architectures="$DEBIAN_ARCH" \
        --aptopt='Acquire::Check-Valid-Until "false"' \
        --aptopt='Acquire::Retries "8"' \
        --aptopt='Acquire::http::Timeout "60"' \
        --aptopt='Acquire::https::Timeout "60"' \
        --aptopt='APT::Install-Recommends "false"' \
        --include="$1" --format=directory "$suite" "$2" \
        "deb [signed-by=$keyring] $mirror $suite main" "deb-src [signed-by=$keyring] $mirror $suite main"
}

in_chroot() {
    find "$1/dev" -mindepth 1 -maxdepth 1 -exec rm -rf --one-file-system {} +
    mount --rbind /dev "$1/dev"
    mount --make-rslave "$1/dev"
    mount -t proc proc "$1/proc"
    status=0
    chroot "$1" /bin/sh -ec "$2" || status=$?
    umount -R "$1/dev"
    umount "$1/proc"
    return "$status"
}

build_packages="ca-certificates,build-essential,cmake,ninja-build,pkgconf,patchelf,dpkg-dev,libevdev-dev,libsdl2-dev"
runtime_packages="bash,coreutils,gawk,sed,grep,findutils,unzip,xdelta3,mount,util-linux,procps,libevdev2,tar,gzip,bzip2,xz-utils,patch"

# 1. Build gptokeyb2 & gl4es inside pinned Debian forky arm64 build chroot.
bootstrap "$build_packages" "$build_dir/build"
mkdir -p "$build_dir/build/root/gptokeyb2" "$build_dir/build/root/gl4es"
tar -xzf "$gptk_tar" -C "$build_dir/build/root/gptokeyb2" --strip-components=1
tar -xzf "$gl4es_tar" -C "$build_dir/build/root/gl4es" --strip-components=1

in_chroot "$build_dir/build" '
    set -eu
    cd /root/gptokeyb2
    # Upstream gptokeyb2 enables -Werror; Debian forky GCC trips on -Werror=unused-but-set-variable.
    sed -i "s/ -Werror)/)/g" CMakeLists.txt
    mkdir -p build && cd build
    cmake .. -GNinja -DCMAKE_BUILD_TYPE=Release \
        -DLIBEVDEV_INCLUDE_DIR=/usr/include/libevdev-1.0 \
        -DCMAKE_C_FLAGS="-Wno-error=unused-result" >/root/gptk-cmake.log
    cmake --build . >/root/gptk-build.log 2>&1 || { tail -50 /root/gptk-build.log; exit 1; }
    patchelf --replace-needed libinterpose.so libinterpose.aarch64.so gptokeyb2
    patchelf --set-rpath "\$ORIGIN" gptokeyb2
    patchelf --set-soname libinterpose.aarch64.so lib/libinterpose.so
    strip gptokeyb2
    strip --strip-unneeded lib/libinterpose.so

    cd /root/gl4es
    mkdir -p build && cd build
    cmake .. -GNinja -DCMAKE_BUILD_TYPE=Release -DODROID=1 -DNOX11=1 -DNOEGL=1 >/root/gl4es-cmake.log
    cmake --build . >/root/gl4es-build.log 2>&1 || { tail -50 /root/gl4es-build.log; exit 1; }
    [ -f /root/gl4es/lib/libGL.so.1 ] || { echo "gl4es did not produce libGL.so.1" >&2; exit 1; }
    strip --strip-unneeded /root/gl4es/lib/libGL.so.1
'

# 2. Assemble runtime.sqfs from the same Debian snapshot.
runtime=$build_dir/runtime
bootstrap "$runtime_packages" "$runtime"

# Record Debian source packages before stripping glibc, excluding glibc itself
# since libc6 / libc-bin / libc-gconv-modules-extra are stripped out of runtime.sqfs.
chroot "$runtime" dpkg-query -W -f '${source:Package}=${source:Version}\n' | sort -u > "$build_dir/sources.list"
sed -i '/^glibc=/d' "$build_dir/sources.list"
sort -u -o "$build_dir/sources.list" "$build_dir/sources.list"

# Collect all binary packages built from `glibc` and their file lists BEFORE
# removing any files, so `chroot ... dpkg-query` still has ld.so for every query.
chroot "$runtime" dpkg-query -W -f '${Package}\t${source:Package}\n' | \
    awk '$2 == "glibc" { print $1 }' > "$build_dir/glibc.pkgs"
: > "$build_dir/glibc.files"
while IFS= read -r pkg; do
    [ -n "$pkg" ] || continue
    chroot "$runtime" dpkg-query -L "$pkg" >> "$build_dir/glibc.files"
done < "$build_dir/glibc.pkgs"
while IFS= read -r f; do
    rel=${f#/}
    [ -n "$rel" ] || continue
    target=$runtime/$rel
    if [ -L "$target" ] || [ -f "$target" ]; then
        rm -f "$target"
    fi
done < "$build_dir/glibc.files"
while IFS= read -r pkg; do
    [ -n "$pkg" ] || continue
    rm -rf "$runtime/usr/share/doc/$pkg"
done < "$build_dir/glibc.pkgs"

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
       "$runtime/usr/share/doc/libc6" "$runtime/usr/share/doc/libc-bin" "$runtime/usr/share/doc/libc-gconv-modules-extra" \
       "$runtime/etc/ld.so.cache" \
       "$runtime/var/lib/apt/lists/"* "$runtime/var/cache/apt/"* "$runtime/var/log/"* \
       "$runtime/usr/share/man/"* "$runtime/usr/share/info/"*

# /lib must be a real empty directory (not a symlink to usr/lib) so `pm` can
# mount a tmpfs at /lib for bind-mounting Runtime 1's ld-linux-aarch64.so.1.
rm -rf "$runtime/lib" "$runtime/lib64"
mkdir -p "$runtime/lib"

# Install compiled tools, $controlfolder compatibility suite, and mount shim.
install -D -m 0755 "$pm_bin" "$runtime/usr/bin/pm"
pm_dir=$runtime/opt/tools/PortMaster
mkdir -p "$pm_dir/libs" "$pm_dir/libs.aarch64" "$pm_dir/resources"
cp -a "$project/overlay/opt/tools/PortMaster/." "$pm_dir/"
chmod 0755 "$pm_dir/control.txt" "$pm_dir/device_info.txt" "$pm_dir/mod_GizletOS.txt" \
    "$pm_dir/funcs.txt" "$pm_dir/pm_platform_helper" "$pm_dir/pm_finish" \
    "$pm_dir/pm_message" "$pm_dir/libgl_default.txt" "$pm_dir/libgl_GizletOS.txt" \
    "$pm_dir/harbourmaster"
chmod 0644 "$pm_dir/version"

install -m 0755 "$build_dir/build/root/gptokeyb2/build/gptokeyb2" "$pm_dir/gptokeyb2"
install -m 0755 "$build_dir/build/root/gptokeyb2/build/lib/libinterpose.so" "$pm_dir/libinterpose.aarch64.so"
ln -sf gptokeyb2 "$pm_dir/gptokeyb"
ln -sf gptokeyb2 "$pm_dir/gptokeyb2.aarch64"

mkdir -p "$runtime/usr/lib/gl4es"
install -m 0755 "$build_dir/build/root/gl4es/lib/libGL.so.1" "$runtime/usr/lib/gl4es/libGL.so.1"
ln -sf libGL.so.1 "$runtime/usr/lib/gl4es/libGL.so"

# Install mount shim over util-linux mount (preserving mount.real).
mv "$runtime/usr/bin/mount" "$runtime/usr/bin/mount.real"
install -m 0755 "$project/overlay/usr/bin/mount" "$runtime/usr/bin/mount"

# Install copyright notices for compiled upstream components and this package.
mkdir -p "$runtime/usr/share/doc/gptokeyb2" "$runtime/usr/share/doc/gl4es" "$runtime/usr/share/doc/runtime-pm"
install -m 0644 "$build_dir/build/root/gptokeyb2/LICENSE.txt" "$runtime/usr/share/doc/gptokeyb2/copyright"
install -m 0644 "$build_dir/build/root/gl4es/LICENSE" "$runtime/usr/share/doc/gl4es/copyright"
install -m 0644 "$project/LICENSE" "$runtime/usr/share/doc/runtime-pm/copyright"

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
    "$runtime/run" "$runtime/run/udev" "$runtime/run/pm/runtimes" \
    "$runtime/home" "$runtime/media" "$runtime/mnt" \
    "$runtime/data/profiles" "$runtime/data/device/runtime/1" "$runtime/data/device/launcher-releases" \
    "$runtime/usr/lib/gizlet" "$runtime/pm/ports" "$runtime/pm/save"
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

# 3. Download corresponding Debian sources for everything shipped in runtime.sqfs.
mkdir -p "$build_dir/build/root/sources"
cp "$build_dir/sources.list" "$build_dir/build/root/sources.list"
in_chroot "$build_dir/build" "
    apt-get $apt_options update -qq
    cd /root/sources
    xargs apt-get $apt_options source -qq --download-only < /root/sources.list >/dev/null
"
cp "$gptk_tar" "$gl4es_tar" "$build_dir/build/root/sources/"

# 4. Stage Schema 3 .gzl package + runtime.sqfs + NOTICE.md + -source.tar.
app=$build_dir/app
mkdir -p "$app/bin" "$app/licenses"
install -m 0755 "$pm_bin" "$app/bin/pm"
python3 "$project/scripts/manifest.py" "$project/gizlet.toml" "$app/manifest.json"
version=$(python3 -c 'import json, sys; print(json.load(open(sys.argv[1]))["version"])' "$app/manifest.json")

python3 "$project/scripts/notice.py" "$project" "$runtime" "$build_dir/sources.list" "$version" "$app/NOTICE.md"
install -m 0644 "$project/LICENSE" "$app/licenses/io.gizlet.runtime-pm-MIT.txt"
install -m 0644 "$build_dir/build/root/gptokeyb2/LICENSE.txt" "$app/licenses/gptokeyb2-GPL-2.0.txt"
install -m 0644 "$build_dir/build/root/gl4es/LICENSE" "$app/licenses/gl4es-MIT.txt"
cp "$app/NOTICE.md" "$dist/sources/io.gizlet.runtime-pm-$version-NOTICE.md"

mksquashfs "$runtime" "$app/runtime.sqfs" -comp zstd -all-root -noappend -no-xattrs -no-progress -quiet
python3 "$project/scripts/pack.py" "$app" "$dist"

mkdir -p "$build_dir/build/root/packaging"
tar -C "$project" --exclude=./dist --exclude=./.git --exclude=./target --exclude=./.cache -cf - . | \
    tar -C "$build_dir/build/root/packaging" -xf -
tar --format=ustar -cf "$dist/sources/io.gizlet.runtime-pm-$version-source.tar" \
    -C "$build_dir/build/root" sources.list sources packaging

ls -lh "$dist" "$dist/sources"
