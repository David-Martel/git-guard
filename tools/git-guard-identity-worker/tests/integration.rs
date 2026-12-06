//! Black-box contract and OS containment integration tests for `git-guard-identity-worker`.

use std::ffi::OsStr;
use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::OnceLock;
use std::thread;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

const WORKER_BIN: &str = env!("CARGO_BIN_EXE_git-guard-identity-worker");
const LIMIT: usize = 1_048_576;

static CASE_COUNTER: AtomicU64 = AtomicU64::new(0);
static HELPER_EXE: OnceLock<PathBuf> = OnceLock::new();

const HELPER_SOURCE: &str = r#"
use std::env;
use std::fs;
use std::io::{self, Read, Write};
use std::process::{self, Command};
use std::thread;
use std::time::Duration;

#[cfg(windows)]
#[link(name = "kernel32")]
extern "system" {
    fn GetConsoleWindow() -> *mut std::ffi::c_void;
}

fn main() {
    let args: Vec<String> = env::args().skip(1).collect();
    match args.first().map(String::as_str) {
        Some("emit") => {
            let code: i32 = args[1].parse().expect("exit code");
            io::stdout().write_all(args[2].as_bytes()).expect("write stdout");
            io::stderr().write_all(args[3].as_bytes()).expect("write stderr");
            process::exit(code);
        }
        Some("binary_and_argv") => {
            #[cfg(windows)]
            {
                let hwnd = unsafe { GetConsoleWindow() };
                assert!(hwnd.is_null(), "expected no console window under CREATE_NO_WINDOW");
            }
            let mut stdin_buf = Vec::new();
            io::stdin().read_to_end(&mut stdin_buf).expect("read stdin");
            assert!(stdin_buf.is_empty(), "expected /dev/null or NUL stdin");

            let mut out = Vec::new();
            for item in &args[1..] {
                out.extend_from_slice(item.as_bytes());
                out.push(0);
            }
            io::stdout().write_all(&out).expect("write stdout");
            io::stderr().write_all(b"err\x00bytes").expect("write stderr");
        }
        Some("write_bytes") => {
            let stream = args[1].as_str();
            let count: usize = args[2].parse().expect("byte count");
            let buf = vec![b'x'; count];
            if stream == "stdout" {
                io::stdout().write_all(&buf).expect("write stdout");
            } else {
                io::stderr().write_all(&buf).expect("write stderr");
            }
        }
        Some("sleep") => {
            let ms: u64 = args[1].parse().expect("sleep ms");
            thread::sleep(Duration::from_millis(ms));
        }
        Some("grandchild_marker") => {
            let delay_ms: u64 = args[1].parse().expect("delay ms");
            let marker = &args[2];
            thread::sleep(Duration::from_millis(delay_ms));
            fs::write(marker, b"alive").expect("write marker");
        }
        Some("spawn_grandchild_and_sleep") => {
            let delay_ms = &args[1];
            let marker = &args[2];
            let ready = &args[3];
            let me = env::current_exe().expect("current_exe");
            let _child = Command::new(me)
                .args(["grandchild_marker", delay_ms, marker])
                .spawn()
                .expect("spawn grandchild");
            fs::write(ready, b"ready").expect("write ready");
            thread::sleep(Duration::from_secs(60));
        }
        Some("spawn_grandchild_and_exit") => {
            let delay_ms = &args[1];
            let marker = &args[2];
            let me = env::current_exe().expect("current_exe");
            let _child = Command::new(me)
                .args(["grandchild_marker", delay_ms, marker])
                .spawn()
                .expect("spawn grandchild");
            process::exit(0);
        }
        other => panic!("unknown helper mode: {other:?}"),
    }
}
"#;

struct TestDir(PathBuf);

impl TestDir {
    fn new(label: &str) -> Self {
        let base = PathBuf::from(env!("CARGO_TARGET_TMPDIR"));
        fs::create_dir_all(&base).expect("create CARGO_TARGET_TMPDIR");
        let pid = std::process::id();
        let seq = CASE_COUNTER.fetch_add(1, Ordering::Relaxed);
        let stamp = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map_or(0, |d| d.as_nanos());
        let dir = base.join(format!("{label}-{pid}-{stamp}-{seq}"));
        fs::create_dir_all(&dir).expect("create test case dir");
        Self(dir)
    }

    fn path(&self) -> &Path {
        &self.0
    }
}

impl Drop for TestDir {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

fn helper_exe() -> &'static Path {
    HELPER_EXE
        .get_or_init(|| {
            let base = PathBuf::from(env!("CARGO_TARGET_TMPDIR"));
            fs::create_dir_all(&base).expect("create target tmpdir");
            let pid = std::process::id();
            let src = base.join(format!("gg_worker_test_helper_{pid}.rs"));
            let exe_name = if cfg!(windows) {
                format!("gg_worker_test_helper_{pid}.exe")
            } else {
                format!("gg_worker_test_helper_{pid}")
            };
            let exe = base.join(exe_name);
            fs::write(&src, HELPER_SOURCE).expect("write helper source");
            let rustc = std::env::var_os("RUSTC").unwrap_or_else(|| "rustc".into());
            let status = Command::new(rustc)
                .args(["--edition=2021", "-o"])
                .arg(&exe)
                .arg(&src)
                .status()
                .expect("invoke rustc for test helper");
            assert!(status.success(), "rustc failed compiling test helper");
            let _ = fs::remove_file(&src);
            exe
        })
        .as_path()
}

fn run_worker(args: &[&OsStr]) -> std::process::Output {
    Command::new(WORKER_BIN)
        .args(args)
        .output()
        .expect("execute git-guard-identity-worker")
}

#[test]
fn cli_validation_and_help_version() {
    let help = run_worker(&[OsStr::new("--help")]);
    assert_eq!(help.status.code(), Some(0));
    assert!(String::from_utf8_lossy(&help.stdout).contains("Usage: git-guard-identity-worker"));

    let version = run_worker(&[OsStr::new("--version")]);
    assert_eq!(version.status.code(), Some(0));
    assert!(String::from_utf8_lossy(&version.stdout).contains("git-guard-identity-worker 0.1.0"));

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
        vec!["--bogus-option"],
    ] {
        let os_args: Vec<&OsStr> = bad.iter().map(OsStr::new).collect();
        let out = run_worker(&os_args);
        assert_eq!(
            out.status.code(),
            Some(2),
            "expected exit 2 for {bad:?}, stderr={}",
            String::from_utf8_lossy(&out.stderr)
        );
        assert!(
            !out.stderr.is_empty(),
            "expected usage error on stderr for {bad:?}"
        );
    }
}

#[test]
fn check_runtime_succeeds_in_real_os_containment() {
    let out = run_worker(&[OsStr::new("--check-runtime")]);
    assert_eq!(
        out.status.code(),
        Some(0),
        "stderr={}",
        String::from_utf8_lossy(&out.stderr)
    );
    assert_eq!(out.stdout, Vec::<u8>::new());
    assert_eq!(out.stderr, Vec::<u8>::new());
}

#[test]
fn captures_stdout_stderr_and_preserves_exit_codes() {
    let dir = TestDir::new("capture");
    let out_path = dir.path().join("out");
    let err_path = dir.path().join("err");
    let helper = helper_exe();

    let res0 = Command::new(WORKER_BIN)
        .args(["--timeout-seconds", "5", "--output"])
        .arg(&out_path)
        .arg("--error")
        .arg(&err_path)
        .arg("--")
        .arg(helper)
        .args(["emit", "0", "hello stdout\n", "hello stderr\n"])
        .output()
        .expect("run worker");
    assert_eq!(res0.status.code(), Some(0));
    assert_eq!(fs::read(&out_path).expect("read out"), b"hello stdout\n");
    assert_eq!(fs::read(&err_path).expect("read err"), b"hello stderr\n");

    let res7 = Command::new(WORKER_BIN)
        .args(["--timeout-seconds", "5", "--output"])
        .arg(&out_path)
        .arg("--error")
        .arg(&err_path)
        .arg("--")
        .arg(helper)
        .args(["emit", "7", "partial", "err7"])
        .output()
        .expect("run worker");
    assert_eq!(res7.status.code(), Some(7));
    assert_eq!(fs::read(&out_path).expect("read out"), b"partial");
    assert_eq!(fs::read(&err_path).expect("read err"), b"err7");
}

#[test]
fn preserves_binary_output_argv_boundaries_and_no_console() {
    let dir = TestDir::new("argv");
    let out_path = dir.path().join("out");
    let err_path = dir.path().join("err");
    let helper = helper_exe();
    let args = [
        "",
        "with spaces",
        "a\"quote",
        r"trailing\slash\",
        "Unicode-\u{03bb}",
    ];

    let res = Command::new(WORKER_BIN)
        .args(["--timeout-seconds", "5", "--output"])
        .arg(&out_path)
        .arg("--error")
        .arg(&err_path)
        .arg("--")
        .arg(helper)
        .arg("binary_and_argv")
        .args(args)
        .output()
        .expect("run worker");
    assert_eq!(
        res.status.code(),
        Some(0),
        "stderr={}",
        String::from_utf8_lossy(&res.stderr)
    );

    let mut expected = Vec::new();
    for a in args {
        expected.extend_from_slice(a.as_bytes());
        expected.push(0);
    }
    assert_eq!(fs::read(&out_path).expect("read out"), expected);
    assert_eq!(fs::read(&err_path).expect("read err"), b"err\x00bytes");
}

#[test]
fn output_limit_exact_boundary_positive_and_negative_controls() {
    let dir = TestDir::new("limit");
    let out_path = dir.path().join("out");
    let err_path = dir.path().join("err");
    let helper = helper_exe();

    // Positive control: exact 1 MiB (1,048,576 bytes) MUST pass.
    let exact = Command::new(WORKER_BIN)
        .args(["--timeout-seconds", "5", "--output"])
        .arg(&out_path)
        .arg("--error")
        .arg(&err_path)
        .arg("--")
        .arg(helper)
        .args(["write_bytes", "stdout", &LIMIT.to_string()])
        .output()
        .expect("run exact limit");
    assert_eq!(
        exact.status.code(),
        Some(0),
        "exact 1 MiB should pass, stderr={}",
        String::from_utf8_lossy(&exact.stderr)
    );
    assert_eq!(
        fs::metadata(&out_path).expect("out meta").len(),
        LIMIT as u64
    );

    // Negative control: 1 MiB + 1 byte on stdout MUST fail with 125.
    let over_stdout = Command::new(WORKER_BIN)
        .args(["--timeout-seconds", "5", "--output"])
        .arg(&out_path)
        .arg("--error")
        .arg(&err_path)
        .arg("--")
        .arg(helper)
        .args(["write_bytes", "stdout", &(LIMIT + 1).to_string()])
        .output()
        .expect("run over stdout limit");
    assert_eq!(over_stdout.status.code(), Some(125));
    assert!(String::from_utf8_lossy(&over_stdout.stderr)
        .contains("git-guard: signature supervisor failed: signature output exceeded 1 MiB"));

    // Negative control: 1 MiB + 1 byte on stderr MUST also fail with 125.
    let over_stderr = Command::new(WORKER_BIN)
        .args(["--timeout-seconds", "5", "--output"])
        .arg(&out_path)
        .arg("--error")
        .arg(&err_path)
        .arg("--")
        .arg(helper)
        .args(["write_bytes", "stderr", &(LIMIT + 1).to_string()])
        .output()
        .expect("run over stderr limit");
    assert_eq!(over_stderr.status.code(), Some(125));
    assert!(
        String::from_utf8_lossy(&over_stderr.stderr).contains("signature output exceeded 1 MiB")
    );
}

#[test]
fn timeout_exits_124_and_terminates_sleeping_grandchild() {
    let dir = TestDir::new("timeout-tree");
    let out_path = dir.path().join("out");
    let err_path = dir.path().join("err");
    let marker = dir.path().join("grandchild-survived.txt");
    let ready = dir.path().join("ready.txt");
    let helper = helper_exe();

    let started = Instant::now();
    let res = Command::new(WORKER_BIN)
        .args(["--timeout-seconds", "1", "--output"])
        .arg(&out_path)
        .arg("--error")
        .arg(&err_path)
        .arg("--")
        .arg(helper)
        .arg("spawn_grandchild_and_sleep")
        .arg("1800")
        .arg(&marker)
        .arg(&ready)
        .output()
        .expect("run timeout tree test");
    let elapsed = started.elapsed();

    assert_eq!(
        res.status.code(),
        Some(124),
        "stderr={}",
        String::from_utf8_lossy(&res.stderr)
    );
    assert!(String::from_utf8_lossy(&res.stderr)
        .contains("git-guard: signature query deadline exceeded; verification failed"));
    assert!(elapsed < Duration::from_secs(5), "elapsed={elapsed:?}");
    assert!(ready.exists(), "leader never spawned grandchild");

    thread::sleep(Duration::from_millis(1200));
    assert!(
        !marker.exists(),
        "grandchild survived timeout cleanup and wrote marker"
    );
}

#[test]
fn leader_exit_retires_surviving_grandchild() {
    let dir = TestDir::new("leader-exit-tree");
    let out_path = dir.path().join("out");
    let err_path = dir.path().join("err");
    let marker = dir.path().join("escaped.txt");
    let helper = helper_exe();

    let res = Command::new(WORKER_BIN)
        .args(["--timeout-seconds", "5", "--output"])
        .arg(&out_path)
        .arg("--error")
        .arg(&err_path)
        .arg("--")
        .arg(helper)
        .arg("spawn_grandchild_and_exit")
        .arg("1200")
        .arg(&marker)
        .output()
        .expect("run leader-exit tree test");

    assert_eq!(
        res.status.code(),
        Some(0),
        "stderr={}",
        String::from_utf8_lossy(&res.stderr)
    );
    thread::sleep(Duration::from_millis(1500));
    assert!(
        !marker.exists(),
        "grandchild survived leader exit and wrote marker"
    );
}

#[test]
fn missing_executable_exits_125_with_diagnostic() {
    let dir = TestDir::new("missing-exe");
    let out_path = dir.path().join("out");
    let err_path = dir.path().join("err");
    let bogus = dir.path().join("definitely-missing-executable-gg-12345");

    let res = Command::new(WORKER_BIN)
        .args(["--timeout-seconds", "5", "--output"])
        .arg(&out_path)
        .arg("--error")
        .arg(&err_path)
        .arg("--")
        .arg(&bogus)
        .output()
        .expect("run missing exe test");

    assert_eq!(res.status.code(), Some(125));
    assert!(
        String::from_utf8_lossy(&res.stderr).contains("git-guard: signature supervisor failed:")
    );
}

#[cfg(windows)]
#[test]
fn windows_batch_script_safe_run_and_batbadbut_rejection() {
    let dir = TestDir::new("win-cmd");
    let out_path = dir.path().join("out");
    let err_path = dir.path().join("err");
    let script = dir.path().join("echo_arg.cmd");
    fs::write(&script, "@echo off\r\necho ARG=%~1\r\nexit /b 3\r\n").expect("write cmd");

    let ok = Command::new(WORKER_BIN)
        .args(["--timeout-seconds", "5", "--output"])
        .arg(&out_path)
        .arg("--error")
        .arg(&err_path)
        .arg("--")
        .arg(&script)
        .arg("hello world")
        .output()
        .expect("run safe cmd");
    assert_eq!(
        ok.status.code(),
        Some(3),
        "stderr={}",
        String::from_utf8_lossy(&ok.stderr)
    );
    let captured =
        String::from_utf8_lossy(&fs::read(&out_path).expect("read cmd out")).into_owned();
    assert!(
        captured.contains("ARG=hello world"),
        "captured={captured:?}"
    );

    for unsafe_arg in ["bad\"quote", "bad\rline", "bad\nline"] {
        let rejected = Command::new(WORKER_BIN)
            .args(["--timeout-seconds", "5", "--output"])
            .arg(&out_path)
            .arg("--error")
            .arg(&err_path)
            .arg("--")
            .arg(&script)
            .arg(unsafe_arg)
            .output()
            .expect("run unsafe cmd");
        assert_eq!(
            rejected.status.code(),
            Some(125),
            "expected BatBadBut rejection for {unsafe_arg:?}, stderr={}",
            String::from_utf8_lossy(&rejected.stderr)
        );
        assert!(String::from_utf8_lossy(&rejected.stderr)
            .contains("unsafe character in batch script argument"));
    }
}

#[cfg(windows)]
#[test]
fn windows_batch_script_neutralizes_percent_expansion_and_command_injection() {
    let dir = TestDir::new("win-cmd-percent");
    let out_path = dir.path().join("out");
    let err_path = dir.path().join("err");
    let marker = dir.path().join("injected-marker.txt");
    let helper = helper_exe();

    // Place the .cmd shim in a directory containing spaces and `%USERNAME%` so
    // script-path escaping is exercised live alongside argument escaping.
    let shim_dir = dir.path().join("dir %USERNAME% space");
    fs::create_dir_all(&shim_dir).expect("create percent shim dir");
    let shim = shim_dir.join("forward.cmd");
    let shim_body = format!("@echo off\r\n\"{}\" %*\r\n", helper.display());
    fs::write(&shim, shim_body).expect("write forwarding cmd shim");

    let literal_args = [
        "%USERNAME%",
        "100%USERNAME%x",
        "--format=%H%x00%G?%x00%GS",
        r"C:\dir\%USERNAME%\tail\",
        r"C:\dir\plain\",
        "%USERNAME%&echo pwned",
        "!USERNAME!",
        "%GG_INJECT_TEST%",
    ];
    let inject_payload = format!("x\"&echo INJECTED > \"{}\"", marker.display());

    let res = Command::new(WORKER_BIN)
        .env("GG_INJECT_TEST", &inject_payload)
        .args(["--timeout-seconds", "5", "--output"])
        .arg(&out_path)
        .arg("--error")
        .arg(&err_path)
        .arg("--")
        .arg(&shim)
        .arg("binary_and_argv")
        .args(literal_args)
        .output()
        .expect("run batch percent round-trip");
    assert_eq!(
        res.status.code(),
        Some(0),
        "stderr={}\nchild_err={}",
        String::from_utf8_lossy(&res.stderr),
        String::from_utf8_lossy(&fs::read(&err_path).unwrap_or_default()),
    );
    assert!(
        !marker.exists(),
        "command injection positive control failed: marker file was created"
    );

    let mut expected = Vec::new();
    for arg in literal_args {
        expected.extend_from_slice(arg.as_bytes());
        expected.push(0);
    }
    assert_eq!(
        fs::read(&out_path).expect("read batch out"),
        expected,
        "batch arguments did not round-trip verbatim through cmd.exe"
    );
}

#[cfg(unix)]
#[test]
fn posix_sigterm_cancels_and_cleans_up_descendants() {
    extern "C" {
        fn kill(pid: i32, sig: i32) -> i32;
    }

    let dir = TestDir::new("sigterm");
    let out_path = dir.path().join("out");
    let err_path = dir.path().join("err");
    let marker = dir.path().join("survived-sigterm.txt");
    let ready = dir.path().join("ready.txt");
    let helper = helper_exe();

    let child = Command::new(WORKER_BIN)
        .args(["--timeout-seconds", "30", "--output"])
        .arg(&out_path)
        .arg("--error")
        .arg(&err_path)
        .arg("--")
        .arg(helper)
        .arg("spawn_grandchild_and_sleep")
        .arg("1200")
        .arg(&marker)
        .arg(&ready)
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::piped())
        .spawn()
        .expect("spawn worker for sigterm");

    let wait_ready = Instant::now();
    while !ready.exists() && wait_ready.elapsed() < Duration::from_secs(3) {
        thread::sleep(Duration::from_millis(20));
    }
    assert!(ready.exists(), "child never reached ready state");

    let pid = i32::try_from(child.id()).expect("pid fits i32");
    assert_eq!(unsafe { kill(pid, 15) }, 0, "send SIGTERM");

    let output = child.wait_with_output().expect("wait worker");
    assert_eq!(output.status.code(), Some(125));
    assert!(String::from_utf8_lossy(&output.stderr)
        .contains("git-guard: signature supervisor failed: signature worker interrupted"));

    thread::sleep(Duration::from_millis(1400));
    assert!(!marker.exists(), "grandchild survived SIGTERM cancellation");
}
