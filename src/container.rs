//! Linux namespace + OverlayFS container execution for `pm`.

#[cfg(not(target_os = "linux"))]
use crate::cli::RunConfig;

#[cfg(not(target_os = "linux"))]
pub fn run_container(_cfg: &RunConfig) -> Result<i32, String> {
    Err("pm run requires Linux namespaces and OverlayFS".into())
}

#[cfg(target_os = "linux")]
pub use linux::run_container;

#[cfg(target_os = "linux")]
mod linux {
    use crate::cli::{derive_port_aliases, is_safe_segment, RunConfig};
    use crate::runtime::{
        build_container_env, build_overlay_options, collect_mount_subtree, container_entry,
        container_gamedir, format_id_map, is_image_mount_name, is_initial_uid_map,
        plan_host_socket_binds, plan_socket_bind_mount, VfsMountFlags, CONTAINER_COW_PRELOAD,
        CONTAINER_PM_LIBS_DIR, CONTAINER_RUNTIMES_DIR, CONTAINER_RUNTIME_1,
    };
    use std::ffi::CString;
    use std::fs::{self, File};
    use std::io::{self, Write};
    use std::os::unix::ffi::OsStrExt;
    use std::os::unix::fs::{FileTypeExt, PermissionsExt};
    use std::path::{Path, PathBuf};
    use std::process::Command as ProcessCommand;
    use std::time::{Duration, Instant};

    const MS_NOSYMFOLLOW_FLAG: libc::c_ulong = 256;
    const USERNS_LOWER_MAX_FILE_BYTES: u64 = 4 * 1024 * 1024;
    const USERNS_LOWER_MAX_ALLOC_BYTES: u64 = 32 * 1024 * 1024;

    struct SignalMonitor {
        sfd: libc::c_int,
        orig_mask: libc::sigset_t,
    }

    impl SignalMonitor {
        fn install() -> Result<Self, String> {
            unsafe {
                let mut mask: libc::sigset_t = std::mem::zeroed();
                let mut orig_mask: libc::sigset_t = std::mem::zeroed();
                libc::sigemptyset(&mut mask);
                libc::sigaddset(&mut mask, libc::SIGTERM);
                libc::sigaddset(&mut mask, libc::SIGINT);
                libc::sigaddset(&mut mask, libc::SIGCHLD);
                if libc::sigprocmask(libc::SIG_BLOCK, &mask, &mut orig_mask) != 0 {
                    return Err(format!("sigprocmask: {}", io::Error::last_os_error()));
                }
                let sfd = libc::signalfd(-1, &mask, libc::SFD_CLOEXEC | libc::SFD_NONBLOCK);
                if sfd < 0 {
                    let err = io::Error::last_os_error();
                    let _ = libc::sigprocmask(libc::SIG_SETMASK, &orig_mask, std::ptr::null_mut());
                    return Err(format!("signalfd: {err}"));
                }
                Ok(Self { sfd, orig_mask })
            }
        }

        fn restore_in_child(&self) {
            unsafe {
                let _ = libc::close(self.sfd);
                let _ = libc::sigprocmask(libc::SIG_SETMASK, &self.orig_mask, std::ptr::null_mut());
            }
        }

        fn wait_event(&self, timeout_ms: i32) -> Result<Option<i32>, String> {
            let mut pfd = libc::pollfd {
                fd: self.sfd,
                events: libc::POLLIN,
                revents: 0,
            };
            let rc = unsafe { libc::poll(&mut pfd, 1, timeout_ms) };
            if rc < 0 {
                let err = io::Error::last_os_error();
                if err.raw_os_error() == Some(libc::EINTR) {
                    return Ok(None);
                }
                return Err(format!("poll(signalfd): {err}"));
            }
            if rc == 0 {
                return Ok(None);
            }
            let mut info: libc::signalfd_siginfo = unsafe { std::mem::zeroed() };
            let n = unsafe {
                libc::read(
                    self.sfd,
                    (&mut info as *mut libc::signalfd_siginfo).cast(),
                    std::mem::size_of::<libc::signalfd_siginfo>(),
                )
            };
            if n == std::mem::size_of::<libc::signalfd_siginfo>() as isize {
                Ok(Some(info.ssi_signo as i32))
            } else {
                Ok(None)
            }
        }
    }

    impl Drop for SignalMonitor {
        fn drop(&mut self) {
            unsafe {
                let _ = libc::close(self.sfd);
                let _ = libc::sigprocmask(libc::SIG_SETMASK, &self.orig_mask, std::ptr::null_mut());
            }
        }
    }

    fn cstr_path(p: &Path) -> Result<CString, String> {
        CString::new(p.as_os_str().as_bytes())
            .map_err(|_| format!("path contains interior NUL byte: {}", p.display()))
    }

    fn cstr_str(s: &str) -> Result<CString, String> {
        CString::new(s.as_bytes()).map_err(|_| format!("string contains interior NUL byte: {s:?}"))
    }

    enum MountError {
        Os { op: String, err: io::Error },
        Other(String),
    }

    impl MountError {
        fn is_permission(&self) -> bool {
            matches!(
                self,
                Self::Os { err, .. }
                    if matches!(err.raw_os_error(), Some(libc::EPERM | libc::EACCES))
            )
        }

        fn is_missing(&self) -> bool {
            matches!(
                self,
                Self::Os { err, .. } if err.raw_os_error() == Some(libc::ENOENT)
            )
        }

        fn into_string(self) -> String {
            match self {
                Self::Os { op, err } => format!("{op}: {err}"),
                Self::Other(msg) => msg,
            }
        }
    }

    impl From<String> for MountError {
        fn from(msg: String) -> Self {
            Self::Other(msg)
        }
    }

    fn mount_call_io(
        source: Option<&str>,
        target: &Path,
        fstype: Option<&str>,
        flags: libc::c_ulong,
        data: Option<&str>,
    ) -> Result<(), MountError> {
        let src_c = source.map(cstr_str).transpose()?;
        let tgt_c = cstr_path(target)?;
        let fs_c = fstype.map(cstr_str).transpose()?;
        let data_c = data.map(cstr_str).transpose()?;
        let rc = unsafe {
            libc::mount(
                src_c.as_ref().map_or(std::ptr::null(), |c| c.as_ptr()),
                tgt_c.as_ptr(),
                fs_c.as_ref().map_or(std::ptr::null(), |c| c.as_ptr()),
                flags,
                data_c
                    .as_ref()
                    .map_or(std::ptr::null(), |c| c.as_ptr().cast()),
            )
        };
        if rc != 0 {
            return Err(MountError::Os {
                op: format!(
                    "mount({:?} -> {})",
                    source.unwrap_or("none"),
                    target.display()
                ),
                err: io::Error::last_os_error(),
            });
        }
        Ok(())
    }

    fn mount_call(
        source: Option<&str>,
        target: &Path,
        fstype: Option<&str>,
        flags: libc::c_ulong,
        data: Option<&str>,
    ) -> Result<(), String> {
        mount_call_io(source, target, fstype, flags, data).map_err(MountError::into_string)
    }

    fn mount_bind_path_io(source: &Path, target: &Path, recursive: bool) -> Result<(), MountError> {
        let src_c = cstr_path(source)?;
        let tgt_c = cstr_path(target)?;
        let mut flags = libc::MS_BIND;
        if recursive {
            flags |= libc::MS_REC;
        }
        let rc = unsafe {
            libc::mount(
                src_c.as_ptr(),
                tgt_c.as_ptr(),
                std::ptr::null(),
                flags,
                std::ptr::null(),
            )
        };
        if rc != 0 {
            return Err(MountError::Os {
                op: format!("bind mount {} -> {}", source.display(), target.display()),
                err: io::Error::last_os_error(),
            });
        }
        Ok(())
    }

    fn mount_bind_path(source: &Path, target: &Path, recursive: bool) -> Result<(), String> {
        mount_bind_path_io(source, target, recursive).map_err(MountError::into_string)
    }

    fn vfs_flags_to_libc(f: VfsMountFlags) -> libc::c_ulong {
        let mut out = 0;
        if f.nosuid {
            out |= libc::MS_NOSUID;
        }
        if f.nodev {
            out |= libc::MS_NODEV;
        }
        if f.noexec {
            out |= libc::MS_NOEXEC;
        }
        if f.noatime {
            out |= libc::MS_NOATIME;
        }
        if f.nodiratime {
            out |= libc::MS_NODIRATIME;
        }
        if f.relatime {
            out |= libc::MS_RELATIME;
        }
        if f.nosymfollow {
            out |= MS_NOSYMFOLLOW_FLAG;
        }
        if !f.noatime && !f.relatime {
            out |= libc::MS_STRICTATIME;
        }
        out
    }

    fn remount_ro(
        target: &Path,
        extra_flags: libc::c_ulong,
        in_userns: bool,
        allow_target_eperm: bool,
    ) -> Result<(), String> {
        let mountinfo = fs::read_to_string("/proc/self/mountinfo")
            .map_err(|e| format!("read /proc/self/mountinfo: {e}"))?;
        let entries = collect_mount_subtree(&mountinfo, target);
        if entries.is_empty() {
            return match mount_call_io(
                None,
                target,
                None,
                libc::MS_REMOUNT | libc::MS_BIND | libc::MS_RDONLY | extra_flags,
                None,
            ) {
                Ok(()) => Ok(()),
                Err(err) if in_userns && allow_target_eperm && err.is_permission() => Ok(()),
                Err(err) => Err(err.into_string()),
            };
        }
        let mut seen = std::collections::BTreeMap::new();
        for (path, flags) in entries {
            seen.insert(path, flags);
        }
        for (path, flags) in seen.into_iter().rev() {
            let desired = libc::MS_REMOUNT
                | libc::MS_BIND
                | libc::MS_RDONLY
                | extra_flags
                | vfs_flags_to_libc(flags);
            if let Err(err) = mount_call_io(None, &path, None, desired, None) {
                if in_userns
                    && err.is_permission()
                    && (flags.ro || path != target || allow_target_eperm)
                {
                    continue;
                }
                return Err(err.into_string());
            }
        }
        Ok(())
    }

    fn bind_ro(
        source: &Path,
        target: &Path,
        extra_flags: libc::c_ulong,
        in_userns: bool,
    ) -> Result<(), String> {
        mount_bind_path(source, target, true)?;
        remount_ro(target, extra_flags, in_userns, false)
    }

    fn make_slave_rec(target: &Path) -> Result<(), String> {
        mount_call(None, target, None, libc::MS_REC | libc::MS_SLAVE, None)
    }

    fn find_host_executable(name: &str, preferred: &[&str]) -> Option<PathBuf> {
        for cand in preferred {
            let p = Path::new(cand);
            if p.is_file() {
                return Some(p.to_path_buf());
            }
        }
        let path_var = std::env::var_os("PATH")?;
        for dir in std::env::split_paths(&path_var) {
            let p = dir.join(name);
            if p.is_file() {
                return Some(p);
            }
        }
        None
    }

    fn find_host_gizlet() -> Option<PathBuf> {
        if let Some(path_var) = std::env::var_os("PATH") {
            for dir in std::env::split_paths(&path_var) {
                let p = dir.join("gizlet");
                if p.is_file() {
                    return Some(p);
                }
            }
        }
        find_host_executable("gizlet", &["/run/gizlet/bin/gizlet", "/usr/bin/gizlet"])
    }

    fn find_mounted_runner_root() -> Option<PathBuf> {
        let exe = fs::read_link("/proc/self/exe").ok()?;
        let bin_dir = exe.parent()?;
        [
            bin_dir.parent().map(Path::to_path_buf),
            bin_dir
                .parent()
                .and_then(|p| p.parent())
                .map(Path::to_path_buf),
        ]
        .into_iter()
        .flatten()
        .find(|cand| cand.join("opt/tools/PortMaster/control.txt").is_file())
        .and_then(|cand| fs::canonicalize(cand).ok())
    }

    fn find_runner_squashfs() -> Option<PathBuf> {
        let exe = fs::read_link("/proc/self/exe").ok()?;
        let bin_dir = exe.parent()?;
        [
            bin_dir.parent().map(|p| p.join("runtime.sqfs")),
            Some(bin_dir.join("runtime.sqfs")),
        ]
        .into_iter()
        .flatten()
        .find(|cand| cand.is_file())
    }

    fn resolve_host_gizlet_input(gizlet_bin: Option<&Path>) -> Option<String> {
        let bin = gizlet_bin?;
        let output = ProcessCommand::new(bin)
            .args(["input", "resolve", "--sh"])
            .output()
            .ok()?;
        if !output.status.success() {
            return None;
        }
        let text = String::from_utf8(output.stdout).ok()?;
        if text.lines().any(|l| l == "GIZLET_INPUT_VERSION=1") {
            Some(text)
        } else {
            None
        }
    }

    fn mount_squashfs_ro(sqfs: &Path, target: &Path) -> Result<(), String> {
        let mount_bin = find_host_executable("mount", &["/bin/mount", "/usr/bin/mount"])
            .ok_or_else(|| {
                "cannot locate host mount utility to loop-mount runtime.sqfs".to_string()
            })?;
        let status = ProcessCommand::new(&mount_bin)
            .arg("-t")
            .arg("squashfs")
            .arg("-o")
            .arg("loop,ro,nodev,nosuid")
            .arg(sqfs)
            .arg(target)
            .status()
            .map_err(|e| format!("failed to run {}: {e}", mount_bin.display()))?;
        if !status.success() {
            return Err(format!(
                "{} failed mounting {} onto {} (exit {:?})",
                mount_bin.display(),
                sqfs.display(),
                target.display(),
                status.code()
            ));
        }
        Ok(())
    }

    fn bind_optional_dir(
        host_path: &Path,
        target: &Path,
        ro: bool,
        slave: bool,
        extra_ro_flags: libc::c_ulong,
        in_userns: bool,
    ) -> Result<(), String> {
        if !host_path.is_dir() {
            return Ok(());
        }
        fs::create_dir_all(target).map_err(|e| format!("mkdir {}: {e}", target.display()))?;
        if let Err(err) = mount_bind_path_io(host_path, target, true) {
            if in_userns && (err.is_permission() || err.is_missing()) {
                return Ok(());
            }
            return Err(err.into_string());
        }
        if slave {
            make_slave_rec(target)?;
        }
        if ro {
            remount_ro(target, extra_ro_flags, in_userns, true)?;
        }
        Ok(())
    }

    fn bind_optional_file(
        host_path: &Path,
        target: &Path,
        ro: bool,
        in_userns: bool,
    ) -> Result<(), String> {
        if !host_path.is_file() || !target.is_file() {
            return Ok(());
        }
        mount_bind_path(host_path, target, false)?;
        if ro {
            remount_ro(target, libc::MS_NOSUID | libc::MS_NODEV, in_userns, false)?;
        }
        Ok(())
    }

    fn is_unix_socket(path: &Path) -> bool {
        path.is_absolute() && fs::symlink_metadata(path).is_ok_and(|m| m.file_type().is_socket())
    }

    fn resolve_host_unix_socket(path: &Path) -> Option<PathBuf> {
        if !path.is_absolute() {
            return None;
        }
        let resolved = if is_unix_socket(path) {
            fs::canonicalize(path)
                .ok()
                .filter(|p| is_unix_socket(p))
                .unwrap_or_else(|| path.to_path_buf())
        } else {
            let canon = fs::canonicalize(path).ok()?;
            if is_unix_socket(&canon) {
                canon
            } else {
                return None;
            }
        };
        if plan_socket_bind_mount(&resolved, Path::new("/")).is_ok() {
            Some(resolved)
        } else {
            None
        }
    }

    fn bind_host_sockets(cfg: &RunConfig, staging_root: &Path) -> Result<(), String> {
        for plan in plan_host_socket_binds(cfg, staging_root)? {
            if !is_unix_socket(&plan.host_path) || is_unix_socket(&plan.container_target) {
                continue;
            }
            if let Some(parent) = plan.container_target.parent() {
                fs::create_dir_all(parent)
                    .map_err(|e| format!("mkdir {}: {e}", parent.display()))?;
            }
            fs::OpenOptions::new()
                .write(true)
                .create_new(true)
                .open(&plan.container_target)
                .map_err(|e| format!("create {}: {e}", plan.container_target.display()))?;
            mount_bind_path(&plan.host_path, &plan.container_target, false)?;
        }
        Ok(())
    }

    fn populate_runtime_1_symlinks(
        host_rt1_lib: &Path,
        target_lib_dir: &Path,
    ) -> Result<(), String> {
        fs::create_dir_all(target_lib_dir)
            .map_err(|e| format!("mkdir {}: {e}", target_lib_dir.display()))?;
        let entries = fs::read_dir(host_rt1_lib)
            .map_err(|e| format!("read_dir {}: {e}", host_rt1_lib.display()))?;
        for entry in entries.flatten() {
            let name = entry.file_name();
            let Some(name_str) = name.to_str() else {
                continue;
            };
            if !name_str.contains(".so") {
                continue;
            }
            let link_path = target_lib_dir.join(&name);
            let target_path = Path::new(CONTAINER_RUNTIME_1).join("lib").join(&name);
            std::os::unix::fs::symlink(&target_path, &link_path).map_err(|e| {
                format!(
                    "symlink {} -> {}: {e}",
                    link_path.display(),
                    target_path.display()
                )
            })?;
        }
        Ok(())
    }

    fn kernel_page_size() -> u64 {
        let sz = unsafe { libc::sysconf(libc::_SC_PAGESIZE) };
        if sz > 0 {
            (sz as u64).max(4096)
        } else {
            4096
        }
    }

    fn staged_alloc_bytes(file_len: u64, page_size: u64) -> u64 {
        let data_pages = if file_len == 0 {
            0
        } else {
            file_len.div_ceil(page_size).saturating_mul(page_size)
        };
        data_pages.saturating_add(page_size)
    }

    fn stage_copy_file(src: &Path, dst: &Path, src_mode: u32) -> io::Result<()> {
        let mut reader = File::open(src)?;
        let copy_res = (|| -> io::Result<()> {
            let mut writer = fs::OpenOptions::new()
                .write(true)
                .create_new(true)
                .open(dst)?;
            io::copy(&mut reader, &mut writer)?;
            writer.flush()?;
            let mode = if src_mode & 0o111 != 0 { 0o755 } else { 0o644 };
            writer.set_permissions(fs::Permissions::from_mode(mode))?;
            Ok(())
        })();
        if copy_res.is_err() {
            let _ = fs::remove_file(dst);
        }
        copy_res
    }

    /// Mirrors the full directory hierarchy and small/config regular files (up to
    /// `USERNS_LOWER_MAX_FILE_BYTES` within a page-aligned `USERNS_LOWER_MAX_ALLOC_BYTES`
    /// budget) into a userns-owned `tmpfs` lower layer (`dst_root`), stacked above
    /// `src_root` in OverlayFS.
    ///
    /// Small packaged configs/files staged here support native kernel OverlayFS writes
    /// even for statically linked / Go / direct-syscall writers bypassing `LD_PRELOAD`,
    /// while remaining larger files stay in `src_root` and are handled atomically on
    /// demand by `libpm_cow.so`. Incomplete copies are removed on any error so they
    /// never shadow valid lower assets.
    fn stage_userns_lower_layer(src_root: &Path, dst_root: &Path) -> Result<(), String> {
        let root_meta = fs::symlink_metadata(src_root)
            .map_err(|e| format!("stat {}: {e}", src_root.display()))?;
        let root_mode = (root_meta.permissions().mode() | 0o700) & 0o0777;
        fs::set_permissions(dst_root, fs::Permissions::from_mode(root_mode))
            .map_err(|e| format!("chmod {}: {e}", dst_root.display()))?;

        let mut dir_stack = vec![PathBuf::new()];
        let mut small_files: Vec<(PathBuf, u64, u32)> = Vec::new();
        while let Some(rel_dir) = dir_stack.pop() {
            let src_dir = if rel_dir.as_os_str().is_empty() {
                src_root.to_path_buf()
            } else {
                src_root.join(&rel_dir)
            };
            let read_dir = fs::read_dir(&src_dir)
                .map_err(|e| format!("read_dir {}: {e}", src_dir.display()))?;
            for entry_res in read_dir {
                let entry =
                    entry_res.map_err(|e| format!("read_dir entry {}: {e}", src_dir.display()))?;
                let rel_path = rel_dir.join(entry.file_name());
                let src_path = entry.path();
                let meta = fs::symlink_metadata(&src_path)
                    .map_err(|e| format!("stat {}: {e}", src_path.display()))?;
                let ft = meta.file_type();
                if ft.is_dir() {
                    let dst_path = dst_root.join(&rel_path);
                    fs::create_dir(&dst_path)
                        .map_err(|e| format!("mkdir {}: {e}", dst_path.display()))?;
                    let mode = (meta.permissions().mode() | 0o700) & 0o0777;
                    fs::set_permissions(&dst_path, fs::Permissions::from_mode(mode))
                        .map_err(|e| format!("chmod {}: {e}", dst_path.display()))?;
                    dir_stack.push(rel_path);
                } else if ft.is_file() && meta.len() <= USERNS_LOWER_MAX_FILE_BYTES {
                    small_files.push((rel_path, meta.len(), meta.permissions().mode()));
                }
            }
        }

        small_files.sort_by(|a, b| a.1.cmp(&b.1).then_with(|| a.0.cmp(&b.0)));
        let page_size = kernel_page_size();
        let mut used_alloc: u64 = 0;
        for (rel_path, len, src_mode) in small_files {
            let cost = staged_alloc_bytes(len, page_size);
            if used_alloc.saturating_add(cost) > USERNS_LOWER_MAX_ALLOC_BYTES {
                break;
            }
            let src_path = src_root.join(&rel_path);
            let dst_path = dst_root.join(&rel_path);
            match stage_copy_file(&src_path, &dst_path, src_mode) {
                Ok(()) => {
                    used_alloc = used_alloc.saturating_add(cost);
                }
                Err(e) if e.raw_os_error() == Some(libc::ENOSPC) => {
                    break;
                }
                Err(e) => {
                    return Err(format!(
                        "stage {} -> {}: {e}",
                        src_path.display(),
                        dst_path.display()
                    ));
                }
            }
        }
        Ok(())
    }

    fn setup_engine_runtimes(
        cfg: &RunConfig,
        staging_root: &Path,
        in_userns: bool,
    ) -> Result<(), String> {
        let runtimes_dir = staging_root.join(CONTAINER_RUNTIMES_DIR.trim_start_matches('/'));
        let pm_libs_dir = staging_root.join(CONTAINER_PM_LIBS_DIR.trim_start_matches('/'));
        fs::create_dir_all(&runtimes_dir)
            .map_err(|e| format!("mkdir {}: {e}", runtimes_dir.display()))?;
        fs::create_dir_all(&pm_libs_dir)
            .map_err(|e| format!("mkdir {}: {e}", pm_libs_dir.display()))?;

        for rt in &cfg.env.runtimes {
            if !rt.path.is_dir() {
                return Err(format!(
                    "engine runtime {} path does not exist: {}",
                    rt.id,
                    rt.path.display()
                ));
            }
            let rt_target = runtimes_dir.join(&rt.id);
            fs::create_dir_all(&rt_target)
                .map_err(|e| format!("mkdir {}: {e}", rt_target.display()))?;
            bind_ro(
                &rt.path,
                &rt_target,
                libc::MS_NOSUID | libc::MS_NODEV,
                in_userns,
            )?;

            let container_rt_path = format!("{CONTAINER_RUNTIMES_DIR}/{}", rt.id);
            for alias in &rt.mount_names {
                if !is_safe_segment(alias) {
                    return Err(format!("unsafe engine runtime mount_name {alias:?}"));
                }
                let run_alias = runtimes_dir.join(alias);
                if !run_alias.exists() {
                    std::os::unix::fs::symlink(&container_rt_path, &run_alias).map_err(|e| {
                        format!(
                            "symlink {} -> {}: {e}",
                            run_alias.display(),
                            container_rt_path
                        )
                    })?;
                }
                let pm_alias = pm_libs_dir.join(alias);
                if !pm_alias.exists() {
                    if is_image_mount_name(alias) {
                        fs::write(&pm_alias, format!("{container_rt_path}\n")).map_err(|e| {
                            format!("write runtime marker {}: {e}", pm_alias.display())
                        })?;
                    } else {
                        std::os::unix::fs::symlink(&container_rt_path, &pm_alias).map_err(|e| {
                            format!(
                                "symlink {} -> {}: {e}",
                                pm_alias.display(),
                                container_rt_path
                            )
                        })?;
                    }
                }
            }
        }
        Ok(())
    }

    fn pivot_into_root(staging_root: &Path) -> Result<(), String> {
        let root_c = cstr_path(staging_root)?;
        if unsafe { libc::chdir(root_c.as_ptr()) } != 0 {
            return Err(format!(
                "chdir {}: {}",
                staging_root.display(),
                io::Error::last_os_error()
            ));
        }
        let dot = CString::new(".").unwrap();
        let rc = unsafe { libc::syscall(libc::SYS_pivot_root, dot.as_ptr(), dot.as_ptr()) };
        if rc == 0 {
            if unsafe { libc::umount2(dot.as_ptr(), libc::MNT_DETACH) } != 0 {
                return Err(format!("umount2 old root: {}", io::Error::last_os_error()));
            }
            return Ok(());
        }
        let pivot_err = io::Error::last_os_error();
        if unsafe { libc::chroot(dot.as_ptr()) } != 0 {
            return Err(format!(
                "pivot_root failed ({pivot_err}) and chroot failed: {}",
                io::Error::last_os_error()
            ));
        }
        let slash = CString::new("/").unwrap();
        let _ = unsafe { libc::chdir(slash.as_ptr()) };
        Ok(())
    }

    fn reap_zombies_and_check_empty() -> bool {
        loop {
            let mut status: libc::c_int = 0;
            let rc = unsafe { libc::waitpid(-1, &mut status, libc::WNOHANG) };
            if rc > 0 {
                continue;
            }
            if rc == 0 {
                return false;
            }
            let err = io::Error::last_os_error();
            if err.raw_os_error() == Some(libc::EINTR) {
                continue;
            }
            return err.raw_os_error() == Some(libc::ECHILD);
        }
    }

    fn signal_namespace_processes(payload_pid: libc::pid_t, sig: libc::c_int) {
        if payload_pid > 1 {
            let _ = unsafe { libc::kill(-payload_pid, sig) };
        }
        // Inside our private CLONE_NEWPID namespace we are PID 1, so kill(-1, sig)
        // signals every descendant in the namespace (including setsid() helpers)
        // without relying on /proc enumeration.
        if unsafe { libc::getpid() } == 1 {
            let _ = unsafe { libc::kill(-1, sig) };
        }
    }

    fn terminate_namespace_tree(payload_pid: libc::pid_t) {
        signal_namespace_processes(payload_pid, libc::SIGTERM);

        let deadline = Instant::now() + Duration::from_millis(1500);
        while Instant::now() < deadline {
            if reap_zombies_and_check_empty() {
                return;
            }
            std::thread::sleep(Duration::from_millis(25));
        }

        signal_namespace_processes(payload_pid, libc::SIGKILL);
        let reap_deadline = Instant::now() + Duration::from_millis(250);
        while Instant::now() < reap_deadline {
            if reap_zombies_and_check_empty() {
                return;
            }
            std::thread::sleep(Duration::from_millis(10));
        }
        let _ = reap_zombies_and_check_empty();
    }

    fn wait_status_to_code(status: libc::c_int) -> i32 {
        if libc::WIFEXITED(status) {
            libc::WEXITSTATUS(status)
        } else if libc::WIFSIGNALED(status) {
            128 + libc::WTERMSIG(status)
        } else {
            1
        }
    }

    fn exec_payload(
        cfg: &RunConfig,
        has_fonts: bool,
        has_input_config: bool,
        cow_preload: bool,
        signals: &SignalMonitor,
    ) -> ! {
        signals.restore_in_child();
        let gamedir = container_gamedir(&cfg.game_name);
        let entry_path = container_entry(&cfg.game_name, &cfg.entry);
        let mut env_map = build_container_env(cfg, has_fonts, has_input_config, cow_preload);
        if let Err(e) =
            crate::graphics::configure(Path::new(CONTAINER_RUNTIME_1), cfg, &mut env_map)
        {
            eprintln!("pm: graphics: {e}");
            unsafe { libc::_exit(126) }
        }

        if let Ok(gamedir_c) = cstr_str(&gamedir) {
            let _ = unsafe { libc::chdir(gamedir_c.as_ptr()) };
        }
        let _ = unsafe { libc::setpgid(0, 0) };

        let bash = CString::new("/bin/bash").unwrap();
        let mut argv_c = Vec::with_capacity(2 + cfg.args.len());
        argv_c.push(bash.clone());
        argv_c.push(cstr_str(&entry_path).unwrap());
        for arg in &cfg.args {
            if let Ok(c) = cstr_str(arg) {
                argv_c.push(c);
            }
        }
        let mut argv_ptrs: Vec<*const libc::c_char> = argv_c.iter().map(|s| s.as_ptr()).collect();
        argv_ptrs.push(std::ptr::null());

        let env_c: Vec<CString> = env_map
            .iter()
            .filter_map(|(k, v)| CString::new(format!("{k}={v}")).ok())
            .collect();
        let mut env_ptrs: Vec<*const libc::c_char> = env_c.iter().map(|s| s.as_ptr()).collect();
        env_ptrs.push(std::ptr::null());

        unsafe {
            libc::execve(bash.as_ptr(), argv_ptrs.as_ptr(), env_ptrs.as_ptr());
        }
        let err = io::Error::last_os_error();
        eprintln!("pm: exec /bin/bash {}: {err}", entry_path);
        unsafe { libc::_exit(127) };
    }

    struct CloseGuard(libc::c_int);

    impl Drop for CloseGuard {
        fn drop(&mut self) {
            if self.0 >= 0 {
                let _ = unsafe { libc::close(self.0) };
                self.0 = -1;
            }
        }
    }

    fn create_liveness_pipe() -> Result<(libc::c_int, libc::c_int), String> {
        let mut fds = [-1 as libc::c_int; 2];
        if unsafe { libc::pipe2(fds.as_mut_ptr(), libc::O_CLOEXEC) } != 0 {
            return Err(format!("pipe2: {}", io::Error::last_os_error()));
        }
        Ok((fds[0], fds[1]))
    }

    struct SupervisorCtx<'a> {
        cfg: &'a RunConfig,
        staging_root: &'a Path,
        runtime_1: &'a Path,
        runner_sqfs: Option<&'a Path>,
        host_gizlet: Option<&'a Path>,
        host_input_sh: Option<&'a str>,
        parent_liveness_fd: libc::c_int,
        signals: &'a SignalMonitor,
        in_userns: bool,
    }

    fn mount_proc(proc_target: &Path, in_userns: bool) -> Result<(), String> {
        fs::create_dir_all(proc_target)
            .map_err(|e| format!("mkdir {}: {e}", proc_target.display()))?;
        if in_userns && std::env::var_os("PM_TEST_FORCE_RBIND_PROC").is_some_and(|v| v == "1") {
            return mount_bind_path(Path::new("/proc"), proc_target, true);
        }
        match mount_call_io(
            Some("proc"),
            proc_target,
            Some("proc"),
            libc::MS_NOSUID | libc::MS_NODEV | libc::MS_NOEXEC,
            None,
        ) {
            Ok(()) => Ok(()),
            Err(err) if in_userns && err.is_permission() => {
                mount_bind_path(Path::new("/proc"), proc_target, true)
            }
            Err(err) => Err(err.into_string()),
        }
    }

    fn mount_sys(sys_target: &Path, in_userns: bool) -> Result<(), String> {
        fs::create_dir_all(sys_target)
            .map_err(|e| format!("mkdir {}: {e}", sys_target.display()))?;
        // User namespaces must preserve locked submounts. For root, retry
        // recursively only when the inexpensive single bind is unavailable.
        if in_userns || mount_bind_path_io(Path::new("/sys"), sys_target, false).is_err() {
            mount_bind_path(Path::new("/sys"), sys_target, true)?;
        }
        let _ = remount_ro(
            sys_target,
            libc::MS_NOSUID | libc::MS_NODEV | libc::MS_NOEXEC,
            in_userns,
            true,
        );
        Ok(())
    }

    fn run_pid1_supervisor(ctx: SupervisorCtx<'_>) -> Result<i32, String> {
        let cfg = ctx.cfg;
        let staging_root = ctx.staging_root;
        let runtime_1 = ctx.runtime_1;
        let runner_sqfs = ctx.runner_sqfs;
        let host_gizlet = ctx.host_gizlet;
        let host_input_sh = ctx.host_input_sh;
        let signals = ctx.signals;
        let in_userns = ctx.in_userns;
        let _liveness_guard = CloseGuard(ctx.parent_liveness_fd);
        if unsafe { libc::prctl(libc::PR_SET_PDEATHSIG, libc::SIGTERM) } != 0 {
            return Err(format!(
                "prctl(PR_SET_PDEATHSIG): {}",
                io::Error::last_os_error()
            ));
        }
        let mut pfd = libc::pollfd {
            fd: ctx.parent_liveness_fd,
            events: 0,
            revents: 0,
        };
        let poll_rc = unsafe { libc::poll(&mut pfd, 1, 0) };
        if poll_rc < 0 {
            return Err(format!("poll(parent pipe): {}", io::Error::last_os_error()));
        }
        if (pfd.revents & (libc::POLLHUP | libc::POLLERR | libc::POLLNVAL)) != 0 {
            return Err("parent exited before PID 1 initialization".into());
        }
        drop(_liveness_guard);

        // Create the private mount namespace inside PID 1 so the outer runner's
        // mount namespace never sees bind mounts (e.g. /dev, /data/profiles) and
        // PID 1 exit tears down all container mounts before cleanup runs.
        if unsafe { libc::unshare(libc::CLONE_NEWNS) } != 0 {
            return Err(format!(
                "unshare(CLONE_NEWNS): {}",
                io::Error::last_os_error()
            ));
        }

        make_slave_rec(Path::new("/"))?;

        if let Some(runner_root) = &cfg.env.runner_root {
            bind_ro(
                runner_root,
                staging_root,
                libc::MS_NOSUID | libc::MS_NODEV,
                in_userns,
            )?;
        } else if let Some(sqfs) = runner_sqfs {
            mount_squashfs_ro(sqfs, staging_root)?;
        } else {
            return Err("internal error: missing runner rootfs".into());
        }

        for (rel, mode) in [
            ("tmp", "mode=1777"),
            ("var/tmp", "mode=1777"),
            ("run", "mode=0755"),
            ("lib", "mode=0755"),
            ("home", "mode=0755"),
            ("pm/ports", "mode=0755"),
            ("opt/tools/PortMaster/libs", "mode=0755"),
        ] {
            let target = staging_root.join(rel);
            fs::create_dir_all(&target).map_err(|e| format!("mkdir {}: {e}", target.display()))?;
            mount_call(
                Some("tmpfs"),
                &target,
                Some("tmpfs"),
                libc::MS_NOSUID | libc::MS_NODEV,
                Some(mode),
            )?;
        }

        mount_proc(&staging_root.join("proc"), in_userns)?;
        mount_sys(&staging_root.join("sys"), in_userns)?;

        bind_optional_dir(
            Path::new("/dev"),
            &staging_root.join("dev"),
            false,
            true,
            0,
            in_userns,
        )?;
        bind_optional_dir(
            Path::new("/run/udev"),
            &staging_root.join("run/udev"),
            true,
            true,
            libc::MS_NOSUID | libc::MS_NOEXEC,
            in_userns,
        )?;
        bind_optional_dir(
            Path::new("/data/profiles"),
            &staging_root.join("data/profiles"),
            false,
            true,
            0,
            in_userns,
        )?;
        bind_optional_dir(
            Path::new("/media"),
            &staging_root.join("media"),
            true,
            true,
            libc::MS_NOSUID | libc::MS_NODEV,
            in_userns,
        )?;
        bind_optional_dir(
            Path::new("/mnt"),
            &staging_root.join("mnt"),
            true,
            true,
            libc::MS_NOSUID | libc::MS_NODEV,
            in_userns,
        )?;

        let rt1_target = staging_root.join(CONTAINER_RUNTIME_1.trim_start_matches('/'));
        fs::create_dir_all(&rt1_target)
            .map_err(|e| format!("mkdir {}: {e}", rt1_target.display()))?;
        bind_ro(
            runtime_1,
            &rt1_target,
            libc::MS_NOSUID | libc::MS_NODEV,
            in_userns,
        )?;

        let ld_src = runtime_1.join("lib/ld-linux-aarch64.so.1");
        let ld_dst = staging_root.join("lib/ld-linux-aarch64.so.1");
        File::create(&ld_dst).map_err(|e| format!("create {}: {e}", ld_dst.display()))?;
        mount_bind_path(&ld_src, &ld_dst, false)?;
        remount_ro(&ld_dst, libc::MS_NOSUID | libc::MS_NODEV, in_userns, false)?;

        populate_runtime_1_symlinks(
            &runtime_1.join("lib"),
            &staging_root.join("lib/aarch64-linux-gnu"),
        )?;

        let run_pm_dir = staging_root.join("run/pm");
        fs::create_dir_all(&run_pm_dir)
            .map_err(|e| format!("mkdir {}: {e}", run_pm_dir.display()))?;
        if let Some(sh_text) = host_input_sh {
            let input_sh_dst = run_pm_dir.join("gizlet-input.sh");
            fs::write(&input_sh_dst, sh_text)
                .map_err(|e| format!("write {}: {e}", input_sh_dst.display()))?;
            let _ = fs::set_permissions(&input_sh_dst, fs::Permissions::from_mode(0o644));
        }

        let mut has_input_config = false;
        if let Some(cfg_path) = &cfg.env.input_config {
            if let Ok(bytes) = fs::read(cfg_path) {
                let dst = run_pm_dir.join("gizlet-input-config.json");
                fs::write(&dst, bytes).map_err(|e| format!("write {}: {e}", dst.display()))?;
                let _ = fs::set_permissions(&dst, fs::Permissions::from_mode(0o644));
                has_input_config = true;
            }
        }

        if let Some(gizlet_path) = host_gizlet {
            bind_optional_file(
                gizlet_path,
                &staging_root.join("usr/bin/gizlet"),
                true,
                in_userns,
            )?;
            let run_bin_dir = staging_root.join("run/gizlet/bin");
            fs::create_dir_all(&run_bin_dir)
                .map_err(|e| format!("mkdir {}: {e}", run_bin_dir.display()))?;
            let _ = std::os::unix::fs::symlink("/usr/bin/gizlet", run_bin_dir.join("gizlet"));
        }
        bind_host_sockets(cfg, staging_root)?;
        bind_optional_dir(
            Path::new("/usr/lib/gizlet"),
            &staging_root.join("usr/lib/gizlet"),
            true,
            true,
            0,
            in_userns,
        )?;
        bind_optional_dir(
            Path::new("/data/device/launcher-releases"),
            &staging_root.join("data/device/launcher-releases"),
            true,
            true,
            0,
            in_userns,
        )?;
        bind_optional_dir(
            Path::new("/run/gizlet-ota-launcher"),
            &staging_root.join("run/gizlet-ota-launcher"),
            true,
            true,
            0,
            in_userns,
        )?;
        if Path::new("/run/gizlet-launcher-release").is_file() {
            let dst = staging_root.join("run/gizlet-launcher-release");
            if let Ok(data) = fs::read("/run/gizlet-launcher-release") {
                let _ = fs::write(dst, data);
            }
        }

        if Path::new("/etc/asound.conf").is_file() && staging_root.join("etc/asound.conf").is_file()
        {
            if let Ok(bytes) = fs::read("/etc/asound.conf") {
                let tmp_asound = run_pm_dir.join("asound.conf");
                fs::write(&tmp_asound, bytes)
                    .map_err(|e| format!("write {}: {e}", tmp_asound.display()))?;
                bind_optional_file(
                    &tmp_asound,
                    &staging_root.join("etc/asound.conf"),
                    true,
                    in_userns,
                )?;
            }
        }
        if Path::new("/etc/resolv.conf").is_file() && staging_root.join("etc/resolv.conf").is_file()
        {
            if let Ok(bytes) = fs::read("/etc/resolv.conf") {
                let tmp_resolv = run_pm_dir.join("resolv.conf");
                fs::write(&tmp_resolv, bytes)
                    .map_err(|e| format!("write {}: {e}", tmp_resolv.display()))?;
                bind_optional_file(
                    &tmp_resolv,
                    &staging_root.join("etc/resolv.conf"),
                    true,
                    in_userns,
                )?;
            }
        }

        setup_engine_runtimes(cfg, staging_root, in_userns)?;

        let upper = cfg.save.join("upper");
        let work = cfg.save.join("work");
        let home_dir = cfg.save.join("home");
        if work.exists() {
            fs::remove_dir_all(&work)
                .map_err(|e| format!("clean workdir {}: {e}", work.display()))?;
        }
        for d in [
            upper.as_path(),
            work.as_path(),
            home_dir.as_path(),
            &home_dir.join(".config"),
            &home_dir.join(".local/share"),
            &home_dir.join(".local/state"),
        ] {
            fs::create_dir_all(d).map_err(|e| format!("mkdir {}: {e}", d.display()))?;
        }

        let gamedir_rel = container_gamedir(&cfg.game_name);
        let gamedir_target = staging_root.join(gamedir_rel.trim_start_matches('/'));
        fs::create_dir_all(&gamedir_target)
            .map_err(|e| format!("mkdir {}: {e}", gamedir_target.display()))?;
        let overlay_opts = if in_userns {
            let session_dir = staging_root
                .parent()
                .ok_or_else(|| "staging_root lacks session parent".to_string())?;
            let lower_rw = session_dir.join("lower-rw");
            fs::create_dir_all(&lower_rw)
                .map_err(|e| format!("mkdir {}: {e}", lower_rw.display()))?;
            mount_call(
                Some("tmpfs"),
                &lower_rw,
                Some("tmpfs"),
                libc::MS_NOSUID | libc::MS_NODEV,
                Some("mode=0755,size=64m"),
            )?;
            stage_userns_lower_layer(&cfg.dir, &lower_rw)?;
            build_overlay_options(&[&lower_rw, &cfg.dir], &upper, &work, true)?
        } else {
            build_overlay_options(&[&cfg.dir], &upper, &work, false)?
        };
        mount_call(
            Some("overlay"),
            &gamedir_target,
            Some("overlay"),
            libc::MS_NOSUID | libc::MS_NODEV,
            Some(&overlay_opts),
        )?;

        let script_head = fs::read(cfg.dir.join(&cfg.entry)).ok().map(|bytes| {
            let cap = bytes.len().min(32 * 1024);
            String::from_utf8_lossy(&bytes[..cap]).into_owned()
        });
        let ports_dir = staging_root.join("pm/ports");
        for alias in derive_port_aliases(
            cfg.env.app_id.as_deref(),
            &cfg.dir,
            &cfg.entry,
            script_head.as_deref(),
            &cfg.game_name,
        ) {
            let alias_path = ports_dir.join(&alias);
            if alias_path.symlink_metadata().is_ok() {
                continue;
            }
            let link_target = if gamedir_target.join(&alias).is_dir() {
                format!("{}/{}", cfg.game_name, alias)
            } else {
                cfg.game_name.clone()
            };
            std::os::unix::fs::symlink(&link_target, &alias_path)
                .map_err(|e| format!("symlink {} -> {}: {e}", alias_path.display(), link_target))?;
        }

        let save_target = staging_root.join("pm/save");
        fs::create_dir_all(&save_target)
            .map_err(|e| format!("mkdir {}: {e}", save_target.display()))?;
        mount_bind_path(&cfg.save, &save_target, false)?;

        let home_target = staging_root.join("home/pm");
        fs::create_dir_all(&home_target)
            .map_err(|e| format!("mkdir {}: {e}", home_target.display()))?;
        mount_bind_path(&home_dir, &home_target, false)?;

        let has_fonts = runtime_1.join("share/fonts").is_dir();
        let cow_preload = in_userns
            && staging_root
                .join(CONTAINER_COW_PRELOAD.trim_start_matches('/'))
                .is_file();

        pivot_into_root(staging_root)?;

        let _ = fs::create_dir_all("/tmp/pm-cache/mesa");
        let _ = fs::create_dir_all("/tmp/pm-cache/gstreamer-1.0");

        if let Some(sig) = signals.wait_event(0)? {
            if sig == libc::SIGTERM || sig == libc::SIGINT {
                return Ok(128 + sig);
            }
        }

        let payload_pid = unsafe { libc::fork() };
        if payload_pid < 0 {
            return Err(format!("fork payload: {}", io::Error::last_os_error()));
        }
        if payload_pid == 0 {
            exec_payload(cfg, has_fonts, has_input_config, cow_preload, signals);
        }
        let _ = unsafe { libc::setpgid(payload_pid, payload_pid) };

        loop {
            let mut status: libc::c_int = 0;
            loop {
                let waited = unsafe { libc::waitpid(-1, &mut status, libc::WNOHANG) };
                if waited <= 0 {
                    break;
                }
                if waited == payload_pid {
                    let code = wait_status_to_code(status);
                    terminate_namespace_tree(payload_pid);
                    return Ok(code);
                }
            }
            if let Some(sig) = signals.wait_event(-1)? {
                if sig == libc::SIGTERM || sig == libc::SIGINT {
                    terminate_namespace_tree(payload_pid);
                    return Ok(128 + sig);
                }
            }
        }
    }

    fn is_writable_dir(dir: &Path) -> bool {
        if !dir.is_dir() {
            return false;
        }
        let Ok(c) = cstr_path(dir) else {
            return false;
        };
        unsafe { libc::access(c.as_ptr(), libc::W_OK | libc::X_OK) == 0 }
    }

    fn choose_staging_base(save_dir: &Path, port_dir: &Path) -> Result<PathBuf, String> {
        let candidates = [
            PathBuf::from("/run"),
            std::env::temp_dir(),
            PathBuf::from("/tmp"),
            PathBuf::from("/var/tmp"),
        ];
        for cand in candidates {
            if !is_writable_dir(&cand) {
                continue;
            }
            let Ok(canon) = fs::canonicalize(&cand) else {
                continue;
            };
            if canon.starts_with(save_dir) || canon.starts_with(port_dir) {
                continue;
            }
            return Ok(canon);
        }
        Err("cannot find writable staging directory outside save/port directories".into())
    }

    fn is_in_user_namespace() -> bool {
        fs::read_to_string("/proc/self/uid_map").is_ok_and(|map| !is_initial_uid_map(&map))
    }

    fn write_proc_file(path: &str, content: &str, ignore_enoent: bool) -> Result<(), String> {
        match fs::OpenOptions::new().write(true).open(path) {
            Ok(mut file) => file
                .write_all(content.as_bytes())
                .map_err(|e| format!("write {path}: {e}")),
            Err(e) if ignore_enoent && e.kind() == io::ErrorKind::NotFound => Ok(()),
            Err(e) => Err(format!("open {path}: {e}")),
        }
    }

    fn setup_userns_id_maps(orig_euid: u32, orig_egid: u32) -> Result<(), String> {
        write_proc_file("/proc/self/setgroups", "deny", true)?;
        write_proc_file("/proc/self/uid_map", &format_id_map(orig_euid), false)?;
        write_proc_file("/proc/self/gid_map", &format_id_map(orig_egid), false)?;
        Ok(())
    }

    fn remove_session_dir(session_dir: &Path) {
        if let Ok(mountinfo) = fs::read_to_string("/proc/self/mountinfo") {
            if !collect_mount_subtree(&mountinfo, session_dir).is_empty() {
                return;
            }
        }
        let _ = fs::remove_dir_all(session_dir);
    }

    /// Runs the PortMaster port inside private mount and PID namespaces with OverlayFS.
    pub fn run_container(cfg: &RunConfig) -> Result<i32, String> {
        if !cfg.dir.is_dir() {
            return Err(format!(
                "port directory does not exist: {}",
                cfg.dir.display()
            ));
        }
        let canon_dir = fs::canonicalize(&cfg.dir)
            .map_err(|e| format!("canonicalize {}: {e}", cfg.dir.display()))?;
        let entry_on_host = canon_dir.join(&cfg.entry);
        if !entry_on_host.is_file() {
            return Err(format!(
                "port entry does not exist: {}",
                entry_on_host.display()
            ));
        }

        fs::create_dir_all(&cfg.save)
            .map_err(|e| format!("create save dir {}: {e}", cfg.save.display()))?;
        let canon_save = fs::canonicalize(&cfg.save)
            .map_err(|e| format!("canonicalize {}: {e}", cfg.save.display()))?;

        if !cfg.env.runtime_1.is_dir() {
            return Err(format!(
                "Runtime 1 directory does not exist: {}",
                cfg.env.runtime_1.display()
            ));
        }
        let canon_rt1 = fs::canonicalize(&cfg.env.runtime_1)
            .map_err(|e| format!("canonicalize {}: {e}", cfg.env.runtime_1.display()))?;
        if !canon_rt1.join("lib/ld-linux-aarch64.so.1").is_file() {
            return Err(format!(
                "Runtime 1 lacks lib/ld-linux-aarch64.so.1 at {}",
                canon_rt1.display()
            ));
        }

        let canon_runner_root = if let Some(rr) = &cfg.env.runner_root {
            if !rr.is_dir() {
                return Err(format!(
                    "GIZLET_RUNNER_ROOT is not a directory: {}",
                    rr.display()
                ));
            }
            Some(fs::canonicalize(rr).map_err(|e| format!("canonicalize {}: {e}", rr.display()))?)
        } else {
            find_mounted_runner_root()
        };
        let runner_sqfs = if canon_runner_root.is_none() {
            Some(find_runner_squashfs().ok_or_else(|| {
                "cannot find GIZLET_RUNNER_ROOT or runtime.sqfs beside bin/pm".to_string()
            })?)
        } else {
            None
        };

        let mut resolved_runtimes = Vec::with_capacity(cfg.env.runtimes.len());
        for rt in &cfg.env.runtimes {
            let p = fs::canonicalize(&rt.path)
                .map_err(|e| format!("engine runtime {} path {}: {e}", rt.id, rt.path.display()))?;
            let mut copy = rt.clone();
            copy.path = p;
            resolved_runtimes.push(copy);
        }

        let mut resolved_cfg = cfg.clone();
        resolved_cfg.dir = canon_dir.clone();
        resolved_cfg.save = canon_save.clone();
        resolved_cfg.env.runtime_1 = canon_rt1.clone();
        resolved_cfg.env.runner_root = canon_runner_root;
        resolved_cfg.env.runtimes = resolved_runtimes;
        resolved_cfg.env.broker = cfg.env.broker.as_deref().and_then(resolve_host_unix_socket);
        resolved_cfg.env.uinput_sock = cfg
            .env
            .uinput_sock
            .as_deref()
            .and_then(resolve_host_unix_socket);

        let host_gizlet = find_host_gizlet();
        let host_input_sh = resolve_host_gizlet_input(host_gizlet.as_deref());

        let base_tmp = choose_staging_base(&canon_save, &canon_dir)?;
        let session_dir = base_tmp.join(format!("pm-session.{}", std::process::id()));
        let staging_root = session_dir.join("root");
        fs::create_dir_all(&staging_root)
            .map_err(|e| format!("create staging dir {}: {e}", staging_root.display()))?;
        let _ = fs::set_permissions(&session_dir, fs::Permissions::from_mode(0o700));

        let orig_euid = unsafe { libc::geteuid() };
        let orig_egid = unsafe { libc::getegid() };
        let need_userns = orig_euid != 0;
        let mut in_userns = need_userns || is_in_user_namespace();

        let mut unshare_flags = libc::CLONE_NEWPID;
        if need_userns {
            unshare_flags |= libc::CLONE_NEWUSER;
        }
        if unsafe { libc::unshare(unshare_flags) } != 0 {
            let err = io::Error::last_os_error();
            remove_session_dir(&session_dir);
            let label = if need_userns {
                "unshare(CLONE_NEWUSER | CLONE_NEWPID)"
            } else {
                "unshare(CLONE_NEWPID)"
            };
            return Err(format!("{label}: {err}"));
        }
        if need_userns {
            if let Err(err) = setup_userns_id_maps(orig_euid, orig_egid) {
                remove_session_dir(&session_dir);
                return Err(err);
            }
            in_userns = true;
        }

        let signals = SignalMonitor::install()?;
        let (liveness_rfd, liveness_wfd) = create_liveness_pipe().inspect_err(|_| {
            remove_session_dir(&session_dir);
        })?;
        let child_ns_pid = unsafe { libc::fork() };
        if child_ns_pid < 0 {
            let err = io::Error::last_os_error();
            let _ = unsafe { libc::close(liveness_rfd) };
            let _ = unsafe { libc::close(liveness_wfd) };
            remove_session_dir(&session_dir);
            return Err(format!("fork PID 1: {err}"));
        }
        if child_ns_pid == 0 {
            let _ = unsafe { libc::close(liveness_wfd) };
            let code = match run_pid1_supervisor(SupervisorCtx {
                cfg: &resolved_cfg,
                staging_root: &staging_root,
                runtime_1: &canon_rt1,
                runner_sqfs: runner_sqfs.as_deref(),
                host_gizlet: host_gizlet.as_deref(),
                host_input_sh: host_input_sh.as_deref(),
                parent_liveness_fd: liveness_rfd,
                signals: &signals,
                in_userns,
            }) {
                Ok(c) => c,
                Err(msg) => {
                    eprintln!("pm: {msg}");
                    1
                }
            };
            unsafe { libc::_exit(code) };
        }
        let _ = unsafe { libc::close(liveness_rfd) };
        let _parent_liveness_write = CloseGuard(liveness_wfd);

        let mut forwarded = false;
        let exit_code = loop {
            let mut status: libc::c_int = 0;
            let waited = unsafe { libc::waitpid(child_ns_pid, &mut status, libc::WNOHANG) };
            if waited < 0 {
                let err = io::Error::last_os_error();
                if err.raw_os_error() == Some(libc::EINTR) {
                    continue;
                }
                remove_session_dir(&session_dir);
                return Err(format!("waitpid: {err}"));
            }
            if waited == child_ns_pid {
                break wait_status_to_code(status);
            }
            if let Some(sig) = signals.wait_event(-1)? {
                if (sig == libc::SIGTERM || sig == libc::SIGINT) && !forwarded {
                    forwarded = true;
                    let _ = unsafe { libc::kill(child_ns_pid, sig) };
                }
            }
        };

        remove_session_dir(&session_dir);
        Ok(exit_code)
    }

    #[cfg(test)]
    mod tests {
        use super::*;
        use std::os::unix::net::UnixListener;

        #[test]
        fn unix_socket_detection_handles_sockets_and_rejects_regular_files() {
            let dir = std::env::temp_dir().join(format!("pm-sock-test-{}", std::process::id()));
            let _ = fs::remove_dir_all(&dir);
            fs::create_dir_all(&dir).unwrap();

            let sock_path = dir.join("broker.sock");
            let _listener = UnixListener::bind(&sock_path).unwrap();
            assert!(is_unix_socket(&sock_path));
            let resolved_sock = resolve_host_unix_socket(&sock_path).unwrap();
            assert!(is_unix_socket(&resolved_sock));

            let link_path = dir.join("uinput-link.sock");
            std::os::unix::fs::symlink(&sock_path, &link_path).unwrap();
            assert_eq!(resolve_host_unix_socket(&link_path).unwrap(), resolved_sock);

            let reg_path = dir.join("regular.txt");
            fs::write(&reg_path, b"hi").unwrap();
            assert!(!is_unix_socket(&reg_path));
            assert_eq!(resolve_host_unix_socket(&reg_path), None);
            assert!(!is_unix_socket(Path::new("relative.sock")));
            assert_eq!(resolve_host_unix_socket(Path::new("relative.sock")), None);

            let _ = fs::remove_dir_all(&dir);
        }

        #[test]
        fn staging_base_never_chooses_inside_save_or_port_dir() {
            let root = std::env::temp_dir().join(format!("pm-stage-test-{}", std::process::id()));
            let _ = fs::remove_dir_all(&root);
            let save = root.join("save");
            let port = root.join("port");
            fs::create_dir_all(&save).unwrap();
            fs::create_dir_all(&port).unwrap();

            let chosen = choose_staging_base(&save, &port).unwrap();
            assert!(!chosen.starts_with(&save));
            assert!(!chosen.starts_with(&port));

            let _ = fs::remove_dir_all(&root);
        }

        #[test]
        fn lower_layer_staging_preserves_dirs_small_files_page_budget_and_errors() {
            let root = std::env::temp_dir().join(format!("pm-dirs-test-{}", std::process::id()));
            let _ = fs::remove_dir_all(&root);
            let src = root.join("src");
            let dst = root.join("dst");
            let deep = src.join("a/b/c/d/e");
            fs::create_dir_all(&deep).unwrap();
            fs::create_dir_all(&dst).unwrap();
            fs::write(deep.join("config.ini"), b"setting=1\n").unwrap();
            std::os::unix::fs::symlink("config.ini", deep.join("config_link")).unwrap();
            fs::set_permissions(&deep, fs::Permissions::from_mode(0o555)).unwrap();

            // Files exceeding USERNS_LOWER_MAX_FILE_BYTES stay unstaged (handled by libpm_cow.so).
            let large = fs::OpenOptions::new()
                .write(true)
                .create(true)
                .truncate(true)
                .open(src.join("large.bin"))
                .unwrap();
            large.set_len(USERNS_LOWER_MAX_FILE_BYTES + 1).unwrap();

            stage_userns_lower_layer(&src, &dst).unwrap();
            assert!(dst.join("a/b/c/d/e").is_dir());
            assert_eq!(
                fs::metadata(dst.join("a/b/c/d/e"))
                    .unwrap()
                    .permissions()
                    .mode()
                    & 0o777,
                0o755
            );
            assert_eq!(
                fs::read(dst.join("a/b/c/d/e/config.ini")).unwrap(),
                b"setting=1\n"
            );
            assert!(!dst.join("large.bin").exists());
            assert!(dst
                .join("a/b/c/d/e/config_link")
                .symlink_metadata()
                .is_err());

            // Page-aligned budget accounts for page + metadata overhead per tiny file.
            assert_eq!(staged_alloc_bytes(0, 4096), 4096);
            assert_eq!(staged_alloc_bytes(1, 4096), 8192);
            assert_eq!(staged_alloc_bytes(4097, 4096), 12288);
            assert!(12_000 * staged_alloc_bytes(1, 4096) > USERNS_LOWER_MAX_ALLOC_BYTES);

            // Atomic stage copy cleans up incomplete destinations on error (never shadowing assets).
            let blocked_dst = dst.join("a/b/c/d/e/blocked_copy");
            assert!(stage_copy_file(&src.join("nonexistent_src"), &blocked_dst, 0o644).is_err());
            assert!(!blocked_dst.exists());

            // Missing source directory must propagate an explicit error.
            let missing_err = stage_userns_lower_layer(&root.join("missing"), &dst);
            assert!(missing_err.is_err());

            fs::set_permissions(&deep, fs::Permissions::from_mode(0o755)).unwrap();
            let _ = fs::remove_dir_all(&root);
        }
    }
}
