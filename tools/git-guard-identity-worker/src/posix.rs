//! POSIX session + `waitid(WNOWAIT)` (and Linux child-subreaper) containment.
//!
//! Mirrors `posix_run()` in `hooks/common/identity_worker.py`:
//! - On Linux, establishes `prctl(PR_SET_CHILD_SUBREAPER, 1, 0, 0, 0)` (fail closed).
//! - Spawns the child in a new session (`setsid()`) with stdin=/dev/null and
//!   stdout/stderr redirected to private regular files.
//! - Polls `waitid(P_PID, child_pid, ..., WEXITED | WNOWAIT | WNOHANG)` so the
//!   leader PID remains unreaped (and its PGID unrecycled) until `killpg(SIGKILL)`.
//! - Unconditionally kills the process group, reaps the leader within
//!   `CLEANUP_SECONDS`, and on Linux reaps adopted orphans within `CLEANUP_SECONDS`.

use std::ffi::{c_int, c_ulong, OsString};
use std::fs::File;
use std::io;
use std::os::unix::process::CommandExt;
use std::path::Path;
use std::process::{Child, Command, Stdio};
use std::thread;
use std::time::{Duration, Instant};

use crate::supervisor::{
    check_cancelled, file_exceeded, mark_cancelled, SupervisorError, CLEANUP_POLL_INTERVAL,
    CLEANUP_SECONDS, EXIT_TIMEOUT, EXIT_TOOL_ERROR, POLL_INTERVAL,
};

const SIGINT: c_int = 2;
const SIGKILL: c_int = 9;
const SIGTERM: c_int = 15;
const P_PID: c_int = 1;
const WNOHANG: c_int = 1;
const WEXITED: c_int = 4;
const CLD_EXITED: c_int = 1;

#[cfg(target_os = "linux")]
const WNOWAIT: c_int = 0x0100_0000;
#[cfg(target_os = "macos")]
const WNOWAIT: c_int = 0x0000_0020;

#[cfg(target_os = "linux")]
const PR_SET_CHILD_SUBREAPER: c_int = 36;

#[cfg(target_os = "linux")]
const ESRCH: i32 = 3;
#[cfg(target_os = "linux")]
const EINTR: i32 = 4;
#[cfg(target_os = "linux")]
const ECHILD: i32 = 10;

#[cfg(target_os = "macos")]
const ESRCH: i32 = 3;
#[cfg(target_os = "macos")]
const EINTR: i32 = 4;
#[cfg(target_os = "macos")]
const ECHILD: i32 = 10;

#[cfg(all(target_os = "linux", target_pointer_width = "64"))]
#[repr(C)]
struct SigInfo {
    si_signo: c_int,
    si_errno: c_int,
    si_code: c_int,
    _pad0: c_int,
    si_pid: i32,
    si_uid: u32,
    si_status: c_int,
    _rest: [u8; 100],
}

#[cfg(all(target_os = "linux", target_pointer_width = "32"))]
#[repr(C)]
struct SigInfo {
    si_signo: c_int,
    si_errno: c_int,
    si_code: c_int,
    si_pid: i32,
    si_uid: u32,
    si_status: c_int,
    _rest: [u8; 104],
}

#[cfg(target_os = "macos")]
#[repr(C)]
struct SigInfo {
    si_signo: c_int,
    si_errno: c_int,
    si_code: c_int,
    si_pid: i32,
    si_uid: u32,
    si_status: c_int,
    _rest: [u8; 80],
}

#[cfg(any(target_os = "linux", target_os = "macos"))]
impl SigInfo {
    fn zeroed() -> Self {
        // SAFETY: `SigInfo` is a plain C struct composed solely of integer/byte arrays.
        unsafe { std::mem::zeroed() }
    }
}

extern "C" {
    fn signal(sig: c_int, handler: extern "C" fn(c_int)) -> usize;
    fn setsid() -> i32;
    fn killpg(pgrp: i32, sig: c_int) -> c_int;
    #[cfg(any(target_os = "linux", target_os = "macos"))]
    fn waitid(idtype: c_int, id: u32, infop: *mut SigInfo, options: c_int) -> c_int;
    #[cfg(target_os = "linux")]
    fn waitpid(pid: i32, status: *mut c_int, options: c_int) -> i32;
    #[cfg(target_os = "linux")]
    fn prctl(option: c_int, arg2: c_ulong, arg3: c_ulong, arg4: c_ulong, arg5: c_ulong) -> c_int;
}

extern "C" fn handle_signal(_sig: c_int) {
    mark_cancelled();
}

/// Install `SIGINT` and `SIGTERM` handlers that defer cancellation to the poll loop.
pub fn install_signal_handlers() {
    // SAFETY: `handle_signal` is async-signal-safe (only performs an atomic store).
    unsafe {
        let _ = signal(SIGINT, handle_signal);
        let _ = signal(SIGTERM, handle_signal);
    }
}

/// Run `command` inside a contained POSIX session with bounded process-group cleanup.
#[cfg(any(target_os = "linux", target_os = "macos"))]
pub fn run(
    command: &[OsString],
    timeout_seconds: u64,
    output: &Path,
    error: &Path,
) -> Result<u32, SupervisorError> {
    let (program, args) = command
        .split_first()
        .ok_or_else(|| SupervisorError::Runtime("signature command is empty".to_owned()))?;

    #[cfg(target_os = "linux")]
    enable_linux_subreaper()?;

    let stdin_file = File::open("/dev/null")?;
    let stdout_file = File::create(output)?;
    let stderr_file = File::create(error)?;

    let stdout_child = stdout_file.try_clone()?;
    let stderr_child = stderr_file.try_clone()?;

    let mut cmd = Command::new(program);
    cmd.args(args)
        .stdin(Stdio::from(stdin_file))
        .stdout(Stdio::from(stdout_child))
        .stderr(Stdio::from(stderr_child));

    // SAFETY: `setsid()` is async-signal-safe and places the child in its own
    // session and process group (`pgid == child.pid`) before `exec`.
    unsafe {
        cmd.pre_exec(|| {
            if setsid() == -1 {
                return Err(io::Error::last_os_error());
            }
            Ok(())
        });
    }

    let mut child = cmd.spawn()?;
    let poll_result = poll_child(&child, timeout_seconds, &stdout_file, &stderr_file);
    let cleanup_result = cleanup_session(&mut child);
    cleanup_result?;
    poll_result
}

#[cfg(not(any(target_os = "linux", target_os = "macos")))]
pub fn run(
    _command: &[OsString],
    _timeout_seconds: u64,
    _output: &Path,
    _error: &Path,
) -> Result<u32, SupervisorError> {
    Err(SupervisorError::Runtime(
        "this POSIX runtime lacks waitid/WNOWAIT containment".to_owned(),
    ))
}

#[cfg(target_os = "linux")]
fn enable_linux_subreaper() -> Result<(), SupervisorError> {
    // SAFETY: `PR_SET_CHILD_SUBREAPER` takes a non-zero integer flag in `arg2`.
    let rc = unsafe { prctl(PR_SET_CHILD_SUBREAPER, 1, 0, 0, 0) };
    if rc != 0 {
        return Err(SupervisorError::Io(io::Error::last_os_error()));
    }
    Ok(())
}

#[cfg(any(target_os = "linux", target_os = "macos"))]
fn poll_child(
    child: &Child,
    timeout_seconds: u64,
    stdout_file: &File,
    stderr_file: &File,
) -> Result<u32, SupervisorError> {
    let pid = child.id();
    let deadline = Instant::now() + Duration::from_secs(timeout_seconds);

    loop {
        check_cancelled()?;
        if let Some(code) = poll_waitid_nowait(pid)? {
            return Ok(code);
        }
        if file_exceeded(stdout_file)? || file_exceeded(stderr_file)? {
            return Err(SupervisorError::OutputExceeded);
        }
        if Instant::now() >= deadline {
            return Ok(u32::try_from(EXIT_TIMEOUT).unwrap_or(124));
        }
        thread::sleep(POLL_INTERVAL);
    }
}

#[cfg(any(target_os = "linux", target_os = "macos"))]
fn poll_waitid_nowait(pid: u32) -> Result<Option<u32>, SupervisorError> {
    let mut info = SigInfo::zeroed();
    // SAFETY: `info` is a valid zeroed `SigInfo` struct; `WNOWAIT` keeps the child unreaped.
    let rc = unsafe { waitid(P_PID, pid, &raw mut info, WEXITED | WNOWAIT | WNOHANG) };
    if rc == -1 {
        let err = io::Error::last_os_error();
        if err.raw_os_error() == Some(EINTR) {
            return Ok(None);
        }
        return Err(SupervisorError::Io(err));
    }
    if info.si_pid == 0 {
        return Ok(None);
    }
    let exit_code = if info.si_code == CLD_EXITED {
        u32::try_from(info.si_status)
            .unwrap_or_else(|_| u32::try_from(EXIT_TOOL_ERROR).unwrap_or(125))
    } else {
        u32::try_from(EXIT_TOOL_ERROR).unwrap_or(125)
    };
    Ok(Some(exit_code))
}

#[cfg(any(target_os = "linux", target_os = "macos"))]
fn cleanup_session(child: &mut Child) -> Result<(), SupervisorError> {
    let child_pid = i32::try_from(child.id())
        .map_err(|_| SupervisorError::Runtime("child pid exceeds i32".to_owned()))?;

    // Leader remains unreaped, so its numeric process-group ID is still owned by us.
    // SAFETY: `child_pid` is the session/group leader we spawned and have not yet reaped.
    let kill_rc = unsafe { killpg(child_pid, SIGKILL) };
    if kill_rc == -1 {
        let err = io::Error::last_os_error();
        if err.raw_os_error() != Some(ESRCH) {
            return Err(SupervisorError::Io(err));
        }
    }

    let leader_deadline = Instant::now() + Duration::from_secs(CLEANUP_SECONDS);
    loop {
        if child.try_wait()?.is_some() {
            break;
        }
        if Instant::now() >= leader_deadline {
            return Err(SupervisorError::CleanupDeadline);
        }
        thread::sleep(CLEANUP_POLL_INTERVAL);
    }

    #[cfg(target_os = "linux")]
    reap_linux_orphans()?;

    Ok(())
}

#[cfg(target_os = "linux")]
fn reap_linux_orphans() -> Result<(), SupervisorError> {
    let deadline = Instant::now() + Duration::from_secs(CLEANUP_SECONDS);
    loop {
        let mut status: c_int = 0;
        // SAFETY: Reaping any adopted descendant without blocking (`WNOHANG`).
        let adopted = unsafe { waitpid(-1, &raw mut status, WNOHANG) };
        if adopted > 0 {
            continue;
        }
        if adopted == 0 {
            if Instant::now() >= deadline {
                return Err(SupervisorError::CleanupDeadline);
            }
            thread::sleep(CLEANUP_POLL_INTERVAL);
            continue;
        }
        let err = io::Error::last_os_error();
        match err.raw_os_error() {
            Some(ECHILD) => return Ok(()),
            Some(EINTR) => continue,
            _ => return Err(SupervisorError::Io(err)),
        }
    }
}

#[cfg(all(test, target_os = "linux", target_pointer_width = "64"))]
mod tests {
    use super::*;
    use std::mem::{offset_of, size_of};

    #[test]
    fn siginfo_layout_matches_linux_64bit_abi() {
        assert_eq!(size_of::<SigInfo>(), 128);
        assert_eq!(offset_of!(SigInfo, si_signo), 0);
        assert_eq!(offset_of!(SigInfo, si_errno), 4);
        assert_eq!(offset_of!(SigInfo, si_code), 8);
        assert_eq!(offset_of!(SigInfo, si_pid), 16);
        assert_eq!(offset_of!(SigInfo, si_uid), 20);
        assert_eq!(offset_of!(SigInfo, si_status), 24);
    }
}
