# Gizlet Shared Runtime Contract (Phase 1)

This repository is part of the Gizlet Schema 3 `kind = "runtime"` architecture.

## Invariants
1. **Debian snapshot alignment**: Always build against Debian `forky` arm64 snapshot `20261208T000000Z` (matching `gizlet/os/runtime/packages.json`).
2. **No duplicate system libraries**: NEVER bundle `libc6`, `ld-linux-aarch64.so.1`, Mesa (`libEGL*`, `libGLES*`, `libgbm*`, `libdrm*`, `dri/*`), ALSA (`libasound*`), or `libSDL2*` inside `runtime.sqfs`. All `runtime-*` packages share Gizlet OS `Runtime 1` (`GIZLET_RUNTIME_1`, probing `/var/lib/gizlet/device/runtime/1` with `/data/device/runtime/1` fallback) and bind `Runtime 1/lib/ld-linux-aarch64.so.1` to `/lib/ld-linux-aarch64.so.1` inside their container/namespace (or run through `Runtime 1/bin/gizlet-run`).
3. **Schema 3 `kind = "runtime"`**: `gizlet.toml` sets `kind = "runtime"`, `runtime = 1`, `[[packages]]` sets `rootfs = "runtime.sqfs"` (plus `entry` for runnable runners, or `mount_names` for engine runtimes), and `manifest.json` emits `"schema": 3`.
4. **Unified Runner CLI** (for runnable runners):
   `<entry> run --dir=<app_or_payload_dir> --entry=<manifest.entry> --save=<save_dir> [-- <manifest.args...>]`
   Reads `GIZLET_APP_ID`, `GIZLET_APP_DIR`, `GIZLET_SAVE_DIR`, `GIZLET_RUNTIME_1`, `GIZLET_RUNNER_ROOT`, `GIZLET_PAYLOAD_ROOT`, `GIZLET_RUNTIMES_JSON`, `GIZLET_LOCAL_ASSETS_JSON`.
5. **Unprivileged & root execution model**: Supports both Gizlet OS unprivileged execution (`UID >= 20000`, `NoNewPrivs=1`, `CLONE_NEWUSER | CLONE_NEWPID | CLONE_NEWNS`, `userxattr` OverlayFS + page-budgeted `lower-rw` small-file staging + `LD_PRELOAD=/usr/lib/libpm_cow.so` cross-process CoW, PID 1 `kill(-1, ...)` teardown, `GIZLET_BROKER` + `GIZLET_UINPUT_SOCK` forwarding) and root standalone testing. Never leave background processes or `/dev/uinput` virtual devices behind on exit, and never weaken `/dev/uinput` `0600 root:root` permissions.
6. **Compliance**: Ship `NOTICE.md` and `-source.tar` in `dist/sources/` for all GPL/LGPL and Debian components included in the package.

7. **Bazel + `gizlet_os` build system**: Like `gizlet/supertux`, this repository uses **Bazel** (`MODULE.bazel` depending on `gizlet_os`, `debian_rootfs`, and `krun_action`) so Apple Silicon macOS (`bazel build ...` via `libkrun`) and GitHub `ubuntu-24.04-arm` CI (via Linux namespaces) execute the exact same reproducible build. Do NOT use bare `mmdebstrap` outside Bazel.
