//! Keep unknown bundles. Only the Git Guard writer's exact format can qualify.
use crate::git;
use anyhow::{ensure, Context, Result};
use serde::Serialize;
use sha1::Sha1;
use sha2::{Digest, Sha256};
use std::{
    collections::BTreeSet,
    fmt::Write as _,
    fs::{self, File, Metadata},
    io::{BufRead, BufReader, Read},
    path::{Component, Path, PathBuf},
    time::SystemTime,
};

#[derive(Serialize, PartialEq, Eq)]
#[serde(rename_all = "lowercase")]
enum Decision {
    Keep,
    Eligible,
    Removed,
}

#[derive(Serialize)]
pub struct Entry {
    path: PathBuf,
    pub bytes: u64,
    decision: Decision,
    reason: String,
    heads: Vec<String>,
    #[serde(skip)]
    checksum: String,
    #[serde(skip)]
    stamps: Option<(Stamp, Stamp)>,
}

#[derive(PartialEq, Eq)]
struct Stamp {
    bytes: u64,
    modified: SystemTime,
    created: Option<SystemTime>,
    #[cfg(unix)]
    identity: (u64, u64),
}

pub fn link(meta: &Metadata) -> bool {
    #[cfg(windows)]
    {
        use std::os::windows::fs::MetadataExt;
        // Reject junctions and other reparse points as well as symbolic links.
        if meta.file_attributes() & 0x400 != 0 {
            return true;
        }
    }
    meta.is_symlink()
}

pub fn check_directory(dir: &Path) -> Result<()> {
    ensure!(directory_exists(dir)?, "Missing preserve directory");
    Ok(())
}

/// A missing leaf must not conceal a linked or unreadable ancestor.
pub fn directory_exists(dir: &Path) -> Result<bool> {
    ensure!(
        dir.is_absolute()
            && dir.parent().is_some()
            && !dir.components().any(|c| c == Component::ParentDir),
        "Require an absolute non-root preserve directory without .."
    );
    // A terminal slash or /. can cause lstat to follow the last link.
    // Rebuild lexically, without canonicalizing through any link.
    let normalized: PathBuf = dir.components().collect();
    let mut exists = true;
    for ancestor in normalized.ancestors() {
        let meta = match ancestor.symlink_metadata() {
            Err(e) if e.kind() == std::io::ErrorKind::NotFound && ancestor.parent().is_some() => {
                exists = false;
                continue;
            }
            result => result.context("Cannot inspect preserve directory")?,
        };
        ensure!(
            meta.is_dir() && !link(&meta),
            "Linked or invalid preserve directory"
        );
    }
    Ok(exists)
}

fn ordinary(path: &Path) -> Result<Stamp> {
    let meta = path
        .symlink_metadata()
        .context("Missing bundle or sidecar")?;
    ensure!(
        meta.is_file() && !link(&meta) && !meta.permissions().readonly(),
        "Linked, protected or non-regular file"
    );
    #[cfg(windows)]
    {
        use std::os::windows::fs::MetadataExt;
        ensure!(meta.file_attributes() & 6 == 0, "Hidden or system file");
    }
    Ok(Stamp {
        bytes: meta.len(),
        modified: meta.modified()?,
        created: meta.created().ok(),
        #[cfg(unix)]
        identity: {
            use std::os::unix::fs::MetadataExt;
            (meta.dev(), meta.ino())
        },
    })
}

fn sidecar(path: &Path) -> PathBuf {
    path.with_extension("bundle.sha256")
}

/// Git verifies the prerequisites and header. Independently verify the pack and full-file hashes.
fn checksum<D: Digest>(path: &Path, len: u64) -> Result<String> {
    let mut input = BufReader::new(File::open(path)?);
    let mut full = Sha256::new();
    let mut remaining = len;
    let mut header = (&mut input).take(65_536);
    loop {
        let mut line = Vec::new();
        let n = header.read_until(b'\n', &mut line)?;
        ensure!(n > 0, "Incomplete or oversized bundle header");
        remaining = remaining
            .checked_sub(u64::try_from(n)?)
            .context("File changed")?;
        full.update(&line);
        if line == b"\n" {
            break;
        }
    }
    let size = <D as Digest>::output_size();
    remaining = remaining
        .checked_sub(u64::try_from(size)?)
        .context("Missing pack checksum")?;
    let mut pack = D::new();
    let mut prefix = [0; 12];
    input.read_exact(&mut prefix)?;
    ensure!(
        prefix.starts_with(b"PACK")
            && matches!(prefix.get(4..8), Some([0, 0, 0, 2 | 3]))
            && prefix.get(8..12) != Some(&[0, 0, 0, 0]),
        "Invalid pack header"
    );
    pack.update(prefix);
    full.update(prefix);
    remaining = remaining.checked_sub(12).context("Short pack")?;
    ensure!(remaining > 0, "Missing pack data");
    let mut payload = (&mut input).take(remaining);
    let mut chunk = vec![0; 65536];
    while payload.limit() > 0 {
        let n = payload.read(&mut chunk)?;
        ensure!(n > 0, "Truncated bundle");
        let slice = chunk.get(..n).context("Invalid read length")?;
        pack.update(slice);
        full.update(slice);
    }
    let mut trailer = vec![0; size];
    input.read_exact(&mut trailer)?;
    ensure!(
        input.fill_buf()?.is_empty() && pack.finalize().as_slice() == trailer,
        "Invalid pack checksum"
    );
    full.update(trailer);
    let mut hex = String::with_capacity(64);
    for byte in full.finalize() {
        write!(hex, "{byte:02x}")?;
    }
    Ok(hex)
}

impl Entry {
    pub fn eligible(&self) -> bool {
        self.decision == Decision::Eligible
    }
    pub fn removed(&self) -> bool {
        self.decision == Decision::Removed
    }

    fn qualify(&mut self, repo: &Path, ids: &BTreeSet<String>) -> Result<()> {
        let path = &self.path;
        let meta = ordinary(path)?;
        self.bytes = meta.bytes;
        let result = git(repo)
            .args(["bundle", "list-heads"])
            .arg(path)
            .output()?;
        ensure!(result.status.success(), "Unreadable bundle header");
        let output = String::from_utf8(result.stdout)?;
        let mut names = Vec::new();
        for line in output.lines() {
            let (oid, name) = line.split_once(' ').context("Malformed head")?;
            ensure!(
                matches!(oid.len(), 40 | 64) && oid.bytes().all(|c| c.is_ascii_hexdigit()),
                "Invalid object ID"
            );
            names.push(name);
            self.heads.push(oid.to_owned());
        }
        ensure!(!self.heads.is_empty(), "No advertised head");
        ensure!(
            self.heads.iter().all(|oid| ids.contains(oid)),
            "Head missing from origin"
        );
        // The writer never emits multi-head bundles, even for a merged tip.
        ensure!(self.heads.len() == 1, "Multiple heads");
        let slug = names
            .first()
            .and_then(|n| n.strip_prefix("refs/git-guard-preserve/"))
            .context("Unknown producer")?;
        let oid = self.heads.first().context("Missing tip")?;
        let name = path
            .file_name()
            .and_then(|s| s.to_str())
            .context("Missing name")?;
        let short = name
            .strip_suffix(".bundle")
            .and_then(|s| s.strip_prefix(slug))
            .and_then(|s| s.strip_prefix('-'))
            .context("Unexpected bundle name")?;
        ensure!(
            !slug.is_empty() && !slug.contains('/') && short.len() >= 4 && oid.starts_with(short),
            "Bundle name disagrees with head"
        );
        let manifest = sidecar(path);
        let side = ordinary(&manifest)?;
        ensure!(side.bytes < 4096, "Invalid sidecar size");
        let contents = fs::read_to_string(&manifest)?;
        ensure!(
            git(repo)
                .args(["bundle", "verify"])
                .arg(path)
                .output()?
                .status
                .success(),
            "Git cannot verify bundle"
        );
        self.checksum = if oid.len() == 40 {
            checksum::<Sha1>(path, self.bytes)?
        } else {
            checksum::<Sha256>(path, self.bytes)?
        };
        ensure!(
            contents == format!("{}  {name}\n", self.checksum),
            "Sidecar mismatch"
        );
        ensure!(
            meta == ordinary(path)? && side == ordinary(&manifest)?,
            "Changed during verification"
        );
        self.stamps = Some((meta, side));
        Ok(())
    }

    pub fn record_failure(&mut self, error: &anyhow::Error) {
        if !self.removed() {
            self.decision = Decision::Keep;
        }
        self.reason = format!("{error:#}");
    }

    pub fn remove_if_unchanged(&mut self, repo: &Path, initial: &BTreeSet<String>) -> Result<()> {
        let dir = self.path.parent().context("Missing directory")?;
        check_directory(dir)?;
        let fresh = inspect(repo, self.path.clone(), initial);
        if !fresh.eligible()
            || fresh.stamps != self.stamps
            || fresh.checksum != self.checksum
            || fresh.heads != self.heads
        {
            self.decision = Decision::Keep;
            self.reason = "File or origin proof changed".into();
            return Ok(());
        }
        // Refresh after the expensive hash pass, separately for each deletion.
        let current = crate::advertised(repo)?;
        if !self.heads.iter().all(|oid| current.contains(oid)) {
            self.decision = Decision::Keep;
            self.reason = "Origin no longer advertises this tip".into();
            return Ok(());
        }
        let manifest = sidecar(&self.path);
        check_directory(dir)?;
        let (file, side) = self.stamps.as_ref().context("Missing verification")?;
        ensure!(
            *side == ordinary(&manifest)? && *file == ordinary(&self.path)?,
            "Files changed before removal"
        );
        fs::remove_file(&self.path)
            .with_context(|| format!("Cannot remove {}", self.path.display()))?;
        self.decision = Decision::Removed;
        check_directory(dir)?;
        ensure!(
            *side == ordinary(&manifest)?,
            "Bundle removed, sidecar changed"
        );
        fs::remove_file(&manifest).with_context(|| {
            format!("Bundle removed, sidecar remains at {}", manifest.display())
        })?;
        Ok(())
    }
}

pub fn inspect(repo: &Path, path: PathBuf, ids: &BTreeSet<String>) -> Entry {
    let bytes = path.symlink_metadata().map_or(0, |m| m.len());
    let mut entry = Entry {
        path,
        bytes,
        heads: Vec::new(),
        checksum: String::new(),
        stamps: None,
        decision: Decision::Keep,
        reason: String::new(),
    };
    match entry.qualify(repo, ids) {
        Ok(()) => {
            entry.decision = Decision::Eligible;
            entry.reason = "Exact origin tip and verified Git Guard bundle".into();
        }
        Err(e) => entry.reason = e.to_string(),
    }
    entry
}
