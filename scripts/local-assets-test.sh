#!/bin/sh
# End-to-end verification of Schema 5 GIZLET_LOCAL_ASSETS_JSON support in `pm`:
#   1. kind="dir", mount="" (root lowerdir: lower_rw > cfg.dir > local_dir, special chars,
#      file-vs-dir shadowing guard, noexec local source, zero mutation of local_dir)
#   2. kind="dir", mount!="" (nested OverlayFS with cfg.dir/<mount> precedence and persistent
#      <save>/local-assets/<name>/{upper,work}) + kind="file" RO bind mount (EROFS on write)
#   3. Symlink-traversal resistance in <save>/upper and invalid JSON / missing path rejection
#   4. Entrypoint provided inside a local asset slot
#   5. Overlay-incompatible filesystem EINVAL fallback CoW (stack-depth overlay + real vfat
#      when mkfs.vfat is available): appending/truncating/chmodding existing config files
#      copies up into upperdir while keeping /run/pm/local-assets/* strictly EROFS.
set -eu

[ $# -eq 3 ] || { echo "usage: $0 PM_BIN RUNTIME_SQFS RT1_TAR_OR_DIR" >&2; exit 2; }

pm_in=$1
sqfs=$2
rt1_in=$3

work=$(mktemp -d "${TEST_TMPDIR:-/tmp}/pm-local-assets-test.XXXXXX")
mounted_noexec=""
mounted_ovl2=""
mounted_ovl1=""
mounted_vfat=""
cleanup() {
    if [ -n "$mounted_vfat" ]; then
        umount "$mounted_vfat" 2>/dev/null || true
    fi
    if [ -n "$mounted_ovl2" ]; then
        umount "$mounted_ovl2" 2>/dev/null || true
    fi
    if [ -n "$mounted_ovl1" ]; then
        umount "$mounted_ovl1" 2>/dev/null || true
    fi
    if [ -n "$mounted_noexec" ]; then
        umount "$mounted_noexec" 2>/dev/null || true
    fi
    rm -rf --one-file-system "$work"
}
trap cleanup EXIT

fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }

pm_bin=$work/pm
cp "$pm_in" "$pm_bin"
chmod 0755 "$pm_bin"

rootfs=$work/rootfs
unsquashfs -q -no-xattrs -d "$rootfs" "$sqfs"

rt1=$work/rt1
if [ -d "$rt1_in" ]; then
    cp -a "$rt1_in" "$rt1"
else
    rt1_raw=$work/rt1_raw
    mkdir -p "$rt1_raw" "$rt1/lib" "$rt1/share/fonts"
    tar -xf "$rt1_in" -C "$rt1_raw"
    for d in "$rt1_raw/usr/lib/aarch64-linux-gnu" "$rt1_raw/lib/aarch64-linux-gnu"; do
        [ -d "$d" ] && cp -a "$d/." "$rt1/lib/"
    done
    if [ -d "$rt1_raw/usr/lib/aarch64-linux-gnu/pulseaudio" ]; then
        cp -a "$rt1_raw/usr/lib/aarch64-linux-gnu/pulseaudio/"*.so* "$rt1/lib/" 2>/dev/null || true
    fi
    if [ ! -e "$rt1/lib/ld-linux-aarch64.so.1" ]; then
        for cand in "$rt1_raw/lib/ld-linux-aarch64.so.1" "$rt1_raw/usr/lib/ld-linux-aarch64.so.1"; do
            [ -e "$cand" ] && cp -a "$cand" "$rt1/lib/ld-linux-aarch64.so.1" && break
        done
    fi
fi
[ -f "$rt1/lib/ld-linux-aarch64.so.1" ] || fail "Runtime 1 lacks ld-linux-aarch64.so.1"

chmod -R a+rX "$rootfs" "$rt1"
chmod 0755 "$work"

# Prepare a noexec mountpoint when running as root in the initial userns, simulating /media/tf2.
local_base=$work/tf2
mkdir -p "$local_base"
if [ "$(id -u)" -eq 0 ] && [ "$(tr -s ' \t\n' ' ' < /proc/self/uid_map | sed 's/^ //;s/ $//')" = "0 0 4294967295" ]; then
    if mount -t tmpfs -o mode=0755,nosuid,nodev,noexec,noatime tmpfs "$local_base" 2>/dev/null; then
        mounted_noexec=$local_base
    fi
fi

# ── Fixture 1: Shell port + root local dir (GTA:SA model) ──
port1=$work/port1
mkdir -p "$port1"
printf 'from-shell\n' > "$port1/override.txt"
printf 'shell-regular-file\n' > "$port1/conflict_entry"
cat > "$port1/shell_bin" <<'EOF'
#!/bin/sh
echo "shell-exec-ok"
EOF
chmod 0755 "$port1/shell_bin"

cat > "$port1/port.sh" <<'EOF'
#!/bin/bash
set -eu

[ "${GIZLET_ASSET_GAMEDATA_PATH:-}" = "$GAMEDIR" ] || {
    echo "unexpected GIZLET_ASSET_GAMEDATA_PATH=${GIZLET_ASSET_GAMEDATA_PATH:-}" >&2
    exit 1
}
[ "$(cat "$GAMEDIR/override.txt")" = "from-shell" ] || {
    echo "shell override failed: $(cat "$GAMEDIR/override.txt")" >&2
    exit 1
}
[ "$("$GAMEDIR/shell_bin")" = "shell-exec-ok" ] || {
    echo "shell binary failed to execute" >&2
    exit 1
}
[ -f "$GAMEDIR/conflict_entry" ] && [ ! -d "$GAMEDIR/conflict_entry" ] || {
    echo "local dir shadowed shell regular file conflict_entry" >&2
    exit 1
}
[ "$(cat "$GAMEDIR/conflict_entry")" = "shell-regular-file" ] || {
    echo "wrong conflict_entry content" >&2
    exit 1
}
[ "$(cat "$GAMEDIR/assets/Fonts/GTALICENSE-REGULAR.TTF")" = "font-payload" ] || {
    echo "missing local asset font" >&2
    exit 1
}
[ "$(stat -c %s "$GAMEDIR/big_asset.bin")" -eq $((5 * 1024 * 1024)) ] || {
    echo "unexpected big_asset.bin size" >&2
    exit 1
}
[ "$(cat "$GAMEDIR/中文资源.dat")" = "utf8-asset" ] || {
    echo "missing utf8 local asset" >&2
    exit 1
}

# Writes inside subdirectories originating solely from local_dir must land in upperdir.
printf 'new-save-inside-local-subdir\n' > "$GAMEDIR/assets/sub/new_save.txt"
printf 'patched-cfg\n' >> "$GAMEDIR/assets/sub/config.cfg"
grep -q "orig-cfg" "$GAMEDIR/assets/sub/config.cfg"
grep -q "patched-cfg" "$GAMEDIR/assets/sub/config.cfg"
EOF
chmod 0755 "$port1/port.sh"
chmod -R a+rX,a-w "$port1"

# Use colons, commas, spaces, and UTF-8 in the local_dir path to verify OverlayFS option escaping.
local_root="$local_base/GTA: San Andreas, 中文"
mkdir -p "$local_root/assets/Fonts" "$local_root/assets/sub" "$local_root/conflict_entry"
printf 'from-tf2-stale\n' > "$local_root/override.txt"
printf 'font-payload\n' > "$local_root/assets/Fonts/GTALICENSE-REGULAR.TTF"
printf 'orig-cfg\n' > "$local_root/assets/sub/config.cfg"
printf 'should-be-shadowed\n' > "$local_root/conflict_entry/inside.txt"
printf 'utf8-asset\n' > "$local_root/中文资源.dat"
dd if=/dev/zero of="$local_root/big_asset.bin" bs=1048576 count=5 2>/dev/null
cat > "$local_root/local_entry.sh" <<'EOF'
#!/bin/bash
set -eu
printf 'entry-from-local-dir-ok\n' > "$GIZLET_SAVE_DIR/local_entry_ran"
EOF
chmod 0755 "$local_root/local_entry.sh"
chmod -R a+rX,a-w "$local_root"

# ── Fixture 2: Nested dir OverlayFS + RO file bind mount ──
port2=$work/port2
mkdir -p "$port2/patches/zh"
printf 'shell-patch-wins\n' > "$port2/patches/zh/shell_wins.txt"
cat > "$port2/nested.sh" <<'EOF'
#!/bin/bash
set -eu

[ "${GIZLET_ASSET_ZH_PATCH_PATH:-}" = "$GAMEDIR/patches/zh" ] || {
    echo "bad GIZLET_ASSET_ZH_PATCH_PATH=${GIZLET_ASSET_ZH_PATCH_PATH:-}" >&2
    exit 1
}
[ "${GIZLET_ASSET_ROM_PATH:-}" = "$GAMEDIR/rom/castlevania.gba" ] || {
    echo "bad GIZLET_ASSET_ROM_PATH=${GIZLET_ASSET_ROM_PATH:-}" >&2
    exit 1
}
[ "$(cat "$GAMEDIR/patches/zh/shell_wins.txt")" = "shell-patch-wins" ] || {
    echo "cfg.dir/<mount> did not win over local_dir" >&2
    exit 1
}
[ "$(stat -c %s "$GAMEDIR/patches/zh/big_mod.bin")" -eq $((5 * 1024 * 1024)) ] || {
    echo "missing 5 MiB nested asset" >&2
    exit 1
}
[ "$(cat "$GAMEDIR/rom/castlevania.gba")" = "GBA-ROM-BYTES" ] || {
    echo "missing bind-mounted file asset" >&2
    exit 1
}

# Writing to RO bind-mounted file MUST fail with EROFS (never copy-up or EBUSY).
write_err=$( (printf 'corrupt' >> "$GAMEDIR/rom/castlevania.gba") 2>&1 ) && {
    echo "RO bind-mounted file was unexpectedly writable!" >&2
    exit 1
}
case "$write_err" in
    *"Read-only file system"*) ;;
    *)
        echo "expected EROFS writing RO bind-mounted file, got: $write_err" >&2
        exit 1
        ;;
esac
if find "$GAMEDIR/rom" -name '.pm-cow.*' | grep -q .; then
    echo "stale .pm-cow temp file left beside RO bind-mounted file" >&2
    exit 1
fi

if [ "${1:-}" = "--verify-persist" ]; then
    [ "$(cat "$GAMEDIR/patches/zh/ui/created.txt")" = "nested-created" ] || {
        echo "nested overlay write did not persist" >&2
        exit 1
    }
    grep -q "zh-menu-patched" "$GAMEDIR/patches/zh/ui/menu.txt" || {
        echo "nested overlay CoW update did not persist" >&2
        exit 1
    }
else
    [ "$(cat "$GAMEDIR/patches/zh/ui/menu.txt")" = "zh-menu-orig" ] || {
        echo "unexpected initial nested menu.txt" >&2
        exit 1
    }
    printf 'nested-created\n' > "$GAMEDIR/patches/zh/ui/created.txt"
    printf 'zh-menu-patched\n' >> "$GAMEDIR/patches/zh/ui/menu.txt"
fi
EOF
chmod 0755 "$port2/nested.sh"
chmod -R a+rX,a-w "$port2"

local_nested="$local_base/mods/zh:pack,v1"
mkdir -p "$local_nested/ui"
printf 'local-loses\n' > "$local_nested/shell_wins.txt"
printf 'zh-menu-orig\n' > "$local_nested/ui/menu.txt"
dd if=/dev/zero of="$local_nested/big_mod.bin" bs=1048576 count=5 2>/dev/null
chmod -R a+rX,a-w "$local_nested"

local_file="$local_base/roms/恶魔城, v1.gba"
mkdir -p "$(dirname "$local_file")"
printf 'GBA-ROM-BYTES\n' > "$local_file"
chmod 0444 "$local_file"

# ── Fixture 3: Port without entry (entry lives in local_root) ──
port3=$work/port3
mkdir -p "$port3"
chmod 0555 "$port3"

python3 - "$pm_bin" "$rootfs" "$rt1" "$work" "$port1" "$port2" "$port3" "$local_root" "$local_nested" "$local_file" <<'PY'
import ctypes, json, os, pathlib, subprocess, sys

(
    pm_bin,
    rootfs,
    rt1,
    work,
    port1,
    port2,
    port3,
    local_root,
    local_nested,
    local_file,
) = sys.argv[1:]

uid_map = pathlib.Path("/proc/self/uid_map").read_text(encoding="utf-8").split()
in_initial_userns = os.geteuid() == 0 and uid_map == ["0", "0", "4294967295"]
modes = [("unpriv", 20001), ("root", None)] if in_initial_userns else [("userns", None)]

libc = ctypes.CDLL("libc.so.6", use_errno=True)
PR_SET_NO_NEW_PRIVS = 38

def make_preexec(drop_uid):
    def _fn():
        if drop_uid is not None:
            os.setgid(drop_uid)
            os.setuid(drop_uid)
            os.umask(0o007)
            if libc.prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) != 0:
                err = ctypes.get_errno()
                raise OSError(err, os.strerror(err))
    return _fn

def mk_save(name, drop_uid):
    p = os.path.join(work, name)
    os.makedirs(p, exist_ok=True)
    if drop_uid is not None:
        os.chown(p, drop_uid, drop_uid)
        os.chmod(p, 0o700)
    return p

for label, drop_uid in modes:
    preexec = make_preexec(drop_uid)

    # 1. Root local dir (mount == "")
    save1 = mk_save(f"save1_{label}", drop_uid)
    env1 = {
        "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
        "GIZLET_APP_ID": "io.gizlet.pm-gta-sa",
        "GIZLET_RUNTIME_1": rt1,
        "GIZLET_RUNNER_ROOT": rootfs,
        "GIZLET_LOCAL_ASSETS_JSON": json.dumps([
            {
                "name": "gamedata",
                "kind": "dir",
                "mount": "",
                "path": local_root,
                "mode": "manual",
            }
        ]),
    }
    r1 = subprocess.run(
        [pm_bin, "run", f"--dir={port1}", "--entry=port.sh", f"--save={save1}"],
        env=env1,
        preexec_fn=preexec,
    )
    assert r1.returncode == 0, f"[{label}] root local dir test failed: {r1.returncode}"
    assert pathlib.Path(local_root, "assets/sub/config.cfg").read_text() == "orig-cfg\n"
    assert not pathlib.Path(local_root, "assets/sub/new_save.txt").exists()
    assert pathlib.Path(save1, "upper/assets/sub/new_save.txt").read_text() == "new-save-inside-local-subdir\n"
    assert "patched-cfg" in pathlib.Path(save1, "upper/assets/sub/config.cfg").read_text()

    # 2. Nested OverlayFS dir + RO file bind mount + persistence across runs
    save2 = mk_save(f"save2_{label}", drop_uid)
    env2 = {
        "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
        "GIZLET_APP_ID": "io.gizlet.nested-test",
        "GIZLET_RUNTIME_1": rt1,
        "GIZLET_RUNNER_ROOT": rootfs,
        "GIZLET_LOCAL_ASSETS_JSON": json.dumps([
            {
                "name": "zh-patch",
                "kind": "dir",
                "mount": "patches/zh",
                "path": local_nested,
                "mode": "auto",
            },
            {
                "name": "rom",
                "kind": "file",
                "mount": "rom/castlevania.gba",
                "path": local_file,
                "mode": "manual",
            },
        ]),
    }
    r2a = subprocess.run(
        [pm_bin, "run", f"--dir={port2}", "--entry=nested.sh", f"--save={save2}"],
        env=env2,
        preexec_fn=preexec,
    )
    assert r2a.returncode == 0, f"[{label}] nested+file run 1 failed: {r2a.returncode}"
    assert pathlib.Path(local_nested, "ui/menu.txt").read_text() == "zh-menu-orig\n"
    assert not pathlib.Path(local_nested, "ui/created.txt").exists()
    assert pathlib.Path(local_file).read_text() == "GBA-ROM-BYTES\n"
    assert (
        pathlib.Path(save2, "local-assets/zh-patch/upper/ui/created.txt").read_text()
        == "nested-created\n"
    )

    r2b = subprocess.run(
        [pm_bin, "run", f"--dir={port2}", "--entry=nested.sh", f"--save={save2}", "--", "--verify-persist"],
        env=env2,
        preexec_fn=preexec,
    )
    assert r2b.returncode == 0, f"[{label}] nested+file run 2 (persist) failed: {r2b.returncode}"

    # 3. Entrypoint inside local asset dir
    save3 = mk_save(f"save3_{label}", drop_uid)
    r3 = subprocess.run(
        [pm_bin, "run", f"--dir={port3}", "--entry=local_entry.sh", f"--save={save3}"],
        env=env1,
        preexec_fn=preexec,
    )
    assert r3.returncode == 0, f"[{label}] local-dir entry failed: {r3.returncode}"
    assert pathlib.Path(save3, "local_entry_ran").read_text() == "entry-from-local-dir-ok\n"

    # 4. Symlink traversal resistance: poisoned <save>/upper/patches -> escape_dir must be rejected.
    escape_dir = os.path.join(work, f"escape_{label}")
    os.makedirs(escape_dir, exist_ok=True)
    save4 = mk_save(f"save4_{label}", drop_uid)
    upper4 = os.path.join(save4, "upper")
    os.makedirs(upper4, exist_ok=True)
    os.symlink(escape_dir, os.path.join(upper4, "patches"))
    if drop_uid is not None:
        os.chown(upper4, drop_uid, drop_uid)
        os.lchown(os.path.join(upper4, "patches"), drop_uid, drop_uid)
    r4 = subprocess.run(
        [pm_bin, "run", f"--dir={port2}", "--entry=nested.sh", f"--save={save4}"],
        env=env2,
        preexec_fn=preexec,
        capture_output=True,
        text=True,
    )
    assert r4.returncode != 0, f"[{label}] poisoned symlink in save/upper unexpectedly succeeded!"
    assert not pathlib.Path(escape_dir, "zh").exists()

    # 5. Invalid JSON / wrong kind / missing path are rejected cleanly.
    save5 = mk_save(f"save5_{label}", drop_uid)
    for bad_json in [
        json.dumps([{"name": "rom", "kind": "file", "mount": "", "path": local_file}]),
        json.dumps([{"name": "bad", "kind": "dir", "mount": "x", "path": local_file}]),
        json.dumps([{"name": "missing", "kind": "dir", "mount": "", "path": "/nonexistent/pm/local/asset"}]),
        json.dumps([
            {"name": "a", "kind": "dir", "mount": "", "path": local_root},
            {"name": "b", "kind": "dir", "mount": "patches/zh", "path": local_nested},
        ]),
        json.dumps([
            {"name": "zh-patch", "kind": "dir", "mount": "patches/a", "path": local_nested},
            {"name": "zh_patch", "kind": "dir", "mount": "patches/b", "path": local_nested},
        ]),
    ]:
        bad_env = dict(env1, GIZLET_LOCAL_ASSETS_JSON=bad_json)
        rb = subprocess.run(
            [pm_bin, "run", f"--dir={port1}", "--entry=port.sh", f"--save={save5}"],
            env=bad_env,
            preexec_fn=preexec,
            capture_output=True,
            text=True,
        )
        assert rb.returncode != 0, f"[{label}] bad local assets unexpectedly succeeded: {bad_json}"

print(f"local-assets-test.sh: passed all modes ({', '.join(m[0] for m in modes)})")
PY

# Shared runner verifying CoW semantics when pm uses the synthetic symlink fallback
# (/run/pm/local-assets/<name>) for an overlay-incompatible local directory.
run_fallback_cow_suite() {
    suite_name=$1
    local_dir=$2
    backing_check_dir=$3

    fb_port=$work/${suite_name}_port
    mkdir -p "$fb_port"
    printf 'shell-wins-over-fallback\n' > "$fb_port/override.txt"
    ln -s "assets/sub/alias_target.cfg" "$fb_port/user_cfg_link"
    cat > "$fb_port/run.sh" <<'EOF'
#!/bin/bash
set -eu

[ "$(cat "$GAMEDIR/override.txt")" = "shell-wins-over-fallback" ]
[ "$(cat "$GAMEDIR/assets/Fonts/GTALICENSE-REGULAR.TTF")" = "fallback-font-ok" ]
deep_rel="deep"
i=1
while [ "$i" -le 36 ]; do
    deep_rel="$deep_rel/d$i"
    i=$((i + 1))
done
[ "$(cat "$GAMEDIR/$deep_rel/nested.txt")" = "deep-fallback-ok" ] || {
    echo "missing >32-level deep file in fallback view" >&2
    exit 1
}
[ -f "/run/pm/local-assets/gamedata/assets/sub/config.cfg" ] || {
    echo "expected EINVAL fallback mount at /run/pm/local-assets/gamedata" >&2
    exit 1
}

# Direct writes to the read-only backing mount must fail (and mountinfo must show ro).
awk '$5 == "/run/pm/local-assets/gamedata" && ("," $6 "," ~ /,ro,/) { found=1 } END { exit !found }' /proc/self/mountinfo || {
    echo "/run/pm/local-assets/gamedata is not mounted read-only in mountinfo" >&2
    exit 1
}
ro_err=$( (printf 'corrupt' >> "/run/pm/local-assets/gamedata/assets/sub/config.cfg") 2>&1 ) && {
    echo "RO backing mount /run/pm/local-assets/gamedata was unexpectedly writable!" >&2
    exit 1
}
if grep -Eq '^[[:space:]]*0[[:space:]]+0[[:space:]]+4294967295$' /proc/self/uid_map; then
    case "$ro_err" in
        *"Read-only file system"*) ;;
        *)
            echo "expected EROFS on /run/pm/local-assets/gamedata in root mode, got: $ro_err" >&2
            exit 1
            ;;
    esac
else
    case "$ro_err" in
        *"Read-only file system"*|*"Permission denied"*) ;;
        *)
            echo "expected EROFS or EACCES on /run/pm/local-assets/gamedata in unpriv mode, got: $ro_err" >&2
            exit 1
            ;;
    esac
fi

if [ "${1:-}" = "--verify-persist" ]; then
    [ ! -L "$GAMEDIR/assets/sub/config.cfg" ] && [ -f "$GAMEDIR/assets/sub/config.cfg" ] || {
        echo "copied-up fallback config did not persist as regular file" >&2
        exit 1
    }
    grep -q "orig-fallback-cfg" "$GAMEDIR/assets/sub/config.cfg"
    grep -q "appended-via-cow" "$GAMEDIR/assets/sub/config.cfg"
    [ "$(cat "$GAMEDIR/assets/sub/meta.cfg")" = "META-PRE" ]
    [ "$(stat -c %a "$GAMEDIR/assets/sub/meta.cfg")" = "640" ]
    [ -L "$GAMEDIR/user_cfg_link" ] || { echo "user_cfg_link lost symlink type" >&2; exit 1; }
    grep -q "via-user-link" "$GAMEDIR/assets/sub/alias_target.cfg"
    [ "$(cat "$GAMEDIR/assets/Fonts/new_on_upper.txt")" = "written-to-upper" ]
    exit 0
fi

# Before write, fallback file is exposed as a synthetic symlink to /run/pm/local-assets/.
[ -L "$GAMEDIR/assets/sub/config.cfg" ] || {
    echo "expected synthetic symlink before first CoW write" >&2
    exit 1
}

# Appending to an existing fallback config must copy-up into upperdir cleanly.
printf 'appended-via-cow\n' >> "$GAMEDIR/assets/sub/config.cfg"
[ ! -L "$GAMEDIR/assets/sub/config.cfg" ] && [ -f "$GAMEDIR/assets/sub/config.cfg" ] || {
    echo "CoW write did not replace synthetic symlink with regular file" >&2
    exit 1
}
grep -q "orig-fallback-cfg" "$GAMEDIR/assets/sub/config.cfg"
grep -q "appended-via-cow" "$GAMEDIR/assets/sub/config.cfg"

# Metadata and truncation operations on fallback files must also copy-up cleanly.
truncate -s 8 "$GAMEDIR/assets/sub/meta.cfg"
chmod 0640 "$GAMEDIR/assets/sub/meta.cfg"
[ ! -L "$GAMEDIR/assets/sub/meta.cfg" ] && [ -f "$GAMEDIR/assets/sub/meta.cfg" ]
[ "$(cat "$GAMEDIR/assets/sub/meta.cfg")" = "META-PRE" ]
[ "$(stat -c %a "$GAMEDIR/assets/sub/meta.cfg")" = "640" ]

# Writing through a port symlink to a fallback file must copy-up target and preserve the port symlink.
printf 'via-user-link\n' >> "$GAMEDIR/user_cfg_link"
[ -L "$GAMEDIR/user_cfg_link" ] || { echo "user_cfg_link was clobbered!" >&2; exit 1; }
[ ! -L "$GAMEDIR/assets/sub/alias_target.cfg" ] && [ -f "$GAMEDIR/assets/sub/alias_target.cfg" ]
grep -q "alias-orig" "$GAMEDIR/assets/sub/alias_target.cfg"
grep -q "via-user-link" "$GAMEDIR/assets/sub/alias_target.cfg"

# Creating a new file in a fallback subdirectory persists to upperdir.
printf 'written-to-upper\n' > "$GAMEDIR/assets/Fonts/new_on_upper.txt"
EOF
    chmod 0755 "$fb_port/run.sh"
    chmod -R a+rX,a-w "$fb_port"

    python3 - "$suite_name" "$pm_bin" "$rootfs" "$rt1" "$work" "$fb_port" "$local_dir" "$backing_check_dir" <<'PY'
import ctypes, json, os, pathlib, subprocess, sys

suite_name, pm_bin, rootfs, rt1, work, fb_port, local_dir, backing_dir = sys.argv[1:]
uid_map = pathlib.Path("/proc/self/uid_map").read_text(encoding="utf-8").split()
in_initial_userns = os.geteuid() == 0 and uid_map == ["0", "0", "4294967295"]
modes = [("unpriv", 20001), ("root", None)] if in_initial_userns else [("userns", None)]

libc = ctypes.CDLL("libc.so.6", use_errno=True)
PR_SET_NO_NEW_PRIVS = 38

def make_preexec(drop_uid):
    def _fn():
        if drop_uid is not None:
            os.setgid(drop_uid)
            os.setuid(drop_uid)
            os.umask(0o007)
            if libc.prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) != 0:
                err = ctypes.get_errno()
                raise OSError(err, os.strerror(err))
    return _fn

for label, drop_uid in modes:
    save = os.path.join(work, f"{suite_name}_save_{label}")
    os.makedirs(save, exist_ok=True)
    if drop_uid is not None:
        os.chown(save, drop_uid, drop_uid)
        os.chmod(save, 0o700)
    env = {
        "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
        "GIZLET_APP_ID": f"io.gizlet.{suite_name}",
        "GIZLET_RUNTIME_1": rt1,
        "GIZLET_RUNNER_ROOT": rootfs,
        "GIZLET_LOCAL_ASSETS_JSON": json.dumps([
            {
                "name": "gamedata",
                "kind": "dir",
                "mount": "",
                "path": local_dir,
                "mode": "auto",
            }
        ]),
    }
    preexec = make_preexec(drop_uid)
    r1 = subprocess.run(
        [pm_bin, "run", f"--dir={fb_port}", "--entry=run.sh", f"--save={save}"],
        env=env,
        preexec_fn=preexec,
    )
    assert r1.returncode == 0, f"[{suite_name}/{label}] fallback CoW run 1 failed: {r1.returncode}"

    # Verify host backing files are 100% untouched.
    assert pathlib.Path(backing_dir, "assets/sub/config.cfg").read_text() == "orig-fallback-cfg\n"
    assert pathlib.Path(backing_dir, "assets/sub/meta.cfg").read_text() == "META-PREFIX-EXTRA\n"
    assert pathlib.Path(backing_dir, "assets/sub/alias_target.cfg").read_text() == "alias-orig\n"
    assert not pathlib.Path(backing_dir, "assets/Fonts/new_on_upper.txt").exists()

    # Verify upperdir persisted the copied-up files.
    upper_cfg = pathlib.Path(save, "upper/assets/sub/config.cfg")
    assert upper_cfg.is_file() and not upper_cfg.is_symlink()
    assert "orig-fallback-cfg" in upper_cfg.read_text()
    assert "appended-via-cow" in upper_cfg.read_text()
    assert pathlib.Path(save, "upper/assets/Fonts/new_on_upper.txt").read_text() == "written-to-upper\n"

    # Run 2 verifies persistence across container launches.
    r2 = subprocess.run(
        [pm_bin, "run", f"--dir={fb_port}", "--entry=run.sh", f"--save={save}", "--", "--verify-persist"],
        env=env,
        preexec_fn=preexec,
    )
    assert r2.returncode == 0, f"[{suite_name}/{label}] fallback CoW run 2 (persist) failed: {r2.returncode}"

print(f"local-assets-test.sh: {suite_name} fallback CoW test passed ({', '.join(m[0] for m in modes)})")
PY
}

# 5. Deterministic EINVAL fallback CoW test using a depth-2 read-only overlay mount
#    (Linux rejects stacking a 3rd overlay with EINVAL, exercising the exact vfat/exfat fallback path).
if [ "$(id -u)" -eq 0 ] && [ "$(tr -s ' \t\n' ' ' < /proc/self/uid_map | sed 's/^ //;s/ $//')" = "0 0 4294967295" ]; then
    ovl_src=$work/ovl_src
    ovl_empty1=$work/ovl_empty1
    ovl_empty2=$work/ovl_empty2
    ovl_m1=$work/ovl_m1
    ovl_m2=$work/ovl_m2
    mkdir -p "$ovl_src/assets/Fonts" "$ovl_src/assets/sub" "$ovl_empty1" "$ovl_empty2" "$ovl_m1" "$ovl_m2"
    deep_dir=$ovl_src/deep
    i=1
    while [ "$i" -le 36 ]; do
        deep_dir=$deep_dir/d$i
        i=$((i + 1))
    done
    mkdir -p "$deep_dir"
    printf 'deep-fallback-ok\n' > "$deep_dir/nested.txt"
    printf 'ovl-stale\n' > "$ovl_src/override.txt"
    printf 'fallback-font-ok\n' > "$ovl_src/assets/Fonts/GTALICENSE-REGULAR.TTF"
    printf 'orig-fallback-cfg\n' > "$ovl_src/assets/sub/config.cfg"
    printf 'META-PREFIX-EXTRA\n' > "$ovl_src/assets/sub/meta.cfg"
    printf 'alias-orig\n' > "$ovl_src/assets/sub/alias_target.cfg"
    chmod -R a+rX,a-w "$ovl_src"
    if mount -t overlay overlay -o "lowerdir=$ovl_src:$ovl_empty1" "$ovl_m1" 2>/dev/null; then
        mounted_ovl1=$ovl_m1
        if mount -t overlay overlay -o "lowerdir=$ovl_m1:$ovl_empty2" "$ovl_m2" 2>/dev/null; then
            mounted_ovl2=$ovl_m2
            run_fallback_cow_suite "stackdepth" "$ovl_m2" "$ovl_src"
        fi
    fi
fi

# 6. Real vfat loop-mount test when running as root with mkfs.vfat + loop support.
#    16 MiB with 512B sectors and 4 sectors/cluster (~8150 clusters) satisfies dosfstools FAT16 limits.
if [ "$(id -u)" -eq 0 ] && command -v mkfs.vfat >/dev/null 2>&1; then
    vfat_img=$work/tf2.vfat
    vfat_mnt=$work/tf2_vfat
    mkdir -p "$vfat_mnt"
    truncate -s 16M "$vfat_img"
    mkfs.vfat -F 16 -S 512 -s 4 "$vfat_img" >/dev/null
    if mount -t vfat -o loop,nosuid,nodev,noexec,noatime,fmask=0022,dmask=0022,utf8 "$vfat_img" "$vfat_mnt" 2>/dev/null; then
        mounted_vfat=$vfat_mnt
        mkdir -p "$vfat_mnt/ports/gtasa/assets/Fonts" "$vfat_mnt/ports/gtasa/assets/sub"
        deep_dir=$vfat_mnt/ports/gtasa/deep
        i=1
        while [ "$i" -le 36 ]; do
            deep_dir=$deep_dir/d$i
            i=$((i + 1))
        done
        mkdir -p "$deep_dir"
        printf 'deep-fallback-ok\n' > "$deep_dir/nested.txt"
        printf 'vfat-stale\n' > "$vfat_mnt/ports/gtasa/override.txt"
        printf 'fallback-font-ok\n' > "$vfat_mnt/ports/gtasa/assets/Fonts/GTALICENSE-REGULAR.TTF"
        printf 'orig-fallback-cfg\n' > "$vfat_mnt/ports/gtasa/assets/sub/config.cfg"
        printf 'META-PREFIX-EXTRA\n' > "$vfat_mnt/ports/gtasa/assets/sub/meta.cfg"
        printf 'alias-orig\n' > "$vfat_mnt/ports/gtasa/assets/sub/alias_target.cfg"
        run_fallback_cow_suite "vfat" "$vfat_mnt/ports/gtasa" "$vfat_mnt/ports/gtasa"
    fi
fi
