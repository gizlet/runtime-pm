# Gizlet PortMaster Runtime (runtime-pm)

Package ID: `io.gizlet.runtime-pm` (`kind = "runtime"`, Schema 3)

Shared `kind = "runtime"` PortMaster base layer (`io.gizlet.runtime-pm`): Rust `pm` runner (`pm run --dir --entry --save`), `$controlfolder` compatibility shims (`control.txt`, `device_info.txt`, `mod_GizletOS.txt`, `mount`/`harbourmaster` shims), `gptokeyb2`, and `gl4es`, reusing Gizlet OS `Runtime 1` without bundling duplicate `libc6`/Mesa/ALSA/SDL2.

## Container locale

The PM container sets `LANG=C.UTF-8` and carries the complete matching Debian
`libc-bin` locale data under `/usr/lib/locale/C.utf8`. This allows native
filename conversions to round-trip non-ASCII paths, including Java applications
where the native filename encoding can differ from the text encoding.
The C library and dynamic loader still come from Runtime 1.

## Execution Model

Legacy sectionless `.gptk` files using the default deadzone mode treat `mouse_scale` as a divisor of the raw stick value after the per-axis deadzone check. For example, an input of 26214 with `mouse_scale = 8192` moves the cursor by three units. This follows the [original analog calculation](https://github.com/PortsMaster/gptokeyb/blob/5b1284e1502548d476aa38e5979b0a8f48cb7b94/src/analog.cpp#L166-L207). Explicit `deadzone_scale` takes precedence in either order. Sectioned `[config]` files retain gptokeyb2's normalized scale.

- **Unprivileged Gizlet OS apps (`UID >= 20000`, `NoNewPrivs=1`)**: `pm` enters `CLONE_NEWUSER | CLONE_NEWPID` (writing `setgroups=deny`, `uid_map`, `gid_map`), creates `CLONE_NEWNS` as namespace PID 1, stages under `/tmp` when `/run` is not writable, mirrors the full directory tree and page-budgeted small/config files (`lower-rw`) onto a userns-owned `tmpfs` (supporting static/Go/direct-syscall writers alongside native OverlayFS `userxattr`) plus `LD_PRELOAD=/usr/lib/libpm_cow.so` for zero-limit atomic on-demand copy-up of remaining/large files (serialized cross-process via `flock` + `pthread_atfork`, with atomic temp cleanup on `ENOSPC`), signals all namespace descendants (including `setsid()` helpers) via PID 1 `kill(-1, ...)` independently of `/proc`, preserves locked host mount flags across `remount_ro`, skips inaccessible host paths like `/data/profiles`, and bind-mounts/preserves `GIZLET_BROKER` so brokered `gizlet` CLI calls work inside the container.
- **Root mode**: Standalone execution as `root` uses `CLONE_NEWPID | CLONE_NEWNS` directly (loop-mounting `runtime.sqfs` if `GIZLET_RUNNER_ROOT` is unset).
- **`gptokeyb2` & `/dev/uinput`**: `/dev/uinput` stays `0600 root:root` under Gizlet OS unprivileged execution. `gptokeyb2 -v` and `-d` succeed without opening `/dev/uinput`; background `gptokeyb2` launches tolerate `EACCES` on `/dev/uinput` cleanly without breaking ports or leaving stray processes, and `pm_finish` handles missing/exited `gptokeyb2` cleanly.
