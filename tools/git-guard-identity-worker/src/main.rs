//! Standalone bounded process supervisor for `git-guard` SSH signature queries.
//!
//! Zero external crate dependencies: pure Rust `std` with minimal Win32 FFI on
//! Windows and POSIX/Linux FFI on Unix. Provides CLI, exit-code, and diagnostic
//! parity with `hooks/common/identity_worker.py`.

mod cli;
#[cfg(unix)]
mod posix;
mod supervisor;
#[cfg(windows)]
mod windows;

use std::ffi::OsString;
use std::io::{self, Write};
use std::path::Path;
use std::process::ExitCode;

use crate::cli::{parse_args, usage_text, CliAction, SELF_CHECK_NOOP_ARG};
use crate::supervisor::{
    check_cancelled, normalize_exit_code, path_exceeded, PrivateTempDir, SupervisorError,
    EXIT_TIMEOUT, EXIT_TOOL_ERROR, EXIT_USAGE,
};

#[cfg(unix)]
use crate::posix as platform;
#[cfg(windows)]
use crate::windows as platform;

fn main() -> ExitCode {
    let code = run_main();
    ExitCode::from(u8::try_from(code).unwrap_or(125))
}

fn run_main() -> i32 {
    let action = match parse_args(std::env::args_os().skip(1)) {
        Ok(action) => action,
        Err(err) => {
            let _ = writeln!(io::stderr(), "git-guard-identity-worker: error: {err}");
            return EXIT_USAGE;
        }
    };

    match action {
        CliAction::SelfCheckNoop => 0,
        CliAction::Help => {
            let _ = io::stdout().write_all(usage_text().as_bytes());
            0
        }
        CliAction::Version => {
            let _ = writeln!(
                io::stdout(),
                "{} {}",
                env!("CARGO_PKG_NAME"),
                env!("CARGO_PKG_VERSION")
            );
            0
        }
        CliAction::CheckRuntime => {
            platform::install_signal_handlers();
            match run_check_runtime() {
                Ok(()) => 0,
                Err(err) => {
                    let _ = writeln!(
                        io::stderr(),
                        "git-guard: signature supervisor failed: {err}"
                    );
                    EXIT_TOOL_ERROR
                }
            }
        }
        CliAction::Run(cfg) => {
            platform::install_signal_handlers();
            match run_supervised(&cfg.command, cfg.timeout_seconds, &cfg.output, &cfg.error) {
                Ok(code) => code,
                Err(err) => {
                    let _ = writeln!(
                        io::stderr(),
                        "git-guard: signature supervisor failed: {err}"
                    );
                    EXIT_TOOL_ERROR
                }
            }
        }
    }
}

fn run_check_runtime() -> Result<(), SupervisorError> {
    let temp = PrivateTempDir::new("gg-identity-ready-")?;
    let out = temp.path().join("out");
    let err = temp.path().join("err");
    let exe = std::env::current_exe()?;
    let command = vec![exe.into_os_string(), OsString::from(SELF_CHECK_NOOP_ARG)];
    let code = run_supervised(&command, 2, &out, &err)?;
    if code != 0 {
        return Err(SupervisorError::Runtime(format!(
            "runtime self-check exited with status {code}"
        )));
    }
    Ok(())
}

fn run_supervised(
    command: &[OsString],
    timeout_seconds: u64,
    output: &Path,
    error: &Path,
) -> Result<i32, SupervisorError> {
    let raw_code = platform::run(command, timeout_seconds, output, error)?;
    check_cancelled()?;
    if path_exceeded(output)? || path_exceeded(error)? {
        return Err(SupervisorError::OutputExceeded);
    }
    if raw_code == u32::try_from(EXIT_TIMEOUT).unwrap_or(124) {
        let _ = writeln!(
            io::stderr(),
            "git-guard: signature query deadline exceeded; verification failed"
        );
    }
    Ok(normalize_exit_code(raw_code))
}
