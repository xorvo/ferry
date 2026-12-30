use crate::{
    expiry,
    model::{Config, Destination},
    wire::{self, Action, MAX_SIZE, Reply, Request, VERSION},
};
use anyhow::{Context, Result, ensure};
use std::{
    fs::{self, File},
    io::{self, BufRead, ErrorKind, Write},
    path::Path,
};
use tempfile::NamedTempFile;

fn commit(file: NamedTempFile, dir: &Path, name: &str, expires: Option<u64>) -> Result<String> {
    // Register before exposing temporary bytes. After a crash, a record for a
    // missing inode is harmless, while an unregistered file would never expire.
    let record = expires
        .map(|t| expiry::register(name, file.as_file(), t))
        .transpose()?;
    let result = fs::hard_link(file.path(), dir.join(name));
    if let Err(e) = result {
        if let Some(path) = record {
            fs::remove_file(path)?;
        }
        if e.kind() == ErrorKind::AlreadyExists {
            anyhow::bail!(
                "A file named {name} already exists. Rename the source or choose another folder."
            );
        }
        return Err(e).context("Could not commit file without overwriting an existing path");
    }
    file.close()
        .context("File saved, but staging cleanup failed")?;
    File::open(dir)?
        .sync_all()
        .context("File saved, but directory sync failed")?;
    Ok(name.into())
}

fn handle(input: &mut impl BufRead) -> Result<Reply> {
    let req: Request = wire::read_line(input)?;
    ensure!(
        req.version == VERSION,
        "Incompatible protocol. Update Ferry on both devices."
    );
    let cfg = Config::read()?;
    match req.action {
        Action::Info => Ok(Reply::Info {
            version: VERSION,
            folders: cfg.folder_names(),
            temporary: expiry::active()?,
        }),
        Action::Put {
            name,
            size,
            sha256,
            destination,
        } => {
            wire::valid_filename(&name)?;
            ensure!(size <= MAX_SIZE, "File exceeds the 1 GiB limit");
            ensure!(
                sha256.len() == 64 && sha256.bytes().all(|c| c.is_ascii_hexdigit()),
                "Invalid SHA-256"
            );
            let (dir, lifetime) = match destination {
                Destination::Folder(label) => (cfg.destination_dir(&label)?, None),
                Destination::Temporary(t) => {
                    ensure!(
                        expiry::active()?,
                        "Temporary storage is offline. Start the expiry worker."
                    );
                    (expiry::directory()?, Some(t))
                }
            };
            let mut file = tempfile::Builder::new()
                .prefix(".ferry-")
                .tempfile_in(&dir)?;
            let actual = wire::copy_and_hash(input, &mut file, size)?;
            ensure!(actual == sha256, "SHA-256 mismatch. File discarded.");
            file.as_file().sync_all()?;
            let expires = if let Some(t) = lifetime {
                ensure!(expiry::active()?, "Expiry worker stopped during transfer");
                Some(expiry::now()? + t.seconds())
            } else {
                None
            };
            let name = commit(file, &dir, &name, expires)?;
            Ok(Reply::Saved {
                name,
                size,
                sha256: actual,
                expires,
            })
        }
    }
}

pub fn run() -> Result<()> {
    let result = handle(&mut io::stdin().lock());
    let reply = result.unwrap_or_else(|err| Reply::Refused(format!("{err:#}")));
    let mut out = io::stdout().lock();
    serde_json::to_writer(&mut out, &reply)?;
    writeln!(out)?;
    Ok(())
}
