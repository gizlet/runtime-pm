# Gizlet PortMaster Runtime (runtime-pm)

> **Frozen.** `io.gizlet.runtime-pm` exists only so that packages already installed keep working. New or migrated ports must not depend on it: use a native app or a direct `runtime-*` engine runner, as described in the [porting guide](https://github.com/gizlet/skill/blob/main/skills/gizlet-dev/references/porting.md). Only compatibility and security fixes go here.

Package ID: `io.gizlet.runtime-pm` (`kind = "runtime"`, Schema 3)

`io.gizlet.runtime-pm` is the PortMaster compatibility layer for Gizlet OS. It contains the static Rust `pm` runner, the `$controlfolder` compatibility shims, `gptokeyb2` and `gl4es`. It uses Gizlet OS `Runtime 1` for `libc6`, Mesa, ALSA and SDL2 and does not ship its own copies.

Invariants for contributors: [AGENTS.md](AGENTS.md). Cross-repo runtime contract: [runtimes.md](https://github.com/gizlet/skill/blob/main/skills/gizlet-dev/references/runtimes.md).

## Usage (existing packages)

An existing PortMaster package names this runtime as its `runner` and points `entry` at its launch script:

```toml
platform = "portmaster"

[[packages]]
target = "aarch64-unknown-linux-gnu"
tier = "lite"
runner = "github.com/gizlet/runtime-pm"
runtimes = ["github.com/gizlet/runtime-frt"]   # optional engine runtimes
entry = "port.sh"
payload = "port.sqfs"                          # optional
```

Gizlet OS then starts the runner:

```sh
bin/pm run --dir=<dir> --entry=<relpath> --save=<save_dir> [-- <args...>]
```

`pm` runs the entry with `/bin/bash` as `/pm/ports/<game>/<entry>` inside a container, with `controlfolder=/opt/tools/PortMaster`, `GAMEDIR`, `GIZLET_SAVE_DIR=/pm/save`, `HOME=/home/pm` and `LANG=C.UTF-8`. `LD_LIBRARY_PATH` lists Runtime 1's libraries first, then the PortMaster libraries, then gl4es. Each runtime listed in `GIZLET_RUNTIMES_JSON` is mounted at `/run/pm/runtimes/<id>`. As legacy compatibility for existing ports, its `mount_names` are also exposed as aliases there and in `/opt/tools/PortMaster/libs`. The full list of environment variables `pm` reads is in [AGENTS.md](AGENTS.md#runner-contract).

## Contents of `runtime.sqfs`

- `usr/bin/pm` and `usr/lib/libpm_cow.so`, the copy-on-write preload (`runtime/pm_cow.c`).
- `opt/tools/PortMaster/`: `control.txt`, `device_info.txt`, `mod_GizletOS.txt`, `funcs.txt`, `libgl_*.txt`, `pm_platform_helper`, `pm_finish`, `pm_message`, a `harbourmaster` shim, and `gptokeyb2` (also linked as `gptokeyb`) with `libinterpose.aarch64.so`.
- `usr/lib/gl4es/libGL.so.1`.
- A `mount` shim over util-linux `mount`, which stays available as `mount.real`.
- Debian userland tools used by port scripts (`bash`, coreutils, `gawk`, `sed`, `tar`, `unzip`, `xdelta3`, …; see `runtime/runtime.json`), and the `C.utf8` locale from `libc-bin`. That locale lets native filename conversions, including Java's, round-trip non-ASCII paths.

The rootfs contains no glibc, Mesa/GL, ALSA or SDL libraries. Those come from Runtime 1, and the build rejects them (see [AGENTS.md](AGENTS.md#invariants)).

## Execution model

- **Unprivileged Gizlet OS apps (`UID >= 20000`, `NoNewPrivs=1`)**: `pm` enters `CLONE_NEWUSER | CLONE_NEWPID` and creates `CLONE_NEWNS` as namespace PID 1. Port directories become OverlayFS mounts with `userxattr`. Directories and small files are staged onto a `tmpfs` so that writers that bypass libc work, and `LD_PRELOAD=/usr/lib/libpm_cow.so` copies the remaining files up on demand. Staging goes in the first writable directory among `/run`, `$TMPDIR`, `/tmp` and `/var/tmp` that lies outside the save, port and asset directories. Teardown signals every process in the namespace from PID 1, including `setsid()` helpers.
- **Root mode**: As `root`, `pm` uses `CLONE_NEWPID` and `CLONE_NEWNS` without a user namespace.
- **Runner root**: If `GIZLET_RUNNER_ROOT` is unset and no runner root is mounted, `pm` loop-mounts the `runtime.sqfs` beside `bin/pm`.
- **Runtime 1**: The host path comes from `$GIZLET_RUNTIME_1`. If that is unset, `pm` tries `/var/lib/gizlet/device/runtime/1`, then `/data/device/runtime/1`. Inside the container, Runtime 1 is at `/data/device/runtime/1`.
- **Container mounts**: `/dev` and `/media` are bind-mounted. `/run/udev` and `/run/pipewire` are bound read-only when present. `PIPEWIRE_*`, `SPA_PLUGIN_DIR`, `ALSA_CONFIG_*` and the Mesa paths point into Runtime 1. The `GIZLET_BROKER` and `GIZLET_UINPUT_SOCK` sockets are forwarded, so brokered `gizlet` CLI calls and virtual input work inside the container.
- **`gptokeyb2` and `/dev/uinput`**: `/dev/uinput` stays `0600 root:root`. `gptokeyb2` creates its virtual devices through `GIZLET_UINPUT_SOCK`. Without the socket it tolerates `EACCES` and exits cleanly, and `pm_finish` handles a missing or exited `gptokeyb2`. No processes or virtual devices remain after the port exits.
- **Legacy `.gptk` mouse scaling**: In sectionless `.gptk` files that use the default deadzone mode, `mouse_scale` divides the raw stick value after the per-axis deadzone check. For example, an input of 26214 with `mouse_scale = 8192` moves the cursor three units. This follows the [original analog calculation](https://github.com/PortsMaster/gptokeyb/blob/5b1284e1502548d476aa38e5979b0a8f48cb7b94/src/analog.cpp#L166-L207) (`runtime/gptokeyb2-legacy-mouse.patch`). An explicit `deadzone_scale` takes precedence regardless of order. Sectioned `[config]` files keep gptokeyb2's normalized scale.

## Build, test and package

Everything builds through Bazel with the pinned `gizlet_os` module (libkrun on macOS, native on ARM64 Linux CI). The Debian snapshot and suite for `runtime/runtime.json` and `runtime/rt1.json` follow gizlet/os `runtime/packages.json`.

```sh
./scripts/ci.sh              # full pipeline: test, package, sources, smoke test
./scripts/dev.sh build       # bin/pm, runtime.sqfs, license files
./scripts/dev.sh test        # shell syntax checks, cargo test, Bazel build, VM tests
./scripts/dev.sh package     # dist/*.gzl and NOTICE.md
./scripts/dev.sh sources     # dist/sources/io.gizlet.runtime-pm-<version>-source.tar
./scripts/dev.sh smoke       # smoke-test.sh against the Runtime 1 fixture (ARM64 Linux, sudo)
```
