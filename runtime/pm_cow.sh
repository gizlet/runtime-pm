#!/bin/sh
set -eu

out=$1
tmp_so="$PWD/libpm_cow.so"

gcc -shared -fPIC -O2 -U_FORTIFY_SOURCE -Wall -Wextra -Werror \
    -D_GNU_SOURCE -D_LARGEFILE64_SOURCE \
    -ffile-prefix-map="$PWD=runtime-pm" \
    -Wl,-z,relro,-z,now -Wl,--as-needed \
    -Wl,-soname,libpm_cow.so \
    /in/pm_cow.c -o "$tmp_so"

strip --strip-unneeded "$tmp_so"

readelf -h "$tmp_so" | grep -q 'Machine:.*AArch64' || {
    echo "libpm_cow.so is not AArch64 ELF" >&2
    exit 1
}

needed=$(readelf -dW "$tmp_so" | awk '/\(NEEDED\)/ { print $NF }' | tr -d '[]')
if [ "$needed" != "libc.so.6" ]; then
    echo "libpm_cow.so unexpected NEEDED libraries: $needed" >&2
    exit 1
fi

syms=$(nm -D --defined-only "$tmp_so" | awk '{ print $3 }')
for sym in \
    open open64 openat openat64 \
    __open_2 __open64_2 __openat_2 __openat64_2 \
    creat creat64 fopen fopen64 freopen freopen64 \
    chmod fchmodat truncate truncate64 \
    utimensat utimes utime; do
    if ! printf '%s\n' "$syms" | grep -qx "$sym"; then
        echo "libpm_cow.so missing exported symbol: $sym" >&2
        exit 1
    fi
done

install -m 0755 "$tmp_so" "/out/$out"
