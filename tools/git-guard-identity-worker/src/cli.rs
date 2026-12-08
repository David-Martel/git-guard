//! Zero-dependency CLI parser matching `hooks/common/identity_worker.py`.

use std::ffi::{OsStr, OsString};
use std::fmt;
use std::path::PathBuf;

use crate::supervisor::{DEFAULT_TIMEOUT_SECONDS, MAX_TIMEOUT_SECONDS};

/// Internal hidden argument used by `--check-runtime` to exercise real OS containment.
pub const SELF_CHECK_NOOP_ARG: &str = "--self-check-noop";

/// Parsed worker command-line action.
#[derive(Debug, PartialEq, Eq)]
pub enum CliAction {
    SelfCheckNoop,
    Help,
    Version,
    CheckRuntime,
    Run(RunConfig),
}

/// Validated arguments for supervising one command.
#[derive(Debug, PartialEq, Eq)]
pub struct RunConfig {
    pub timeout_seconds: u64,
    pub output: PathBuf,
    pub error: PathBuf,
    pub command: Vec<OsString>,
}

/// CLI argument validation error (maps to exit code 2).
#[derive(Debug, PartialEq, Eq)]
pub struct UsageError(pub String);

impl fmt::Display for UsageError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.0)
    }
}

/// Human-readable usage text printed for `-h` / `--help`.
#[must_use]
pub const fn usage_text() -> &'static str {
    "Usage: git-guard-identity-worker [--check-runtime] [--timeout-seconds INT] [--output PATH] [--error PATH] [--] COMMAND...\n\
\n\
Run one signature query with finite, owned-process cleanup.\n\
\n\
Options:\n\
      --check-runtime          Verify OS process-tree containment offline\n\
      --timeout-seconds <INT>  Query deadline in seconds (1..=300, default: 30)\n\
      --output <PATH>          Private regular file capturing stdout\n\
      --error <PATH>           Private regular file capturing stderr\n\
  -h, --help                   Print help\n\
  -V, --version                Print version\n"
}

/// Parse CLI arguments (excluding `argv[0]`).
pub fn parse_args<I>(args: I) -> Result<CliAction, UsageError>
where
    I: IntoIterator<Item = OsString>,
{
    let mut iter = args.into_iter();
    let mut state = ParseState::default();

    while let Some(arg) = iter.next() {
        if !state.saw_any_flag && arg == SELF_CHECK_NOOP_ARG {
            if iter.next().is_some() {
                return Err(UsageError(
                    "unexpected trailing arguments after --self-check-noop".to_owned(),
                ));
            }
            return Ok(CliAction::SelfCheckNoop);
        }
        if arg == "-h" || arg == "--help" {
            return Ok(CliAction::Help);
        }
        if arg == "-V" || arg == "--version" {
            return Ok(CliAction::Version);
        }
        if arg == "--" {
            state.command.extend(iter);
            break;
        }
        if !consume_option(&arg, &mut iter, &mut state)? {
            // Match Python `argparse.REMAINDER`: first positional starts the command.
            state.command.push(arg);
            state.command.extend(iter);
            break;
        }
    }

    finalize_state(state)
}

#[derive(Default)]
struct ParseState {
    check_runtime: bool,
    timeout_raw: Option<i64>,
    output: Option<PathBuf>,
    error: Option<PathBuf>,
    command: Vec<OsString>,
    saw_any_flag: bool,
}

fn consume_option<I>(arg: &OsStr, iter: &mut I, state: &mut ParseState) -> Result<bool, UsageError>
where
    I: Iterator<Item = OsString>,
{
    if arg == "--check-runtime" {
        state.saw_any_flag = true;
        state.check_runtime = true;
        return Ok(true);
    }
    if arg == "--timeout-seconds" {
        state.saw_any_flag = true;
        let raw = iter.next().ok_or_else(|| {
            UsageError("argument --timeout-seconds: expected one argument".to_owned())
        })?;
        state.timeout_raw = Some(parse_timeout_value(&raw)?);
        return Ok(true);
    }
    if let Some(val) = strip_ascii_prefix(arg, "--timeout-seconds=") {
        state.saw_any_flag = true;
        state.timeout_raw = Some(parse_timeout_value(&val)?);
        return Ok(true);
    }
    if arg == "--output" {
        state.saw_any_flag = true;
        let raw = iter
            .next()
            .ok_or_else(|| UsageError("argument --output: expected one argument".to_owned()))?;
        state.output = Some(PathBuf::from(raw));
        return Ok(true);
    }
    if let Some(val) = strip_ascii_prefix(arg, "--output=") {
        state.saw_any_flag = true;
        state.output = Some(PathBuf::from(val));
        return Ok(true);
    }
    if arg == "--error" {
        state.saw_any_flag = true;
        let raw = iter
            .next()
            .ok_or_else(|| UsageError("argument --error: expected one argument".to_owned()))?;
        state.error = Some(PathBuf::from(raw));
        return Ok(true);
    }
    if let Some(val) = strip_ascii_prefix(arg, "--error=") {
        state.saw_any_flag = true;
        state.error = Some(PathBuf::from(val));
        return Ok(true);
    }
    if is_option_like(arg) {
        return Err(UsageError(format!(
            "unrecognized arguments: {}",
            arg.to_string_lossy()
        )));
    }
    Ok(false)
}

fn finalize_state(state: ParseState) -> Result<CliAction, UsageError> {
    let timeout_seconds = match state.timeout_raw {
        None => DEFAULT_TIMEOUT_SECONDS,
        Some(value) => {
            let max_i64 = i64::try_from(MAX_TIMEOUT_SECONDS).unwrap_or(300);
            if !(1..=max_i64).contains(&value) {
                return Err(UsageError(
                    "need a command and timeout between 1 and 300 seconds".to_owned(),
                ));
            }
            u64::try_from(value).map_err(|_| {
                UsageError("need a command and timeout between 1 and 300 seconds".to_owned())
            })?
        }
    };

    if state.check_runtime {
        return Ok(CliAction::CheckRuntime);
    }

    let (Some(output_path), Some(error_path)) = (state.output, state.error) else {
        return Err(UsageError(
            "need a command and private output/error paths".to_owned(),
        ));
    };
    if state.command.is_empty() {
        return Err(UsageError(
            "need a command and private output/error paths".to_owned(),
        ));
    }

    Ok(CliAction::Run(RunConfig {
        timeout_seconds,
        output: output_path,
        error: error_path,
        command: state.command,
    }))
}

fn parse_timeout_value(raw: &OsStr) -> Result<i64, UsageError> {
    let text = raw.to_str().ok_or_else(|| {
        UsageError(format!(
            "argument --timeout-seconds: invalid int value: {:?}",
            raw.to_string_lossy()
        ))
    })?;
    text.parse::<i64>().map_err(|_| {
        UsageError(format!(
            "argument --timeout-seconds: invalid int value: '{text}'"
        ))
    })
}

fn is_option_like(arg: &OsStr) -> bool {
    let bytes = arg.as_encoded_bytes();
    bytes.len() > 1 && bytes.first() == Some(&b'-')
}

fn strip_ascii_prefix(arg: &OsStr, prefix: &str) -> Option<OsString> {
    let bytes = arg.as_encoded_bytes();
    let suffix = bytes.strip_prefix(prefix.as_bytes())?;
    // SAFETY: `prefix` is pure ASCII (specifically ending with `=`), so stripping
    // it leaves a valid encoded tail per `OsStr::as_encoded_bytes` contract.
    let tail = unsafe { OsStr::from_encoded_bytes_unchecked(suffix) };
    Some(tail.to_os_string())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn os(items: &[&str]) -> Vec<OsString> {
        items.iter().map(OsString::from).collect()
    }

    #[test]
    fn parses_standard_invocation_with_double_dash() {
        let action = parse_args(os(&[
            "--timeout-seconds",
            "15",
            "--output",
            "out.bin",
            "--error",
            "err.bin",
            "--",
            "git",
            "--help",
        ]))
        .expect("valid args");

        assert_eq!(
            action,
            CliAction::Run(RunConfig {
                timeout_seconds: 15,
                output: PathBuf::from("out.bin"),
                error: PathBuf::from("err.bin"),
                command: os(&["git", "--help"]),
            })
        );
    }

    #[test]
    fn parses_positional_remainder_without_double_dash() {
        let action = parse_args(os(&[
            "--output=out.bin",
            "--error=err.bin",
            "git",
            "-c",
            "a=b",
        ]))
        .expect("valid remainder args");

        assert_eq!(
            action,
            CliAction::Run(RunConfig {
                timeout_seconds: DEFAULT_TIMEOUT_SECONDS,
                output: PathBuf::from("out.bin"),
                error: PathBuf::from("err.bin"),
                command: os(&["git", "-c", "a=b"]),
            })
        );
    }

    #[test]
    fn parses_check_runtime_and_noop() {
        assert_eq!(
            parse_args(os(&["--check-runtime"])).expect("check-runtime"),
            CliAction::CheckRuntime
        );
        assert_eq!(
            parse_args(os(&[SELF_CHECK_NOOP_ARG])).expect("noop"),
            CliAction::SelfCheckNoop
        );
        assert_eq!(parse_args(os(&["-h"])).expect("help"), CliAction::Help);
        assert_eq!(
            parse_args(os(&["--version"])).expect("version"),
            CliAction::Version
        );
    }

    #[test]
    fn rejects_invalid_timeouts_and_missing_paths() {
        for bad in [
            vec![
                "--timeout-seconds",
                "0",
                "--output",
                "o",
                "--error",
                "e",
                "--",
                "true",
            ],
            vec![
                "--timeout-seconds",
                "301",
                "--output",
                "o",
                "--error",
                "e",
                "--",
                "true",
            ],
            vec![
                "--timeout-seconds",
                "-5",
                "--output",
                "o",
                "--error",
                "e",
                "--",
                "true",
            ],
            vec![
                "--timeout-seconds",
                "abc",
                "--output",
                "o",
                "--error",
                "e",
                "--",
                "true",
            ],
            vec!["--check-runtime", "--timeout-seconds", "0"],
            vec!["--output", "o", "--error", "e"],
            vec!["--output", "o", "--error", "e", "--"],
            vec!["--output", "o", "--", "true"],
            vec!["--error", "e", "--", "true"],
            vec!["--unknown-flag"],
        ] {
            assert!(
                parse_args(os(&bad)).is_err(),
                "expected failure for {bad:?}"
            );
        }
    }
}
