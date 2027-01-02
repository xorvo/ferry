use anyhow::{Context, Result, ensure};
use serde::{Deserialize, Serialize};
use std::{
    collections::{BTreeMap, BTreeSet},
    env,
    fs::{self, File, OpenOptions},
    net::SocketAddr,
    os::unix::fs::{DirBuilderExt, OpenOptionsExt},
    path::{Path, PathBuf},
};
use tempfile::NamedTempFile;

pub const INBOX: &str = "Inbox";
pub const DEFAULT_PORT: u16 = 7337;
pub const MAX_FOLDERS: usize = 32;
pub const MAX_FOLDER_ITEMS: usize = 10_000;
pub const MAX_FOLDER_DEPTH: usize = 64;
pub const MAX_TEXT_BYTES: usize = 1024 * 1024; // 1 MiB
pub const MAX_JSON_BYTES: usize = 1024 * 1024; // 1 MiB

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize, clap::ValueEnum)]
#[serde(rename_all = "snake_case")]
pub enum Policy {
    #[value(name = "fleet-only")]
    FleetOnly,
    #[value(name = "open")]
    Open,
    #[value(name = "ask")]
    Ask,
}

impl Default for Policy {
    fn default() -> Self {
        Self::default_for_session()
    }
}

impl Policy {
    pub fn default_for_session() -> Self {
        if crate::desktop::has_gui_session() {
            Self::Ask
        } else {
            Self::FleetOnly
        }
    }

    pub fn label(self) -> &'static str {
        match self {
            Self::FleetOnly => "fleet-only",
            Self::Open => "open",
            Self::Ask => "ask",
        }
    }

    pub fn wire_name(self) -> &'static str {
        match self {
            Self::FleetOnly => "fleet_only",
            Self::Open => "open",
            Self::Ask => "ask",
        }
    }
}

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

pub fn platform_name() -> &'static str {
    if cfg!(target_os = "macos") {
        "macos"
    } else if cfg!(target_os = "linux") {
        "linux"
    } else {
        "unix"
    }
}

pub fn default_device_name() -> String {
    let mut buf = [0u8; 256];
    let rc = unsafe { libc::gethostname(buf.as_mut_ptr().cast(), buf.len()) };
    if rc == 0 {
        let len = buf.iter().position(|&b| b == 0).unwrap_or(buf.len());
        if let Ok(raw) = std::str::from_utf8(&buf[..len]) {
            let short = raw.split('.').next().unwrap_or(raw).trim();
            let cleaned: String = short
                .chars()
                .filter(|c| c.is_ascii_alphanumeric() || matches!(c, '-' | '_' | ' '))
                .take(32)
                .collect();
            let cleaned = cleaned.trim().to_owned();
            if !cleaned.is_empty() {
                return cleaned;
            }
        }
    }
    "ferry-device".into()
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

pub fn display_name(s: &str) -> Result<()> {
    let trimmed = s.trim();
    ensure!(
        !trimmed.is_empty()
            && trimmed.len() <= 32
            && !trimmed.chars().any(|c| c.is_control()
                || matches!(c, '\u{202a}'..='\u{202e}' | '\u{2066}'..='\u{2069}')),
        "Device name must be 1–32 visible UTF-8 characters"
    );
    Ok(())
}

pub fn valid_filename(name: &str) -> Result<()> {
    ensure!(
        !name.is_empty()
            && name.len() <= 255
            && !name.starts_with('.')
            && !name.contains(['/', '\\'])
            && !name.chars().any(|c| c.is_control()
                || matches!(c, '\u{202a}'..='\u{202e}' | '\u{2066}'..='\u{2069}')),
        "Expected a visible UTF-8 file name without separators or control characters"
    );
    Ok(())
}

pub fn valid_rel_path(rel: &str) -> Result<PathBuf> {
    ensure!(
        !rel.is_empty() && !rel.starts_with('/') && !rel.ends_with('/') && !rel.contains('\\'),
        "Invalid relative path: {rel:?}"
    );
    let mut out = PathBuf::new();
    let mut depth = 0usize;
    for seg in rel.split('/') {
        depth += 1;
        ensure!(depth <= MAX_FOLDER_DEPTH, "Folder nesting exceeds limit");
        ensure!(
            !seg.is_empty()
                && seg.len() <= 255
                && seg != "."
                && seg != ".."
                && !seg.chars().any(|c| c.is_control()
                    || matches!(c, '\u{202a}'..='\u{202e}' | '\u{2066}'..='\u{2069}')),
            "Invalid path segment {seg:?}"
        );
        out.push(seg);
    }
    Ok(out)
}

pub fn home() -> Result<PathBuf> {
    let root = PathBuf::from(env::var_os("HOME").context("HOME is unset")?);
    ensure!(root.is_absolute(), "HOME must be an absolute path");
    Ok(root)
}

pub fn state() -> Result<PathBuf> {
    Ok(home()?.join(".config/ferry"))
}

pub fn control_socket_path() -> Result<PathBuf> {
    Ok(state()?.join("control.sock"))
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

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Config {
    #[serde(default = "default_device_name")]
    pub name: String,
    #[serde(default = "default_port")]
    pub port: u16,
    #[serde(default)]
    pub policy: Policy,
    #[serde(default)]
    pub fleet_key: Option<String>,
    #[serde(default)]
    pub fleet_name: Option<String>,
    #[serde(default = "default_fleet_visible")]
    pub fleet_visible: bool,
    #[serde(default = "default_can_approve_joins")]
    pub can_approve_joins: bool,
    #[serde(default = "default_fleet_hub")]
    pub fleet_hub: bool,
    #[serde(default = "default_hub_max_bytes")]
    pub hub_max_bytes: u64,
    #[serde(default = "default_hub_ttl_secs")]
    pub hub_ttl_secs: u64,
    #[serde(default = "default_hub_notify_cheers")]
    pub hub_notify_cheers: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub hub_notify_cmd: Option<String>,
    #[serde(default)]
    pub folders: BTreeMap<String, PathBuf>,
    #[serde(default)]
    pub defaults: BTreeMap<String, Destination>,
    #[serde(default)]
    pub blocked_devices: BTreeSet<String>,
}

fn default_port() -> u16 {
    DEFAULT_PORT
}

fn default_fleet_visible() -> bool {
    true
}

fn default_can_approve_joins() -> bool {
    crate::desktop::has_gui_session()
}

fn default_fleet_hub() -> bool {
    true
}

fn default_hub_max_bytes() -> u64 {
    crate::hub::DEFAULT_HUB_MAX_BYTES
}

fn default_hub_ttl_secs() -> u64 {
    crate::hub::DEFAULT_HUB_TTL_SECS
}

fn default_hub_notify_cheers() -> bool {
    true
}

impl Default for Config {
    fn default() -> Self {
        Self {
            name: default_device_name(),
            port: DEFAULT_PORT,
            policy: Policy::default_for_session(),
            fleet_key: None,
            fleet_name: None,
            fleet_visible: default_fleet_visible(),
            can_approve_joins: default_can_approve_joins(),
            fleet_hub: default_fleet_hub(),
            hub_max_bytes: default_hub_max_bytes(),
            hub_ttl_secs: default_hub_ttl_secs(),
            hub_notify_cheers: default_hub_notify_cheers(),
            hub_notify_cmd: None,
            folders: BTreeMap::new(),
            defaults: BTreeMap::new(),
            blocked_devices: BTreeSet::new(),
        }
    }
}

impl Config {
    pub fn effective_fleet_name(&self) -> String {
        self.fleet_name
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(ToOwned::to_owned)
            .unwrap_or_else(|| "My Fleet".to_owned())
    }
    pub fn read() -> Result<Self> {
        let path = state()?.join("config.json");
        let cfg: Self = match File::open(&path) {
            Ok(f) => {
                serde_json::from_reader(f).with_context(|| format!("Invalid {}", path.display()))?
            }
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(Self::default()),
            Err(e) => return Err(e.into()),
        };
        display_name(&cfg.name)?;
        ensure!(cfg.port > 0, "Invalid port in config");
        ensure!(cfg.folders.len() < MAX_FOLDERS, "Too many folders");
        for (name, path) in &cfg.folders {
            alias(name)?;
            ensure!(name != INBOX && path.is_absolute(), "Invalid folder entry");
        }
        Ok(cfg)
    }

    pub fn edit(update: impl FnOnce(&mut Self) -> Result<()>) -> Result<Self> {
        let lock = lock_file("config.lock")?;
        lock.lock()?;
        let mut cfg = Self::read()?;
        update(&mut cfg)?;
        display_name(&cfg.name)?;
        let dir = state()?;
        private_dir(&dir)?;
        let f = NamedTempFile::new_in(&dir)?;
        serde_json::to_writer_pretty(&f, &cfg)?;
        f.as_file().sync_all()?;
        f.persist(dir.join("config.json"))?;
        File::open(dir)?.sync_all()?;
        Ok(cfg)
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

    pub fn default_for(&self, device_id: &str, name: &str) -> Destination {
        self.defaults
            .get(device_id)
            .or_else(|| self.defaults.get(name))
            .cloned()
            .unwrap_or_default()
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CachedPeer {
    pub device_id: String,
    pub name: String,
    pub platform: String,
    pub addrs: Vec<SocketAddr>,
    pub last_seen: u64,
    #[serde(default)]
    pub folders: Vec<String>,
    #[serde(default)]
    pub temporary: bool,
}

#[derive(Debug, Default, Serialize, Deserialize)]
pub struct PeerCache {
    pub peers: BTreeMap<String, CachedPeer>,
}

impl PeerCache {
    pub fn read() -> Result<Self> {
        let path = state()?.join("peers.json");
        match File::open(&path) {
            Ok(f) => Ok(serde_json::from_reader(f).unwrap_or_default()),
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(Self::default()),
            Err(e) => Err(e.into()),
        }
    }

    pub fn upsert(peer: CachedPeer) -> Result<()> {
        let lock = lock_file("peers.lock")?;
        lock.lock()?;
        let mut cache = Self::read()?;
        if let Some(existing) = cache.peers.get_mut(&peer.device_id) {
            existing.name = peer.name;
            existing.platform = peer.platform;
            existing.last_seen = peer.last_seen;
            existing.folders = peer.folders;
            existing.temporary = peer.temporary;
            for addr in peer.addrs {
                if !existing.addrs.contains(&addr) {
                    existing.addrs.insert(0, addr);
                }
            }
            existing.addrs.truncate(8);
        } else {
            cache.peers.insert(peer.device_id.clone(), peer);
        }
        let dir = state()?;
        private_dir(&dir)?;
        let f = NamedTempFile::new_in(&dir)?;
        serde_json::to_writer_pretty(&f, &cache)?;
        f.as_file().sync_all()?;
        f.persist(dir.join("peers.json"))?;
        Ok(())
    }

    pub fn merge_fleet_peers(
        self_device_id: &str,
        incoming: &[crate::protocol::FleetPeerInfo],
        now: u64,
        authoritative_device_id: Option<&str>,
    ) -> Result<bool> {
        let lock = lock_file("peers.lock")?;
        lock.lock()?;
        let mut cache = Self::read()?;
        let mut changed = false;
        for info in incoming {
            if info.device_id.is_empty() || info.device_id == self_device_id {
                continue;
            }
            let mut parsed_addrs: Vec<SocketAddr> = info
                .endpoints
                .iter()
                .filter_map(|e| e.parse::<SocketAddr>().ok())
                .filter(|sa| match sa.ip() {
                    std::net::IpAddr::V4(v4) => crate::discovery::is_routable_peer_ipv4(v4),
                    std::net::IpAddr::V6(_) => false,
                })
                .collect();
            parsed_addrs
                .sort_by_key(|sa| (crate::discovery::is_tailscale_ip(sa.ip()), sa.to_string()));
            parsed_addrs.dedup();
            parsed_addrs.truncate(8);
            if parsed_addrs.is_empty() {
                continue;
            }
            let is_authoritative = authoritative_device_id == Some(info.device_id.as_str());
            if let Some(existing) = cache.peers.get_mut(&info.device_id) {
                if !info.name.is_empty() && existing.name != info.name {
                    existing.name = info.name.clone();
                    changed = true;
                }
                if !info.platform.is_empty() && existing.platform != info.platform {
                    existing.platform = info.platform.clone();
                    changed = true;
                }
                if is_authoritative {
                    if existing.addrs != parsed_addrs {
                        existing.addrs = parsed_addrs;
                        changed = true;
                    }
                } else {
                    let before_len = existing.addrs.len();
                    existing.addrs.retain(|sa| match sa.ip() {
                        std::net::IpAddr::V4(v4) => crate::discovery::is_routable_peer_ipv4(v4),
                        std::net::IpAddr::V6(_) => false,
                    });
                    if existing.addrs.len() != before_len {
                        changed = true;
                    }
                    for addr in parsed_addrs.into_iter().rev() {
                        if !existing.addrs.contains(&addr) {
                            existing.addrs.insert(0, addr);
                            changed = true;
                        }
                    }
                    existing.addrs.sort_by_key(|sa| {
                        (crate::discovery::is_tailscale_ip(sa.ip()), sa.to_string())
                    });
                    existing.addrs.truncate(8);
                }
                if existing.last_seen < now {
                    existing.last_seen = now;
                }
            } else {
                cache.peers.insert(
                    info.device_id.clone(),
                    CachedPeer {
                        device_id: info.device_id.clone(),
                        name: info.name.clone(),
                        platform: info.platform.clone(),
                        addrs: parsed_addrs,
                        last_seen: now,
                        folders: vec!["Inbox".to_owned()],
                        temporary: true,
                    },
                );
                changed = true;
            }
        }
        if changed {
            let dir = state()?;
            private_dir(&dir)?;
            let f = NamedTempFile::new_in(&dir)?;
            serde_json::to_writer_pretty(&f, &cache)?;
            f.as_file().sync_all()?;
            f.persist(dir.join("peers.json"))?;
        }
        Ok(changed)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn validates_filenames_and_rel_paths() {
        assert!(valid_filename("photo.jpg").is_ok());
        assert!(valid_filename("京都 'test'.pdf").is_ok());
        assert!(valid_filename(".hidden").is_err());
        assert!(valid_filename("../etc").is_err());
        assert!(valid_filename("a/b").is_err());
        assert!(valid_filename("a\\b").is_err());
        assert!(valid_filename("x\u{202e}exe").is_err());

        assert!(valid_rel_path("day1/img.jpg").is_ok());
        assert!(valid_rel_path("a/.gitkeep").is_ok());
        assert!(valid_rel_path("/abs/path").is_err());
        assert!(valid_rel_path("a/../b").is_err());
        assert!(valid_rel_path("a//b").is_err());
        assert!(valid_rel_path("a\\b").is_err());
    }
}
