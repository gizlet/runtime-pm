# Gizlet PortMaster Runtime (runtime-pm)

Package ID: `io.gizlet.runtime-pm` (`kind = "runtime"`, Schema 3)

Shared `kind = "runtime"` PortMaster base layer (`io.gizlet.runtime-pm`): Rust `pm` runner (`pm run --dir --entry --save`), `$controlfolder` compatibility shims (`control.txt`, `device_info.txt`, `mod_GizletOS.txt`, `mount`/`harbourmaster` shims), `gptokeyb2`, and `gl4es`, reusing Gizlet OS `Runtime 1` without bundling duplicate `libc6`/Mesa/ALSA/SDL2.
