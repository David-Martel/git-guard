//! Real Git repositories with only local origins. All deletion is confined to `TempDir`.
use anyhow::{ensure, Context, Result};
use serde_json::Value;
use sha2::{Digest, Sha256};
use std::{
    fmt::Write as _,
    fs,
    path::{Path, PathBuf},
    process::{Command, Stdio},
};
use tempfile::TempDir;

struct Fixture {
    _root: TempDir,
    repo: PathBuf,
    dir: PathBuf,
}

fn sign(bundle: &Path) -> Result<()> {
    let mut hex = String::new();
    for byte in Sha256::digest(fs::read(bundle)?) {
        write!(hex, "{byte:02x}")?;
    }
    let name = bundle.file_name().context("filename")?.to_string_lossy();
    fs::write(
        bundle.with_extension("bundle.sha256"),
        format!("{hex}  {name}\n"),
    )?;
    Ok(())
}

impl Fixture {
    fn new() -> Result<Self> {
        let root = tempfile::tempdir()?;
        let repo = root.path().join("checkout");
        let base = root.path().join("preserve files");
        let dir = base.join("checkout");
        fs::create_dir(&repo)?;
        fs::create_dir_all(&dir)?;
        let f = Self {
            _root: root,
            repo,
            dir,
        };
        f.git(&["init", "-q", "-b", "main"])?;
        f.git(&[
            "config",
            "hygiene.preserveDir",
            base.to_str().context("base")?,
        ])?;
        Ok(f)
    }

    fn git(&self, args: &[&str]) -> Result<String> {
        let out = Command::new("git")
            .args(args)
            .current_dir(&self.repo)
            .stdin(Stdio::null())
            .env("GIT_AUTHOR_NAME", "Test")
            .env("GIT_COMMITTER_NAME", "Test")
            .env("GIT_AUTHOR_EMAIL", "fixture@example.invalid")
            .env("GIT_COMMITTER_EMAIL", "fixture@example.invalid")
            .output()?;
        ensure!(
            out.status.success(),
            "{args:?} failed: {}",
            String::from_utf8_lossy(&out.stderr)
        );
        Ok(String::from_utf8(out.stdout)?.trim().to_owned())
    }

    fn bundle(&self, slug: &str, advertise: Option<&str>, extra: Option<&str>) -> Result<PathBuf> {
        let tree = self.git(&["mktree"])?;
        let oid = self.git(&["commit-tree", &tree, "-m", slug])?;
        if let Some(remote) = advertise {
            self.git(&["update-ref", remote, &oid])?;
        }
        let name = format!("refs/git-guard-preserve/{slug}");
        self.git(&["update-ref", &name, &oid])?;
        let path = self
            .dir
            .join(format!("{slug}-{}.bundle", oid.get(..8).context("short")?));
        let mut args = vec!["bundle", "create", path.to_str().context("path")?, &name];
        args.extend(extra);
        self.git(&args)?;
        sign(&path)?;
        Ok(path)
    }

    fn server(&self) -> Result<()> {
        self.git(&["init", "-q", "--bare", "../server.git"])?;
        self.git(&[
            "-C",
            "../server.git",
            "fetch",
            "-q",
            "--no-tags",
            "../checkout",
            "+refs/*:refs/*",
        ])?;
        self.git(&["remote", "add", "origin", "git@fixture.invalid:server.git"])?;
        Ok(())
    }

    fn command(&self) -> Command {
        let mut cmd = Command::new(env!("CARGO_BIN_EXE_git-guard-preserve"));
        // No SSH client, keys or network. Exercise Git's actual upload-pack protocol.
        cmd.env("GIT_SSH_VARIANT", "ssh")
            .env(
                "GIT_SSH_COMMAND",
                "sh -c 'printf x >>../queries; exec git upload-pack ../server.git' fixture",
            )
            .arg("--repo")
            .arg(&self.repo);
        cmd
    }

    fn run(&self, args: &[&str], success: bool) -> Result<Value> {
        let out = self.command().args(args).output()?;
        assert_eq!(
            out.status.code(),
            Some(if success { 0 } else { 2 }),
            "{out:?}"
        );
        assert_eq!(out.stderr.is_empty(), success, "{out:?}");
        if !success {
            assert_eq!(out.stdout, b"");
            return Ok(Value::Null);
        }
        assert!(!out.stdout.contains(&b'\n'));
        let value: Value = serde_json::from_slice(&out.stdout)?;
        assert_eq!(value["schema"], "git-guard-preserve/v1");
        for key in ["bundles", "bytes", "removed_bytes", "eligible_bytes"] {
            assert!(value[key].is_u64());
        }
        assert!(value["entries"].is_array());
        assert!(value["apply"].is_boolean());
        assert!(value["inventory_only"].is_boolean());
        Ok(value)
    }
}

/// Keeps a bundle when the second advertisement withdraws the sole recovery ref.
/// Needs local Git and sh. See src/bundle.rs `remove_if_unchanged`.
#[test]
fn withdrawn_head_keeps_archive() -> Result<()> {
    let f = Fixture::new()?;
    let path = f.bundle("withdrawn", Some("refs/pull/17/head"), None)?;
    f.server()?;
    let out = f
        .command()
        .env(
            "GIT_SSH_COMMAND",
            "sh -ec 'if test -f ../queried; then git -C ../server.git update-ref -d refs/pull/17/head; fi; : >../queried; exec git upload-pack ../server.git' fixture",
        )
        .arg("--apply")
        .output()?;
    assert!(out.status.success() && out.stderr.is_empty(), "{out:?}");
    let report: Value = serde_json::from_slice(&out.stdout)?;
    assert_eq!(report["eligible_bytes"], path.metadata()?.len());
    assert_eq!(report["removed_bytes"], 0);
    assert_eq!(report["entries"][0]["decision"], "keep");
    assert_eq!(
        report["entries"][0]["reason"],
        "Origin no longer advertises this tip"
    );
    assert!(path.with_extension("bundle.sha256").is_file());
    Ok(())
}

/// Protects offline hook reporting. Detects recursion, inspection of unknown data or deletion.
/// Needs Git and temporary storage. See src/main.rs options and run.
#[test]
fn offline_inventory() -> Result<()> {
    let f = Fixture::new()?;
    fs::write(f.dir.join("unknown.bundle"), b"invalid")?;
    fs::create_dir(f.dir.join("nested.bundle"))?;
    fs::write(f.dir.join("nested.bundle/inner.bundle"), b"more")?;
    let inventory = f.run(&["--inventory-only"], true)?;
    assert_eq!(inventory["bundles"], 1);
    assert_eq!(inventory["bytes"], 7);
    assert_eq!(inventory["inventory_only"], true);
    assert_eq!(inventory["entries"], serde_json::json!([]));
    f.run(&["--inventory-only", "--apply"], false)?;
    f.run(&["--apply", "--inventory-only"], false)?;
    f.run(&["--apply"], false)?; // no remote
    f.run(&["--directory", "."], false)?;
    fs::rename(&f.dir, f.dir.with_file_name("elsewhere"))?;
    assert_eq!(f.run(&["--inventory-only"], true)?["bundles"], 0);
    f.run(
        &[
            "--inventory-only",
            "--directory",
            f.dir.to_str().context("dir")?,
        ],
        false,
    )?;
    Ok(())
}

/// Protects local-only history. Detects trusting only the first head or a stale tracking ref.
/// Needs local Git. See src/main.rs advertised and src/bundle.rs qualify.
#[test]
fn exact_origin_tip_only() -> Result<()> {
    let f = Fixture::new()?;
    let eligible = f.bundle("pr", Some("refs/pull/42/head"), None)?;
    let local = f.bundle("local", Some("refs/remotes/origin/deleted"), None)?;
    let mixed = f.bundle(
        "mixed",
        Some("refs/heads/main"),
        Some("refs/git-guard-preserve/local"),
    )?;
    let bad = f.bundle("bad", Some("refs/heads/test"), None)?;
    let tag = f.bundle("tag", Some("refs/tags/test"), None)?;
    let second = f.bundle("second", Some("refs/heads/second"), None)?;
    let bad_sidecar = bad.with_extension("bundle.sha256");
    fs::write(&bad_sidecar, b"unrelated")?;
    let broken = f.bundle("broken", Some("refs/heads/broken"), None)?;
    fs::OpenOptions::new()
        .write(true)
        .open(&broken)?
        .set_len(broken.metadata()?.len() - 1)?;
    sign(&broken)?;
    f.server()?;
    let expected = eligible.metadata()?.len() + second.metadata()?.len();
    let dry = f.run(&[], true)?;
    assert_eq!(dry["bundles"], 7);
    assert_eq!(dry["removed_bytes"], 0);
    assert_eq!(dry["eligible_bytes"], expected, "{dry}");
    assert_eq!(
        dry["entries"][3]["heads"]
            .as_array()
            .context("heads")?
            .len(),
        2
    );
    assert_eq!(dry["entries"][4]["decision"], "eligible");
    assert!(eligible.exists());
    f.run(
        &["--apply", "--directory", f.repo.to_str().context("repo")?],
        false,
    )?;
    let applied = f.run(
        &["--apply", "--directory", f.dir.to_str().context("dir")?],
        true,
    )?;
    assert_eq!(applied["removed_bytes"], expected);
    assert_eq!(applied["entries"][4]["decision"], "removed");
    assert_eq!(fs::read(f.repo.join("../queries"))?, b"xxxx"); // dry, apply, two rechecks
    assert!(!second.exists() && !second.with_extension("bundle.sha256").exists());
    assert!(!eligible.exists() && !eligible.with_extension("bundle.sha256").exists());
    for kept in [local, mixed, bad, broken, tag] {
        assert!(kept.is_file() && kept.with_extension("bundle.sha256").is_file());
    }
    assert_eq!(fs::read(&bad_sidecar)?, b"unrelated");
    Ok(())
}

/// Protects partial cleanup receipts. Detects losing the removed byte count after an unlink fails.
/// Needs Windows sharing modes and Git. See src/bundle.rs `remove_if_unchanged` and src/main.rs run.
#[cfg(windows)]
#[test]
fn locked_sidecar_preserves_receipt() -> Result<()> {
    use std::os::windows::fs::OpenOptionsExt;
    let f = Fixture::new()?;
    let eligible = f.bundle("covered", Some("refs/heads/covered"), None)?;
    f.server()?;
    let bytes = eligible.metadata()?.len();
    let manifest = eligible.with_extension("bundle.sha256");
    let lock = fs::OpenOptions::new()
        .read(true)
        .share_mode(1)
        .open(&manifest)?;
    let out = f.command().arg("--apply").output()?;
    assert_eq!(out.status.code(), Some(2), "{out:?}");
    assert_ne!(out.stderr, b"");
    let receipt: Value = serde_json::from_slice(&out.stdout)?;
    assert_eq!(receipt["removed_bytes"], bytes);
    assert_eq!(receipt["entries"][0]["decision"], "removed");
    assert!(receipt["entries"][0]["reason"]
        .as_str()
        .context("reason")?
        .contains("sidecar remains"));
    assert!(!eligible.exists() && manifest.exists());
    drop(lock);
    Ok(())
}

/// Protects independent custody. Detects local origin aliases, custom transports and lock theft.
/// Needs Git and temporary storage. See src/main.rs advertised and `RetentionLock`.
#[test]
fn refuses_local_proof_and_writer_collision() -> Result<()> {
    let f = Fixture::new()?;
    let eligible = f.bundle("test", Some("refs/heads/test"), None)?;
    f.server()?;
    let lock = f.dir.join(".git-guard-retention.lock");
    fs::create_dir(&lock)?;
    f.run(&["--apply"], false)?;
    assert!(lock.is_dir());
    fs::remove_dir(&lock)?;
    f.git(&["config", "remote.origin.uploadpack", "git-upload-pack"])?;
    f.run(&["--apply"], false)?;
    assert!(!lock.exists());
    f.git(&["config", "--unset", "remote.origin.uploadpack"])?;
    f.git(&[
        "config",
        "url...insteadOf",
        "git@fixture.invalid:server.git",
    ])?;
    f.run(&[], false)?;
    f.git(&["remote", "set-url", "origin", "."])?;
    f.run(&["--apply"], false)?;
    f.git(&["remote", "set-url", "origin", "file:///tmp/self"])?;
    f.run(&[], false)?;
    assert!(eligible.exists() && !lock.exists());
    assert!(!f.repo.join("../queries").exists());
    Ok(())
}

/// Protects audit receipts against a buffered write failure on exit.
/// Needs Linux /dev/full and Git. See src/main.rs run.
#[cfg(target_os = "linux")]
#[test]
fn full_output_sink_fails() -> Result<()> {
    let f = Fixture::new()?;
    let full = fs::OpenOptions::new().write(true).open("/dev/full")?;
    let out = f.command().arg("--inventory-only").stdout(full).output()?;
    assert_eq!(out.status.code(), Some(2));
    assert!(String::from_utf8(out.stderr)?.contains("receipt"));
    Ok(())
}

/// Protects adjacent storage. Detects link traversal under a trusted directory or in its ancestry.
/// Needs Unix symbolic links and Git. See src/bundle.rs ordinary and `check_directory`.
#[cfg(unix)]
#[test]
fn ignore_file_links_and_refuse_directory_links() -> Result<()> {
    use std::os::unix::fs::symlink;
    let f = Fixture::new()?;
    let external = f.repo.join("file");
    fs::write(&external, b"external")?;
    symlink(&external, f.dir.join("external.bundle"))?;
    assert_eq!(f.run(&["--inventory-only"], true)?["bundles"], 0);
    let alias = f.repo.join("alias");
    symlink(f.dir.parent().context("base")?, &alias)?;
    let alias_text = alias.to_str().context("alias")?;
    for suffix in ["", "/", "/.", "//./"] {
        let spelling = format!("{alias_text}{suffix}");
        f.run(&["--inventory-only", "--directory", &spelling], false)?;
        let plain = format!("{}{suffix}", f.dir.display());
        let count = f.run(&["--inventory-only", "--directory", &plain], true)?;
        assert_eq!(count["bundles"], 0);
    }
    f.run(
        &[
            "--inventory-only",
            "--directory",
            alias.join("checkout").to_str().context("alias")?,
        ],
        false,
    )?;
    // A missing default leaf is empty only when the existing prefix is trusted.
    let retained = f.bundle("retained", Some("refs/heads/retained"), None)?;
    f.server()?;
    let broken = f.repo.join("broken");
    symlink(f.repo.join("unavailable"), &broken)?;
    f.git(&[
        "config",
        "hygiene.preserveDir",
        broken.join("nested").to_str().context("path")?,
    ])?;
    f.run(&["--inventory-only"], false)?;
    f.run(&["--apply"], false)?;
    assert!(!f.repo.join("../queries").exists());
    assert!(retained.is_file());
    assert!(!f.repo.join("unavailable").exists());
    Ok(())
}
