//! Plan one archive object per distinct file content, without opening Git or changing storage.
use crate::bundle;
use anyhow::{bail, ensure, Context, Result};
use serde::Serialize;
use sha2::{Digest, Sha256};
use std::{
    collections::BTreeMap,
    env,
    fmt::Write as _,
    fs::{self, File, Metadata},
    io::{self, Read, Write as _},
    path::{Path, PathBuf},
    time::{SystemTime, UNIX_EPOCH},
};

const USAGE: &str =
    "git-guard-preserve --storage-plan --root ABSOLUTE_PATH [--root ABSOLUTE_PATH ...] [--grace-days N]";

#[derive(Serialize)]
struct CopyInfo {
    path: PathBuf,
    age_days: Option<u64>,
    past_grace: bool,
}

#[derive(Serialize)]
struct Object {
    bytes: u64,
    copies: Vec<CopyInfo>,
}

#[derive(Serialize)]
struct Plan {
    schema: &'static str,
    as_of_unix_s: u64,
    grace_days: u64,
    roots: Vec<PathBuf>,
    copies: usize,
    bytes: u64,
    unique_bytes: u64,
    duplicate_bytes: u64,
    past_grace_bytes: u64,
    objects: BTreeMap<String, Object>,
}

fn options() -> Result<(Vec<PathBuf>, u64)> {
    let mut args = env::args_os().skip(2);
    let mut roots = Vec::new();
    let mut resolved = Vec::<PathBuf>::new();
    let mut grace = None;
    while let Some(arg) = args.next() {
        match arg.to_str() {
            Some("--root") => {
                let path = PathBuf::from(args.next().context(USAGE)?);
                #[cfg(windows)]
                ensure!(
                    !path.to_string_lossy().replace('/', "\\").starts_with(r"\\"),
                    "Require local drive paths"
                );
                bundle::check_directory(&path)?;
                let canonical = path.canonicalize()?;
                ensure!(
                    !resolved
                        .iter()
                        .any(|r| r.starts_with(&canonical) || canonical.starts_with(r)),
                    "Roots overlap"
                );
                resolved.push(canonical);
                roots.push(path);
            }
            Some("--grace-days") if grace.is_none() => {
                grace = Some(
                    args.next()
                        .context(USAGE)?
                        .to_str()
                        .context(USAGE)?
                        .parse::<u64>()
                        .context(USAGE)?,
                );
            }
            _ => bail!(USAGE),
        }
    }
    ensure!(!roots.is_empty(), USAGE);
    Ok((roots, grace.unwrap_or(7)))
}

/// Bound the scan to ROOT/*.bundle and ROOT/REPO/*.bundle, including older producers.
fn collect(dir: &Path, descend: bool, paths: &mut Vec<PathBuf>) -> Result<()> {
    for item in fs::read_dir(dir)? {
        let item = item?;
        let path = item.path();
        let meta = item.metadata()?;
        ensure!(!bundle::link(&meta), "Linked entry: {}", path.display());
        if meta.is_dir() && descend {
            collect(&path, false, paths)?;
        } else if meta.is_file() && path.extension().is_some_and(|e| e == "bundle") {
            paths.push(path);
        }
    }
    Ok(())
}

fn unchanged(before: &Metadata, after: &Metadata) -> Result<bool> {
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        if before.dev() != after.dev() || before.ino() != after.ino() {
            return Ok(false);
        }
    }
    Ok(after.is_file()
        && !bundle::link(after)
        && before.len() == after.len()
        && before.modified()? == after.modified()?
        && before.created().ok() == after.created().ok())
}

fn digest(path: &Path, before: &Metadata, buffer: &mut [u8]) -> Result<String> {
    ensure!(
        before.is_file() && !bundle::link(before),
        "Invalid bundle path"
    );
    let mut file = File::open(path)?;
    ensure!(unchanged(before, &file.metadata()?)?, "Changed before read");
    let mut hash = Sha256::new();
    let mut remaining = before.len();
    while remaining > 0 {
        let n = file.read(buffer)?;
        ensure!(n > 0, "Short read");
        remaining = remaining
            .checked_sub(u64::try_from(n)?)
            .context("File grew")?;
        hash.update(buffer.get(..n).context("Invalid read length")?);
    }
    ensure!(
        unchanged(before, &file.metadata()?)? && unchanged(before, &path.symlink_metadata()?)?,
        "Changed during read"
    );
    let mut key = String::from("sha256/");
    for byte in hash.finalize() {
        write!(key, "{byte:02x}")?;
    }
    Ok(key)
}

pub fn run() -> Result<()> {
    let (roots, grace_days) = options()?;
    let now = SystemTime::now();
    let mut paths = Vec::new();
    for root in &roots {
        collect(root, true, &mut paths)?;
    }
    paths.sort();
    let mut plan = Plan {
        schema: "git-guard-storage-plan/v1",
        as_of_unix_s: now.duration_since(UNIX_EPOCH)?.as_secs(),
        grace_days,
        roots,
        copies: paths.len(),
        bytes: 0,
        unique_bytes: 0,
        duplicate_bytes: 0,
        past_grace_bytes: 0,
        objects: BTreeMap::new(),
    };
    let mut buffer = vec![0; 65_536];
    for path in paths {
        // A slow scan can outlive the original directory listing.
        bundle::check_directory(path.parent().context("Missing parent")?)?;
        let meta = path.symlink_metadata()?;
        let key = digest(&path, &meta, &mut buffer)
            .with_context(|| format!("Cannot hash {}", path.display()))?;
        let bytes = meta.len();
        plan.bytes = plan
            .bytes
            .checked_add(bytes)
            .context("Storage size overflow")?;
        let age_days = now
            .duration_since(meta.modified()?)
            .ok()
            .map(|duration| duration.as_secs() / 86_400);
        let past_grace = age_days.is_some_and(|days| days >= grace_days);
        if past_grace {
            plan.past_grace_bytes += bytes;
        }
        let object = plan.objects.entry(key).or_insert_with(|| Object {
            bytes,
            copies: Vec::new(),
        });
        ensure!(object.bytes == bytes, "Conflicting archive object size");
        if object.copies.is_empty() {
            plan.unique_bytes += bytes;
        } else {
            plan.duplicate_bytes += bytes;
        }
        object.copies.push(CopyInfo {
            path,
            age_days,
            past_grace,
        });
    }
    let mut output = io::stdout().lock();
    serde_json::to_writer(&mut output, &plan)?;
    output.flush()?;
    Ok(())
}
