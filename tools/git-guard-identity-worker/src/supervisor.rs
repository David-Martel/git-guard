//! Shared supervisor limits, cancellation flag, error types, and temp-dir RAII.

use std::fmt;
use std::fs::{self, File};
use std::io;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

/// Maximum permitted output size per stream (1 MiB).
pub const LIMIT: u64 = 1_048_576;
/// Maximum wall-clock seconds allowed for descendant cleanup.
pub const CLEANUP_SECONDS: u64 = 2;
/// Default query timeout when `--timeout-seconds` is omitted.
pub const DEFAULT_TIMEOUT_SECONDS: u64 = 30;
/// Maximum permitted `--timeout-seconds` value.
pub const MAX_TIMEOUT_SECONDS: u64 = 300;
/// Exit code when the supervised command exceeds its deadline.
pub const EXIT_TIMEOUT: i32 = 124;
/// Exit code for supervisor, runtime, interruption, or output-limit failures.
pub const EXIT_TOOL_ERROR: i32 = 125;
/// Exit code for CLI usage errors (matching Python `argparse`).
pub const EXIT_USAGE: i32 = 2;
/// Maximum representable POSIX exit status.
pub const MAX_EXIT_STATUS: u32 = 255;
/// Poll interval while waiting for the supervised process.
pub const POLL_INTERVAL: Duration = Duration::from_millis(25);
/// Poll interval while draining owned descendants during cleanup.
pub const CLEANUP_POLL_INTERVAL: Duration = Duration::from_millis(10);

static CANCELLED: AtomicBool = AtomicBool::new(false);
static TEMP_COUNTER: AtomicU64 = AtomicU64::new(0);

/// Record an external cancellation signal (`SIGINT`, `SIGTERM`, or Windows console control event).
pub fn mark_cancelled() {
    CANCELLED.store(true, Ordering::SeqCst);
}

/// Return an interruption error if a cancellation signal has been observed.
pub fn check_cancelled() -> Result<(), SupervisorError> {
    if CANCELLED.load(Ordering::SeqCst) {
        return Err(SupervisorError::Interrupted);
    }
    Ok(())
}

/// Errors reported by the bounded process supervisor.
#[derive(Debug)]
pub enum SupervisorError {
    Interrupted,
    OutputExceeded,
    CleanupDeadline,
    Runtime(String),
    Io(io::Error),
}

impl fmt::Display for SupervisorError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Interrupted => f.write_str("signature worker interrupted"),
            Self::OutputExceeded => f.write_str("signature output exceeded 1 MiB"),
            Self::CleanupDeadline => f.write_str("owned descendant cleanup deadline"),
            Self::Runtime(msg) => f.write_str(msg),
            Self::Io(err) => fmt::Display::fmt(err, f),
        }
    }
}

impl std::error::Error for SupervisorError {
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        match self {
            Self::Io(err) => Some(err),
            _ => None,
        }
    }
}

impl From<io::Error> for SupervisorError {
    fn from(err: io::Error) -> Self {
        Self::Io(err)
    }
}

/// Check whether an already-open stream file currently exceeds `LIMIT`.
///
/// Using the open `File` handle queries the live kernel file object on Windows
/// NTFS rather than a potentially stale directory-entry cache.
pub fn file_exceeded(file: &File) -> Result<bool, SupervisorError> {
    Ok(file.metadata()?.len() > LIMIT)
}

/// Check whether a captured output file at `path` exceeds `LIMIT`.
pub fn path_exceeded(path: &Path) -> Result<bool, SupervisorError> {
    Ok(fs::metadata(path)?.len() > LIMIT)
}

/// Map a raw process exit status into the worker's `0..=255` contract.
#[must_use]
pub fn normalize_exit_code(code: u32) -> i32 {
    if code <= MAX_EXIT_STATUS {
        i32::try_from(code).unwrap_or(EXIT_TOOL_ERROR)
    } else {
        EXIT_TOOL_ERROR
    }
}

/// Private temporary directory removed automatically on drop.
#[derive(Debug)]
pub struct PrivateTempDir {
    path: PathBuf,
}

impl PrivateTempDir {
    /// Create a new uniquely named directory under the OS temp root.
    pub fn new(prefix: &str) -> Result<Self, SupervisorError> {
        let base = std::env::temp_dir();
        let pid = std::process::id();
        let stamp = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map_or(0, |d| d.as_nanos());

        for _ in 0..64 {
            let seq = TEMP_COUNTER.fetch_add(1, Ordering::Relaxed);
            let candidate = base.join(format!("{prefix}{pid}-{stamp}-{seq}"));
            match create_private_dir(&candidate) {
                Ok(()) => return Ok(Self { path: candidate }),
                Err(err) if err.kind() == io::ErrorKind::AlreadyExists => {}
                Err(err) => return Err(SupervisorError::Io(err)),
            }
        }
        Err(SupervisorError::Runtime(
            "failed to allocate private temporary directory".to_owned(),
        ))
    }

    /// Return the path of the temporary directory.
    #[must_use]
    pub fn path(&self) -> &Path {
        &self.path
    }
}

impl Drop for PrivateTempDir {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.path);
    }
}

#[cfg(unix)]
fn create_private_dir(path: &Path) -> io::Result<()> {
    use std::os::unix::fs::DirBuilderExt;

    fs::DirBuilder::new().mode(0o700).create(path)
}

#[cfg(not(unix))]
fn create_private_dir(path: &Path) -> io::Result<()> {
    fs::create_dir(path)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn normalize_exit_code_bounds() {
        assert_eq!(normalize_exit_code(0), 0);
        assert_eq!(normalize_exit_code(7), 7);
        assert_eq!(normalize_exit_code(124), 124);
        assert_eq!(normalize_exit_code(255), 255);
        assert_eq!(normalize_exit_code(256), EXIT_TOOL_ERROR);
        assert_eq!(normalize_exit_code(u32::MAX), EXIT_TOOL_ERROR);
    }

    #[test]
    fn private_temp_dir_cleans_up_on_drop() {
        let path = {
            let dir = PrivateTempDir::new("gg-unit-test-").expect("temp dir created");
            let p = dir.path().to_path_buf();
            assert!(p.is_dir());
            fs::write(p.join("probe"), b"ok").expect("write inside temp dir");
            p
        };
        assert!(!path.exists());
    }
}
