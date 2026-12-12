//! Pure runtime layout, OverlayFS option escaping, mountinfo parsing, and environment construction.
#![cfg_attr(not(target_os = "linux"), allow(dead_code))]

use crate::cli::RunConfig;
use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

pub const CONTAINER_RUNTIME_1: &str = "/data/device/runtime/1";
pub const CONTAINER_CONTROLFOLDER: &str = "/opt/tools/PortMaster";
pub const CONTAINER_RUNTIMES_DIR: &str = "/run/pm/runtimes";
pub const CONTAINER_PM_LIBS_DIR: &str = "/opt/tools/PortMaster/libs";
pub const CONTAINER_SAVE_DIR: &str = "/pm/save";
pub const CONTAINER_HOME_DIR: &str = "/home/pm";
pub const CONTAINER_COW_PRELOAD: &str = "/usr/lib/libpm_cow.so";

/// Host VFS mount attributes parsed from `/proc/self/mountinfo`.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct VfsMountFlags {
    pub ro: bool,
    pub nosuid: bool,
    pub nodev: bool,
    pub noexec: bool,
    pub noatime: bool,
    pub nodiratime: bool,
    pub relatime: bool,
    pub nosymfollow: bool,
}

/// Returns true when `/proc/self/uid_map` describes the initial user namespace.
pub fn is_initial_uid_map(map: &str) -> bool {
    map.split_whitespace().collect::<Vec<_>>() == ["0", "0", "4294967295"]
}

/// Formats a single-ID user/group namespace map entry mapping container ID 0 to `host_id`.
pub fn format_id_map(host_id: u32) -> String {
    format!("0 {host_id} 1\n")
}

/// Escapes a path for Linux `overlay` mount options (`\`, `,`, `:`).
pub fn escape_overlay_opt(path: &Path) -> Result<String, String> {
    let text = path
        .to_str()
        .ok_or_else(|| format!("non-UTF-8 path in overlay option: {}", path.display()))?;
    let mut out = String::with_capacity(text.len());
    for ch in text.chars() {
        if matches!(ch, '\\' | ',' | ':') {
            out.push('\\');
        }
        out.push(ch);
    }
    Ok(out)
}

/// Builds the OverlayFS mount option string `lowerdir=...,upperdir=...,workdir=...[,userxattr]`.
pub fn build_overlay_options(
    lowers: &[&Path],
    upper: &Path,
    work: &Path,
    userxattr: bool,
) -> Result<String, String> {
    if lowers.is_empty() {
        return Err("overlay mount requires at least one lowerdir".into());
    }
    let mut escaped_lowers = Vec::with_capacity(lowers.len());
    for lower in lowers {
        escaped_lowers.push(escape_overlay_opt(lower)?);
    }
    let mut opts = format!(
        "lowerdir={},upperdir={},workdir={}",
        escaped_lowers.join(":"),
        escape_overlay_opt(upper)?,
        escape_overlay_opt(work)?
    );
    if userxattr {
        opts.push_str(",userxattr");
    }
    Ok(opts)
}

/// Returns true when a runtime `mount_name` represents a SquashFS image that scripts check with `[ -f ]`.
pub fn is_image_mount_name(name: &str) -> bool {
    let lower = name.to_ascii_lowercase();
    lower.ends_with(".squashfs")
        || lower.ends_with(".sqfs")
        || lower.ends_with(".squash")
        || lower.ends_with(".img")
}

/// Container-side `$GAMEDIR` path (`/pm/ports/<game_name>`).
pub fn container_gamedir(game_name: &str) -> String {
    format!("/pm/ports/{game_name}")
}

/// Container-side entry script path (`/pm/ports/<game_name>/<entry>`).
pub fn container_entry(game_name: &str, entry_relpath: &str) -> String {
    format!("/pm/ports/{game_name}/{entry_relpath}")
}

/// Default `LD_LIBRARY_PATH` inside the container, prioritizing Runtime 1 before PortMaster libs and gl4es.
pub fn default_ld_library_path() -> String {
    format!(
        "{CONTAINER_RUNTIME_1}/lib:{CONTAINER_PM_LIBS_DIR}:{CONTAINER_CONTROLFOLDER}/libs.aarch64:/usr/lib/gl4es"
    )
}

/// Builds the sanitized environment variables passed to `/bin/bash` inside the container.
pub fn build_container_env(
    cfg: &RunConfig,
    has_fonts: bool,
    has_input_config: bool,
    cow_preload: bool,
) -> BTreeMap<String, String> {
    let gamedir = container_gamedir(&cfg.game_name);
    let mut env = BTreeMap::new();
    env.insert(
        "PATH".into(),
        "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin".into(),
    );
    env.insert("TERM".into(), "linux".into());
    env.insert("LANG".into(), "C.UTF-8".into());
    env.insert("controlfolder".into(), CONTAINER_CONTROLFOLDER.into());
    env.insert("GAMEDIR".into(), gamedir);
    env.insert("GIZLET_SAVE_DIR".into(), CONTAINER_SAVE_DIR.into());
    env.insert("GIZLET_RUNTIME_1".into(), CONTAINER_RUNTIME_1.into());
    env.insert("HOME".into(), CONTAINER_HOME_DIR.into());
    env.insert(
        "XDG_CONFIG_HOME".into(),
        format!("{CONTAINER_HOME_DIR}/.config"),
    );
    env.insert(
        "XDG_DATA_HOME".into(),
        format!("{CONTAINER_HOME_DIR}/.local/share"),
    );
    env.insert(
        "XDG_STATE_HOME".into(),
        format!("{CONTAINER_HOME_DIR}/.local/state"),
    );
    env.insert("XDG_CACHE_HOME".into(), "/tmp/pm-cache".into());
    env.insert("MESA_SHADER_CACHE_DIR".into(), "/tmp/pm-cache/mesa".into());
    env.insert(
        "GST_REGISTRY_1_0".into(),
        "/tmp/pm-cache/gstreamer-1.0/registry.bin".into(),
    );
    env.insert("GST_REGISTRY_FORK".into(), "no".into());
    env.insert("LD_LIBRARY_PATH".into(), default_ld_library_path());
    env.insert(
        "__EGL_VENDOR_LIBRARY_DIRS".into(),
        format!("{CONTAINER_RUNTIME_1}/share/glvnd/egl_vendor.d"),
    );
    env.insert(
        "LIBGL_DRIVERS_PATH".into(),
        format!("{CONTAINER_RUNTIME_1}/lib/dri"),
    );
    env.insert(
        "GBM_BACKENDS_PATH".into(),
        format!("{CONTAINER_RUNTIME_1}/lib/gbm"),
    );
    env.insert(
        "VK_DRIVER_FILES".into(),
        format!(
            "{CONTAINER_RUNTIME_1}/share/vulkan/icd.d/panfrost_icd.json:{CONTAINER_RUNTIME_1}/share/vulkan/icd.d/lvp_icd.json"
        ),
    );
    env.insert(
        "OPENSSL_MODULES".into(),
        format!("{CONTAINER_RUNTIME_1}/lib/ossl-modules"),
    );
    env.insert(
        "ALSA_CONFIG_DIR".into(),
        format!("{CONTAINER_RUNTIME_1}/share/alsa"),
    );
    env.insert(
        "ALSA_CONFIG_PATH".into(),
        format!("{CONTAINER_RUNTIME_1}/share/alsa/alsa.conf"),
    );
    env.insert(
        "GIO_MODULE_DIR".into(),
        format!("{CONTAINER_RUNTIME_1}/lib/gio/modules"),
    );
    env.insert(
        "GST_PLUGIN_SYSTEM_PATH_1_0".into(),
        format!("{CONTAINER_RUNTIME_1}/lib/gstreamer-1.0"),
    );
    if has_fonts {
        env.insert(
            "GIZLET_FONT_DIR".into(),
            format!("{CONTAINER_RUNTIME_1}/share/fonts"),
        );
    }
    if has_input_config {
        env.insert(
            "GIZLET_INPUT_CONFIG".into(),
            "/run/pm/gizlet-input-config.json".into(),
        );
    }
    if cow_preload {
        env.insert("LD_PRELOAD".into(), CONTAINER_COW_PRELOAD.into());
    }
    if let Some(id) = &cfg.env.app_id {
        env.insert("GIZLET_APP_ID".into(), id.clone());
    }
    if let Some(app_dir) = &cfg.env.app_dir {
        env.insert("GIZLET_APP_DIR".into(), app_dir.display().to_string());
    }
    if let Some(lang) = &cfg.env.lang {
        env.insert("GIZLET_LANG".into(), lang.clone());
    }
    if let Some(swap_ab) = &cfg.env.swap_ab {
        env.insert("GIZLET_SWAP_AB".into(), swap_ab.clone());
    }
    if let Some(broker) = &cfg.env.broker {
        env.insert("GIZLET_BROKER".into(), broker.display().to_string());
    }
    if let Some(uinput_sock) = &cfg.env.uinput_sock {
        env.insert(
            "GIZLET_UINPUT_SOCK".into(),
            uinput_sock.display().to_string(),
        );
    }
    if let Some(drv) = &cfg.env.sdl_videodriver {
        env.insert("SDL_VIDEODRIVER".into(), drv.clone());
    }
    env.insert(
        "SDL_AUDIODRIVER".into(),
        cfg.env
            .sdl_audiodriver
            .clone()
            .unwrap_or_else(|| "alsa".into()),
    );
    env
}

/// Planned bind mount of a host Unix socket at the matching path inside the container.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SocketBindMount {
    pub host_path: PathBuf,
    pub container_target: PathBuf,
}

/// Validates a host Unix socket path and computes its container staging target.
pub fn plan_socket_bind_mount(
    host_path: &Path,
    staging_root: &Path,
) -> Result<SocketBindMount, String> {
    use std::path::Component;

    let raw = host_path
        .to_str()
        .ok_or_else(|| format!("non-UTF-8 socket path: {}", host_path.display()))?;
    if !raw.starts_with('/') || raw == "/" {
        return Err(format!(
            "socket path must be an absolute non-root path: {}",
            host_path.display()
        ));
    }
    for seg in raw[1..].split('/') {
        if seg.is_empty() || seg == "." || seg == ".." || seg.contains('\0') {
            return Err(format!(
                "socket path contains unsafe segment: {}",
                host_path.display()
            ));
        }
    }
    let mut components = host_path.components();
    if components.next() != Some(Component::RootDir) {
        return Err(format!(
            "socket path must be absolute: {}",
            host_path.display()
        ));
    }
    let mut rel = PathBuf::new();
    for comp in components {
        match comp {
            Component::Normal(seg) => rel.push(seg),
            Component::CurDir
            | Component::ParentDir
            | Component::RootDir
            | Component::Prefix(_) => {
                return Err(format!(
                    "socket path contains unsafe component: {}",
                    host_path.display()
                ));
            }
        }
    }
    if rel.as_os_str().is_empty() {
        return Err("socket path must not be '/'".into());
    }
    Ok(SocketBindMount {
        host_path: host_path.to_path_buf(),
        container_target: staging_root.join(rel),
    })
}

/// Builds the deduplicated bind-mount plan for host Unix sockets forwarded into the container
/// (`GIZLET_BROKER` and `GIZLET_UINPUT_SOCK`).
pub fn plan_host_socket_binds(
    cfg: &RunConfig,
    staging_root: &Path,
) -> Result<Vec<SocketBindMount>, String> {
    let mut mounts: Vec<SocketBindMount> = Vec::new();
    for path in [cfg.env.broker.as_deref(), cfg.env.uinput_sock.as_deref()]
        .into_iter()
        .flatten()
    {
        let plan = plan_socket_bind_mount(path, staging_root)?;
        if !mounts
            .iter()
            .any(|m| m.container_target == plan.container_target)
        {
            mounts.push(plan);
        }
    }
    Ok(mounts)
}

/// Unescapes mountinfo octal sequences (`\040`, `\011`, `\012`, `\134`).
pub fn unescape_mountinfo_path(raw: &str) -> String {
    let bytes = raw.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'\\' && i + 3 < bytes.len() {
            let d0 = bytes[i + 1];
            let d1 = bytes[i + 2];
            let d2 = bytes[i + 3];
            if (b'0'..=b'3').contains(&d0)
                && (b'0'..=b'7').contains(&d1)
                && (b'0'..=b'7').contains(&d2)
            {
                let val = ((d0 - b'0') << 6) | ((d1 - b'0') << 3) | (d2 - b'0');
                out.push(val);
                i += 4;
                continue;
            }
        }
        out.push(bytes[i]);
        i += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}

/// Parses `/proc/self/mountinfo` and returns mount targets at or beneath `root` (deepest first),
/// together with each mount's existing restrictive VFS flags (`nosuid`, `nodev`, `noexec`, `nosymfollow`).
pub fn collect_mount_subtree(mountinfo: &str, root: &Path) -> Vec<(PathBuf, VfsMountFlags)> {
    let root_str = root.to_string_lossy();
    let mut matches = Vec::new();
    for line in mountinfo.lines() {
        let mut fields = line.split(' ');
        let Some(_id) = fields.next() else { continue };
        let Some(_parent) = fields.next() else {
            continue;
        };
        let Some(_dev) = fields.next() else { continue };
        let Some(_fs_root) = fields.next() else {
            continue;
        };
        let Some(target_raw) = fields.next() else {
            continue;
        };
        let Some(opts_raw) = fields.next() else {
            continue;
        };
        let target = unescape_mountinfo_path(target_raw);
        let under_root =
            target == root_str || (root_str != "/" && target.starts_with(&format!("{root_str}/")));
        if !under_root {
            continue;
        }
        let mut flags = VfsMountFlags::default();
        for opt in opts_raw.split(',') {
            match opt {
                "ro" => flags.ro = true,
                "nosuid" => flags.nosuid = true,
                "nodev" => flags.nodev = true,
                "noexec" => flags.noexec = true,
                "noatime" => flags.noatime = true,
                "nodiratime" => flags.nodiratime = true,
                "relatime" => flags.relatime = true,
                "nosymfollow" => flags.nosymfollow = true,
                _ => {}
            }
        }
        matches.push((PathBuf::from(target), flags));
    }
    matches
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::cli::{env_config_from_map, parse_args, Command};
    use std::collections::HashMap;

    #[test]
    fn overlay_option_escaping_handles_colons_commas_and_backslashes() {
        let lower = Path::new("/tmp/a:b,c\\d");
        let lower2 = Path::new("/data/port");
        let upper = Path::new("/save/upper");
        let work = Path::new("/save/work");
        let opts = build_overlay_options(&[lower], upper, work, false).unwrap();
        assert_eq!(
            opts,
            "lowerdir=/tmp/a\\:b\\,c\\\\d,upperdir=/save/upper,workdir=/save/work"
        );
        let userns_opts = build_overlay_options(&[lower, lower2], upper, work, true).unwrap();
        assert_eq!(
            userns_opts,
            "lowerdir=/tmp/a\\:b\\,c\\\\d:/data/port,upperdir=/save/upper,workdir=/save/work,userxattr"
        );
        assert!(build_overlay_options(&[], upper, work, false).is_err());
    }

    #[test]
    fn uid_map_helpers_format_and_classify_maps() {
        assert_eq!(format_id_map(20000), "0 20000 1\n");
        assert!(is_initial_uid_map("         0          0 4294967295\n"));
        assert!(!is_initial_uid_map("         0      20000          1\n"));
        assert!(!is_initial_uid_map(""));
    }

    #[test]
    fn classifies_squashfs_and_directory_mount_names() {
        assert!(is_image_mount_name("frt_3.5.2.squashfs"));
        assert!(is_image_mount_name("weston.SQFS"));
        assert!(!is_image_mount_name("godot-runtime"));
    }

    #[test]
    fn container_env_has_expected_portmaster_and_runtime_1_vars() {
        let mut map = HashMap::new();
        map.insert("GIZLET_APP_ID".into(), "io.pm.celeste".into());
        map.insert("GIZLET_APP_DIR".into(), "/data/apps/io.pm.celeste".into());
        map.insert("GIZLET_LANG".into(), "zh-CN".into());
        map.insert("GIZLET_SWAP_AB".into(), "1".into());
        map.insert(
            "GIZLET_BROKER".into(),
            "/run/gizlet/broker/0123456789abcdef.sock".into(),
        );
        map.insert(
            "GIZLET_UINPUT_SOCK".into(),
            "/run/gizlet/uinput/0123456789abcdef.sock".into(),
        );
        let env_cfg = env_config_from_map(&map).unwrap();
        let Command::Run(cfg) = parse_args(
            &[
                "run".into(),
                "--dir=/data/apps/io.pm.celeste".into(),
                "--entry=Celeste.sh".into(),
                "--save=/data/saves/celeste".into(),
            ],
            env_cfg,
        )
        .unwrap() else {
            panic!("expected Run");
        };

        let env = build_container_env(&cfg, true, true, false);
        assert_eq!(env.get("controlfolder").unwrap(), "/opt/tools/PortMaster");
        assert_eq!(env.get("GAMEDIR").unwrap(), "/pm/ports/io.pm.celeste");
        assert_eq!(env.get("GIZLET_SAVE_DIR").unwrap(), "/pm/save");
        assert_eq!(
            env.get("GIZLET_RUNTIME_1").unwrap(),
            "/data/device/runtime/1"
        );
        assert_eq!(
            env.get("GIZLET_FONT_DIR").unwrap(),
            "/data/device/runtime/1/share/fonts"
        );
        assert_eq!(
            env.get("GIZLET_INPUT_CONFIG").unwrap(),
            "/run/pm/gizlet-input-config.json"
        );
        assert_eq!(env.get("GIZLET_SWAP_AB").unwrap(), "1");
        assert_eq!(
            env.get("GIZLET_BROKER").unwrap(),
            "/run/gizlet/broker/0123456789abcdef.sock"
        );
        assert_eq!(
            env.get("GIZLET_UINPUT_SOCK").unwrap(),
            "/run/gizlet/uinput/0123456789abcdef.sock"
        );
        assert!(!env.contains_key("LD_PRELOAD"));
        assert!(env
            .get("LD_LIBRARY_PATH")
            .unwrap()
            .starts_with("/data/device/runtime/1/lib:/opt/tools/PortMaster/libs"));

        let userns_env = build_container_env(&cfg, true, true, true);
        assert_eq!(userns_env.get("LD_PRELOAD").unwrap(), CONTAINER_COW_PRELOAD);
    }

    #[test]
    fn container_paths_and_library_path_match_contract() {
        assert_eq!(container_gamedir("celeste"), "/pm/ports/celeste");
        assert_eq!(
            container_entry("celeste", "bin/Celeste.sh"),
            "/pm/ports/celeste/bin/Celeste.sh"
        );
        assert_eq!(
            default_ld_library_path(),
            "/data/device/runtime/1/lib:/opt/tools/PortMaster/libs:/opt/tools/PortMaster/libs.aarch64:/usr/lib/gl4es"
        );
    }

    #[test]
    fn mountinfo_parser_collects_submounts_and_preserves_flags() {
        let sample = "\
32 25 0:27 / /tmp/root/sys rw,nosuid,nodev,noexec,relatime shared:7 - sysfs sysfs rw\n\
33 32 0:28 / /tmp/root/sys/fs/cgroup rw,nosuid,nodev,noexec,nosymfollow - cgroup2 cgroup2 rw\n\
34 25 0:29 / /tmp/root/other\\040dir ro,nodev - tmpfs tmpfs ro\n\
35 25 0:30 / /tmp/root-sibling rw - tmpfs tmpfs rw\n";
        let found = collect_mount_subtree(sample, Path::new("/tmp/root"));
        assert_eq!(found.len(), 3);
        assert_eq!(
            found[0],
            (
                PathBuf::from("/tmp/root/sys"),
                VfsMountFlags {
                    ro: false,
                    nosuid: true,
                    nodev: true,
                    noexec: true,
                    noatime: false,
                    nodiratime: false,
                    relatime: true,
                    nosymfollow: false,
                }
            )
        );
        assert_eq!(
            found[1],
            (
                PathBuf::from("/tmp/root/sys/fs/cgroup"),
                VfsMountFlags {
                    ro: false,
                    nosuid: true,
                    nodev: true,
                    noexec: true,
                    noatime: false,
                    nodiratime: false,
                    relatime: false,
                    nosymfollow: true,
                }
            )
        );
        assert_eq!(found[2].0, PathBuf::from("/tmp/root/other dir"));
        assert!(found[2].1.ro);
    }

    #[test]
    fn host_socket_bind_plan_covers_broker_and_uinput_sock_and_rejects_unsafe_paths() {
        let mut map = HashMap::new();
        map.insert(
            "GIZLET_BROKER".into(),
            "/run/gizlet/broker/app.sock".into(),
        );
        map.insert(
            "GIZLET_UINPUT_SOCK".into(),
            "/run/gizlet/uinput/app.sock".into(),
        );
        let env_cfg = env_config_from_map(&map).unwrap();
        let Command::Run(cfg) = parse_args(
            &[
                "run".into(),
                "--dir=/data/apps/test".into(),
                "--entry=run.sh".into(),
                "--save=/data/saves/test".into(),
            ],
            env_cfg,
        )
        .unwrap() else {
            panic!("expected Run");
        };

        let staging = Path::new("/tmp/pm-session.42/root");
        let plan = plan_host_socket_binds(&cfg, staging).unwrap();
        assert_eq!(
            plan,
            vec![
                SocketBindMount {
                    host_path: PathBuf::from("/run/gizlet/broker/app.sock"),
                    container_target: PathBuf::from("/tmp/pm-session.42/root/run/gizlet/broker/app.sock"),
                },
                SocketBindMount {
                    host_path: PathBuf::from("/run/gizlet/uinput/app.sock"),
                    container_target: PathBuf::from("/tmp/pm-session.42/root/run/gizlet/uinput/app.sock"),
                },
            ]
        );

        // Deduplicates if both env vars reference the same socket path.
        let mut dup_cfg = (*cfg).clone();
        dup_cfg.env.uinput_sock = dup_cfg.env.broker.clone();
        let dedup_plan = plan_host_socket_binds(&dup_cfg, staging).unwrap();
        assert_eq!(dedup_plan.len(), 1);

        // Rejects relative, root, and traversal paths.
        assert!(plan_socket_bind_mount(Path::new("relative.sock"), staging).is_err());
        assert!(plan_socket_bind_mount(Path::new("/"), staging).is_err());
        assert!(plan_socket_bind_mount(Path::new("/run/../etc/passwd"), staging).is_err());
        assert!(plan_socket_bind_mount(Path::new("/run/./uinput.sock"), staging).is_err());
    }
}
