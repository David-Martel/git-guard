//! Windows 10+ atomic Job Object process-tree containment.
//!
//! Mirrors `windows_run()` in `hooks/common/identity_worker.py`:
//! - Unnamed Job object configured with `JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE`.
//! - `STARTUPINFOEXW` with `PROC_THREAD_ATTRIBUTE_LIST` carrying both
//!   `PROC_THREAD_ATTRIBUTE_JOB_LIST` (atomic assignment before the child's
//!   first instruction) and `PROC_THREAD_ATTRIBUTE_HANDLE_LIST` (explicit
//!   inheritance of only stdin/stdout/stderr).
//! - `CREATE_NO_WINDOW | EXTENDED_STARTUPINFO_PRESENT`.
//! - Unconditional `TerminateJobObject` + `QueryInformationJobObject` drain
//!   until `ActiveProcesses == 0` within `CLEANUP_SECONDS`.

use std::ffi::{c_void, OsStr, OsString};
use std::fs::{File, OpenOptions};
use std::io;
use std::mem::{size_of, zeroed};
use std::os::windows::ffi::{OsStrExt, OsStringExt};
use std::os::windows::io::AsRawHandle;
use std::path::{Path, PathBuf};
use std::ptr::{null, null_mut};
use std::thread;
use std::time::{Duration, Instant};

use crate::supervisor::{
    check_cancelled, file_exceeded, mark_cancelled, SupervisorError, CLEANUP_POLL_INTERVAL,
    CLEANUP_SECONDS, EXIT_TIMEOUT, EXIT_TOOL_ERROR, POLL_INTERVAL,
};

type Handle = *mut c_void;
type Bool = i32;

const INVALID_HANDLE_VALUE: Handle = (-1_isize) as Handle;
const JOB_OBJECT_BASIC_ACCOUNTING_INFORMATION_CLASS: i32 = 1;
const JOB_OBJECT_EXTENDED_LIMIT_INFORMATION_CLASS: i32 = 9;
const JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE: u32 = 0x0000_2000;
const PROC_THREAD_ATTRIBUTE_HANDLE_LIST: usize = 0x0002_0002;
const PROC_THREAD_ATTRIBUTE_JOB_LIST: usize = 0x0002_000D;
const STARTF_USESTDHANDLES: u32 = 0x0000_0100;
const CREATE_NO_WINDOW: u32 = 0x0800_0000;
const EXTENDED_STARTUPINFO_PRESENT: u32 = 0x0008_0000;
const HANDLE_FLAG_INHERIT: u32 = 0x0000_0001;
const WAIT_OBJECT_0: u32 = 0x0000_0000;
const WAIT_TIMEOUT: u32 = 0x0000_0102;
const CTRL_C_EVENT: u32 = 0;
const CTRL_BREAK_EVENT: u32 = 1;
const CTRL_CLOSE_EVENT: u32 = 2;
const CTRL_SHUTDOWN_EVENT: u32 = 6;

#[repr(C)]
struct StartupInfoW {
    cb: u32,
    lp_reserved: *mut u16,
    lp_desktop: *mut u16,
    lp_title: *mut u16,
    dw_x: u32,
    dw_y: u32,
    dw_x_size: u32,
    dw_y_size: u32,
    dw_x_count_chars: u32,
    dw_y_count_chars: u32,
    dw_fill_attribute: u32,
    dw_flags: u32,
    w_show_window: u16,
    cb_reserved2: u16,
    lp_reserved2: *mut u8,
    h_std_input: Handle,
    h_std_output: Handle,
    h_std_error: Handle,
}

#[repr(C)]
struct StartupInfoExW {
    startup_info: StartupInfoW,
    lp_attribute_list: *mut c_void,
}

#[repr(C)]
struct ProcessInformation {
    h_process: Handle,
    h_thread: Handle,
    dw_process_id: u32,
    dw_thread_id: u32,
}

#[repr(C)]
struct JobObjectBasicLimitInformation {
    per_process_user_time_limit: i64,
    per_job_user_time_limit: i64,
    limit_flags: u32,
    minimum_working_set_size: usize,
    maximum_working_set_size: usize,
    active_process_limit: u32,
    affinity: usize,
    priority_class: u32,
    scheduling_class: u32,
}

#[repr(C)]
struct IoCounters {
    read_operations: u64,
    write_operations: u64,
    other_operations: u64,
    read_bytes: u64,
    write_bytes: u64,
    other_bytes: u64,
}

#[repr(C)]
struct JobObjectExtendedLimitInformation {
    basic_limit_information: JobObjectBasicLimitInformation,
    io_info: IoCounters,
    process_memory_limit: usize,
    job_memory_limit: usize,
    peak_process_memory_used: usize,
    peak_job_memory_used: usize,
}

#[repr(C)]
struct JobObjectBasicAccountingInformation {
    total_user_time: i64,
    total_kernel_time: i64,
    this_period_total_user_time: i64,
    this_period_total_kernel_time: i64,
    total_page_fault_count: u32,
    total_processes: u32,
    active_processes: u32,
    total_terminated_processes: u32,
}

#[link(name = "kernel32")]
extern "system" {
    fn CreateJobObjectW(lp_job_attributes: *const c_void, lp_name: *const u16) -> Handle;
    fn SetInformationJobObject(
        h_job: Handle,
        job_object_information_class: i32,
        lp_job_object_information: *const c_void,
        cb_job_object_information_length: u32,
    ) -> Bool;
    fn QueryInformationJobObject(
        h_job: Handle,
        job_object_information_class: i32,
        lp_job_object_information: *mut c_void,
        cb_job_object_information_length: u32,
        lp_return_length: *mut u32,
    ) -> Bool;
    fn TerminateJobObject(h_job: Handle, u_exit_code: u32) -> Bool;
    fn InitializeProcThreadAttributeList(
        lp_attribute_list: *mut c_void,
        dw_attribute_count: u32,
        dw_flags: u32,
        lp_size: *mut usize,
    ) -> Bool;
    fn UpdateProcThreadAttribute(
        lp_attribute_list: *mut c_void,
        dw_flags: u32,
        attribute: usize,
        lp_value: *const c_void,
        cb_size: usize,
        lp_previous_value: *mut c_void,
        lp_return_size: *mut usize,
    ) -> Bool;
    fn DeleteProcThreadAttributeList(lp_attribute_list: *mut c_void);
    fn SetHandleInformation(h_object: Handle, dw_mask: u32, dw_flags: u32) -> Bool;
    fn CreateProcessW(
        lp_application_name: *const u16,
        lp_command_line: *mut u16,
        lp_process_attributes: *const c_void,
        lp_thread_attributes: *const c_void,
        b_inherit_handles: Bool,
        dw_creation_flags: u32,
        lp_environment: *const c_void,
        lp_current_directory: *const u16,
        lp_startup_info: *const StartupInfoExW,
        lp_process_information: *mut ProcessInformation,
    ) -> Bool;
    fn WaitForSingleObject(h_handle: Handle, dw_milliseconds: u32) -> u32;
    fn GetExitCodeProcess(h_process: Handle, lp_exit_code: *mut u32) -> Bool;
    fn CloseHandle(h_object: Handle) -> Bool;
    fn SetConsoleCtrlHandler(
        handler_routine: Option<extern "system" fn(u32) -> Bool>,
        add: Bool,
    ) -> Bool;
}

extern "system" fn console_ctrl_handler(ctrl_type: u32) -> Bool {
    match ctrl_type {
        CTRL_C_EVENT | CTRL_BREAK_EVENT | CTRL_CLOSE_EVENT | CTRL_SHUTDOWN_EVENT => {
            mark_cancelled();
            1
        }
        _ => 0,
    }
}

/// Register the Windows console control handler for Ctrl-C / Ctrl-Break cancellation.
pub fn install_signal_handlers() {
    // SAFETY: `console_ctrl_handler` is an `extern "system"` callback that only
    // writes an `AtomicBool`. Failing on a detached process without a console is benign.
    let _ = unsafe { SetConsoleCtrlHandler(Some(console_ctrl_handler), 1) };
}

struct OwnedHandle(Handle);

impl OwnedHandle {
    fn from_raw(handle: Handle) -> Option<Self> {
        if handle.is_null() || handle == INVALID_HANDLE_VALUE {
            None
        } else {
            Some(Self(handle))
        }
    }

    fn raw(&self) -> Handle {
        self.0
    }
}

impl Drop for OwnedHandle {
    fn drop(&mut self) {
        if !self.0.is_null() && self.0 != INVALID_HANDLE_VALUE {
            // SAFETY: `self.0` is an exclusively owned Win32 handle.
            let _ = unsafe { CloseHandle(self.0) };
        }
    }
}

struct JobObject {
    handle: OwnedHandle,
    terminated: bool,
}

impl JobObject {
    fn create_kill_on_close() -> Result<Self, SupervisorError> {
        // SAFETY: Null attributes/name create an unnamed, non-inheritable Job object.
        let raw = unsafe { CreateJobObjectW(null(), null()) };
        let handle = OwnedHandle::from_raw(raw)
            .ok_or_else(|| SupervisorError::Io(io::Error::last_os_error()))?;

        // SAFETY: `JobObjectExtendedLimitInformation` is a plain C struct; zeroed is valid.
        let mut limits: JobObjectExtendedLimitInformation = unsafe { zeroed() };
        limits.basic_limit_information.limit_flags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
        let limits_len = u32::try_from(size_of::<JobObjectExtendedLimitInformation>())
            .map_err(|_| SupervisorError::Runtime("job limit struct size overflow".to_owned()))?;

        // SAFETY: `limits` points to an initialized `JobObjectExtendedLimitInformation`.
        let ok = unsafe {
            SetInformationJobObject(
                handle.raw(),
                JOB_OBJECT_EXTENDED_LIMIT_INFORMATION_CLASS,
                (&raw const limits).cast::<c_void>(),
                limits_len,
            )
        };
        if ok == 0 {
            return Err(SupervisorError::Io(io::Error::last_os_error()));
        }
        Ok(Self {
            handle,
            terminated: false,
        })
    }

    fn raw(&self) -> Handle {
        self.handle.raw()
    }

    fn terminate_and_drain(&mut self) -> Result<(), SupervisorError> {
        self.terminated = true;
        let term_code = u32::try_from(EXIT_TOOL_ERROR).unwrap_or(125);
        // SAFETY: `self.handle` is a valid Job object handle.
        if unsafe { TerminateJobObject(self.handle.raw(), term_code) } == 0 {
            return Err(SupervisorError::Io(io::Error::last_os_error()));
        }

        let accounting_len = u32::try_from(size_of::<JobObjectBasicAccountingInformation>())
            .map_err(|_| SupervisorError::Runtime("accounting struct size overflow".to_owned()))?;
        let deadline = Instant::now() + Duration::from_secs(CLEANUP_SECONDS);
        loop {
            // SAFETY: Plain C struct initialized to zero before Win32 populates it.
            let mut counts: JobObjectBasicAccountingInformation = unsafe { zeroed() };
            // SAFETY: `counts` has `accounting_len` writable bytes.
            let ok = unsafe {
                QueryInformationJobObject(
                    self.handle.raw(),
                    JOB_OBJECT_BASIC_ACCOUNTING_INFORMATION_CLASS,
                    (&raw mut counts).cast::<c_void>(),
                    accounting_len,
                    null_mut(),
                )
            };
            if ok == 0 {
                return Err(SupervisorError::Io(io::Error::last_os_error()));
            }
            if counts.active_processes == 0 {
                return Ok(());
            }
            if Instant::now() >= deadline {
                return Err(SupervisorError::CleanupDeadline);
            }
            thread::sleep(CLEANUP_POLL_INTERVAL);
        }
    }
}

impl Drop for JobObject {
    fn drop(&mut self) {
        if !self.terminated {
            let term_code = u32::try_from(EXIT_TOOL_ERROR).unwrap_or(125);
            // SAFETY: Best-effort termination before `OwnedHandle` closes the Job.
            let _ = unsafe { TerminateJobObject(self.handle.raw(), term_code) };
        }
    }
}

struct ProcThreadAttrList {
    buffer: Box<[usize]>,
    initialized: bool,
    // Kept alive on the heap at fixed addresses until AFTER `DeleteProcThreadAttributeList`.
    jobs: Box<[Handle; 1]>,
    handles: Box<[Handle; 3]>,
}

impl ProcThreadAttrList {
    fn new(job: Handle, stdio_handles: [Handle; 3]) -> Result<Self, SupervisorError> {
        let mut required_bytes: usize = 0;
        // SAFETY: Querying required attribute list buffer size with null pointer.
        let _ =
            unsafe { InitializeProcThreadAttributeList(null_mut(), 2, 0, &raw mut required_bytes) };
        if required_bytes == 0 {
            return Err(SupervisorError::Io(io::Error::last_os_error()));
        }

        let word_size = size_of::<usize>();
        let word_count = required_bytes.div_ceil(word_size);
        let mut buffer = vec![0_usize; word_count].into_boxed_slice();
        let mut capacity_bytes = word_count.saturating_mul(word_size);

        // SAFETY: `buffer` is pointer-aligned with at least `required_bytes` capacity.
        let init_ok = unsafe {
            InitializeProcThreadAttributeList(
                buffer.as_mut_ptr().cast::<c_void>(),
                2,
                0,
                &raw mut capacity_bytes,
            )
        };
        if init_ok == 0 {
            return Err(SupervisorError::Io(io::Error::last_os_error()));
        }

        let mut list = Self {
            buffer,
            initialized: true,
            jobs: Box::new([job]),
            handles: Box::new(stdio_handles),
        };

        // SAFETY: `jobs` stays pinned on the heap inside `list` until after
        // `DeleteProcThreadAttributeList` runs in `Drop`.
        let job_ok = unsafe {
            UpdateProcThreadAttribute(
                list.buffer.as_mut_ptr().cast::<c_void>(),
                0,
                PROC_THREAD_ATTRIBUTE_JOB_LIST,
                list.jobs.as_ptr().cast::<c_void>(),
                size_of::<[Handle; 1]>(),
                null_mut(),
                null_mut(),
            )
        };
        if job_ok == 0 {
            return Err(SupervisorError::Io(io::Error::last_os_error()));
        }

        // SAFETY: `handles` stays pinned on the heap inside `list` until after
        // `DeleteProcThreadAttributeList` runs in `Drop`.
        let handle_ok = unsafe {
            UpdateProcThreadAttribute(
                list.buffer.as_mut_ptr().cast::<c_void>(),
                0,
                PROC_THREAD_ATTRIBUTE_HANDLE_LIST,
                list.handles.as_ptr().cast::<c_void>(),
                size_of::<[Handle; 3]>(),
                null_mut(),
                null_mut(),
            )
        };
        if handle_ok == 0 {
            return Err(SupervisorError::Io(io::Error::last_os_error()));
        }

        Ok(list)
    }

    fn as_mut_ptr(&mut self) -> *mut c_void {
        self.buffer.as_mut_ptr().cast::<c_void>()
    }
}

impl Drop for ProcThreadAttrList {
    fn drop(&mut self) {
        if self.initialized {
            // SAFETY: `self.buffer` was initialized by `InitializeProcThreadAttributeList`
            // and is deleted before `jobs` and `handles` are freed.
            unsafe { DeleteProcThreadAttributeList(self.buffer.as_mut_ptr().cast::<c_void>()) };
            self.initialized = false;
        }
    }
}

/// Run `command` inside an unnamed kill-on-close Windows Job object.
pub fn run(
    command: &[OsString],
    timeout_seconds: u64,
    output: &Path,
    error: &Path,
) -> Result<u32, SupervisorError> {
    let (app_path, mut cmdline_wide) = prepare_launch(command)?;
    let app_wide = to_wide_nul(app_path.as_os_str())?;

    let mut job = JobObject::create_kill_on_close()?;

    let run_result = run_inside_job(
        &job,
        &app_wide,
        &mut cmdline_wide,
        timeout_seconds,
        output,
        error,
    );
    let cleanup_result = job.terminate_and_drain();
    cleanup_result?;
    run_result
}

fn run_inside_job(
    job: &JobObject,
    app_wide: &[u16],
    cmdline_wide: &mut [u16],
    timeout_seconds: u64,
    output: &Path,
    error: &Path,
) -> Result<u32, SupervisorError> {
    let stdin_file = OpenOptions::new().read(true).open("NUL")?;
    let stdout_file = File::create(output)?;
    let stderr_file = File::create(error)?;

    let stdin_handle = stdin_file.as_raw_handle().cast::<c_void>();
    let stdout_handle = stdout_file.as_raw_handle().cast::<c_void>();
    let stderr_handle = stderr_file.as_raw_handle().cast::<c_void>();
    let handles = [stdin_handle, stdout_handle, stderr_handle];
    for handle in handles {
        if handle.is_null() || handle == INVALID_HANDLE_VALUE {
            return Err(SupervisorError::Runtime(
                "signature stdio handle is unavailable".to_owned(),
            ));
        }
    }
    if stdin_handle == stdout_handle
        || stdin_handle == stderr_handle
        || stdout_handle == stderr_handle
    {
        return Err(SupervisorError::Runtime(
            "signature stdio handles must be distinct".to_owned(),
        ));
    }
    for handle in handles {
        // SAFETY: `handle` is a valid open file handle owned by this function.
        if unsafe { SetHandleInformation(handle, HANDLE_FLAG_INHERIT, HANDLE_FLAG_INHERIT) } == 0 {
            return Err(SupervisorError::Io(io::Error::last_os_error()));
        }
    }

    let mut attr_list = ProcThreadAttrList::new(job.raw(), handles)?;
    // SAFETY: Plain C struct zero-initialized before setting documented fields.
    let mut startup: StartupInfoExW = unsafe { zeroed() };
    startup.startup_info.cb = u32::try_from(size_of::<StartupInfoExW>())
        .map_err(|_| SupervisorError::Runtime("startup info size overflow".to_owned()))?;
    startup.startup_info.dw_flags = STARTF_USESTDHANDLES;
    startup.startup_info.h_std_input = stdin_handle;
    startup.startup_info.h_std_output = stdout_handle;
    startup.startup_info.h_std_error = stderr_handle;
    startup.lp_attribute_list = attr_list.as_mut_ptr();

    // SAFETY: Output struct zero-initialized before `CreateProcessW`.
    let mut proc_info: ProcessInformation = unsafe { zeroed() };
    // SAFETY: `app_wide` and `cmdline_wide` are NUL-terminated UTF-16 buffers,
    // `startup` points to a valid initialized `ProcThreadAttrList`, and `proc_info`
    // is writable.
    let created = unsafe {
        CreateProcessW(
            app_wide.as_ptr(),
            cmdline_wide.as_mut_ptr(),
            null(),
            null(),
            1,
            CREATE_NO_WINDOW | EXTENDED_STARTUPINFO_PRESENT,
            null(),
            null(),
            &raw const startup,
            &raw mut proc_info,
        )
    };
    if created == 0 {
        return Err(SupervisorError::Io(io::Error::last_os_error()));
    }

    let _thread_handle = OwnedHandle::from_raw(proc_info.h_thread);
    let process_handle = OwnedHandle::from_raw(proc_info.h_process)
        .ok_or_else(|| SupervisorError::Runtime("child process handle missing".to_owned()))?;

    let poll_ms = u32::try_from(POLL_INTERVAL.as_millis()).unwrap_or(25);
    let deadline = Instant::now() + Duration::from_secs(timeout_seconds);

    loop {
        check_cancelled()?;
        // SAFETY: `process_handle` is a valid process handle.
        let state = unsafe { WaitForSingleObject(process_handle.raw(), poll_ms) };
        if state == WAIT_OBJECT_0 {
            let mut exit_code: u32 = 0;
            // SAFETY: `process_handle` has exited; `exit_code` is writable.
            if unsafe { GetExitCodeProcess(process_handle.raw(), &raw mut exit_code) } == 0 {
                return Err(SupervisorError::Io(io::Error::last_os_error()));
            }
            return Ok(exit_code);
        }
        if state != WAIT_TIMEOUT {
            return Err(SupervisorError::Io(io::Error::last_os_error()));
        }
        if file_exceeded(&stdout_file)? || file_exceeded(&stderr_file)? {
            return Err(SupervisorError::OutputExceeded);
        }
        if Instant::now() >= deadline {
            return Ok(u32::try_from(EXIT_TIMEOUT).unwrap_or(124));
        }
    }
}

fn prepare_launch(command: &[OsString]) -> Result<(PathBuf, Vec<u16>), SupervisorError> {
    let (program, args) = command
        .split_first()
        .ok_or_else(|| SupervisorError::Runtime("signature command is empty".to_owned()))?;
    for arg in command {
        if arg.encode_wide().any(|u| u == 0) {
            return Err(SupervisorError::Runtime(
                "signature command argument contains NUL byte".to_owned(),
            ));
        }
    }

    let resolved = resolve_executable(program)?;
    if is_batch_file(&resolved) {
        validate_batch_arg(resolved.as_os_str())?;
        for arg in args {
            validate_batch_arg(arg)?;
        }
        let cmd_exe = resolve_cmd_exe()?;
        let cmdline = build_batch_cmdline(&cmd_exe, &resolved, args);
        return Ok((cmd_exe, cmdline));
    }

    let cmdline = build_windows_cmdline(resolved.as_os_str(), args);
    Ok((resolved, cmdline))
}

fn resolve_executable(program: &OsStr) -> Result<PathBuf, SupervisorError> {
    let exts = pathext_list();
    if has_path_component(program) {
        return probe_candidate(Path::new(program), &exts).ok_or_else(|| {
            SupervisorError::Runtime("signature command is unavailable".to_owned())
        });
    }

    if let Some(path_var) = std::env::var_os("PATH") {
        for dir in std::env::split_paths(&path_var) {
            if dir.as_os_str().is_empty() {
                continue;
            }
            if let Some(found) = probe_candidate(&dir.join(program), &exts) {
                return Ok(found);
            }
        }
    }

    Err(SupervisorError::Runtime(
        "signature command is unavailable".to_owned(),
    ))
}

fn resolve_cmd_exe() -> Result<PathBuf, SupervisorError> {
    if let Some(comspec) = std::env::var_os("ComSpec") {
        let p = PathBuf::from(comspec);
        if p.is_file() {
            return Ok(p);
        }
    }
    if let Some(sysroot) = std::env::var_os("SystemRoot") {
        let p = PathBuf::from(sysroot).join("System32").join("cmd.exe");
        if p.is_file() {
            return Ok(p);
        }
    }
    resolve_executable(OsStr::new("cmd.exe"))
}

fn has_path_component(program: &OsStr) -> bool {
    program
        .encode_wide()
        .any(|u| u == u16::from(b'\\') || u == u16::from(b'/') || u == u16::from(b':'))
}

fn pathext_list() -> Vec<OsString> {
    let defaults = [".COM", ".EXE", ".BAT", ".CMD"];
    let Some(raw) = std::env::var_os("PATHEXT") else {
        return defaults.iter().map(OsString::from).collect();
    };
    let parsed: Vec<OsString> = raw
        .encode_wide()
        .collect::<Vec<u16>>()
        .split(|&u| u == u16::from(b';'))
        .filter(|seg| !seg.is_empty())
        .map(OsString::from_wide)
        .collect();
    if parsed.is_empty() {
        defaults.iter().map(OsString::from).collect()
    } else {
        parsed
    }
}

fn probe_candidate(base: &Path, exts: &[OsString]) -> Option<PathBuf> {
    if base.extension().is_some() && base.is_file() {
        return Some(base.to_path_buf());
    }
    for ext in exts {
        let mut candidate = base.as_os_str().to_os_string();
        candidate.push(ext);
        let path = PathBuf::from(candidate);
        if path.is_file() {
            return Some(path);
        }
    }
    if base.is_file() {
        return Some(base.to_path_buf());
    }
    None
}

fn is_batch_file(path: &Path) -> bool {
    path.extension()
        .and_then(OsStr::to_str)
        .is_some_and(|ext| ext.eq_ignore_ascii_case("cmd") || ext.eq_ignore_ascii_case("bat"))
}

fn validate_batch_arg(arg: &OsStr) -> Result<(), SupervisorError> {
    for unit in arg.encode_wide() {
        if unit == u16::from(b'"')
            || unit == u16::from(b'\r')
            || unit == u16::from(b'\n')
            || unit == 0
        {
            return Err(SupervisorError::Runtime(
                "unsafe character in batch script argument".to_owned(),
            ));
        }
    }
    Ok(())
}

fn to_wide_nul(s: &OsStr) -> Result<Vec<u16>, SupervisorError> {
    let mut wide: Vec<u16> = s.encode_wide().collect();
    if wide.contains(&0) {
        return Err(SupervisorError::Runtime(
            "path contains NUL byte".to_owned(),
        ));
    }
    wide.push(0);
    Ok(wide)
}

/// Encode `program` and `args` into a Windows `CreateProcessW` command line
/// matching Microsoft CRT `CommandLineToArgvW` / Python `subprocess.list2cmdline`.
fn build_windows_cmdline(program: &OsStr, args: &[OsString]) -> Vec<u16> {
    let mut out = Vec::new();
    append_windows_arg(&mut out, program);
    for arg in args {
        out.push(u16::from(b' '));
        append_windows_arg(&mut out, arg);
    }
    out.push(0);
    out
}

fn append_windows_arg(out: &mut Vec<u16>, arg: &OsStr) {
    let units: Vec<u16> = arg.encode_wide().collect();
    let needs_quote = units.is_empty()
        || units
            .iter()
            .any(|&u| u == u16::from(b' ') || u == u16::from(b'\t') || u == u16::from(b'"'));
    if !needs_quote {
        out.extend_from_slice(&units);
        return;
    }

    out.push(u16::from(b'"'));
    let mut backslashes: usize = 0;
    for unit in units {
        if unit == u16::from(b'\\') {
            backslashes += 1;
        } else if unit == u16::from(b'"') {
            for _ in 0..=(backslashes * 2) {
                out.push(u16::from(b'\\'));
            }
            out.push(u16::from(b'"'));
            backslashes = 0;
        } else {
            for _ in 0..backslashes {
                out.push(u16::from(b'\\'));
            }
            backslashes = 0;
            out.push(unit);
        }
    }
    for _ in 0..(backslashes * 2) {
        out.push(u16::from(b'\\'));
    }
    out.push(u16::from(b'"'));
}

/// Append a single batch-safe quoted argument to a `cmd.exe /d /v:OFF /s /c`
/// command line.
///
/// Caller has already verified via `validate_batch_arg` that `arg` contains no
/// `"`, `\r`, `\n`, or `\0`. Splitting quoted spans around `%` as `"..."^%"..."`
/// with doubled preceding backslashes prevents `cmd.exe` `%NAME%` expansion
/// while preserving exact `CommandLineToArgvW` round-tripping for `.cmd`/`.bat`
/// shims that forward `%*` to native executables.
fn append_batch_arg(out: &mut Vec<u16>, arg: &OsStr) {
    out.push(u16::from(b'"'));
    let mut backslashes: usize = 0;
    for unit in arg.encode_wide() {
        if unit == u16::from(b'\\') {
            backslashes += 1;
        } else if unit == u16::from(b'%') {
            for _ in 0..(backslashes * 2) {
                out.push(u16::from(b'\\'));
            }
            backslashes = 0;
            out.extend("\"^%\"".encode_utf16());
        } else {
            for _ in 0..backslashes {
                out.push(u16::from(b'\\'));
            }
            backslashes = 0;
            out.push(unit);
        }
    }
    for _ in 0..(backslashes * 2) {
        out.push(u16::from(b'\\'));
    }
    out.push(u16::from(b'"'));
}

/// Build a safe `cmd.exe /d /v:OFF /s /c ""script.cmd" "arg1" ..."` command line.
///
/// Caller has already verified that `script` and every element of `args`
/// contain no `"`, `\r`, `\n`, or `\0`.
fn build_batch_cmdline(cmd_exe: &Path, script: &Path, args: &[OsString]) -> Vec<u16> {
    let mut out = Vec::new();
    append_windows_arg(&mut out, cmd_exe.as_os_str());
    out.extend(" /d /v:OFF /s /c \"".encode_utf16());
    append_batch_arg(&mut out, script.as_os_str());
    for arg in args {
        out.push(u16::from(b' '));
        append_batch_arg(&mut out, arg);
    }
    out.push(u16::from(b'"'));
    out.push(0);
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    fn decode_cmdline(wide: &[u16]) -> String {
        assert_eq!(wide.last(), Some(&0));
        String::from_utf16_lossy(&wide[..wide.len() - 1])
    }

    #[test]
    fn windows_cmdline_quoting_matches_crt_rules() {
        let args = vec![
            OsString::from(""),
            OsString::from("plain"),
            OsString::from("with spaces"),
            OsString::from("a\"quote"),
            OsString::from(r"trailing\slash\"),
            OsString::from(r#"esc\"quote"#),
            OsString::from("Unicode-\u{03bb}"),
        ];
        let encoded = build_windows_cmdline(OsStr::new(r"C:\Program Files\Git\git.exe"), &args);
        assert_eq!(
            decode_cmdline(&encoded),
            r#""C:\Program Files\Git\git.exe" "" plain "with spaces" "a\"quote" trailing\slash\ "esc\\\"quote" Unicode-λ"#
        );
    }

    #[test]
    fn batch_validation_rejects_batbadbut_characters() {
        assert!(validate_batch_arg(OsStr::new("safe arg & | < >")).is_ok());
        assert!(validate_batch_arg(OsStr::new("bad\"quote")).is_err());
        assert!(validate_batch_arg(OsStr::new("bad\rline")).is_err());
        assert!(validate_batch_arg(OsStr::new("bad\nline")).is_err());
    }

    #[test]
    fn batch_cmdline_disables_delayed_expansion_and_neutralizes_percent_vars() {
        let cmd_exe = Path::new(r"C:\Windows\System32\cmd.exe");
        let script = Path::new(r"C:\dir\%USERNAME%\shim.cmd");
        let args = vec![
            OsString::from("%USERNAME%"),
            OsString::from("100%USERNAME%x"),
            OsString::from("--format=%H%x00%G?%x00%GS"),
            OsString::from(r"C:\dir\%USERNAME%\tail\"),
            OsString::from("!USERNAME!"),
        ];
        let encoded = build_batch_cmdline(cmd_exe, script, &args);
        assert_eq!(
            decode_cmdline(&encoded),
            concat!(
                r#"C:\Windows\System32\cmd.exe /d /v:OFF /s /c ""#,
                r#""C:\dir\\"^%"USERNAME"^%"\shim.cmd""#,
                r#" ""^%"USERNAME"^%"""#,
                r#" "100"^%"USERNAME"^%"x""#,
                r#" "--format="^%"H"^%"x00"^%"G?"^%"x00"^%"GS""#,
                r#" "C:\dir\\"^%"USERNAME"^%"\tail\\""#,
                r#" "!USERNAME!"""#,
            )
        );
    }

    #[test]
    fn struct_sizes_match_win64_abi() {
        #[cfg(target_pointer_width = "64")]
        {
            assert_eq!(size_of::<StartupInfoW>(), 104);
            assert_eq!(size_of::<StartupInfoExW>(), 112);
            assert_eq!(size_of::<JobObjectBasicLimitInformation>(), 64);
            assert_eq!(size_of::<IoCounters>(), 48);
            assert_eq!(size_of::<JobObjectExtendedLimitInformation>(), 144);
            assert_eq!(size_of::<JobObjectBasicAccountingInformation>(), 48);
        }
    }
}
