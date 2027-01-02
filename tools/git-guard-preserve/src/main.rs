//! Compare preserved tips with the exact references advertised by origin.

mod bundle;
mod storage;

use anyhow::{bail, ensure, Context, Result};
use serde::Serialize;
use std::{
    collections::BTreeSet,
    env, fs,
    io::{self, Write as _},
    path::{Path, PathBuf},
    process::{Command, ExitCode},
};

const USAGE: &str =
    "git-guard-preserve --repo CHECKOUT [--directory ABSOLUTE_PATH] [--apply | --inventory-only]";

struct Options {
    repo: PathBuf,
    directory: PathBuf,
    apply: bool,
    inventory_only: bool,
    absent: bool,
}

/// Share the writer's atomic mkdir lock. A crash leaves a visible, blocking directory.
struct RetentionLock(PathBuf);

impl RetentionLock {
    fn acquire(directory: &Path) -> Result<Self> {
        let path = directory.join(".git-guard-retention.lock");
        fs::create_dir(&path)
            .context("Cannot lock preserve directory; check for an active writer")?;
        Ok(Self(path))
    }
}

impl Drop for RetentionLock {
    fn drop(&mut self) {
        if let Err(error) = fs::remove_dir(&self.0) {
            eprintln!("Could not release {}: {error}", self.0.display());
        }
    }
}

fn git(repo: &Path) -> Command {
    let mut cmd = Command::new("git");
    cmd.current_dir(repo)
        .env("GIT_TERMINAL_PROMPT", "0")
        .env("GIT_NO_LAZY_FETCH", "1")
        .env("GIT_OPTIONAL_LOCKS", "0");
    for key in [
        "GIT_DIR",
        "GIT_WORK_TREE",
        "GIT_COMMON_DIR",
        "GIT_OBJECT_DIRECTORY",
        "GIT_ALTERNATE_OBJECT_DIRECTORIES",
    ] {
        cmd.env_remove(key);
    }
    cmd
}

fn default_directory(repo: &Path) -> Result<PathBuf> {
    let config = git(repo)
        .args(["config", "--get", "hygiene.preserveDir"])
        .output()?;
    let base = match config.status.code() {
        Some(0) if config.stdout != b"\n" => {
            PathBuf::from(String::from_utf8(config.stdout)?.trim_end_matches(['\r', '\n']))
        }
        Some(0 | 1) => {
            let state = env::var_os("XDG_STATE_HOME")
                .filter(|v| !v.is_empty())
                .map(PathBuf::from)
                .or_else(|| env::home_dir().map(|p| p.join(".local/state")))
                .context("Cannot resolve Git Guard state home")?;
            state.join("git-guard/preserve")
        }
        _ => bail!("Cannot read hygiene.preserveDir"),
    };
    Ok(base.join(repo.file_name().context("A checkout name is required")?))
}

fn options() -> Result<Options> {
    let mut args = env::args_os().skip(1);
    let (mut repo, mut directory, mut apply, mut inventory_only) = (None, None, false, false);
    while let Some(arg) = args.next() {
        match arg.to_str() {
            Some("--repo") if repo.is_none() => {
                repo = Some(PathBuf::from(args.next().context(USAGE)?));
            }
            Some("--directory") if directory.is_none() => {
                directory = Some(PathBuf::from(args.next().context(USAGE)?));
            }
            Some("--apply") if !apply && !inventory_only => apply = true,
            Some("--inventory-only") if !apply && !inventory_only => inventory_only = true,
            _ => bail!(USAGE),
        }
    }
    let repo = repo.context(USAGE)?.canonicalize()?;
    let top = git(&repo).args(["rev-parse", "--show-toplevel"]).output()?;
    ensure!(
        top.status.success()
            && Path::new(String::from_utf8(top.stdout)?.trim_end_matches(['\r', '\n']))
                .canonicalize()?
                == repo,
        "Pass the root of a Git checkout"
    );
    let default = directory.is_none();
    let directory = match directory {
        Some(path) => path,
        None => default_directory(&repo)?,
    };
    let absent = !bundle::directory_exists(&directory)?;
    ensure!(default || !absent, "Missing explicit preserve directory");
    if apply && !default {
        let configured = default_directory(&repo)?;
        bundle::check_directory(&configured)?;
        ensure!(
            directory.canonicalize()? == configured.canonicalize()?,
            "Apply requires the checkout's Git Guard preserve directory"
        );
    }
    Ok(Options {
        repo,
        directory,
        apply,
        inventory_only,
        absent,
    })
}

/// Accept an SSH or HTTPS host, never the checkout itself or a local transport.
fn server_url(url: &str) -> bool {
    let Some((authority, path)) = url
        .strip_prefix("https://")
        .or_else(|| url.strip_prefix("ssh://"))
        .map_or_else(
            || url.strip_prefix("git@")?.split_once(':'),
            |rest| rest.split_once('/'),
        )
    else {
        return false;
    };
    // Only accept a plain login. Git may decode an escaped separator before
    // splitting an SSH URL, which would change the server being checked.
    let host_port = if let Some((login, server)) = authority.split_once('@') {
        if url.starts_with("git@")
            || login.is_empty()
            || !login
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b"._-".contains(&b))
        {
            return false;
        }
        server
    } else {
        authority
    };
    let host = if let Some((host, port)) = host_port.split_once(':') {
        if !port.parse::<u16>().is_ok_and(|port| port > 0) {
            return false;
        }
        host
    } else {
        host_port
    };
    let host = host.to_ascii_lowercase();
    !path.is_empty()
        && !path.starts_with(':')
        && !url.contains(['\\', '\n', '\r', ' ', '\t'])
        && host != "localhost"
        && host.split('.').any(|label| {
            label.bytes().any(|b| b.is_ascii_alphabetic())
                && !label
                    .strip_prefix("0x")
                    .is_some_and(|n| n.bytes().all(|b| b.is_ascii_hexdigit()))
        })
        && host.split('.').all(|label| {
            !label.is_empty()
                && !label.starts_with('-')
                && label
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || b == b'-')
        })
        && !host.starts_with("localhost.")
        && !host.ends_with(".localhost")
        && !host.starts_with("127.")
        && !host.starts_with("0.")
        && ["COMPUTERNAME", "HOSTNAME"]
            .iter()
            .filter_map(|name| env::var(name).ok())
            .all(|name| !host.eq_ignore_ascii_case(&name))
}

/// Protects transport selection. Detects local shortcuts and rejection of common Git URLs.
/// Needs no network. See the origin check immediately before the advertisement.
#[test]
fn remote_address_forms() {
    for url in [
        "https://github.com/example/repo",
        "git@fixture:repo",
        "ssh://git@fixture.invalid:22/repo",
    ] {
        assert!(server_url(url), "{url}");
    }
    for url in [
        ".",
        "../checkout",
        "C:/repo",
        "file:///repo",
        "git@localhost:repo",
        "ssh://user%2Fname@fixture.invalid/repo",
        "https://user?alias@fixture.invalid/repo",
        "ssh://user@name@fixture.invalid/repo",
        "git@folder/item@fixture.invalid:repo",
        "ssh://0x7f000001/repo",
        "https://127.1/repo",
        "ssh://git@127.0.0.1/repo",
        "ssh://[::1]/repo",
        "ext::git remote",
        "git@fixture.invalid:path\nfile:///other",
        "https:///path",
    ] {
        assert!(!server_url(url), "{url}");
    }
}

/// Only a server advertisement counts. Never substitute stale remote-tracking refs.
fn advertised(repo: &Path) -> Result<BTreeSet<String>> {
    let url = git(repo)
        .args(["remote", "get-url", "--all", "origin"])
        .output()?;
    ensure!(
        url.status.success()
            && server_url(std::str::from_utf8(&url.stdout)?.trim_end_matches(['\r', '\n'])),
        "Require a single HTTPS or SSH origin with a remote hostname"
    );
    ensure!(
        git(repo)
            .args([
                "config",
                "--get-regexp",
                r"^remote\.origin\.(uploadpack|vcs)$"
            ])
            .output()?
            .status
            .code()
            == Some(1),
        "Cannot trust a custom origin transport or upload-pack"
    );
    let result = git(repo)
        .env("GIT_ALLOW_PROTOCOL", "https:ssh")
        .args([
            "ls-remote",
            "--refs",
            "origin",
            "refs/heads/*",
            "refs/pull/*/head",
        ])
        .output()?;
    ensure!(result.status.success(), "Cannot query origin");
    let mut ids = BTreeSet::new();
    for line in String::from_utf8(result.stdout)?.lines() {
        let (oid, name) = line
            .split_once('\t')
            .context("Incomplete origin response")?;
        ensure!(
            matches!(oid.len(), 40 | 64) && oid.bytes().all(|c| c.is_ascii_hexdigit()),
            "Invalid origin object ID"
        );
        let pull = name
            .strip_prefix("refs/pull/")
            .and_then(|rest| rest.strip_suffix("/head"))
            .is_some_and(|n| !n.is_empty() && n.bytes().all(|c| c.is_ascii_digit()));
        if pull || name.starts_with("refs/heads/") {
            ids.insert(oid.to_owned());
        }
    }
    Ok(ids)
}

#[derive(Serialize)]
struct Report {
    schema: &'static str,
    repo: PathBuf,
    directory: PathBuf,
    apply: bool,
    inventory_only: bool,
    bundles: usize,
    bytes: u64,
    eligible_bytes: u64,
    removed_bytes: u64,
    entries: Vec<bundle::Entry>,
}

fn run() -> Result<()> {
    if env::args_os()
        .nth(1)
        .is_some_and(|arg| arg == "--storage-plan")
    {
        return storage::run();
    }
    let opts = options()?;
    let _lock = (opts.apply && !opts.absent)
        .then(|| RetentionLock::acquire(&opts.directory))
        .transpose()?;
    let mut paths = Vec::new();
    let mut bytes = 0_u64;
    if !opts.absent {
        for item in fs::read_dir(&opts.directory)? {
            let path = item?.path();
            if path.extension().is_some_and(|ext| ext == "bundle") {
                let meta = path.symlink_metadata()?;
                if opts.inventory_only && (!meta.is_file() || bundle::link(&meta)) {
                    continue;
                }
                bytes = bytes
                    .checked_add(meta.len())
                    .context("Bundle size overflow")?;
                paths.push(path);
            }
        }
    }
    let bundles = paths.len();
    if opts.inventory_only {
        paths.clear();
    }
    for path in &paths {
        ensure!(
            path.to_str().is_some(),
            "A bundle name cannot be represented in JSON"
        );
    }
    paths.sort();
    let origin = if opts.inventory_only {
        BTreeSet::new()
    } else {
        advertised(&opts.repo)?
    };
    let mut entries: Vec<_> = paths
        .into_iter()
        .map(|path| bundle::inspect(&opts.repo, path, &origin))
        .collect();
    let eligible_bytes = entries
        .iter()
        .filter(|e| e.eligible())
        .map(|e| e.bytes)
        .sum();
    let mut disposition = Ok(());
    if opts.apply && entries.iter().any(bundle::Entry::eligible) {
        for entry in entries.iter_mut().filter(|e| e.eligible()) {
            if let Err(error) = entry.remove_if_unchanged(&opts.repo, &origin) {
                entry.record_failure(&error);
                disposition = Err(error);
                break;
            }
        }
    }
    let report = Report {
        schema: "git-guard-preserve/v1",
        repo: opts.repo,
        directory: opts.directory,
        apply: opts.apply,
        inventory_only: opts.inventory_only,
        bundles,
        bytes,
        eligible_bytes,
        removed_bytes: entries
            .iter()
            .filter(|e| e.removed())
            .map(|e| e.bytes)
            .sum(),
        entries,
    };
    let mut output = io::stdout().lock();
    serde_json::to_writer(&mut output, &report).context("Cannot write preservation receipt")?;
    output
        .flush()
        .context("Cannot flush preservation receipt")?;
    disposition
}

fn main() -> ExitCode {
    if let Err(error) = run() {
        eprintln!("git-guard-preserve: {error:#}");
        return ExitCode::from(2);
    }
    ExitCode::SUCCESS
}
