//! `pm`: Gizlet PortMaster shared runtime runner.

mod cli;
mod container;
mod graphics;
mod runtime;

use std::collections::HashMap;
use std::process::ExitCode;

fn run() -> Result<i32, String> {
    let env_map: HashMap<String, String> = std::env::vars().collect();
    let env_cfg = cli::env_config_from_map(&env_map)?;
    let args: Vec<String> = std::env::args().skip(1).collect();

    match cli::parse_args(&args, env_cfg)? {
        cli::Command::Help => {
            println!("{}", cli::USAGE);
            Ok(0)
        }
        cli::Command::Version => {
            println!("pm {}", env!("CARGO_PKG_VERSION"));
            Ok(0)
        }
        cli::Command::Run(cfg) => container::run_container(&cfg),
    }
}

fn main() -> ExitCode {
    match run() {
        Ok(code) => ExitCode::from(u8::try_from(code.clamp(0, 255)).unwrap_or(1)),
        Err(msg) => {
            eprintln!("pm: {msg}");
            ExitCode::from(2)
        }
    }
}
