use crate::{
    model::{Config, Destination, private_dir, state},
    protocol::{HubBundleItem, HubBundleSummary, HubQueueItemSummary, OfferKind},
};
use anyhow::{Context, Result, ensure};
use std::{
    fs::{self, File},
    path::{Path, PathBuf},
    process::{Command, Stdio},
    time::{Duration, SystemTime},
};
use tempfile::NamedTempFile;

pub const DEFAULT_HUB_MAX_BYTES: u64 = 10 * 1024 * 1024 * 1024; // 10 GiB
pub const DEFAULT_HUB_TTL_SECS: u64 = 7 * 86_400; // 7 days
const STALE_STAGING_SECS: u64 = 2 * 3600;

pub fn valid_bundle_id(id: &str) -> bool {
    (8..=64).contains(&id.len()) && id.bytes().all(|b| b.is_ascii_hexdigit())
}

pub fn hub_dir() -> Result<PathBuf> {
    let dir = state()?.join("hub");
    private_dir(&dir)?;
    Ok(dir)
}

pub fn staging_dir(bundle_id: &str) -> Result<PathBuf> {
    ensure!(valid_bundle_id(bundle_id), "Invalid bundle_id");
    Ok(hub_dir()?.join(format!(".staging-{bundle_id}")))
}

pub fn bundle_dir(bundle_id: &str) -> Result<PathBuf> {
    ensure!(valid_bundle_id(bundle_id), "Invalid bundle_id");
    Ok(hub_dir()?.join(bundle_id))
}

pub fn staging_item_path(bundle_id: &str, index: usize) -> Result<PathBuf> {
    Ok(staging_dir(bundle_id)?.join(format!("item-{index}.bin")))
}

pub fn committed_item_path(bundle_id: &str, index: usize) -> Result<PathBuf> {
    Ok(bundle_dir(bundle_id)?.join(format!("item-{index}.bin")))
}

pub fn create_staging(bundle_id: &str) -> Result<PathBuf> {
    let dir = staging_dir(bundle_id)?;
    private_dir(&dir)?;
    Ok(dir)
}

pub fn read_manifest(bundle_id: &str) -> Result<HubBundleSummary> {
    let path = bundle_dir(bundle_id)?.join("manifest.json");
    let f = File::open(&path).with_context(|| format!("Bundle {bundle_id} not found"))?;
    Ok(serde_json::from_reader(f)?)
}

pub fn commit_bundle(bundle_id: &str, manifest: &HubBundleSummary) -> Result<()> {
    let stage = staging_dir(bundle_id)?;
    private_dir(&stage)?;
    let tmp = NamedTempFile::new_in(&stage)?;
    serde_json::to_writer_pretty(&tmp, manifest)?;
    tmp.as_file().sync_all()?;
    tmp.persist(stage.join("manifest.json"))?;

    let final_dir = bundle_dir(bundle_id)?;
    if final_dir.exists() {
        let _ = fs::remove_dir_all(&final_dir);
    }
    fs::rename(&stage, &final_dir)?;
    Ok(())
}

pub fn store_text_bundle(manifest: &HubBundleSummary) -> Result<()> {
    let _ = create_staging(&manifest.bundle_id)?;
    commit_bundle(&manifest.bundle_id, manifest)
}

pub fn list_all_bundles(now: u64) -> Result<Vec<HubBundleSummary>> {
    let dir = state()?.join("hub");
    if !dir.try_exists()? {
        return Ok(Vec::new());
    }
    let mut out = Vec::new();
    for entry in fs::read_dir(&dir)? {
        let Ok(entry) = entry else { continue };
        let name = entry.file_name();
        let Some(name_str) = name.to_str() else {
            continue;
        };
        if name_str.starts_with('.') || !valid_bundle_id(name_str) {
            continue;
        }
        let manifest_path = entry.path().join("manifest.json");
        let Ok(f) = File::open(&manifest_path) else {
            continue;
        };
        let Ok(manifest) = serde_json::from_reader::<_, HubBundleSummary>(f) else {
            continue;
        };
        if manifest.expires_at > now {
            out.push(manifest);
        }
    }
    out.sort_by_key(|b| b.created_at);
    Ok(out)
}

pub fn list_pending_for(target_device_id: &str, now: u64) -> Result<Vec<HubBundleSummary>> {
    Ok(list_all_bundles(now)?
        .into_iter()
        .filter(|b| b.target_device_id == target_device_id)
        .collect())
}

pub fn total_used_bytes(now: u64) -> u64 {
    list_all_bundles(now)
        .map(|list| list.iter().map(|b| b.total_bytes).sum())
        .unwrap_or(0)
}

pub fn ack_bundle(bundle_id: &str, receiver_device_id: &str) -> Result<bool> {
    if !valid_bundle_id(bundle_id) {
        return Ok(false);
    }
    let dir = bundle_dir(bundle_id)?;
    if !dir.exists() {
        return Ok(false);
    }
    let manifest = read_manifest(bundle_id)?;
    ensure!(
        manifest.target_device_id == receiver_device_id,
        "Bundle is addressed to a different device"
    );
    fs::remove_dir_all(&dir)?;
    Ok(true)
}

pub fn delete_bundle(bundle_id: &str, caller_device_id: &str) -> Result<bool> {
    if !valid_bundle_id(bundle_id) {
        return Ok(false);
    }
    let dir = bundle_dir(bundle_id)?;
    if !dir.exists() {
        return Ok(false);
    }
    let manifest = read_manifest(bundle_id)?;
    ensure!(
        manifest.sender_device_id == caller_device_id
            || manifest.target_device_id == caller_device_id,
        "Not authorized to delete this bundle"
    );
    fs::remove_dir_all(&dir)?;
    Ok(true)
}

pub fn remove_staging(bundle_id: &str) {
    if let Ok(dir) = staging_dir(bundle_id) {
        let _ = fs::remove_dir_all(dir);
    }
}

pub fn sweep(now: u64) -> Result<()> {
    let dir = state()?.join("hub");
    if !dir.try_exists()? {
        return Ok(());
    }
    for entry in fs::read_dir(&dir)? {
        let Ok(entry) = entry else { continue };
        let path = entry.path();
        let name = entry.file_name();
        let Some(name_str) = name.to_str() else {
            continue;
        };
        if name_str.starts_with(".staging-") {
            if let Ok(meta) = fs::metadata(&path)
                && let Ok(modified) = meta.modified()
                && SystemTime::now()
                    .duration_since(modified)
                    .unwrap_or(Duration::ZERO)
                    > Duration::from_secs(STALE_STAGING_SECS)
            {
                let _ = fs::remove_dir_all(&path);
            }
            continue;
        }
        if !valid_bundle_id(name_str) {
            continue;
        }
        let manifest_path = path.join("manifest.json");
        let expired = match File::open(&manifest_path)
            .ok()
            .and_then(|f| serde_json::from_reader::<_, HubBundleSummary>(f).ok())
        {
            Some(m) => m.expires_at <= now,
            None => true,
        };
        if expired {
            let _ = fs::remove_dir_all(&path);
        }
    }
    Ok(())
}

pub fn summarize_bundle(b: &HubBundleSummary) -> String {
    match b.kind {
        OfferKind::Text => {
            let txt = b.text.as_deref().unwrap_or("");
            let first: String = txt.lines().next().unwrap_or("").chars().take(60).collect();
            if first.is_empty() {
                format!("Text ({})", human_bytes(b.total_bytes))
            } else {
                format!("“{first}”")
            }
        }
        OfferKind::Files => match b.items.as_slice() {
            [only] => format!("{} ({})", only.path, human_bytes(b.total_bytes)),
            [first, rest @ ..] => format!(
                "{} + {} more ({})",
                first.path,
                rest.len(),
                human_bytes(b.total_bytes)
            ),
            [] => "Files".to_owned(),
        },
        OfferKind::Folder => {
            let root = b.root_name.as_deref().unwrap_or("Folder");
            format!(
                "{root}/ ({} files, {})",
                b.items.len(),
                human_bytes(b.total_bytes)
            )
        }
    }
}

pub fn queue_snapshot(now: u64) -> (usize, u64, Vec<HubQueueItemSummary>) {
    let Ok(bundles) = list_all_bundles(now) else {
        return (0, 0, Vec::new());
    };
    let total_bytes: u64 = bundles.iter().map(|b| b.total_bytes).sum();
    let summaries: Vec<HubQueueItemSummary> = bundles
        .iter()
        .take(20)
        .map(|b| HubQueueItemSummary {
            bundle_id: b.bundle_id.clone(),
            sender_name: b.sender_name.clone(),
            target_device_id: b.target_device_id.clone(),
            target_name: b.target_name.clone(),
            summary: summarize_bundle(b),
            total_bytes: b.total_bytes,
            created_at: b.created_at,
            expires_at: b.expires_at,
        })
        .collect();
    (bundles.len(), total_bytes, summaries)
}

fn human_bytes(n: u64) -> String {
    const KIB: f64 = 1024.0;
    const MIB: f64 = 1024.0 * 1024.0;
    const GIB: f64 = 1024.0 * 1024.0 * 1024.0;
    let f = n as f64;
    if f >= GIB {
        format!("{:.2} GiB", f / GIB)
    } else if f >= MIB {
        format!("{:.1} MiB", f / MIB)
    } else if f >= KIB {
        format!("{:.1} KiB", f / KIB)
    } else {
        format!("{n} B")
    }
}

fn find_cheers_bin() -> Option<PathBuf> {
    for candidate in ["/opt/homebrew/bin/cheers", "/usr/local/bin/cheers"] {
        let p = Path::new(candidate);
        if p.is_file() {
            return Some(p.to_path_buf());
        }
    }
    if let Ok(h) = crate::model::home() {
        let local = h.join(".local/bin/cheers");
        if local.is_file() {
            return Some(local);
        }
    }
    if let Some(paths) = std::env::var_os("PATH") {
        for dir in std::env::split_paths(&paths) {
            let p = dir.join("cheers");
            if p.is_file() {
                return Some(p);
            }
        }
    }
    None
}

/// Fires non-blocking Hub notifications (Cheers + optional custom command) when a transfer
/// is buffered for an offline/locked Fleet device.
pub fn notify_queued(cfg: &Config, bundle: &HubBundleSummary) {
    // Skip side-effect notifications inside automated E2E tests
    if std::env::var("SSH_CONNECTION").ok().as_deref() == Some("1 2 3 4") {
        return;
    }
    let summary = summarize_bundle(bundle);
    let target = if bundle.target_name.trim().is_empty() {
        bundle.target_device_id.chars().take(8).collect::<String>()
    } else {
        bundle.target_name.clone()
    };

    if cfg.hub_notify_cheers
        && let Some(cheers) = find_cheers_bin()
    {
        let title = format!("Ferry · Waiting for {target}");
        let msg = format!(
            "From {}: {summary} — buffered on {}",
            bundle.sender_name, cfg.name
        );
        let _ = Command::new(cheers)
            .args([
                "send",
                "-t",
                &title,
                "-m",
                &msg,
                "--source",
                "Ferry",
                "--thread",
                "ferry-hub",
            ])
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn();
    }

    if let Some(cmd) = cfg.hub_notify_cmd.as_deref().map(str::trim)
        && !cmd.is_empty()
    {
        let _ = Command::new("/bin/sh")
            .args(["-c", cmd])
            .env("FERRY_HUB_BUNDLE_ID", &bundle.bundle_id)
            .env("FERRY_HUB_TARGET_ID", &bundle.target_device_id)
            .env("FERRY_HUB_TARGET_NAME", &target)
            .env("FERRY_HUB_SENDER_NAME", &bundle.sender_name)
            .env("FERRY_HUB_NAME", &cfg.name)
            .env("FERRY_HUB_SUMMARY", &summary)
            .env("FERRY_HUB_ITEM_COUNT", bundle.items.len().to_string())
            .env("FERRY_HUB_TOTAL_BYTES", bundle.total_bytes.to_string())
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn();
    }
}

#[allow(dead_code)]
fn _keep_types(_: (&Destination, &HubBundleItem)) {}
