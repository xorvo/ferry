use crate::{
    expiry,
    model::{lock_file, valid_filename, valid_rel_path},
    protocol::SavedItem,
};
use anyhow::{Context, Result, bail};
use sha2::{Digest, Sha256};
use std::{
    fs::{self, File},
    io::{ErrorKind, Write},
    os::unix::fs::PermissionsExt,
    path::{Path, PathBuf},
};
use tempfile::NamedTempFile;

pub fn dedup_name(name: &str, attempt: u32) -> String {
    if attempt == 0 {
        return name.to_owned();
    }
    let suffix = format!(" ({})", attempt + 1);
    if let Some((stem, ext)) = name.rsplit_once('.')
        && !stem.is_empty()
    {
        format!("{stem}{suffix}.{ext}")
    } else {
        format!("{name}{suffix}")
    }
}

pub fn commit_file_dedup(
    staged: NamedTempFile,
    dest_dir: &Path,
    requested: &str,
    size: u64,
    sha256: String,
    expires: Option<u64>,
) -> Result<SavedItem> {
    valid_filename(requested)?;
    fs::set_permissions(staged.path(), fs::Permissions::from_mode(0o600))?;
    staged.as_file().sync_all()?;

    let mut chosen = None;
    let mut lease_path = None;
    for attempt in 0..10_000u32 {
        let candidate = dedup_name(requested, attempt);
        let record = expires
            .map(|t| expiry::register(&candidate, staged.as_file(), t))
            .transpose()?;
        match fs::hard_link(staged.path(), dest_dir.join(&candidate)) {
            Ok(()) => {
                chosen = Some(candidate);
                lease_path = record;
                break;
            }
            Err(e) if e.kind() == ErrorKind::AlreadyExists => {
                if let Some(p) = record {
                    let _ = fs::remove_file(p);
                }
                continue;
            }
            Err(e) => {
                if let Some(p) = record {
                    let _ = fs::remove_file(p);
                }
                return Err(e).context("Could not commit file without overwriting");
            }
        }
    }

    let Some(saved_as) = chosen else {
        if let Some(p) = lease_path {
            let _ = fs::remove_file(p);
        }
        bail!("Too many duplicate files named {requested}");
    };
    let _ = staged.close();
    File::open(dest_dir)?
        .sync_all()
        .context("File saved, but directory sync failed")?;

    Ok(SavedItem {
        requested: requested.to_owned(),
        saved_as,
        size,
        sha256,
        expires,
    })
}

pub struct StagedFolderItem {
    pub rel_path: String,
    pub staged_path: PathBuf,
    pub size: u64,
    pub sha256: String,
}

pub fn commit_folder_dedup(
    staged_root: &Path,
    dest_dir: &Path,
    root_name: &str,
    items: Vec<StagedFolderItem>,
    expires: Option<u64>,
) -> Result<(String, Vec<SavedItem>)> {
    valid_filename(root_name)?;
    let guard = lock_file("commit.lock")?;
    guard.lock()?;

    let mut chosen = None;
    for attempt in 0..10_000u32 {
        let candidate = if attempt == 0 {
            root_name.to_owned()
        } else {
            format!("{root_name} ({})", attempt + 1)
        };
        let target = dest_dir.join(&candidate);
        if target.symlink_metadata().is_err() {
            chosen = Some((candidate, target));
            break;
        }
    }
    let Some((final_root, target_path)) = chosen else {
        bail!("Too many duplicate folders named {root_name}");
    };

    // Register expiry leases BEFORE renaming into ~/Ferry/Temporary so no file
    // is ever exposed without a lease if the process crashes mid-commit.
    let mut lease_paths = Vec::new();
    let mut saved = Vec::with_capacity(items.len());
    for item in &items {
        valid_rel_path(&item.rel_path)?;
        let f = File::open(&item.staged_path)?;
        f.sync_all()?;
        let final_rel = format!("{final_root}/{}", item.rel_path);
        if let Some(t) = expires {
            match expiry::register(&final_rel, &f, t) {
                Ok(p) => lease_paths.push(p),
                Err(e) => {
                    for lp in lease_paths {
                        let _ = fs::remove_file(lp);
                    }
                    return Err(e);
                }
            }
        }
        saved.push(SavedItem {
            requested: format!("{root_name}/{}", item.rel_path),
            saved_as: final_rel,
            size: item.size,
            sha256: item.sha256.clone(),
            expires,
        });
    }

    if let Err(e) = fs::rename(staged_root, &target_path) {
        for lp in lease_paths {
            let _ = fs::remove_file(lp);
        }
        return Err(e).context("Could not commit folder");
    }
    File::open(dest_dir)?
        .sync_all()
        .context("Folder saved, but directory sync failed")?;

    Ok((final_root, saved))
}

fn local_timestamp_filename() -> String {
    let secs = expiry::now().unwrap_or(0) as libc::time_t;
    let mut tm: libc::tm = unsafe { std::mem::zeroed() };
    let ptr = unsafe { libc::localtime_r(&secs, &mut tm) };
    if !ptr.is_null() {
        format!(
            "Note-{:04}{:02}{:02}-{:02}{:02}{:02}.txt",
            tm.tm_year + 1900,
            tm.tm_mon + 1,
            tm.tm_mday,
            tm.tm_hour,
            tm.tm_min,
            tm.tm_sec
        )
    } else {
        format!("Note-{secs}.txt")
    }
}

pub fn save_text_file(dest_dir: &Path, text: &str, expires: Option<u64>) -> Result<SavedItem> {
    let mut staged = tempfile::Builder::new()
        .prefix(".ferry-note-")
        .tempfile_in(dest_dir)?;
    let bytes = text.as_bytes();
    staged.write_all(bytes)?;
    let sha256 = hex::encode(Sha256::digest(bytes));
    let requested = local_timestamp_filename();
    commit_file_dedup(
        staged,
        dest_dir,
        &requested,
        bytes.len() as u64,
        sha256,
        expires,
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn dedup_names_preserve_extension() {
        assert_eq!(dedup_name("photo.jpg", 0), "photo.jpg");
        assert_eq!(dedup_name("photo.jpg", 1), "photo (2).jpg");
        assert_eq!(dedup_name("photo.jpg", 2), "photo (3).jpg");
        assert_eq!(dedup_name("README", 1), "README (2)");
        assert_eq!(dedup_name("archive.tar.gz", 1), "archive.tar (2).gz");
    }
}
