#!/bin/sh
# CI entry: runs Rust cross-platform unit tests, builds static aarch64 musl `pm`,
# installs packaging prerequisites on Ubuntu ARM64, builds runtime.sqfs + .gzl +
# corresponding source, and runs smoke-test.sh.
set -eu

project=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
cd "$project"

export PATH="$HOME/.cargo/bin:/usr/local/cargo/bin:$PATH"

sudo apt-get update -q
sudo apt-get install -y -q --no-install-recommends \
    mmdebstrap squashfs-tools debian-archive-keyring python3 curl \
    musl-tools binutils jq file

echo "==> Running Rust unit tests (cargo test --locked)"
cargo test --locked

echo "==> Building static aarch64-unknown-linux-musl bin/pm"
if command -v rustup >/dev/null 2>&1; then
    rustup target add aarch64-unknown-linux-musl
fi
cargo build --release --locked --target aarch64-unknown-linux-musl
pm_bin="$project/target/aarch64-unknown-linux-musl/release/pm"

echo "==> Packaging runtime.sqfs, .gzl, NOTICE.md, and corresponding source"
sudo PM_BIN="$pm_bin" "$project/scripts/package.sh"
sudo chown -R "$(id -u):$(id -g)" "$project/dist"

echo "==> Running ARM64 smoke verification"
for gzl in "$project"/dist/*.gzl; do
    sudo "$project/scripts/smoke-test.sh" "$gzl"
done
