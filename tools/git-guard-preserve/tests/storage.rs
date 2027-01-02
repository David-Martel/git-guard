//! Black-box storage planning with ordinary files of known content, independent of Git.
use anyhow::{Context, Result};
use serde_json::Value;
use std::{
    fs::{self, File},
    path::Path,
    process::Command,
    time::{Duration, SystemTime},
};
use tempfile::tempdir;

fn plan(root: &Path) -> Command {
    let mut command = Command::new(env!("CARGO_BIN_EXE_git-guard-preserve"));
    command
        .current_dir(root)
        .args(["--storage-plan", "--root"])
        .arg(root);
    command
}

fn refused(command: &mut Command) -> Result<()> {
    let out = command.output()?;
    assert_eq!(out.status.code(), Some(2), "{out:?}");
    assert_eq!(out.stdout, b"");
    assert_ne!(out.stderr, b"");
    Ok(())
}

/// Protects: one archive key per exact content across roots.
/// Detects: name/size-only comparison, missing legacy files, double counting and age-based deletion.
/// Needs: two local temporary directories. Breadcrumb: src/storage.rs.
#[test]
fn identical_bytes_share_an_archive_key() -> Result<()> {
    let first = tempdir()?;
    let second = tempdir()?;
    let repo = first.path().join("repo");
    fs::create_dir_all(repo.join("nested"))?;
    let old = repo.join("one.bundle");
    fs::write(&old, b"abc")?;
    File::options()
        .write(true)
        .open(&old)?
        .set_modified(SystemTime::now() - Duration::from_hours(8 * 24))?;
    fs::write(repo.join("one.bundle.sha256"), b"unverified")?;
    fs::write(repo.join("nested/skip.bundle"), b"skip")?;
    fs::write(second.path().join("same bytes.bundle"), b"abc")?;
    File::options()
        .write(true)
        .open(second.path().join("same bytes.bundle"))?
        .set_modified(SystemTime::now() + Duration::from_hours(24))?;
    fs::write(second.path().join("one.bundle"), b"abd")?;
    let out = plan(first.path())
        .arg("--root")
        .arg(second.path())
        .output()?;
    assert!(out.status.success(), "{out:?}");
    assert_eq!(out.stderr, b"");
    let result: Value = serde_json::from_slice(&out.stdout)?;
    assert_eq!(result["schema"], "git-guard-storage-plan/v1");
    assert_eq!(result["grace_days"], 7);
    assert_eq!(result["copies"], 3);
    assert_eq!(result["bytes"], 9);
    assert_eq!(result["unique_bytes"], 6);
    assert_eq!(result["duplicate_bytes"], 3);
    assert_eq!(result["past_grace_bytes"], 3);
    let objects = result.get("objects").context("missing objects")?;
    assert_eq!(objects.as_object().map(serde_json::Map::len), Some(2));
    let group = objects
        .get("sha256/ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        .context("missing SHA-256 group for abc")?;
    assert_eq!(group["bytes"], 3);
    let copies = group
        .get("copies")
        .context("missing copies")?
        .as_array()
        .context("copies must be an array")?;
    assert_eq!(copies.len(), 2);
    assert!(copies
        .iter()
        .any(|c| c["age_days"].is_null() && c["past_grace"] == false));
    assert!(copies
        .iter()
        .any(|c| c["path"] == old.to_string_lossy().as_ref()
            && c["past_grace"] == true
            && c["age_days"] == 8));
    let later = plan(first.path()).args(["--grace-days", "9"]).output()?;
    assert!(later.status.success());
    assert_eq!(
        serde_json::from_slice::<Value>(&later.stdout)?["past_grace_bytes"],
        0
    );
    assert_eq!(fs::read(old)?, b"abc");
    assert_eq!(fs::read(repo.join("one.bundle.sha256"))?, b"unverified");
    Ok(())
}

/// Protects: planning is read-only and disjoint from custody actions.
/// Detects: mixed flags, invalid paths or repeated roots silently inflating totals.
/// Needs: local temporary directory. Breadcrumb: src/storage.rs.
#[test]
fn rejects_mixed_modes_and_overlapping_roots() -> Result<()> {
    let dir = tempdir()?;
    let path = dir.path();
    let sub = path.join("repo");
    fs::create_dir(&sub)?;
    let control = plan(path).output()?;
    assert!(control.status.success(), "{control:?}");
    assert_eq!(
        serde_json::from_slice::<Value>(&control.stdout)?["copies"],
        0
    );
    for flag in ["--apply", "--inventory-only"] {
        refused(plan(path).arg(flag))?;
    }
    refused(plan(path).args(["--grace-days", "-1"]))?;
    refused(plan(path).arg("--root").arg(path))?;
    refused(plan(path).arg("--root").arg(&sub))?;
    refused(plan(path).arg("--root").arg(path.join("missing")))?;
    #[cfg(unix)]
    {
        std::os::unix::fs::symlink(&sub, path.join("link"))?;
        refused(&mut plan(path))?;
    }
    Ok(())
}
