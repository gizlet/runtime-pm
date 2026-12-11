#!/bin/sh
# CI entry: runs Rust cross-platform unit tests, builds static aarch64 musl `pm`
# and runtime.sqfs via Bazel + @gizlet_os, packages .gzl + NOTICE.md +
# corresponding source, and runs smoke-test.sh against the pinned forky Runtime 1 fixture.
set -eu

project=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
cd "$project"

export PATH="$HOME/.cargo/bin:/usr/local/cargo/bin:$PATH"

echo "==> Running syntax checks, cargo test --locked, and Bazel build"
"$project/scripts/dev.sh" test

echo "==> Packaging Schema 3 .gzl and NOTICE.md"
"$project/scripts/dev.sh" package

echo "==> Collecting pinned corresponding source archive"
"$project/scripts/dev.sh" sources

echo "==> Building pinned forky Runtime 1 smoke fixture and running smoke-test.sh"
bazel build //runtime:rt1-fixture
for gzl in "$project"/dist/*.gzl; do
    sudo GIZLET_RT1_TAR="$project/bazel-bin/runtime/rt1-fixture.tar" "$project/scripts/smoke-test.sh" "$gzl"
done
