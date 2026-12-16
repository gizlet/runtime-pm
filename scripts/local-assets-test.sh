#!/bin/sh
# End-to-end verification of Schema 5 GIZLET_LOCAL_ASSETS_JSON support in `pm`:
#   1. kind="dir", mount="" (root lowerdir: lower_rw > cfg.dir > local_dir, special chars,
#      file-vs-dir shadowing guard, noexec local source, zero mutation of local_dir)
#   2. kind="dir", mount!="" (nested OverlayFS with cfg.dir/<mount> precedence and persistent
#      <save>/local-assets/<name>/{upper,work}) + kind="file" RO bind mount (EROFS on write)
#   3. Symlink-traversal resistance in <save>/upper and invalid JSON / missing path rejection
#   4. Entrypoint provided inside a local asset slot
#   5. Optional real vfat loop-mount test when running as root with mkfs.vfat available
set -eu

[ $# -eq 3 ] || { echo "usage: $0 PM_BIN RUNTIME_SQFS RT1_TAR_OR_DIR" >&2; exit 2; }

pm_in=$1
sqfs=$2
rt1_in=$3

work=$(mktemp -d "${TEST_TMPDIR:-/tmp}/pm-local-assets-test.XXXXXX")
mounted_noexec=""
mounted_vfat=""
cleanup() {
    if [ -n "$mounted_vfat" ]; then
        umount "$mounted_vfat" 2>/dev/null || true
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

# Optional real vfat loop-mount test when running as root with mkfs.vfat + loop support.
if [ "$(id -u)" -eq 0 ] && command -v mkfs.vfat >/dev/null 2>&1; then
    vfat_img=$work/tf2.vfat
    vfat_mnt=$work/tf2_vfat
    mkdir -p "$vfat_mnt"
    truncate -s 4M "$vfat_img"
    mkfs.vfat -F 16 "$vfat_img" >/dev/null
    if mount -t vfat -o loop,nosuid,nodev,noexec,noatime,fmask=0022,dmask=0022,utf8 "$vfat_img" "$vfat_mnt" 2>/dev/null; then
        mounted_vfat=$vfat_mnt
        mkdir -p "$vfat_mnt/ports/gtasa/assets/Fonts"
        printf 'vfat-stale\n' > "$vfat_mnt/ports/gtasa/override.txt"
        printf 'vfat-font-ok\n' > "$vfat_mnt/ports/gtasa/assets/Fonts/GTALICENSE-REGULAR.TTF"

        vfat_port=$work/vfat_port
        mkdir -p "$vfat_port"
        printf 'shell-wins-over-vfat\n' > "$vfat_port/override.txt"
        cat > "$vfat_port/run.sh" <<'EOF'
#!/bin/bash
set -eu
[ "$(cat "$GAMEDIR/override.txt")" = "shell-wins-over-vfat" ]
[ "$(cat "$GAMEDIR/assets/Fonts/GTALICENSE-REGULAR.TTF")" = "vfat-font-ok" ]
printf 'written-to-upper\n' > "$GAMEDIR/assets/Fonts/new_on_upper.txt"
if printf 'corrupt' >> "$GAMEDIR/assets/Fonts/GTALICENSE-REGULAR.TTF" 2>/dev/null; then
    echo "vfat backing file was unexpectedly writable!" >&2
    exit 1
fi
EOF
        chmod 0755 "$vfat_port/run.sh"
        chmod -R a+rX,a-w "$vfat_port"

        vfat_save=$work/vfat_save
        mkdir -p "$vfat_save"
        GIZLET_APP_ID="io.gizlet.vfat-test" \
        GIZLET_RUNTIME_1="$rt1" \
        GIZLET_RUNNER_ROOT="$rootfs" \
        GIZLET_LOCAL_ASSETS_JSON="[{\"name\":\"gamedata\",\"kind\":\"dir\",\"mount\":\"\",\"path\":\"$vfat_mnt/ports/gtasa\",\"mode\":\"auto\"}]" \
            "$pm_bin" run --dir="$vfat_port" --entry=run.sh --save="$vfat_save"

        [ "$(cat "$vfat_mnt/ports/gtasa/assets/Fonts/GTALICENSE-REGULAR.TTF")" = "vfat-font-ok" ] || fail "vfat mutated!"
        [ ! -e "$vfat_mnt/ports/gtasa/assets/Fonts/new_on_upper.txt" ] || fail "vfat leaked upper write!"
        [ "$(cat "$vfat_save/upper/assets/Fonts/new_on_upper.txt")" = "written-to-upper" ] || fail "vfat upper write missing"
        echo "local-assets-test.sh: real vfat fallback test passed"
    fi
fi
