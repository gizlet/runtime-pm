#!/bin/sh
set -eu

cd "$(dirname "$0")/.."
project=$PWD
dist=${GIZLET_DIST:-"$project/dist"}
if [ -n "${PYTHON:-}" ]; then
    python=$PYTHON
else
    python=python3
    for cand in python3 /opt/homebrew/bin/python3 python3.13 python3.12 python3.11; do
        if command -v "$cand" >/dev/null 2>&1 && "$cand" -c 'import tomllib' 2>/dev/null; then
            python=$cand
            break
        fi
    done
fi
if [ -n "${BAZEL:-}" ]; then
    bazel=$BAZEL
elif command -v bazel >/dev/null 2>&1; then
    bazel=bazel
elif [ -x /opt/homebrew/bin/bazel ]; then
    bazel=/opt/homebrew/bin/bazel
else
    bazel=bazel
fi
target=aarch64-unknown-linux-gnu

export PATH="$HOME/.cargo/bin:/usr/local/cargo/bin:$PATH"

syntax_check() {
    sh -n \
        overlay/usr/bin/mount \
        overlay/opt/tools/PortMaster/harbourmaster \
        scripts/dev.sh \
        scripts/ci.sh \
        scripts/smoke-test.sh \
        scripts/local-assets-test.sh \
        scripts/uinput-sock-test.sh \
        runtime/gptokeyb2.sh \
        runtime/gl4es.sh \
        runtime/pm_cow.sh \
        runtime/runtime.sh \
        runtime/rt1.sh
    bash -n \
        overlay/opt/tools/PortMaster/control.txt \
        overlay/opt/tools/PortMaster/device_info.txt \
        overlay/opt/tools/PortMaster/mod_GizletOS.txt \
        overlay/opt/tools/PortMaster/funcs.txt \
        overlay/opt/tools/PortMaster/libgl_default.txt \
        overlay/opt/tools/PortMaster/libgl_GizletOS.txt \
        overlay/opt/tools/PortMaster/pm_platform_helper \
        overlay/opt/tools/PortMaster/pm_finish \
        overlay/opt/tools/PortMaster/pm_message
}

case ${1:-} in
    build)
        "$bazel" build //runtime:pm //runtime:runtime //runtime:gptokeyb2-license //runtime:gl4es-license
        ;;
    test)
        syntax_check
        cargo test --locked
        "$bazel" build //runtime:pm //runtime:runtime //runtime:gptokeyb2-license //runtime:gl4es-license
        "$bazel" test --test_output=errors //runtime:uinput_sock_test //runtime:local_assets_test
        ;;
    package)
        if [ "$#" -gt 2 ] || [ "${2:-$target}" != "$target" ]; then
            echo "This project packages $target." >&2
            exit 2
        fi
        "$bazel" build //runtime:pm //runtime:runtime //runtime:gptokeyb2-license //runtime:gl4es-license
        mkdir -p "$dist" "$dist/sources"
        staging=$(mktemp -d)
        trap 'rm -rf "$staging"' EXIT
        mkdir -p "$staging/bin" "$staging/licenses"
        install -m 755 bazel-bin/runtime/pm "$staging/bin/pm"
        install -m 644 bazel-bin/runtime/runtime.sqfs "$staging/runtime.sqfs"
        "$python" scripts/manifest.py gizlet.toml "$staging/manifest.json"
        version=$("$python" -c 'import json, sys; print(json.load(open(sys.argv[1]))["version"])' "$staging/manifest.json")
        "$python" scripts/notice.py upstream.env bazel-bin/runtime/runtime-meta.json "$version" "$staging/NOTICE.md"
        install -m 644 LICENSE "$staging/licenses/io.gizlet.runtime-pm-MIT.txt"
        install -m 644 bazel-bin/runtime/gptokeyb2-GPL-2.0.txt "$staging/licenses/gptokeyb2-GPL-2.0.txt"
        install -m 644 bazel-bin/runtime/gl4es-MIT.txt "$staging/licenses/gl4es-MIT.txt"
        cp "$staging/NOTICE.md" "$dist/sources/io.gizlet.runtime-pm-$version-NOTICE.md"
        "$python" scripts/pack.py "$staging" "$dist"
        ;;
    sources)
        GIZLET_DIST="$dist" "$python" -I scripts/sources.py
        ;;
    smoke)
        if [ "$(uname -s)/$(uname -m)" != Linux/aarch64 ]; then
            echo "Run the smoke test on ARM64 Linux with sudo." >&2
            exit 2
        fi
        "$bazel" build //runtime:rt1-fixture
        package=$(ls -t "$dist"/io.gizlet.runtime-pm-*-"$target"-lite.gzl | head -n 1)
        if [ "$(id -u)" -eq 0 ]; then
            GIZLET_RT1_TAR="$project/bazel-bin/runtime/rt1-fixture.tar" "$project/scripts/smoke-test.sh" "$package"
        else
            sudo GIZLET_RT1_TAR="$project/bazel-bin/runtime/rt1-fixture.tar" "$project/scripts/smoke-test.sh" "$package"
        fi
        ;;
    *)
        echo "Usage: $0 build|test|package [TARGET]|sources|smoke" >&2
        exit 2
        ;;
esac
