#!/bin/sh
set -eu

out=$1
license_out=$2
src="$PWD/gptokeyb2"

mkdir -p "$src"
tar -xzf /in/source.tar.gz -C "$src" --strip-components=1

cd "$src"
patch -p1 < /in/gptokeyb2-uinput-sock.patch
patch -p1 < /in/gptokeyb2-legacy-mouse.patch
# Upstream gptokeyb2 enables -Werror; GCC trips on -Werror=unused-but-set-variable.
sed -i "s/ -Werror)/)/g" CMakeLists.txt
mkdir -p build && cd build
cmake .. -GNinja -DCMAKE_BUILD_TYPE=Release \
    -DLIBEVDEV_INCLUDE_DIR=/usr/include/libevdev-1.0 \
    -DCMAKE_C_FLAGS="-Wno-error=unused-result -ffile-prefix-map=$src=gptokeyb2" \
    -DCMAKE_CXX_FLAGS="-ffile-prefix-map=$src=gptokeyb2" >/tmp/gptk-cmake.log 2>&1 || {
    tail -50 /tmp/gptk-cmake.log >&2
    exit 1
}
cmake --build . --parallel 4 >/tmp/gptk-build.log 2>&1 || {
    tail -50 /tmp/gptk-build.log >&2
    exit 1
}

# Unit-test the GIZLET_UINPUT_SOCK client directly against a mock AF_UNIX broker.
cat > /tmp/test_uinput_sock.c <<'EOF'
#define _GNU_SOURCE
#include "uinput_sock.h"

#undef NDEBUG
#include <assert.h>
#include <errno.h>
#include <linux/input.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <unistd.h>

static void write_str(int fd, const char *s) {
    size_t len = strlen(s);
    size_t off = 0;
    while (off < len) {
        ssize_t n = write(fd, s + off, len - off);
        assert(n > 0);
        off += (size_t)n;
    }
}

static int read_line(int fd, char *buf, size_t cap) {
    size_t n = 0;
    while (n + 1 < cap) {
        char ch = 0;
        ssize_t r = read(fd, &ch, 1);
        if (r == 0) {
            if (n == 0) return 0;
            break;
        }
        assert(r == 1);
        if (ch == '\n') break;
        buf[n++] = ch;
    }
    buf[n] = '\0';
    return 1;
}

int main(void) {
    const char *sock_path = "/tmp/test-uinput-sock.sock";
    unlink(sock_path);

    int srv = socket(AF_UNIX, SOCK_STREAM, 0);
    assert(srv >= 0);
    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    strcpy(addr.sun_path, sock_path);
    assert(bind(srv, (struct sockaddr *)&addr, sizeof(addr)) == 0);
    assert(listen(srv, 4) == 0);

    pid_t pid = fork();
    assert(pid >= 0);
    if (pid == 0) {
        char line[256];

        /* Connection 1: combo device + EV_KEY + EV_REL + EV_SYN + DESTROY */
        int c1 = accept(srv, NULL, NULL);
        assert(c1 >= 0);
        assert(read_line(c1, line, sizeof(line)) == 1);
        assert(strcmp(line, "CREATE combo gptokeyb2") == 0);
        write_str(c1, "OK\n");

        assert(read_line(c1, line, sizeof(line)) == 1);
        assert(strcmp(line, "EV 1 57 1") == 0);
        assert(read_line(c1, line, sizeof(line)) == 1);
        assert(strcmp(line, "EV 0 0 0") == 0);

        assert(read_line(c1, line, sizeof(line)) == 1);
        assert(strcmp(line, "EV 2 0 -5") == 0);
        assert(read_line(c1, line, sizeof(line)) == 1);
        assert(strcmp(line, "EV 2 1 3") == 0);
        assert(read_line(c1, line, sizeof(line)) == 1);
        assert(strcmp(line, "EV 0 0 0") == 0);

        assert(read_line(c1, line, sizeof(line)) == 1);
        assert(strcmp(line, "DESTROY") == 0);
        write_str(c1, "OK\n");
        assert(read_line(c1, line, sizeof(line)) == 0);
        close(c1);

        /* Connection 2: gamepad device + EV_ABS + EV_SYN + DESTROY */
        int c2 = accept(srv, NULL, NULL);
        assert(c2 >= 0);
        assert(read_line(c2, line, sizeof(line)) == 1);
        assert(strcmp(line, "CREATE gamepad gptokeyb2-gamepad") == 0);
        write_str(c2, "OK\n");

        assert(read_line(c2, line, sizeof(line)) == 1);
        assert(strcmp(line, "EV 3 0 -32768") == 0);
        assert(read_line(c2, line, sizeof(line)) == 1);
        assert(strcmp(line, "EV 0 0 0") == 0);

        assert(read_line(c2, line, sizeof(line)) == 1);
        assert(strcmp(line, "DESTROY") == 0);
        write_str(c2, "OK\n");
        assert(read_line(c2, line, sizeof(line)) == 0);
        close(c2);

        /* Connection 3: broker returns ERR */
        int c3 = accept(srv, NULL, NULL);
        assert(c3 >= 0);
        assert(read_line(c3, line, sizeof(line)) == 1);
        assert(strcmp(line, "CREATE combo gptokeyb2") == 0);
        write_str(c3, "ERR limit exceeded\n");
        close(c3);

        close(srv);
        _exit(0);
    }

    close(srv);
    assert(setenv("GIZLET_UINPUT_SOCK", sock_path, 1) == 0);
    assert(strcmp(uinput_sock_path(), sock_path) == 0);

    int fd1 = uinput_sock_create("combo", "gptokeyb2");
    assert(fd1 >= 0);
    assert(uinput_sock_is_tracked(fd1));
    assert(uinput_sock_emit(fd1, EV_KEY, KEY_SPACE, 1));
    assert(uinput_sock_emit(fd1, EV_SYN, SYN_REPORT, 0));
    assert(uinput_sock_emit(fd1, EV_REL, REL_X, -5));
    assert(uinput_sock_emit(fd1, EV_REL, REL_Y, 3));
    assert(uinput_sock_emit(fd1, EV_SYN, SYN_REPORT, 0));
    assert(!uinput_sock_emit(fd1, -1, 0, 0));
    uinput_sock_destroy(fd1);
    assert(!uinput_sock_is_tracked(fd1));

    int fd2 = uinput_sock_create("gamepad", "gptokeyb2-gamepad");
    assert(fd2 >= 0);
    assert(uinput_sock_emit(fd2, EV_ABS, ABS_X, -32768));
    assert(uinput_sock_emit(fd2, EV_SYN, SYN_REPORT, 0));
    uinput_sock_destroy(fd2);

    assert(uinput_sock_create("combo", "gptokeyb2") == -1);

    int status = 0;
    assert(waitpid(pid, &status, 0) == pid);
    assert(WIFEXITED(status) && WEXITSTATUS(status) == 0);
    unlink(sock_path);
    puts("test_uinput_sock: PASS");
    return 0;
}
EOF
gcc -Wall -Wextra -Werror -pedantic -O2 -I"$src/src" "$src/src/uinput_sock.c" /tmp/test_uinput_sock.c -o /tmp/test_uinput_sock
/tmp/test_uinput_sock
rm -f /tmp/test_uinput_sock /tmp/test_uinput_sock.c

cat > /tmp/test_mouse.c <<'EOF'
#define main mapper_main
#include "main.c"
#undef main
#undef NDEBUG
#include <assert.h>

int main(int argc, char **argv)
{
    assert(argc == 4);
    string_init();
    state_init();
    config_init();
    assert(config_load(argv[1], false) == 0);
    int horizontal, vertical;
    deadzone_mouse_calc(&horizontal, &vertical, 26214, -16384);
    assert(horizontal == atoi(argv[2]) && vertical == atoi(argv[3]));
    deadzone_mouse_calc(&horizontal, &vertical, 0, 0);
    assert(horizontal == 0 && vertical == 0);
    return 0;
}
EOF
gcc -O2 -I"$src/src" -I"$src/interpose" -I/usr/include/libevdev-1.0 -I/usr/include/SDL2 \
    /tmp/test_mouse.c $(find CMakeFiles/gptokeyb2.dir -name '*.o' ! -name main.c.o) \
    -Llib -linterpose -levdev -lSDL2 -lm -o /tmp/test_mouse
check_mouse() {
    printf '%b\n' "$1" > /tmp/test.gptk
    LD_LIBRARY_PATH="$PWD/lib" /tmp/test_mouse /tmp/test.gptk "$2" "$3"
}
check_mouse 'mouse_scale = 8192' 3 -2
check_mouse 'mouse_scale = 6114\ndeadzone_y = 18000' 4 0
check_mouse 'mouse_scale = 8192\ndeadzone_scale = 7' 5 -3
check_mouse 'deadzone_scale = 7\nmouse_scale = 8192' 5 -3
check_mouse '[config]\nmouse_scale = 7' 5 -3
check_mouse 'mouse_scale = 0' 3 -2
check_mouse 'mouse_scale = invalid' 3 -2
check_mouse 'mouse_scale = 7\ndeadzone_mode = axial' 5 -3

patchelf --replace-needed libinterpose.so libinterpose.aarch64.so gptokeyb2
patchelf --set-rpath '$ORIGIN' gptokeyb2
patchelf --set-soname libinterpose.aarch64.so lib/libinterpose.so
strip gptokeyb2
strip --strip-unneeded lib/libinterpose.so

readelf -h gptokeyb2 | grep -q 'Machine:.*AArch64'
readelf -dW gptokeyb2 | grep -qF 'libinterpose.aarch64.so'
readelf -dW lib/libinterpose.so | grep -qF 'libinterpose.aarch64.so'

mkdir -p /tmp/pkg
install -m 0755 gptokeyb2 /tmp/pkg/gptokeyb2
install -m 0755 lib/libinterpose.so /tmp/pkg/libinterpose.aarch64.so
cp "$src/LICENSE.txt" "/out/$license_out"

tar --sort=name --owner=0 --group=0 --numeric-owner \
    --mtime="@$SOURCE_DATE_EPOCH" -I 'gzip -n' -cf "/out/$out" -C /tmp/pkg .
