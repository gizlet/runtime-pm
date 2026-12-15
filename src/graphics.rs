//! Select and verify graphics **after** pivot_root. Only the fixed container
//! path can reach the loader. No host search paths or fallback ICD discovery.
#![cfg_attr(not(target_os = "linux"), allow(dead_code))]

use crate::{cli::RunConfig, runtime::CONTAINER_RUNTIME_1 as ROOT};
use serde::Deserialize;
use sha2::{Digest, Sha256};
use std::{
    collections::{BTreeMap, HashMap},
    fs::{self, File},
    io::{self, Read},
    path::{Component, Path},
    process::{Command, Stdio},
    time::{Duration, Instant},
};

#[cfg(target_os = "linux")]
use std::os::{fd::AsRawFd, unix::fs::PermissionsExt};

const MANIFEST: &str = "share/doc/g31/graphics.json";
const EGL: &str = "share/glvnd/egl_vendor.d/50_g31.json";
const ICD: &str = "share/vulkan/icd.d/g31_icd.json";
const REQUIRED: [&str; 7] = [
    "lib/libg31_core.so.1",
    "lib/libEGL_g31.so.0",
    "lib/libgbm.so.1",
    "lib/libvulkan_g31.so",
    EGL,
    ICD,
    "share/doc/g31/NOTICE",
];
const PATHS: [&str; 7] = [
    "VK_DRIVER_FILES",
    "VK_ICD_FILENAMES",
    "VK_ADD_DRIVER_FILES",
    "__EGL_VENDOR_LIBRARY_DIRS",
    "__EGL_VENDOR_LIBRARY_FILENAMES",
    "LIBGL_DRIVERS_PATH",
    "GBM_BACKENDS_PATH",
];

type Env = BTreeMap<String, String>;

/// Diagnostics deliberately exclude injected libraries and arbitrary host paths.
pub fn diagnostic_settings(env: &HashMap<String, String>, runtime: &Path) -> Result<Env, String> {
    let mut settings = Env::new();
    if env.get("G31_DIAGNOSTIC").map(String::as_str) != Some("1") {
        return Ok(settings);
    }
    settings.insert("G31_DIAGNOSTIC".into(), "1".into());
    for key in [
        "__GLX_VENDOR_LIBRARY_NAME",
        "__GLX_FORCE_VENDOR_LIBRARY_0",
        "__GLX_FORCE_VENDOR_LIBRARY_1",
        "LIBGL_ALWAYS_SOFTWARE",
        "LIBGL_ALWAYS_INDIRECT",
        "MESA_GL_VERSION_OVERRIDE",
        "MESA_GLES_VERSION_OVERRIDE",
        "MESA_GLSL_VERSION_OVERRIDE",
        "MESA_LOADER_DRIVER_OVERRIDE",
        "GALLIUM_DRIVER",
        "PAN_I_WANT_A_BROKEN_VULKAN_DRIVER",
        "VK_LOADER_DRIVERS_SELECT",
        "VK_LOADER_DRIVERS_DISABLE",
    ] {
        if let Some(value) = env.get(key).filter(|v| !v.is_empty()) {
            settings.insert(key.into(), value.clone());
        }
    }
    if let Some(path) = env.get("G31_RENDER_NODE") {
        if !path
            .strip_prefix("/dev/dri/renderD")
            .and_then(|s| s.parse::<u32>().ok())
            .is_some_and(|n| (128..192).contains(&n))
        {
            return Err("invalid diagnostic G31_RENDER_NODE".into());
        }
        settings.insert("G31_RENDER_NODE".into(), path.clone());
    }
    for key in PATHS {
        let Some(value) = env.get(key).filter(|v| !v.is_empty()) else {
            continue;
        };
        let mut mapped = Vec::new();
        for item in value.split(':') {
            let path = Path::new(item);
            if !path.is_absolute()
                || path
                    .components()
                    .any(|part| matches!(part, Component::ParentDir))
            {
                return Err(format!("invalid diagnostic {key} path"));
            }
            let visible = if let Ok(suffix) = path.strip_prefix(runtime) {
                Path::new(ROOT).join(suffix)
            } else if [ROOT, "/pm/save", "/pm/ports", "/run/pm/runtimes"]
                .iter()
                .any(|p| path.starts_with(p))
            {
                path.to_path_buf()
            } else {
                return Err(format!(
                    "diagnostic {key} is outside the container runtime and mounts"
                ));
            };
            mapped.push(visible.display().to_string());
        }
        settings.insert(key.into(), mapped.join(":"));
    }
    Ok(settings)
}

#[derive(Deserialize)]
struct Manifest {
    schema: u32,
    qualification: String,
    target: String,
    source_sha256: String,
    toolchain_sha256: String,
    lock_sha256: String,
    files: BTreeMap<String, String>,
}

fn present(path: &Path) -> Result<bool, String> {
    match fs::symlink_metadata(path) {
        Ok(_) => Ok(true),
        Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(false),
        Err(e) => Err(format!("inspect {}: {e}", path.display())),
    }
}

fn file(root: &Path, name: &str) -> Result<File, String> {
    let path = root.join(name);
    let mut part = path.as_path();
    while part != root {
        let attrs = fs::symlink_metadata(part).map_err(|e| format!("G31 missing {name}: {e}"))?;
        if attrs.is_symlink() || (part == path && (!attrs.is_file() || attrs.len() == 0)) {
            return Err(format!("invalid G31 file {name}"));
        }
        part = part.parent().ok_or("invalid runtime path")?;
    }
    File::open(&path).map_err(|e| format!("open {name}: {e}"))
}

fn read(root: &Path, name: &str) -> Result<Vec<u8>, String> {
    let mut bytes = Vec::new();
    let mut input = file(root, name)?.take(1_048_577);
    input
        .read_to_end(&mut bytes)
        .map_err(|e| format!("read {name}: {e}"))?;
    if bytes.len() > 1_048_576 {
        return Err(format!("oversized {name}"));
    }
    Ok(bytes)
}

fn valid_hash(text: &str) -> bool {
    text.len() == 64
        && text
            .bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}

/// The OS pins the archive and graphics manifest when it builds Runtime 1.
/// PM checks the mounted generation and every graphics payload again before
/// executing any program from it. A partial install is never a Mesa runtime.
pub fn generation(root: &Path) -> Result<Option<String>, String> {
    if !present(&root.join(MANIFEST))? {
        for name in REQUIRED.into_iter().filter(|n| *n != "lib/libgbm.so.1") {
            if present(&root.join(name))? {
                return Err(format!("G31 payload {name} without {MANIFEST}"));
            }
        }
        return Ok(None);
    }
    let manifest = read(root, MANIFEST)?;
    let record: Manifest =
        serde_json::from_slice(&manifest).map_err(|e| format!("invalid G31 manifest: {e}"))?;
    if record.schema != 1
        || record.qualification != "development"
        || record.target != "aarch64-unknown-linux-gnu"
        || ![
            record.source_sha256,
            record.toolchain_sha256,
            record.lock_sha256,
        ]
        .iter()
        .all(|s| valid_hash(s))
        || record
            .files
            .keys()
            .filter(|k| k.starts_with("runtime/"))
            .count()
            != REQUIRED.len()
    {
        return Err("unsupported G31 graphics manifest".into());
    }
    for name in REQUIRED {
        let mut sha = Sha256::new();
        let mut input = file(root, name)?;
        if name.starts_with("lib/") {
            let mut header = [0u8; 20];
            input
                .read_exact(&mut header)
                .map_err(|e| format!("read ELF {name}: {e}"))?;
            if &header[..6] != b"\x7fELF\x02\x01" || header[16..] != [3, 0, 183, 0] {
                return Err(format!("G31 requires an AArch64 shared library: {name}"));
            }
            sha.update(header);
        }
        io::copy(&mut input, &mut sha).map_err(|e| format!("hash {name}: {e}"))?;
        if record.files.get(&format!("runtime/{name}")) != Some(&format!("{:x}", sha.finalize())) {
            return Err(format!("G31 generation mismatch: {name}"));
        }
    }
    for (name, expected) in [
        (EGL, serde_json::json!({"library_path":"libEGL_g31.so.0"})),
        (
            ICD,
            serde_json::json!({"library_path":"../../../lib/libvulkan_g31.so","api_version":"1.0.0"}),
        ),
    ] {
        let value: serde_json::Value =
            serde_json::from_slice(&read(root, name)?).map_err(|e| format!("{name}: {e}"))?;
        if value != serde_json::json!({"file_format_version":"1.0.0","ICD":expected}) {
            return Err(format!("invalid loader path in {name}"));
        }
    }
    for name in [
        "lib/libEGL_mesa.so.0",
        "lib/libGLX_mesa.so.0",
        "lib/libGLX_g31.so.0",
        "lib/libvulkan_panfrost.so",
        "lib/libvulkan_lvp.so",
        "lib/gbm/dri_gbm.so",
        "lib/dri/panfrost_dri.so",
        "lib/dri/swrast_dri.so",
        "share/glvnd/egl_vendor.d/50_mesa.json",
        "share/vulkan/icd.d/panfrost_icd.json",
        "share/vulkan/icd.d/lvp_icd.json",
    ] {
        if present(&root.join(name))? {
            return Err(format!("mixed G31 and legacy graphics payload: {name}"));
        }
    }
    Ok(Some(format!("{:x}", Sha256::digest(&manifest))))
}

fn probe(root: &Path, entry: &str, args: &[&str], env: &Env) -> Option<String> {
    let binary = format!("bin/{entry}");
    // Reject a redirected bin directory as well as a symlinked helper.
    file(root, &binary).ok()?;
    let mut child = Command::new(root.join(binary))
        .args(args)
        .env_clear()
        .envs(env)
        .env_remove("LD_PRELOAD")
        .env("LD_LIBRARY_PATH", format!("{ROOT}/lib"))
        .stdin(Stdio::null())
        .stderr(Stdio::null())
        .stdout(Stdio::piped())
        .spawn()
        .ok()?;
    let start = Instant::now();
    loop {
        match child.try_wait() {
            Ok(Some(status)) if status.success() => break,
            Ok(Some(_)) => return None,
            Ok(None) if start.elapsed() < Duration::from_secs(5) => {
                std::thread::sleep(Duration::from_millis(5))
            }
            _ => {
                let _ = child.kill();
                let _ = child.wait();
                return None;
            }
        }
    }
    let pipe = child.stdout.take()?;
    #[cfg(target_os = "linux")]
    {
        // The direct child has exited. Never hang if a failed helper left
        // a descendant holding the write side open.
        let fd = pipe.as_raw_fd();
        // SAFETY: pipe owns this fd until after the bounded read.
        let flags = unsafe { libc::fcntl(fd, libc::F_GETFL) };
        if flags < 0 || unsafe { libc::fcntl(fd, libc::F_SETFL, flags | libc::O_NONBLOCK) } < 0 {
            return None;
        }
    }
    let mut text = String::new();
    pipe.take(16_385).read_to_string(&mut text).ok()?;
    (text.len() <= 16_384).then_some(text)
}

fn vulkan(report: &str, g31: bool) -> bool {
    if (report.contains("llvmpipe") || report.contains("diagnostic")) && g31 {
        return false;
    }
    if g31 {
        return report
            .lines()
            .any(|line| line == "G31 compute readback: ok");
    }
    // Legacy gizlet-vk-info may also list a CPU ICD. Require a hardware
    // device with swapchain support on the very same enumerated index.
    report.lines().any(|line| line.starts_with("vulkan: ok ("))
        && report.lines().any(|line| {
            let Some((index, kind)) = line.strip_prefix("type[").and_then(|v| v.split_once("]: "))
            else {
                return false;
            };
            matches!(kind, "integrated-gpu" | "discrete-gpu")
                && index.parse::<u32>().is_ok()
                && report
                    .lines()
                    .any(|line| line == format!("swapchain[{index}]: yes"))
        })
}

fn gles(report: &str) -> bool {
    !report.contains("diagnostic")
        && report
            .lines()
            .any(|line| line == "renderer: Mali-G31 (Gizlet G31)")
        && report.lines().any(|line| line == "G31 render readback: ok")
}

pub fn configure(root: &Path, cfg: &RunConfig, env: &mut Env) -> Result<(), String> {
    let generation = generation(root)?;
    let g31 = generation.is_some();
    env.insert(
        "__EGL_VENDOR_LIBRARY_DIRS".into(),
        format!("{ROOT}/share/glvnd/egl_vendor.d"),
    );
    if let Some(hash) = generation {
        // tmpfs /tmp belongs to this particular PM invocation. Source/toolchain
        // identity is folded into the manifest digest, and ports never share it.
        env.insert(
            "XDG_CACHE_HOME".into(),
            format!("/tmp/pm-cache/g31/{hash}/{}", cfg.game_name),
        );
        env.insert("GIZLET_PM_GRAPHICS".into(), "g31".into());
        env.insert("GIZLET_PM_GRAPHICS_ID".into(), hash);
        env.insert(
            "LD_LIBRARY_PATH".into(),
            format!("{ROOT}/lib:/opt/tools/PortMaster/libs:/opt/tools/PortMaster/libs.aarch64"),
        );
        let diagnostic = &cfg.env.graphics;
        if !diagnostic.contains_key("__EGL_VENDOR_LIBRARY_DIRS") {
            env.insert(
                "__EGL_VENDOR_LIBRARY_FILENAMES".into(),
                format!("{ROOT}/{EGL}"),
            );
        }
        if !diagnostic.contains_key("VK_ICD_FILENAMES") {
            env.insert("VK_DRIVER_FILES".into(), format!("{ROOT}/{ICD}"));
        }
        if !diagnostic.is_empty() {
            env.extend(diagnostic.clone());
            eprintln!(
                "pm: diagnostic graphics overrides excluded from qualification: {:?}",
                diagnostic.keys().collect::<Vec<_>>()
            );
        }
    } else {
        env.insert("GIZLET_PM_GRAPHICS".into(), "mesa".into());
        env.insert("LIBGL_DRIVERS_PATH".into(), format!("{ROOT}/lib/dri"));
        env.insert("GBM_BACKENDS_PATH".into(), format!("{ROOT}/lib/gbm"));
        env.insert("MESA_SHADER_CACHE_DIR".into(), "/tmp/pm-cache/mesa".into());
        env.insert("VK_DRIVER_FILES".into(),format!("{ROOT}/share/vulkan/icd.d/panfrost_icd.json:{ROOT}/share/vulkan/icd.d/lvp_icd.json"));
    }
    #[cfg(target_os = "linux")]
    if let Some(cache) = env.get("XDG_CACHE_HOME") {
        fs::create_dir_all(cache)
            .and_then(|_| fs::set_permissions(cache, fs::Permissions::from_mode(0o700)))
            .map_err(|e| format!("create private graphics cache: {e}"))?;
    }
    if g31 && !cfg.env.graphics.is_empty() {
        return Ok(());
    }
    let args = if g31 { &["--g31-compute"][..] } else { &[] };
    if probe(root, "gizlet-vk-info", args, env).is_some_and(|s| vulkan(&s, g31)) {
        env.insert("GIZLET_PM_VULKAN".into(), "1".into());
    }
    if g31 && probe(root, "gizlet-gl-info", &["--g31-render"], env).is_some_and(|s| gles(&s)) {
        env.insert("GIZLET_PM_GLES".into(), "1".into());
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::symlink;
    use std::sync::atomic::{AtomicUsize, Ordering};
    struct Fixture(std::path::PathBuf);
    impl Fixture {
        fn new() -> Self {
            static NEXT: AtomicUsize = AtomicUsize::new(0);
            let dir = std::env::temp_dir().join(format!(
                "pm-g31-{}-{}",
                std::process::id(),
                NEXT.fetch_add(1, Ordering::Relaxed)
            ));
            fs::create_dir(&dir).unwrap();
            Self(dir)
        }
        fn put(&self, file: &str, bytes: &[u8]) {
            let target = self.0.join(file);
            fs::create_dir_all(target.parent().unwrap()).unwrap();
            fs::write(target, bytes).unwrap();
        }
        fn complete(&self) {
            for name in REQUIRED {
                let data:&[u8]=match name{
                    EGL=>br#"{"file_format_version":"1.0.0","ICD":{"library_path":"libEGL_g31.so.0"}}"#,
                    ICD=>br#"{"file_format_version":"1.0.0","ICD":{"library_path":"../../../lib/libvulkan_g31.so","api_version":"1.0.0"}}"#,
                    "share/doc/g31/NOTICE"=>b"Test data only",
                    _=>b"\x7fELF\x02\x01\0\0\0\0\0\0\0\0\0\0\x03\0\xb7\0",
                };
                self.put(name, data);
            }
            self.seal();
        }
        fn seal(&self) {
            let mut files = BTreeMap::new();
            for name in REQUIRED {
                let hash = Sha256::digest(fs::read(self.0.join(name)).unwrap());
                files.insert(format!("runtime/{name}"), format!("{hash:x}"));
            }
            let document = serde_json::json!({"schema":1,"qualification":"development",
                "target":"aarch64-unknown-linux-gnu","source_sha256":"1".repeat(64),
                "toolchain_sha256":"2".repeat(64),"lock_sha256":"3".repeat(64),"files":files});
            self.put(MANIFEST, &serde_json::to_vec(&document).unwrap());
        }
    }
    impl Drop for Fixture {
        fn drop(&mut self) {
            fs::remove_dir_all(&self.0).unwrap();
        }
    }

    #[test]
    fn validates_every_g31_payload_before_startup() {
        let f = Fixture::new();
        assert_eq!(generation(&f.0).unwrap(), None);
        f.put(ICD, b"{}");
        assert!(generation(&f.0).is_err());
        f.complete();
        let id = generation(&f.0).unwrap().unwrap();
        assert_eq!(
            id,
            format!(
                "{:x}",
                Sha256::digest(fs::read(f.0.join(MANIFEST)).unwrap())
            )
        );
        for name in REQUIRED {
            let path = f.0.join(name);
            let good = fs::read(&path).unwrap();
            fs::remove_file(&path).unwrap();
            assert!(generation(&f.0).is_err(), "missing {name}");
            f.put(name, b"corrupt");
            assert!(generation(&f.0).is_err(), "changed {name}");
            f.put(name, &good);
        }
        f.put("lib/libGLX_mesa.so.0", b"mesa");
        assert!(generation(&f.0).unwrap_err().contains("mixed"));
    }

    #[test]
    fn foreign_paths_wrong_elf_and_symlink_aliases_fail_even_with_matching_digests() {
        let f = Fixture::new();
        f.complete();
        f.put(ICD,br#"{"file_format_version":"1.0.0","ICD":{"library_path":"/host/libvulkan_g31.so","api_version":"1.0.0"}}"#);
        f.seal();
        assert!(generation(&f.0).unwrap_err().contains("loader path"));
        f.complete();
        f.put("lib/libgbm.so.1", &[0; 32]);
        f.seal();
        assert!(generation(&f.0).unwrap_err().contains("AArch64"));
        f.complete();
        fs::remove_file(f.0.join("lib/libgbm.so.1")).unwrap();
        symlink("libg31_core.so.1", f.0.join("lib/libgbm.so.1")).unwrap();
        assert!(generation(&f.0).is_err());
    }

    #[test]
    fn gles_requires_qualified_readback_and_g31_renderer() {
        let render = "renderer: Mali-G31 (Gizlet G31)";
        assert!(gles(&format!("{render}\nG31 render readback: ok\n")));
        assert!(!gles(&format!("{render}\nrender: ok (64 128 191)")));
        assert!(!gles(&format!(
            "{render}\nG31 diagnostic render readback: ok"
        )));
        assert!(!gles(
            "renderer: Mali-G31 (Panfrost)\nG31 render readback: ok"
        ));
        assert!(!gles(&format!("{render}\nG31 render readback: ok?")));
    }

    #[test]
    fn probes_require_hardware_and_do_not_mix_device_indices() {
        assert!(!vulkan(
            "type[0]: cpu\nswapchain[0]: yes\nvulkan: ok (1)",
            false
        ));
        assert!(!vulkan(
            "type[0]: integrated-gpu\nswapchain[1]: yes\nvulkan: ok (2)",
            false
        ));
        let mesa = "type[0]: cpu\ntype[1]: integrated-gpu\nswapchain[1]: yes\nvulkan: ok (2)";
        assert!(vulkan(mesa, false));
        assert!(!vulkan(mesa, true));
        assert!(!vulkan("G31 diagnostic compute readback: ok", true));
        assert!(!vulkan("G31 compute readback: ok but skipped", true));
        assert!(!vulkan("llvmpipe\nG31 compute readback: ok", true));
        assert!(vulkan("G31 compute readback: ok\n", true));
    }

    #[test]
    fn diagnostics_map_only_explicit_namespace_inputs() {
        let root = Path::new("/renamed/runtime");
        let mut input = HashMap::from([
            ("LD_PRELOAD".into(), "/host.so".into()),
            (
                "VK_DRIVER_FILES".into(),
                "/renamed/runtime/a:/pm/save/b".into(),
            ),
            ("G31_RENDER_NODE".into(), "/dev/dri/renderD130".into()),
        ]);
        assert!(diagnostic_settings(&input, root).unwrap().is_empty());
        input.insert("G31_DIAGNOSTIC".into(), "1".into());
        let out = diagnostic_settings(&input, root).unwrap();
        assert_eq!(out["VK_DRIVER_FILES"], format!("{ROOT}/a:/pm/save/b"));
        assert!(!out.contains_key("LD_PRELOAD"));
        for bad in [
            "/outside",
            "../bad",
            "/pm/save/../bad",
            "/pm/save/x:",
            "/renamed/runtime2/a",
        ] {
            input.insert("VK_DRIVER_FILES".into(), bad.into());
            assert!(diagnostic_settings(&input, root).is_err());
        }
    }
}
