#!/bin/sh
set -eu

out=$1
license_out=$2
src="$PWD/gptokeyb2"

mkdir -p "$src"
tar -xzf /in/source.tar.gz -C "$src" --strip-components=1

cd "$src"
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
