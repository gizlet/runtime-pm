//! CLI and environment parsing for `pm`.

use serde::Deserialize;
use std::collections::{BTreeMap, BTreeSet, HashMap};
use std::path::{Component, Path, PathBuf};

pub const STORAGE_V2_RUNTIME_1: &str = "/var/lib/gizlet/device/runtime/1";
pub const LEGACY_RUNTIME_1: &str = "/data/device/runtime/1";
pub const DEFAULT_RUNTIME_1: &str = STORAGE_V2_RUNTIME_1;
pub const RUNTIME_1_FALLBACKS: &[&str] = &[STORAGE_V2_RUNTIME_1, LEGACY_RUNTIME_1];
pub const MAX_LOCAL_ASSETS: usize = 8;

pub const USAGE: &str = "\
usage: pm run --dir=<dir> --entry=<relpath> --save=<save_dir> [-- <args...>]";

/// A pre-mounted engine runtime supplied by Gizlet OS via `GIZLET_RUNTIMES_JSON`.
#[derive(Clone, Debug, PartialEq, Eq, Deserialize)]
pub struct EngineRuntime {
    pub id: String,
    #[serde(default)]
    pub mount_names: Vec<String>,
    pub path: PathBuf,
}

/// Resource kind of a bound local asset slot in `GIZLET_LOCAL_ASSETS_JSON`.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum LocalAssetKind {
    Dir,
    File,
}

/// A bound local asset slot supplied by Gizlet OS via `GIZLET_LOCAL_ASSETS_JSON`.
#[derive(Clone, Debug, PartialEq, Eq, Deserialize)]
pub struct LocalAsset {
    pub name: String,
    pub kind: LocalAssetKind,
    #[serde(default)]
    pub mount: String,
    pub path: PathBuf,
    #[serde(default)]
    pub mode: Option<String>,
}

/// Resolved environment inputs read by `pm`.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct EnvConfig {
    pub app_id: Option<String>,
    pub app_dir: Option<PathBuf>,
    pub save_dir: Option<PathBuf>,
    pub runtime_1: PathBuf,
    pub runner_root: Option<PathBuf>,
    pub payload_root: Option<PathBuf>,
    pub runtimes: Vec<EngineRuntime>,
    pub local_assets: Vec<LocalAsset>,
    pub lang: Option<String>,
    pub swap_ab: Option<String>,
    pub input_config: Option<PathBuf>,
    pub sdl_videodriver: Option<String>,
    pub sdl_audiodriver: Option<String>,
    pub broker: Option<PathBuf>,
    pub uinput_sock: Option<PathBuf>,
}

/// Complete validated invocation for `pm run`.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct RunConfig {
    pub dir: PathBuf,
    pub entry: String,
    pub save: PathBuf,
    pub game_name: String,
    pub args: Vec<String>,
    pub env: EnvConfig,
}

/// Parsed top-level CLI command.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Command {
    Help,
    Version,
    Run(Box<RunConfig>),
}

/// Returns true when `segment` is a single canonical path component (not `.` or `..`).
pub fn is_safe_segment(segment: &str) -> bool {
    !segment.is_empty()
        && segment != "."
        && segment != ".."
        && !segment.contains(['/', '\\', '\0', ':'])
}

/// Validates `--entry`: must be a canonical relative POSIX path inside the port dir.
pub fn validate_entry_relpath(entry: &str) -> Result<String, String> {
    if entry.is_empty() {
        return Err("--entry must not be empty".into());
    }
    if entry.starts_with('/') || entry.contains(['\\', '\0', ':']) {
        return Err(format!("--entry {:?} must be a relative POSIX path", entry));
    }
    for seg in entry.split('/') {
        if seg.is_empty() || seg == "." || seg == ".." {
            return Err(format!(
                "--entry {:?} must not contain empty, '.' or '..' segments",
                entry
            ));
        }
    }
    Ok(entry.to_string())
}

/// Sanitizes an identifier or directory basename into a single safe `/pm/ports/<name>` segment.
pub fn sanitize_game_name(raw: &str) -> String {
    let cleaned: String = raw
        .chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || matches!(c, '.' | '_' | '-') {
                c
            } else {
                '_'
            }
        })
        .collect();
    let trimmed = cleaned.trim_matches('.');
    if trimmed.is_empty() || trimmed == "." || trimmed == ".." {
        "port".into()
    } else {
        trimmed.to_string()
    }
}

/// Derives `<game_name>` from `GIZLET_APP_ID` or the `--dir` path.
pub fn derive_game_name(app_id: Option<&str>, dir: &Path) -> String {
    if let Some(id) = app_id.map(str::trim).filter(|s| !s.is_empty()) {
        return sanitize_game_name(id);
    }
    let name = dir.file_name().and_then(|s| s.to_str()).unwrap_or("");
    let candidate = if matches!(name, "" | "payload" | "root" | "app") {
        dir.parent()
            .and_then(|p| p.file_name())
            .and_then(|s| s.to_str())
            .filter(|s| !s.is_empty())
            .unwrap_or(name)
    } else {
        name
    };
    sanitize_game_name(candidate)
}

#[cfg_attr(not(target_os = "linux"), allow(dead_code))]
fn push_alias(out: &mut Vec<String>, raw: &str, game_name: &str) {
    let trimmed = raw.trim();
    if trimmed != game_name && is_safe_segment(trimmed) && !out.iter().any(|x| x == trimmed) {
        out.push(trimmed.to_string());
    }
}

/// Extracts port directory names referenced after `/ports/` in a PortMaster launch script.
#[cfg_attr(not(target_os = "linux"), allow(dead_code))]
pub fn extract_script_port_aliases(script: &str) -> Vec<String> {
    let mut found = Vec::new();
    for line in script.lines() {
        let trimmed = line.trim_start();
        if trimmed.is_empty() || trimmed.starts_with('#') {
            continue;
        }
        let mut rest = trimmed;
        while let Some(idx) = rest.find("/ports/") {
            let prefix = &rest[..idx];
            let quoted = prefix
                .chars()
                .rev()
                .take_while(|c| !matches!(c, '=' | ';' | '\n'))
                .any(|c| matches!(c, '"' | '\''));
            let after = &rest[idx + "/ports/".len()..];
            let end = after
                .find(|c: char| {
                    matches!(
                        c,
                        '/' | '"' | '\'' | '\\' | '$' | '`' | ';' | '#' | ')' | '\r' | '\n'
                    ) || (!quoted && c.is_ascii_whitespace())
                })
                .unwrap_or(after.len());
            let candidate = after[..end].trim();
            if is_safe_segment(candidate) && !found.iter().any(|x| x == candidate) {
                found.push(candidate.to_string());
            }
            rest = &after[end..];
        }
    }
    found
}

/// Derives symlink alias names under `/pm/ports/` so unmodified PortMaster scripts
/// setting `GAMEDIR=/$directory/ports/<port>` resolve to the mounted OverlayFS root.
#[cfg_attr(not(target_os = "linux"), allow(dead_code))]
pub fn derive_port_aliases(
    app_id: Option<&str>,
    dir: &Path,
    entry: &str,
    entry_script: Option<&str>,
    game_name: &str,
) -> Vec<String> {
    let mut aliases = Vec::new();
    if let Some(id) = app_id.map(str::trim).filter(|s| !s.is_empty()) {
        if let Some(rest) = id.strip_prefix("io.portmaster.") {
            push_alias(&mut aliases, rest, game_name);
            push_alias(&mut aliases, &sanitize_game_name(rest), game_name);
        }
        if let Some((_, last)) = id.rsplit_once('.') {
            push_alias(&mut aliases, last, game_name);
            push_alias(&mut aliases, &sanitize_game_name(last), game_name);
        }
    }
    if let Some(name) = dir.file_name().and_then(|s| s.to_str()) {
        if !matches!(name, "" | "payload" | "root" | "app" | "current") {
            push_alias(&mut aliases, name, game_name);
        }
    }
    if let Some((first, _)) = entry.split_once('/') {
        push_alias(&mut aliases, first, game_name);
    }
    if let Some(script) = entry_script {
        for name in extract_script_port_aliases(script) {
            push_alias(&mut aliases, &name, game_name);
        }
    }
    aliases
}

/// Parses and validates `GIZLET_RUNTIMES_JSON`.
pub fn parse_runtimes_json(raw: Option<&str>) -> Result<Vec<EngineRuntime>, String> {
    let Some(text) = raw.map(str::trim).filter(|s| !s.is_empty()) else {
        return Ok(Vec::new());
    };
    let parsed: Vec<EngineRuntime> =
        serde_json::from_str(text).map_err(|e| format!("invalid GIZLET_RUNTIMES_JSON: {e}"))?;
    for rt in &parsed {
        if !is_safe_segment(&rt.id) {
            return Err(format!(
                "GIZLET_RUNTIMES_JSON contains unsafe runtime id {:?}",
                rt.id
            ));
        }
        if rt.path.as_os_str().is_empty() {
            return Err(format!(
                "GIZLET_RUNTIMES_JSON runtime {:?} has an empty path",
                rt.id
            ));
        }
        for name in &rt.mount_names {
            if !is_safe_segment(name) {
                return Err(format!(
                    "GIZLET_RUNTIMES_JSON runtime {:?} contains unsafe mount_name {:?}",
                    rt.id, name
                ));
            }
        }
    }
    Ok(parsed)
}

/// Returns true when `name` matches the Schema 4/5 asset slot name grammar
/// (`^[a-z0-9][a-z0-9._-]{0,31}$` without `..`).
pub fn is_valid_asset_name(name: &str) -> bool {
    let bytes = name.as_bytes();
    (1..=32).contains(&bytes.len())
        && (bytes[0].is_ascii_lowercase() || bytes[0].is_ascii_digit())
        && bytes[1..].iter().all(|&b| {
            b.is_ascii_lowercase() || b.is_ascii_digit() || matches!(b, b'.' | b'_' | b'-')
        })
        && !name.contains("..")
}

/// Validates a local asset `mount` path: normalized relative POSIX path outside `.gizlet/`,
/// or `""` (app root) for `kind == "dir"` only.
pub fn validate_local_asset_mount(mount: &str, kind: LocalAssetKind) -> Result<(), String> {
    if mount.is_empty() {
        return match kind {
            LocalAssetKind::Dir => Ok(()),
            LocalAssetKind::File => {
                Err("local asset with kind \"file\" requires a non-empty mount".into())
            }
        };
    }
    if mount.len() > 200 || mount.bytes().any(|b| b < 0x20 || b == 0x7f) {
        return Err(format!("invalid local asset mount {mount:?}"));
    }
    if mount.starts_with('/') || mount.contains(['\\', '\0', ':']) {
        return Err(format!(
            "local asset mount {mount:?} must be a normalized relative POSIX path"
        ));
    }
    for seg in mount.split('/') {
        if seg.is_empty() || seg == "." || seg == ".." {
            return Err(format!(
                "local asset mount {mount:?} must not contain empty, '.' or '..' segments"
            ));
        }
        if seg.eq_ignore_ascii_case(".gizlet") {
            return Err(format!(
                "local asset mount {mount:?} must not reference reserved .gizlet path"
            ));
        }
    }
    if !Path::new(mount)
        .components()
        .all(|c| matches!(c, Component::Normal(_)))
    {
        return Err(format!(
            "local asset mount {mount:?} contains non-normal path components"
        ));
    }
    Ok(())
}

/// Returns true when two normalized relative mount paths are identical or one is an ancestor
/// of the other (`""` is the root ancestor of every mount path).
pub fn mounts_overlap(a: &str, b: &str) -> bool {
    a == b
        || a.is_empty()
        || b.is_empty()
        || b.strip_prefix(a).is_some_and(|rest| rest.starts_with('/'))
        || a.strip_prefix(b).is_some_and(|rest| rest.starts_with('/'))
}

/// Validates a local asset host `path` structurally (absolute, non-root, no NUL or `..`).
pub fn validate_local_asset_path(path: &Path) -> Result<(), String> {
    let raw = path
        .to_str()
        .ok_or_else(|| format!("non-UTF-8 local asset path: {}", path.display()))?;
    if raw.is_empty() || !raw.starts_with('/') || raw.trim_end_matches('/').is_empty() {
        return Err(format!(
            "local asset path {raw:?} must be an absolute non-root path"
        ));
    }
    if raw.contains('\0') {
        return Err(format!("local asset path {raw:?} contains NUL byte"));
    }
    if raw.split('/').any(|seg| seg == "..") {
        return Err(format!(
            "local asset path {raw:?} must not contain '..' segments"
        ));
    }
    Ok(())
}

/// Container-side environment variable name for a bound asset slot:
/// `GIZLET_ASSET_<UPPER_SNAKE_NAME>_PATH`.
pub fn local_asset_env_var_name(asset_name: &str) -> String {
    let upper_snake: String = asset_name
        .chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() {
                c.to_ascii_uppercase()
            } else {
                '_'
            }
        })
        .collect();
    format!("GIZLET_ASSET_{upper_snake}_PATH")
}

/// Parses and validates `GIZLET_LOCAL_ASSETS_JSON`.
pub fn parse_local_assets_json(raw: Option<&str>) -> Result<Vec<LocalAsset>, String> {
    let Some(text) = raw.map(str::trim).filter(|s| !s.is_empty()) else {
        return Ok(Vec::new());
    };
    let parsed: Vec<LocalAsset> =
        serde_json::from_str(text).map_err(|e| format!("invalid GIZLET_LOCAL_ASSETS_JSON: {e}"))?;
    if parsed.len() > MAX_LOCAL_ASSETS {
        return Err(format!(
            "GIZLET_LOCAL_ASSETS_JSON allows at most {MAX_LOCAL_ASSETS} assets, got {}",
            parsed.len()
        ));
    }
    let mut seen_names = BTreeSet::new();
    let mut seen_env_vars: BTreeMap<String, &str> = BTreeMap::new();
    let mut seen_mounts: Vec<(&str, &str)> = Vec::with_capacity(parsed.len());
    for asset in &parsed {
        if !is_valid_asset_name(&asset.name) {
            return Err(format!(
                "GIZLET_LOCAL_ASSETS_JSON contains invalid asset name {:?}",
                asset.name
            ));
        }
        if !seen_names.insert(asset.name.as_str()) {
            return Err(format!(
                "GIZLET_LOCAL_ASSETS_JSON lists asset {:?} more than once",
                asset.name
            ));
        }
        let env_var = local_asset_env_var_name(&asset.name);
        if let Some(&prev_name) = seen_env_vars.get(&env_var) {
            return Err(format!(
                "GIZLET_LOCAL_ASSETS_JSON assets {:?} and {:?} collide on environment variable {}",
                prev_name, asset.name, env_var
            ));
        }
        seen_env_vars.insert(env_var, asset.name.as_str());
        validate_local_asset_mount(&asset.mount, asset.kind)
            .map_err(|e| format!("GIZLET_LOCAL_ASSETS_JSON asset {:?}: {e}", asset.name))?;
        validate_local_asset_path(&asset.path)
            .map_err(|e| format!("GIZLET_LOCAL_ASSETS_JSON asset {:?}: {e}", asset.name))?;
        for &(prev_name, prev_mount) in &seen_mounts {
            if mounts_overlap(prev_mount, &asset.mount) {
                return Err(format!(
                    "GIZLET_LOCAL_ASSETS_JSON assets {:?} ({:?}) and {:?} ({:?}) have duplicate or overlapping mount paths",
                    prev_name, prev_mount, asset.name, asset.mount
                ));
            }
        }
        seen_mounts.push((asset.name.as_str(), asset.mount.as_str()));
    }
    Ok(parsed)
}

fn non_empty_env(map: &HashMap<String, String>, key: &str) -> Option<String> {
    map.get(key)
        .map(|s| s.trim())
        .filter(|s| !s.is_empty())
        .map(ToOwned::to_owned)
}

/// Resolves the host Runtime 1 directory from an explicit `GIZLET_RUNTIME_1` value (highest
/// priority) or by probing `candidates` in order — preferring a candidate containing
/// `lib/ld-linux-aarch64.so.1`, then any existing candidate directory, and finally falling back
/// to the first candidate (or `DEFAULT_RUNTIME_1`).
pub fn resolve_runtime_1_from_candidates<P: AsRef<Path>>(
    env_value: Option<String>,
    candidates: &[P],
) -> PathBuf {
    if let Some(val) = env_value {
        return PathBuf::from(val);
    }
    for cand in candidates {
        let p = cand.as_ref();
        if p.join("lib/ld-linux-aarch64.so.1").is_file() {
            return p.to_path_buf();
        }
    }
    for cand in candidates {
        let p = cand.as_ref();
        if p.is_dir() {
            return p.to_path_buf();
        }
    }
    candidates
        .first()
        .map(|p| p.as_ref().to_path_buf())
        .unwrap_or_else(|| PathBuf::from(DEFAULT_RUNTIME_1))
}

/// Resolves the default host Runtime 1 directory by probing `/var/lib/gizlet/device/runtime/1`
/// first and falling back to `/data/device/runtime/1`.
pub fn resolve_default_runtime_1() -> PathBuf {
    resolve_runtime_1_from_candidates(None, RUNTIME_1_FALLBACKS)
}

/// Reads environment configuration from a key-value map (testable without process env mutation).
pub fn env_config_from_map(map: &HashMap<String, String>) -> Result<EnvConfig, String> {
    let runtime_1 = non_empty_env(map, "GIZLET_RUNTIME_1")
        .map(PathBuf::from)
        .unwrap_or_else(resolve_default_runtime_1);
    let runtimes = parse_runtimes_json(map.get("GIZLET_RUNTIMES_JSON").map(String::as_str))?;
    let local_assets =
        parse_local_assets_json(map.get("GIZLET_LOCAL_ASSETS_JSON").map(String::as_str))?;
    Ok(EnvConfig {
        app_id: non_empty_env(map, "GIZLET_APP_ID"),
        app_dir: non_empty_env(map, "GIZLET_APP_DIR").map(PathBuf::from),
        save_dir: non_empty_env(map, "GIZLET_SAVE_DIR").map(PathBuf::from),
        runtime_1,
        runner_root: non_empty_env(map, "GIZLET_RUNNER_ROOT").map(PathBuf::from),
        payload_root: non_empty_env(map, "GIZLET_PAYLOAD_ROOT").map(PathBuf::from),
        runtimes,
        local_assets,
        lang: non_empty_env(map, "GIZLET_LANG"),
        swap_ab: non_empty_env(map, "GIZLET_SWAP_AB"),
        input_config: non_empty_env(map, "GIZLET_INPUT_CONFIG").map(PathBuf::from),
        sdl_videodriver: non_empty_env(map, "SDL_VIDEODRIVER"),
        sdl_audiodriver: non_empty_env(map, "SDL_AUDIODRIVER"),
        broker: non_empty_env(map, "GIZLET_BROKER").map(PathBuf::from),
        uinput_sock: non_empty_env(map, "GIZLET_UINPUT_SOCK").map(PathBuf::from),
    })
}

/// Parses CLI arguments using `env` for fallback defaults.
pub fn parse_args(args: &[String], env: EnvConfig) -> Result<Command, String> {
    if args.is_empty() {
        return Err(USAGE.into());
    }
    match args[0].as_str() {
        "--help" | "-h" | "help" => return Ok(Command::Help),
        "--version" | "-V" => return Ok(Command::Version),
        "run" => {}
        other => return Err(format!("unknown subcommand {:?}\n{USAGE}", other)),
    }

    let mut dir: Option<PathBuf> = None;
    let mut entry: Option<String> = None;
    let mut save: Option<PathBuf> = None;
    let mut pass_args = Vec::new();

    let rest = &args[1..];
    let mut i = 0;
    while i < rest.len() {
        let arg = &rest[i];
        if arg == "--" {
            pass_args.extend(rest[i + 1..].iter().cloned());
            break;
        }
        if arg == "--help" || arg == "-h" {
            return Ok(Command::Help);
        }
        if let Some(val) = arg.strip_prefix("--dir=") {
            dir = Some(PathBuf::from(val));
        } else if arg == "--dir" {
            i += 1;
            let val = rest.get(i).ok_or("--dir requires a value")?;
            dir = Some(PathBuf::from(val));
        } else if let Some(val) = arg.strip_prefix("--entry=") {
            entry = Some(val.to_string());
        } else if arg == "--entry" {
            i += 1;
            let val = rest.get(i).ok_or("--entry requires a value")?;
            entry = Some(val.clone());
        } else if let Some(val) = arg.strip_prefix("--save=") {
            save = Some(PathBuf::from(val));
        } else if arg == "--save" {
            i += 1;
            let val = rest.get(i).ok_or("--save requires a value")?;
            save = Some(PathBuf::from(val));
        } else {
            return Err(format!("unexpected argument {:?}\n{USAGE}", arg));
        }
        i += 1;
    }

    let dir = dir
        .or_else(|| env.payload_root.clone())
        .or_else(|| env.app_dir.clone())
        .filter(|p| !p.as_os_str().is_empty())
        .ok_or_else(|| {
            format!("missing --dir (or GIZLET_PAYLOAD_ROOT / GIZLET_APP_DIR)\n{USAGE}")
        })?;
    let entry_raw = entry.ok_or_else(|| format!("missing --entry\n{USAGE}"))?;
    let entry = validate_entry_relpath(&entry_raw)?;
    let save = save
        .or_else(|| env.save_dir.clone())
        .filter(|p| !p.as_os_str().is_empty())
        .ok_or_else(|| format!("missing --save (or GIZLET_SAVE_DIR)\n{USAGE}"))?;
    let game_name = derive_game_name(env.app_id.as_deref(), &dir);

    Ok(Command::Run(Box::new(RunConfig {
        dir,
        entry,
        save,
        game_name,
        args: pass_args,
        env,
    })))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn s(items: &[&str]) -> Vec<String> {
        items.iter().map(|x| (*x).to_string()).collect()
    }

    #[test]
    fn parses_equals_and_space_flags_with_passthrough_args() {
        let env = env_config_from_map(&HashMap::new()).unwrap();
        let cmd = parse_args(
            &s(&[
                "run",
                "--dir=/data/apps/celeste",
                "--entry",
                "Celeste.sh",
                "--save=/data/saves/celeste",
                "--",
                "--windowed",
                "level1",
            ]),
            env,
        )
        .unwrap();

        match cmd {
            Command::Run(cfg) => {
                assert_eq!(cfg.dir, PathBuf::from("/data/apps/celeste"));
                assert_eq!(cfg.entry, "Celeste.sh");
                assert_eq!(cfg.save, PathBuf::from("/data/saves/celeste"));
                assert_eq!(cfg.game_name, "celeste");
                assert_eq!(cfg.args, s(&["--windowed", "level1"]));
                assert_eq!(cfg.env.runtime_1, resolve_default_runtime_1());
            }
            other => panic!("expected Run, got {other:?}"),
        }
    }

    #[test]
    fn env_fallbacks_and_runtime_overrides_work() {
        let mut map = HashMap::new();
        map.insert("GIZLET_APP_ID".into(), "io.portmaster.stardew".into());
        map.insert("GIZLET_PAYLOAD_ROOT".into(), "/run/gizlet/payload".into());
        map.insert(
            "GIZLET_SAVE_DIR".into(),
            "/data/profiles/abc/apps/stardew".into(),
        );
        map.insert("GIZLET_RUNTIME_1".into(), "/run/gizlet-ota-runtime".into());
        map.insert(
            "GIZLET_RUNNER_ROOT".into(),
            "/run/gizlet/mnt/io.gizlet.runtime-pm".into(),
        );
        map.insert(
            "GIZLET_RUNTIMES_JSON".into(),
            r#"[{"id":"io.gizlet.runtime-frt","mount_names":["frt_3.5.2.squashfs"],"path":"/run/gizlet/mnt/io.gizlet.runtime-frt"}]"#.into(),
        );
        map.insert(
            "GIZLET_BROKER".into(),
            "/run/gizlet/broker/0123456789abcdef.sock".into(),
        );
        map.insert(
            "GIZLET_UINPUT_SOCK".into(),
            "/run/gizlet/uinput/0123456789abcdef.sock".into(),
        );
        let env = env_config_from_map(&map).unwrap();
        let cmd = parse_args(&s(&["run", "--entry=launch.sh"]), env).unwrap();
        let Command::Run(cfg) = cmd else {
            panic!("expected Run")
        };
        assert_eq!(cfg.dir, PathBuf::from("/run/gizlet/payload"));
        assert_eq!(cfg.save, PathBuf::from("/data/profiles/abc/apps/stardew"));
        assert_eq!(cfg.game_name, "io.portmaster.stardew");
        assert_eq!(cfg.env.runtime_1, PathBuf::from("/run/gizlet-ota-runtime"));
        assert_eq!(
            cfg.env.runner_root,
            Some(PathBuf::from("/run/gizlet/mnt/io.gizlet.runtime-pm"))
        );
        assert_eq!(
            cfg.env.broker,
            Some(PathBuf::from("/run/gizlet/broker/0123456789abcdef.sock"))
        );
        assert_eq!(
            cfg.env.uinput_sock,
            Some(PathBuf::from("/run/gizlet/uinput/0123456789abcdef.sock"))
        );
        assert_eq!(cfg.env.runtimes.len(), 1);
        assert_eq!(cfg.env.runtimes[0].mount_names, vec!["frt_3.5.2.squashfs"]);
    }

    #[test]
    fn rejects_unsafe_entry_paths() {
        for bad in [
            "",
            "/bin/sh",
            "../escape.sh",
            "a/../b.sh",
            "./run.sh",
            "a//b.sh",
            "a\\b.sh",
            "C:run.sh",
        ] {
            assert!(validate_entry_relpath(bad).is_err(), "{bad} should fail");
        }
        assert!(validate_entry_relpath("bin/Launch Port.sh").is_ok());
    }

    #[test]
    fn rejects_unsafe_runtimes_json() {
        assert!(parse_runtimes_json(Some("")).unwrap().is_empty());
        assert!(parse_runtimes_json(Some("   ")).unwrap().is_empty());
        assert!(parse_runtimes_json(Some("[]")).unwrap().is_empty());
        assert!(parse_runtimes_json(Some("not json")).is_err());
        assert!(
            parse_runtimes_json(Some(r#"[{"id":"../bad","mount_names":[],"path":"/mnt"}]"#))
                .is_err()
        );
        assert!(parse_runtimes_json(Some(
            r#"[{"id":"ok","mount_names":["foo/bar"],"path":"/mnt"}]"#
        ))
        .is_err());
        assert!(
            parse_runtimes_json(Some(r#"[{"id":"ok","mount_names":[".."],"path":"/mnt"}]"#))
                .is_err()
        );
        assert!(parse_runtimes_json(Some(
            r#"[{"id":"ok","mount_names":["a.squashfs"],"path":""}]"#
        ))
        .is_err());
    }

    #[test]
    fn derives_safe_game_name_from_app_id_or_dir() {
        assert_eq!(
            derive_game_name(Some("org.example/weird:id"), Path::new("/tmp/x")),
            "org.example_weird_id"
        );
        assert_eq!(
            derive_game_name(None, Path::new("/run/gizlet/mnt/my-port/payload")),
            "my-port"
        );
        assert_eq!(derive_game_name(None, Path::new("/...")), "port");
    }

    #[test]
    fn derives_port_aliases_for_unmodified_portmaster_scripts() {
        let script = r#"
#!/bin/bash
# GAMEDIR="/roms/ports/ignored-comment"
source $controlfolder/control.txt
GAMEDIR=/$directory/ports/stardewvalley
alt_dir="/$directory/ports/Cave Story/gamedata"
cd "$GAMEDIR"
"#;
        let aliases = derive_port_aliases(
            Some("io.portmaster.stardewvalley"),
            Path::new("/run/gizlet/mnt/io.portmaster.stardewvalley/payload"),
            "Launch.sh",
            Some(script),
            "io.portmaster.stardewvalley",
        );
        assert_eq!(aliases, vec!["stardewvalley", "Cave Story"]);

        let nested = derive_port_aliases(
            Some("io.portmaster.celeste-classic"),
            Path::new("/tmp/celeste"),
            "celeste/Celeste.sh",
            None,
            "io.portmaster.celeste-classic",
        );
        assert_eq!(nested, vec!["celeste-classic", "celeste"]);
    }

    #[test]
    fn rejects_missing_required_args_and_unknown_flags() {
        let env = env_config_from_map(&HashMap::new()).unwrap();
        assert!(parse_args(&[], env.clone()).is_err());
        assert!(parse_args(&s(&["bogus"]), env.clone()).is_err());
        assert!(parse_args(&s(&["run", "--dir=/x", "--save=/s"]), env.clone()).is_err());
        assert!(parse_args(&s(&["run", "--entry=a.sh", "--save=/s"]), env.clone()).is_err());
        assert!(parse_args(&s(&["run", "--dir=/x", "--entry=a.sh"]), env.clone()).is_err());
        assert!(parse_args(&s(&["run", "--dir"]), env.clone()).is_err());
        assert!(parse_args(&s(&["run", "--unknown"]), env).is_err());
    }

    #[test]
    fn blank_uinput_sock_env_is_ignored() {
        let mut map = HashMap::new();
        map.insert("GIZLET_UINPUT_SOCK".into(), "   ".into());
        let env = env_config_from_map(&map).unwrap();
        assert_eq!(env.uinput_sock, None);
    }

    #[test]
    fn help_and_version_commands_parse() {
        let env = env_config_from_map(&HashMap::new()).unwrap();
        assert_eq!(
            parse_args(&s(&["--help"]), env.clone()).unwrap(),
            Command::Help
        );
        assert_eq!(
            parse_args(&s(&["--version"]), env.clone()).unwrap(),
            Command::Version
        );
        assert_eq!(
            parse_args(&s(&["run", "--help"]), env).unwrap(),
            Command::Help
        );
    }

    #[test]
    fn parses_valid_local_assets_json_and_backwards_compatible_empty() {
        assert!(parse_local_assets_json(None).unwrap().is_empty());
        assert!(parse_local_assets_json(Some("")).unwrap().is_empty());
        assert!(parse_local_assets_json(Some("   ")).unwrap().is_empty());
        assert!(parse_local_assets_json(Some("[]")).unwrap().is_empty());

        let root_json = r#"[
            {
                "name": "gamedata",
                "kind": "dir",
                "mount": "",
                "path": "/media/tf2/ports/GTA: San Andreas, 中文",
                "mode": "manual",
                "volume": "uuid:A81C-4F92"
            }
        ]"#;
        let parsed = parse_local_assets_json(Some(root_json)).unwrap();
        assert_eq!(
            parsed,
            vec![LocalAsset {
                name: "gamedata".into(),
                kind: LocalAssetKind::Dir,
                mount: "".into(),
                path: PathBuf::from("/media/tf2/ports/GTA: San Andreas, 中文"),
                mode: Some("manual".into()),
            }]
        );

        // Omitted mount defaults to "" for kind == "dir"; mode is optional.
        let omitted_mount = r#"[{"name":"data","kind":"dir","path":"/media/tf2/ports/gtasa"}]"#;
        let parsed_omitted = parse_local_assets_json(Some(omitted_mount)).unwrap();
        assert_eq!(parsed_omitted[0].mount, "");
        assert_eq!(parsed_omitted[0].mode, None);

        // Non-overlapping sibling directories and files coexist cleanly.
        let multi_json = r#"[
            {"name":"zh-patch","kind":"dir","mount":"patches/zh","path":"/media/tf2/mods/zh","mode":"auto"},
            {"name":"zh-tw","kind":"dir","mount":"patches/zh-tw","path":"/media/tf2/mods/zh-tw"},
            {"name":"rom1","kind":"file","mount":"rom/disc1.bin","path":"/data/cache/disc1.bin","mode":"auto"},
            {"name":"rom2","kind":"file","mount":"rom/disc2.bin","path":"/data/cache/disc2.bin","mode":"manual"}
        ]"#;
        let mut env_map = HashMap::new();
        env_map.insert("GIZLET_LOCAL_ASSETS_JSON".into(), multi_json.into());
        let env = env_config_from_map(&env_map).unwrap();
        assert_eq!(env.local_assets.len(), 4);
        assert_eq!(env.local_assets[0].kind, LocalAssetKind::Dir);
        assert_eq!(env.local_assets[2].kind, LocalAssetKind::File);
        assert_eq!(env.local_assets[2].mount, "rom/disc1.bin");
    }

    #[test]
    fn rejects_invalid_local_assets_json() {
        assert!(parse_local_assets_json(Some("not json")).is_err());
        assert!(parse_local_assets_json(Some("{}")).is_err());
        assert!(parse_local_assets_json(Some(
            r#"[{"name":"x","kind":"symlink","mount":"a","path":"/media/tf2/x"}]"#
        ))
        .is_err());

        // File kind requires non-empty mount.
        assert!(parse_local_assets_json(Some(
            r#"[{"name":"rom","kind":"file","mount":"","path":"/media/tf2/game.gba"}]"#
        ))
        .is_err());
        assert!(parse_local_assets_json(Some(
            r#"[{"name":"rom","kind":"file","path":"/media/tf2/game.gba"}]"#
        ))
        .is_err());

        // Invalid names and duplicate names.
        for bad_name in [
            "",
            "-bad",
            ".bad",
            "BadUpper",
            "a/b",
            "a..b",
            "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", // 33 chars
        ] {
            let json = format!(
                r#"[{{"name":"{bad_name}","kind":"dir","mount":"data","path":"/media/tf2/d"}}]"#
            );
            assert!(
                parse_local_assets_json(Some(&json)).is_err(),
                "name {bad_name:?} should fail"
            );
        }
        assert!(parse_local_assets_json(Some(
            r#"[
                {"name":"dup","kind":"dir","mount":"a","path":"/media/tf2/a"},
                {"name":"dup","kind":"dir","mount":"b","path":"/media/tf2/b"}
            ]"#
        ))
        .is_err());

        // Invalid mount paths.
        for bad_mount in [
            "/abs",
            "trailing/",
            "a//b",
            ".",
            "./a",
            "..",
            "../escape",
            "a/../b",
            "a\\b",
            "a:b",
            ".gizlet",
            ".gizlet/meta",
            "sub/.GIZLET/x",
            "bad\u{0000}mount",
            "bad\nmount",
        ] {
            let json = serde_json::json!([{
                "name": "slot",
                "kind": "dir",
                "mount": bad_mount,
                "path": "/media/tf2/data"
            }])
            .to_string();
            assert!(
                parse_local_assets_json(Some(&json)).is_err(),
                "mount {bad_mount:?} should fail"
            );
        }

        // Invalid host paths.
        for bad_path in [
            "",
            "relative/path",
            "/",
            "///",
            "/media/../etc",
            "/media/tf2/\0bad",
        ] {
            let json = serde_json::json!([{
                "name": "slot",
                "kind": "dir",
                "mount": "data",
                "path": bad_path
            }])
            .to_string();
            assert!(
                parse_local_assets_json(Some(&json)).is_err(),
                "path {bad_path:?} should fail"
            );
        }

        // Exceeding MAX_LOCAL_ASSETS (8) is rejected.
        let too_many: Vec<serde_json::Value> = (0..=MAX_LOCAL_ASSETS)
            .map(|i| {
                serde_json::json!({
                    "name": format!("slot{i}"),
                    "kind": "dir",
                    "mount": format!("m{i}"),
                    "path": format!("/media/tf2/d{i}")
                })
            })
            .collect();
        let json = serde_json::Value::Array(too_many).to_string();
        assert!(parse_local_assets_json(Some(&json)).is_err());
    }

    #[test]
    fn rejects_duplicate_and_overlapping_local_asset_mounts() {
        let overlapping_pairs = [
            ("", ""),
            ("", "patches/zh"),
            ("patches/zh", ""),
            ("patches/zh", "patches/zh"),
            ("patches", "patches/zh"),
            ("patches/zh", "patches"),
            ("rom", "rom/game.gba"),
            ("rom/game.gba", "rom"),
        ];
        for (m1, m2) in overlapping_pairs {
            assert!(
                mounts_overlap(m1, m2),
                "expected ({m1:?}, {m2:?}) to overlap"
            );
            let k2 = if m2.ends_with(".gba") { "file" } else { "dir" };
            let k1 = if m1.ends_with(".gba") { "file" } else { "dir" };
            let json = serde_json::json!([
                {"name": "first", "kind": k1, "mount": m1, "path": "/media/tf2/a"},
                {"name": "second", "kind": k2, "mount": m2, "path": "/media/tf2/b"}
            ])
            .to_string();
            assert!(
                parse_local_assets_json(Some(&json)).is_err(),
                "pair ({m1:?}, {m2:?}) should be rejected"
            );
        }

        for (m1, m2) in [
            ("patches/zh", "patches/zh-tw"),
            ("data", "data2"),
            ("rom/a.gba", "rom/b.gba"),
        ] {
            assert!(
                !mounts_overlap(m1, m2),
                "expected ({m1:?}, {m2:?}) NOT to overlap"
            );
        }
    }

    #[test]
    fn rejects_normalized_env_var_name_collisions() {
        for (a, b) in [("zh-patch", "zh_patch"), ("zh.patch", "zh-patch")] {
            let json = serde_json::json!([
                {"name": a, "kind": "dir", "mount": "patches/a", "path": "/media/tf2/a"},
                {"name": b, "kind": "dir", "mount": "patches/b", "path": "/media/tf2/b"}
            ])
            .to_string();
            let err = parse_local_assets_json(Some(&json)).unwrap_err();
            assert!(
                err.contains("GIZLET_ASSET_ZH_PATCH_PATH"),
                "expected env var collision error for ({a:?}, {b:?}), got: {err}"
            );
        }
    }

    #[test]
    fn runtime_1_discovery_prefers_env_then_storage_v2_then_legacy() {
        let root = std::env::temp_dir().join(format!(
            "pm-rt1-probe-test-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        let _ = std::fs::remove_dir_all(&root);
        let v2_rt1 = root.join("var/lib/gizlet/device/runtime/1");
        let legacy_rt1 = root.join("data/device/runtime/1");
        let cands = [v2_rt1.as_path(), legacy_rt1.as_path()];

        // 1. Explicit GIZLET_RUNTIME_1 always wins even when candidates do not exist.
        assert_eq!(
            resolve_runtime_1_from_candidates(Some("/run/gizlet-ota-runtime".into()), &cands),
            PathBuf::from("/run/gizlet-ota-runtime")
        );

        // 2. When neither candidate exists, fall back to the first (storage-v2) candidate.
        assert_eq!(resolve_runtime_1_from_candidates(None, &cands), v2_rt1);
        assert_eq!(
            RUNTIME_1_FALLBACKS,
            &[STORAGE_V2_RUNTIME_1, LEGACY_RUNTIME_1]
        );
        assert_eq!(DEFAULT_RUNTIME_1, "/var/lib/gizlet/device/runtime/1");

        // 3. Legacy-only host: falls back to /data/device/runtime/1.
        std::fs::create_dir_all(legacy_rt1.join("lib")).unwrap();
        std::fs::write(legacy_rt1.join("lib/ld-linux-aarch64.so.1"), b"elf").unwrap();
        assert_eq!(resolve_runtime_1_from_candidates(None, &cands), legacy_rt1);

        // 4. Empty storage-v2 stub directory does not shadow a populated legacy Runtime 1.
        std::fs::create_dir_all(&v2_rt1).unwrap();
        assert_eq!(resolve_runtime_1_from_candidates(None, &cands), legacy_rt1);

        // 5. Populated storage-v2 Runtime 1 takes precedence over legacy.
        std::fs::create_dir_all(v2_rt1.join("lib")).unwrap();
        std::fs::write(v2_rt1.join("lib/ld-linux-aarch64.so.1"), b"elf").unwrap();
        assert_eq!(resolve_runtime_1_from_candidates(None, &cands), v2_rt1);

        // 6. Explicit GIZLET_RUNTIME_1 still overrides populated storage-v2 and legacy paths.
        assert_eq!(
            resolve_runtime_1_from_candidates(Some("/custom/runtime/1".into()), &cands),
            PathBuf::from("/custom/runtime/1")
        );

        // 7. Blank GIZLET_RUNTIME_1 in env falls back to default probing.
        let mut map = HashMap::new();
        map.insert("GIZLET_RUNTIME_1".into(), "   ".into());
        let env = env_config_from_map(&map).unwrap();
        assert_eq!(env.runtime_1, resolve_default_runtime_1());

        let _ = std::fs::remove_dir_all(&root);
    }
}
