#!/bin/sh
# End-to-end verification of GIZLET_UINPUT_SOCK forwarding + gptokeyb2 broker protocol
# under unprivileged execution (UID 20001 + NoNewPrivs=1 when in initial userns, or
# NoNewPrivs=1 inside KRUN_BACKEND=namespace) while /dev/uinput is absent/inaccessible.
set -eu

[ $# -eq 3 ] || { echo "usage: $0 PM_BIN RUNTIME_SQFS RT1_TAR_OR_DIR" >&2; exit 2; }

pm_in=$1
sqfs=$2
rt1_in=$3

work=$(mktemp -d "${TEST_TMPDIR:-/tmp}/pm-uinput-test.XXXXXX")
cleanup() {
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

port=$work/port
mkdir -p "$port"

cat > "$port/test.gptk" <<'EOF'
back = esc
start = enter
a = space
b = z
up = up
down = down
left = left
right = right
EOF

cat > "$work/uinput_ev_probe.c" <<'EOF'
#define _GNU_SOURCE
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>

static void write_all(int fd, const char *s) {
    size_t len = strlen(s);
    size_t off = 0;
    while (off < len) {
        ssize_t n = send(fd, s + off, len - off, MSG_NOSIGNAL);
        if (n <= 0) {
            perror("send");
            exit(1);
        }
        off += (size_t)n;
    }
}

static void expect_line(int fd, const char *want) {
    char buf[128];
    size_t n = 0;
    while (n + 1 < sizeof(buf)) {
        char ch = 0;
        ssize_t r = recv(fd, &ch, 1, 0);
        if (r <= 0) {
            fprintf(stderr, "unexpected EOF waiting for %s\n", want);
            exit(1);
        }
        if (ch == '\n') break;
        buf[n++] = ch;
    }
    buf[n] = '\0';
    if (strcmp(buf, want) != 0) {
        fprintf(stderr, "expected %s, got %s\n", want, buf);
        exit(1);
    }
}

int main(void) {
    const char *path = getenv("GIZLET_UINPUT_SOCK");
    if (!path || !path[0]) {
        fprintf(stderr, "GIZLET_UINPUT_SOCK unset\n");
        return 1;
    }
    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    if (strlen(path) >= sizeof(addr.sun_path)) {
        fprintf(stderr, "socket path too long\n");
        return 1;
    }
    strcpy(addr.sun_path, path);

    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) {
        perror("socket");
        return 1;
    }
    if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        perror("connect");
        return 1;
    }

    write_all(fd, "PING\n");
    expect_line(fd, "PONG");

    write_all(fd, "CREATE combo probe\n");
    expect_line(fd, "OK");

    write_all(fd, "EV 1 57 1\nEV 0 0 0\nEV 2 0 -4\nEV 2 1 2\nEV 0 0 0\n");

    write_all(fd, "DESTROY\n");
    expect_line(fd, "OK");
    close(fd);
    return 0;
}
EOF
gcc -static -std=gnu11 -O2 "$work/uinput_ev_probe.c" -o "$port/uinput_ev_probe"
chmod 0755 "$port/uinput_ev_probe"

cat > "$port/uinput_entry.sh" <<'EOF'
#!/bin/bash
set -eu

grep -Eq '^NoNewPrivs:[[:space:]]*1$' /proc/self/status || {
    echo "expected NoNewPrivs: 1" >&2
    exit 1
}
if [ "${1:-}" = "--expect-uid-20001" ]; then
    grep -Eq '^[[:space:]]*0[[:space:]]+20001[[:space:]]+1$' /proc/self/uid_map || {
        echo "unexpected uid_map: $(cat /proc/self/uid_map)" >&2
        exit 1
    }
fi
[ -n "${GIZLET_UINPUT_SOCK:-}" ] || { echo "GIZLET_UINPUT_SOCK missing inside container" >&2; exit 1; }
[ -S "$GIZLET_UINPUT_SOCK" ] || { echo "GIZLET_UINPUT_SOCK is not a Unix socket: $GIZLET_UINPUT_SOCK" >&2; exit 1; }
if [ -r /dev/uinput ] || [ -w /dev/uinput ]; then
    echo "/dev/uinput should be absent or inaccessible to unprivileged app" >&2
    exit 1
fi

source "$controlfolder/control.txt"
[ -f "${controlfolder}/mod_${CFW_NAME}.txt" ] && source "${controlfolder}/mod_${CFW_NAME}.txt"
get_controls

wait_marker() {
    local marker=$1 pid=$2 tries=0
    while [ ! -e "$marker" ]; do
        kill -0 "$pid" 2>/dev/null || { echo "process $pid exited before $marker" >&2; exit 1; }
        [ "$tries" -lt 100 ] || { echo "timed out waiting for $marker" >&2; exit 1; }
        sleep 0.05
        tries=$((tries + 1))
    done
}

# 1. Combo mode (keyboard + relative mouse) via GPTOKEYB2
$GPTOKEYB2 "fakegame" -c "$GAMEDIR/test.gptk" &
pid1=$!
wait_marker "$GIZLET_SAVE_DIR/created_1" "$pid1"
kill -TERM "$pid1"
wait "$pid1"

# 2. Virtual Xbox 360 gamepad mode (-x) via GPTOKEYB
$GPTOKEYB "fakegame" -x &
pid2=$!
wait_marker "$GIZLET_SAVE_DIR/created_2" "$pid2"
kill -TERM "$pid2"
wait "$pid2"

# 3. Direct wire-protocol EV round-trip through the bind-mounted socket inside the container
"$GAMEDIR/uinput_ev_probe"
EOF

cat > "$port/uinput_bg_entry.sh" <<'EOF'
#!/bin/bash
set -eu

source "$controlfolder/control.txt"
[ -f "${controlfolder}/mod_${CFW_NAME}.txt" ] && source "${controlfolder}/mod_${CFW_NAME}.txt"
get_controls

# Spawn gptokeyb2 in background and exit without calling pm_finish;
# pm's PID 1 supervisor must SIGTERM it so DESTROY is sent and zero orphans remain.
$GPTOKEYB2 "bgport" -c "$GAMEDIR/test.gptk" &
pid=$!
tries=0
while [ ! -e "$GIZLET_SAVE_DIR/created_4" ]; do
    kill -0 "$pid" 2>/dev/null || { echo "bg gptokeyb2 exited early" >&2; exit 1; }
    [ "$tries" -lt 100 ] || { echo "timed out waiting for bg gptokeyb2 CREATE" >&2; exit 1; }
    sleep 0.05
    tries=$((tries + 1))
done
exit 0
EOF

chmod 0755 "$port/uinput_entry.sh" "$port/uinput_bg_entry.sh"
chmod -R a+rX,a-w "$port"
chmod -R a+rX "$rootfs" "$rt1"
chmod 0755 "$work"

save1=$work/save1
save2=$work/save2
sock_dir=$work/uinput
mkdir -p "$save1" "$save2" "$sock_dir"
chmod 0711 "$sock_dir"

python3 - "$pm_bin" "$rootfs" "$rt1" "$port" "$save1" "$save2" "$sock_dir/uinput.sock" <<'PY'
import ctypes, os, pathlib, socket, subprocess, sys, threading, time

pm_bin, rootfs, rt1, port, save1, save2, sock_path = sys.argv[1:]

uid_map = pathlib.Path("/proc/self/uid_map").read_text(encoding="utf-8").split()
in_initial_userns = (os.geteuid() == 0 and uid_map == ["0", "0", "4294967295"])
drop_uid = 20001 if in_initial_userns else None

if drop_uid is not None:
    for d in (save1, save2):
        os.chown(d, drop_uid, drop_uid)
        os.chmod(d, 0o700)

srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
srv.bind(sock_path)
srv.listen(8)
if drop_uid is not None:
    os.chown(sock_path, drop_uid, drop_uid)
    os.chmod(sock_path, 0o600)
else:
    os.chmod(sock_path, 0o600)

sessions = []
lock = threading.Lock()
stop_event = threading.Event()
marker_dirs = {1: save1, 2: save1, 3: save1, 4: save2}

def handle_conn(conn, idx):
    cmds = []
    eof_clean = False
    try:
        rfile = conn.makefile("r", encoding="utf-8", newline="\n")
        for raw in rfile:
            line = raw.rstrip("\r\n")
            cmds.append(line)
            if line == "PING":
                conn.sendall(b"PONG\n")
            elif line.startswith("CREATE "):
                parts = line.split(" ", 2)
                if len(parts) == 3 and parts[1] in {"keyboard", "mouse", "combo", "gamepad"} and 1 <= len(parts[2]) <= 64:
                    conn.sendall(b"OK\n")
                    mdir = marker_dirs.get(idx)
                    if mdir is not None:
                        mpath = os.path.join(mdir, f"created_{idx}")
                        with open(mpath, "w", encoding="utf-8") as mf:
                            mf.write(line + "\n")
                        if drop_uid is not None:
                            os.chown(mpath, drop_uid, drop_uid)
                        os.chmod(mpath, 0o644)
                else:
                    conn.sendall(b"ERR invalid create\n")
            elif line.startswith("EV "):
                pass
            elif line == "DESTROY":
                conn.sendall(b"OK\n")
            else:
                conn.sendall(b"ERR unknown command\n")
        eof_clean = True
    finally:
        try:
            conn.close()
        except OSError:
            pass
        with lock:
            sessions.append((idx, cmds, eof_clean))

def accept_loop():
    srv.settimeout(0.1)
    idx = 0
    threads = []
    while not stop_event.is_set():
        try:
            conn, _ = srv.accept()
        except socket.timeout:
            continue
        except OSError:
            break
        idx += 1
        t = threading.Thread(target=handle_conn, args=(conn, idx), daemon=True)
        t.start()
        threads.append(t)
    for t in threads:
        t.join(timeout=5)

server_thread = threading.Thread(target=accept_loop, daemon=True)
server_thread.start()

libc = ctypes.CDLL("libc.so.6", use_errno=True)
PR_SET_NO_NEW_PRIVS = 38

def preexec():
    if drop_uid is not None:
        os.setgid(drop_uid)
        os.setuid(drop_uid)
    os.umask(0o007)
    if libc.prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) != 0:
        err = ctypes.get_errno()
        raise OSError(err, os.strerror(err))

base_env = {
    "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
    "HOME": "/nonexistent-host-home",
    "GIZLET_APP_ID": "io.gizlet.uinput_test",
    "GIZLET_RUNTIME_1": rt1,
    "GIZLET_RUNNER_ROOT": rootfs,
    "GIZLET_UINPUT_SOCK": sock_path,
}

try:
    cmd1 = [pm_bin, "run", f"--dir={port}", "--entry=uinput_entry.sh", f"--save={save1}"]
    if drop_uid is not None:
        cmd1 += ["--", "--expect-uid-20001"]
    r1 = subprocess.run(cmd1, env=base_env, preexec_fn=preexec)
    assert r1.returncode == 0, f"uinput_entry.sh failed with {r1.returncode}"

    r2 = subprocess.run(
        [pm_bin, "run", f"--dir={port}", "--entry=uinput_bg_entry.sh", f"--save={save2}"],
        env=base_env,
        preexec_fn=preexec,
    )
    assert r2.returncode == 0, f"uinput_bg_entry.sh failed with {r2.returncode}"

    # Wait briefly for all server handler threads to observe EOF after client close.
    for _ in range(50):
        with lock:
            if len(sessions) >= 4:
                break
        time.sleep(0.05)
finally:
    stop_event.set()
    srv.close()
    server_thread.join(timeout=5)

sessions.sort(key=lambda s: s[0])
assert len(sessions) == 4, f"expected 4 uinput broker sessions, got {sessions}"

assert sessions[0] == (1, ["CREATE combo gptokeyb2", "DESTROY"], True), f"bad session 1: {sessions[0]}"
assert sessions[1] == (2, ["CREATE gamepad gptokeyb2-gamepad", "DESTROY"], True), f"bad session 2: {sessions[1]}"
assert sessions[2] == (
    3,
    [
        "PING",
        "CREATE combo probe",
        "EV 1 57 1",
        "EV 0 0 0",
        "EV 2 0 -4",
        "EV 2 1 2",
        "EV 0 0 0",
        "DESTROY",
    ],
    True,
), f"bad session 3: {sessions[2]}"
assert sessions[3] == (4, ["CREATE combo gptokeyb2", "DESTROY"], True), f"bad session 4: {sessions[3]}"

# Verify zero orphan gptokeyb2 processes remain.
for entry in pathlib.Path("/proc").iterdir():
    if not entry.name.isdigit():
        continue
    try:
        cmdline = (entry / "cmdline").read_bytes()
    except OSError:
        continue
    if b"gptokeyb2" in cmdline:
        raise AssertionError(f"orphan gptokeyb2 process survived: pid={entry.name} cmdline={cmdline!r}")

mode = f"UID={drop_uid}" if drop_uid is not None else "userns-mapped"
print(f"uinput-sock-test.sh: all 4 GIZLET_UINPUT_SOCK checks passed ({mode}, NoNewPrivs=1, zero orphans)")
PY
