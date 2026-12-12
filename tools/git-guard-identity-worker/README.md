# `git-guard-identity-worker`

Standalone, zero-dependency Rust process supervisor for `git-guard` SSH
signature verification. Ports `hooks/common/identity_worker.py` into a single
native binary with CLI, exit-code, output-limit, and OS containment parity.

## Why a standalone Rust binary

On Windows, `hooks/common/identity.sh` cannot bound native `git` / `ssh-keygen`
process trees with MSYS signals alone; it needs Win32 Job Objects with atomic
assignment at process creation. Running the Python supervisor through
`uv run --offline ... python` pays interpreter startup overhead on every push
and depends on an offline Python runtime. Compiling `git-guard-identity-worker`
removes `uv` and Python from the verification path while keeping zero external
crate dependencies (builds 100% offline with `--locked`).

## Build and install

```sh
cargo build --manifest-path tools/git-guard-identity-worker/Cargo.toml --release --locked
```

`hooks/common/identity.sh` looks for the compiled worker in priority order
(unless `GIT_GUARD_IDENTITY_WORKER_MODE=python` is set):

1. `$GIT_GUARD_IDENTITY_WORKER_BIN` — explicit path; **fails closed (exit 3)**
   if missing or not executable (never silently falls back).
2. `<git-guard-root>/tools/git-guard-identity-worker/target/release/git-guard-identity-worker[.exe]`
3. `~/.local/share/git-guard/bin/git-guard-identity-worker[.exe]` (also checks
   `%USERPROFILE%\.local\share\git-guard\bin\git-guard-identity-worker.exe` on Windows)

If no compiled binary is present on Windows, `hooks/common/identity.sh`
preserves the existing `uv` + `hooks/common/identity_worker.py` path. POSIX
hosts without `GIT_GUARD_IDENTITY_WORKER_BIN` stay on `gg_verify_native`.

## CLI contract

```text
git-guard-identity-worker [--check-runtime]
                          [--timeout-seconds INT]
                          [--output PATH]
                          [--error PATH]
                          [--] COMMAND...
```

| Option | Meaning |
| --- | --- |
| `--check-runtime` | Runs a real OS containment self-check (`current_exe --self-check-noop`) in a private temp dir with a 2 s deadline; exits `0` on success or `125` on failure |
| `--timeout-seconds <INT>` | Query deadline in seconds (`1..=300`, default `30`) |
| `--output <PATH>` | Private regular file capturing child stdout (required unless `--check-runtime`) |
| `--error <PATH>` | Private regular file capturing child stderr (required unless `--check-runtime`) |
| `-h`, `--help` | Print usage text and exit `0` |
| `-V`, `--version` | Print package name and version and exit `0` |

### Exit codes and limits

- `0..=255`: Child exit code (values outside `0..=255` map to `125`).
- `2`: CLI usage error (invalid timeout, missing required flags, unknown option).
- `124`: Query deadline exceeded (`git-guard: signature query deadline exceeded; verification failed` on stderr).
- `125`: Supervisor error, OS/runtime failure, signal interruption (`SIGINT`/`SIGTERM`/Ctrl-C), missing executable, unsafe batch-script argument, or output cap exceeded (> 1 MiB = `1,048,576` bytes on either stdout or stderr).

### OS containment guarantees

- **Windows 10+:** Creates an unnamed `JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE` Job
  object and passes both `PROC_THREAD_ATTRIBUTE_JOB_LIST` and
  `PROC_THREAD_ATTRIBUTE_HANDLE_LIST` (explicitly inheriting only `NUL`,
  `output`, and `error`) through `STARTUPINFOEXW` to `CreateProcessW` with
  `CREATE_NO_WINDOW | EXTENDED_STARTUPINFO_PRESENT`. On exit, timeout, overflow,
  or Ctrl-C/Ctrl-Break, calls `TerminateJobObject` and polls
  `QueryInformationJobObject` until `ActiveProcesses == 0` (within 2 s).
  `.cmd`/`.bat` scripts reject `"`, `\r`, `\n`, and `\0` in arguments to block
  BatBadBut command injection.
- **Linux / POSIX:** On Linux enables `prctl(PR_SET_CHILD_SUBREAPER, 1)`.
  Spawns the child in a new session (`setsid()`) and polls
  `waitid(P_PID, ..., WEXITED | WNOWAIT | WNOHANG)` so the leader's PID/PGID
  remains owned until `killpg(SIGKILL)` completes, then reaps the leader and
  (on Linux) adopted orphans within 2 s.

## Verification

```sh
cargo fmt --manifest-path tools/git-guard-identity-worker/Cargo.toml -- --check
cargo clippy --manifest-path tools/git-guard-identity-worker/Cargo.toml --all-targets --locked -- -D warnings
cargo test --manifest-path tools/git-guard-identity-worker/Cargo.toml --locked
sh tests/run.sh identity_worker_rust
```
