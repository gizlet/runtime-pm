#!/bin/sh
# ARM64 smoke verification for io.gizlet.runtime-pm:
#   1. Unpacks .gzl and verifies CHECKSUMS + Schema 3 manifest.json + static bin/pm
#   2. Unpacks runtime.sqfs and asserts zero duplicate libc6 / Mesa / ALSA / SDL2
#   3. Pairs runtime.sqfs with a Runtime 1 fixture from Debian forky 20261208T000000Z
#      and verifies every ELF binary/library resolves all dependencies cleanly
#   4. Executes `pm run` inside private mount + PID namespaces with OverlayFS,
#      verifying $controlfolder, mod_GizletOS.txt (gizlet input resolve --sh),
#      harbourmaster, mount shim, gptokeyb2, gl4es, and SIGTERM process cleanup.
set -eu
# Also callable with a preassembled ARM64 fixture. Only the temporary test
# runtime receives mock probes. Nothing is installed into the supplied image.
graphics_smoke() {
    python3 - "$@" <<'PY'
import ctypes, hashlib, json, os, shutil, subprocess, sys, tempfile
from pathlib import Path

pm, runner, base = map(Path,sys.argv[1:])
libc=ctypes.CDLL(None, use_errno=True)
def no_new_privs():
    if os.geteuid()==0:
        os.setgroups([])
        os.setgid(20000)
        os.setuid(20000)
    if libc.prctl(38,1,0,0,0):
        raise OSError(ctypes.get_errno(),"PR_SET_NO_NEW_PRIVS")

def put(path,data):
    path.parent.mkdir(parents=True,exist_ok=True)
    path.write_bytes(data if isinstance(data,bytes) else data.encode())
    path.chmod(0o755)

with tempfile.TemporaryDirectory(prefix="pm-graphics-") as temp:
    top=Path(temp)
    top.chmod(0o755)
    port=top/"port"
    save=top/"save"
    save.mkdir()
    if os.geteuid()==0:
        os.chown(save,20000,20000)
    rt=top/"other-mount"
    rt.mkdir()
    shutil.copytree(base/"lib",rt/"lib",symlinks=True,ignore=shutil.ignore_patterns(
        "libgbm*","libEGL_mesa*","libGLX_mesa*","libgallium*","libvulkan_*","dri","gbm"))
    put(port/"check",r'''#!/bin/bash
set -eu
R=/data/device/runtime/1
[ "$GIZLET_RUNTIME_1" = "$R" ]
[ "$GIZLET_PM_GRAPHICS" = "$1" ]
[ "$LD_PRELOAD" = /usr/lib/libpm_cow.so ]
[ -z "${WRAPPED_PRELOAD+x}" ]
[ "$(awk '/^NoNewPrivs:/ {print $2}' /proc/self/status)" = 1 ]
[ "$(awk 'NR==1 {print $3}' /proc/self/uid_map)" = 1 ]
source "$controlfolder/device_info.txt"
source "$controlfolder/mod_GizletOS.txt"
source "$controlfolder/mod_GizletOS.txt"
if [ "$1" = g31 ]; then
    [ "$GPU_DRIVER" = g31 ]
    [ "$GPU_DRIVER_VERSION" = "$3" ]
    [ "$XDG_CACHE_HOME" = "/tmp/pm-cache/g31/$3/io.gizlet.graphics_test" ]
    [ -w "$XDG_CACHE_HOME" ]
    [[ ":$LD_LIBRARY_PATH:" != *:/usr/lib/gl4es:* ]]
    [ -z "${LIBGL_DRIVERS_PATH+x}${GBM_BACKENDS_PATH+x}${MESA_SHADER_CACHE_DIR+x}" ]
    if [ "$2" = diagnostic ]; then
        [ "$G31_DIAGNOSTIC" = 1 ]
        [ "$VK_DRIVER_FILES" = "$R/diagnostic/custom.json" ]
        [ "$__EGL_VENDOR_LIBRARY_DIRS" = "$R/diagnostic/egl" ]
        [ -z "${__EGL_VENDOR_LIBRARY_FILENAMES+x}" ]
        [ "$__GLX_VENDOR_LIBRARY_NAME" = custom ]
    else
        [ "$VK_DRIVER_FILES" = "$R/share/vulkan/icd.d/g31_icd.json" ]
        [ "$__EGL_VENDOR_LIBRARY_DIRS" = "$R/share/glvnd/egl_vendor.d" ]
        [ "$__EGL_VENDOR_LIBRARY_FILENAMES" = "$__EGL_VENDOR_LIBRARY_DIRS/50_g31.json" ]
        [ -z "${G31_DIAGNOSTIC+x}${__GLX_VENDOR_LIBRARY_NAME+x}${PAN_I_WANT_A_BROKEN_VULKAN_DRIVER+x}${LIBGL_ALWAYS_SOFTWARE+x}" ]
        if source "$controlfolder/libgl_default.txt"; then exit 70; fi
    fi
else
    [ "$VK_DRIVER_FILES" = "$R/share/vulkan/icd.d/panfrost_icd.json:$R/share/vulkan/icd.d/lvp_icd.json" ]
    [ "$GBM_BACKENDS_PATH" = "$R/lib/gbm" ]
    [ "$LIBGL_DRIVERS_PATH" = "$R/lib/dri" ]
fi
case " $DEVICE_CAPABILITIES " in
    *" vulkan "*) [ "$2" = yes ];;
    *) [ "$2" != yes ];;
esac
case " $DEVICE_CAPABILITIES " in
    *" gles "*) [ "$4" = yes ];;
    *) [ "$4" = no ];;
esac
echo pm-graphics-ok
''')
    def invoke(profile,cap,expected=0,gles="no",**extra):
        env={"PATH":"/usr/bin:/bin","GIZLET_APP_ID":"io.gizlet.graphics_test",
             "GIZLET_RUNTIME_1":str(rt),"GIZLET_RUNNER_ROOT":str(runner),
             "VK_DRIVER_FILES":"/host/lib/wrong.json","LIBGL_ALWAYS_SOFTWARE":"1",
             "GIZLET_PM_VULKAN":"1","GIZLET_PM_GLES":"1","GIZLET_PM_GRAPHICS":"forged",
             "WRAPPED_PRELOAD":"/host/not-mounted.so",
             "__GLX_VENDOR_LIBRARY_NAME":"mesa","PAN_I_WANT_A_BROKEN_VULKAN_DRIVER":"1"}
        env.update(extra)
        if os.geteuid()!=0 and "TMPDIR" in os.environ:
            env["TMPDIR"]=os.environ["TMPDIR"]
        run=subprocess.run([pm,"run",f"--dir={port}","--entry=check",f"--save={save}",
            "--",profile,cap,generation,gles],env=env,preexec_fn=no_new_privs,timeout=20,
            capture_output=True,text=True)
        assert run.returncode==expected,(profile,cap,run.returncode,run.stdout,run.stderr)
        assert ("pm-graphics-ok" in run.stdout)==(expected==0),run.stdout
        print("PM graphics userns",profile,"Vulkan",cap,"GLES",gles,"status",expected)
    generation="legacy"
    icd=rt/"share/vulkan/icd.d"
    for name in ["panfrost","lvp"]:
        put(icd/(name+"_icd.json"),"{}")
    probe=rt/"bin/gizlet-vk-info"
    put(probe,"#!/bin/sh\nprintf 'type[0]: cpu\\nswapchain[0]: yes\\nvulkan: ok (1)\\n'\n")
    invoke("mesa","no",gles="yes")
    put(probe,"#!/bin/sh\nprintf 'type[0]: integrated-gpu\\nswapchain[0]: yes\\nvulkan: ok (1)\\n'\n")
    invoke("mesa","yes",gles="yes")
    for file in icd.iterdir():
        file.unlink()
    manifest=rt/"share/doc/g31/graphics.json"
    if os.environ.get("G31_PM_DIST"):
        # Optional real package from the caller, copied into scratch only.
        dist=Path(os.environ["G31_PM_DIST"])
        shutil.copytree(dist/"runtime",rt,dirs_exist_ok=True)
        put(manifest,(dist/"graphics.json").read_bytes())
    else:
        # Offline fixture for CI. The mock payload is never dlopened or
        # treated as a GPU result. It exercises the runner's digest checks.
        payload={
            "share/glvnd/egl_vendor.d/50_g31.json":'{"file_format_version":"1.0.0","ICD":{"library_path":"libEGL_g31.so.0"}}',
            "share/vulkan/icd.d/g31_icd.json":'{"file_format_version":"1.0.0","ICD":{"library_path":"../../../lib/libvulkan_g31.so","api_version":"1.0.0"}}',
            "share/doc/g31/NOTICE":"fixture"}
        for lib in ["libg31_core.so.1","libEGL_g31.so.0","libgbm.so.1","libvulkan_g31.so"]:
            payload["lib/"+lib]=b"\x7fELF\x02\x01"+bytes(10)+b"\x03\x00\xb7\x00"+lib.encode()
        files={}
        for rel,data in payload.items():
            put(rt/rel,data)
            files["runtime/"+rel]=hashlib.sha256((rt/rel).read_bytes()).hexdigest()
        put(manifest,json.dumps(dict(schema=1,qualification="development",target="aarch64-unknown-linux-gnu",
            files=files,source_sha256="1"*64,toolchain_sha256="2"*64,lock_sha256="3"*64)))
    generation=hashlib.sha256(manifest.read_bytes()).hexdigest()
    mock=r'''#!/bin/bash
set -eu
[ "$1" = --g31-compute ]
[ "$GIZLET_RUNTIME_1" = /data/device/runtime/1 ]
[ "$GIZLET_PM_GRAPHICS_ID" = "@ID@" ]
[ "$VK_DRIVER_FILES" = "$GIZLET_RUNTIME_1/share/vulkan/icd.d/g31_icd.json" ]
[ "$__EGL_VENDOR_LIBRARY_FILENAMES" = "$GIZLET_RUNTIME_1/share/glvnd/egl_vendor.d/50_g31.json" ]
[ -z "${LD_PRELOAD+x}${G31_DIAGNOSTIC+x}" ]
echo "G31 compute readback: ok"
'''.replace("@ID@",generation)
    invoke("g31","no")  # successful legacy output does not qualify
    put(probe,mock+"exit 1\n")
    invoke("g31","no")
    put(probe,mock)
    invoke("g31","yes")
    gl_probe=rt/"bin/gizlet-gl-info"
    gl_mock=mock.replace("--g31-compute","--g31-render").replace(
        'echo "G31 compute readback: ok"',
        'echo "renderer: Mali-G31 (Gizlet G31)"\necho "G31 render readback: ok"')
    put(gl_probe,gl_mock.replace("G31 render","G31 diagnostic render"))
    invoke("g31","yes")
    put(gl_probe,gl_mock.replace("Gizlet G31","Panfrost"))
    invoke("g31","yes")
    put(gl_probe,gl_mock+"exit 1\n")
    invoke("g31","yes")
    put(gl_probe,gl_mock)
    invoke("g31","yes",gles="yes")
    invoke("g31","diagnostic",G31_DIAGNOSTIC="1",VK_DRIVER_FILES=str(rt/"diagnostic/custom.json"),
        __EGL_VENDOR_LIBRARY_DIRS=str(rt/"diagnostic/egl"),__GLX_VENDOR_LIBRARY_NAME="custom")
    invoke("g31","foreign-path",2,G31_DIAGNOSTIC="1")
    put(icd/"lvp_icd.json","{}")
    invoke("g31","mixed",126)
    (icd/"lvp_icd.json").unlink()
    blob=rt/"lib/libvulkan_g31.so"
    blob.unlink()
    invoke("g31","missing",126)
    put(blob,"changed")
    invoke("g31","changed",126)
PY
}

if [ "${1:-}" = --graphics ]; then
    [ "$#" -eq 4 ] || { echo "usage: $0 --graphics PM ROOTFS RUNTIME1" >&2; exit 2; }
    graphics_smoke "$2" "$3" "$4"
    exit
fi

[ $# -eq 1 ] || { echo "usage: $0 FILE.gzl" >&2; exit 2; }
[ "$(id -u)" -eq 0 ] || { echo "smoke-test.sh must run as root." >&2; exit 2; }
[ "$(uname -m)" = aarch64 ] || { echo "smoke-test.sh must run on ARM64 Linux." >&2; exit 2; }

project=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
gzl=$(readlink -f -- "$1")
. "$project/upstream.env"

work=$(mktemp -d)
created_profiles_dir=0
created_profile_marker=0
cleanup() {
    if [ "$created_profile_marker" -eq 1 ]; then
        rm -f /data/profiles/.pm_smoke_keep
    fi
    if [ "$created_profiles_dir" -eq 1 ]; then
        rmdir /data/profiles 2>/dev/null || true
        rmdir /data 2>/dev/null || true
    fi
    if [ -d "$work/tiny_save" ]; then
        umount "$work/tiny_save" 2>/dev/null || true
    fi
    rm -rf --one-file-system "$work"
}
trap cleanup EXIT

step() { printf '==> %s\n' "$*"; }
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }

step "Unpack .gzl and verify CHECKSUMS & Schema 3 manifest"
pkg=$work/pkg
mkdir -p "$pkg"
python3 -I -m zipfile -e "$gzl" "$pkg"
chmod 0755 "$pkg/bin/pm"
(cd "$pkg" && sha256sum --quiet -c CHECKSUMS)

python3 - "$pkg/manifest.json" "$project/gizlet.toml" <<'PY'
import json, sys, tomllib
m = json.loads(open(sys.argv[1]).read())
t = tomllib.loads(open(sys.argv[2]).read())
assert m["schema"] == 3, m
assert m["kind"] == "runtime", m
assert m["id"] == t["id"] == "io.gizlet.runtime-pm", m
assert m["name"] == t["name"], m
assert m["version"] == t["version"], m
assert m["runtime"] == t.get("runtime", 1) == 1, m
assert m["target"] == "aarch64-unknown-linux-gnu", m
assert m["tier"] == "lite", m
assert m["entry"] == "bin/pm", m
assert m["rootfs"] == "runtime.sqfs", m
PY

readelf -h "$pkg/bin/pm" | grep -q 'Machine:.*AArch64' || fail "bin/pm is not AArch64 ELF"
if readelf -l "$pkg/bin/pm" | grep -q 'INTERP'; then
    fail "bin/pm is not statically linked"
fi

step "Unpack runtime.sqfs and assert zero duplicate system libraries"
rootfs=$work/rootfs
unsquashfs -q -d "$rootfs" "$pkg/runtime.sqfs"

forbidden=$(find "$rootfs" -not -path '*/var/lib/dpkg/*' \( \( \( -type f -o -type l \) \( \
    -name 'libc.so*' -o -name 'ld-linux-aarch64.so*' -o \
    -name 'libm.so*' -o -name 'libmvec.so*' -o -name 'libpthread.so*' -o \
    -name 'libdl.so*' -o -name 'librt.so*' -o -name 'libresolv.so*' -o \
    -name 'libutil.so*' -o -name 'libanl.so*' -o -name 'libBrokenLocale.so*' -o \
    -name 'libnss_*.so*' -o -name 'libnsl*.so*' -o -name 'libthread_db*.so*' -o \
    -name 'libEGL*' -o -name 'libGLES*' -o -name 'libGLX*' -o \
    -name 'libOpenGL*' -o -name 'libGLdispatch*' -o -name 'libglvnd*' -o \
    -name 'libgbm*' -o -name 'libdrm*' -o -name 'libgallium*' -o \
    -name 'libglapi*' -o -name 'libLLVM*' -o \
    -name 'libasound*' -o -name 'libSDL2*' -o -name 'libSDL3*' -o -name 'libSDL*' -o \
    -name 'ldconfig' -o -name 'getconf' -o -name 'localedef' \
\) \) -o -type d -name 'dri' -o -type d -name 'gconv' -o -type d -name 'alsa-lib' \))
[ -z "$forbidden" ] || fail "duplicate system libraries found in runtime.sqfs: $forbidden"

for req in \
    bin/pm bin/bash usr/bin/gawk usr/bin/sed usr/bin/grep usr/bin/find \
    usr/bin/unzip usr/bin/xdelta3 usr/bin/mount usr/bin/mount.real usr/bin/umount \
    opt/tools/PortMaster/control.txt opt/tools/PortMaster/device_info.txt \
    opt/tools/PortMaster/mod_GizletOS.txt opt/tools/PortMaster/funcs.txt \
    opt/tools/PortMaster/pm_platform_helper opt/tools/PortMaster/pm_finish \
    opt/tools/PortMaster/pm_message opt/tools/PortMaster/harbourmaster \
    opt/tools/PortMaster/gptokeyb2 opt/tools/PortMaster/libinterpose.aarch64.so \
    usr/lib/gl4es/libGL.so.1 usr/lib/libpm_cow.so; do
    [ -e "$rootfs/$req" ] || fail "missing $req in runtime.sqfs"
done

step "Load Runtime 1 fixture from Debian $DEBIAN_SUITE ($DEBIAN_SNAPSHOT) and verify ELF linking"
rt1_raw=$work/rt1_raw
rt1=$work/rt1
if [ -n "${GIZLET_RT1_TAR:-}" ] && [ -f "$GIZLET_RT1_TAR" ]; then
    mkdir -p "$rt1_raw"
    tar -xf "$GIZLET_RT1_TAR" -C "$rt1_raw"
elif [ -f "$project/bazel-bin/runtime/rt1-fixture.tar" ]; then
    mkdir -p "$rt1_raw"
    tar -xf "$project/bazel-bin/runtime/rt1-fixture.tar" -C "$rt1_raw"
else
    mirror=https://snapshot.debian.org/archive/debian/$DEBIAN_SNAPSHOT/
    keyring=/usr/share/keyrings/debian-archive-keyring.gpg
    rt1_pkgs="libc6,libegl1,libegl-mesa0,libgles2,libgbm1,libdrm2,libgl1-mesa-dri,mesa-libgallium,libasound2t64,libsdl2-2.0-0,libevdev2,libstdc++6,libgcc-s1,zlib1g"

    mmdebstrap --mode=root --variant=minbase --architectures="$DEBIAN_ARCH" \
        --aptopt='Acquire::Check-Valid-Until "false"' \
        --aptopt='Acquire::Retries "8"' \
        --aptopt='Acquire::http::Timeout "60"' \
        --aptopt='Acquire::https::Timeout "60"' \
        --aptopt='APT::Install-Recommends "false"' \
        --include="$rt1_pkgs" --format=directory "$DEBIAN_SUITE" "$rt1_raw" \
        "deb [signed-by=$keyring] $mirror $DEBIAN_SUITE main"
fi

mkdir -p "$rt1/lib" "$rt1/share/fonts"
for d in "$rt1_raw/usr/lib/aarch64-linux-gnu" "$rt1_raw/lib/aarch64-linux-gnu"; do
    [ -d "$d" ] && cp -a "$d/." "$rt1/lib/"
done
if [ -d "$rt1_raw/usr/lib/aarch64-linux-gnu/pulseaudio" ]; then
    cp -a "$rt1_raw/usr/lib/aarch64-linux-gnu/pulseaudio/"*.so* "$rt1/lib/" 2>/dev/null || true
fi
if [ ! -e "$rt1/lib/ld-linux-aarch64.so.1" ]; then
    for cand in "$rt1_raw/lib/ld-linux-aarch64.so.1" "$rt1_raw/usr/lib/ld-linux-aarch64.so.1" "$rt1/lib/ld-linux-aarch64.so.1"; do
        [ -e "$cand" ] && cp -a "$cand" "$rt1/lib/ld-linux-aarch64.so.1" && break
    done
fi
[ -f "$rt1/lib/ld-linux-aarch64.so.1" ] || fail "Runtime 1 fixture lacks ld-linux-aarch64.so.1"

lib_path="$rt1/lib:$rootfs/opt/tools/PortMaster:$rootfs/opt/tools/PortMaster/libs.aarch64:$rootfs/usr/lib/gl4es:$rootfs/usr/lib/aarch64-linux-gnu"
for elf in \
    "$rootfs/usr/bin/bash" "$rootfs/usr/bin/gawk" "$rootfs/usr/bin/sed" \
    "$rootfs/usr/bin/grep" "$rootfs/usr/bin/find" "$rootfs/usr/bin/unzip" \
    "$rootfs/usr/bin/xdelta3" "$rootfs/usr/bin/mount.real" "$rootfs/usr/bin/umount" \
    "$rootfs/opt/tools/PortMaster/gptokeyb2" \
    "$rootfs/opt/tools/PortMaster/libinterpose.aarch64.so" \
    "$rootfs/usr/lib/gl4es/libGL.so.1" \
    "$rootfs/usr/lib/libpm_cow.so" \
    "$rt1/lib/libSDL2-2.0.so.0" \
    "$rt1/lib/libSDL3.so.0"; do
    out=$("$rt1/lib/ld-linux-aarch64.so.1" --library-path "$lib_path" --list "$elf" 2>&1) || {
        echo "$out" >&2
        fail "dynamic link failed for $elf"
    }
    if printf '%s\n' "$out" | grep -q 'not found'; then
        echo "$out" >&2
        fail "unresolved library in $elf"
    fi
done

step "Smoke test pm run (OverlayFS, Runtime 1 bind, engine runtimes, \$controlfolder, shims)"
port=$work/my-port
save=$work/save
frt=$work/frt
mock_bin=$work/mock-bin
mkdir -p "$port" "$save" "$frt/bin" "$mock_bin"
printf 'original-ro-content\n' > "$port/ro_file.txt"
printf '#!/bin/sh\necho frt-ok\n' > "$frt/bin/godot"
chmod 0755 "$frt/bin/godot"

# Mock host gizlet CLI supporting `input resolve --sh`.
cat > "$mock_bin/gizlet" <<'EOF'
#!/bin/sh
if [ "$*" = "input resolve --sh" ]; then
    cat <<'SH'
GIZLET_INPUT_VERSION=1
GIZLET_INPUT_FROM_FILE=0
GIZLET_SWAP_AB_RESOLVED=1
GIZLET_GAMEPAD_A=south
GIZLET_GAMEPAD_B=east
GIZLET_GAMEPAD_X=north
GIZLET_GAMEPAD_Y=west
GIZLET_GAMEPAD_L1=left_shoulder
GIZLET_GAMEPAD_R1=right_shoulder
GIZLET_GAMEPAD_L2=left_trigger
GIZLET_GAMEPAD_R2=right_trigger
GIZLET_GAMEPAD_SELECT=back
GIZLET_GAMEPAD_START=start
GIZLET_GAMEPAD_L3=left_stick
GIZLET_GAMEPAD_R3=right_stick
GIZLET_GAMEPAD_UP=dpad_up
GIZLET_GAMEPAD_DOWN=dpad_down
GIZLET_GAMEPAD_LEFT=dpad_left
GIZLET_GAMEPAD_RIGHT=dpad_right
GIZLET_DEADZONE_LEFT=0.25
GIZLET_DEADZONE_RIGHT=0.18
SH
    exit 0
fi
exit 2
EOF
chmod 0755 "$mock_bin/gizlet"

cat > "$port/smoke_entry.sh" <<'EOF'
#!/bin/bash
set -eu

[ "$1" = "--smoke-arg" ] || { echo "missing passthrough arg: $*" >&2; exit 1; }
[ "$controlfolder" = "/opt/tools/PortMaster" ] || { echo "bad controlfolder=$controlfolder" >&2; exit 1; }
[ "$GAMEDIR" = "/pm/ports/io.gizlet.smoke_port" ] || { echo "bad GAMEDIR=$GAMEDIR" >&2; exit 1; }
[ "$(pwd)" = "$GAMEDIR" ] || { echo "bad pwd=$(pwd)" >&2; exit 1; }
[ -x /lib/ld-linux-aarch64.so.1 ] || { echo "missing /lib/ld-linux-aarch64.so.1" >&2; exit 1; }
[ -d /data/device/runtime/1/lib ] || { echo "missing /data/device/runtime/1/lib" >&2; exit 1; }

source "$controlfolder/control.txt"
[ -f "${controlfolder}/mod_${CFW_NAME}.txt" ] && source "${controlfolder}/mod_${CFW_NAME}.txt"
get_controls

[ "$directory" = "pm" ] || { echo "bad directory=$directory" >&2; exit 1; }
[ "$DEVICE_ARCH" = "aarch64" ] || { echo "bad DEVICE_ARCH=$DEVICE_ARCH" >&2; exit 1; }
[ "$CFW_NAME" = "GizletOS" ] || { echo "bad CFW_NAME=$CFW_NAME" >&2; exit 1; }
[ "$ESUDO" = "" ] || { echo "bad ESUDO=$ESUDO" >&2; exit 1; }
[ "$GPTOKEYB" = "/opt/tools/PortMaster/gptokeyb2" ] || { echo "bad GPTOKEYB=$GPTOKEYB" >&2; exit 1; }
[ "$GIZLET_SWAP_AB_RESOLVED" = "1" ] || { echo "bad swap=$GIZLET_SWAP_AB_RESOLVED" >&2; exit 1; }
case "$SDL_GAMECONTROLLERCONFIG" in
    *"a:b0,b:b1,"*) ;;
    *) echo "SDL_GAMECONTROLLERCONFIG missing swapped A/B: $SDL_GAMECONTROLLERCONFIG" >&2; exit 1 ;;
esac
[ -n "$DISPLAY_WIDTH" ] && [ -n "$DISPLAY_HEIGHT" ] || { echo "missing display dims" >&2; exit 1; }

# Verify gptokeyb2 executes cleanly against Runtime 1 SDL2 + libinterpose.aarch64.so.
gptk_ver=$($GPTOKEYB -v)
echo "$gptk_ver" | grep -q "gptokeyb2" || { echo "unexpected gptokeyb2 -v: $gptk_ver" >&2; exit 1; }
$GPTOKEYB2 -v | grep -q "gptokeyb2" || { echo "GPTOKEYB2 failed" >&2; exit 1; }

# Verify gl4es helper sets LIBGL_* and /usr/lib/gl4es on LD_LIBRARY_PATH.
source "$controlfolder/libgl_${CFW_NAME}.txt"
[ "$LIBGL_ES" = "2" ] || { echo "LIBGL_ES=$LIBGL_ES" >&2; exit 1; }
case ":$LD_LIBRARY_PATH:" in
    *:/usr/lib/gl4es:*) ;;
    *) echo "LD_LIBRARY_PATH missing /usr/lib/gl4es: $LD_LIBRARY_PATH" >&2; exit 1 ;;
esac

# Verify harbourmaster offline shim.
"$controlfolder/harbourmaster" --quiet --no-check runtime_check frt_3.5.2.squashfs
if "$controlfolder/harbourmaster" --quiet --no-check runtime_check nonexistent_9.9.squashfs 2>/dev/null; then
    echo "harbourmaster unexpectedly succeeded on missing runtime" >&2
    exit 1
fi

# Verify $controlfolder/libs/<mount_name> and mount shim bind-mounting.
[ -f "$controlfolder/libs/frt_3.5.2.squashfs" ] || { echo "missing libs/frt_3.5.2.squashfs" >&2; exit 1; }
mkdir -p "$GAMEDIR/rt_mnt"
mount "$controlfolder/libs/frt_3.5.2.squashfs" "$GAMEDIR/rt_mnt"
[ "$("$GAMEDIR/rt_mnt/bin/godot")" = "frt-ok" ] || { echo "engine runtime bind mount failed" >&2; exit 1; }
if touch "$GAMEDIR/rt_mnt/ro_test" 2>/dev/null; then
    echo "engine runtime mount should be read-only" >&2
    exit 1
fi
umount "$GAMEDIR/rt_mnt"

# Verify OverlayFS keeps lowerdir read-only while persisting writes in upper.
[ "$(cat "$GAMEDIR/ro_file.txt")" = "original-ro-content" ] || { echo "lowerdir unreadable" >&2; exit 1; }
printf 'modified-in-overlay\n' > "$GAMEDIR/ro_file.txt"
printf 'new-file-in-overlay\n' > "$GAMEDIR/created.txt"
printf 'save-marker\n' > "$GIZLET_SAVE_DIR/marker.txt"
printf 'home-marker\n' > "$HOME/home_probe.txt"

# Verify re-sourcing control.txt / funcs.txt in a child shell defines helper functions.
bash -c 'source "$controlfolder/funcs.txt" && declare -F bind_directories >/dev/null' || {
    echo "child shell funcs.txt sourcing failed" >&2
    exit 1
}

pm_message "smoke ok"
pm_platform_helper "$GAMEDIR/smoke_entry.sh"
pm_finish
EOF
chmod 0755 "$port/smoke_entry.sh"
chmod -R a-w "$port"

runtimes_json="[{\"id\":\"io.gizlet.runtime-frt\",\"mount_names\":[\"frt_3.5.2.squashfs\"],\"path\":\"$frt\"}]"

# Test 1: Runner mounted at GIZLET_RUNNER_ROOT.
PATH="$mock_bin:$PATH" \
    GIZLET_APP_ID="io.gizlet.smoke_port" \
    GIZLET_RUNTIME_1="$rt1" \
    GIZLET_RUNNER_ROOT="$rootfs" \
    GIZLET_RUNTIMES_JSON="$runtimes_json" \
    "$pkg/bin/pm" run --dir="$port" --entry="smoke_entry.sh" --save="$save" -- --smoke-arg

[ "$(cat "$port/ro_file.txt")" = "original-ro-content" ] || fail "OverlayFS mutated lowerdir!"
[ ! -e "$port/created.txt" ] || fail "OverlayFS leaked created file into lowerdir!"
[ "$(cat "$save/upper/ro_file.txt")" = "modified-in-overlay" ] || fail "OverlayFS upper missing modified file"
[ "$(cat "$save/upper/created.txt")" = "new-file-in-overlay" ] || fail "OverlayFS upper missing created file"
[ "$(cat "$save/marker.txt")" = "save-marker" ] || fail "GIZLET_SAVE_DIR did not persist"
[ "$(cat "$save/home/home_probe.txt")" = "home-marker" ] || fail "HOME did not persist"

# Test 2: Self-mounted runtime.sqfs (without GIZLET_RUNNER_ROOT).
save2=$work/save2
mkdir -p "$save2"
PATH="$mock_bin:$PATH" \
    GIZLET_APP_ID="io.gizlet.smoke_port" \
    GIZLET_RUNTIME_1="$rt1" \
    GIZLET_RUNTIMES_JSON="$runtimes_json" \
    "$pkg/bin/pm" run --dir="$port" --entry="smoke_entry.sh" --save="$save2" -- --smoke-arg

# Test 3: Unchanged PortMaster launcher overriding GAMEDIR="/$directory/ports/<port>".
unmod_port=$work/unmodified_pkg
unmod_save=$work/unmodified_save
mkdir -p "$unmod_port/unmodified_port" "$unmod_save"
printf 'port-asset\n' > "$unmod_port/unmodified_port/game_data.bin"
cat > "$unmod_port/Launch Unmodified.sh" <<'EOF'
#!/bin/bash
XDG_DATA_HOME=${XDG_DATA_HOME:-$HOME/.local/share}
if [ -d "/opt/system/Tools/PortMaster/" ]; then
    controlfolder="/opt/system/Tools/PortMaster"
elif [ -d "/opt/tools/PortMaster/" ]; then
    controlfolder="/opt/tools/PortMaster"
elif [ -d "/roms/ports/PortMaster/" ]; then
    controlfolder="/roms/ports/PortMaster"
else
    controlfolder="/roms/ports/PortMaster"
fi
source "$controlfolder/control.txt"
[ -f "${controlfolder}/mod_${CFW_NAME}.txt" ] && source "${controlfolder}/mod_${CFW_NAME}.txt"
get_controls
GAMEDIR="/$directory/ports/unmodified_port"
cd "$GAMEDIR"
[ -f "$GAMEDIR/game_data.bin" ] || { echo "missing game_data.bin in $GAMEDIR" >&2; exit 1; }
printf 'unmodified-ok\n' > "$GAMEDIR/wrote.txt"
pm_finish
EOF
chmod 0755 "$unmod_port/Launch Unmodified.sh"
chmod -R a-w "$unmod_port"

PATH="$mock_bin:$PATH" \
    GIZLET_APP_ID="io.portmaster.unmodified-alias" \
    GIZLET_RUNTIME_1="$rt1" \
    GIZLET_RUNNER_ROOT="$rootfs" \
    "$pkg/bin/pm" run --dir="$unmod_port" --entry="Launch Unmodified.sh" --save="$unmod_save"

[ ! -e "$unmod_port/unmodified_port/wrote.txt" ] || fail "unmodified launcher mutated lowerdir"
[ "$(cat "$unmod_save/upper/unmodified_port/wrote.txt")" = "unmodified-ok" ] || fail "unmodified launcher OverlayFS upper missing write"

step "Verify SIGTERM propagation and full PID-namespace / process-tree cleanup"
chmod u+w "$port"
cat > "$port/hang.sh" <<'EOF'
#!/bin/bash
sleep 60 &
bg_pid=$!
printf '%s\n' "$bg_pid" > "$GIZLET_SAVE_DIR/bg_pid"
touch "$GIZLET_SAVE_DIR/ready"
wait "$bg_pid"
EOF
chmod 0755 "$port/hang.sh"
chmod a-w "$port"

save3=$work/save3
mkdir -p "$save3"
GIZLET_APP_ID="io.gizlet.hang_port" \
    GIZLET_RUNTIME_1="$rt1" \
    GIZLET_RUNNER_ROOT="$rootfs" \
    "$pkg/bin/pm" run --dir="$port" --entry="hang.sh" --save="$save3" &
pm_pid=$!

tries=0
while [ ! -e "$save3/ready" ]; do
    kill -0 "$pm_pid" 2>/dev/null || fail "pm exited before ready marker"
    [ "$tries" -lt 100 ] || fail "timed out waiting for hang.sh ready marker"
    sleep 0.1
    tries=$((tries + 1))
done

kill -TERM "$pm_pid"
status=0
wait "$pm_pid" || status=$?
[ "$status" -eq 143 ] || fail "expected pm exit status 143 on SIGTERM, got $status"

# Verify no lingering sleep/bash process from our test remains on host.
if pgrep -f "hang.sh" >/dev/null 2>&1; then
    fail "hang.sh survived after pm exited"
fi

step "Verify setup failure after host bind mounts does not touch host files"
if [ ! -d /data/profiles ]; then
    mkdir -p /data/profiles
    created_profiles_dir=1
fi
printf 'keep-me\n' > /data/profiles/.pm_smoke_keep
created_profile_marker=1

fail_save=$work/fail_save
mkdir -p "$fail_save/upper"
printf '#!/bin/sh\nexit 0\n' > "$fail_save/upper/run.sh"
chmod 0755 "$fail_save/upper/run.sh"

# Force OverlayFS mount failure (lowerdir == upperdir) AFTER /dev and /data/profiles bind.
if GIZLET_APP_ID="io.gizlet.fail_cleanup" \
    GIZLET_RUNTIME_1="$rt1" \
    GIZLET_RUNNER_ROOT="$rootfs" \
    "$pkg/bin/pm" run --dir="$fail_save/upper" --entry="run.sh" --save="$fail_save" 2>/dev/null; then
    fail "expected pm run with overlapping lowerdir/upperdir to fail"
fi
[ "$(cat /data/profiles/.pm_smoke_keep)" = "keep-me" ] || fail "cleanup touched /data/profiles!"
[ -c /dev/null ] || fail "cleanup affected /dev!"

step "Smoke test unprivileged pm run (UID 20000, NoNewPrivs=1, CLONE_NEWUSER, libpm_cow.so, ENOSPC, setsid cleanup)"
chmod 0755 "$work"
chmod -R a+rX "$rt1" "$rootfs" "$port" "$frt" "$mock_bin" "$pkg"

step "Check graphics selection and capability proofs after the user namespace pivot"
graphics_smoke "$pkg/bin/pm" "$rootfs" "$rt1"
unpriv_save=$work/unpriv_save
unpriv_save2=$work/unpriv_save2
unpriv_detached_save=$work/unpriv_detached_save
tiny_save=$work/tiny_save
mkdir -p "$unpriv_save" "$unpriv_save2" "$unpriv_detached_save" "$tiny_save"
chown 20000:20000 "$unpriv_save" "$unpriv_save2" "$unpriv_detached_save"
chmod 0700 "$unpriv_save" "$unpriv_save2" "$unpriv_detached_save"
mount -t tmpfs -o mode=0700,uid=20000,gid=20000,size=1m tmpfs "$tiny_save"

unpriv_port=$work/unpriv_port
mkdir -p "$unpriv_port/sub/deep" "$unpriv_port/bulk"
printf 'unpriv-ro\n' > "$unpriv_port/ro_file.txt"
printf 'fopen-init:' > "$unpriv_port/sub/deep/ro_fopen.txt"
printf 'sym-init\n' > "$unpriv_port/sub/deep/sym_target.txt"
ln -sf sym_target.txt "$unpriv_port/sub/deep/sym_link"
ln -sf /etc/hosts "$unpriv_port/sub/deep/escape_link"
printf 'zero-trunc-initial-data\n' > "$unpriv_port/sub/deep/trunc_zero.bin"

python3 - "$unpriv_port" <<'PY'
import pathlib, sys

base = pathlib.Path(sys.argv[1])
deep = base / "sub" / "deep"

# > 4 MiB root-owned assets (plus 32 MiB filler = > 50 MiB total lowerdir).
def make_marked(path: pathlib.Path, size: int, head: bytes, tail: bytes):
    with path.open("wb") as f:
        f.write(head)
        fill_len = size - len(head) - len(tail)
        chunk = b"PM-ASSET-" * 128
        while fill_len > 0:
            part = chunk[:min(len(chunk), fill_len)]
            f.write(part)
            fill_len -= len(part)
        f.write(tail)

make_marked(deep / "big_rw.bin", 6 * 1024 * 1024, b"BIG-START-012345", b"BIG-TAIL-6789ABC")
make_marked(deep / "big_chmod.bin", 5 * 1024 * 1024, b"CHMOD-HEAD", b"CHMOD-TAIL")
make_marked(deep / "big_trunc.bin", 5 * 1024 * 1024, b"TRUNC-PREFIX-XYZ", b"TRUNC-TAIL")
make_marked(deep / "big_utime.bin", 5 * 1024 * 1024, b"UTIME-HEAD", b"UTIME-TAIL")
make_marked(deep / "enospc_6m.bin", 6 * 1024 * 1024, b"ENOSPC-HEAD", b"ENOSPC-TAIL-INTACT")
make_marked(deep / "concurrent_5m.bin", 5 * 1024 * 1024, b"CONC-HEAD-012345", b"CONC-TAIL-012345")
make_marked(deep / "fork_a_12m.bin", 12 * 1024 * 1024, b"FORK-A-HEAD-0123", b"FORK-A-TAIL-0123")
make_marked(deep / "fork_b_5m.bin", 5 * 1024 * 1024, b"FORK-B-HEAD-0123", b"FORK-B-TAIL-0123")

(base / "static_cfg.ini").write_text("static-before\n", encoding="utf-8")
(deep / "static_nested.txt").write_text("nested-before\n", encoding="utf-8")

with (base / "bulk" / "filler_32m.bin").open("wb") as f:
    f.truncate(32 * 1024 * 1024)
PY

cat > "$work/static_probe.c" <<'EOF'
#define _GNU_SOURCE
#include <fcntl.h>
#include <stdio.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <unistd.h>

static int sys_openat(int dfd, const char *p, int flags, mode_t mode) {
    return (int)syscall(SYS_openat, dfd, p, flags, (unsigned int)mode);
}

int main(int argc, char **argv) {
    if (argc != 2) {
        return 2;
    }
    const char *gd = argv[1];
    char p1[1024], p2[1024];
    snprintf(p1, sizeof(p1), "%s/static_cfg.ini", gd);
    snprintf(p2, sizeof(p2), "%s/sub/deep/static_nested.txt", gd);

    int fd1 = sys_openat(AT_FDCWD, p1, O_RDWR, 0);
    if (fd1 < 0) {
        perror("static SYS_openat static_cfg.ini");
        return 1;
    }
    const char *msg1 = "static-wrote!\n";
    if ((long)syscall(SYS_lseek, fd1, 0, SEEK_SET) != 0 ||
        (long)syscall(SYS_write, fd1, msg1, strlen(msg1)) != (long)strlen(msg1)) {
        perror("static write p1");
        return 1;
    }
    syscall(SYS_close, fd1);

    int fd2 = sys_openat(AT_FDCWD, p2, O_WRONLY | O_APPEND, 0);
    if (fd2 < 0) {
        perror("static SYS_openat static_nested.txt");
        return 1;
    }
    const char *msg2 = "static-append\n";
    if ((long)syscall(SYS_write, fd2, msg2, strlen(msg2)) != (long)strlen(msg2)) {
        perror("static write p2");
        return 1;
    }
    syscall(SYS_close, fd2);

    if (syscall(SYS_fchmodat, AT_FDCWD, p2, 0640, 0) != 0) {
        perror("static SYS_fchmodat static_nested.txt");
        return 1;
    }
    return 0;
}
EOF
gcc -static -std=gnu11 -O2 "$work/static_probe.c" -o "$unpriv_port/static_probe"
if readelf -l "$unpriv_port/static_probe" | grep -q 'INTERP'; then
    fail "static_probe is unexpectedly dynamically linked"
fi
chmod 0755 "$unpriv_port/static_probe"

cat > "$work/cow_probe.c" <<'EOF'
#define _GNU_SOURCE
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

static void die(const char *msg) {
    perror(msg);
    exit(1);
}

struct fork_thread_arg {
    const char *path;
    int start_fd;
    volatile int started;
    volatile int done;
};

static void *fork_worker_fn(void *raw) {
    struct fork_thread_arg *arg = (struct fork_thread_arg *)raw;
    char ch = 0;
    while (read(arg->start_fd, &ch, 1) < 0 && errno == EINTR) {}
    arg->started = 1;
    int fd = open(arg->path, O_RDWR);
    if (fd < 0) {
        perror("thread open fork_a_12m.bin");
        arg->done = -1;
        return NULL;
    }
    if (lseek(fd, 16, SEEK_SET) != 16 || write(fd, "THREAD-A-OK!", 12) != 12) {
        perror("thread write fork_a_12m.bin");
        close(fd);
        arg->done = -1;
        return NULL;
    }
    close(fd);
    arg->done = 1;
    return NULL;
}

static int test_concurrent_first_write(const char *path) {
    int go_pipe[2];
    if (pipe(go_pipe) != 0) die("pipe");
    pid_t pids[4];
    for (int i = 0; i < 4; i++) {
        pid_t p = fork();
        if (p < 0) die("fork concurrent");
        if (p == 0) {
            close(go_pipe[1]);
            char ch = 0;
            if (read(go_pipe[0], &ch, 1) != 1) _exit(2);
            close(go_pipe[0]);

            int fd = open(path, O_RDWR);
            if (fd < 0) {
                perror("concurrent open O_RDWR");
                _exit(3);
            }
            char slot[32];
            snprintf(slot, sizeof(slot), "SLOT-%02d-UPDATED!", i);
            off_t off = 16 + (off_t)i * 32;
            if (lseek(fd, off, SEEK_SET) != off || write(fd, slot, 16) != 16) {
                perror("concurrent write");
                close(fd);
                _exit(4);
            }
            close(fd);
            _exit(0);
        }
        pids[i] = p;
    }
    close(go_pipe[0]);
    if (write(go_pipe[1], "GO!!", 4) != 4) die("write go_pipe");
    close(go_pipe[1]);

    for (int i = 0; i < 4; i++) {
        int status = 0;
        if (waitpid(pids[i], &status, 0) < 0) die("waitpid concurrent");
        if (!WIFEXITED(status) || WEXITSTATUS(status) != 0) {
            fprintf(stderr, "concurrent child %d failed status=%d\n", i, status);
            return 1;
        }
    }

    int fd = open(path, O_RDONLY);
    if (fd < 0) die("reopen concurrent");
    struct stat st;
    if (fstat(fd, &st) != 0 || st.st_size != 5LL * 1024 * 1024) {
        fprintf(stderr, "concurrent size mismatch\n");
        return 1;
    }
    char hdr[256];
    if (read(fd, hdr, sizeof(hdr)) != (ssize_t)sizeof(hdr)) die("read concurrent hdr");
    if (memcmp(hdr, "CONC-HEAD-012345", 16) != 0) {
        fprintf(stderr, "concurrent header corrupted\n");
        return 1;
    }
    for (int i = 0; i < 4; i++) {
        char expected[32];
        snprintf(expected, sizeof(expected), "SLOT-%02d-UPDATED!", i);
        if (memcmp(hdr + 16 + i * 32, expected, 16) != 0) {
            fprintf(stderr, "concurrent slot %d lost due to copy-up race!\n", i);
            return 1;
        }
    }
    char tail[16];
    if (lseek(fd, st.st_size - 16, SEEK_SET) < 0 || read(fd, tail, 16) != 16) die("read concurrent tail");
    if (memcmp(tail, "CONC-TAIL-012345", 16) != 0) {
        fprintf(stderr, "concurrent tail corrupted\n");
        return 1;
    }
    close(fd);
    return 0;
}

static int test_fork_during_cow(const char *gd) {
    char path_a[1024], path_b[1024];
    snprintf(path_a, sizeof(path_a), "%s/sub/deep/fork_a_12m.bin", gd);
    snprintf(path_b, sizeof(path_b), "%s/sub/deep/fork_b_5m.bin", gd);

    int start_pipe[2];
    if (pipe(start_pipe) != 0) die("pipe fork test");
    struct fork_thread_arg arg = {
        .path = path_a,
        .start_fd = start_pipe[0],
        .started = 0,
        .done = 0,
    };
    pthread_t th;
    if (pthread_create(&th, NULL, fork_worker_fn, &arg) != 0) die("pthread_create");

    if (write(start_pipe[1], "1", 1) != 1) die("write start_pipe");
    while (!arg.started) {
        struct timespec ts = {0, 50000};
        nanosleep(&ts, NULL);
    }
    char deep_dir[1024];
    snprintf(deep_dir, sizeof(deep_dir), "%s/sub/deep", gd);
    int saw_temp = 0;
    for (int poll_i = 0; poll_i < 2000 && !arg.done && !saw_temp; poll_i++) {
        DIR *d = opendir(deep_dir);
        if (d != NULL) {
            struct dirent *ent;
            while ((ent = readdir(d)) != NULL) {
                if (strncmp(ent->d_name, ".pm-cow.", 8) == 0) {
                    saw_temp = 1;
                    break;
                }
            }
            closedir(d);
        }
        if (!saw_temp) {
            struct timespec ts = {0, 100000};
            nanosleep(&ts, NULL);
        }
    }

    pid_t child = fork();
    if (child < 0) die("fork during cow");
    if (child == 0) {
        int fd = open(path_b, O_RDWR);
        if (fd < 0) _exit(10);
        if (lseek(fd, 16, SEEK_SET) != 16 || write(fd, "FORK-CHILD-OK!", 14) != 14) {
            close(fd);
            _exit(11);
        }
        close(fd);
        _exit(0);
    }

    int done_ok = 0;
    for (int i = 0; i < 200; i++) {
        int status = 0;
        pid_t rc = waitpid(child, &status, WNOHANG);
        if (rc == child) {
            if (!WIFEXITED(status) || WEXITSTATUS(status) != 0) {
                fprintf(stderr, "fork-during-cow child failed status=%d\n", status);
                return 1;
            }
            done_ok = 1;
            break;
        }
        struct timespec wait_ts = {0, 25000000};
        nanosleep(&wait_ts, NULL);
    }
    if (!done_ok) {
        kill(child, SIGKILL);
        waitpid(child, NULL, 0);
        fprintf(stderr, "fork-during-cow child deadlocked on inherited cow lock!\n");
        return 1;
    }

    pthread_join(th, NULL);
    close(start_pipe[0]);
    close(start_pipe[1]);
    if (arg.done != 1) {
        fprintf(stderr, "fork worker thread failed\n");
        return 1;
    }

    char buf[32];
    int fda = open(path_a, O_RDONLY);
    if (fda < 0 || lseek(fda, 0, SEEK_SET) != 0 || read(fda, buf, 28) != 28) die("verify fork_a");
    if (memcmp(buf, "FORK-A-HEAD-0123THREAD-A-OK!", 28) != 0) {
        fprintf(stderr, "fork_a content mismatch\n");
        return 1;
    }
    close(fda);

    int fdb = open(path_b, O_RDONLY);
    if (fdb < 0 || lseek(fdb, 0, SEEK_SET) != 0 || read(fdb, buf, 30) != 30) die("verify fork_b");
    if (memcmp(buf, "FORK-B-HEAD-0123FORK-CHILD-OK!", 30) != 0) {
        fprintf(stderr, "fork_b content mismatch\n");
        return 1;
    }
    close(fdb);
    return 0;
}

int main(int argc, char **argv) {
    if (argc == 3 && strcmp(argv[1], "--expect-enospc") == 0) {
        const char *p = argv[2];
        errno = 0;
        int fd = open(p, O_RDWR);
        if (fd >= 0) {
            fprintf(stderr, "expected ENOSPC opening %s, unexpectedly succeeded\n", p);
            close(fd);
            return 1;
        }
        if (errno != ENOSPC) {
            fprintf(stderr, "expected errno=ENOSPC (%d), got %d (%s)\n", ENOSPC, errno, strerror(errno));
            return 1;
        }
        return 0;
    }
    if (argc == 3 && strcmp(argv[1], "--concurrent") == 0) {
        return test_concurrent_first_write(argv[2]);
    }
    if (argc == 3 && strcmp(argv[1], "--fork-during-cow") == 0) {
        return test_fork_during_cow(argv[2]);
    }

    if (argc != 2) {
        fprintf(stderr, "usage: %s <gamedir>\n", argv[0]);
        return 2;
    }
    const char *gd = argv[1];
    char path[1024];

    /* 1. In-place O_RDWR patch on 6 MiB file preserves header, tail, and size. */
    snprintf(path, sizeof(path), "%s/sub/deep/big_rw.bin", gd);
    int fd = open(path, O_RDWR);
    if (fd < 0) die("open big_rw.bin O_RDWR");
    if (lseek(fd, 16, SEEK_SET) != 16) die("lseek 16");
    if (write(fd, "PATCHED-IN-PLACE", 16) != 16) die("write patch");
    close(fd);

    fd = open(path, O_RDONLY);
    if (fd < 0) die("reopen big_rw.bin");
    struct stat st;
    if (fstat(fd, &st) != 0) die("fstat big_rw.bin");
    if (st.st_size != 6LL * 1024 * 1024) {
        fprintf(stderr, "bad big_rw.bin size: %lld\n", (long long)st.st_size);
        return 1;
    }
    char buf[32];
    if (read(fd, buf, 32) != 32) die("read head");
    if (memcmp(buf, "BIG-START-012345PATCHED-IN-PLACE", 32) != 0) {
        fprintf(stderr, "header/patch mismatch\n");
        return 1;
    }
    if (lseek(fd, st.st_size - 16, SEEK_SET) < 0) die("lseek tail");
    if (read(fd, buf, 16) != 16) die("read tail");
    if (memcmp(buf, "BIG-TAIL-6789ABC", 16) != 0) {
        fprintf(stderr, "tail mismatch after O_RDWR copy-up\n");
        return 1;
    }
    close(fd);

    /* 2. fopen("a") appends without losing existing content. */
    snprintf(path, sizeof(path), "%s/sub/deep/ro_fopen.txt", gd);
    FILE *fp = fopen(path, "a");
    if (!fp) die("fopen a");
    if (fputs("appended", fp) < 0 || fclose(fp) != 0) die("fputs/fclose");

    /* 3. freopen("r+") through symlink copies up target without clobbering symlink. */
    snprintf(path, sizeof(path), "%s/sub/deep/sym_link", gd);
    FILE *seed = fopen("/dev/null", "r");
    if (!seed) die("fopen /dev/null");
    FILE *rfp = freopen(path, "r+", seed);
    if (!rfp) die("freopen sym_link r+");
    if (fseek(rfp, 0, SEEK_END) != 0) die("fseek");
    if (fputs("freopen-ok\n", rfp) < 0 || fclose(rfp) != 0) die("fputs freopen");
    if (lstat(path, &st) != 0 || !S_ISLNK(st.st_mode)) {
        fprintf(stderr, "sym_link ceased to be a symlink!\n");
        return 1;
    }

    /* 4. Symlink escaping /pm/ports/ must NOT be copied up or opened RW. */
    snprintf(path, sizeof(path), "%s/sub/deep/escape_link", gd);
    int efd = open(path, O_WRONLY);
    if (efd >= 0) {
        fprintf(stderr, "escape_link unexpectedly opened O_WRONLY\n");
        close(efd);
        return 1;
    }
    return 0;
}
EOF
gcc -std=gnu11 -O2 -D_FORTIFY_SOURCE=2 -pthread "$work/cow_probe.c" -o "$unpriv_port/cow_probe"
chmod 0755 "$unpriv_port/cow_probe"

# Check what a native application sees inside PM, including the entire locale.
cat > "$work/locale_probe.c" <<'EOF'
#include <langinfo.h>
#include <locale.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <wchar.h>

int main(void) {
    if (!setlocale(LC_ALL, "") || strcmp(nl_langinfo(CODESET), "UTF-8") != 0) {
        fputs("PM did not initialize a full UTF-8 locale\n", stderr);
        return 1;
    }
    const char original[] = "新的世界";
    wchar_t wide[16];
    char name[64];
    if (mbstowcs(wide, original, 16) != 4 ||
        wcstombs(name, wide, sizeof name) != strlen(original) ||
        strcmp(name, original) != 0) {
        fputs("UTF-8 filename round trip failed\n", stderr);
        return 1;
    }
    return 0;
}
EOF
gcc -std=gnu11 -O2 "$work/locale_probe.c" -o "$unpriv_port/locale_probe"
chmod 0755 "$unpriv_port/locale_probe"

cat > "$unpriv_port/unpriv_entry.sh" <<'EOF'
#!/bin/bash
set -eu

[ "$(id -u)" -eq 0 ] || { echo "expected container uid 0, got $(id -u)" >&2; exit 1; }
grep -Eq '^[[:space:]]*0[[:space:]]+20000[[:space:]]+1$' /proc/self/uid_map || {
    echo "unexpected uid_map: $(cat /proc/self/uid_map)" >&2
    exit 1
}
grep -Eq '^NoNewPrivs:[[:space:]]*1$' /proc/self/status || {
    echo "expected NoNewPrivs: 1" >&2
    exit 1
}
[ -n "${GIZLET_BROKER:-}" ] || { echo "GIZLET_BROKER was stripped" >&2; exit 1; }
[ -S "$GIZLET_BROKER" ] || { echo "GIZLET_BROKER is not a socket inside container: $GIZLET_BROKER" >&2; exit 1; }
[ "${LD_PRELOAD:-}" = "/usr/lib/libpm_cow.so" ] || {
    echo "expected LD_PRELOAD=/usr/lib/libpm_cow.so, got ${LD_PRELOAD:-}" >&2
    exit 1
}

source "$controlfolder/control.txt"
[ -f "${controlfolder}/mod_${CFW_NAME}.txt" ] && source "${controlfolder}/mod_${CFW_NAME}.txt"
get_controls

case "$GPTOKEYB2" in
    *"libinterpose.aarch64.so:/usr/lib/libpm_cow.so"*) ;;
    *) echo "GPTOKEYB2 did not preserve LD_PRELOAD: $GPTOKEYB2" >&2; exit 1 ;;
esac

mkdir -p "$GAMEDIR/rt_mnt"
mount "$controlfolder/libs/frt_3.5.2.squashfs" "$GAMEDIR/rt_mnt"
[ "$("$GAMEDIR/rt_mnt/bin/godot")" = "frt-ok" ] || { echo "unpriv engine runtime bind mount failed" >&2; exit 1; }
umount "$GAMEDIR/rt_mnt"

[ "$(cat "$GAMEDIR/ro_file.txt")" = "unpriv-ro" ] || { echo "unpriv lowerdir unreadable" >&2; exit 1; }
printf 'unpriv-overlay-write\n' > "$GAMEDIR/ro_file.txt"
printf 'new-empty\n' > "$GAMEDIR/sub/deep/trunc_zero.bin"
printf 'unpriv-created\n' > "$GAMEDIR/created.txt"
printf 'unpriv-save\n' > "$GIZLET_SAVE_DIR/marker.txt"
"$GAMEDIR/locale_probe"
printf 'utf8-save\n' > "$GIZLET_SAVE_DIR/新的世界"
[ "$(cat "$GIZLET_SAVE_DIR/新的世界")" = "utf8-save" ]

# Exercise C open(O_RDWR), fopen(a), freopen(r+), symlink preservation, >4 MiB & >32 MiB lowerdir.
"$GAMEDIR/cow_probe" "$GAMEDIR"
"$GAMEDIR/cow_probe" --concurrent "$GAMEDIR/sub/deep/concurrent_5m.bin"
"$GAMEDIR/cow_probe" --fork-during-cow "$GAMEDIR"
"$GAMEDIR/static_probe" "$GAMEDIR"
grep -q "static-wrote!" "$GAMEDIR/static_cfg.ini" || {
    echo "static binary write to lower config failed" >&2
    exit 1
}
[ "$(stat -c %a "$GAMEDIR/sub/deep/static_nested.txt")" = "640" ] || {
    echo "static binary SYS_fchmodat failed" >&2
    exit 1
}
grep -q "static-append" "$GAMEDIR/sub/deep/static_nested.txt" || {
    echo "static binary append failed" >&2
    exit 1
}
[ "$(cat "$GAMEDIR/sub/deep/ro_fopen.txt")" = "fopen-init:appended" ] || {
    echo "fopen(a) failed on lower file" >&2
    exit 1
}
grep -q "freopen-ok" "$GAMEDIR/sub/deep/sym_target.txt" || {
    echo "freopen(r+) symlink target update missing" >&2
    exit 1
}

# Exercise chmod, truncate, touch (utimensat) on >4 MiB root-owned files.
chmod 0640 "$GAMEDIR/sub/deep/big_chmod.bin"
[ "$(stat -c %a "$GAMEDIR/sub/deep/big_chmod.bin")" = "640" ] || {
    echo "chmod on 5 MiB lower file failed" >&2
    exit 1
}
truncate -s 16 "$GAMEDIR/sub/deep/big_trunc.bin"
[ "$(stat -c %s "$GAMEDIR/sub/deep/big_trunc.bin")" -eq 16 ] || {
    echo "truncate on 5 MiB lower file failed" >&2
    exit 1
}
[ "$(cat "$GAMEDIR/sub/deep/big_trunc.bin")" = "TRUNC-PREFIX-XYZ" ] || {
    echo "truncate did not preserve file prefix" >&2
    exit 1
}
touch -d "2025-01-01 00:00:00 UTC" "$GAMEDIR/sub/deep/big_utime.bin"

pm_finish
EOF

cat > "$unpriv_port/enospc_entry.sh" <<'EOF'
#!/bin/bash
set -eu
target="$GAMEDIR/sub/deep/enospc_6m.bin"
"$GAMEDIR/cow_probe" --expect-enospc "$target"
if [ "$(stat -c %s "$target")" -ne $((6 * 1024 * 1024)) ]; then
    echo "ENOSPC corrupted/truncated original asset size" >&2
    exit 1
fi
head_bytes=$(dd if="$target" bs=1 count=11 2>/dev/null)
[ "$head_bytes" = "ENOSPC-HEAD" ] || {
    echo "ENOSPC corrupted asset header: $head_bytes" >&2
    exit 1
}
tail_bytes=$(tail -c 18 "$target")
[ "$tail_bytes" = "ENOSPC-TAIL-INTACT" ] || {
    echo "ENOSPC corrupted asset tail: $tail_bytes" >&2
    exit 1
}
if find "$GAMEDIR" -name '.pm-cow.*' | grep -q .; then
    echo "stale .pm-cow temp file left after ENOSPC" >&2
    exit 1
fi
EOF

cat > "$unpriv_port/detached_helper.sh" <<'EOF'
#!/bin/bash
trap 'printf "detached-flushed-ok\n" > "$GIZLET_SAVE_DIR/detached_flushed"; exit 0' TERM
touch "$GIZLET_SAVE_DIR/detached_ready"
sleep 60 &
wait $!
EOF

cat > "$unpriv_port/detached_entry.sh" <<'EOF'
#!/bin/bash
set -eu
setsid "$GAMEDIR/detached_helper.sh" PM_DETACHED_SMOKE_MARKER </dev/null >/dev/null 2>&1 &

tries=0
while [ ! -e "$GIZLET_SAVE_DIR/detached_ready" ]; do
    [ "$tries" -lt 100 ] || { echo "detached helper did not signal ready" >&2; exit 1; }
    sleep 0.05
    tries=$((tries + 1))
done
exit 0
EOF

chmod 0755 "$unpriv_port/unpriv_entry.sh" "$unpriv_port/enospc_entry.sh" "$unpriv_port/detached_helper.sh" "$unpriv_port/detached_entry.sh"
chmod -R a+rX,a-w "$unpriv_port"

broker_dir=$work/broker
mkdir -p "$broker_dir"
chmod 0711 "$broker_dir"
broker_sock=$broker_dir/test.sock

python3 - "$broker_sock" "$mock_bin:$PATH" "$rt1" "$rootfs" "$runtimes_json" "$pkg/bin/pm" "$unpriv_port" "$unpriv_save" "$unpriv_save2" "$tiny_save" "$unpriv_detached_save" <<'PY'
import ctypes, os, signal, socket, subprocess, sys, time

broker_sock, path_env, rt1, rootfs, rt_json, pm_bin, port_dir, save1, save2, tiny_save, detached_save = sys.argv[1:]

srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
srv.bind(broker_sock)
srv.listen(1)
os.chown(broker_sock, 20000, 20000)
os.chmod(broker_sock, 0o600)

libc = ctypes.CDLL("libc.so.6", use_errno=True)
PR_SET_NO_NEW_PRIVS = 38

def drop_privs():
    os.setgid(20000)
    os.setuid(20000)
    os.umask(0o007)
    if libc.prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) != 0:
        err = ctypes.get_errno()
        raise OSError(err, os.strerror(err))

base_env = {
    "PATH": path_env,
    "GIZLET_APP_ID": "io.gizlet.unpriv_port",
    "GIZLET_RUNTIME_1": rt1,
    "GIZLET_RUNTIMES_JSON": rt_json,
    "GIZLET_BROKER": broker_sock,
}

# 4a: With GIZLET_RUNNER_ROOT set (>4 MiB files, >32 MiB lowerdir, C+bash CoW ops)
env1 = dict(base_env, GIZLET_RUNNER_ROOT=rootfs)
res = subprocess.run(
    [pm_bin, "run", f"--dir={port_dir}", "--entry=unpriv_entry.sh", f"--save={save1}"],
    env=env1,
    preexec_fn=drop_privs,
)
assert res.returncode == 0, f"unpriv GIZLET_RUNNER_ROOT run failed: {res.returncode}"

# 4b: Self-mounted runner root without GIZLET_RUNNER_ROOT (invoked from unpacked rootfs/usr/bin/pm)
pm_in_rootfs = os.path.join(rootfs, "usr/bin/pm")
res2 = subprocess.run(
    [pm_in_rootfs, "run", f"--dir={port_dir}", "--entry=unpriv_entry.sh", f"--save={save2}"],
    env=base_env,
    preexec_fn=drop_privs,
)
assert res2.returncode == 0, f"unpriv mounted-root run failed: {res2.returncode}"

# 4c: ENOSPC on copy-up preserves 6 MiB lower asset completely intact and leaves zero temp files
res3 = subprocess.run(
    [pm_bin, "run", f"--dir={port_dir}", "--entry=enospc_entry.sh", f"--save={tiny_save}"],
    env=env1,
    preexec_fn=drop_privs,
)
assert res3.returncode == 0, f"unpriv ENOSPC atomicity check failed: {res3.returncode}"

# 4d: Detached setsid() helper under forced rbind /proc fallback (own_proc=false) receives SIGTERM and flushes
env4 = dict(env1, PM_TEST_FORCE_RBIND_PROC="1")
res4 = subprocess.run(
    [pm_bin, "run", f"--dir={port_dir}", "--entry=detached_entry.sh", f"--save={detached_save}"],
    env=env4,
    preexec_fn=drop_privs,
)
assert res4.returncode == 0, f"unpriv detached setsid run failed: {res4.returncode}"

srv.close()
PY

[ "$(cat "$unpriv_port/ro_file.txt")" = "unpriv-ro" ] || fail "unpriv OverlayFS mutated lowerdir!"
[ ! -e "$unpriv_port/created.txt" ] || fail "unpriv OverlayFS leaked created file!"
[ "$(cat "$unpriv_save/upper/ro_file.txt")" = "unpriv-overlay-write" ] || fail "unpriv upper missing modified file"
[ "$(cat "$unpriv_save/upper/created.txt")" = "unpriv-created" ] || fail "unpriv upper missing created file"
[ "$(stat -c %s "$unpriv_save/upper/sub/deep/big_rw.bin")" -eq $((6 * 1024 * 1024)) ] || fail "unpriv upper missing 6 MiB copied-up file"
[ "$(cat "$unpriv_save/marker.txt")" = "unpriv-save" ] || fail "unpriv save marker missing"
[ "$(cat "$unpriv_save2/upper/ro_file.txt")" = "unpriv-overlay-write" ] || fail "unpriv mounted-root upper missing modified file"
[ ! -e "$tiny_save/upper/sub/deep/enospc_6m.bin" ] || fail "ENOSPC shadowed original lower asset in upperdir!"
[ "$(cat "$unpriv_detached_save/detached_flushed")" = "detached-flushed-ok" ] || fail "detached setsid() helper did not flush on SIGTERM under rbind /proc!"
if pgrep -f "PM_DETACHED_SMOKE_MARKER" >/dev/null 2>&1; then
    fail "detached setsid() helper survived after pm exited"
fi

unpriv_save3=$work/unpriv_save3
mkdir -p "$unpriv_save3"
chown 20000:20000 "$unpriv_save3"
chmod 0700 "$unpriv_save3"

python3 - "$mock_bin:$PATH" "$rt1" "$rootfs" "$pkg/bin/pm" "$port" "$unpriv_save3" <<'PY'
import ctypes, os, signal, subprocess, sys, time

path_env, rt1, rootfs, pm_bin, port_dir, save3 = sys.argv[1:]
libc = ctypes.CDLL("libc.so.6", use_errno=True)
PR_SET_NO_NEW_PRIVS = 38

def drop_privs():
    os.setgid(20000)
    os.setuid(20000)
    os.umask(0o007)
    if libc.prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) != 0:
        err = ctypes.get_errno()
        raise OSError(err, os.strerror(err))

proc = subprocess.Popen(
    [pm_bin, "run", f"--dir={port_dir}", "--entry=hang.sh", f"--save={save3}"],
    env={
        "PATH": path_env,
        "GIZLET_APP_ID": "io.gizlet.unpriv_hang",
        "GIZLET_RUNTIME_1": rt1,
        "GIZLET_RUNNER_ROOT": rootfs,
    },
    preexec_fn=drop_privs,
)
ready = os.path.join(save3, "ready")
for _ in range(100):
    if os.path.exists(ready):
        break
    assert proc.poll() is None, f"unpriv hang exited early: {proc.returncode}"
    time.sleep(0.1)
assert os.path.exists(ready), "timed out waiting for unpriv hang ready"
proc.send_signal(signal.SIGTERM)
rc = proc.wait(timeout=10)
assert rc == 143, f"expected unpriv SIGTERM exit 143, got {rc}"
PY

if pgrep -f "hang.sh" >/dev/null 2>&1; then
    fail "unpriv hang.sh survived after pm exited"
fi

step "Smoke test GIZLET_UINPUT_SOCK forwarding + gptokeyb2 under UID 20001 + NoNewPrivs=1"
"$project/scripts/uinput-sock-test.sh" "$pkg/bin/pm" "$pkg/runtime.sqfs" "$rt1"

echo "smoke-test.sh: all checks passed"
