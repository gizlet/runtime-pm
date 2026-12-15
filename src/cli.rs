//! CLI and environment parsing for `pm`.

use serde::Deserialize;
use std::collections::HashMap;
use std::path::{Path, PathBuf};

pub const DEFAULT_RUNTIME_1: &str = "/data/device/runtime/1";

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

/// Resolved environment inputs read by `pm`.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct EnvConfig {
    pub app_id: Option<String>,
    pub app_dir: Option<PathBuf>,
    pub save_dir: Option<PathBuf>,
    pub runtime_1: PathBuf,
    pub graphics: std::collections::BTreeMap<String, String>,
    pub runner_root: Option<PathBuf>,
    pub payload_root: Option<PathBuf>,
    pub runtimes: Vec<EngineRuntime>,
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

fn non_empty_env(map: &HashMap<String, String>, key: &str) -> Option<String> {
    map.get(key)
        .map(|s| s.trim())
        .filter(|s| !s.is_empty())
        .map(ToOwned::to_owned)
}

/// Reads environment configuration from a key-value map (testable without process env mutation).
pub fn env_config_from_map(map: &HashMap<String, String>) -> Result<EnvConfig, String> {
    let runtime_1 = non_empty_env(map, "GIZLET_RUNTIME_1")
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from(DEFAULT_RUNTIME_1));
    let runtimes = parse_runtimes_json(map.get("GIZLET_RUNTIMES_JSON").map(String::as_str))?;
    Ok(EnvConfig {
        app_id: non_empty_env(map, "GIZLET_APP_ID"),
        app_dir: non_empty_env(map, "GIZLET_APP_DIR").map(PathBuf::from),
        save_dir: non_empty_env(map, "GIZLET_SAVE_DIR").map(PathBuf::from),
        graphics: crate::graphics::diagnostic_settings(map, &runtime_1)?,
        runtime_1,
        runner_root: non_empty_env(map, "GIZLET_RUNNER_ROOT").map(PathBuf::from),
        payload_root: non_empty_env(map, "GIZLET_PAYLOAD_ROOT").map(PathBuf::from),
        runtimes,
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
                assert_eq!(cfg.env.runtime_1, PathBuf::from(DEFAULT_RUNTIME_1));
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
}
