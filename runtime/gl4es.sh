#!/bin/sh
set -eu

out=$1
license_out=$2
src="$PWD/gl4es"

mkdir -p "$src"
tar -xzf /in/source.tar.gz -C "$src" --strip-components=1

mkdir -p "$src/build" && cd "$src/build"
cmake .. -GNinja -DCMAKE_BUILD_TYPE=Release -DODROID=1 -DNOX11=1 -DNOEGL=1 \
    -DCMAKE_C_FLAGS="-ffile-prefix-map=$src=gl4es" >/tmp/gl4es-cmake.log 2>&1 || {
    tail -50 /tmp/gl4es-cmake.log >&2
    exit 1
}
cmake --build . --parallel 4 >/tmp/gl4es-build.log 2>&1 || {
    tail -50 /tmp/gl4es-build.log >&2
    exit 1
}

[ -f "$src/lib/libGL.so.1" ] || { echo "gl4es did not produce libGL.so.1" >&2; exit 1; }
strip --strip-unneeded "$src/lib/libGL.so.1"
readelf -h "$src/lib/libGL.so.1" | grep -q 'Machine:.*AArch64'

mkdir -p /tmp/pkg
install -m 0755 "$src/lib/libGL.so.1" /tmp/pkg/libGL.so.1
cp "$src/LICENSE" "/out/$license_out"

tar --sort=name --owner=0 --group=0 --numeric-owner \
    --mtime="@$SOURCE_DATE_EPOCH" -I 'gzip -n' -cf "/out/$out" -C /tmp/pkg .
