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
        container_gamedir, is_image_mount_name, VfsMountFlags, CONTAINER_PM_LIBS_DIR,
        CONTAINER_RUNTIMES_DIR, CONTAINER_RUNTIME_1,
    };
    use std::ffi::CString;
    use std::fs::{self, File};
    use std::io;
    use std::os::unix::ffi::OsStrExt;
    use std::os::unix::fs::PermissionsExt;
    use std::path::{Path, PathBuf};
    use std::process::Command as ProcessCommand;
    use std::time::{Duration, Instant};

    const MS_NOSYMFOLLOW_FLAG: libc::c_ulong = 256;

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

    fn mount_call(
        source: Option<&str>,
        target: &Path,
        fstype: Option<&str>,
        flags: libc::c_ulong,
        data: Option<&str>,
    ) -> Result<(), String> {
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
            return Err(format!(
                "mount({:?} -> {}): {}",
                source.unwrap_or("none"),
                target.display(),
                io::Error::last_os_error()
            ));
        }
        Ok(())
    }

    fn mount_bind_path(source: &Path, target: &Path, recursive: bool) -> Result<(), String> {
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
            return Err(format!(
                "bind mount {} -> {}: {}",
                source.display(),
                target.display(),
                io::Error::last_os_error()
            ));
        }
        Ok(())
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
        if f.nosymfollow {
            out |= MS_NOSYMFOLLOW_FLAG;
        }
        out
    }

    fn remount_ro(target: &Path, extra_flags: libc::c_ulong) -> Result<(), String> {
        let mountinfo = fs::read_to_string("/proc/self/mountinfo")
            .map_err(|e| format!("read /proc/self/mountinfo: {e}"))?;
        let entries = collect_mount_subtree(&mountinfo, target);
        if entries.is_empty() {
            return mount_call(
                None,
                target,
                None,
                libc::MS_REMOUNT | libc::MS_BIND | libc::MS_RDONLY | extra_flags,
                None,
            );
        }
        let mut seen = std::collections::BTreeMap::new();
        for (path, flags) in entries {
            seen.insert(path, flags);
        }
        for (path, flags) in seen {
            mount_call(
                None,
                &path,
                None,
                libc::MS_REMOUNT
                    | libc::MS_BIND
                    | libc::MS_RDONLY
                    | extra_flags
                    | vfs_flags_to_libc(flags),
                None,
            )?;
        }
        Ok(())
    }

    fn bind_ro(source: &Path, target: &Path, extra_flags: libc::c_ulong) -> Result<(), String> {
        mount_bind_path(source, target, true)?;
        remount_ro(target, extra_flags)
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
    ) -> Result<(), String> {
        if !host_path.is_dir() {
            return Ok(());
        }
        fs::create_dir_all(target).map_err(|e| format!("mkdir {}: {e}", target.display()))?;
        mount_bind_path(host_path, target, true)?;
        if slave {
            make_slave_rec(target)?;
        }
        if ro {
            remount_ro(target, extra_ro_flags)?;
        }
        Ok(())
    }

    fn bind_optional_file(host_path: &Path, target: &Path, ro: bool) -> Result<(), String> {
        if !host_path.is_file() || !target.is_file() {
            return Ok(());
        }
        mount_bind_path(host_path, target, false)?;
        if ro {
            remount_ro(target, libc::MS_NOSUID | libc::MS_NODEV)?;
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

    fn setup_engine_runtimes(cfg: &RunConfig, staging_root: &Path) -> Result<(), String> {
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
            bind_ro(&rt.path, &rt_target, libc::MS_NOSUID | libc::MS_NODEV)?;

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

    fn list_namespace_pids() -> Vec<libc::pid_t> {
        let Ok(entries) = fs::read_dir("/proc") else {
            return Vec::new();
        };
        let mut pids = Vec::new();
        for entry in entries.flatten() {
            let name = entry.file_name();
            let Some(s) = name.to_str() else { continue };
            if let Ok(pid) = s.parse::<libc::pid_t>() {
                if pid > 1 {
                    pids.push(pid);
                }
            }
        }
        pids
    }

    fn reap_zombies() {
        loop {
            let mut status: libc::c_int = 0;
            let rc = unsafe { libc::waitpid(-1, &mut status, libc::WNOHANG) };
            if rc <= 0 {
                break;
            }
        }
    }

    fn terminate_namespace_tree(payload_pid: libc::pid_t) {
        if payload_pid > 1 {
            let _ = unsafe { libc::kill(-payload_pid, libc::SIGTERM) };
        }
        for pid in list_namespace_pids() {
            let _ = unsafe { libc::kill(pid, libc::SIGTERM) };
        }

        let deadline = Instant::now() + Duration::from_millis(1500);
        while Instant::now() < deadline {
            reap_zombies();
            if list_namespace_pids().is_empty() {
                return;
            }
            std::thread::sleep(Duration::from_millis(50));
        }

        if payload_pid > 1 {
            let _ = unsafe { libc::kill(-payload_pid, libc::SIGKILL) };
        }
        for pid in list_namespace_pids() {
            let _ = unsafe { libc::kill(pid, libc::SIGKILL) };
        }
        reap_zombies();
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
        signals: &SignalMonitor,
    ) -> ! {
        signals.restore_in_child();
        let gamedir = container_gamedir(&cfg.game_name);
        let entry_path = container_entry(&cfg.game_name, &cfg.entry);
        let env_map = build_container_env(cfg, has_fonts, has_input_config);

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
    }

    fn run_pid1_supervisor(ctx: SupervisorCtx<'_>) -> Result<i32, String> {
        let cfg = ctx.cfg;
        let staging_root = ctx.staging_root;
        let runtime_1 = ctx.runtime_1;
        let runner_sqfs = ctx.runner_sqfs;
        let host_gizlet = ctx.host_gizlet;
        let host_input_sh = ctx.host_input_sh;
        let signals = ctx.signals;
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
            bind_ro(runner_root, staging_root, libc::MS_NOSUID | libc::MS_NODEV)?;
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

        let proc_target = staging_root.join("proc");
        fs::create_dir_all(&proc_target)
            .map_err(|e| format!("mkdir {}: {e}", proc_target.display()))?;
        mount_call(
            Some("proc"),
            &proc_target,
            Some("proc"),
            libc::MS_NOSUID | libc::MS_NODEV | libc::MS_NOEXEC,
            None,
        )?;

        // Bind /sys (non-recursive first so kernel submounts never fail remount_ro,
        // falling back to rbind if needed) and /dev, /run/udev, /data/profiles, /media, /mnt.
        let sys_target = staging_root.join("sys");
        fs::create_dir_all(&sys_target)
            .map_err(|e| format!("mkdir {}: {e}", sys_target.display()))?;
        mount_bind_path(Path::new("/sys"), &sys_target, false)?;
        let _ = mount_call(
            None,
            &sys_target,
            None,
            libc::MS_REMOUNT
                | libc::MS_BIND
                | libc::MS_RDONLY
                | libc::MS_NOSUID
                | libc::MS_NODEV
                | libc::MS_NOEXEC,
            None,
        );

        bind_optional_dir(Path::new("/dev"), &staging_root.join("dev"), false, true, 0)?;
        bind_optional_dir(
            Path::new("/run/udev"),
            &staging_root.join("run/udev"),
            true,
            true,
            libc::MS_NOSUID | libc::MS_NOEXEC,
        )?;
        bind_optional_dir(
            Path::new("/data/profiles"),
            &staging_root.join("data/profiles"),
            false,
            true,
            0,
        )?;
        bind_optional_dir(
            Path::new("/media"),
            &staging_root.join("media"),
            true,
            true,
            libc::MS_NOSUID | libc::MS_NODEV,
        )?;
        bind_optional_dir(
            Path::new("/mnt"),
            &staging_root.join("mnt"),
            true,
            true,
            libc::MS_NOSUID | libc::MS_NODEV,
        )?;

        let rt1_target = staging_root.join(CONTAINER_RUNTIME_1.trim_start_matches('/'));
        fs::create_dir_all(&rt1_target)
            .map_err(|e| format!("mkdir {}: {e}", rt1_target.display()))?;
        bind_ro(runtime_1, &rt1_target, libc::MS_NOSUID | libc::MS_NODEV)?;

        let ld_src = runtime_1.join("lib/ld-linux-aarch64.so.1");
        let ld_dst = staging_root.join("lib/ld-linux-aarch64.so.1");
        File::create(&ld_dst).map_err(|e| format!("create {}: {e}", ld_dst.display()))?;
        mount_bind_path(&ld_src, &ld_dst, false)?;
        remount_ro(&ld_dst, libc::MS_NOSUID | libc::MS_NODEV)?;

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
            bind_optional_file(gizlet_path, &staging_root.join("usr/bin/gizlet"), true)?;
        }
        bind_optional_dir(
            Path::new("/usr/lib/gizlet"),
            &staging_root.join("usr/lib/gizlet"),
            true,
            true,
            0,
        )?;
        bind_optional_dir(
            Path::new("/data/device/launcher-releases"),
            &staging_root.join("data/device/launcher-releases"),
            true,
            true,
            0,
        )?;
        bind_optional_dir(
            Path::new("/run/gizlet-ota-launcher"),
            &staging_root.join("run/gizlet-ota-launcher"),
            true,
            true,
            0,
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
                bind_optional_file(&tmp_asound, &staging_root.join("etc/asound.conf"), true)?;
            }
        }
        if Path::new("/etc/resolv.conf").is_file() && staging_root.join("etc/resolv.conf").is_file()
        {
            if let Ok(bytes) = fs::read("/etc/resolv.conf") {
                let tmp_resolv = run_pm_dir.join("resolv.conf");
                fs::write(&tmp_resolv, bytes)
                    .map_err(|e| format!("write {}: {e}", tmp_resolv.display()))?;
                bind_optional_file(&tmp_resolv, &staging_root.join("etc/resolv.conf"), true)?;
            }
        }

        setup_engine_runtimes(cfg, staging_root)?;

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
        let overlay_opts = build_overlay_options(&cfg.dir, &upper, &work)?;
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
            exec_payload(cfg, has_fonts, has_input_config, signals);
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
            None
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
        resolved_cfg.dir = canon_dir;
        resolved_cfg.save = canon_save;
        resolved_cfg.env.runtime_1 = canon_rt1.clone();
        resolved_cfg.env.runner_root = canon_runner_root;
        resolved_cfg.env.runtimes = resolved_runtimes;

        let host_gizlet = find_host_executable("gizlet", &["/usr/bin/gizlet"]);
        let host_input_sh = resolve_host_gizlet_input(host_gizlet.as_deref());

        let base_tmp = if Path::new("/run").is_dir()
            && unsafe { libc::access(c"/run".as_ptr(), libc::W_OK) == 0 }
        {
            PathBuf::from("/run")
        } else {
            std::env::temp_dir()
        };
        let session_dir = base_tmp.join(format!("pm-session.{}", std::process::id()));
        let staging_root = session_dir.join("root");
        fs::create_dir_all(&staging_root)
            .map_err(|e| format!("create staging dir {}: {e}", staging_root.display()))?;

        if unsafe { libc::unshare(libc::CLONE_NEWPID) } != 0 {
            let err = io::Error::last_os_error();
            remove_session_dir(&session_dir);
            return Err(format!("unshare(CLONE_NEWPID): {err}"));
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
}
