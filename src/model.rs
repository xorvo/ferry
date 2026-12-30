use anyhow::{Context, Result, ensure};
use serde::{Deserialize, Serialize};
use std::{
    collections::BTreeMap,
    env,
    fs::{self, File, OpenOptions},
    os::unix::fs::{DirBuilderExt, OpenOptionsExt},
    path::{Path, PathBuf},
};
use tempfile::NamedTempFile;

pub const INBOX: &str = "Inbox";
pub const MAX_FOLDERS: usize = 32;

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize, clap::ValueEnum)]
pub enum Lifetime {
    #[value(name = "15m")]
    #[serde(rename = "15m")]
    Quarter,
    #[value(name = "1h")]
    #[serde(rename = "1h")]
    Hour,
    #[value(name = "24h")]
    #[serde(rename = "24h")]
    Day,
}

impl Lifetime {
    pub fn seconds(self) -> u64 {
        match self {
            Self::Quarter => 900,
            Self::Hour => 3600,
            Self::Day => 86400,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Destination {
    Folder(String),
    Temporary(Lifetime),
}

impl Default for Destination {
    fn default() -> Self {
        Self::Folder(INBOX.to_owned())
    }
}

impl Destination {
    pub fn label(&self) -> &str {
        match self {
            Self::Folder(s) => s,
            Self::Temporary(Lifetime::Quarter) => "For 15 minutes",
            Self::Temporary(Lifetime::Hour) => "For 1 hour",
            Self::Temporary(Lifetime::Day) => "For 24 hours",
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Device {
    pub name: String,
    pub host: String,
    pub folders: Vec<String>,
    pub temporary: bool,
    pub default: Destination,
}

impl Device {
    pub fn options(&self) -> Vec<Destination> {
        let mut items: Vec<_> = self
            .folders
            .iter()
            .cloned()
            .map(Destination::Folder)
            .collect();
        if self.temporary {
            items.extend(
                [Lifetime::Quarter, Lifetime::Hour, Lifetime::Day].map(Destination::Temporary),
            );
        }
        items
    }

    pub fn check(&self) -> Result<()> {
        alias(&self.name)?;
        host(&self.host)?;
        ensure!(
            (1..=MAX_FOLDERS).contains(&self.folders.len()),
            "Invalid destination list"
        );
        for name in &self.folders {
            alias(name)?;
        }
        ensure!(
            self.options().contains(&self.default),
            "Destination unavailable on {}. Check 'ferry devices' or pair again.",
            self.name
        );
        Ok(())
    }
}

pub fn alias(s: &str) -> Result<()> {
    ensure!(
        (1..=32).contains(&s.len())
            && s.as_bytes()[0].is_ascii_alphanumeric()
            && s.bytes()
                .all(|b| b.is_ascii_alphanumeric() || b"-_".contains(&b)),
        "Use a name of 1–32 letters, numbers, dashes or underscores, starting with a letter or number"
    );
    Ok(())
}

pub fn host(s: &str) -> Result<()> {
    ensure!(
        (1..=255).contains(&s.len())
            && !s.starts_with('-')
            && s.bytes()
                .all(|b| b.is_ascii_alphanumeric() || b"@-_.:".contains(&b))
            && s.split('@').count() <= 2
            && s.split('@').all(|p| !p.is_empty() && !p.starts_with('-')),
        "Use an SSH alias, hostname or user@host"
    );
    Ok(())
}

pub fn home() -> Result<PathBuf> {
    let root = PathBuf::from(env::var_os("HOME").context("HOME is unset")?);
    ensure!(root.is_absolute(), "HOME must be an absolute path");
    Ok(root)
}

pub fn state() -> Result<PathBuf> {
    Ok(home()?.join(".config/ferry"))
}

pub fn private_dir(dir: &Path) -> Result<()> {
    fs::DirBuilder::new()
        .recursive(true)
        .mode(0o700)
        .create(dir)?;
    ensure!(
        dir.symlink_metadata()?.is_dir(),
        "Expected a directory, not a link at {}",
        dir.display()
    );
    Ok(())
}

pub fn lock_file(name: &str) -> Result<File> {
    let dir = state()?;
    private_dir(&dir)?;
    Ok(OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .truncate(false)
        .mode(0o600)
        .custom_flags(libc::O_NOFOLLOW)
        .open(dir.join(name))?)
}

#[derive(Debug, Default, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Config {
    pub devices: Vec<Device>,
    pub folders: BTreeMap<String, PathBuf>,
}

impl Config {
    pub fn read() -> Result<Self> {
        let path = state()?.join("config.json");
        let cfg: Self = match File::open(&path) {
            Ok(f) => {
                serde_json::from_reader(f).with_context(|| format!("Invalid {}", path.display()))?
            }
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(Self::default()),
            Err(e) => return Err(e.into()),
        };
        for d in &cfg.devices {
            d.check()?;
        }
        ensure!(cfg.folders.len() < MAX_FOLDERS, "Too many folders");
        for (name, path) in &cfg.folders {
            alias(name)?;
            ensure!(name != INBOX && path.is_absolute(), "Invalid folder entry");
        }
        Ok(cfg)
    }

    pub fn edit(update: impl FnOnce(&mut Self) -> Result<()>) -> Result<()> {
        let lock = lock_file("config.lock")?;
        lock.lock()?;
        let mut cfg = Self::read()?;
        update(&mut cfg)?;
        let dir = state()?;
        let f = NamedTempFile::new_in(&dir)?;
        serde_json::to_writer_pretty(&f, &cfg)?;
        f.as_file().sync_all()?;
        f.persist(dir.join("config.json"))?;
        File::open(dir)?.sync_all()?;
        Ok(())
    }

    pub fn folder_names(&self) -> Vec<String> {
        std::iter::once(INBOX.to_owned())
            .chain(self.folders.keys().cloned())
            .collect()
    }

    pub fn destination_dir(&self, name: &str) -> Result<PathBuf> {
        if name == INBOX {
            let root = home()?.join("Ferry");
            private_dir(&root)?;
            let path = root.join(INBOX);
            private_dir(&path)?;
            return Ok(path);
        }
        let dir = self
            .folders
            .get(name)
            .context("Folder is not allowed by this receiver")?;
        ensure!(
            dir.is_dir() && dir.canonicalize()? == *dir,
            "Folder moved or unavailable"
        );
        Ok(dir.clone())
    }
}
