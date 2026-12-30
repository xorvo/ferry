// Only remove a file we registered and can still identify. A sweep never walks
// the contents of the user's folders, even after an unclean shutdown.
use crate::{
    crypto::random_hex,
    model::{home, lock_file, private_dir, state, valid_rel_path},
};
use anyhow::{Result, ensure};
use serde::{Deserialize, Serialize};
use std::{
    fs::{self, File, Metadata, TryLockError},
    io::ErrorKind,
    os::unix::fs::MetadataExt,
    path::{Path, PathBuf},
    time::{SystemTime, UNIX_EPOCH},
};
use tempfile::NamedTempFile;

pub fn now() -> Result<u64> {
    Ok(SystemTime::now().duration_since(UNIX_EPOCH)?.as_secs())
}

pub fn directory() -> Result<PathBuf> {
    let root = home()?.join("Ferry");
    private_dir(&root)?;
    let dir = root.join("Temporary");
    private_dir(&dir)?;
    Ok(dir)
}

pub fn active() -> Result<bool> {
    let lock = lock_file("expiry.lock")?;
    // Health checks must never see one another as a running daemon.
    // Only the daemon takes the exclusive lock.
    match lock.try_lock_shared() {
        Ok(()) => Ok(false),
        Err(TryLockError::WouldBlock) => Ok(true),
        Err(TryLockError::Error(e)) => Err(e.into()),
    }
}

#[derive(Serialize, Deserialize)]
struct Lease {
    expires: u64,
    #[serde(alias = "name")]
    rel_path: String,
    dev: u64,
    ino: u64,
    modified: (i64, i64),
    size: u64,
}

impl Lease {
    fn matches(&self, meta: &Metadata) -> bool {
        meta.is_file()
            && meta.dev() == self.dev
            && meta.ino() == self.ino
            && (meta.mtime(), meta.mtime_nsec()) == self.modified
            && meta.len() == self.size
    }
}

pub fn register(rel_path: &str, file: &File, expires: u64) -> Result<PathBuf> {
    valid_rel_path(rel_path)?;
    let meta = file.metadata()?;
    let lease = Lease {
        rel_path: rel_path.into(),
        expires,
        dev: meta.dev(),
        ino: meta.ino(),
        modified: (meta.mtime(), meta.mtime_nsec()),
        size: meta.len(),
    };
    let leases = state()?.join("leases");
    private_dir(&leases)?;
    let record = NamedTempFile::new_in(&leases)?;
    serde_json::to_writer(&record, &lease)?;
    record.as_file().sync_all()?;
    let path = leases.join(format!("lease-{}.json", random_hex(8)));
    record.persist_noclobber(&path)?;
    File::open(leases)?.sync_all()?;
    Ok(path)
}

fn prune_empty_parents(temp_root: &Path, mut dir: Option<&Path>) {
    while let Some(d) = dir {
        if d == temp_root {
            break;
        }
        if fs::remove_dir(d).is_err() {
            break;
        }
        dir = d.parent();
    }
}

fn expire(record: &Path, now: u64) -> Result<()> {
    ensure!(
        record.symlink_metadata()?.is_file(),
        "Invalid expiry record"
    );
    let lease: Lease = serde_json::from_reader(File::open(record)?)?;
    if lease.expires > now {
        return Ok(());
    }
    let rel = valid_rel_path(&lease.rel_path)?;
    let temp_root = directory()?;
    let path = temp_root.join(&rel);
    match path.symlink_metadata() {
        Ok(meta) if lease.matches(&meta) => {
            fs::remove_file(&path)?;
            prune_empty_parents(&temp_root, path.parent());
        }
        Ok(_) => eprintln!("Kept modified or replaced file {}", lease.rel_path),
        Err(e) if e.kind() == ErrorKind::NotFound => {}
        Err(e) => return Err(e.into()),
    }
    fs::remove_file(record)?;
    Ok(())
}

pub fn sweep(now: u64) -> Result<()> {
    let guard = lock_file("sweep.lock")?;
    guard.lock()?;
    let leases = state()?.join("leases");
    if !leases.try_exists()? {
        return Ok(());
    }
    private_dir(&leases)?;
    let mut errors = 0;
    for item in fs::read_dir(leases)? {
        let path = item?.path();
        if path.extension().is_some_and(|s| s == "json")
            && let Err(e) = expire(&path, now)
        {
            eprintln!("Expiry failed for {}: {e:#}", path.display());
            errors += 1;
        }
    }
    ensure!(
        errors == 0,
        "{errors} expiry record(s) could not be processed"
    );
    Ok(())
}
